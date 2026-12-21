import Foundation

/// Coordinates full-duplex AudioEngine (AEC + VAD + barge-in) with the local MLX Sidecar
/// across both Smart Uncensored and Ultra-Low-Latency Native Audio modes.
@MainActor
final class VoiceController {
    private weak var appState: AppState?
    let audioEngine = AudioEngine()
    let sidecar = SidecarSupervisor()

    private var activeTurnTask: Task<Void, Never>?
    private var activeRequestID: String?
    private var isGenerating = false

    func bind(to appState: AppState) {
        self.appState = appState

        audioEngine.onMetrics = { [weak appState] level, pitch, _ in
            guard let appState, appState.isSessionActive, !appState.isMuted else { return }
            appState.level = level
            appState.pitch = pitch
        }

        audioEngine.onDebugLog = { [weak self] msg in
            self?.sidecar.appendLog(msg)
        }

        audioEngine.onSpeechStarted = { [weak self] in
            guard let self, let appState = self.appState, appState.isSessionActive, !appState.isMuted else { return }
            self.sidecar.appendLog("VAD: speech started")
            if !self.isGenerating && !self.audioEngine.isPlayingAudio {
                appState.orbState = .listening
            }
        }

        audioEngine.onUtteranceCompleted = { [weak self] wavData in
            guard let self else { return }
            self.sidecar.appendLog("VAD: utterance captured (\(wavData.count / 1024) KB WAV)")
            self.handleUserAudio(wavData)
        }

        audioEngine.onBargeIn = { [weak self] in
            guard let self else { return }
            self.cancelActiveTurn()
            self.appState?.orbState = .listening
            self.sidecar.appendLog("Barge-in triggered — playback faded & generation cancelled.")
        }

        audioEngine.onPlaybackStateChanged = { [weak self] playing in
            guard let self, let appState = self.appState else { return }
            if playing {
                appState.orbState = .speaking
            } else if appState.isSessionActive && !appState.isMuted && !self.isGenerating {
                appState.orbState = .listening
            }
        }
    }

    func startSession() async {
        guard let appState else { return }
        guard sidecar.isVenvInstalled else {
            appState.statusMessage = "Tap Set Up Engine to prepare local voice."
            return
        }

        if sidecar.baseURL == nil {
            await sidecar.start()
        }
        guard sidecar.lastHealth?.ready == true else {
            appState.isSessionActive = false
            appState.hideOrb()
            appState.orbState = .idle
            return
        }

        audioEngine.vadThreshold = appState.vadThreshold
        audioEngine.endOfTurnSilenceMs = appState.endOfTurnSilenceMs
        audioEngine.isMuted = appState.isMuted

        do {
            try audioEngine.start()
        } catch {
            appState.isSessionActive = false
            appState.hideOrb()
            appState.statusMessage = error.localizedDescription
            appState.orbState = .error
            return
        }

        appState.orbState = appState.isMuted ? .muted : .listening
    }

    func stopSession() {
        cancelActiveTurn()
        audioEngine.stop()
        appState?.level = 0
        appState?.pitch = 0
        appState?.orbState = .idle
    }

    func switchMode(_ mode: VoiceMode) async {
        guard let appState else { return }
        // Stop live mic & orb immediately when changing model/mode settings.
        if appState.isSessionActive {
            appState.stopSession()
        } else {
            cancelActiveTurn()
            appState.hideOrb()
        }
        appState.voiceMode = mode
        if appState.selectedSection == .conversation {
            appState.selectedSection = .models
        }

        guard sidecar.connectionState.isReady || sidecar.lastHealth != nil else {
            sidecar.appendLog("Queued mode: \(mode.title) (will load when sidecar starts).")
            return
        }
        await ensureModeLoaded(mode)
    }

