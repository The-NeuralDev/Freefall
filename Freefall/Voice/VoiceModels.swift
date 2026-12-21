import Foundation

enum VoiceMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case smartUncensored = "smart_uncensored"
    case nativeAudio = "native_audio"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartUncensored: "Smart Uncensored"
        case .nativeAudio: "Native Audio"
        }
    }

    var subtitle: String {
        switch self {
        case .smartUncensored: "Parakeet STT · Qwen3.5-9B Abliterated · Kokoro TTS"
        case .nativeAudio: "LFM2.5-Audio-1.5B · Direct Audio-to-Audio"
        }
    }

    var estimatedRAMLabel: String {
        switch self {
        case .smartUncensored: "~6.5–8 GB"
        case .nativeAudio: "~1.5–2.5 GB"
        }
    }

    var expectedLatencyLabel: String {
        switch self {
        case .smartUncensored: "~500–850 ms"
        case .nativeAudio: "~150–350 ms"
        }
    }

    var orbLabel: String {
        switch self {
        case .smartUncensored: "Smart · Uncensored"
        case .nativeAudio: "Native · Ultra-Low Latency"
        }
    }
}

enum AppSection: String, CaseIterable, Identifiable {
    case conversation
    case models
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .conversation: "Conversation"
        case .models: "Models & Voice"
        case .diagnostics: "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .conversation: "waveform"
        case .models: "cpu"
        case .diagnostics: "gauge.with.dots.needle.67percent"
        }
    }
}

struct KokoroVoiceOption: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let label: String
    let lang: String

    static let defaults: [KokoroVoiceOption] = [
        KokoroVoiceOption(id: "af_heart", label: "Heart · US Female", lang: "a"),
        KokoroVoiceOption(id: "af_bella", label: "Bella · US Female", lang: "a"),
        KokoroVoiceOption(id: "af_nova", label: "Nova · US Female", lang: "a"),
        KokoroVoiceOption(id: "am_michael", label: "Michael · US Male", lang: "a"),
        KokoroVoiceOption(id: "am_adam", label: "Adam · US Male", lang: "a"),
        KokoroVoiceOption(id: "bf_emma", label: "Emma · UK Female", lang: "b"),
        KokoroVoiceOption(id: "bm_george", label: "George · UK Male", lang: "b")
    ]
}

struct LLMModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let detail: String
    let sizeLabel: String

    static let defaults: [LLMModelOption] = [
        LLMModelOption(
            id: "lukey03/Qwen3.5-9B-abliterated-MLX-4bit",
            label: "Qwen3.5 9B Abliterated",
            detail: "Uncensored · Sharpest reasoning on 16 GB M4",
            sizeLabel: "~5.5 GB"
        ),
        LLMModelOption(
            id: "mlx-community/Qwen3-8B-abliterated-v2-mxfp4",
            label: "Qwen3 8B Abliterated v2",
            detail: "Uncensored · Faster decode, lower RAM",
            sizeLabel: "~4.8 GB"
        )
    ]
}

struct NativeModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let detail: String
    let sizeLabel: String

    static let defaults: [NativeModelOption] = [
        NativeModelOption(
            id: "mlx-community/LFM2.5-Audio-1.5B-5bit",
            label: "LFM2.5 Audio 1.5B (5-bit)",
            detail: "Best balance · Native speech-in / speech-out",
            sizeLabel: "~1.4 GB"
        ),
        NativeModelOption(
            id: "mlx-community/LFM2.5-Audio-1.5B-bf16",
            label: "LFM2.5 Audio 1.5B (bf16)",
            detail: "Highest fidelity · Full precision weights",
            sizeLabel: "~3.0 GB"
        )
    ]
}

struct ChatMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Sendable {
        case user
        case assistant
        case system
    }

    let id: UUID
    let role: Role
    var text: String
    let timestamp: Date
    var firstAudioMs: Double?
    var mode: VoiceMode?

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        timestamp: Date = Date(),
        firstAudioMs: Double? = nil,
        mode: VoiceMode? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.firstAudioMs = firstAudioMs
        self.mode = mode
    }
}

