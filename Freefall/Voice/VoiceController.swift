import AppKit
import Foundation

/// Coordinates full-duplex AudioEngine (AEC + VAD + barge-in) with the local MLX Sidecar
/// using the curated local stack (Nemotron 3.5 Streaming STT → Gemma 4 E4B LLM → Kokoro-82M-bf16 TTS).
@MainActor
final class VoiceController {
    private weak var appState: AppState?
    let audioEngine = AudioEngine()
    let sidecar = SidecarSupervisor()

    private var activeTurnTask: Task<Void, Never>?
    private var activeRequestID: String?
    private(set) var isGenerating = false

    // Live Nemotron streaming STT state
    private var streamID: String?
    private var streamPendingSamples: [Float] = []
    private var streamQueue: [[Float]] = []
    private var streamFinishing = false
    private var streamHasQueuedFirst = false
    private var streamWorkerTask: Task<Void, Never>?
    private var streamSignal: AsyncStream<Void>.Continuation?

    private var isLiveSTTActive: Bool {
        guard let appState else { return false }
        return appState.isNemotronSTTSelected
            && sidecar.lastHealth?.sttModel == STTModelOption.nemotronStreamingID
    }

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
            let useLive = self.isLiveSTTActive
            self.audioEngine.emitWAVOnUtteranceEnd = !useLive
            if useLive {
                self.beginLiveSTTStream()
            }
        }

        audioEngine.onSpeechFrame = { [weak self] samples in
            guard let self, self.streamID != nil, !self.streamFinishing else { return }
            self.enqueueLiveSTTSamples(samples)
        }

        audioEngine.onSpeechEnded = { [weak self] in
            guard let self, self.streamID != nil else { return }
            self.finishLiveSTTStream()
        }

        audioEngine.onUtteranceCompleted = { [weak self] wavData in
            guard let self, !self.isLiveSTTActive else { return }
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
        audioEngine.emitWAVOnUtteranceEnd = !isLiveSTTActive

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
        appState?.partialTranscript = ""
        appState?.orbState = .idle
    }

    func ensureModelsLoaded() async {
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

        if sidecar.baseURL == nil {
            await sidecar.start()
        }

        await sidecar.refreshModelInventory()
        let missing = appState.activeStackModelIDs.filter { !sidecar.inventoryItem(for: $0).downloaded }
        if !missing.isEmpty {
            appState.statusMessage = ""
            appState.orbState = .thinking
            sidecar.appendLog("Auto-downloading \(missing.count) missing model(s) before loading…")
            let ok = await sidecar.downloadModelsAndWait(missing)
            guard ok else {
                let firstErr = missing.compactMap { id -> String? in
                    let err = sidecar.inventoryItem(for: id).error
                    return err.isEmpty ? nil : err
                }.first ?? "Failed to download required model(s)."
                appState.statusMessage = firstErr
                appState.orbState = .error
                return
            }
        }

        appState.refreshAccessibilityAuthorization()
        let payload: [String: Any] = [
            "llm_model": appState.selectedLLMModel,
            "tts_model": appState.selectedTTSModel,
            "stt_model": appState.selectedSTTModel,
            "system_prompt": appState.systemPrompt,
            "voice": appState.activeVoiceID,
            "enable_tools": appState.mcpToolsEnabled,
            "enable_mac_control": appState.accessibilityAuthorized,
            "stt_language": appState.selectedSTTLanguage,
            "stt_delay_ms": appState.selectedSTTDelayMs
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = sidecar.authorizedRequest(path: "/v1/mode", method: "POST", body: body, timeout: 600) else {
            return
        }

        appState.statusMessage = ""
        appState.orbState = .thinking

        // Poll /v1/health so the inline loading animation reflects each load & warmup stage live.
        let pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self, !Task.isCancelled else { break }
                _ = await self.sidecar.refreshHealth()
            }
        }
        defer { pollTask.cancel() }

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                _ = await sidecar.refreshHealth()
                appState.statusMessage = ""
                appState.orbState = .idle
                sidecar.appendLog("Smart Uncensored stack loaded and ready.")
            } else {
                let errText: String
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = obj["error"] as? String, !msg.isEmpty {
                    errText = msg
                } else {
                    errText = String(data: data, encoding: .utf8) ?? "Model load failed"
                }
                appState.statusMessage = errText
                appState.orbState = .error
                sidecar.appendLog("ERROR loading stack: \(errText)")
            }
        } catch {
            appState.statusMessage = error.localizedDescription
            appState.orbState = .error
            sidecar.appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    /// Sends a silent, hidden "hello" turn to warm up the exact system+tools KV prefix cache
    /// and Metal decode kernels before minimizing the main window and dropping the orb in.
    func sendInternalWarmupHello() async {
        guard let appState, sidecar.lastHealth?.ready == true, !Task.isCancelled else { return }
        appState.refreshAccessibilityAuthorization()

        let requestID = "warmup-\(UUID().uuidString)"
        let payload: [String: Any] = [
            "request_id": requestID,
            "text": "hello",
            "voice": appState.activeVoiceID,
            "speed": Double(appState.speechSpeed),
            "stt_language": appState.selectedSTTLanguage,
            "stt_delay_ms": appState.selectedSTTDelayMs,
            "system_prompt": appState.systemPrompt,
            "max_tokens": 16,
            "enable_tools": appState.mcpToolsEnabled,
            "enable_mac_control": appState.accessibilityAuthorized,
            "internal_warmup": true
        ]

        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = sidecar.authorizedRequest(path: "/v1/turn/smart", method: "POST", body: body, timeout: 25) else {
            return
        }

        let started = ContinuousClock.now
        sidecar.appendLog("Internal hello warmup started…")

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                sidecar.appendLog("Internal hello warmup skipped (HTTP error).")
                return
            }

            for try await line in bytes.lines {
                guard !Task.isCancelled else { break }
                guard line.hasPrefix("data: ") else { continue }
                let jsonStr = String(line.dropFirst(6))
                guard let data = jsonStr.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = obj["type"] as? String else {
                    continue
                }
                if type == "done" {
                    break
                }
            }

            let elapsed = ContinuousClock.now - started
            let ms = Int(Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15)
            sidecar.appendLog("Internal hello warmup complete (\(ms) ms).")
        } catch {
            sidecar.appendLog("Internal hello warmup skipped: \(error.localizedDescription)")
        }
    }

    func sendText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let appState else { return }

        guard sidecar.isVenvInstalled else {
            appState.messages.append(ChatMessage(role: .user, text: trimmed))
            appState.statusMessage = "Tap Set Up Engine to enable local replies."
            return
        }

        cancelActiveTurn()
        if appState.handleMacControlUtterance(trimmed, isVoice: false) {
            appState.messages.append(ChatMessage(role: .user, text: trimmed))
            return
        }
        appState.messages.append(ChatMessage(role: .user, text: trimmed))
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
        cancelLiveSTTStream()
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

    // MARK: - Live Nemotron Streaming STT

    private func beginLiveSTTStream() {
        cancelLiveSTTStream()
        guard let appState else { return }
        let sid = UUID().uuidString
        streamID = sid
        streamPendingSamples.removeAll(keepingCapacity: true)
        streamQueue.removeAll(keepingCapacity: true)
        streamFinishing = false
        streamHasQueuedFirst = false
        appState.partialTranscript = ""

        let language = appState.selectedSTTLanguage
        let delayMs = appState.selectedSTTDelayMs

        var signalContinuation: AsyncStream<Void>.Continuation?
        let signals = AsyncStream<Void> { cont in
            signalContinuation = cont
        }
        streamSignal = signalContinuation

        streamWorkerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let startBody = try? JSONSerialization.data(withJSONObject: [
                "request_id": sid,
                "language": language,
                "delay_ms": delayMs
            ])
            guard let startBody,
                  let startReq = self.sidecar.authorizedRequest(path: "/v1/stt/stream/start", method: "POST", body: startBody, timeout: 10) else {
                self.streamID = nil
                return
            }

            do {
                let (data, resp) = try await URLSession.shared.data(for: startReq)
                guard !Task.isCancelled, self.streamID == sid else { return }
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["streaming"] as? Bool) == true else {
                    self.sidecar.appendLog("Streaming STT unavailable; falling back.")
                    self.streamID = nil
                    return
                }
            } catch {
                if !Task.isCancelled {
                    self.sidecar.appendLog("STT stream start failed: \(error.localizedDescription)")
                }
                if self.streamID == sid { self.streamID = nil }
                return
            }

            let drain: () async -> Void = { @MainActor [weak self] in
                guard let self else { return }
                while !self.streamQueue.isEmpty {
                    guard !Task.isCancelled, self.streamID == sid else { return }
                    let chunk = self.streamQueue.removeFirst()
                    await self.sendStreamChunk(sid: sid, samples: chunk)
                }
            }

            await drain()
            for await _ in signals {
                guard !Task.isCancelled, self.streamID == sid else { return }
                await drain()
                if self.streamFinishing && self.streamQueue.isEmpty {
                    break
                }
            }

            guard !Task.isCancelled, self.streamID == sid, self.streamFinishing else { return }
            await self.completeLiveSTTStream(sid: sid)
        }
    }

    private func enqueueLiveSTTSamples(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        streamPendingSamples.append(contentsOf: samples)
        // Send initial pre-roll quickly; batch subsequent frames to ~240 ms (3840 samples @ 16 kHz)
        let threshold = streamHasQueuedFirst ? 3840 : 1280
        if streamPendingSamples.count >= threshold {
            streamHasQueuedFirst = true
            streamQueue.append(streamPendingSamples)
            streamPendingSamples.removeAll(keepingCapacity: true)
            streamSignal?.yield(())
        }
    }

    private func finishLiveSTTStream() {
        guard streamID != nil, !streamFinishing else { return }
        if !streamPendingSamples.isEmpty {
            streamQueue.append(streamPendingSamples)
            streamPendingSamples.removeAll(keepingCapacity: true)
        }
        streamFinishing = true
        streamSignal?.yield(())
        streamSignal?.finish()
    }

    private func sendStreamChunk(sid: String, samples: [Float]) async {
        let pcmB64 = Self.encodePCM16Base64(samples)
        guard !pcmB64.isEmpty else { return }
        let payload: [String: Any] = [
            "request_id": sid,
            "pcm_b64": pcmB64,
            "sample_rate": 16_000,
            "format": "int16"
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let req = sidecar.authorizedRequest(path: "/v1/stt/stream/chunk", method: "POST", body: body, timeout: 15) else {
            return
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard !Task.isCancelled, streamID == sid,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                appState?.partialTranscript = trimmed
            }
        } catch {
            // Transient chunk error ignored; finish will still flush buffered frames.
        }
    }

    private func completeLiveSTTStream(sid: String) async {
        let payload: [String: Any] = ["request_id": sid]
        var finalText = appState?.partialTranscript ?? ""
        var flushMs: Double = 0
        if let body = try? JSONSerialization.data(withJSONObject: payload),
           let req = sidecar.authorizedRequest(path: "/v1/stt/stream/finish", method: "POST", body: body, timeout: 20) {
            if let (data, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse, http.statusCode == 200,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let text = obj["text"] as? String {
                    finalText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                flushMs = obj["stt_ms"] as? Double ?? 0
            }
        }

        guard streamID == sid else { return }
        streamID = nil
        streamFinishing = false
        streamWorkerTask = nil
        streamSignal = nil
        appState?.partialTranscript = ""

        guard !finalText.isEmpty, let appState, appState.isSessionActive, !appState.isMuted else { return }
        cancelActiveTurn()
        sidecar.appendLog("Nemotron stream finalized (\(Int(round(flushMs))) ms flush): \(finalText)")
        appState.metrics.sttMs = flushMs
        if appState.handleMacControlUtterance(finalText, isVoice: true) {
            return
        }
        appState.messages.append(ChatMessage(role: .user, text: finalText))
        startTurn(audioB64: nil, text: finalText, isVoice: true, precomputedSttMs: flushMs)
    }

    private func cancelLiveSTTStream() {
        let sid = streamID
        streamID = nil
        streamFinishing = false
        streamHasQueuedFirst = false
        streamPendingSamples.removeAll(keepingCapacity: true)
        streamQueue.removeAll(keepingCapacity: true)
        streamSignal?.finish()
        streamSignal = nil
        streamWorkerTask?.cancel()
        streamWorkerTask = nil
        appState?.partialTranscript = ""

        if let sid, let req = sidecar.authorizedRequest(path: "/v1/stt/stream/cancel/\(sid)", method: "POST", timeout: 3) {
            Task { _ = try? await URLSession.shared.data(for: req) }
        }
    }

    private nonisolated static func encodePCM16Base64(_ samples: [Float]) -> String {
        guard !samples.isEmpty else { return "" }
        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm[i] = Int16(clamped * 32767.0).littleEndian
        }
        return pcm.withUnsafeBytes { Data($0).base64EncodedString() }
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

    private func startTurn(audioB64: String?, text: String?, isVoice: Bool, precomputedSttMs: Double = 0) {
        guard let appState else { return }
        let requestID = UUID().uuidString
        activeRequestID = requestID
        isGenerating = true
        appState.orbState = .thinking
        appState.statusMessage = ""

        let assistantMsgID = UUID()
        var insertedAssistant = false
        var insertedUserFromVoice = !isVoice || (audioB64 == nil && text != nil)
        var firstAudioLatency: Double?
        var turnToolCalls: [ToolCallRecord] = []

        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeRequestID == requestID {
                    self.isGenerating = false
                    self.activeRequestID = nil
                    if !self.audioEngine.isPlayingAudio && self.appState?.isSessionActive == true && self.appState?.isMuted == false {
                        self.appState?.orbState = .listening
                    }
                }
            }

            if self.sidecar.baseURL == nil {
                await self.sidecar.start()
            }

            appState.refreshAccessibilityAuthorization()
            var screenContext: String?
            if appState.accessibilityAuthorized {
                let snap = await appState.axSnapshot.captureScreenContextAsync()
                screenContext = snap.context
                if let ctx = snap.context {
                    self.sidecar.appendLog(
                        String(format: "Screen context: %@ (%d chars, %.0f ms)", snap.appName, ctx.count, snap.durationMs)
                    )
                }
            }
            self.sidecar.appendLog(
                "Turn start: tools=\(appState.mcpToolsEnabled) mac_control=\(appState.accessibilityAuthorized) lastApp=\(appState.axSnapshot.lastExternalApp?.localizedName ?? "none")"
            )

            var payload: [String: Any] = [
                "request_id": requestID,
                "voice": appState.activeVoiceID,
                "speed": Double(appState.speechSpeed),
                "stt_language": appState.selectedSTTLanguage,
                "stt_delay_ms": appState.selectedSTTDelayMs,
                "system_prompt": appState.systemPrompt,
                "enable_tools": appState.mcpToolsEnabled,
                "enable_mac_control": appState.accessibilityAuthorized
            ]
            if let screenContext, !screenContext.isEmpty {
                payload["screen_context"] = screenContext
            }
            if let audioB64 { payload["audio_b64"] = audioB64 }
            if let text { payload["text"] = text }

            guard let body = try? JSONSerialization.data(withJSONObject: payload),
                  let req = self.sidecar.authorizedRequest(path: "/v1/turn/smart", method: "POST", body: body, timeout: 180) else {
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
                            appState.messages.append(ChatMessage(role: .user, text: tx))
                        }

                    case "tool_call":
                        let callID = obj["id"] as? String ?? UUID().uuidString
                        let name = obj["name"] as? String ?? "tool"
                        let server = obj["server"] as? String ?? "mcp"
                        let argsDict = obj["arguments"] as? [String: Any] ?? [:]
                        let argsSummary: String
                        if let jsonData = try? JSONSerialization.data(withJSONObject: argsDict),
                           let str = String(data: jsonData, encoding: .utf8),
                           !argsDict.isEmpty {
                            argsSummary = str
                        } else {
                            argsSummary = ""
                        }
                        let record = ToolCallRecord(
                            id: callID,
                            name: name,
                            server: server,
                            argumentsSummary: argsSummary
                        )
                        turnToolCalls.append(record)
                        if let idx = appState.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                            appState.messages[idx].toolCalls.append(record)
                        }
                        appState.recentToolCalls.insert(record, at: 0)
                        if appState.recentToolCalls.count > 50 {
                            appState.recentToolCalls.removeLast(appState.recentToolCalls.count - 50)
                        }
                        appState.orbState = .toolCall
                        self.sidecar.appendLog("MCP call: \(name) (\(server)) \(argsSummary)")

                    case "mac_action":
                        let callID = obj["id"] as? String ?? ""
                        let name = obj["name"] as? String ?? ""
                        let argsDict = obj["arguments"] as? [String: Any] ?? [:]
                        self.sidecar.appendLog("mac_action received: \(name) args=\(argsDict) id=\(callID)")
                        self.audioEngine.stopPlayback(fadeMs: 30)
                        let (resultText, isError) = await appState.executeMacTool(name: name, arguments: argsDict)
                        self.sidecar.appendLog("mac_action executed: \(name) ok=\(!isError) result=\(String(resultText.prefix(120)))")
                        let payload: [String: Any] = [
                            "result": resultText,
                            "is_error": isError
                        ]
                        if let body = try? JSONSerialization.data(withJSONObject: payload),
                           let req = self.sidecar.authorizedRequest(path: "/v1/mac/result/\(callID)", method: "POST", body: body, timeout: 10) {
                            do {
                                let (_, postResp) = try await URLSession.shared.data(for: req)
                                let code = (postResp as? HTTPURLResponse)?.statusCode ?? -1
                                self.sidecar.appendLog("mac_action result POST \(callID) -> HTTP \(code)")
                            } catch {
                                self.sidecar.appendLog("mac_action result POST failed \(callID): \(error.localizedDescription)")
                            }
                        } else {
                            self.sidecar.appendLog("mac_action result POST skipped (invalid request) id=\(callID)")
                        }

                    case "tool_result":
                        let callID = obj["id"] as? String ?? ""
                        let name = obj["name"] as? String ?? "tool"
                        let result = obj["result"] as? String ?? ""
                        let isError = obj["is_error"] as? Bool ?? false
                        let durMs = obj["duration_ms"] as? Double
                        let shortResult = String(result.prefix(240))
                        if let idx = turnToolCalls.firstIndex(where: { $0.id == callID }) {
                            turnToolCalls[idx].resultSummary = shortResult
                            turnToolCalls[idx].isError = isError
                            turnToolCalls[idx].durationMs = durMs
                        }
                        if let mIdx = appState.messages.firstIndex(where: { $0.id == assistantMsgID }),
                           let tIdx = appState.messages[mIdx].toolCalls.firstIndex(where: { $0.id == callID }) {
                            appState.messages[mIdx].toolCalls[tIdx].resultSummary = shortResult
                            appState.messages[mIdx].toolCalls[tIdx].isError = isError
                            appState.messages[mIdx].toolCalls[tIdx].durationMs = durMs
                        }
                        if let rIdx = appState.recentToolCalls.firstIndex(where: { $0.id == callID }) {
                            appState.recentToolCalls[rIdx].resultSummary = shortResult
                            appState.recentToolCalls[rIdx].isError = isError
                            appState.recentToolCalls[rIdx].durationMs = durMs
                        }
                        appState.orbState = .toolResult
                        let durText = durMs.map { "\(Int(round($0))) ms" } ?? "—"
                        self.sidecar.appendLog("MCP result: \(name) (\(durText))\(isError ? " ERROR" : "")")

                    case "text_delta":
                        let delta = obj["text"] as? String ?? ""
                        guard !delta.isEmpty else { continue }
                        appState.statusMessage = ""
                        if !insertedAssistant {
                            insertedAssistant = true
                            appState.messages.append(
                                ChatMessage(
                                    id: assistantMsgID,
                                    role: .assistant,
                                    text: delta,
                                    firstAudioMs: firstAudioLatency,
                                    toolCalls: turnToolCalls
                                )
                            )
                        } else if let idx = appState.messages.firstIndex(where: { $0.id == assistantMsgID }) {
                            appState.messages[idx].text += delta
                        }

                    case "audio_pcm":
                        guard self.activeRequestID == requestID,
                              let pcmB64 = obj["pcm_b64"] as? String, !pcmB64.isEmpty else { continue }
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
                            sttMs: stt > 0 ? stt : precomputedSttMs,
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
