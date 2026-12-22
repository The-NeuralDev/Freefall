import AppKit
import AVFoundation
import Dispatch
import Foundation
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

    @ObservationIgnored private let idleUnloadTimeoutSeconds: TimeInterval = 10 * 60
    @ObservationIgnored private let pressureUnloadCooldownSeconds: TimeInterval = 60
    @ObservationIgnored private var lastActivityAt = Date()
    @ObservationIgnored private var lastPressureUnloadAt = Date.distantPast
    @ObservationIgnored private var idleUnloadTask: Task<Void, Never>?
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

    func showOrb() {
        guard !neverShowFloatingOrb else { return }
        isOrbVisible = true
        orbPanel.show(appState: self)
    }

    func hideOrb() {
        isOrbVisible = false
        orbPanel.hide()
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
                    orbState = .error
                    return
                }
            }
            isSessionActive = true
            isMuted = false
            showOrb()
            await voice.startSession()
        }
    }

    func stopSession() {
        markActivity()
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

    func shutdown() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        stopSession()
        voice.sidecar.stop()
    }
}