    func ensureModeLoaded(_ mode: VoiceMode) async {
        guard let appState else { return }
        if appState.isSessionActive {
            appState.stopSession()
        } else {
            cancelActiveTurn()
            appState.hideOrb()
        }

        if !sidecar.isVenvInstalled {
            await sidecar.runOneClickSetup()
            guard sidecar.isVenvInstalled else { return }
        }
        appState.isLoadingMode = true
        defer { appState.isLoadingMode = false }

        if appState.selectedSection == .conversation {
            appState.selectedSection = .models
        }
        if sidecar.baseURL == nil {
            await sidecar.start()
        }

        var payload: [String: String] = ["mode": mode.rawValue]
        if mode == .smartUncensored {
            payload["llm_model"] = appState.selectedLLMModel
            payload["tts_model"] = "mlx-community/Kokoro-82M-bf16"
            payload["stt_model"] = "mlx-community/parakeet-tdt-0.6b-v3"
        } else {
            payload["native_model"] = appState.selectedNativeModel
        }

        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = sidecar.authorizedRequest(path: "/v1/mode", method: "POST", body: body, timeout: 600) else {
            return
        }

        appState.statusMessage = "Loading \(mode.title)…"
        appState.orbState = .idle

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                _ = await sidecar.refreshHealth()
                appState.statusMessage = ""
                appState.orbState = .idle
                sidecar.appendLog("\(mode.title) loaded and ready.")
            } else {
                let errText = String(data: data, encoding: .utf8) ?? "Model load failed"
                appState.statusMessage = errText
                appState.orbState = .error
                sidecar.appendLog("ERROR loading \(mode.title): \(errText)")
            }
        } catch {
            appState.statusMessage = error.localizedDescription
            appState.orbState = .error
            sidecar.appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    func sendText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let appState else { return }

        guard sidecar.isVenvInstalled else {
            appState.messages.append(ChatMessage(role: .user, text: trimmed, mode: appState.voiceMode))
            appState.statusMessage = "Tap Set Up Engine to enable local replies."
            return
        }

        cancelActiveTurn()
        appState.messages.append(ChatMessage(role: .user, text: trimmed, mode: appState.voiceMode))
        startTurn(audioB64: nil, text: trimmed, isVoice: false)
    }

    func resetConversation() async {
        cancelActiveTurn()
        appState?.messages.removeAll()
        if let req = sidecar.authorizedRequest(path: "/v1/reset", method: "POST", timeout: 5) {
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    func cancelActiveTurn() {
        let reqID = activeRequestID
        activeRequestID = nil
        activeTurnTask?.cancel()
        activeTurnTask = nil
        isGenerating = false
        audioEngine.stopPlayback(fadeMs: 65)

        if let reqID, let req = sidecar.authorizedRequest(path: "/v1/cancel/\(reqID)", method: "POST", timeout: 3) {
            Task { _ = try? await URLSession.shared.data(for: req) }
        }
    }

    private func handleUserAudio(_ wavData: Data) {
        guard let appState, appState.isSessionActive, !appState.isMuted else { return }
        guard sidecar.isVenvInstalled else {
            appState.statusMessage = "Tap Set Up Engine to enable local replies."
            return
        }
        cancelActiveTurn()
        let b64 = wavData.base64EncodedString()
        startTurn(audioB64: b64, text: nil, isVoice: true)
    }

    private func startTurn(audioB64: String?, text: String?, isVoice: Bool) {
        guard let appState else { return }
        let mode = appState.voiceMode
        let requestID = UUID().uuidString
        activeRequestID = requestID
        isGenerating = true
        appState.orbState = .thinking
        appState.statusMessage = ""

        let assistantMsgID = UUID()
        var insertedAssistant = false
        var insertedUserFromVoice = !isVoice
        var firstAudioLatency: Double?

        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isGenerating = false
                if self.activeRequestID == requestID {
                    self.activeRequestID = nil
                }
                if !self.audioEngine.isPlayingAudio && self.appState?.isSessionActive == true && self.appState?.isMuted == false {
                    self.appState?.orbState = .listening
                }
            }

            if self.sidecar.baseURL == nil {
                await self.sidecar.start()
            }

            var payload: [String: Any] = [
                "request_id": requestID,
                "voice": appState.selectedVoiceID,
                "speed": Double(appState.speechSpeed),
                "system_prompt": appState.systemPrompt
            ]
            if let audioB64 { payload["audio_b64"] = audioB64 }
            if let text { payload["text"] = text }

            let path = (mode == .nativeAudio) ? "/v1/turn/native" : "/v1/turn/smart"
            guard let body = try? JSONSerialization.data(withJSONObject: payload),
                  let req = self.sidecar.authorizedRequest(path: path, method: "POST", body: body, timeout: 180) else {
                appState.statusMessage = "Sidecar is not running."
                appState.orbState = .error
                return
            }

            do {
                let (bytes, response) = try await URLSession.shared.bytes(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    appState.statusMessage = "Sidecar returned an HTTP error."
                    appState.orbState = .error
                    return
                }

                for try await line in bytes.lines {
                    guard !Task.isCancelled else { break }
                    guard line.hasPrefix("data: ") else { continue }
                    let jsonStr = String(line.dropFirst(6))
                    guard let data = jsonStr.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let type = obj["type"] as? String else { continue }

                    switch type {
                    case "status":
                        if let msg = obj["message"] as? String {
                            appState.statusMessage = msg
                        }

                    case "transcript":
                        let tx = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !insertedUserFromVoice && !tx.isEmpty {
                            insertedUserFromVoice = true
                            appState.messages.append(ChatMessage(role: .user, text: tx, mode: mode))
                        }

                    case "text_delta":
                        let delta = obj["text"] as? String ?? ""
                        guard !delta.isEmpty else { continue }
                        appState.statusMessage = ""
                        if !insertedAssistant {
                            insertedAssistant = true
                            appState.messages.append(
                                ChatMessage(id: assistantMsgID, role: .assistant, text: delta, firstAudioMs: firstAudioLatency, mode: mode)
                            )
                        } else if let idx = appState.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                            appState.messages[idx].text += delta
                        }

                    case "audio_pcm":
                        guard let pcmB64 = obj["pcm_b64"] as? String, !pcmB64.isEmpty else { continue }
                        let sr = obj["sample_rate"] as? Int ?? 24_000
                        if !self.audioEngine.isMuted {
                            appState.orbState = .speaking
                            self.audioEngine.enqueuePCM16(base64: pcmB64, sampleRate: sr)
                        }

                    case "metrics":
                        let stt = obj["stt_ms"] as? Double ?? 0
                        let ttft = obj["ttft_ms"] as? Double ?? 0
                        let firstAudio = obj["first_audio_ms"] as? Double ?? 0
                        let total = obj["total_ms"] as? Double ?? 0
                        let mem = obj["memory_mb"] as? Double ?? 0
                        firstAudioLatency = firstAudio > 0 ? firstAudio : nil
                        appState.metrics = LatencyMetrics(
                            mode: mode,
                            sttMs: stt,
                            ttftMs: ttft,
                            firstAudioMs: firstAudio,
                            totalMs: total,
                            memoryMB: mem
                        )
                        if let idx = appState.messages.firstIndex(where: { $0.id == assistantMsgID }), firstAudio > 0 {
                            appState.messages[idx].firstAudioMs = firstAudio
                        }

                    case "error":
                        if let msg = obj["message"] as? String {
                            appState.statusMessage = msg
                            appState.orbState = .error
                            self.sidecar.appendLog("Turn error: \(msg)")
                        }

                    case "done":
                        break

                    default:
                        break
                    }
                }
            } catch is CancellationError {
                // Expected during barge-in
            } catch {
                if !Task.isCancelled {
                    appState.statusMessage = error.localizedDescription
                    appState.orbState = .error
                    self.sidecar.appendLog("Stream error: \(error.localizedDescription)")
                }
            }
        }
    }
}
