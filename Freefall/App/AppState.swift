import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Dispatch
import Foundation
import IOKit.hid
import Observation

enum OnboardingStep: String, Codable {
    case welcome
    case permissions
    case ready
}

enum OrbVisualState: String, CaseIterable, Identifiable {
    case idle
    case listening
    case thinking
    case reasoning
    case toolCall
    case toolResult
    case speaking
    case waitingApproval
    case weaving
    case muted
    case error
    case done

    var id: String { rawValue }
}

@MainActor
@Observable
final class AppState {
    static let shared = AppState()

    var onboardingStep: OnboardingStep {
        didSet { UserDefaults.standard.set(onboardingStep.rawValue, forKey: Keys.onboardingStep) }
    }

    var selectedSection: AppSection = .conversation

    // Voice & model configuration (persisted)
    var selectedLLMModel: String {
        didSet { UserDefaults.standard.set(selectedLLMModel, forKey: Keys.llmModel) }
    }

    var selectedSTTModel: String {
        didSet { UserDefaults.standard.set(selectedSTTModel, forKey: Keys.sttModel) }
    }

    var selectedSTTLanguage: String {
        didSet { UserDefaults.standard.set(selectedSTTLanguage, forKey: Keys.sttLanguage) }
    }

    var selectedSTTDelayMs: Int {
        didSet { UserDefaults.standard.set(selectedSTTDelayMs, forKey: Keys.sttDelayMs) }
    }

    var selectedTTSModel: String {
        didSet { UserDefaults.standard.set(selectedTTSModel, forKey: Keys.ttsModel) }
    }

    var selectedVoiceID: String {
        didSet { UserDefaults.standard.set(selectedVoiceID, forKey: Keys.voiceID) }
    }

    var isNemotronSTTSelected: Bool {
        selectedSTTModel == STTModelOption.nemotronStreamingID
    }

    var activeSTTOption: STTModelOption {
        STTModelOption.option(for: selectedSTTModel)
    }

    var activeVoiceID: String {
        KokoroVoiceOption.option(for: selectedVoiceID).id
    }

    var activeVoiceOption: KokoroVoiceOption {
        KokoroVoiceOption.option(for: selectedVoiceID)
    }

    var activeTTSOption: TTSModelOption {
        TTSModelOption.option(for: selectedTTSModel)
    }

    var speechSpeed: Double {
        didSet { UserDefaults.standard.set(speechSpeed, forKey: Keys.speechSpeed) }
    }

    var systemPrompt: String {
        didSet { UserDefaults.standard.set(systemPrompt, forKey: Keys.systemPrompt) }
    }

    var vadThreshold: Float {
        didSet {
            UserDefaults.standard.set(vadThreshold, forKey: Keys.vadThreshold)
            voice.audioEngine.vadThreshold = vadThreshold
        }
    }

    var endOfTurnSilenceMs: Int {
        didSet {
            UserDefaults.standard.set(endOfTurnSilenceMs, forKey: Keys.endOfTurnSilenceMs)
            voice.audioEngine.endOfTurnSilenceMs = endOfTurnSilenceMs
        }
    }

    var mcpToolsEnabled: Bool {
        didSet { UserDefaults.standard.set(mcpToolsEnabled, forKey: Keys.mcpToolsEnabled) }
    }

    var neverShowFloatingOrb: Bool {
        didSet {
            UserDefaults.standard.set(neverShowFloatingOrb, forKey: Keys.neverShowFloatingOrb)
            if neverShowFloatingOrb {
                hideOrb()
            } else if isSessionActive {
                showOrb()
            }
        }
    }

    // Live session state
    var micAuthorized = false
    var accessibilityAuthorized = AccessibilityPermissions.isTrusted
    var postEventsAuthorized = AccessibilityPermissions.canPostEvents
    var isKillSwitchRunning = false
    var lastAXSnapshot: AXSnapshot?
    var isSessionActive = false
    var isMuted = false
    var isOrbVisible = false
    var isLoadingMode = false
    var isSetupConsentPresented = false
    var isModelsPopoverPresented = false

    var activeStackModelIDs: [String] {
        [
            selectedLLMModel,
            selectedSTTModel,
            selectedTTSModel
        ]
    }

    var hasMissingModels: Bool {
        activeStackModelIDs.contains { !voice.sidecar.inventoryItem(for: $0).downloaded }
    }

    var isEngineBusy: Bool {
        voice.sidecar.isSettingUp || voice.sidecar.lastHealth?.loading == true || isLoadingMode
    }

    var isConversationLocked: Bool {
        false
    }

    var orbState: OrbVisualState = .idle
    var pitch: Float = 0
    var level: Float = 0
    var statusMessage = ""
    var partialTranscript = ""
    var messages: [ChatMessage] = []
    var recentToolCalls: [ToolCallRecord] = []
    var metrics = LatencyMetrics()

    let hardware = HardwareSummary.detect()
    let orbPanel = OrbPanelController()
    let voice = VoiceController()
    let hotkey = GlobalHotkeyManager()
    let killSwitch = KillSwitchMonitor()
    let axSnapshot = AXSnapshotService()
    let dictation = DictationController()