struct LatencyMetrics: Equatable, Sendable {
    var mode: VoiceMode = .smartUncensored
    var sttMs: Double = 0
    var ttftMs: Double = 0
    var firstAudioMs: Double = 0
    var totalMs: Double = 0
    var memoryMB: Double = 0
}

struct ModelInventoryItem: Identifiable, Decodable, Equatable, Sendable {
    let id: String
    let downloaded: Bool
    let sizeMB: Double
    let downloadedMB: Double
    let totalMB: Double
    let progress: Double
    let downloading: Bool
    let error: String

    enum CodingKeys: String, CodingKey {
        case id, downloaded, progress, downloading, error
        case sizeMB = "size_mb"
        case downloadedMB = "downloaded_mb"
        case totalMB = "total_mb"
    }

    init(
        id: String,
        downloaded: Bool,
        sizeMB: Double,
        downloadedMB: Double = 0,
        totalMB: Double = 0,
        progress: Double = 0,
        downloading: Bool = false,
        error: String = ""
    ) {
        self.id = id
        self.downloaded = downloaded
        self.sizeMB = sizeMB
        self.downloadedMB = downloadedMB
        self.totalMB = totalMB
        self.progress = progress
        self.downloading = downloading
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        downloaded = try c.decode(Bool.self, forKey: .downloaded)
        sizeMB = try c.decode(Double.self, forKey: .sizeMB)
        downloadedMB = try c.decodeIfPresent(Double.self, forKey: .downloadedMB) ?? sizeMB
        totalMB = try c.decodeIfPresent(Double.self, forKey: .totalMB) ?? 0
        progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? (downloaded ? 1.0 : 0.0)
        downloading = try c.decode(Bool.self, forKey: .downloading)
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }

    var formattedSize: String {
        Self.formatMB(sizeMB)
    }

    var formattedDownloadProgress: String {
        if totalMB > 0 {
            return "\(Self.formatMB(downloadedMB)) / \(Self.formatMB(totalMB))"
        }
        return downloadedMB > 0 ? "\(Self.formatMB(downloadedMB)) downloaded" : "Starting download…"
    }

    static func formatMB(_ mb: Double) -> String {
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.0f MB", max(0, mb))
    }
}

struct ModelInventoryResponse: Decodable, Sendable {
    let models: [ModelInventoryItem]
}

struct SidecarHealth: Decodable, Sendable {
    let ok: Bool
    let mode: String
    let ready: Bool
    let loading: Bool
    let loadingStage: String
    let lastError: String
    let loadedModels: [String]
    let memoryMB: Double
    let sttModel: String
    let llmModel: String
    let ttsModel: String
    let nativeModel: String
    let historyTurns: Int

    enum CodingKeys: String, CodingKey {
        case ok, mode, ready, loading
        case loadingStage = "loading_stage"
        case lastError = "last_error"
        case loadedModels = "loaded_models"
        case memoryMB = "memory_mb"
        case sttModel = "stt_model"
        case llmModel = "llm_model"
        case ttsModel = "tts_model"
        case nativeModel = "native_model"
        case historyTurns = "history_turns"
    }
}

enum SidecarConnectionState: Equatable, Sendable {
    case stopped
    case setupRequired(String)
    case starting
    case loadingModels(String)
    case ready
    case error(String)

    var label: String {
        switch self {
        case .stopped: "Offline"
        case .setupRequired: "Setup Needed"
        case .starting: "Starting…"
        case .loadingModels(let stage): stage.isEmpty ? "Loading models…" : stage
        case .ready: "Ready"
        case .error: "Error"
        }
    }

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

struct HardwareSummary: Sendable {
    let chipName: String
    let memoryGB: Int
    let isAppleSilicon: Bool

    static func detect() -> HardwareSummary {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var brand = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("machdep.cpu.brand_string", &brand, &size, nil, 0)
        let chip = String(cString: brand).trimmingCharacters(in: .whitespacesAndNewlines)

        let bytes = ProcessInfo.processInfo.physicalMemory
        let gb = Int(round(Double(bytes) / 1_073_741_824.0))

        #if arch(arm64)
        let arm = true
        #else
        let arm = false
        #endif

        return HardwareSummary(chipName: chip.isEmpty ? "Apple Silicon" : chip, memoryGB: gb, isAppleSilicon: arm)
    }
}
