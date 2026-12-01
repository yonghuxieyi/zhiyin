import RunseCore
import SwiftData
import SwiftUI
import UIKit

/// Item 13 (UI redesign): the document page hides the floating pill
/// nav (and its bottom inset) so the document gets the full screen.
/// PDFView flips this on appear / off on disappear.
final class PillNavState: ObservableObject {
    @Published var isHidden = false
}

struct ContentView: View {
    @State private var selection: Tab = .translate
    @StateObject private var pillNavState = PillNavState()
    @Environment(\.colorScheme) private var colorScheme
    private let settings = SettingsStore()

    // 1.4-1: page state hoisted from the three pages (see the body
    // comment) so switching tabs does not lose user-visible data.
    // The pages themselves are unchanged apart from @State →
    // @Binding on these properties.
    // Translate page.
    @State private var translateInputText = ""
    @State private var translateDirection: TranslationDirection = .auto
    @State private var translateSegments: [SegmentRow] = []
    @State private var translateLastTranslatedInput = ""
    @State private var translateIsTranslating = false
    @State private var translateTranslationTask: Task<Void, Never>?
    @State private var translateShowingSettings = false
    // Camera page.
    @StateObject private var cameraController = LiveCameraController()
    @State private var cameraTranslation = ""
    @State private var cameraLastTranslatedText = ""
    @State private var cameraIsTranslating = false
    @State private var cameraPendingText = ""
    @State private var cameraDirection: TranslationDirection = .auto
    @State private var cameraStillImage: UIImage?
    // Conversation page.
    @State private var conversationTurns: [FaceTurn] = []
    @State private var conversationPendingTranscript: String?
    @State private var conversationPendingSide: FaceSide?
    @State private var conversationTopBubbleLanguage: TextLanguage = .chinese
    @State private var conversationBottomBubbleLanguage: TextLanguage = .english
    @State private var conversationIsWorking = false
    @State private var conversationToggleTask: Task<Void, Never>?

