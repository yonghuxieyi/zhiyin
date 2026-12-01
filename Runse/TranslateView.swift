import RunseCore
import SwiftData
import SwiftUI
import UIKit

/// Long-text translation: paste or type a long passage, it is split into
/// segments, translated one by one with progress, and shown side by side
/// with the source. A glossary keeps repeated terms consistent.
struct TranslateView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ProviderProfile.name) private var profiles: [ProviderProfile]
    @Query(sort: \PromptTemplate.name) private var templates: [PromptTemplate]
    @Query(sort: \GlossaryEntry.sourceTerm) private var glossaryEntries: [GlossaryEntry]
    @Query(sort: \VocabularyEntry.createdAt, order: .reverse) private var vocabEntries: [VocabularyEntry]

    @State private var inputText = ""
    @FocusState private var inputFocused: Bool
    @State private var direction: TranslationDirection = .auto
    @State private var segments: [SegmentRow] = []
    /// Item 2: the input text the shown segments were translated from.
    /// "下一个" / ✓ start a translation when the input differs from it.
    @State private var lastTranslatedInput = ""
    @State private var isTranslating = false
    // S24: stored handle for the run — the 取消 button cancels it
    // (translatePartial rethrows CancellationError, so the run
    // actually stops; finished segments stay on screen).
    @State private var translationTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var didCopy = false
    @State private var fallbackUsed = false
    @State private var savedVocabIDs: Set<UUID> = []
    @State private var showingFavorites = false
    @State private var showingSettings = false
    @State private var showingModelPicker = false
    @State private var showingFullscreen = false
    /// Item 5: language-card toggles (Apple Translate style) — persisted
    /// in SettingsStore, same pattern as `translationTone` there.
    @State private var playTranslationEnabled = SettingsStore().playTranslation
    @State private var autoTranslateEnabled = SettingsStore().autoTranslate
    @State private var detectLanguageEnabled = SettingsStore().detectLanguage
    @State private var showingMoreCard = false
    @State private var autoTranslateTask: Task<Void, Never>?
    @State private var pendingSheetTask: Task<Void, Never>?

    private let settings = SettingsStore()
    private let pipeline = TranslationPipeline()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    translationCard

                    // H5 (audit): bottom hint under the card, preview
                    // #resultNote verbatim. The preview swaps this text
                    // when a sentence is outside its demo dictionary;
                    // the real app calls the cloud model, so the
                    // initial text stays.
                    Text("输入文字后右上角会出现 ✓，点它或卡片右下的“下一个”开始翻译；点星标收藏的译文会存进左上角列表打开的收藏页（上面个人收藏、下面最近项目）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if fallbackUsed {
                        Text("部分段落由 Qwen-MT 备用完成（DeepSeek 出错）。")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle("翻译")
            .toolbar {
                // Item 3 (UI redesign): the doc entry is a white capsule
                // centered in the top bar, between the round list / "..."
                // buttons and the same height as their diameter (44 pt).
                ToolbarItem(placement: .principal) {
                    docEntry
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingFavorites = true
                    } label: {
                        favoritesIcon
                    }
                    .accessibilityLabel("收藏与历史")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    // Item 5: the "..." menu is now an Apple-style card
                    // (MoreOptionsCard) — settings on top, then the
                    // language toggles, then model / clear.
                    Button {
                        showingMoreCard = true
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("更多选项")
                }
                // Item 2: the checkmark only shows once text has been
                // entered. It dismisses the keyboard and, when the input
                // still needs translating, starts the translation.
                if !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            inputFocused = false
                            if needsTranslation, !isTranslating {
                                translationTask = Task { await runTranslation() }
                            }
                        } label: {
                            Image(systemName: "checkmark")
                        }
                        .accessibilityLabel("完成并翻译")
                    }
                }
            }
            .sheet(isPresented: $showingFavorites) {
                NavigationStack { FavoritesView() }
            }
            .navigationDestination(isPresented: $showingSettings) {
                SettingsView()
            }
            .sheet(isPresented: $showingModelPicker) {
                ModelPickerSheet()
            }
            .sheet(isPresented: $showingMoreCard) {
                MoreOptionsCard(
                    playTranslationEnabled: $playTranslationEnabled,
                    autoTranslateEnabled: $autoTranslateEnabled,
                    detectLanguageEnabled: $detectLanguageEnabled,
                    onOpenSettings: { openAfterCardDismiss { showingSettings = true } },
                    onOpenModelPicker: { openAfterCardDismiss { showingModelPicker = true } },
                    onClear: {
                        showingMoreCard = false
                        nextTranslation()
                    }
                )
            }
            .fullScreenCover(isPresented: $showingFullscreen) {
                NavigationStack {
                    ScrollView {
                        Text(segments.map(\.translation).joined(separator: "\n"))
                            .font(.title2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle("译文")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingFullscreen = false }
                        }
                    }
                }
            }
            .task {
                voiceConfig = await VolcanoVoiceStore.load()
            }
            .onDisappear {
                // N6: leaving the page must stop the mic / playback.
                if isDictating {
                    Task { await stopDictation() }
                }
                if isSpeaking {
                    stopPlayback()
                }
                copyResetTask?.cancel()
                copyResetTask = nil
                // Item 5: a delayed sheet open / auto-translate must not
                // fire after leaving the page.
                pendingSheetTask?.cancel()
                pendingSheetTask = nil
                autoTranslateTask?.cancel()
                autoTranslateTask = nil
            }
            .onChange(of: inputText) { _, _ in
                didCopy = false
                scheduleAutoTranslate()
            }
            .onChange(of: playTranslationEnabled) { _, value in settings.playTranslation = value }
            .onChange(of: autoTranslateEnabled) { _, value in
                settings.autoTranslate = value
                if !value {
                    autoTranslateTask?.cancel()
                    autoTranslateTask = nil
                }
            }
            .onChange(of: detectLanguageEnabled) { _, value in settings.detectLanguage = value }
            // ST2 (audit): the three switches now also live in
            // Settings — re-read them on appear, or a change made
            // there would not reach this page until relaunch.
            .onAppear {
                playTranslationEnabled = settings.playTranslation
                autoTranslateEnabled = settings.autoTranslate
                detectLanguageEnabled = settings.detectLanguage
            }
        }
    }

    /// Item 2 (UI redesign): one Apple-style card — source + input +
    /// dictation mic on top, swap button centered on the divider,
    /// target + translation + read-aloud mic below, and the action row
    /// (fullscreen / star / copy / 下一个) at the bottom.
    private var translationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Upper half: source language on its own row, then the
            // input area with the dictation mic on its right (H12:
            // preview #srcMic is the textarea's right-hand sibling,
            // not part of the language row above it).
            HStack {
                Menu {
                    Button("中文（普通话，简体）") { setSourceLanguage(.chinese) }
                    Button("英语（美国）") { setSourceLanguage(.english) }
                } label: {
                    HStack {
                        Text(languageDisplayName(currentPair.source))
                            .font(.body)
                        Image(systemName: "chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                }
                Spacer()
            }
            HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    if inputText.isEmpty {
                        Text("输入文字")
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                    }
                    TextEditor(text: $inputText)
                        .frame(minHeight: 120, maxHeight: 320)
                        .focused($inputFocused)
                        .scrollContentBackground(.hidden)
                        .toolbar {
                            ToolbarItemGroup(placement: .keyboard) {
                                Button("Select All") {
                                    UIApplication.shared.sendAction(#selector(UIResponder.selectAll(_:)), to: nil, from: nil, for: nil)
                                }
                                .disabled(!inputFocused || inputText.isEmpty)
                                Spacer()
                                Button("Done") { inputFocused = false }
                            }
                        }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                Button {
                    toggleDictation()
                } label: {
                    Image(systemName: isDictating ? "stop.circle.fill" : "mic")
                        .font(.title2)
                        .foregroundStyle(isDictating ? Color.red : Color.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDictating ? "停止听写" : "语音输入")
                .padding(.top, 4)
            }
            if isDictating {
                Text("正在听写…")
                    .font(.footnote)
                    .foregroundStyle(Color.red)
            }

            // Divider with the swap button centered on it.
            ZStack {
                Divider()
                Button {
                    swapDirection()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(10)
                        .background(Color(.tertiarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("互换语种")
            }

            // Lower half: target language, read-aloud mic, translation.
            HStack {
                Menu {
                    Button("中文（普通话，简体）") { setTargetLanguage(.chinese) }
                    Button("英语（美国）") { setTargetLanguage(.english) }
                } label: {
                    HStack {
                        Text(languageDisplayName(currentPair.target))
                            .font(.body)
                        Image(systemName: "chevron.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(Color.accentColor)
                }
                Spacer()
                Button {
                    toggleSpeak()
                } label: {
                    Image(systemName: speakButtonIcon)
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(!hasTranslation)
                .accessibilityLabel(speakButtonLabel)
            }

            // Item 6: Apple-style read-aloud — a progress bar under the
            // header while the translation is being read aloud.
            if isSpeaking {
                ProgressView(value: playbackProgress)
            }

            if segments.isEmpty {
                if isTranslating {
                    ProgressView()
                } else {
                    Text(translationPlaceholder)
                        .font(.body)
                        .foregroundStyle(.tertiary)
                }
            } else {
                ForEach(segments) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        if row.translation.isEmpty {
                            if row.isTranslating {
                                ProgressView()
                            } else {
                                Text("等待翻译")
                                    .font(.callout)
                                    .foregroundStyle(.tertiary)
                            }
                        } else {
                            Text(row.translation)
                                .font(.body)
                        }
                        if let error = row.error {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(Color.red)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            // Translation in progress: progress text + cancel.
            if isTranslating {
                HStack {
                    ProgressView()
                    Text(translationProgressText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        translationTask?.cancel()
                    } label: {
                        Label("取消", systemImage: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }

            Divider()

            // Bottom action row: fullscreen / star / copy / 下一个.
            HStack(spacing: 24) {
                Button { showingFullscreen = true } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel("全屏")
                .disabled(!hasTranslation)
                Button { favoriteAll() } label: {
                    Image(systemName: allSegmentsSaved ? "star.fill" : "star")
                        .foregroundStyle(allSegmentsSaved ? Color.yellow : Color.primary)
                }
                .accessibilityLabel("收藏译文")
                .disabled(!hasTranslation)
                Button {
                    UIPasteboard.general.string = segments.map(\.translation).joined(separator: "\n")
                    didCopy = true
                    // Item 6: Apple shows the checkmark briefly, then it
                    // reverts to the copy icon.
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .seconds(2))
                        guard !Task.isCancelled else { return }
                        didCopy = false
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                }
                .accessibilityLabel(didCopy ? "已复制" : "复制译文")
                .disabled(segments.isEmpty || isTranslating)
                Spacer()
                Button {
                    if needsTranslation {
                        translationTask = Task { await runTranslation() }
                    } else {
                        nextTranslation()
                    }
                } label: {
                    Text("下一个")
                        .font(.headline)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.white, in: Capsule())
                        .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 1)
                }
                .buttonStyle(.plain)
                .disabled(isTranslating || (inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && segments.isEmpty))
                .accessibilityLabel("下一个")
            }
            .font(.title3)
            .buttonStyle(.plain)
        }
        .padding()
        .liquidGlass(in: RoundedRectangle(cornerRadius: 16))
    }

    /// Item 2: whether the current input still needs translating — the
    /// input is non-empty and the shown segments are not from this input.
    private var needsTranslation: Bool {
        guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return segments.isEmpty || inputText != lastTranslatedInput
    }

    /// Item 2: whether any translated text is on screen.
    private var hasTranslation: Bool {
        segments.contains { !$0.translation.isEmpty }
    }

    /// Item 2: placeholder for the translation half, in the target
    /// language — like the preview ("Enter text" / "输入文本").
    private var translationPlaceholder: String {
        currentPair.target == .english ? "Enter text" : "输入文本"
    }

    /// Item 2: "正在翻译第 X / Y 段" for the in-card progress row.
    private var translationProgressText: String {
        let done = segments.filter { $0.isDone }.count
        return "正在翻译第 \(min(done + 1, max(segments.count, 1))) / \(max(segments.count, 1)) 段"
    }

    /// H9 (audit): the top-left icon is the preview's star-marked list
    /// (#homeHistoryBtn) — 3 solid little stars on the left, each with
    /// a line on the right. SF Symbols has no such glyph, so it is drawn
    /// from a tiny star.fill + a short rule per row.
    private var favoritesIcon: some View {
        VStack(alignment: .leading, spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 5.5))
                    Rectangle()
                        .fill(Color.primary)
                        .frame(width: 11, height: 1.5)
                }
            }
        }
        .foregroundStyle(.primary)
    }

    /// Item 3 (UI redesign): document entry as a white capsule in the
    /// top bar — teal doc icon + 文档, same height (44 pt) as the round
    /// list / "..." toolbar buttons it sits between. Still opens PDFView.
    private var docEntry: some View {
        NavigationLink {
            PDFView()
        } label: {
            Label {
                Text("文档")
            } icon: {
                Image(systemName: "doc.text")
                    .foregroundStyle(Color.accentColor)
            }
            .font(.headline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(.white, in: Capsule())
            .shadow(color: .black.opacity(0.08), radius: 4, x: 0, y: 1)
        }
        .buttonStyle(.plain)
    }

    private var targetLanguage: String {
        switch direction {
        case .auto:
            TextLanguage.detect(inputText).translationTarget
        case .toEnglish:
            "English"
        case .toChinese:
            "中文"
        }
    }

    /// Item 2: the language pair shown on the card. An explicit
    /// direction wins; in auto mode the detected language of the
    /// input decides (empty input defaults to 中文 → 英语).
    private var currentPair: (source: TextLanguage, target: TextLanguage) {
        switch direction {
        case .toEnglish:
            // Bare tuple literals don't get the function's return type as
            // contextual type in an implicit switch-branch return, so the
            // enum cases must be fully qualified here.
            return (source: TextLanguage.chinese, target: TextLanguage.english)
        case .toChinese:
            return (source: TextLanguage.english, target: TextLanguage.chinese)
        case .auto:
            guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (.chinese, .english)
            }
            // Item 5: 检测语言 off → auto mode uses the explicit default
            // instead of detecting the input language.
            guard detectLanguageEnabled else {
                return (.chinese, .english)
            }
            let detected = TextLanguage.detect(inputText)
            return (detected, detected == .chinese ? .english : .chinese)
        }
    }

    private func languageDisplayName(_ language: TextLanguage) -> String {
        switch language {
        case .chinese: "中文（普通话，简体）"
        case .english: "英语（美国）"
        }
    }

    private func setSourceLanguage(_ language: TextLanguage) {
        direction = language == .chinese ? .toEnglish : .toChinese
    }

    private func setTargetLanguage(_ language: TextLanguage) {
        direction = language == .english ? .toEnglish : .toChinese
    }

    private func swapDirection() {
        direction = currentPair.source == .chinese ? .toChinese : .toEnglish
    }

    private var allSegmentsSaved: Bool {
        !segments.isEmpty && segments.filter { !$0.translation.isEmpty }.allSatisfy { row in
            vocabEntries.contains { $0.sourceText == row.source && $0.translation == row.translation }
        }
    }

    private func favoriteAll() {
        for row in segments where !row.translation.isEmpty {
            if !vocabEntries.contains(where: { $0.sourceText == row.source && $0.translation == row.translation }) {
                modelContext.insert(VocabularyEntry(sourceText: row.source, translation: row.translation))
            }
        }
        try? modelContext.save()
        savedVocabIDs.formUnion(segments.map(\.id))
    }

    /// "下一个": clear everything and focus the input for the next passage.
    private func nextTranslation() {
        autoTranslateTask?.cancel()
        autoTranslateTask = nil
        // Item 6: a new passage stops the read-aloud of the old one.
        if isSpeaking { stopPlayback() }
        copyResetTask?.cancel()
        copyResetTask = nil
        inputText = ""
        segments = []
        errorMessage = nil
        didCopy = false
        fallbackUsed = false
        savedVocabIDs = []
        lastTranslatedInput = ""
        inputFocused = true
    }

    /// Item 5: dismiss the "..." card, then present another sheet.
    /// Two sheets must not be true at once (SwiftUI only presents one),
    /// so the new sheet waits for the card's dismiss animation.
    @MainActor
    private func openAfterCardDismiss(_ present: @escaping () -> Void) {
        showingMoreCard = false
        pendingSheetTask?.cancel()
        pendingSheetTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            present()
        }
    }

    /// Item 5: 自动翻译 — translate 1 second after the user stops typing.
    @MainActor
    private func scheduleAutoTranslate() {
        autoTranslateTask?.cancel()
        autoTranslateTask = nil
        guard autoTranslateEnabled else { return }
        guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        autoTranslateTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, autoTranslateEnabled, !isTranslating else { return }
            translationTask = Task { await runTranslation() }
        }
    }

    // MARK: - Inline dictation (input mic)

    private let recorder = VoiceRecorder()
    private let player = AudioPlayer()
    @State private var voiceConfig: VolcanoVoiceConfig?
    @State private var isDictating = false
    @State private var asrClient: VolcanoASRClient?
    @State private var dictationTask: Task<Void, Never>?
    @State private var audioFeedTask: Task<Void, Never>?
    @State private var dictationBaseText = ""

    @MainActor
    private func toggleDictation() {
        if isDictating {
            Task { await stopDictation() }
        } else {
            Task { await startDictation() }
        }
    }

    @MainActor
    private func startDictation() async {
        guard let config = voiceConfig else {
            errorMessage = "语音未配置：去设置里填火山豆包的 AppID 和 Access Token。"
            return
        }
        errorMessage = nil
        do {
            // N7: check the mic before opening the ASR session — a
            // denied mic must not burn a billable ASR start first.
            try await VoiceRecorder.requireMicrophonePermission()
            let client = VolcanoASRClient(config: config)
            asrClient = client
            dictationBaseText = inputText
            isDictating = true
            let stream = try await client.start()
            dictationTask = Task {
                for await (text, _) in stream {
                    let base = dictationBaseText
                    let separator = base.isEmpty || base.hasSuffix(" ") || base.hasSuffix("\n") ? "" : " "
                    inputText = base + separator + text
                }
            }
            let audioStream = try await recorder.start()
            audioFeedTask = Task {
                for await chunk in audioStream {
                    try? await client.sendAudio(chunk)
                }
            }
        } catch {
            dictationTask?.cancel()
            dictationTask = nil
            audioFeedTask?.cancel()
            audioFeedTask = nil
            await asrClient?.cancel()
            asrClient = nil
            isDictating = false
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    @MainActor
    private func stopDictation() async {
        dictationTask?.cancel()
        dictationTask = nil
        audioFeedTask?.cancel()
        audioFeedTask = nil
        recorder.stop()
        guard let client = asrClient else {
            isDictating = false
            return
        }
        asrClient = nil
        isDictating = false
        do {
            let finalText = try await client.finish()
            await client.cancel()
            if !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let base = dictationBaseText
                let separator = base.isEmpty || base.hasSuffix(" ") || base.hasSuffix("\n") ? "" : " "
                inputText = base + separator + finalText
            }
        } catch is CancellationError {
            // Cancelled quietly.
        } catch {
            await client.cancel()
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: - Read the translation aloud (result card speaker)

    @State private var isSpeaking = false
    @State private var speakTask: Task<Void, Never>?
    @State private var playbackPollTask: Task<Void, Never>?
    /// Item 6: Apple-style read-aloud — pause button + progress bar.
    @State private var isPaused = false
    @State private var playbackProgress: Double = 0
    /// Item 6: the copy checkmark is transient, like Apple's.
    @State private var copyResetTask: Task<Void, Never>?

    /// Item 6: Apple style — the speaker button pauses / resumes, it
    /// does not stop. Playback ends on its own, or via 下一个 / leaving.
    @MainActor
    private func toggleSpeak() {
        if isSpeaking {
            if isPaused {
                player.resume()
                isPaused = false
            } else {
                player.pause()
                isPaused = true
            }
        } else {
            speakTask = Task { await speakTranslation() }
        }
    }

    /// Item 6: stop read-aloud entirely (下一个 / leaving the page).
    @MainActor
    private func stopPlayback() {
        speakTask?.cancel()
        speakTask = nil
        playbackPollTask?.cancel()
        playbackPollTask = nil
        isSpeaking = false
        isPaused = false
        playbackProgress = 0
        player.stop()
    }

    /// Item 2 + 6: the read-aloud button is the mic in the lower half
    /// (like the preview); while playing it turns into pause, then play
    /// to resume. Playback ends on its own, or via 下一个 / leaving.
    private var speakButtonIcon: String {
        if !isSpeaking { return "mic" }
        return isPaused ? "play.circle.fill" : "pause.circle.fill"
    }

    private var speakButtonLabel: String {
        if !isSpeaking { return "朗读译文" }
        return isPaused ? "继续朗读" : "暂停朗读"
    }

    @MainActor
    private func speakTranslation() async {
        guard let config = voiceConfig else {
            errorMessage = "语音未配置：去设置里填火山豆包的 AppID 和 Access Token。"
            return
        }
        let text = segments.map(\.translation).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        isSpeaking = true
        // My voice first, then Doubao one-shot — same order as the
        // conversation page.
        if await MyVoice.isEnabled(),
           let apiKey = await DashScopeStore.loadKey(),
           let voiceID = await QwenVoiceStore.loadVoiceID() {
            do {
                let workspaceID = await DashScopeStore.loadWorkspaceID()
                let settings = VoiceSettings()
                let audio = try await QwenVoiceClone.synthesize(apiKey: apiKey, workspaceID: workspaceID, text: text, voiceID: voiceID, rate: settings.speechRate)
                try playAndTrack(audio)
                return
            } catch is CancellationError {
                isSpeaking = false
                isPaused = false
                playbackProgress = 0
                speakTask = nil
                return
            } catch {
                // Fall through to the Doubao path.
            }
        }
        do {
            let settings = VoiceSettings()
            let audio = try await VolcanoTTSClient(config: config).synthesize(text: text, speaker: settings.speakerID, speechRate: settings.speechRate)
            try playAndTrack(audio)
        } catch is CancellationError {
            isSpeaking = false
            isPaused = false
            playbackProgress = 0
            speakTask = nil
        } catch {
            isSpeaking = false
            isPaused = false
            playbackProgress = 0
            speakTask = nil
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Play one-shot audio and keep the speaker button in the playing
    /// state until the player actually stops. Pausing keeps the loop
    /// alive (progress frozen) instead of ending playback.
    @MainActor
    private func playAndTrack(_ audio: Data) throws {
        try player.play(data: audio)
        playbackPollTask?.cancel()
        playbackPollTask = Task {
            while !Task.isCancelled && (player.isPlaying || player.isPaused) {
                playbackProgress = player.duration > 0 ? player.currentTime / player.duration : 0
                try? await Task.sleep(for: .milliseconds(200))
            }
            if !Task.isCancelled {
                playbackProgress = 0
                isSpeaking = false
                isPaused = false
                speakTask = nil
            }
        }
    }

    /// Item 3: the extracted terms are stored as glossary entries so
    /// the Settings glossary editor can show them; the translate page
    /// no longer opens the editor itself.
    private func extractTerms() {
        let candidates = GlossaryExtractor.candidates(from: inputText)
        for candidate in candidates where !glossaryEntries.contains(where: { $0.sourceTerm == candidate.term }) {
            modelContext.insert(GlossaryEntry(sourceTerm: candidate.term))
        }
        try? modelContext.save()
    }

    @MainActor
    private func runTranslation() async {
        isTranslating = true
        errorMessage = nil
        didCopy = false
        fallbackUsed = false
        savedVocabIDs = []
        // S24: a long translation must not let the screen lock.
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            isTranslating = false
            translationTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        do {
            let request = try await TranslationRequestResolver.resolve(
                profiles: profiles, templates: templates,
                profileID: selectedProfile()?.id
            )
            let profile = request.profile
            let apiKey = request.apiKey
            let template = request.template
            let parts = TextSegmenter.segments(for: inputText, maxChars: TextSegmenter.maxChars(for: profile))
            segments = parts.map { SegmentRow(source: $0) }
            extractTerms()
            let glossary = settings.applyGlossary ? glossaryEntries : []
            // Qwen-MT backup: only when the primary is not Qwen-MT itself.
            let fallback = profile.isQwenMT ? nil : await QwenMTBackup.resolve()
            // Partial outcome: a failed segment stops the run but the
            // finished segments stay on screen, and the failed one is
            // marked instead of the whole run being thrown away.
            let outcome = try await pipeline.translatePartial(
                segments: parts,
                profile: profile,
                apiKey: apiKey,
                targetLanguage: targetLanguage,
                template: template,
                glossary: glossary,
                tone: settings.translationTone,
                fallbackProfile: fallback?.profile,
                fallbackAPIKey: fallback?.apiKey
            ) { index, partial in
                segments[index].translation = partial
                segments[index].isTranslating = true
            }
            let results = outcome.results
            for (index, result) in results.enumerated() {
                segments[index].translation = result.translation
                segments[index].isTranslating = false
                segments[index].isDone = true
            }
            if let failedIndex = outcome.failedSegmentIndex, let error = outcome.error {
                segments[failedIndex].isTranslating = false
                segments[failedIndex].error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            fallbackUsed = pipeline.lastFallbackUsed
            // F1: one history row per model that actually translated —
            // booking the mixed total under the primary model priced
            // Qwen-MT fallback tokens at DeepSeek rates.
            let usageByModel = pipeline.lastUsageByModel
            let models = usageByModel.isEmpty ? [profile.model] : [profile.model] + usageByModel.keys.filter { $0 != profile.model }.sorted()
            for model in models {
                let usage = usageByModel[model] ?? [:]
                let isFallback = model != profile.model
                modelContext.insert(TransformHistory(
                    providerID: isFallback ? (fallback?.profile.id ?? profile.id) : profile.id,
                    sourceExcerpt: TextExcerpt.make(inputText),
                    resultExcerpt: TextExcerpt.make(results.map(\.translation).joined(separator: "\n")),
                    providerName: isFallback ? (fallback?.profile.name ?? profile.name) : profile.name,
                    model: model,
                    action: .translate,
                    targetLanguage: targetLanguage,
                    status: outcome.isComplete
                        ? (pipeline.lastFallbackUsed ? "success · 部分段落由 Qwen-MT 备用完成" : "success")
                        : "partial · 第 \(outcome.failedSegmentIndex! + 1) 段失败",
                    promptTokens: usage["prompt_tokens"] ?? 0,
                    completionTokens: usage["completion_tokens"] ?? 0,
                    totalTokens: usage["total_tokens"] ?? 0
                ))
            }
            try? modelContext.save()
            if outcome.isComplete {
                lastTranslatedInput = inputText
            }
            // Item 5: 播放翻译 — read the translation aloud automatically.
            // Only when voice is configured (otherwise speakTranslation
            // would surface a "语音未配置" error on a good translation)
            // and something actually got translated.
            if playTranslationEnabled, voiceConfig != nil, !isSpeaking,
               segments.contains(where: { !$0.translation.isEmpty }) {
                toggleSpeak()
            }
        } catch is CancellationError {
            // S24: cancelled via 取消 — finished segments stay on
            // screen, no error message.
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func selectedProfile() -> ProviderProfile? {
        let optionID = settings.selectedModelOptionID
        if let option = ModelCatalog.option(id: optionID, voiceConfigured: false),
           let profileID = option.profileID,
           let profile = profiles.first(where: { $0.id == profileID }) {
            return profile
        }
        return profiles.first(where: \.isDefault) ?? profiles.first
    }
}

enum TranslationDirection: String, CaseIterable, Identifiable {
    case auto, toEnglish, toChinese

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "自动"
        case .toEnglish: "翻成英文"
        case .toChinese: "翻成中文"
        }
    }
}

struct SegmentRow: Identifiable {
    let id = UUID()
    var source: String
    var translation = ""
    var isTranslating = false
    var isDone = false
    var error: String?
}

/// Glossary editor: extracted terms with editable translations.
struct GlossaryEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \GlossaryEntry.sourceTerm) private var entries: [GlossaryEntry]
    let candidates: [(term: String, count: Int)]

    var body: some View {
        NavigationStack {
            List {
                if entries.isEmpty {
                    ContentUnavailableView("没有术语", systemImage: "book", description: Text("先在原文里提取术语，重复出现的词会列在这里。"))
                }
                ForEach(entries) { entry in
                    GlossaryRowView(entry: entry)
                }
                .onDelete { offsets in
                    for offset in offsets {
                        modelContext.delete(entries[offset])
                    }
                    try? modelContext.save()
                }
            }
            .navigationTitle("术语表")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct GlossaryRowView: View {
    @Bindable var entry: GlossaryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.sourceTerm)
                .font(.headline)
            TextField("译法（空着由模型决定）", text: $entry.targetTranslation)
                .textInputAutocapitalization(.never)
        }
        .padding(.vertical, 4)
    }
}

/// Item 5 (UI redesign): the "..." card, Apple style — settings on top,
/// then the language toggles, then model / clear.
/// Opened from the top-right "..." on the translate page; the
/// conversation page (item 11) opens the same language toggles
/// without the settings row.
private struct MoreOptionsCard: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var playTranslationEnabled: Bool
    @Binding var autoTranslateEnabled: Bool
    @Binding var detectLanguageEnabled: Bool
    var onOpenSettings: () -> Void
    var onOpenModelPicker: () -> Void
    var onClear: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { onOpenSettings() } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                }
                Section("语言") {
                    Toggle("播放翻译", isOn: $playTranslationEnabled)
                    Toggle("自动翻译", isOn: $autoTranslateEnabled)
                    Toggle("检测语言", isOn: $detectLanguageEnabled)
                }
                Section {
                    Button { onOpenModelPicker() } label: {
                        Label("选择模型", systemImage: "cpu")
                    }
                }
                Section {
                    Button(role: .destructive) { onClear() } label: {
                        Label("清空", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("更多选项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