    @ObservationIgnored private var becomeActiveObserver: NSObjectProtocol?
    @ObservationIgnored private let idleUnloadTimeoutSeconds: TimeInterval = 10 * 60
    @ObservationIgnored private let pressureUnloadCooldownSeconds: TimeInterval = 60
    @ObservationIgnored private var lastActivityAt = Date()
    @ObservationIgnored private var lastPressureUnloadAt = Date.distantPast
    @ObservationIgnored private var idleUnloadTask: Task<Void, Never>?
    @ObservationIgnored private var permissionPollTask: Task<Void, Never>?
    @ObservationIgnored private var didLogInitialPermissions = false
    @ObservationIgnored private var lastScrollDirection: String = "down"
    @ObservationIgnored private var lastRepeatableIntent: MacIntent?
    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?

    private enum Keys {
        static let onboardingStep = "freefall.onboardingStep"
        static let llmModel = "freefall.llmModel"
        static let sttModel = "freefall.sttModel"
        static let sttLanguage = "freefall.sttLanguage"
        static let sttDelayMs = "freefall.sttDelayMs"
        static let ttsModel = "freefall.ttsModel"
        static let voiceID = "freefall.voiceID"
        static let speechSpeed = "freefall.speechSpeed"
        static let systemPrompt = "freefall.systemPrompt.v3"
        static let vadThreshold = "freefall.vadThreshold.v2"
        static let endOfTurnSilenceMs = "freefall.endOfTurnSilenceMs"
        static let mcpToolsEnabled = "freefall.mcpToolsEnabled"
        static let neverShowFloatingOrb = "freefall.neverShowFloatingOrb"
    }

    static let defaultSystemPrompt =
        "You are Freefall, a sharp, friendly everyday voice assistant who happens to run locally on the user's Mac. " +
        "You can help with any topic—coding, learning, writing, ideas, everyday questions, and Mac tasks. " +
        "Talk like a real person in 1 to 3 relaxed, natural sentences using contractions, giving the answer directly first. " +
        "Never use robotic filler or disclaimers like 'I'm afraid', 'as a Mac voice companion', 'while I can't replace', " +
        "'if you want to know', or 'check a dedicated source'. " +
        "Never use markdown, bold text, colons, emojis, code blocks, or bulleted lists. " +
        "If a spoken word seems slightly misheard by speech recognition, clarify casually or answer the likely meaning. " +
        "Never guess or invent locations, timezones, live news, or facts not in tool results."

    private init() {
        let defaults = UserDefaults.standard

        onboardingStep = defaults.string(forKey: Keys.onboardingStep)
            .flatMap(OnboardingStep.init(rawValue:)) ?? .welcome

        let curatedLLM = LLMModelOption.defaults[0].id
        selectedLLMModel = curatedLLM
        defaults.set(curatedLLM, forKey: Keys.llmModel)

        let curatedSTT = STTModelOption.nemotronStreamingID
        selectedSTTModel = curatedSTT
        defaults.set(curatedSTT, forKey: Keys.sttModel)

        selectedSTTLanguage = defaults.string(forKey: Keys.sttLanguage)
            ?? "en-US"

        let savedDelay = defaults.integer(forKey: Keys.sttDelayMs)
        selectedSTTDelayMs = [80, 320, 560, 1120].contains(savedDelay) ? savedDelay : 320

        let curatedTTS = TTSModelOption.kokoroID
        selectedTTSModel = curatedTTS
        defaults.set(curatedTTS, forKey: Keys.ttsModel)

        let savedVoice = defaults.string(forKey: Keys.voiceID) ?? "af_heart"
        selectedVoiceID = KokoroVoiceOption.defaults.contains(where: { $0.id == savedVoice }) ? savedVoice : "af_heart"

        let savedSpeed = defaults.double(forKey: Keys.speechSpeed)
        speechSpeed = savedSpeed > 0 ? savedSpeed : 1.05

        systemPrompt = defaults.string(forKey: Keys.systemPrompt)
            ?? Self.defaultSystemPrompt

        let savedVAD = defaults.float(forKey: Keys.vadThreshold)
        vadThreshold = savedVAD > 0 ? savedVAD : 0.015

        let savedSilence = defaults.integer(forKey: Keys.endOfTurnSilenceMs)
        endOfTurnSilenceMs = savedSilence >= 250 ? savedSilence : 650

        if defaults.object(forKey: Keys.mcpToolsEnabled) == nil {
            mcpToolsEnabled = true
        } else {
            mcpToolsEnabled = defaults.bool(forKey: Keys.mcpToolsEnabled)
        }

        neverShowFloatingOrb = defaults.bool(forKey: Keys.neverShowFloatingOrb)

        voice.bind(to: self)
        refreshMicrophoneAuthorization()
        refreshAccessibilityAuthorization()
        startGlobalControls()
        startMemoryWatchdogs()
    }

