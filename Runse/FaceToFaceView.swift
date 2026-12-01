import RunseCore
import SwiftData
import SwiftUI
import UIKit

/// Face-to-face mode (清单 9): two people, one phone. The phone lies
/// between them; the top half is rotated 180° so the person across can
/// read it. Each side taps its own mic, speaks, and the translation
/// appears on the other side — and is read aloud.
///
/// Direction is automatic per turn (Chinese speech → English,
/// English speech → Chinese). Playback uses streaming TTS when
/// available, with the async API as fallback (same as the voice tab).
struct FaceTurn: Identifiable {
    let id = UUID()
    var speaker: FaceSide
    var source: String
    var translation: String
}

enum FaceSide: String {
    case me
    case them

    var title: String {
        switch self {
        case .me: "我"
        case .them: "对方"
        }
    }
}

struct FaceToFaceView: View {
    @Environment(\.modelContext) private var modelContext
    /// FF4: the pill nav hides in face-to-face mode (like the
    /// document page, which flips PillNavState on appear /
    /// disappear) and comes back in single mode / on leaving.
    @EnvironmentObject private var pillNavState: PillNavState
    @Query(sort: \ProviderProfile.name) private var profiles: [ProviderProfile]
    @Query(sort: \PromptTemplate.name) private var templates: [PromptTemplate]
    @Query(sort: \GlossaryEntry.sourceTerm) private var glossaryEntries: [GlossaryEntry]

    @State private var config: VolcanoVoiceConfig?
    // 1.4-1: hoisted to ContentView (manual tab switching rebuilds
    // the page) — @Binding, passed down from there. The rest of
    // this view is unchanged.
    @Binding var turns: [FaceTurn]
    @State private var listeningSide: FaceSide?
    @State private var liveTranscript = ""
    @State private var errorMessage: String?
    /// B7 (Apple round): voice-not-configured is a prominent alert,
    /// not the small red error line — tap / long-press on the mic
    /// with no voice config shows it.
    @State private var showingVoiceConfigAlert = false
    @Binding var isWorking: Bool

    private let pipeline = TranslationPipeline()
    private let recorder = VoiceRecorder()
    private let streamingPlayer = StreamingAudioPlayer()
    private let player = AudioPlayer()
    @State private var asrClient: VolcanoASRClient?
    // N6: the two background loops must be cancellable handles, or
    // they keep running after the page is left.
    @State private var transcriptTask: Task<Void, Never>?
    @State private var audioFeedTask: Task<Void, Never>?
    // S24: stored handle for the toggle/stop run — the 取消 button
    // (shown while translating) cancels it.
    @Binding var toggleTask: Task<Void, Never>?
    /// S14: one streaming TTS connection reused across turns (the
    /// client serves many sessions per connection); dropped on error
    /// so a broken socket does not poison later turns, and on
    /// disappear.
    @State private var streamingTTSClient: VolcanoStreamingTTSClient?
    /// Item 7 (UI redesign): single-person mode is the default
    /// (21:33); the view picker switches to face-to-face.
    @State private var isSingleMode = true
    @State private var showingViewPicker = false
    /// Item 9 (UI redesign): continuous mode runs on the
    /// simultaneous-interpretation engine (21:42: continuous mode IS
    /// interpretation) — single mode is one-way, face-to-face is
    /// two-way (21:51). The engine owns the mic while a session is
    /// running; the one-shot loop below is only for single turns.
    @StateObject private var interpretEngine = InterpretationEngine()
    /// Item 9: the streaming TTS client behind the engine's
    /// sequential-line speaker; disconnected when the session ends.
    @State private var continuousStreamingClient: VolcanoStreamingTTSClient?
    /// Item 8 (UI redesign): continuous mode, entered by long-pressing
    /// the mic for 1 second (21:54, 22:59). Tap pauses / resumes in
    /// continuous mode; long-press again exits.
    @State private var isContinuousMode = false
    @State private var isContinuousPaused = false
    /// 2026-11-27: the continuous session has three states —
    /// entered (long-press, not started: no engine, no ticker,
    /// no billing), started (tap: engine live, ticker running),
    /// paused (tap again). isContinuousMode covers entered +
    /// started + paused; this flag marks started/paused only.
    @State private var isContinuousStarted = false
    @State private var continuousElapsed: TimeInterval = 0
    @State private var continuousTickerTask: Task<Void, Never>?
    /// CC3/X2: phase of the 同传 title's flowing rainbow (0 → 1
    /// over 8 s, looping — like the preview's simTitleShift).
    @State private var titleFlowPhase: CGFloat = 0
    /// Item 11 (UI redesign, 22:51): the language card (top-right
    /// "…" on the conversation page) — the same three toggles as the
    /// translate page's card (item 5), but no settings row. The
    /// toggles are the conversation page's own SettingsStore keys
    /// (conversationPlayTranslation / conversationAutoTranslate /
    /// conversationDetectLanguage), NOT the translate page's shared
    /// ones — each card controls its own page.
    ///
    /// What each toggle does in conversation:
    /// - 播放翻译: translations are read aloud automatically.
    ///   One-shot: the turn's translation is spoken at the end of
    ///   translateAndSpeak (off → text only; dual mode's 重播 still
    ///   plays it on demand).
    ///   Continuous: the engine's speaker/streaming closures check
    ///   the setting live per segment (off → subtitles only).
    /// - 自动翻译: input is translated without being asked. One-shot:
    ///   on stop, the transcript is translated at once (off → the
    ///   final text waits as a pending row with a 翻译 button).
    ///   Continuous: the engine always translates live — the mode
    ///   IS translation, so this toggle has no off state there.
    /// - 检测语言: the input language is auto-detected. One-shot:
    ///   the target comes from TextLanguage.detect (off → fixed
    ///   中文→英语). Continuous: direction is single .zhToEn /
    ///   dual .both when on, always .zhToEn when off.
    ///
    /// Defaults (decided in review): the conversation page's three
    /// default ON — speaking is for translating, and a translation
    /// is for hearing (the page's established flow: speak →
    /// translate → speak). The translate page's three stay OFF by
    /// default (item 5 — a typed passage must not auto-translate on
    /// every pause or auto-read aloud unprompted). Each page keeps
    /// its own defaults; flipping a switch in either card only
    /// affects that page.
    @State private var playTranslationEnabled = SettingsStore().conversationPlayTranslation
    @State private var autoTranslateEnabled = SettingsStore().conversationAutoTranslate
    @State private var detectLanguageEnabled = SettingsStore().conversationDetectLanguage
    @State private var showingLanguageCard = false
    /// Item 11: a finished transcript waiting for a manual 翻译 tap
    /// (自动翻译 off). Cleared by a new listen, by entering
    /// continuous mode, or by switching single / face-to-face.
    /// 1.4-1: hoisted to ContentView — it is the user's spoken
    /// content, and leaving the page mid-listen parks the final
    /// text here (stopListening on disappear).
    @Binding var pendingTranscript: String?
    @Binding var pendingSide: FaceSide?
    private let settings = SettingsStore()
    /// FF2/FF3: which language each bubble shows big — the
    /// preview's top bubble is Chinese, the bottom one English;
    /// the divider swap button swaps them (like the preview demo,
    /// which swaps the two language labels).
    /// 1.4-1: hoisted to ContentView — the swap is a user choice
    /// that a tab switch would otherwise reset.
    @Binding var topBubbleLanguage: TextLanguage
    @Binding var bottomBubbleLanguage: TextLanguage

    private var latestTurn: FaceTurn? { turns.last }

