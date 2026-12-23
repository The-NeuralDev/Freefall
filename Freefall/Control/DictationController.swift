import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class DictationController {
    private(set) var isActive = false
    private(set) var targetAppName = ""
    private(set) var targetBundleID = ""
    private(set) var targetPID: pid_t = 0
    private(set) var phrasesTyped = 0

    @ObservationIgnored private var lastSpeechAt = Date()
    @ObservationIgnored private var unfocusedSince: Date?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var onAutoStop: ((String) -> Void)?

    private let silenceTimeoutSeconds: TimeInterval = 60
    private let unfocusedGraceSeconds: TimeInterval = 5

    var statusLabel: String {
        isActive ? "Dictating → \(targetAppName)" : ""
    }

    func start(
        app: NSRunningApplication,
        onAutoStop: @escaping (String) -> Void
    ) {
        stop()
        targetAppName = app.localizedName ?? "App"
        targetBundleID = app.bundleIdentifier ?? ""
        targetPID = app.processIdentifier
        phrasesTyped = 0
        lastSpeechAt = Date()
        unfocusedSince = nil
        self.onAutoStop = onAutoStop
        isActive = true

        monitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self, self.isActive else { return }
                self.checkGuards()
            }
        }
    }

    func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        isActive = false
        targetAppName = ""
        targetBundleID = ""
        targetPID = 0
        unfocusedSince = nil
        onAutoStop = nil
    }

    /// Handles a finalized STT phrase during Dictation Mode.
    /// Returns `true` if dictation should stay active, `false` if a stop command exited it.
    func handleFinalizedText(_ rawText: String) -> (stayedActive: Bool, logMessage: String) {
        guard isActive else { return (false, "") }
        lastSpeechAt = Date()

        let command = MacIntentRouter.parseDictationCommand(rawText)
        switch command {
        case .stop(let leading):
            if !leading.isEmpty {
                ActionExecutor.typeText(leading)
                phrasesTyped += 1
            }
            let app = targetAppName
            stop()
            return (false, "Dictation stopped by voice command (\(app)).")

        case .newLine(let leading):
            if !leading.isEmpty {
                ActionExecutor.typeText(leading)
                phrasesTyped += 1
            }
            ActionExecutor.pressReturn(count: 1)
            return (true, "Dictation: new line.")

        case .newParagraph(let leading):
            if !leading.isEmpty {
                ActionExecutor.typeText(leading)
                phrasesTyped += 1
            }
            ActionExecutor.pressReturn(count: 2)
            return (true, "Dictation: new paragraph.")

        case .typeText(let text):
            guard !text.isEmpty else { return (true, "") }
            if !AccessibilityPermissions.canPostEvents {
                stop()
                let pane = AccessibilityPermissions.settingsPaneName
                return (false, "Dictation stopped — Post Event (typing) permission is off. Enable full control in System Settings → Privacy & Security → \(pane).")
            }
            let ok = ActionExecutor.typeText(text + " ")
            if ok {
                phrasesTyped += 1
                return (true, "Dictated (\(targetAppName)): \(text)")
            }
            stop()
            return (false, "Dictation stopped — failed to type (check Accessibility / Post Event access).")
        }
    }

    private func checkGuards() {
        let now = Date()

        // Layer 4: Silence safety timeout (60s)
        if now.timeIntervalSince(lastSpeechAt) >= silenceTimeoutSeconds {
            let callback = onAutoStop
            stop()
            callback?("Dictation paused after 60s of silence.")
            return
        }

        // Layer 3: Context-aware pause if user switches away from target app for > 5s
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != targetPID,
           front.processIdentifier != ownPID {
            if let since = unfocusedSince {
                if now.timeIntervalSince(since) >= unfocusedGraceSeconds {
                    let app = targetAppName
                    let callback = onAutoStop
                    stop()
                    callback?("Dictation paused — switched away from \(app).")
                }
            } else {
                unfocusedSince = now
            }
        } else {
            unfocusedSince = nil
        }
    }
}
