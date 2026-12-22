import Accelerate
import AVFoundation
import Foundation

enum AudioEngineError: LocalizedError {
    case formatUnavailable

    var errorDescription: String? {
        "Unable to initialize a compatible 16 kHz / 24 kHz audio format."
    }
}

/// Full-duplex audio engine using a single AVAudioEngine graph so Apple's
/// VoiceProcessingIO echo canceller (AEC) receives the exact TTS playback reference.
@MainActor
final class AudioEngine {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    private let captureFormat: AVAudioFormat
    private let playbackFormat: AVAudioFormat

    private var isRunning: Bool { engine.isRunning }
    private var wantsRunning = false
    private var isReconfiguring = false
    private var isFadingOut = false
    private var loggedFirstFrame = false
    private var configChangeObserver: NSObjectProtocol?
    private var configRestartTask: Task<Void, Never>?

    // Exact playback tracking (fixes the old prototype's out-of-sync speaking state)
    private var pendingBuffers: Int = 0
    private var playbackGeneration: Int = 0
    private(set) var isPlayingAudio = false

    // VAD state with generous 900 ms pre-roll ring buffer so leading syllables are never cut
    private let sampleRate: Double = 16_000
    private var preRoll: [Float] = []
    private let maxPreRollSamples = 14_400 // 900 ms @ 16 kHz
    private var utteranceSamples: [Float] = []
    private var isInSpeech = false
    private var activeFrameCount = 0
    private var silenceFrameCount = 0
    private var bargeInFrameCount = 0
    private var smoothedLevel: Float = 0
    private var smoothedPitch: Float = 0

    // Configurable tuning
    var isMuted = false
    var aecEnabled = true
    var vadThreshold: Float = 0.015
    var endOfTurnSilenceMs: Int = 650
    var emitWAVOnUtteranceEnd = true

    // Callbacks
    var onMetrics: ((_ level: Float, _ pitch: Float, _ isSpeech: Bool) -> Void)?
    var onSpeechStarted: (() -> Void)?
    var onSpeechFrame: (([Float]) -> Void)?
    var onSpeechEnded: (() -> Void)?
    var onUtteranceCompleted: ((Data) -> Void)?
    var onBargeIn: (() -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onDebugLog: ((String) -> Void)?

    init() {
        captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        )!
        playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
    }

    func start() throws {
        wantsRunning = true
        installConfigChangeObserverIfNeeded()
        if engine.isRunning { return }
        loggedFirstFrame = false

        do {
            try configureAndStart(useAEC: aecEnabled)
        } catch {
            guard aecEnabled else {
                wantsRunning = false
                removeConfigChangeObserver()
                throw error
            }
            onDebugLog?("AEC start failed (\(error.localizedDescription)); retrying without VoiceProcessingIO.")
            do {
                try configureAndStart(useAEC: false)
            } catch let fallbackError {
                wantsRunning = false
                removeConfigChangeObserver()
                throw fallbackError
            }
        }
    }

    private func configureAndStart(useAEC: Bool) throws {
        isReconfiguring = true
        defer { isReconfiguring = false }

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        if engine.isRunning {
            engine.stop()
        }

        var usingAEC = false
        if useAEC {
            if input.isVoiceProcessingEnabled {
                usingAEC = true
            } else {
                do {
                    try input.setVoiceProcessingEnabled(true)
                    if #available(macOS 14.0, *) {
                        var duck = input.voiceProcessingOtherAudioDuckingConfiguration
                        duck.duckingLevel = .min
                        duck.enableAdvancedDucking = false
                        input.voiceProcessingOtherAudioDuckingConfiguration = duck
                    }
                    usingAEC = true
                } catch {
                    onDebugLog?("VoiceProcessingIO enable error: \(error.localizedDescription)")
                    usingAEC = false
                }
            }
        } else if input.isVoiceProcessingEnabled {
            try? input.setVoiceProcessingEnabled(false)
        }

