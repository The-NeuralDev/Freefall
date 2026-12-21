import AppKit
import AVFoundation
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
    var voiceMode: VoiceMode {
        didSet { UserDefaults.standard.set(voiceMode.rawValue, forKey: Keys.voiceMode) }
    }

    var selectedLLMModel: String {
        didSet { UserDefaults.standard.set(selectedLLMModel, forKey: Keys.llmModel) }
    }

    var selectedNativeModel: String {
        didSet { UserDefaults.standard.set(selectedNativeModel, forKey: Keys.nativeModel) }
    }

    var selectedVoiceID: String {
        didSet { UserDefaults.standard.set(selectedVoiceID, forKey: Keys.voiceID) }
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

    var isUltraLowLatencyNativeAudioEnabled: Bool {
        get { voiceMode == .nativeAudio }
        set {
            let target: VoiceMode = newValue ? .nativeAudio : .smartUncensored
            guard target != voiceMode else { return }
            Task { await voice.switchMode(target) }
        }
    }

    // Live session state
    var micAuthorized = false
    var isSessionActive = false
    var isMuted = false
    var isOrbVisible = false
    var isLoadingMode = false

    var isEngineBusy: Bool {
        voice.sidecar.isSettingUp || voice.sidecar.lastHealth?.loading == true || isLoadingMode
    }

    var isConversationLocked: Bool {
        isEngineBusy
    }

    var orbState: OrbVisualState = .idle
    var pitch: Float = 0
    var level: Float = 0
    var statusMessage = ""
    var messages: [ChatMessage] = []
    var metrics = LatencyMetrics()

    let hardware = HardwareSummary.detect()
    let orbPanel = OrbPanelController()
    let voice = VoiceController()

    private enum Keys {
        static let onboardingStep = "freefall.onboardingStep"
        static let voiceMode = "freefall.voiceMode"
        static let llmModel = "freefall.llmModel"
        static let nativeModel = "freefall.nativeModel"
        static let voiceID = "freefall.voiceID"
        static let speechSpeed = "freefall.speechSpeed"
        static let systemPrompt = "freefall.systemPrompt"
        static let vadThreshold = "freefall.vadThreshold.v2"
        static let endOfTurnSilenceMs = "freefall.endOfTurnSilenceMs"
    }

    static let defaultSystemPrompt =
        "You are Freefall, a sharp, natural, unfiltered local voice companion on the user's Mac. " +
        "Respond directly in concise spoken English (1 to 3 sentences unless asked for more). " +
        "Use contractions and a calm conversational tone. Avoid markdown, bullet lists, and disclaimers."

    private init() {
        let defaults = UserDefaults.standard

        onboardingStep = defaults.string(forKey: Keys.onboardingStep)
            .flatMap(OnboardingStep.init(rawValue:)) ?? .welcome

        voiceMode = defaults.string(forKey: Keys.voiceMode)
            .flatMap(VoiceMode.init(rawValue:)) ?? .smartUncensored

        selectedLLMModel = defaults.string(forKey: Keys.llmModel)
            ?? LLMModelOption.defaults[0].id

        selectedNativeModel = defaults.string(forKey: Keys.nativeModel)
            ?? NativeModelOption.defaults[0].id

        selectedVoiceID = defaults.string(forKey: Keys.voiceID)
            ?? "af_heart"

        let savedSpeed = defaults.double(forKey: Keys.speechSpeed)
        speechSpeed = savedSpeed > 0 ? savedSpeed : 1.05

        systemPrompt = defaults.string(forKey: Keys.systemPrompt)
            ?? Self.defaultSystemPrompt

        let savedVAD = defaults.float(forKey: Keys.vadThreshold)
        vadThreshold = savedVAD > 0 ? savedVAD : 0.015

        let savedSilence = defaults.integer(forKey: Keys.endOfTurnSilenceMs)
        endOfTurnSilenceMs = savedSilence >= 250 ? savedSilence : 650

        voice.bind(to: self)
        refreshMicrophoneAuthorization()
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

    func startSession() {
        guard micAuthorized else {
            statusMessage = "Microphone access is required."
            onboardingStep = .permissions
            return
        }
        guard !isSessionActive, !isEngineBusy else { return }
        statusMessage = ""
        Task {
            if !voice.sidecar.isVenvInstalled {
                selectedSection = .models
                await setupEngineAndLoadActiveMode()
                guard voice.sidecar.lastHealth?.ready == true else { return }
            }
            if voice.sidecar.lastHealth?.ready != true {
                selectedSection = .models
                await voice.ensureModeLoaded(voiceMode)
                guard voice.sidecar.lastHealth?.ready == true else { return }
            }
            isSessionActive = true
            isMuted = false
            showOrb()
            await voice.startSession()
        }
    }

    func stopSession() {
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
        voice.sendText(text)
    }

    func resetConversation() {
        Task {
            await voice.resetConversation()
        }
    }

    func copySetupCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(voice.sidecar.setupCommand, forType: .string)
        statusMessage = "Copied setup command to clipboard."
    }

    func setupEngineAndLoadActiveMode() async {
        if isSessionActive { stopSession() }
        statusMessage = ""
        await voice.sidecar.runOneClickSetup { [weak self] in
            guard let self else { return }
            await self.voice.ensureModeLoaded(self.voiceMode)
        }
    }

    func shutdown() {
        stopSession()
        voice.sidecar.stop()
    }
}