    var body: some View {
        // 1.5-1: no NavigationStack here on purpose. A NavigationStack
        // swallows the ancestor .safeAreaInset, so the ContentView
        // pill inset never reached this page: the page bottom sat at
        // the home-indicator line (898pt) instead of above the pill
        // (824pt), and the 38pt mic padding was measured from the
        // wrong baseline — the mic ended ~39pt under the pill top on
        // the 1.4 device shot. With the stack gone the page is a plain
        // ZStack child, the inset applies, and the 38pt means 38pt
        // above the pill top. The stack was only holding a hidden
        // navigation bar (no links, no destinations, no dismiss);
        // the sheets below keep their own NavigationStacks.
        Group {
            if isSingleMode {
                singleModeView
            } else {
                dualModeView
            }
        }
        .sheet(isPresented: $showingViewPicker) {
            ConversationViewPicker(isSingleMode: $isSingleMode)
        }
        .sheet(isPresented: $showingLanguageCard) {
            ConversationLanguageCard(
                playTranslationEnabled: $playTranslationEnabled,
                autoTranslateEnabled: $autoTranslateEnabled,
                detectLanguageEnabled: $detectLanguageEnabled
            )
        }
        // B7 (Apple round): unconfigured voice is an alert that
        // points at Settings → 语音设置, not a small red line.
        .alert("语音未配置", isPresented: $showingVoiceConfigAlert) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("去设置 → 语音设置，填写豆包 AppID 和 Access Token 后再试。")
        }
        // Item 8: switching single / face-to-face ends a continuous
        // session — its controls live on the mic of the current mode.
        .onChange(of: isSingleMode) { _, isSingle in
            // FF4: the pill nav hides in face-to-face mode and
            // comes back in single mode.
            pillNavState.isHidden = !isSingle
            if isContinuousMode {
                Task { await stopContinuousMode() }
            }
            // Item 11: a pending transcript belongs to the other
            // mode's layout; switching views discards it.
            pendingTranscript = nil
            pendingSide = nil
        }
        .onChange(of: playTranslationEnabled) { _, value in settings.conversationPlayTranslation = value }
        .onChange(of: autoTranslateEnabled) { _, value in settings.conversationAutoTranslate = value }
        .onChange(of: detectLanguageEnabled) { _, value in settings.conversationDetectLanguage = value }
        // FF4: entering the page in face-to-face mode hides the pill.
        .onAppear { pillNavState.isHidden = !isSingleMode }
        .task {
            config = await VolcanoVoiceStore.load()
        }
        .onDisappear {
            // Item 8/9: leaving the page ends the continuous session
            // (21:58: exiting closes voice) and stops its timer.
            // stopContinuousMode also persists the session history.
            if isContinuousMode {
                Task { await stopContinuousMode() }
            }
            // N6: leaving the page must stop the mic / ASR socket,
            // or recording keeps uploading with no UI and the mic
            // indicator stays on.
            if listeningSide != nil {
                Task { await stopListening() }
            }
            // S14: drop the reused streaming TTS connection too.
            if let client = streamingTTSClient {
                streamingTTSClient = nil
                Task { await client.disconnect() }
            }
            // FF4: leaving the page brings the pill nav back.
            pillNavState.isHidden = false
        }
    }

    /// B1/B2 (Apple round): the single-mode top bar, built by hand —
    /// the iOS 26 toolbar wraps its buttons in glass capsules, but
    /// Apple uses a plain white "视图" capsule (left) and a plain
    /// white "…" circle (right). The side slots stay 76pt wide so
    /// the centred title never drifts (same trick as the old
    /// toolbar) and the "视图" capsule (~66pt: 17pt text + 16pt
    /// padding each side) never squeezes into two lines — the old
    /// 64pt slot was 2pt too narrow and wrapped it into "视/图".
    /// Both buttons are .buttonStyle(.plain): the default style
    /// tints the label with the system-blue accent, which painted
    /// the "视图" text and the "…" dots blue on the 1.3 device
    /// shots despite the inner .foregroundStyle(.primary).
    /// In continuous mode the left slot shows the
    /// consumption number instead (Item 10) and the title is 同传
    /// with the rainbow flow (CC3/X2).
    private var singleTopBar: some View {
        HStack {
            Group {
                if isContinuousMode {
                    Text(consumptionText)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .accessibilityLabel("今日已用同传分钟数")
                } else {
                    Button {
                        showingViewPicker = true
                    } label: {
                        Text("视图")
                            .font(.headline)
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                            .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("视图")
                }
            }
            .frame(width: 76, alignment: .leading)
            Spacer()
            Group {
                if isContinuousMode {
                    Text("同传")
                        .font(.headline)
                        .foregroundStyle(simGradient(phase: titleFlowPhase, opacity: 1))
                        .background {
                            if isContinuousStarted && !isContinuousPaused {
                                RoundedRectangle(cornerRadius: 999)
                                    .fill(simGradient(phase: titleFlowPhase, opacity: 0.45))
                                    .padding(.horizontal, -20)
                                    .padding(.vertical, -9)
                                    .blur(radius: 12)
                                    .opacity(0.38)
                            }
                        }
                        .onAppear { startTitleFlow() }
                } else {
                    Text("对话")
                        .font(.headline)
                }
            }
            Spacer()
            Button {
                showingLanguageCard = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("语言")
            .frame(width: 76, alignment: .trailing)
        }
    }

    /// B3 (Apple round): single-person mode, Apple's structure —
    /// a custom top bar, an empty middle, then the two language
    /// bubbles (target right, source left) and the big teal mic at
    /// the bottom, above the pill nav (the pill lives in
    /// ContentView's bottom safe-area inset since D, so the mic sits
    /// above it by construction). The old scrolling subtitle list
    /// and empty-state text are gone: the latest exchange lives in
    /// the bubbles. The pending-transcript row (Item 11, 自动翻译
    /// off) stays as a slim row above the bubbles — it is a
    /// functional control, not a subtitle.
    private var singleModeView: some View {
        VStack(spacing: 0) {
            singleTopBar
                .padding(.horizontal, 20)
                .padding(.top, 6)
            Spacer()
            // Item 11: 自动翻译 off — the finished transcript
            // waits here with a manual 翻译 button.
            if let pendingTranscript, !isContinuousMode {
                HStack(spacing: 8) {
                    Text(pendingTranscript)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("翻译") {
                        Task { await translatePending() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // The two bubbles: target on the right, source on the
            // left, like Apple's.
            VStack(spacing: 16) {
                singleTargetBubble
                singleSourceBubble
            }
            .padding(.horizontal, 16)
            // Item 9 (21:51): a small sound-wave animation while
            // the continuous session is live.
            if isContinuousMode {
                continuousWaveform
                    .padding(.top, 16)
            }
            // S2: cancelling a running translation has no other
            // entry — a small 取消 above the mic, only while working.
            if isWorking {
                Button {
                    toggleTask?.cancel()
                } label: {
                    Label("取消", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .padding(.top, 16)
            }
            singleMicButton
                .padding(.top, 24)
                // 1.4-6: the gap from the mic's bottom edge to the
                // pill, measured off the Apple single-mode shot
                // (mic bottom 811pt, pill top 849pt = ~38pt). The
                // old 8pt left the mic almost touching the pill.
                .padding(.bottom, 38)
            errorBlock
        }
        .background(Color(.systemGroupedBackground))
    }

    /// B3 (Apple round): what the two single-mode bubbles show —
    /// the latest exchange's source (left) and translation (right).
    /// One-shot: the latest turn, the live transcript while
    /// listening, or the pending transcript (自动翻译 off).
    /// Continuous: the engine's latest segment or live draft.
    /// Empty: both bubbles show their language placeholders.
    /// The bubble languages follow the turn (detected when the
    /// 检测语言 toggle is on, else fixed 中文→英语).
    private var bubbleContent: (source: String?, sourceLang: TextLanguage, sourceIsDraft: Bool, target: String?, targetLang: TextLanguage) {
        if isContinuousMode {
            if let segment = interpretEngine.segments.last {
                let sourceLang = TextLanguage.detect(segment.sourceText)
                return (segment.sourceText, sourceLang, false, segment.translationText, sourceLang == .chinese ? .english : .chinese)
            }
            if !interpretEngine.liveDraftSource.isEmpty || !interpretEngine.liveDraftTranslation.isEmpty {
                let sourceLang = TextLanguage.detect(interpretEngine.liveDraftSource)
                return (interpretEngine.liveDraftSource, sourceLang, true, interpretEngine.liveDraftTranslation, sourceLang == .chinese ? .english : .chinese)
            }
            return (nil, .chinese, false, nil, .english)
        }
        if let pendingTranscript {
            let sourceLang = detectLanguageEnabled ? TextLanguage.detect(pendingTranscript) : .chinese
            return (pendingTranscript, sourceLang, true, nil, sourceLang == .chinese ? .english : .chinese)
        }
        if let turn = latestTurn {
            let sourceLang = detectLanguageEnabled ? TextLanguage.detect(turn.source) : .chinese
            return (turn.source, sourceLang, false, turn.translation, sourceLang == .chinese ? .english : .chinese)
        }
        if !liveTranscript.isEmpty {
            let sourceLang = detectLanguageEnabled ? TextLanguage.detect(liveTranscript) : .chinese
            return (liveTranscript, sourceLang, true, nil, sourceLang == .chinese ? .english : .chinese)
        }
        return (nil, .chinese, false, nil, .english)
    }

    private var singleSourceBubble: some View {
        let content = bubbleContent
        return HStack {
            singleBubble(language: content.sourceLang, text: content.source, isDraft: content.sourceIsDraft, tailLeading: true)
            Spacer()
        }
    }

    private var singleTargetBubble: some View {
        let content = bubbleContent
        return HStack {
            Spacer()
            singleBubble(language: content.targetLang, text: content.target, isDraft: false, tailLeading: false)
        }
    }

    /// B3 (Apple round): one conversation bubble — a white card
    /// with the language name + up/down chevrons on top and the
    /// text large below, with a small tail at the bottom outer
    /// corner, like Apple's. Draft text (live / pending) renders
    /// secondary; finished text renders primary. The fill is the
    /// grouped-background secondary colour (white in light mode,
    /// dark grey in dark mode), like the home card in A8.
    private func singleBubble(language: TextLanguage, text: String?, isDraft: Bool, tailLeading: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(language == .chinese ? "中文（普通话，简体）" : "英语（美国）")
                    .font(.headline)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if let text, !text.isEmpty {
                Text(text)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(isDraft ? .secondary : .primary)
            } else {
                Text(language == .chinese ? "输入文本" : "Enter text")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Color(.quaternaryLabel))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: 320, alignment: .leading)
        .background(
            SingleBubbleShape(tailLeading: tailLeading)
                .fill(Color(.secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 2)
        )
    }

    /// Item 7: the mic-permission error + Settings shortcut,
    /// shared by both modes (was inline in the dual layout).
    @ViewBuilder
    private var errorBlock: some View {
        // Item 9: while a continuous session is live, surface the
        // engine's own state — connecting, its error, or the
        // sequential-line fallback — under the mic area.
        if isContinuousMode {
            if interpretEngine.phase == .connecting {
                Text("正在连接同传…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let engineError = interpretEngine.errorMessage {
                Text(engineError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            } else if interpretEngine.mode == .fallback {
                Text("实时同传不可用，已切换到顺序语音线。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        if let errorMessage {
            Text(errorMessage)
                .font(.footnote)
                .foregroundStyle(.red)
            // N7: denied mic permission gets a one-tap way
            // to Settings instead of just a message.
            if errorMessage.hasPrefix("麦克风权限未开启") {
                Button("去设置打开麦克风权限") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.footnote)
            }
        }
    }

    /// Item 11: the pending-transcript row (自动翻译 off) for one
    /// side of the face-to-face layout — the finished text waits
    /// with a manual 翻译 button. (The top half is rotated 180°,
    /// so this row reads upright for the person across, like the
    /// rest of that half.)
    @ViewBuilder
    private func pendingRow(side: FaceSide) -> some View {
        if pendingSide == side, let pendingTranscript {
            HStack(spacing: 8) {
                Text(pendingTranscript)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("翻译") {
                    Task { await translatePending() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isWorking)
            }
        }
    }

    /// Item 7: face-to-face mode — the original split layout
    /// (top half rotated 180° for the person across).
    /// FF1–FF5 (UI redesign, preview): the top half is the other
    /// person's — an inverted round mic at the top centre and a
    /// bubble below it (Chinese big, English small); a divider with
    /// a centred swap button; the bottom half is mine — a bubble
    /// (English big, Chinese small) and one forward round mic at
    /// the bottom centre.
    /// C1–C3 (Apple round): both halves are Apple's layout — the
    /// content packs toward the outer edges, the mics are solid
    /// teal 64pt circles, the bubbles are plain white cards, the
    /// footnote is gone, and the corner buttons are white circles
    /// ("…" opens the language card, × goes back to single mode).
    private var dualModeView: some View {
        VStack(spacing: 0) {
            // Top half: the person across. Rotated 180° so they read
            // it upright. Apple's layout packs the content toward
            // the outer edge — the mic at the top centre, the bubble
            // just below it, empty space down to the divider. Code
            // order is bottom-up on screen, so the spacer comes
            // first, then the bubble, the pending row, and the mic
            // last. The 59pt bottom padding puts the mic just below
            // the status bar, like Apple's (measured 59pt).
            ZStack {
                Color(.systemGroupedBackground)
                VStack(spacing: 31) {
                    Spacer()
                    // FF2: the top bubble, left on screen (trailing
                    // in code — the half is rotated).
                    HStack(spacing: 0) {
                        Spacer()
                        dualBubble(
                            languageName: topBubbleLanguageName,
                            main: dualBubbleTexts?.topMain,
                            sub: dualBubbleTexts?.topSub,
                            placeholder: "轻点麦克风来说话"
                        )
                    }
                    pendingRow(side: .them)
                    // FF1: the other person's mic, inverted (the
                    // half is rotated) at the top centre.
                    dualMicButton(side: .them)
                }
                .padding(.horizontal, 4)
                .padding(.top, 16)
                .padding(.bottom, 59)
            }
            .rotationEffect(.degrees(180))

            // FF2/C1: the divider carries the swap button centred
            // on it. Apple's is a white circle with a black S-shaped
            // double arrow (measured ~19×19pt); no SF Symbol draws
            // it, so it is hand-drawn (DualSwapIcon), like the
            // translate bubbles icon in D.
            ZStack {
                Divider()
                Button {
                    swapDualLanguages()
                } label: {
                    DualSwapIcon()
                        .frame(width: 20, height: 20)
                        .frame(width: 44, height: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: Circle())
                        .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("互换语种")
            }

            // Bottom half: me. Apple's layout packs the content
            // toward the bottom edge — empty space below the
            // divider, then the bubble, then the mic at the bottom
            // centre. The 86pt bottom padding leaves room for the
            // corner buttons below the mic, like Apple's.
            ZStack {
                Color(.systemGroupedBackground)
                VStack(spacing: 31) {
                    Spacer()
                    // FF3: the bottom bubble, right on screen.
                    HStack(spacing: 0) {
                        Spacer()
                        dualBubble(
                            languageName: bottomBubbleLanguageName,
                            main: dualBubbleTexts?.bottomMain,
                            sub: dualBubbleTexts?.bottomSub,
                            placeholder: "Tap mic to speak"
                        )
                    }
                    // Live transcript / draft while speaking.
                    if dualDisplay != nil {
                        if isContinuousMode {
                            if !interpretEngine.liveDraftSource.isEmpty {
                                Text(interpretEngine.liveDraftSource)
                                    .font(.callout)
                                    .foregroundStyle(.tertiary)
                            }
                        } else if !liveTranscript.isEmpty {
                            Text(liveTranscript)
                                .font(.callout)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    // FF3: one forward round mic at the bottom
                    // centre — replay / cancel flank it (same row
                    // as single mode; the preview shows neither,
                    // but cancelling a running translation and
                    // replaying the last one have no other entry
                    // here, so they stay — see S2).
                    HStack {
                        Spacer()
                        Button {
                            Task { await replayLatest() }
                        } label: {
                            Label("重播", systemImage: "speaker.wave.2")
                        }
                        .buttonStyle(.bordered)
                        .disabled(latestTurn == nil || isWorking)
                        Spacer()
                        dualMicButton(side: .me)
                        Spacer()
                        if isWorking {
                            Button {
                                toggleTask?.cancel()
                            } label: {
                                Label("取消", systemImage: "xmark.circle")
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Color.clear.frame(width: 76, height: 36)
                        }
                        Spacer()
                    }
                    // Item 11: 自动翻译 off — the finished transcript
                    // for my side waits here with a 翻译 button.
                    pendingRow(side: .me)
                    // Item 9 (21:51): sound-wave animation while the
                    // continuous session is live.
                    if isContinuousMode {
                        continuousWaveform
                    }
                    errorBlock
                    // C2 (Apple round): the footnote is gone —
                    // Apple's page has no footnote text.
                }
                .padding(.horizontal, 4)
                .padding(.top, 16)
                .padding(.bottom, 86)
            }
        }
        // C1/C2 (Apple round): the bottom corners are plain white
        // circles — left "…" opens the language card, right × goes
        // back to single mode. Measured off Apple's screenshot:
        // 44pt circles, 30pt from the side edges, 28pt above the
        // screen bottom.
        .overlay(alignment: .bottom) {
            HStack {
                Button {
                    showingLanguageCard = true
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: Circle())
                        .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("语言")
                Spacer()
                Button {
                    isSingleMode = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(Color(.secondarySystemGroupedBackground), in: Circle())
                        .shadow(color: .black.opacity(0.06), radius: 6, x: 0, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回单人模式")
            }
            .padding(.horizontal, 30)
            .padding(.bottom, 28)
        }
        // C1 (Apple round): the page runs edge to edge like
        // Apple's — the divider sits at the screen midpoint and
        // the top mic just below the status bar; without this the
        // safe area would push both halves down ~59pt.
        .ignoresSafeArea()
    }

    /// Item 7: single-mode mic — one button for both directions
    /// (direction is auto-detected per turn). Tap to start, tap
    /// again to stop; long-press for continuous mode is item 8.
    @MainActor
    private func toggleSingleListening() async {
        if listeningSide != nil {
            await stopListening()
            return
        }
        await toggleListening(side: .me)
    }

    /// Item 9: what the face-to-face halves show. In continuous mode
    /// the live engine's latest segment (and draft) instead of the
    /// last one-shot turn.
    private var dualDisplay: (source: String, translation: String, speaker: FaceSide)? {
        if isContinuousMode {
            if let segment = interpretEngine.segments.last {
                return (segment.sourceText, segment.translationText, segment.direction == .zhToEn ? .me : .them)
            }
            if !interpretEngine.liveDraftSource.isEmpty || !interpretEngine.liveDraftTranslation.isEmpty {
                return (interpretEngine.liveDraftSource, interpretEngine.liveDraftTranslation, .me)
            }
            return nil
        }
        if let turn = latestTurn {
            return (turn.source, turn.translation, turn.speaker)
        }
        return nil
    }

    /// FF2/FF3: the two bubbles' texts for the latest turn — each
    /// bubble shows its own language big and the other language
    /// small, like the preview (top bubble Chinese, bottom bubble
    /// English; the divider swap button swaps the two).
    private var dualBubbleTexts: (topMain: String, topSub: String, bottomMain: String, bottomSub: String)? {
        guard let display = dualDisplay else { return nil }
        let sourceIsChinese = TextLanguage.detect(display.source) == .chinese
        let chinese = sourceIsChinese ? display.source : display.translation
        let english = sourceIsChinese ? display.translation : display.source
        return (
            topMain: topBubbleLanguage == .chinese ? chinese : english,
            topSub: topBubbleLanguage == .chinese ? english : chinese,
            bottomMain: bottomBubbleLanguage == .chinese ? chinese : english,
            bottomSub: bottomBubbleLanguage == .chinese ? english : chinese
        )
    }

    private var topBubbleLanguageName: String {
        topBubbleLanguage == .chinese ? "中文（普通话，简体）" : "英语（美国）"
    }

    private var bottomBubbleLanguageName: String {
        bottomBubbleLanguage == .chinese ? "中文（普通话，简体）" : "英语（美国）"
    }

    /// FF2: the divider swap button — swaps the two bubbles'
    /// languages, like the preview demo (which swaps the two
    /// language labels).
    private func swapDualLanguages() {
        let top = topBubbleLanguage
        topBubbleLanguage = bottomBubbleLanguage
        bottomBubbleLanguage = top
    }

    /// C3 (Apple round): one face-to-face bubble — a plain white
    /// card (no glass, no tail: Apple's dual bubbles have no tails,
    /// verified by pixel scan — flat top and bottom edges) with a
    /// language row (name + up/down chevrons) and the main text big
    /// with the other language small below it. Empty: the
    /// placeholder ("轻点麦克风来说话" up top, "Tap mic to speak"
    /// down below). Sizes off Apple's screenshot: label 17pt,
    /// main 28pt, placeholder 23pt.
    private func dualBubble(languageName: String, main: String?, sub: String?, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(languageName)
                    .font(.headline)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            if let main {
                Text(main)
                    .font(.system(size: 28, weight: .semibold))
                if let sub, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(placeholder)
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(Color(.quaternaryLabel))
            }
        }
        .frame(maxWidth: 320, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 20)
                .fill(Color(.secondarySystemGroupedBackground))
                .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 2)
        )
    }

    /// FF1/FF3: a face-to-face mic button — a round mic like the
    /// preview (the top one is inverted by the rotated half, the
    /// bottom one forward). Same gestures as the old capsule: tap
    /// starts / stops one-shot listening for that side; long-press
    /// 1 second enters the bidirectional continuous session (21:51:
    /// dual is two-way); in continuous mode tap pauses / resumes
    /// the shared session and long-press exits it. (A plain Button
    /// cannot take a long-press, so this is a label with tap +
    /// long-press gestures; the disabled look is an opacity, and
    /// the tap does nothing.)
    /// 2026-11-27: long-press only enters the not-started state
    /// (mic icon, light green, no time); tap there starts the
    /// session, tap while started pauses / resumes it. The
    /// continuous display mirrors the single-mode mic: mic icon
    /// before starting, the elapsed time once started, time on top
    /// with a big pause glyph while paused.
    private func dualMicButton(side: FaceSide) -> some View {
        let listening = listeningSide == side
        let buttonColor: Color = {
            // CC1: once the session has started the mic is red
            // (paused stays red too, like the preview) — only the
            // not-started state is light green.
            if isContinuousMode { return isContinuousStarted ? Color.red : Color.green.opacity(0.3) }
            // C1/C2 (Apple round): the one-shot mic is Apple's
            // solid teal, idle and listening — like the single-mode
            // mic in B4. (The brief's "bigger than the current 76"
            // was backwards: Apple's mic is 64pt, smaller than the
            // old 76pt — measured off the screenshot.)
            return appleTeal
        }()
        let iconColor: Color = {
            if isContinuousMode { return isContinuousStarted ? Color.white : Color.green }
            return Color.white
        }()
        let busyElsewhere = isWorking || (listeningSide != nil && listeningSide != side)
        return Group {
            if isContinuousMode {
                Group {
                    if !isContinuousStarted {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 28))
                    } else if isContinuousPaused {
                        VStack(spacing: 2) {
                            Text(continuousTimeText)
                                .font(.caption)
                                .fontWeight(.semibold)
                            Image(systemName: "pause.fill")
                                .font(.system(size: 28))
                        }
                    } else {
                        Text(continuousTimeText)
                            .font(.title3)
                            .fontWeight(.semibold)
                    }
                }
            } else {
                Image(systemName: listening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 28))
            }
        }
        // C1/C2 (Apple round): 64pt, measured off Apple's
        // screenshot (mic glyph ~28pt, like the single-mode mic).
        .frame(width: 64, height: 64)
        .background(buttonColor, in: Circle())
        .foregroundStyle(iconColor)
        .opacity(busyElsewhere && !isContinuousMode ? 0.5 : 1)
        .onTapGesture {
            if isContinuousMode {
                // 2026-11-27: tap in the not-started state
                // starts the session; tap while started
                // pauses / resumes it.
                if isContinuousStarted {
                    toggleContinuousPause()
                } else {
                    Task { await startContinuousSession() }
                }
            } else if listening {
                toggleTask = Task { await stopListening() }
            } else if !busyElsewhere {
                toggleTask = Task { await toggleListening(side: side) }
            }
        }
        .onLongPressGesture(minimumDuration: 1.0) {
            if isContinuousMode {
                Task { await stopContinuousMode() }
            } else if !busyElsewhere {
                Task { await startContinuousMode() }
            }
        }
        .accessibilityLabel(dualMicLabel(side: side))
        .accessibilityAddTraits(.isButton)
    }

    /// FF1/FF3: what VoiceOver calls the face-to-face mic — the
    /// continuous state when a session is live, else the side.
    private func dualMicLabel(side: FaceSide) -> String {
        if isContinuousMode {
            if !isContinuousStarted { return "开始连续对话" }
            return isContinuousPaused ? "继续连续对话" : "暂停连续对话"
        }
        if listeningSide == side { return "停止" }
        return side == .me ? "我的麦克风" : "对方麦克风"
    }

    /// Item 9 (21:51): a small sound-wave animation while the
    /// continuous session is live; frozen low bars while paused.
    /// 2026-11-27: nothing is live before the session starts,
    /// so no waveform at all there; once started it animates,
    /// and freezes while paused.
    private var continuousWaveform: some View {
        Group {
            if isContinuousStarted {
                if isContinuousPaused {
                    HStack(spacing: 3) {
                        ForEach(0..<5) { _ in
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color.green.opacity(0.5))
                                .frame(width: 3, height: 8)
                        }
                    }
                    .frame(height: 28)
                } else {
                    WaveformView()
                }
            }
        }
    }

    /// B4/B7 (Apple round): the single-mode mic. Idle: a solid
    /// teal 64pt circle with a white mic, like Apple's (measured
    /// 64pt, glyph ~28pt); listening swaps in the stop glyph, the
    /// circle stays teal. No quota ring any more (B4) — quota lives
    /// in Settings and the continuous-mode consumption number.
    /// Tap / long-press are one exclusive gesture (B7): a quick tap
    /// starts / stops (or pauses / resumes in continuous mode), a
    /// 1-second hold enters / exits continuous mode — a hold never
    /// also fires the tap. The continuous state machine itself is
    /// untouched (light-green not-started, red + time once started).
    private var singleMicButton: some View {
        Group {
            if isContinuousMode {
                // 2026-11-27: not started yet — the mic icon on
                // light green, no time (nothing has started, so
                // there is no elapsed time to show). Tap starts.
                // Once started, the icon becomes the elapsed
                // time, digits only (23:49).
                Group {
                    if !isContinuousStarted {
                        Image(systemName: "mic.fill")
                            .font(.title2)
                    } else {
                        VStack(spacing: 2) {
                            if isContinuousPaused {
                                Text(continuousTimeText)
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                Image(systemName: "pause.fill")
                                    .font(.system(size: 34))
                            } else {
                                Text(continuousTimeText)
                                    .font(.title3)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
                .frame(width: 96, height: 96)
                // CC1: once the session has started the mic is red
                // (paused stays red too, like the preview) — only
                // the not-started state is light green.
                .background(isContinuousStarted ? Color.red : Color.green.opacity(0.3), in: Circle())
                .foregroundStyle(isContinuousStarted ? Color.white : Color.green)
            } else {
                Image(systemName: listeningSide != nil ? "stop.fill" : "mic.fill")
                    .font(.system(size: 28))
                    .frame(width: 64, height: 64)
                    .background(micButtonColor, in: Circle())
                    .foregroundStyle(micIconColor)
            }
        }
        .gesture(
            TapGesture()
                .onEnded { handleSingleMicTap() }
                .exclusively(before: LongPressGesture(minimumDuration: 1.0)
                    .onEnded { _ in handleSingleMicLongPress() })
        )
        .accessibilityLabel(singleMicLabel)
        .accessibilityAddTraits(.isButton)
    }

    /// B7: the single-mode mic tap — tap in the not-started state
    /// starts the session; tap while started pauses / resumes it
    /// (2026-11-27). Otherwise tap starts / stops one-shot
    /// listening.
    private func handleSingleMicTap() {
        if isContinuousMode {
            if isContinuousStarted {
                toggleContinuousPause()
            } else {
                Task { await startContinuousSession() }
            }
        } else if !isWorking {
            toggleTask = Task { await toggleSingleListening() }
        }
    }

    /// B7: the single-mode mic long-press — 1 second enters /
    /// exits continuous mode.
    private func handleSingleMicLongPress() {
        if isContinuousMode {
            Task { await stopContinuousMode() }
        } else {
            Task { await startContinuousMode() }
        }
    }

    /// CC4: the live-interpretation allowance is 20 sessions/day.
    /// At 0 free sessions left the mic goes the preview's grey
    /// (#9a9aa3, white icon) and long-press cannot enter continuous
    /// mode at all (the one-shot tap still works — it does not use
    /// a live session). The quota ring around the mic is gone (B4).
    private var quotaRemaining: Int { interpretEngine.quota.liveSessionsRemaining }
    private var quotaExhausted: Bool { quotaRemaining <= 0 }
    /// Item 10 (23:49): the consumption number at the top-left
    /// during a continuous session — today's live minutes so far,
    /// including the running session. There is no per-minute price
    /// for the live service anywhere in the codebase (free trial,
    /// no rate), so no ¥ figure can be computed honestly; minutes
    /// are the live usage number available. One decimal, no label.
    private var consumptionText: String {
        let total = interpretEngine.quota.liveMinutesToday + continuousElapsed / 60.0
        return String(format: "%.1f", total)
    }

    /// B4 (Apple round): Apple's teal, measured off the Apple
    /// reference screenshots (home: #0ABCCC; the conversation mic
    /// samples the same family).
    private var appleTeal: Color {
        Color(red: 0x0a / 255, green: 0xbc / 255, blue: 0xcc / 255)
    }

    /// B4 (Apple round): the one-shot mic is Apple's solid teal
    /// when idle and while listening — the icon (mic / stop)
    /// carries the state, like Apple's.
    /// CC4: at 0 free sessions left the button goes the preview's
    /// grey (#9a9aa3, white icon) and cannot enter continuous mode
    /// (the one-shot tap still works — it does not use a live
    /// session).
    private var micButtonColor: Color {
        if quotaExhausted { return Color(red: 0x9a / 255, green: 0x9a / 255, blue: 0xa3 / 255) }
        return appleTeal
    }

    private var micIconColor: Color { .white }

    private var singleMicLabel: String {
        if isContinuousMode {
            if !isContinuousStarted { return "开始连续对话" }
            return isContinuousPaused ? "继续连续对话" : "暂停连续对话"
        }
        return listeningSide != nil ? "停止" : "开始说话"
    }

    /// CC3/X2: the preview's rainbow for the 同传 title — the same
    /// 8 stops as the preview's simTitleShift (first == last, so
    /// the flow loops). Used for the title text and, at low
    /// opacity, for the shimmer behind it.
    private static let simRainbow: [Color] = [
        Color(red: 0x08 / 255, green: 0x91 / 255, blue: 0xb2 / 255),
        Color(red: 0x0e / 255, green: 0x9b / 255, blue: 0xb5 / 255),
        Color(red: 0x22 / 255, green: 0xc5 / 255, blue: 0x5e / 255),
        Color(red: 0x84 / 255, green: 0xcc / 255, blue: 0x16 / 255),
        Color(red: 0xea / 255, green: 0xb3 / 255, blue: 0x08 / 255),
        Color(red: 0xf9 / 255, green: 0x73 / 255, blue: 0x16 / 255),
        Color(red: 0xec / 255, green: 0x48 / 255, blue: 0x99 / 255),
        Color(red: 0x08 / 255, green: 0x91 / 255, blue: 0xb2 / 255),
    ]

    /// CC3/X2: the flowing rainbow gradient. The rainbow is laid
    /// out twice over the gradient (stops every 1/14, so the
    /// pattern repeats every 0.5), and the segment is two
    /// title-widths long, sliding one full cycle per loop — so the
    /// phase wrap (a 0.5 shift) lands on the same colours and the
    /// flow has no visible jump, like the preview's 220% tile.
    private func simGradient(phase: CGFloat, opacity: Double) -> LinearGradient {
        var stops: [Gradient.Stop] = []
        for i in 0..<15 {
            stops.append(.init(color: Self.simRainbow[i % 8].opacity(opacity), location: CGFloat(i) / 14))
        }
        return LinearGradient(
            stops: stops,
            startPoint: UnitPoint(x: phase - 1, y: 0.5),
            endPoint: UnitPoint(x: phase + 1, y: 0.5)
        )
    }

    /// CC3: start the title's rainbow flow (8 s loop, like the
    /// preview's simTitleShift). Skipped with Reduce Motion on
    /// (the preview's reduced-motion rule does the same).
    private func startTitleFlow() {
        titleFlowPhase = 0
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        withAnimation(.linear(duration: 8).repeatForever(autoreverses: false)) {
            titleFlowPhase = 1
        }
    }

    /// Item 8: elapsed time in the continuous-mode button, "0:26" style.
    private var continuousTimeText: String {
        let total = Int(continuousElapsed)
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    /// Item 8: haptics for the mic (23:53) — medium on entering
    /// continuous mode, light on pause / resume.
    private func micHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    /// Item 9: long-press (1s) enters continuous mode (21:54, 22:59)
    /// on the interpretation engine (21:42: continuous mode IS
    /// interpretation). Single mode is one-way, face-to-face is
    /// two-way (21:51): the single user speaks Chinese to English
    /// (the only target language today, 21:33); two people get both
    /// directions, switched by auto-detected language.
    /// 2026-11-27: long-press only enters the "not started"
    /// state — no ticker, no engine, no billing yet, so a stray
    /// long-press burns no session. Tap starts the session
    /// (see startContinuousSession).
    @MainActor
    private func startContinuousMode() async {
        guard !isContinuousMode, !isWorking, listeningSide == nil else { return }
        guard let config else {
            showingVoiceConfigAlert = true
            return
        }
        // Item 10 (22:44): no free live sessions left today — the
        // button is grey and long-press does nothing.
        guard !quotaExhausted else {
            errorMessage = "今日免费同传次数已用完。"
            return
        }
        micHaptic(.medium)
        errorMessage = nil
        // Item 11: entering continuous mode supersedes a pending
        // transcript (the engine translates live from here).
        pendingTranscript = nil
        pendingSide = nil
        isContinuousMode = true
        isContinuousPaused = false
        isContinuousStarted = false
        continuousElapsed = 0
    }

    /// 2026-11-27: tap in the not-started state starts the live
    /// session — the ticker, the engine and the billing clock
    /// all begin here, not on the long-press entry.
    @MainActor
    private func startContinuousSession() async {
        guard isContinuousMode, !isContinuousStarted else { return }
        guard let config else {
            showingVoiceConfigAlert = true
            return
        }
        micHaptic(.medium)
        errorMessage = nil
        isContinuousStarted = true
        continuousElapsed = 0
        startContinuousTicker()
        // 2026-11-27 (息屏后台续跑，最小版): the screen is
        // allowed to lock now — the session keeps running in
        // the background on UIBackgroundModes audio (declared
        // in project.yml info.properties, verified present in
        // the shipped IPA) with the recorder engine running
        // for the whole session. Do NOT disable the idle timer
        // here: the old M11 line is what kept the screen
        // awake for the whole session. Leaving the page still
        // ends the session (N6, onDisappear) — locking or
        // backgrounding is not leaving the page.
        await startInterpretEngine(config: config)
    }

    /// Item 9: the engine wiring, mirrored from the interpretation
    /// page — same translator (DeepSeek / Qwen-MT fallback), same
    /// speaker order (my voice, then streaming TTS, then async MP3).
    @MainActor
    private func startInterpretEngine(config: VolcanoVoiceConfig) async {
        let glossary = GlossaryAST.glossaryList(from: glossaryEntries)
        let translator: InterpretationEngine.Translator = { text, source, target, note in
            let request = try await TranslationRequestResolver.resolve(profiles: profiles, templates: templates)
            let profile = request.profile
            let apiKey = request.apiKey
            let template = request.template
            let targetLanguage = target == .en ? "English" : "中文"
            let fallback = profile.isQwenMT ? nil : await QwenMTBackup.resolve()
            let results = try await TranslationPipeline().translate(
                segments: [text],
                profile: profile,
                apiKey: apiKey,
                targetLanguage: targetLanguage,
                template: template,
                glossary: glossaryEntries,
                customInstruction: note,
                tone: SettingsStore().translationTone,
                fallbackProfile: fallback?.profile,
                fallbackAPIKey: fallback?.apiKey
            ) { _, _ in }
            return results.first?.translation ?? ""
        }
        let speaker: InterpretationEngine.Speaker = { text in
            // Item 11: 播放翻译 off — subtitles only, no audio.
            // The setting is read live per segment, so toggling it
            // mid-session takes effect at once. Empty Data decodes
            // to nothing (EarphoneRouter guards), so the session
            // flows on.
            guard SettingsStore().conversationPlayTranslation else { return Data() }
            if await MyVoice.isEnabled(),
               let apiKey = await DashScopeStore.loadKey(),
               let voiceID = await QwenVoiceStore.loadVoiceID() {
                let settings = VoiceSettings()
                let workspaceID = await DashScopeStore.loadWorkspaceID()
                return try await QwenVoiceClone.synthesize(apiKey: apiKey, workspaceID: workspaceID, text: text, voiceID: voiceID, rate: settings.speechRate)
            }
            let settings = VoiceSettings()
            return try await VolcanoTTSClient(config: config).synthesize(text: text, speaker: settings.speakerID, speechRate: settings.speechRate)
        }
        // Streaming TTS for the sequential line (清单 12), same as
        // the interpretation page. Skipped when "my voice" is on:
        // the cloned voice has no streaming path here.
        // Item 11: also skipped when 播放翻译 is off at session
        // start — no point holding a streaming connection for
        // audio that will not play.
        var streamingSpeaker: InterpretationEngine.StreamingSpeaker?
        if SettingsStore().conversationPlayTranslation, await MyVoice.isEnabled() == false {
            let streamingClient = VolcanoStreamingTTSClient(config: config)
            do {
                try await streamingClient.connect()
                try streamingPlayer.start()
                self.continuousStreamingClient = streamingClient
                streamingSpeaker = { [streamingPlayer] text in
                    // Item 11: turned off mid-session — stay silent.
                    guard SettingsStore().conversationPlayTranslation else { return }
                    let settings = VoiceSettings()
                    try await streamingClient.synthesize(text: text, speaker: settings.speakerID, speechRate: settings.speechRate) { pcm in
                        streamingPlayer.enqueue(pcm)
                    }
                }
            } catch {
                self.continuousStreamingClient = nil
            }
        }
        await interpretEngine.start(
            // Item 11: 检测语言 off — always one-way 中文→英语,
            // even face-to-face (no auto-detected direction).
            direction: detectLanguageEnabled ? (isSingleMode ? .zhToEn : .both) : .zhToEn,
            config: config,
            glossary: glossary,
            translator: translator,
            speaker: speaker,
            streamingSpeaker: streamingSpeaker
        )
    }

    /// Item 9: long-press again stops continuous mode (21:51: pressing
    /// the continuous-mode button again is the end). The flags drop
    /// first so a second call hits the guard instead of persisting
    /// the session twice.
    /// 2026-11-27: also safe from the not-started state — the
    /// engine's stop() on an idle engine returns an empty record
    /// (no turns, no history, no quota), and the streaming
    /// client is nil there, so the disconnect is skipped.
    @MainActor
    private func stopContinuousMode() async {
        guard isContinuousMode else { return }
        isContinuousMode = false
        isContinuousPaused = false
        isContinuousStarted = false
        continuousElapsed = 0
        stopContinuousTicker()
        let record = await interpretEngine.stop()
        streamingPlayer.stop()
        if let client = continuousStreamingClient {
            continuousStreamingClient = nil
            await client.disconnect()
        }
        // 2026-11-27 (息屏后台续跑): no idle-timer reset here —
        // startContinuousSession no longer disables it, so there
        // is nothing to restore.
        // Keep the session visible in the conversation list after
        // exit: the engine's segments become turns (a zh→en segment
        // is mine speaking, an en→zh segment is the other person).
        for segment in record.segments where !segment.sourceText.isEmpty || !segment.translationText.isEmpty {
            turns.append(FaceTurn(
                speaker: segment.direction == .zhToEn ? .me : .them,
                source: segment.sourceText,
                translation: segment.translationText
            ))
        }
        // 22:02: the session content goes into history（最近项目）。
        if !record.segments.isEmpty {
            modelContext.insert(InterpretationSession(record: record))
            for segment in record.segments {
                guard !segment.sourceText.isEmpty, !segment.translationText.isEmpty else { continue }
                modelContext.insert(TransformHistory(
                    sourceExcerpt: TextExcerpt.make(segment.sourceText),
                    resultExcerpt: TextExcerpt.make(segment.translationText),
                    providerName: "连续对话",
                    model: "同传",
                    action: .translate,
                    targetLanguage: segment.direction == .zhToEn ? "English" : "中文",
                    status: "success"
                ))
            }
            try? modelContext.save()
        }
    }

    /// Item 9: tap in continuous mode pauses / resumes (21:54).
    /// The engine keeps the finished content (21:58: pause keeps
    /// what came before) and rebuilds the socket on resume if it
    /// went stale; the one-shot loop is not involved any more.
    /// 2026-11-27: only once the session has started — tap in
    /// the not-started state starts it instead.
    @MainActor
    private func toggleContinuousPause() {
        guard isContinuousMode, isContinuousStarted else { return }
        micHaptic(.light)
        if isContinuousPaused {
            isContinuousPaused = false
            startContinuousTicker()
            Task { await interpretEngine.resume() }
        } else {
            isContinuousPaused = true
            stopContinuousTicker()
            interpretEngine.pause()
        }
    }

    @MainActor
    private func startContinuousTicker() {
        continuousTickerTask?.cancel()
        continuousTickerTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                continuousElapsed += 1
            }
        }
    }

    @MainActor
    private func stopContinuousTicker() {
        continuousTickerTask?.cancel()
        continuousTickerTask = nil
    }

    @MainActor
    private func toggleListening(side: FaceSide) async {
        if listeningSide == side {
            await stopListening()
            return
        }
        // N8: switching sides while the other side is listening
        // would open a second recorder + ASR client (the other
        // button stays enabled because isWorking is false while
        // listening). Stop the current side first.
        if listeningSide != nil, listeningSide != side {
            await stopListening()
        }
        guard let config else {
            showingVoiceConfigAlert = true
            return
        }
        errorMessage = nil
        liveTranscript = ""
        // Item 11: a new listen supersedes a pending transcript.
        pendingTranscript = nil
        pendingSide = nil
        listeningSide = side
        do {
            // N7: check the mic before opening the ASR session — a
            // denied mic must not burn a billable ASR start first.
            try await VoiceRecorder.requireMicrophonePermission()
            let client = VolcanoASRClient(config: config)
            asrClient = client
            let stream = try await client.start()
            transcriptTask = Task {
                for await (text, _) in stream {
                    liveTranscript = text
                }
            }
            let audioStream = try await recorder.start()
            audioFeedTask = Task {
                for await chunk in audioStream {
                    try? await client.sendAudio(chunk)
                }
            }
        } catch {
            transcriptTask?.cancel()
            transcriptTask = nil
            audioFeedTask?.cancel()
            audioFeedTask = nil
            await asrClient?.cancel()
            asrClient = nil
            listeningSide = nil
            // Item 8: a cancel while (re)starting listening stops
            // quietly instead of showing a cancellation error — the
            // auto-restarted listen runs while isWorking is still
            // true, so the 取消 button can hit it.
            if !(error is CancellationError) {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    @MainActor
    private func stopListening() async {
        // S24: a long translation must not let the screen lock.
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            toggleTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        transcriptTask?.cancel()
        transcriptTask = nil
        audioFeedTask?.cancel()
        audioFeedTask = nil
        recorder.stop()
        guard let client = asrClient else {
            listeningSide = nil
            return
        }
        asrClient = nil
        let side = listeningSide
        listeningSide = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let finalText = try await client.finish()
            await client.cancel()
            liveTranscript = ""
            guard let side, !finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // Item 11: 自动翻译 off — the transcript waits for a
            // manual 翻译 tap instead of translating at once.
            if autoTranslateEnabled {
                try await translateAndSpeak(finalText, side: side)
            } else {
                pendingTranscript = finalText
                pendingSide = side
            }
        } catch is CancellationError {
            // S24: cancelled via 取消 — the finished turn stays in
            // the list, no error message.
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Item 11: translate a pending transcript (自动翻译 off) when
    /// the user taps 翻译. Clears the pending row only on success,
    /// so a failed translation can be retried.
    @MainActor
    private func translatePending() async {
        guard let text = pendingTranscript, let side = pendingSide, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await translateAndSpeak(text, side: side)
            pendingTranscript = nil
            pendingSide = nil
        } catch is CancellationError {
            // S24: cancelled via 取消 — the turn stays pending.
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    @MainActor
    private func translateAndSpeak(_ text: String, side: FaceSide) async throws {
        let request = try await TranslationRequestResolver.resolve(profiles: profiles, templates: templates)
        let profile = request.profile
        let apiKey = request.apiKey
        let template = request.template
        // Item 11: 检测语言 off — fixed 中文→英语 instead of
        // detecting the input language per turn.
        let target = detectLanguageEnabled ? TextLanguage.detect(text).translationTarget : "English"
        let parts = TextSegmenter.segments(for: text, maxChars: TextSegmenter.maxChars(for: profile))
        let fallback = profile.isQwenMT ? nil : await QwenMTBackup.resolve()
        // S1: partial outcome — a segment that fails mid-run keeps the
        // finished part in the turn instead of dropping the whole round.
        let outcome = try await pipeline.translatePartial(
            segments: parts,
            profile: profile,
            apiKey: apiKey,
            targetLanguage: target,
            template: template,
            glossary: glossaryEntries,
            tone: SettingsStore().translationTone,
            fallbackProfile: fallback?.profile,
            fallbackAPIKey: fallback?.apiKey
        ) { _, _ in }
        let results = outcome.results
        let translation = results.map(\.translation).joined(separator: "\n")
        if let failedIndex = outcome.failedSegmentIndex, let error = outcome.error {
            errorMessage = "第 \(failedIndex + 1) 段翻译失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)（已译部分已保留）"
        }
        turns.append(FaceTurn(speaker: side, source: text, translation: translation))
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
                sourceExcerpt: TextExcerpt.make(text),
                resultExcerpt: TextExcerpt.make(translation),
                providerName: isFallback ? (fallback?.profile.name ?? profile.name) : profile.name,
                model: model,
                action: .translate,
                targetLanguage: target,
                status: outcome.isComplete ? "success" : "partial · 第 \(outcome.failedSegmentIndex! + 1) 段失败",
                promptTokens: usage["prompt_tokens"] ?? 0,
                completionTokens: usage["completion_tokens"] ?? 0,
                totalTokens: usage["total_tokens"] ?? 0
            ))
        }
        try? modelContext.save()
        // Item 11: 播放翻译 off — the turn shows as text only;
        // dual mode's 重播 still plays it on demand.
        if playTranslationEnabled {
            await speak(translation)
        }
    }

    @MainActor
    private func replayLatest() async {
        guard let translation = latestTurn?.translation else { return }
        await speak(translation)
    }

    @MainActor
    private func speak(_ text: String) async {
        guard let config else { return }
        // My voice first, then streaming, then async — same order as
        // the voice tab.
        if await MyVoice.isEnabled(),
           let apiKey = await DashScopeStore.loadKey(),
           let voiceID = await QwenVoiceStore.loadVoiceID() {
            do {
                let workspaceID = await DashScopeStore.loadWorkspaceID()
                let settings = VoiceSettings()
                let audio = try await QwenVoiceClone.synthesize(apiKey: apiKey, workspaceID: workspaceID, text: text, voiceID: voiceID, rate: settings.speechRate)
                try player.play(data: audio)
                return
            } catch is CancellationError {
                // S24: a cancel during TTS stops quietly — it must
                // not fall through to the next synthesis path or end
                // as a spurious "语音合成失败".
                return
            } catch {
                // Fall through to the Doubao paths.
            }
        }
        do {
            // S14: reuse the page-level streaming connection instead
            // of a fresh connect per turn.
            let client: VolcanoStreamingTTSClient
            if let existing = streamingTTSClient {
                client = existing
            } else {
                let created = VolcanoStreamingTTSClient(config: config)
                try await created.connect()
                streamingTTSClient = created
                client = created
            }
            do {
                try streamingPlayer.start()
                let settings = VoiceSettings()
                try await client.synthesize(text: text, speaker: settings.speakerID, speechRate: settings.speechRate) { pcm in
                    streamingPlayer.enqueue(pcm)
                }
            } catch is CancellationError {
                // S24: cancelling must not poison the shared
                // connection (the generic catch below disconnects it).
                return
            } catch {
                // A broken connection must not poison later turns.
                if let stored = streamingTTSClient {
                    streamingTTSClient = nil
                    await stored.disconnect()
                }
                throw error
            }
        } catch is CancellationError {
            // S24: a cancel during connect stops quietly.
            return
        } catch {
            do {
                let settings = VoiceSettings()
                let audio = try await VolcanoTTSClient(config: config).synthesize(text: text, speaker: settings.speakerID, speechRate: settings.speechRate)
                try player.play(data: audio)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = "语音合成失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)"
            }
        }
    }
}

/// B3 (Apple round): a conversation bubble — a 20pt rounded
/// rectangle with a small triangular tail hanging off the bottom
/// outer corner, like Apple's.
private struct SingleBubbleShape: Shape {
    var tailLeading: Bool
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: 20)
        var tail = Path()
        if tailLeading {
            tail.move(to: CGPoint(x: 20, y: rect.maxY - 2))
            tail.addLine(to: CGPoint(x: 32, y: rect.maxY - 2))
            tail.addLine(to: CGPoint(x: 16, y: rect.maxY + 9))
        } else {
            tail.move(to: CGPoint(x: rect.maxX - 32, y: rect.maxY - 2))
            tail.addLine(to: CGPoint(x: rect.maxX - 20, y: rect.maxY - 2))
            tail.addLine(to: CGPoint(x: rect.maxX - 16, y: rect.maxY + 9))
        }
        tail.closeSubpath()
        path.addPath(tail)
        return path
    }
}

/// C1 (Apple round): the divider swap glyph — two curved arrows
/// forming an S (measured 19×19pt off Apple's screenshot). No SF
/// Symbol draws it, so it is hand-drawn: the left arrow points
/// down, the right arrow points up, joined by U-bends.
private struct DualSwapIcon: View {
    var body: some View {
        ZStack {
            // Left arrow: top bend + stem down + down arrowhead.
            Path { p in
                p.move(to: CGPoint(x: 15, y: 7))
                p.addArc(center: CGPoint(x: 10, y: 7), radius: 5, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                p.addLine(to: CGPoint(x: 5, y: 14))
            }
            .stroke(Color.primary, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 1, y: 14))
                p.addLine(to: CGPoint(x: 9, y: 14))
                p.addLine(to: CGPoint(x: 5, y: 20))
                p.closeSubpath()
            }
            .fill(Color.primary)
            // Right arrow: bottom bend + stem up + up arrowhead.
            Path { p in
                p.move(to: CGPoint(x: 5, y: 13))
                p.addArc(center: CGPoint(x: 10, y: 13), radius: 5, startAngle: .degrees(180), endAngle: .degrees(360), clockwise: false)
                p.addLine(to: CGPoint(x: 15, y: 6))
            }
            .stroke(Color.primary, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 11, y: 6))
                p.addLine(to: CGPoint(x: 19, y: 6))
                p.addLine(to: CGPoint(x: 15, y: 0))
                p.closeSubpath()
            }
            .fill(Color.primary)
        }
        .frame(width: 20, height: 20)
    }
}

/// Item 9 (21:51): a small sound-wave animation — five bars swaying
/// between two heights while a continuous session is live.
private struct WaveformView: View {
    @State private var phase = false

    private let upHeights: [CGFloat] = [10, 20, 28, 20, 10]
    private let downHeights: [CGFloat] = [20, 10, 14, 10, 20]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.green)
                    .frame(width: 3, height: phase ? upHeights[i] : downHeights[i])
            }
        }
        .frame(height: 28)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true)) {
                phase.toggle()
            }
        }
    }
}

/// Item 7 (UI redesign, 23:01): the Apple-style view picker —
/// 面对面 and 单人 (the old "对话" label is now "单人").
/// Opened from the top-left view button in single mode, and from
/// the bottom-left button in face-to-face mode.
private struct ConversationViewPicker: View {
    @Binding var isSingleMode: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button {
                    isSingleMode = false
                    dismiss()
                } label: {
                    HStack {
                        Label("面对面", systemImage: "person.2")
                        Spacer()
                        if !isSingleMode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Button {
                    isSingleMode = true
                    dismiss()
                } label: {
                    HStack {
                        Label("单人", systemImage: "person")
                        Spacer()
                        if isSingleMode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            .navigationTitle("视图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Item 11 (UI redesign, 22:51): the language card for the
/// conversation page — the same three toggles as the translate
/// page's card (item 5), but no settings row. The toggles are the
/// conversation page's own keys (conversation*), NOT the translate
/// page's shared ones — each card controls its own page.
private struct ConversationLanguageCard: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var playTranslationEnabled: Bool
    @Binding var autoTranslateEnabled: Bool
    @Binding var detectLanguageEnabled: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("播放翻译", isOn: $playTranslationEnabled)
                    Toggle("自动翻译", isOn: $autoTranslateEnabled)
                    Toggle("检测语言", isOn: $detectLanguageEnabled)
                } header: {
                    Text("语言")
                } footer: {
                    // L2: the preview's footnote — auto-detect
                    // switches the speaker's language for two people.
                    Text("对话模式下两个人靠自动检测语言切换说话方，就在这张卡片里设置。")
                }
            }
            // L1: the card title is "语言", like the preview.
            .navigationTitle("语言")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