    func refreshMicrophoneAuthorization() {
        micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    func requestMicrophoneAccess() async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        micAuthorized = granted
        return granted
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func completePermissions() {
        guard micAuthorized else { return }
        onboardingStep = .ready
    }

    func showOrb(animated: Bool = true) {
        guard !neverShowFloatingOrb else { return }
        isOrbVisible = true
        orbPanel.show(appState: self, animated: animated)
    }

    func hideOrb() {
        isOrbVisible = false
        orbPanel.hide()
    }

    func minimizeMainWindow() {
        for window in NSApp.windows {
            if orbPanel.owns(window) { continue }
            if window is NSPanel { continue }
            if !window.isVisible || window.isMiniaturized { continue }
            if !window.styleMask.contains(.miniaturizable) { continue }
            window.miniaturize(nil)
            break
        }
    }

    func toggleOrbVisibility() {
        if isOrbVisible {
            hideOrb()
        } else {
            showOrb()
        }
    }

    func makeReady() {
        guard !isEngineBusy else { return }
        markActivity()
        statusMessage = ""
        Task {
            if !voice.sidecar.isVenvInstalled {
                requestSetupConfirmation()
                return
            }
            await voice.ensureModelsLoaded()
            markActivity()
        }
    }

    func startSession() {
        guard micAuthorized else {
            statusMessage = "Microphone access is required."
            onboardingStep = .permissions
            return
        }
        guard !isSessionActive, !isEngineBusy else { return }
        markActivity()
        statusMessage = ""
        Task {
            if !voice.sidecar.isVenvInstalled {
                requestSetupConfirmation()
                return
            }
            if voice.sidecar.lastHealth?.ready != true {
                isLoadingMode = true
                orbState = .thinking
                await voice.ensureModelsLoaded()
                markActivity()
                guard voice.sidecar.lastHealth?.ready == true else {
                    isLoadingMode = false
                    orbState = .error
                    return
                }
            }
            // Wait for a silent, hidden "hello" warmup turn so the exact system+tools
            // KV prefix cache and Metal decode kernels are hot before minimizing & dropping the orb.
            isLoadingMode = true
            orbState = .thinking
            await voice.sendInternalWarmupHello()
            markActivity()
            isLoadingMode = false

            guard !Task.isCancelled, !isSessionActive, voice.sidecar.lastHealth?.ready == true else {
                return
            }

            isSessionActive = true
            isMuted = false
            minimizeMainWindow()
            showOrb(animated: true)
            await voice.startSession()
        }
    }

    func stopSession() {
        markActivity()
        if dictation.isActive {
            dictation.stop()
        }
        isSessionActive = false
        isMuted = false
        statusMessage = ""
        hideOrb()
        voice.stopSession()
    }

    func toggleSession() {
        if isSessionActive {
            stopSession()
        } else {
            startSession()
        }
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        voice.audioEngine.isMuted = muted
        if muted {
            if dictation.isActive {
                dictation.stop()
            }
            voice.cancelActiveTurn()
            orbState = .muted
            pitch = 0
            level = 0
        } else if isSessionActive {
            orbState = .listening
        }
    }

    func toggleMute() {
        setMuted(!isMuted)
    }

    func sendTextMessage(_ text: String) {
        markActivity()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if voice.sidecar.isVenvInstalled, voice.sidecar.lastHealth?.ready != true {
            guard !isEngineBusy else {
                statusMessage = "Models are loading — try again in a moment."
                return
            }
            Task {
                isLoadingMode = true
                orbState = .thinking
                await voice.ensureModelsLoaded()
                markActivity()
                guard voice.sidecar.lastHealth?.ready == true else {
                    orbState = .error
                    return
                }
                voice.sendText(trimmed)
            }
            return
        }
        voice.sendText(trimmed)
    }

    func resetConversation() {
        markActivity()
        Task {
            await voice.resetConversation()
        }
    }

    func copySetupCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(voice.sidecar.setupCommand, forType: .string)
        statusMessage = "Copied setup command to clipboard."
    }

    func requestSetupConfirmation() {
        guard !voice.sidecar.isSettingUp else { return }
        voice.sidecar.refreshLocalModelInventory()
        isSetupConsentPresented = true
    }

    func confirmAndRunSetup() {
        isSetupConsentPresented = false
        isModelsPopoverPresented = true
        Task {
            await setupEngineAndLoadModels()
        }
    }

    func setupEngineAndLoadModels() async {
        if isSessionActive { stopSession() }
        statusMessage = ""
        isModelsPopoverPresented = true
        let stackIDs = activeStackModelIDs
        await voice.sidecar.runOneClickSetup { [weak self] in
            guard let self else { return }
            let allDownloaded = await self.voice.sidecar.downloadModelsAndWait(stackIDs)
            guard allDownloaded else { return }
            await self.voice.ensureModelsLoaded()
        }
    }

    func markActivity() {
        lastActivityAt = Date()
    }

    private func startMemoryWatchdogs() {
        memoryPressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let event = source.data
            Task { @MainActor [weak self] in
                await self?.handleMemoryPressure(event)
            }
        }
        source.resume()
        memoryPressureSource = source