    var body: some View {
        // D1: the pill lives in the bottom safe-area inset instead
        // of floating over the pages in a ZStack — the inset height
        // is then the pill's own real height, so every page lays
        // out above the pill by construction and nothing can slide
        // under it. (The old shape, ZStack overlay + a fixed 76pt
        // clear inset, was the root cause of the 1.1 overlap: the
        // rendered pill is ~104pt tall, so it ate ~28pt into the
        // pages' bottom rows — the conversation mic's lower third
        // and the "重播" button, and the camera shutter row.)
        //
        // 1.4-1: the TabView is gone. iOS 26's floating tab bar
        // glass kept leaking below the pill as a big empty capsule
        // (1.2 screenshot, still there on the 1.3 device shots)
        // and neither .toolbar(.hidden, for: .tabBar) nor
        // .toolbarVisibility could hide it. Manual switching: only
        // the selected page is in the hierarchy, so there is no
        // tab bar at all to leak. The appear/disappear hooks
        // (mic/camera/playback cleanup, pill hide/show) fire
        // exactly as with TabView.
        //
        // 1.4-1 (state): manual switching rebuilds the page, so
        // per-page @State would reset — TabView used to keep it.
        // The user-visible data state is therefore hoisted above
        // (see the @State block) and passed down as Bindings.
        // Transient UI state (sheets, focus, error lines) and
        // live session handles (dictation / ASR / TTS tasks, the
        // camera session's start/stop) stay local — sessions
        // still end on disappear, exactly as before. Item 13
        // (document page) still works: hiding the pill collapses
        // the inset to zero and the document gets the full height.
        ZStack {
            switch selection {
            case .translate:
                TranslateView(
                    inputText: $translateInputText,
                    direction: $translateDirection,
                    segments: $translateSegments,
                    lastTranslatedInput: $translateLastTranslatedInput,
                    isTranslating: $translateIsTranslating,
                    translationTask: $translateTranslationTask,
                    showingSettings: $translateShowingSettings
                )
            case .camera:
                LiveCameraView(
                    camera: cameraController,
                    translation: $cameraTranslation,
                    lastTranslatedText: $cameraLastTranslatedText,
                    isTranslating: $cameraIsTranslating,
                    pendingText: $cameraPendingText,
                    direction: $cameraDirection,
                    stillImage: $cameraStillImage
                )
            case .conversation:
                FaceToFaceView(
                    turns: $conversationTurns,
                    isWorking: $conversationIsWorking,
                    toggleTask: $conversationToggleTask,
                    pendingTranscript: $conversationPendingTranscript,
                    pendingSide: $conversationPendingSide,
                    topBubbleLanguage: $conversationTopBubbleLanguage,
                    bottomBubbleLanguage: $conversationBottomBubbleLanguage
                )
            }
        }
        // 1.4-2: the pill must NOT ride up with the keyboard — the
        // keyboard should cover it, like Apple's Translate (and
        // like the 1.1 ZStack overlay). safeAreaInset places the
        // pill in the bottom safe area, and the keyboard is part
        // of that safe area, so without this the pill floats above
        // the keyboard and covers the card (1.3 device shot,
        // 20:39). Must come before .safeAreaInset: it is the safe
        // area the inset is placed in. No-op when the keyboard is
        // down. The pages are unaffected in practice:
        // TranslateView is a top-anchored ScrollView with a
        // content-driven card, so the card stays put and only the
        // scroll view's bottom edge extends under the keyboard;
        // the other pages have no keyboard.
        .ignoresSafeArea(.keyboard)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Item 13: the document page hides the pill, so the
            // inset collapses with it and the document gets the
            // full height.
            if !pillNavState.isHidden {
                HStack {
                    Spacer()
                    pillNav
                    Spacer()
                }
                // Apple leaves ~22pt between the pill and the screen
                // bottom (clear of the home indicator); 20pt here.
                .padding(.bottom, 20)
            }
        }
        .environmentObject(pillNavState)
    }

    /// Floating pill nav: 翻译 / 相机 / 对话.
    ///
    /// D2 (Apple, 1.1 fix): the pill is narrow and centred — 264pt
    /// wide like Apple's (measured off the Apple home screenshot:
    /// pill 264pt wide, selected capsule ~93pt) — with three equal
    /// 84pt slots, so the selected capsule fits exactly over its
    /// own segment. The old shape (full-width HStack, each slot
    /// `.frame(maxWidth: .infinity)`, conversation
    /// `.layoutPriority(1)`) funnelled all spare width into the
    /// conversation slot: on 1.1 it ballooned to ~293pt, the camera
    /// slot was squeezed to the edge and clipped, and the translate
    /// slot collapsed to zero — "翻译" never showed. Fixed slot
    /// widths make that impossible; there is no layoutPriority
    /// left to fight over.
    private var pillNav: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases, id: \.self) { tab in
                Button {
                    selection = tab
                } label: {
                    VStack(spacing: 3) {
                        tabIcon(for: tab)
                        Text(tab.title)
                            .font(.caption2.weight(.semibold))
                    }
                    .frame(width: 84)
                    .padding(.vertical, 4)
                    .foregroundStyle(pillForeground(for: tab))
                    .background(
                        Capsule().fill(pillBackground(for: tab))
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
            }
        }
        .padding(6)
        .liquidGlass(in: Capsule())
        .overlay {
            Capsule().stroke(Color.secondary.opacity(0.15))
        }
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    /// G1: preview pill selected state — teal #0e9bb5 text/icon on a
    /// solid grey capsule (#e9e9ee light / #2c2c30 dark); unselected is
    /// grey #a7a7b1 (#63636c dark) with no background. Preview CSS:
    /// `.pillnav button.on { background: var(--seg-bg); color:
    /// var(--teal); font-weight: 600; }`. The later Liquid Glass
    /// `--glass-strong` override in the preview is deliberately NOT
    /// used: LiquidGlass.swift says never put glass on the selected
    /// pill item, and the brief for this batch says 青字灰底.
    /// Camera exception (preview `.screen.cam-mode`): over the dark
    /// camera feed the pill is white — selected white on
    /// rgba(255,255,255,0.22), unselected rgba(255,255,255,0.78).
    private var pillTeal: Color {
        Color(red: 0x0e / 255, green: 0x9b / 255, blue: 0xb5 / 255)
    }

    private var pillSelectedGrey: Color {
        colorScheme == .dark
            ? Color(red: 0x2c / 255, green: 0x2c / 255, blue: 0x30 / 255)
            : Color(red: 0xe9 / 255, green: 0xe9 / 255, blue: 0xee / 255)
    }

    private var pillUnselectedGrey: Color {
        colorScheme == .dark
            ? Color(red: 0x63 / 255, green: 0x63 / 255, blue: 0x6c / 255)
            : Color(red: 0xa7 / 255, green: 0xa7 / 255, blue: 0xb1 / 255)
    }

    private func pillForeground(for tab: Tab) -> Color {
        if selection == .camera {
            return Color.white.opacity(selection == tab ? 1 : 0.78)
        }
        return selection == tab ? pillTeal : pillUnselectedGrey
    }

    private func pillBackground(for tab: Tab) -> Color {
        guard selection == tab else { return Color.clear }
        if selection == .camera { return Color.white.opacity(0.22) }
        return pillSelectedGrey
    }

    /// D2: the translate tab icon is Apple's two overlapping speech
    /// bubbles — left bubble "A", right bubble "文" — drawn by hand
    /// (no SF Symbol draws it; the G2 "文A" text was a stopgap and
    /// read as plain text, not an icon). Sizes off the Apple home
    /// screenshot: the icon block is ~32pt wide, bubbles ~16x14pt,
    /// letters ~9pt bold. Each bubble has a small triangular tail
    /// (zoomed Apple screenshot: front bubble tail points down-left,
    /// back bubble tail points down-right — both tails hang off the
    /// bubbles' bottom edges). The bubbles take the pill foreground
    /// colour; the letters are knocked out with destinationOut so
    /// they stay legible in every pill state (teal on the grey
    /// selected capsule, grey on the white pill, white on the
    /// camera-mode glass). Tail triangles are filled with the same
    /// foreground colour and overlap their bubble, so the silhouette
    /// is one shape; they may poke 2pt past the 32x24 frame (SwiftUI
    /// does not clip), which is harmless — the slot is 84pt wide.
    private struct TranslateBubblesIcon: View {
        var body: some View {
            ZStack {
                // Back bubble (top-right, "文").
                RoundedRectangle(cornerRadius: 4)
                    .frame(width: 16, height: 14)
                    .offset(x: 6.5, y: -4)
                // Back bubble tail (down-right, off the bottom edge).
                Path { p in
                    p.move(to: CGPoint(x: 22, y: 13))
                    p.addLine(to: CGPoint(x: 28, y: 13))
                    p.addLine(to: CGPoint(x: 30, y: 19))
                    p.closeSubpath()
                }
                .frame(width: 32, height: 24)
                // Front bubble (bottom-left, "A").
                RoundedRectangle(cornerRadius: 4)
                    .frame(width: 16, height: 14)
                    .offset(x: -6.5, y: 4)
                // Front bubble tail (down-left, off the bottom edge).
                Path { p in
                    p.move(to: CGPoint(x: 4, y: 20))
                    p.addLine(to: CGPoint(x: 10, y: 20))
                    p.addLine(to: CGPoint(x: 1, y: 26))
                    p.closeSubpath()
                }
                .frame(width: 32, height: 24)
                Text("文")
                    .font(.system(size: 9, weight: .bold))
                    .blendMode(.destinationOut)
                    .offset(x: 6.5, y: -4)
                Text("A")
                    .font(.system(size: 9, weight: .bold))
                    .blendMode(.destinationOut)
                    .offset(x: -6.5, y: 4)
            }
            .frame(width: 32, height: 24)
            .compositingGroup()
        }
    }

    @ViewBuilder
    private func tabIcon(for tab: Tab) -> some View {
        Group {
            switch tab {
            case .translate: TranslateBubblesIcon()
            case .camera: Image(systemName: "camera")
            case .conversation: Image(systemName: "person.2.fill")
            }
        }
        .font(.system(size: tab.iconSize, weight: .semibold))
    }

    enum Tab: CaseIterable, Hashable {
        case translate, camera, conversation

        var title: String {
            switch self {
            case .translate: "翻译"
            case .camera: "相机"
            case .conversation: "对话"
            }
        }

        /// D2返修 (Apple, 1.1 fix): all three icons are the same
        /// size (20pt). Item 16's "做大一圈" (conversation 28pt) was
        /// a preview-era rule; Apple's pill uses uniform icons, and
        /// the 28pt icon is what made our capsule ~62pt vs Apple's
        /// ~47pt. Superseded by the Apple round.
        var iconSize: CGFloat { 20 }
    }
}