        // Reconnect playback graph AFTER toggling VoiceProcessingIO so the I/O unit format stays in sync.
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            throw AudioEngineError.formatUnavailable
        }

        onDebugLog?("Mic started: \(Int(inputFormat.sampleRate)) Hz, \(inputFormat.channelCount) ch, AEC=\(usingAEC ? "on" : "off")")

        // Copy raw hardware buffer off the audio thread, then extract mono 16 kHz directly
        // (bypasses AVAudioConverter silently zeroing 7-channel MacBook VoiceProcessingIO layouts).
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let samples = Self.extractMono16kDirect(from: buffer) else { return }
            Task { @MainActor [weak self] in
                self?.processCapturedFrame(samples)
            }
        }

        engine.prepare()
        try engine.start()

        guard engine.isRunning else {
            input.removeTap(onBus: 0)
            throw AudioEngineError.formatUnavailable
        }
    }

    private func installConfigChangeObserverIfNeeded() {
        guard configChangeObserver == nil else { return }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleConfigurationChange()
            }
        }
    }

    private func removeConfigChangeObserver() {
        configRestartTask?.cancel()
        configRestartTask = nil
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
    }

    private func handleConfigurationChange() {
        guard wantsRunning, !isReconfiguring else { return }
        onDebugLog?("Audio configuration changed — restarting AVAudioEngine…")
        configRestartTask?.cancel()
        configRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, self.wantsRunning, !self.isReconfiguring else { return }
            if !self.engine.isRunning {
                do {
                    try self.configureAndStart(useAEC: self.aecEnabled)
                } catch {
                    self.onDebugLog?("Audio restart after config change failed (\(error.localizedDescription)); trying without AEC.")
                    try? self.configureAndStart(useAEC: false)
                }
            }
        }
    }

    func stop() {
        wantsRunning = false
        removeConfigChangeObserver()
        engine.inputNode.removeTap(onBus: 0)
        stopPlaybackImmediate()
        if engine.isRunning {
            engine.stop()
        }
        loggedFirstFrame = false
        resetVAD()
    }

    func resetVAD() {
        preRoll.removeAll(keepingCapacity: true)
        utteranceSamples.removeAll(keepingCapacity: true)
        isInSpeech = false
        activeFrameCount = 0
        silenceFrameCount = 0
        bargeInFrameCount = 0
        smoothedLevel = 0
        smoothedPitch = 0
    }

    // MARK: - Streaming 24 kHz PCM16 Playback

    func enqueuePCM16(base64: String, sampleRate: Int = 24_000) {
        guard let data = Data(base64Encoded: base64), !data.isEmpty else { return }
        enqueuePCM16(data: data, sampleRate: sampleRate)
    }

    func enqueuePCM16(data: Data, sampleRate: Int = 24_000) {
        guard wantsRunning else { return }
        if !engine.isRunning {
            onDebugLog?("Playback requested while AVAudioEngine was stopped — restarting engine…")
            do {
                try configureAndStart(useAEC: aecEnabled)
            } catch {
                try? configureAndStart(useAEC: false)
            }
        }
        guard engine.isRunning else {
            onDebugLog?("Playback skipped: AVAudioEngine is not running.")
            return
        }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return }

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: playbackFormat,
            frameCapacity: AVAudioFrameCount(sampleCount)
        ), let dst = buffer.floatChannelData?[0] else { return }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress else { return }
            let inv: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[i] = Float(Int16(littleEndian: src[i])) * inv
            }
        }

        if isFadingOut {
            // Flush any queued tail from the cancelled turn instead of splicing it before new audio.
            stopPlaybackImmediate()
        }
        // Tiny 4 ms fade-in ONLY when starting from silence — never dip between
        // consecutive streaming chunks (which caused audible "broken" pops mid-word).
        if !isPlayingAudio {
            let fadeLen = min(96, sampleCount / 4)
            for i in 0..<fadeLen {
                dst[i] *= Float(i) / Float(max(1, fadeLen))
            }
        }
        let gen = playbackGeneration
        pendingBuffers += 1
        let wasPlaying = isPlayingAudio
        isPlayingAudio = true
        if !player.isPlaying {
            player.volume = 1.0
            player.play()
        }
        if !wasPlaying {
            onPlaybackStateChanged?(true)
        }

        player.scheduleBuffer(buffer) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == gen else { return }
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
                if self.pendingBuffers == 0 && self.isPlayingAudio {
                    self.isPlayingAudio = false
                    self.onPlaybackStateChanged?(false)
                }
            }
        }
    }

    func stopPlayback(fadeMs: Int = 70) {
        guard isPlayingAudio || player.isPlaying else {
            pendingBuffers = 0
            return
        }
        isFadingOut = true
        let steps = 6
        let stepNs = UInt64(max(5, fadeMs / steps)) * 1_000_000
        let startVol = player.volume
        Task { @MainActor [weak self] in
            for i in 1...steps {
                guard let self, self.isFadingOut else { return }
                self.player.volume = startVol * (1.0 - Float(i) / Float(steps))
                try? await Task.sleep(nanoseconds: stepNs)
            }
            guard let self, self.isFadingOut else { return }
            self.stopPlaybackImmediate()
        }
    }

    private func stopPlaybackImmediate() {
        isFadingOut = false
        playbackGeneration += 1
        let wasPlaying = isPlayingAudio
        player.stop()
        player.reset()
        player.volume = 1.0
        pendingBuffers = 0
        isPlayingAudio = false
        if wasPlaying {
            onPlaybackStateChanged?(false)
        }
    }

    // MARK: - Capture Processing + Hysteresis VAD + Barge-in

    // MARK: - Direct Mono 16 kHz Extraction (Safe for 7-ch MacBook Air VoiceProcessingIO)

    private nonisolated static func extractMono16kDirect(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let srcFrames = Int(buffer.frameLength)
        let srcChannels = Int(buffer.format.channelCount)
        let srcRate = buffer.format.sampleRate
        guard srcFrames > 0, srcChannels > 0, srcRate > 0 else { return nil }

        // Read Float32 deinterleaved (standard AVAudioEngine tap format)
        var mono = [Float](repeating: 0, count: srcFrames)
        if let channelData = buffer.floatChannelData {
            if srcChannels == 1 {
                mono.withUnsafeMutableBufferPointer { dst in
                    memcpy(dst.baseAddress!, channelData[0], srcFrames * MemoryLayout<Float>.size)
                }
            } else {
                // Pick the active channel with highest RMS so silent/auxiliary channels
                // never attenuate or zero out the voice signal (fixes 7-ch VoiceProcessingIO).
                var bestCh = 0
                var bestRMS: Float = -1
                for c in 0..<srcChannels {
                    var rms: Float = 0
                    vDSP_rmsqv(channelData[c], 1, &rms, vDSP_Length(srcFrames))
                    if rms > bestRMS {
                        bestRMS = rms
                        bestCh = c
                    }
                }
                mono.withUnsafeMutableBufferPointer { dst in
                    memcpy(dst.baseAddress!, channelData[bestCh], srcFrames * MemoryLayout<Float>.size)
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let ptr = int16Data[0]
            let inv: Float = 1.0 / 32768.0
            for i in 0..<srcFrames {
                mono[i] = Float(ptr[i]) * inv
            }
        } else {
            return nil
        }

        let targetRate = 16_000.0
        if abs(srcRate - targetRate) < 1.0 {
            return mono
        }

        // Clean 3:1 averaged decimation for 48 kHz -> 16 kHz (MacBook default).
        if abs(srcRate - 48_000.0) < 1.0 {
            let dstFrames = srcFrames / 3
            guard dstFrames > 0 else { return nil }
            var out = [Float](repeating: 0, count: dstFrames)
            for i in 0..<dstFrames {
                let j = i * 3
                out[i] = (mono[j] + mono[j + 1] + mono[j + 2]) * (1.0 / 3.0)
            }
            return out
        }

        // General linear resampling fallback (e.g. 44.1 kHz, 24 kHz, 8 kHz).
        let ratio = targetRate / srcRate
        let dstFrames = max(1, Int(Double(srcFrames) * ratio))
        var out = [Float](repeating: 0, count: dstFrames)
        for i in 0..<dstFrames {
            let pos = Double(i) / ratio
            let lo = min(srcFrames - 1, Int(pos))
            let hi = min(srcFrames - 1, lo + 1)
            let frac = Float(pos - Double(lo))
            out[i] = mono[lo] + (mono[hi] - mono[lo]) * frac
        }
        return out
    }

    private func processCapturedFrame(_ samples: [Float]) {
        guard !isMuted else {
            smoothedLevel = 0
            smoothedPitch = 0
            onMetrics?(0, 0, false)
            return
        }

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        if !loggedFirstFrame {
            loggedFirstFrame = true
            onDebugLog?(String(format: "Mic stream active: first frame %d samples, RMS=%.5f", samples.count, rms))
        }
        let level = min(1, max(0, rms * 10.0))
        smoothedLevel = smoothedLevel * 0.55 + level * 0.45

        let active = rms >= vadThreshold
        if active {
            let pitch = estimatePitchNormalized(samples)
            smoothedPitch = smoothedPitch * 0.55 + pitch * 0.45
        } else {
            smoothedPitch *= 0.85
        }

        onMetrics?(smoothedLevel, smoothedPitch, isInSpeech || active)

        // Barge-in detection while TTS is playing (protected by VoiceProcessingIO AEC).
        if isPlayingAudio {
            let bargeThreshold = max(0.035, vadThreshold * 2.1)
            if rms >= bargeThreshold {
                bargeInFrameCount += 1
                if bargeInFrameCount >= 3 { // ~125 ms sustained speech
                    bargeInFrameCount = 0
                    stopPlayback(fadeMs: 65)
                    onBargeIn?()
                    beginUtterance(with: samples)
                }
            } else {
                bargeInFrameCount = max(0, bargeInFrameCount - 1)
            }
            appendPreRoll(samples)
            return
        } else {
            bargeInFrameCount = 0
        }

        if !isInSpeech {
            appendPreRoll(samples)
            if active {
                activeFrameCount += 1
                // Start immediately on clear voice energy so initial consonants aren't clipped.
                if activeFrameCount >= 2 || rms >= vadThreshold * 1.45 {
                    beginUtterance(with: [])
                }
            } else {
                activeFrameCount = 0
            }
        } else {
            utteranceSamples.append(contentsOf: samples)
            onSpeechFrame?(samples)
            if active {
                silenceFrameCount = 0
            } else {
                silenceFrameCount += samples.count
                let endSamples = Int((Double(endOfTurnSilenceMs) / 1000.0) * sampleRate)
                if silenceFrameCount >= endSamples {
                    let capturedCount = utteranceSamples.count
                    let shouldEmit = capturedCount >= Int(sampleRate * 0.24)
                    if emitWAVOnUtteranceEnd && shouldEmit {
                        let captured = Self.normalizeQuietUtterance(utteranceSamples)
                        let wav = Self.encodeWAV16kMono(samples: captured)
                        onUtteranceCompleted?(wav)
                    }
                    isInSpeech = false
                    activeFrameCount = 0
                    silenceFrameCount = 0
                    utteranceSamples.removeAll(keepingCapacity: true)
                    if shouldEmit {
                        onSpeechEnded?()
                    }
                }
            }
        }
    }

    private func beginUtterance(with extra: [Float]) {
        isInSpeech = true
        activeFrameCount = 0
        silenceFrameCount = 0
        utteranceSamples = preRoll
        utteranceSamples.append(contentsOf: extra)
        let initial = utteranceSamples
        preRoll.removeAll(keepingCapacity: true)
        onSpeechStarted?()
        if !initial.isEmpty {
            onSpeechFrame?(initial)
        }
    }

    private func appendPreRoll(_ samples: [Float]) {
        preRoll.append(contentsOf: samples)
        if preRoll.count > maxPreRollSamples {
            preRoll.removeFirst(preRoll.count - maxPreRollSamples)
        }
    }

    private func estimatePitchNormalized(_ samples: [Float]) -> Float {
        let n = samples.count
        guard n > 128 else { return smoothedPitch }
        let minLag = max(1, Int(sampleRate / 400))
        let maxLag = min(n - 1, Int(sampleRate / 80))
        guard maxLag > minLag else { return smoothedPitch }

        var energy: Float = 0
        vDSP_svesq(samples, 1, &energy, vDSP_Length(n))
        guard energy > 1e-6 else { return smoothedPitch }

        var bestLag = 0
        var bestCorr: Float = 0
        for lag in minLag...maxLag {
            var corr: Float = 0
            let count = n - lag
            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_dotpr(base, 1, base.advanced(by: lag), 1, &corr, vDSP_Length(count))
            }
            if corr > bestCorr {
                bestCorr = corr
                bestLag = lag
            }
        }
        guard bestLag > 0, bestCorr / energy > 0.25 else { return smoothedPitch * 0.9 }
        let hz = sampleRate / Double(bestLag)
        return min(1, max(0, Float((hz - 80) / 320)))
    }

    // Remove DC offset and gently boost very quiet MacBook mic captures without clipping.
    private nonisolated static func normalizeQuietUtterance(_ raw: [Float]) -> [Float] {
        guard !raw.isEmpty else { return raw }
        var mean: Float = 0
        vDSP_meanv(raw, 1, &mean, vDSP_Length(raw.count))
        var out = raw
        var negMean = -mean
        vDSP_vsadd(raw, 1, &negMean, &out, 1, vDSP_Length(raw.count))

        var rms: Float = 0
        vDSP_rmsqv(out, 1, &rms, vDSP_Length(out.count))
        if rms > 0.002 && rms < 0.045 {
            let gain = min(3.0, 0.055 / rms)
            for i in 0..<out.count {
                out[i] = tanh(out[i] * gain)
            }
        }
        return out
    }

    // MARK: - WAV Encoding Helper

    private nonisolated static func encodeWAV16kMono(samples: [Float]) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
        let chunkSize = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 4)) }
        func appendU16(_ v: UInt16) { var le = v.littleEndian; data.append(Data(bytes: &le, count: 2)) }

        appendASCII("RIFF")
        appendU32(chunkSize)
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendU32(16)
        appendU16(1) // PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8))
        appendU16(channels * (bitsPerSample / 8))
        appendU16(bitsPerSample)
        appendASCII("data")
        appendU32(dataSize)

        var pcm = [Int16](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let clamped = max(-1.0, min(1.0, samples[i]))
            pcm[i] = Int16(clamped * 32767.0).littleEndian
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