        idleUnloadTask?.cancel()
        idleUnloadTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                await self.checkIdleUnload()
            }
        }
    }

    private func hasLoadedModels() -> Bool {
        guard let health = voice.sidecar.lastHealth else { return false }
        return health.ready || !health.loadedModels.isEmpty
    }

    private func checkIdleUnload() async {
        guard !isSessionActive, !isEngineBusy, hasLoadedModels() else { return }
        guard Date().timeIntervalSince(lastActivityAt) >= idleUnloadTimeoutSeconds else { return }
        voice.sidecar.appendLog("Idle for \(Int(idleUnloadTimeoutSeconds / 60)) min — auto-unloading models to free RAM.")
        if await voice.sidecar.clearMemory() != nil {
            metrics.memoryMB = 0
        }
    }

    private func handleMemoryPressure(_ event: DispatchSource.MemoryPressureEvent) async {
        guard hasLoadedModels(), !isEngineBusy else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPressureUnloadAt) >= pressureUnloadCooldownSeconds else { return }

        if isSessionActive {
            if event.contains(.critical) {
                lastPressureUnloadAt = now
                statusMessage = "Low memory — consider stopping the session."
                voice.sidecar.appendLog("macOS memory pressure critical during active session.")
            }
            return
        }

        let level = event.contains(.critical) ? "critical" : "warning"
        lastPressureUnloadAt = now
        voice.sidecar.appendLog("macOS memory pressure (\(level)) — auto-unloading idle models.")
        if await voice.sidecar.clearMemory() != nil {
            metrics.memoryMB = 0
        }
    }

    func refreshAccessibilityAuthorization() {
        let axOK = AccessibilityPermissions.isTrusted
        let iohidState = AccessibilityPermissions.postEventAccessType
        let cgOK = CGPreflightPostEventAccess()
        let postOK = (iohidState == kIOHIDAccessTypeGranted) || cgOK
        applyPermissionSnapshot(axOK: axOK, postOK: postOK, iohidLabel: AccessibilityPermissions.postEventStatusLabel, cgOK: cgOK)
    }

    func refreshAccessibilityAuthorizationAsync() {
        Task.detached(priority: .utility) { [weak self] in
            let axOK = AXIsProcessTrusted()
            let iohidState = IOHIDCheckAccess(kIOHIDRequestTypePostEvent)
            let cgOK = CGPreflightPostEventAccess()
            let postOK = (iohidState == kIOHIDAccessTypeGranted) || cgOK
            let iohidLabel: String
            switch iohidState {
            case kIOHIDAccessTypeGranted: iohidLabel = "granted"
            case kIOHIDAccessTypeDenied: iohidLabel = "denied"
            default: iohidLabel = "unknown"
            }
            await MainActor.run {
                self?.applyPermissionSnapshot(axOK: axOK, postOK: postOK, iohidLabel: iohidLabel, cgOK: cgOK)
            }
        }
    }

    private func applyPermissionSnapshot(axOK: Bool, postOK: Bool, iohidLabel: String, cgOK: Bool) {
        let changed = !didLogInitialPermissions
            || axOK != accessibilityAuthorized
            || postOK != postEventsAuthorized
        didLogInitialPermissions = true
        accessibilityAuthorized = axOK
        postEventsAuthorized = postOK

        if axOK {
            startKillSwitchIfNeeded()
        } else {
            killSwitch.stop()
            isKillSwitchRunning = false
        }

        if changed {
            voice.sidecar.appendLog(
                "Permissions: AX=\(axOK) Typing=\(postOK) (iohid=\(iohidLabel), cg=\(cgOK))"
            )
            if axOK && postOK && statusMessage.localizedCaseInsensitiveContains("Post Event") {
                statusMessage = ""
            }
        }

        if axOK && postOK {
            stopPermissionWatcher()
        } else {
            startPermissionWatcherIfNeeded()
        }
    }

    func startPermissionWatcherIfNeeded() {
        guard permissionPollTask == nil, (!accessibilityAuthorized || !postEventsAuthorized) else { return }
        permissionPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { return }
                if self.accessibilityAuthorized && self.postEventsAuthorized {
                    self.permissionPollTask = nil
                    return
                }
                self.refreshAccessibilityAuthorizationAsync()
            }
        }
    }

    private func stopPermissionWatcher() {
        permissionPollTask?.cancel()
        permissionPollTask = nil
    }

    func requestAccessibilityAccess() {
        let granted = AccessibilityPermissions.requestAccess(prompt: true)
        refreshAccessibilityAuthorization()
        if !granted {
            AccessibilityPermissions.openSystemSettings()
            startPermissionWatcherIfNeeded()
        }
    }

    func inspectLastExternalAppAX() {
        refreshAccessibilityAuthorization()
        guard accessibilityAuthorized else {
            statusMessage = "Grant Accessibility access in System Settings to inspect apps."
            return
        }
        guard let snap = axSnapshot.captureLastExternalApp() else {
            statusMessage = "No target window available to inspect."
            return
        }
        lastAXSnapshot = snap
        voice.sidecar.appendLog(
            String(format: "AX snapshot: %@ (%d nodes in %.1f ms%@)", snap.appName, snap.nodes.count, snap.durationMs, snap.truncated ? ", truncated" : "")
        )
    }

    private func startGlobalControls() {
        hotkey.registerControlSpace { [weak self] in
            guard let self, self.onboardingStep == .ready else { return }
            self.toggleSession()
        }
        startKillSwitchIfNeeded()

        becomeActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshAccessibilityAuthorizationAsync()
            }
        }
        startPermissionWatcherIfNeeded()
    }

    private func startKillSwitchIfNeeded() {
        let started = killSwitch.startIfTrusted { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleKillSwitch()
            }
        }
        isKillSwitchRunning = started
    }

    /// Intercepts live dictation phrases and direct Mac-control commands so they execute
    /// immediately and silently (no LLM call, no TTS talk-back, no screenshots).
    /// Returns `true` if handled.
    func handleMacControlUtterance(_ text: String, isVoice: Bool) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // If already in Live Dictation Mode, route spoken audio straight into the focused editor.
        if isVoice && dictation.isActive {
            let result = dictation.handleFinalizedText(trimmed)
            if !result.logMessage.isEmpty {
                voice.sidecar.appendLog(result.logMessage)
            }
            if result.stayedActive {
                orbState = .listening
                statusMessage = dictation.statusLabel
            } else {
                orbState = isSessionActive ? .listening : .idle
                statusMessage = "Dictation stopped."
            }
            return true
        }

        guard let intent = MacIntentRouter.parse(trimmed) else {
            return false
        }

        if case .openApp(let name) = intent, !ActionExecutor.isKnownAppName(name) {
            return false
        }

        if case .repeatLast = intent {
            guard let previous = lastRepeatableIntent else { return false }
            voice.sidecar.appendLog("Mac control (silent): repeating last action.")
            executeMacIntent(previous, startMicIfNeeded: !isVoice)
            return true
        }

        executeMacIntent(intent, startMicIfNeeded: !isVoice)
        return true
    }

    private func executeMacIntent(_ intent: MacIntent, startMicIfNeeded: Bool) {
        markActivity()
        refreshAccessibilityAuthorization()

        Task { @MainActor [weak self] in
            guard let self else { return }
            switch intent {
            case .openApp(let name):
                self.statusMessage = "Opening \(name.capitalized)…"
                if let app = await ActionExecutor.openApp(named: name) {
                    self.axSnapshot.rememberExternalApp(app)
                    let display = app.localizedName ?? name.capitalized
                    self.statusMessage = "Opened \(display)."
                    self.voice.sidecar.appendLog("Mac control (silent): opened \(display).")
                } else {
                    self.statusMessage = "Couldn't find \(name)."
                    self.voice.sidecar.appendLog("Mac control: app not found (\(name)).")
                }

            case .openURL(let url, let appName, let label, let newTab):
                let (ok, detail) = await ActionExecutor.openURL(
                    url,
                    in: appName,
                    preferredBrowser: self.axSnapshot.lastExternalApp,
                    newTab: newTab
                )
                self.statusMessage = ok ? label : detail
                self.voice.sidecar.appendLog("Mac control (silent): \(detail)")

            case .openSearchResult(let index, let newTab):
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access to open search results."
                    self.voice.sidecar.appendLog("Mac control blocked (openSearchResult): Accessibility not trusted.")
                    return
                }
                let (ok, detail) = await ActionExecutor.openYouTubeSearchResult(
                    index: index,
                    preferredBrowser: self.axSnapshot.lastExternalApp,
                    newTab: newTab,
                    axSnapshot: self.axSnapshot
                )
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, result #\(index)): ok=\(ok) — \(detail)")

            case .scroll(let direction, let amount):
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access to scroll."
                    self.voice.sidecar.appendLog("Mac control blocked (scroll): Accessibility not trusted.")
                    return
                }
                if direction == "up" || direction == "down" {
                    self.lastScrollDirection = direction
                    self.lastRepeatableIntent = .scroll(direction: direction, amount: amount)
                }
                let (ok, detail) = await ActionExecutor.scroll(
                    direction: direction,
                    amount: amount,
                    in: nil,
                    fallback: self.axSnapshot.lastExternalApp
                )
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, scroll \(direction)): ok=\(ok) — \(detail)")

            case .scrollMore(let amount):
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access to scroll."
                    self.voice.sidecar.appendLog("Mac control blocked (scrollMore): Accessibility not trusted.")
                    return
                }
                let dir = self.lastScrollDirection
                self.lastRepeatableIntent = .scroll(direction: dir, amount: amount)
                let (ok, detail) = await ActionExecutor.scroll(
                    direction: dir,
                    amount: amount,
                    in: nil,
                    fallback: self.axSnapshot.lastExternalApp
                )
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, scroll more \(dir)): ok=\(ok) — \(detail)")

            case .repeatLast:
                break

            case .media(let action, let appName):
                guard self.accessibilityAuthorized || self.postEventsAuthorized else {
                    self.statusMessage = "Grant Accessibility access to control playback."
                    self.voice.sidecar.appendLog("Mac control blocked (media \(action)): permissions missing.")
                    return
                }
                if ["forward", "backward", "volume_up", "volume_down", "next", "previous"].contains(action) {
                    self.lastRepeatableIntent = .media(action: action, appName: appName)
                }
                let (ok, detail) = await ActionExecutor.controlMedia(
                    action: action,
                    appName: appName,
                    fallback: self.axSnapshot.lastExternalApp
                )
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, media \(action)): ok=\(ok) — \(detail)")

            case .window(let action, let appName):
                if ["next_tab", "prev_tab", "back", "forward"].contains(action) {
                    self.lastRepeatableIntent = .window(action: action, appName: appName)
                }
                let (ok, detail) = await ActionExecutor.controlWindow(
                    action: action,
                    appName: appName,
                    fallback: self.axSnapshot.lastExternalApp
                )
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, window \(action)): ok=\(ok) — \(detail)")

            case .clickLabel(let label):
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access to click buttons."
                    self.voice.sidecar.appendLog("Mac control blocked (clickLabel): Accessibility not trusted.")
                    return
                }
                let (ok, detail) = ActionExecutor.clickElement(id: nil, label: label, using: self.axSnapshot)
                self.statusMessage = detail
                self.voice.sidecar.appendLog("Mac control (silent, click \(label)): ok=\(ok) — \(detail)")

            case .shortcut(let keys, let appName, let label):
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access in Diagnostics to control apps."
                    self.voice.sidecar.appendLog("Mac control blocked (shortcut \(keys)): Accessibility not trusted (re-grant in System Settings after rebuild).")
                    return
                }
                let (ok, detail) = await ActionExecutor.performShortcut(
                    keys,
                    in: appName,
                    fallback: self.axSnapshot.lastExternalApp
                )
                self.statusMessage = ok ? detail : detail
                self.voice.sidecar.appendLog("Mac control (silent, \(label)): ok=\(ok) postEvents=\(AccessibilityPermissions.canPostEvents) — \(detail)")

            case .newNote:
                guard self.accessibilityAuthorized else {
                    self.statusMessage = "Grant Accessibility access to create a new note."
                    self.voice.sidecar.appendLog("Mac control blocked (new note): Accessibility not trusted (re-grant in System Settings after rebuild).")
                    return
                }
                self.statusMessage = "Creating new note…"
                guard let app = await ActionExecutor.openApp(named: "Notes") else {
                    self.statusMessage = "Couldn't open Notes."
                    return
                }
                self.axSnapshot.rememberExternalApp(app)
                let (ok, detail) = await ActionExecutor.performShortcut("cmd+n", in: "Notes", fallback: app)
                if ok {
                    try? await Task.sleep(for: .milliseconds(250))
                    _ = ActionExecutor.focusEditableArea(in: app)
                    self.statusMessage = "New note ready."
                    self.voice.sidecar.appendLog("Mac control (silent): new note ok=true postEvents=\(AccessibilityPermissions.canPostEvents) — \(detail)")
                } else if detail.lowercased().contains("disabled") {
                    let focused = ActionExecutor.focusEditableArea(in: app)
                    let msg = focused
                        ? "A blank note is already open and ready."
                        : detail
                    self.statusMessage = msg
                    self.voice.sidecar.appendLog("Mac control (silent): new note menu disabled, focusedEditable=\(focused) — \(msg)")
                } else {
                    self.statusMessage = detail
                    self.voice.sidecar.appendLog("Mac control (silent): new note ok=false postEvents=\(AccessibilityPermissions.canPostEvents) — \(detail)")
                }

            case .startDictation(let appName, let createNew):
                guard self.accessibilityAuthorized, self.postEventsAuthorized else {
                    let pane = AccessibilityPermissions.settingsPaneName
                    let msg = "Typing permission (Post Events) is off — enable full control for Freefall in System Settings → Privacy & Security → \(pane)."
                    self.statusMessage = msg
                    self.voice.sidecar.appendLog("Dictation blocked: accessibility=\(self.accessibilityAuthorized) postEvents=\(self.postEventsAuthorized).")
                    return
                }

                let targetApp: NSRunningApplication?
                if let appName {
                    self.statusMessage = "Opening \(appName.capitalized)…"
                    targetApp = await ActionExecutor.openApp(named: appName)
                    if let targetApp {
                        self.axSnapshot.rememberExternalApp(targetApp)
                    }
                } else {
                    targetApp = self.axSnapshot.lastExternalApp ?? NSWorkspace.shared.frontmostApplication
                    if let targetApp {
                        ActionExecutor.activate(app: targetApp)
                    }
                }

                guard let app = targetApp else {
                    self.statusMessage = "Couldn't find target app for dictation."
                    return
                }

                if createNew {
                    let (newOk, newDetail) = await ActionExecutor.performShortcut("cmd+n", in: nil, fallback: app)
                    self.voice.sidecar.appendLog("Dictation prep cmd+n: ok=\(newOk) — \(newDetail)")
                    try? await Task.sleep(for: .milliseconds(300))
                } else {
                    _ = await ActionExecutor.waitForFrontmost(app: app, timeoutMs: 450)
                }
                _ = ActionExecutor.focusEditableArea(in: app)

                self.dictation.start(app: app) { [weak self] reason in
                    guard let self else { return }
                    self.voice.sidecar.appendLog(reason)
                    self.statusMessage = reason
                    if self.isSessionActive && !self.isMuted {
                        self.orbState = .listening
                    } else {
                        self.orbState = .idle
                    }
                }

                let focusedRole = ActionExecutor.focusedRole(in: app) ?? "none"
                let hasTextFocus = ActionExecutor.isTextInputFocused(in: app)
                self.statusMessage = self.dictation.statusLabel
                self.orbState = .listening
                self.voice.sidecar.appendLog(
                    "Dictation started (silent) → \(app.localizedName ?? "App") [role=\(focusedRole) focused=\(hasTextFocus) postEvents=\(AccessibilityPermissions.canPostEvents)]. Say \"Freefall, stop typing\" or press Esc Esc to exit."
                )

                if startMicIfNeeded && !self.isSessionActive && self.micAuthorized && self.voice.sidecar.lastHealth?.ready == true {
                    self.isSessionActive = true
                    self.isMuted = false
                    self.showOrb()
                    await self.voice.startSession()
                }
            }
        }
    }

    /// Executes a `mac_*` tool requested by Gemma 4 E4B over SSE.
    /// Keeps Accessibility permission solely inside `Freefall.app` (never on the Python sidecar).
    func executeMacTool(name: String, arguments: [String: Any]) async -> (result: String, isError: Bool) {
        markActivity()
        refreshAccessibilityAuthorization()

        switch name {
        case "mac_open_app":
            guard let appName = arguments["app_name"] as? String, !appName.isEmpty else {
                return ("Missing app_name.", true)
            }
            if let app = await ActionExecutor.openApp(named: appName) {
                axSnapshot.rememberExternalApp(app)
                let display = app.localizedName ?? appName
                statusMessage = "Opened \(display)."
                voice.sidecar.appendLog("mac_open_app: \(display)")
                return ("Opened \(display).", false)
            }
            return ("Could not find app named \(appName).", true)

        case "mac_press_shortcut":
            guard accessibilityAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_press_shortcut): Accessibility not trusted (re-grant in System Settings after rebuild).")
                return ("Accessibility permission is not granted.", true)
            }
            guard let keys = arguments["keys"] as? String, !keys.isEmpty else {
                return ("Missing keys parameter.", true)
            }
            let appName = arguments["app_name"] as? String
            let (ok, detail) = await ActionExecutor.performShortcut(
                keys,
                in: appName,
                fallback: axSnapshot.lastExternalApp
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_press_shortcut: \(detail)")
            return (detail, !ok)

        case "mac_type_text":
            guard accessibilityAuthorized, postEventsAuthorized else {
                let pane = AccessibilityPermissions.settingsPaneName
                voice.sidecar.appendLog("Mac control blocked (mac_type_text): accessibility=\(accessibilityAuthorized) postEvents=\(postEventsAuthorized).")
                return ("Typing permission (Post Events) is not granted. Enable full control for Freefall in System Settings → Privacy & Security → \(pane).", true)
            }
            guard let text = arguments["text"] as? String, !text.isEmpty else {
                return ("Missing text parameter.", true)
            }
            let appName = arguments["app_name"] as? String
            let pressReturn = (arguments["press_return"] as? Bool) ?? false
            if let app = await ActionExecutor.focusTargetApp(named: appName, fallback: axSnapshot.lastExternalApp) {
                axSnapshot.rememberExternalApp(app)
                // Ensure caret lands inside an actual editable control (e.g. blank note body in Notes).
                let role = ActionExecutor.focusedRole(in: app) ?? ""
                let directInputs: Set<String> = ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"]
                if !directInputs.contains(role) {
                    _ = ActionExecutor.focusEditableArea(in: app)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            let ok = ActionExecutor.typeText(text)
            if ok && pressReturn {
                try? await Task.sleep(for: .milliseconds(30))
                ActionExecutor.pressReturn(count: 1)
            }
            let detail = ok ? "Typed \(text.count) characters." : "Failed to type text."
            statusMessage = detail
            voice.sidecar.appendLog("mac_type_text: \(detail)")
            return (detail, !ok)

        case "mac_open_url":
            guard let rawURL = arguments["url"] as? String, !rawURL.isEmpty else {
                return ("Missing url parameter.", true)
            }
            let appName = arguments["app_name"] as? String
            let newTab = (arguments["new_tab"] as? Bool) ?? false
            let (ok, detail) = await ActionExecutor.openURL(
                rawURL,
                in: appName,
                preferredBrowser: axSnapshot.lastExternalApp,
                newTab: newTab
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_open_url: \(detail)")
            return (detail, !ok)

        case "mac_open_search_result":
            guard accessibilityAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_open_search_result): Accessibility not trusted.")
                return ("Accessibility permission is not granted.", true)
            }
            let rawIdx = (arguments["index"] as? Int)
                ?? (arguments["index"] as? Double).map { Int($0) }
                ?? (arguments["index"] as? String).flatMap { Int($0) }
                ?? 1
            let newTab = (arguments["new_tab"] as? Bool) ?? false
            let (ok, detail) = await ActionExecutor.openYouTubeSearchResult(
                index: max(1, rawIdx),
                preferredBrowser: axSnapshot.lastExternalApp,
                newTab: newTab,
                axSnapshot: axSnapshot
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_open_search_result (#\(rawIdx)): ok=\(ok) — \(detail)")
            return (detail, !ok)

        case "mac_scroll":
            guard accessibilityAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_scroll): Accessibility not trusted.")
                return ("Accessibility permission is not granted.", true)
            }
            let direction = (arguments["direction"] as? String) ?? "down"
            let amount = arguments["amount"] as? String
            let appName = arguments["app_name"] as? String
            if direction == "up" || direction == "down" {
                lastScrollDirection = direction
                lastRepeatableIntent = .scroll(direction: direction, amount: amount)
            }
            let (ok, detail) = await ActionExecutor.scroll(
                direction: direction,
                amount: amount,
                in: appName,
                fallback: axSnapshot.lastExternalApp
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_scroll (\(direction), \(amount ?? "medium")): ok=\(ok) — \(detail)")
            return (detail, !ok)

        case "mac_media_control":
            guard accessibilityAuthorized || postEventsAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_media_control): permissions missing.")
                return ("Accessibility or Post Event permission is required to control media playback.", true)
            }
            guard let action = arguments["action"] as? String, !action.isEmpty else {
                return ("Missing action parameter.", true)
            }
            let appName = arguments["app_name"] as? String
            if ["forward", "backward", "volume_up", "volume_down", "next", "previous"].contains(action.lowercased()) {
                lastRepeatableIntent = .media(action: action, appName: appName)
            }
            let (ok, detail) = await ActionExecutor.controlMedia(
                action: action,
                appName: appName,
                fallback: axSnapshot.lastExternalApp
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_media_control (\(action)): ok=\(ok) — \(detail)")
            return (detail, !ok)

        case "mac_window_control":
            guard let action = arguments["action"] as? String, !action.isEmpty else {
                return ("Missing action parameter.", true)
            }
            let appName = arguments["app_name"] as? String
            if ["next_tab", "prev_tab", "back", "forward"].contains(action.lowercased()) {
                lastRepeatableIntent = .window(action: action, appName: appName)
            }
            let (ok, detail) = await ActionExecutor.controlWindow(
                action: action,
                appName: appName,
                fallback: axSnapshot.lastExternalApp
            )
            statusMessage = detail
            voice.sidecar.appendLog("mac_window_control (\(action)): ok=\(ok) — \(detail)")
            return (detail, !ok)

        case "mac_get_screen_elements":
            guard accessibilityAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_get_screen_elements): Accessibility not trusted (re-grant in System Settings after rebuild).")
                return ("Accessibility permission is not granted.", true)
            }
            if let appName = arguments["app_name"] as? String, !appName.isEmpty {
                _ = await ActionExecutor.focusTargetApp(named: appName, fallback: axSnapshot.lastExternalApp)
            }
            guard let snap = axSnapshot.captureLastExternalApp() else {
                return ("No accessible app window found.", true)
            }
            lastAXSnapshot = snap
            voice.sidecar.appendLog("mac_get_screen_elements: \(snap.appName) (\(snap.nodes.count) nodes)")
            return (snap.compactTree, false)

        case "mac_click_element":
            guard accessibilityAuthorized else {
                voice.sidecar.appendLog("Mac control blocked (mac_click_element): Accessibility not trusted (re-grant in System Settings after rebuild).")
                return ("Accessibility permission is not granted.", true)
            }
            let elID = arguments["element_id"] as? String
            let label = arguments["label"] as? String
            let (ok, detail) = ActionExecutor.clickElement(id: elID, label: label, using: axSnapshot)
            statusMessage = detail
            voice.sidecar.appendLog("mac_click_element: \(detail)")
            return (detail, !ok)

        case "mac_start_dictation":
            guard accessibilityAuthorized, postEventsAuthorized else {
                let pane = AccessibilityPermissions.settingsPaneName
                voice.sidecar.appendLog("Mac control blocked (mac_start_dictation): accessibility=\(accessibilityAuthorized) postEvents=\(postEventsAuthorized).")
                return ("Typing permission (Post Events) is not granted, so dictation was not started. Enable full control for Freefall in System Settings → Privacy & Security → \(pane).", true)
            }
            let appName = arguments["app_name"] as? String
            let createNew = (arguments["create_new"] as? Bool) ?? false
            let targetApp: NSRunningApplication?
            if let appName, !appName.isEmpty {
                targetApp = await ActionExecutor.openApp(named: appName)
                if let targetApp {
                    axSnapshot.rememberExternalApp(targetApp)
                }
            } else {
                targetApp = axSnapshot.lastExternalApp ?? NSWorkspace.shared.frontmostApplication
                if let targetApp {
                    ActionExecutor.activate(app: targetApp)
                }
            }
            guard let app = targetApp else {
                return ("Could not find target app for dictation.", true)
            }
            if createNew {
                let (newOk, newDetail) = await ActionExecutor.performShortcut("cmd+n", in: nil, fallback: app)
                voice.sidecar.appendLog("mac_start_dictation prep cmd+n: ok=\(newOk) — \(newDetail)")
                try? await Task.sleep(for: .milliseconds(300))
            } else {
                _ = await ActionExecutor.waitForFrontmost(app: app, timeoutMs: 450)
            }
            _ = ActionExecutor.focusEditableArea(in: app)
            dictation.start(app: app) { [weak self] reason in
                guard let self else { return }
                self.voice.sidecar.appendLog(reason)
                self.statusMessage = reason
                self.orbState = (self.isSessionActive && !self.isMuted) ? .listening : .idle
            }
            statusMessage = dictation.statusLabel
            orbState = .listening
            let display = app.localizedName ?? "App"
            voice.sidecar.appendLog("mac_start_dictation: Dictating → \(display)")
            return ("Started silent live dictation in \(display). Say 'Freefall, stop typing' or press Esc Esc to exit.", false)

        default:
            return ("Unknown mac control tool: \(name)", true)
        }
    }

    private func handleKillSwitch() {
        guard isSessionActive || voice.isGenerating || dictation.isActive else { return }
        voice.sidecar.appendLog("Kill switch (Esc Esc) triggered — stopping active session.")
        if dictation.isActive {
            dictation.stop()
        }
        if isSessionActive {
            stopSession()
        } else {
            voice.cancelActiveTurn()
            orbState = .idle
        }
        statusMessage = "Stopped."
    }

    func shutdown() {
        dictation.stop()
        hotkey.unregister()
        killSwitch.stop()
        isKillSwitchRunning = false
        axSnapshot.stopObserving()
        if let becomeActiveObserver {
            NotificationCenter.default.removeObserver(becomeActiveObserver)
            self.becomeActiveObserver = nil
        }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        stopPermissionWatcher()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        stopSession()
        voice.sidecar.stop()
    }
}