struct SettingsView: View {
    @State private var tone = SettingsStore().translationTone
    /// Item 3 (UI redesign): whether translation applies the glossary —
    /// moved here from the translate page. Defaults ON (see
    /// SettingsStore.applyGlossary).
    @State private var applyGlossary = SettingsStore().applyGlossary
    /// ST2 (audit): the three language switches also live at the
    /// top of Settings (preview 语言 section) — same store keys as
    /// the translate page's "…" card, so both stay in sync.
    @State private var playTranslation = SettingsStore().playTranslation
    @State private var autoTranslate = SettingsStore().autoTranslate
    @State private var detectLanguage = SettingsStore().detectLanguage
    @State private var showingModelPicker = false
    /// G (Apple round): the three big groups are collapsible and
    /// start collapsed. Plain @State — the expanded state is not
    /// remembered across page visits.
    @State private var modelExpanded = false
    @State private var qwenExpanded = false
    @State private var voiceExpanded = false
    @State private var voiceConfigured = false
    /// V1 (audit): the voice config form moved in from the deleted
    /// voice page — same fields, same keychain store.
    @State private var voiceAppIDField = ""
    @State private var voiceTokenField = ""
    @State private var voiceConfigMessage: String?
    @State private var voiceConfigIsError = false
    @State private var qwenConfigured = false
    /// S13: whether either DeepSeek profile has a key (one key
    /// covers both DeepSeek options).
    @State private var deepSeekConfigured = false
    /// S12: manual balance update — there is no console API to
    /// query the balance, so the user types the figure from the
    /// voice console and it is shown with its date.
    @State private var balanceInput = ""
    @State private var balanceSaved = false
    @State private var dashScopeKey = ""
    @State private var dashScopeSaved = false
    @State private var dashScopeError: String?
    @State private var dashScopeWorkspaceID = ""
    @State private var workspaceSaved = false
    @State private var providerKey = ""
    @State private var providerKeyConfigured = false
    @State private var providerKeySaved = false
    @State private var providerKeyError: String?
    /// Item 14 (UI redesign): voice choice / speed live in
    /// Settings now (the old voice tab is gone) — same
    /// VoiceSettings store as the voice page used, so both stay in
    /// sync. hasMyVoice drives the "我的声音" row's state text.
    @State private var speakerID = VoiceSettings().speakerID
    @State private var speechRate = VoiceSettings().speechRate
    @State private var hasMyVoice = false
    /// S6: a keychain read fault is not "not configured" — when set,
    /// the settings page says so instead of showing 未配置.
    @State private var keychainReadError: String?
    /// S25: a recorded seeding failure, shown at the top of Settings
    /// with a manual retry instead of leaving every screen to report
    /// missing Key / invalid URL.
    @State private var seedFailure: (message: String, date: Date)?
    @State private var seedRetryMessage: String?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \TransformHistory.timestamp, order: .reverse) private var historyItems: [TransformHistory]
    private let settings = SettingsStore()

    private var currentModelName: String {
        ModelCatalog.option(id: settings.selectedModelOptionID, voiceConfigured: voiceConfigured, qwenConfigured: qwenConfigured, deepSeekConfigured: deepSeekConfigured)?.name
            ?? "DeepSeek 日常"
    }

    /// G (Apple round): what the collapsed 模型 header shows —
    /// the current model name plus whether its API Key is
    /// configured. When Qwen-MT is selected there is no API Key
    /// row in this group (it uses the DashScope key below), so
    /// only the model name shows.
    private var modelHeaderStatus: String {
        if apiKeyProfileID != nil {
            return "\(currentModelName) · \(providerKeyConfigured ? "已配置" : "未配置")"
        }
        return currentModelName
    }

    /// SwiftData profile id backing the currently selected model option.
    /// Qwen-MT options use the DashScope key (see the Qwen-MT section
    /// below); every other profile uses its own key under
    /// `Zhiyin.ProviderAPIKey` (M1).
    private var currentProfileID: String? {
        ModelCatalog.option(id: settings.selectedModelOptionID, voiceConfigured: voiceConfigured, qwenConfigured: qwenConfigured, deepSeekConfigured: deepSeekConfigured)?.profileID
    }

    private var isCurrentModelQwenMT: Bool {
        guard let id = currentProfileID else { return false }
        return id == QwenMT.flashProfileID || id == QwenMT.plusProfileID
    }

    /// The profile id the API Key row saves under: the current
    /// non-Qwen profile, or the default DeepSeek profile when
    /// Qwen-MT is selected but no DeepSeek key exists yet. Without
    /// the second case the picker could never switch back to
    /// DeepSeek — needsKey options are not selectable, and the key
    /// row would be hidden behind the Qwen selection.
    private var apiKeyProfileID: String? {
        if let profileID = currentProfileID, !isCurrentModelQwenMT {
            return profileID
        }
        if !deepSeekConfigured {
            return RunseConstants.defaultProfileID
        }
        return nil
    }

    private func refreshProviderKeyStatus() {
        Task {
            // S13: keep the DeepSeek status in sync when the picker
            // closes (a key may have just been saved for it).
            // await may not sit on the right of ||, so each side
            // is awaited into a local first.
            let flashKey = await ProviderKeyStore.hasKey(profileID: RunseConstants.defaultProfileID)
            let proKey = await ProviderKeyStore.hasKey(profileID: RunseConstants.deepSeekProProfileID)
            deepSeekConfigured = flashKey || proKey
            if let profileID = apiKeyProfileID {
                do {
                    providerKeyConfigured = try await ProviderKeyStore.loadKeyThrowing(profileID: profileID) != nil
                    keychainReadError = nil
                } catch {
                    // S6: a keychain fault is not "not configured".
                    providerKeyConfigured = false
                    keychainReadError = "钥匙串读取失败：\(error.localizedDescription)"
                }
            } else {
                providerKeyConfigured = false
            }
        }
    }

    /// S6 (voice): throwing load — a keychain fault must surface as
    /// a read failure, not as "not configured". Run once in .task;
    /// a just-saved config flips the status row directly in
    /// saveVoiceConfig, no re-read needed.
    private func refreshVoiceStatus() async {
        do {
            voiceConfigured = try await VolcanoVoiceStore.loadThrowing() != nil
        } catch {
            voiceConfigured = false
            keychainReadError = "钥匙串读取失败：\(error.localizedDescription)"
        }
    }

    /// V1 (audit): voice config save — the old voice page's save,
    /// minus the streaming-client teardown (no client lives here).
    @MainActor
    private func saveVoiceConfig() async {
        let trimmedAppID = voiceAppIDField.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = voiceTokenField.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await VolcanoVoiceStore.save(VolcanoVoiceConfig(appID: trimmedAppID, accessToken: trimmedToken))
            voiceConfigured = true
            voiceTokenField = ""
            voiceConfigMessage = "已保存到钥匙串，只存这台手机。"
            voiceConfigIsError = false
        } catch {
            voiceConfigMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            voiceConfigIsError = true
        }
    }

    private var spend: SpendCalculator.Summary {
        SpendCalculator.summary(for: historyItems)
    }

    /// ST3 (audit): quota snapshot for the 额度 section — read
    /// fresh on every body evaluation (UserDefaults reads).
    private var quota: InterpretationQuotaStore.Snapshot {
        InterpretationQuotaStore().snapshot()
    }

    /// ST3 (audit): same balance text as InterpretationView —
    /// "¥X.XX（截至 yyyy-MM-dd）". A missing value reads as
    /// unknown (S12), never as a stale hardcoded figure.
    private func balanceDisplayText(balance: Double, asOf: Date?) -> String {
        var text = "¥" + String(format: "%.2f", balance)
        if let asOf {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            text += "（截至 " + formatter.string(from: asOf) + "）"
        }
        return text
    }

    var body: some View {
        Form {
            // S25: a failed first-launch seeding used to surface
            // only as "Key 未配置 / 地址无效" on every screen.
            if let seedFailure {
                Section("初始化失败") {
                    Text("启动时没能写入默认模型和模板（\(seedFailure.date.formatted(date: .abbreviated, time: .shortened))），各页面可能报 Key 未配置或地址无效。下次启动会自动再试，也可以现在重试。")
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Text(seedFailure.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("重试初始化") {
                        Task { @MainActor in
                            do {
                                try Bootstrap.seedDefaultsIfNeeded(context: modelContext)
                                BootstrapSeedStatus.clear()
                                self.seedFailure = nil
                                seedRetryMessage = "初始化成功，默认模型和模板已补齐。"
                            } catch {
                                BootstrapSeedStatus.record(error.localizedDescription)
                                self.seedFailure = BootstrapSeedStatus.load()
                                seedRetryMessage = nil
                            }
                        }
                    }
                    if let seedRetryMessage {
                        Text(seedRetryMessage)
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }
            }
            Section("语言") {
                Toggle("播放翻译", isOn: $playTranslation)
                    .onChange(of: playTranslation) { _, value in
                        settings.playTranslation = value
                    }
                Toggle("自动翻译", isOn: $autoTranslate)
                    .onChange(of: autoTranslate) { _, value in
                        settings.autoTranslate = value
                    }
                Toggle("检测语言", isOn: $detectLanguage)
                    .onChange(of: detectLanguage) { _, value in
                        settings.detectLanguage = value
                    }
            }

            Section("额度") {
                HStack {
                    Text("今日对话 / 连续模式")
                    Spacer()
                    Text("\(quota.liveSessionsToday) 次")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("今日连续模式用时")
                    Spacer()
                    Text(String(format: "%.1f 分钟", quota.liveMinutesToday))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("识别试用剩")
                    Spacer()
                    Text(String(format: "%.1f 小时", quota.asrMinutesRemaining / 60.0))
                        .foregroundStyle(quota.asrWarning ? .orange : .secondary)
                }
                HStack {
                    Text("合成试用剩")
                    Spacer()
                    Text("\(quota.ttsCharsRemaining) 字")
                        .foregroundStyle(quota.ttsWarning ? .orange : .secondary)
                }
                HStack {
                    Text("账户余额")
                    Spacer()
                    if let balance = quota.balanceYuan {
                        Text(balanceDisplayText(balance: balance, asOf: quota.balanceAsOf))
                            .foregroundStyle(balance < 5 ? .orange : .secondary)
                    } else {
                        Text("未知（2026-11-25 最后一次记录 ¥2.36）")
                            .foregroundStyle(.secondary)
                    }
                }
                // S12: the balance has no query API — update it by
                // hand from the voice console; it shows in the
                // 账户余额 row above, with the date it was entered.
                HStack {
                    Text("账户余额（元）")
                    TextField("如 2.36", text: $balanceInput)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                    Button("保存") {
                        if let value = Double(balanceInput.trimmingCharacters(in: .whitespaces)) {
                            InterpretationQuotaStore().setBalance(value)
                            balanceSaved = true
                            balanceInput = ""
                        }
                    }
                    .disabled(Double(balanceInput.trimmingCharacters(in: .whitespaces)) == nil)
                }
                if balanceSaved {
                    Text("余额已更新，账户余额行会显示这个数和今天的日期。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // ST9 (audit): the DeepSeek spend rows live here,
                // hidden until the first call — same as the preview's
                // spendRows (shown only when requests > 0).
                if spend.requests > 0 {
                    HStack {
                        Text("DeepSeek 调用")
                        Spacer()
                        Text("\(spend.requests) 次")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Token")
                        Spacer()
                        Text("\(spend.totalTokens)（输入 \(spend.promptTokens) / 输出 \(spend.completionTokens)）")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("估算花费")
                        Spacer()
                        Text("约 ¥\(String(format: "%.2f", spend.costYuan))")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("识别 20 小时、合成 20000 字试用到 2027-05-25；超量按量后付费，余额不足会停。连续模式进行中，左上角会显示预计消耗。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                // G (Apple round): collapsible, starts collapsed;
                // the header still shows the current model and
                // whether its API Key is configured.
                DisclosureGroup(isExpanded: $modelExpanded) {
                HStack {
                    Text("当前模型")
                    Spacer()
                    Text(currentModelName)
                        .foregroundStyle(.secondary)
                }
                Button {
                    showingModelPicker = true
                } label: {
                    HStack {
                        Text("选择模型")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.primary)
                }
                // M1: the app previously had no way to save a
                // DeepSeek key at all — only loads — so the main
                // model could never be called after install.
                if let profileID = apiKeyProfileID {
                    HStack {
                        Text("API Key")
                        Spacer()
                        Text(providerKeyConfigured ? "已配置" : "未配置")
                            .foregroundStyle(providerKeyConfigured ? .green : .orange)
                    }
                    SecureField(profileID == currentProfileID ? "粘贴当前模型的 API Key" : "粘贴 DeepSeek API Key（切回 DeepSeek 时用）", text: $providerKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存 Key") {
                        Task {
                            guard let key = ProviderKeyStore.normalized(providerKey) else { return }
                            do {
                                try await ProviderKeyStore.saveKey(key, profileID: profileID)
                                providerKeyConfigured = true
                                providerKeySaved = true
                                providerKeyError = nil
                                providerKey = ""
                            } catch {
                                providerKeyError = "保存失败：\(error.localizedDescription)"
                            }
                        }
                    }
                    .disabled(ProviderKeyStore.normalized(providerKey) == nil)
                    if providerKeySaved {
                        Text("已保存到钥匙串。Key 只存手机钥匙串，不进代码。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let providerKeyError {
                        Text(providerKeyError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if let keychainReadError {
                        Text(keychainReadError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if !providerKeyConfigured {
                        Text("没配 Key 时翻译会报“缺少 API Key”，先在这里粘贴保存。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if isCurrentModelQwenMT {
                    Text("Qwen-MT 用下面的 DashScope Key，不用在这里填。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                } label: {
                    HStack {
                        Text("模型")
                        Spacer()
                        if !modelExpanded {
                            Text(modelHeaderStatus)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                // G (Apple round): collapsible, starts collapsed;
                // the header still shows whether the DashScope Key
                // is configured.
                DisclosureGroup(isExpanded: $qwenExpanded) {
                HStack {
                    Text("DashScope Key")
                    Spacer()
                    Text(qwenConfigured ? "已配置" : "未配置")
                        .foregroundStyle(qwenConfigured ? .green : .orange)
                }
                if let keychainReadError {
                    Text(keychainReadError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                SecureField("粘贴 DashScope API Key", text: $dashScopeKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存 Key") {
                    Task {
                        let key = dashScopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !key.isEmpty else { return }
                        do {
                            try await DashScopeStore.saveKey(key)
                            qwenConfigured = true
                            dashScopeSaved = true
                            dashScopeError = nil
                            dashScopeKey = ""
                        } catch {
                            dashScopeError = "保存失败：\(error.localizedDescription)"
                        }
                    }
                }
                .disabled(dashScopeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if dashScopeSaved {
                    Text("已保存到钥匙串。DeepSeek 出错时，Qwen-MT 会自动顶上。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let dashScopeError {
                    Text(dashScopeError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                TextField("业务空间 ID（可选）", text: $dashScopeWorkspaceID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存业务空间 ID") {
                    Task {
                        do {
                            try await DashScopeStore.saveWorkspaceID(dashScopeWorkspaceID.trimmingCharacters(in: .whitespacesAndNewlines))
                            workspaceSaved = true
                        } catch {
                            dashScopeError = "保存失败：\(error.localizedDescription)"
                        }
                    }
                }
                if workspaceSaved {
                    Text("业务空间 ID 已保存到钥匙串。留空时用默认域名，一样能用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Qwen-MT 是备用翻译：DeepSeek 挂了它顶上，平时不用。Key 只存手机钥匙串，不进代码。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                } label: {
                    HStack {
                        Text("Qwen-MT 备用")
                        Spacer()
                        if !qwenExpanded {
                            Text("DashScope Key \(qwenConfigured ? "已配置" : "未配置")")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                // G (Apple round): collapsible, starts collapsed;
                // the header still shows whether 豆包语音 is
                // configured.
                DisclosureGroup(isExpanded: $voiceExpanded) {
                HStack {
                    Text("豆包语音")
                    Spacer()
                    Text(voiceConfigured ? "已配置" : "未配置")
                        .foregroundStyle(voiceConfigured ? .green : .orange)
                }
                if let keychainReadError {
                    Text(keychainReadError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                // V1 (audit): no standalone voice page anymore —
                // the config form lives here, as in the preview.
                TextField("AppID（火山语音控制台）", text: $voiceAppIDField)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Access Token", text: $voiceTokenField)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("保存语音配置") {
                    Task { await saveVoiceConfig() }
                }
                .disabled(voiceAppIDField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || voiceTokenField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let voiceConfigMessage {
                    Text(voiceConfigMessage)
                        .font(.footnote)
                        .foregroundStyle(voiceConfigIsError ? .red : .secondary)
                }
                Picker("声音", selection: $speakerID) {
                    Section("女声") {
                        ForEach(DoubaoSpeaker.all.filter { $0.gender == .female }) { speaker in
                            Text(speaker.name).tag(speaker.id)
                        }
                    }
                    Section("男声") {
                        ForEach(DoubaoSpeaker.all.filter { $0.gender == .male }) { speaker in
                            Text(speaker.name).tag(speaker.id)
                        }
                    }
                }
                .onChange(of: speakerID) { _, value in
                    var settings = VoiceSettings()
                    settings.speakerID = value
                }
                HStack {
                    Text("语速")
                    Slider(value: $speechRate, in: 0.5...2.0, step: 0.05)
                        .onChange(of: speechRate) { _, value in
                            var settings = VoiceSettings()
                            settings.speechRate = value
                        }
                    Text("×\(String(format: "%.2f", speechRate))")
                        .monospacedDigit()
                }
                Picker("语气模式", selection: $tone) {
                    ForEach(TranslationTone.allCases) { tone in
                        Text(tone.title).tag(tone)
                    }
                }
                .onChange(of: tone) { _, value in
                    settings.translationTone = value
                }
                // S16: the preview's "默认翻译语言" free-text field
                // is not added back — no screen ever read it (every
                // translation passes its target explicitly, and
                // PromptContext defaults to the constant), so
                // typing in it silently did nothing.
                } label: {
                    HStack {
                        Text("语音")
                        Spacer()
                        if !voiceExpanded {
                            Text("豆包语音 \(voiceConfigured ? "已配置" : "未配置")")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("我的声音") {
                NavigationLink {
                    MyVoiceView()
                } label: {
                    HStack {
                        Text("我的声音")
                        Spacer()
                        Text(hasMyVoice ? "已创建" : "未创建")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("录 10–30 秒就能复刻自己的声音，朗读和连续模式会优先用它。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("记录") {
                NavigationLink("历史记录") {
                    HistoryView()
                }
                NavigationLink("生词本") {
                    VocabView()
                }
                // Item 14: glossary lives in Settings now. The
                // editor shows the stored entries; candidates
                // (terms extracted from input text) only come from
                // the translate page, so here it is an empty list.
                NavigationLink("术语表") {
                    GlossaryEditorView(candidates: [])
                }
                // Item 3 (UI redesign): the "apply glossary"
                // switch moved here from the translate page.
                Toggle("翻译时应用术语表", isOn: $applyGlossary)
                    .onChange(of: applyGlossary) { _, value in
                        settings.applyGlossary = value
                    }
            }

        }
        // Item 14 (UI redesign): card-style Settings, Apple
        // style — rounded inset-grouped cards.
        .listStyle(.insetGrouped)
        .navigationTitle("设置")
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button("‹ 首页") { dismiss() }
            }
        }
        .sheet(isPresented: $showingModelPicker) {
            ModelPickerSheet()
        }
        .task {
            // ST7: whether a cloned voice exists drives the
            // "我的声音" row's state text.
            hasMyVoice = await QwenVoiceStore.loadVoiceID() != nil
            // S25: surface a recorded seeding failure, if any.
            seedFailure = BootstrapSeedStatus.load()
            // S6: throwing loads — a keychain fault must surface
            // as a read failure, not as "not configured".
            await refreshVoiceStatus()
            do {
                qwenConfigured = try await DashScopeStore.loadKeyThrowing() != nil
            } catch {
                qwenConfigured = false
                keychainReadError = "钥匙串读取失败：\(error.localizedDescription)"
            }
            // S13: one DeepSeek key covers both DeepSeek options.
            // await may not sit on the right of ||, so each side
            // is awaited into a local first.
            let flashKey = await ProviderKeyStore.hasKey(profileID: RunseConstants.defaultProfileID)
            let proKey = await ProviderKeyStore.hasKey(profileID: RunseConstants.deepSeekProProfileID)
            deepSeekConfigured = flashKey || proKey
            dashScopeWorkspaceID = await DashScopeStore.loadWorkspaceID() ?? ""
            refreshProviderKeyStatus()
        }
        .onAppear {
            // S15: refresh on every appear — after cloning or
            // deleting a voice in MyVoiceView and coming back, the
            // row state would otherwise stay stale until relaunch.
            Task { hasMyVoice = await QwenVoiceStore.loadVoiceID() != nil }
        }
        .onChange(of: showingModelPicker) { _, isShowing in
            if !isShowing { refreshProviderKeyStatus() }
        }
    }
}

struct HistoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \TransformHistory.timestamp, order: .reverse) private var items: [TransformHistory]
    @State private var searchText = ""

    private var filtered: [TransformHistory] {
        guard !searchText.isEmpty else { return items }
        return items.filter {
            $0.sourceExcerpt.localizedCaseInsensitiveContains(searchText)
                || $0.resultExcerpt.localizedCaseInsensitiveContains(searchText)
                || $0.providerName.localizedCaseInsensitiveContains(searchText)
                || $0.model.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            if filtered.isEmpty {
                ContentUnavailableView(
                    searchText.isEmpty ? "还没有记录" : "没有历史记录",
                    systemImage: "clock",
                    description: Text(searchText.isEmpty ? "在首页翻一段、或在对话页用一次连续模式，记录会自动存到这里。" : "没有匹配 “\(searchText)” 的记录。")
                )
            }
            ForEach(filtered) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.resultExcerpt)
                        .font(.body)
                    HStack(spacing: 0) {
                        Text(LocalizedStringKey(item.actionRawValue.capitalized))
                        Text(" · \(item.providerName) · \(item.model)")
                        if item.totalTokens > 0 {
                            Text(" · \(item.totalTokens) token")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                for offset in offsets {
                    modelContext.delete(filtered[offset])
                }
                try? modelContext.save()
            }
        }
        .navigationTitle("历史记录")
        .searchable(text: $searchText, prompt: "搜索历史")
        // HR3: export moves from the top-right corner to a bottom
        // "导出全部" button (preview); HR4: no clear button at all.
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                ShareLink(
                    item: HistoryExporter.text(for: items),
                    preview: SharePreview("历史记录", image: Image(systemName: "clock"))
                ) {
                    Label("导出全部", systemImage: "square.and.arrow.up")
                }
                .disabled(items.isEmpty)
            }
        }
    }
}
