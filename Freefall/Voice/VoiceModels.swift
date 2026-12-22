import Foundation

enum AppSection: String, CaseIterable, Identifiable {
    case conversation
    case settings
    case diagnostics

    var id: String { rawValue }

    var title: String {
        switch self {
        case .conversation: "Conversation"
        case .settings: "Settings"
        case .diagnostics: "Diagnostics"
        }
    }

    var systemImage: String {
        switch self {
        case .conversation: "waveform"
        case .settings: "gearshape"
        case .diagnostics: "gauge.with.dots.needle.67percent"
        }
    }
}

struct STTModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let shortLabel: String
    let detail: String
    let chips: [String]
    let sizeLabel: String
    let isStreaming: Bool

    static let nemotronStreamingID = "mlx-community/nemotron-3.5-asr-streaming-0.6b-8bit"
    static let parakeetID = "mlx-community/parakeet-tdt-0.6b-v3"

    static let defaults: [STTModelOption] = [
        STTModelOption(
            id: nemotronStreamingID,
            label: "Nemotron 3.5 Streaming",
            shortLabel: "Nemotron",
            detail: "Cache-aware real-time speech recognition",
            chips: ["0.6B", "8-bit", "Real-time", "40 Locales", "Punctuated"],
            sizeLabel: "~721 MB",
            isStreaming: true
        )
    ]

    static func option(for id: String) -> STTModelOption {
        defaults.first(where: { $0.id == id }) ?? defaults[0]
    }
}

struct STTLanguageOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String

    static let defaults: [STTLanguageOption] = [
        STTLanguageOption(id: "en-US", label: "English (US)"),
        STTLanguageOption(id: "en-GB", label: "English (UK)"),
        STTLanguageOption(id: "hi-IN", label: "Hindi (hi-IN)"),
        STTLanguageOption(id: "auto", label: "Auto (Code-Switch)")
    ]
}

struct STTDelayOption: Identifiable, Hashable, Sendable {
    let ms: Int
    let label: String
    var id: Int { ms }

    static let defaults: [STTDelayOption] = [
        STTDelayOption(ms: 80, label: "80 ms · Fastest"),
        STTDelayOption(ms: 320, label: "320 ms · Balanced"),
        STTDelayOption(ms: 560, label: "560 ms · Accurate"),
        STTDelayOption(ms: 1120, label: "1120 ms · Max Quality")
    ]
}

struct TTSModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let shortLabel: String
    let detail: String
    let chips: [String]
    let sizeLabel: String

    static let kokoroID = "mlx-community/Kokoro-82M-bf16"

    static let defaults: [TTSModelOption] = [
        TTSModelOption(
            id: kokoroID,
            label: "Kokoro 82M",
            shortLabel: "Kokoro",
            detail: "Ultra-light natural voice synthesis",
            chips: ["82M", "bf16", "24 kHz", "Fast", "Presets"],
            sizeLabel: "~371 MB"
        )
    ]

    static func option(for id: String) -> TTSModelOption {
        defaults.first(where: { $0.id == id }) ?? defaults[0]
    }
}

struct KokoroVoiceOption: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let label: String
    let shortLabel: String
    let lang: String

    static let defaults: [KokoroVoiceOption] = [
        KokoroVoiceOption(id: "af_heart", label: "Heart · US Female", shortLabel: "Heart", lang: "a"),
        KokoroVoiceOption(id: "af_bella", label: "Bella · US Female", shortLabel: "Bella", lang: "a"),
        KokoroVoiceOption(id: "af_nova", label: "Nova · US Female", shortLabel: "Nova", lang: "a"),
        KokoroVoiceOption(id: "am_michael", label: "Michael · US Male", shortLabel: "Michael", lang: "a"),
        KokoroVoiceOption(id: "am_adam", label: "Adam · US Male", shortLabel: "Adam", lang: "a"),
        KokoroVoiceOption(id: "bf_emma", label: "Emma · UK Female", shortLabel: "Emma", lang: "b"),
        KokoroVoiceOption(id: "bm_george", label: "George · UK Male", shortLabel: "George", lang: "b")
    ]

    static func option(for id: String) -> KokoroVoiceOption {
        defaults.first(where: { $0.id == id }) ?? defaults[0]
    }
}

struct LLMModelOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let detail: String
    let chips: [String]
    let sizeLabel: String

    static let gemma4E4BID = "mlx-community/gemma-4-e4b-it-4bit"

    static let defaults: [LLMModelOption] = [
        LLMModelOption(
            id: gemma4E4BID,
            label: "Gemma 4 E4B",
            detail: "Multimodal-ready local model with thinking and MCP tool calling",
            chips: ["E4B", "4-bit", "Thinking", "Tools", "Vision-Ready"],
            sizeLabel: "~4.8 GB"
        )
    ]
}

struct ToolCallRecord: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let server: String
    var argumentsSummary: String
    var resultSummary: String
    var isError: Bool
    var durationMs: Double?
    let timestamp: Date

    init(
        id: String,
        name: String,
        server: String,
        argumentsSummary: String = "",
        resultSummary: String = "",
        isError: Bool = false,
        durationMs: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.server = server
        self.argumentsSummary = argumentsSummary
        self.resultSummary = resultSummary
        self.isError = isError
        self.durationMs = durationMs
        self.timestamp = timestamp
    }
}

struct MCPServerStatus: Identifiable, Decodable, Equatable, Sendable {
    let name: String
    let enabled: Bool
    let builtin: Bool
    let connected: Bool
    let description: String
    let toolCount: Int
    let error: String

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name, enabled, builtin, connected, description, error
        case toolCount = "tool_count"
    }
}

struct MCPToolInfo: Identifiable, Decodable, Equatable, Sendable {
    let name: String
    let server: String
    let description: String

    var id: String { "\(server)::\(name)" }
}

struct MCPStatusResponse: Decodable, Equatable, Sendable {
    let configPath: String
    let servers: [MCPServerStatus]
    let tools: [MCPToolInfo]

    enum CodingKeys: String, CodingKey {
        case configPath = "config_path"
        case servers, tools
    }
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
    var toolCalls: [ToolCallRecord]

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        timestamp: Date = Date(),
        firstAudioMs: Double? = nil,
        toolCalls: [ToolCallRecord] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.firstAudioMs = firstAudioMs
        self.toolCalls = toolCalls
    }
}

struct LatencyMetrics: Equatable, Sendable {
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
    let speedMBps: Double
    let error: String

    enum CodingKeys: String, CodingKey {
        case id, downloaded, progress, downloading, error
        case sizeMB = "size_mb"
        case downloadedMB = "downloaded_mb"
        case totalMB = "total_mb"
        case speedMBps = "speed_mbps"
    }

    init(
        id: String,
        downloaded: Bool,
        sizeMB: Double,
        downloadedMB: Double = 0,
        totalMB: Double = 0,
        progress: Double = 0,
        downloading: Bool = false,
        speedMBps: Double = 0,
        error: String = ""
    ) {
        self.id = id
        self.downloaded = downloaded
        self.sizeMB = sizeMB
        self.downloadedMB = downloadedMB
        self.totalMB = totalMB
        self.progress = progress
        self.downloading = downloading
        self.speedMBps = speedMBps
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
        speedMBps = try c.decodeIfPresent(Double.self, forKey: .speedMBps) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }

    var formattedSize: String {
        Self.formatMB(sizeMB)
    }

    var formattedDownloadProgress: String {
        let base: String
        if totalMB > 0 {
            let pct = Int(min(100, max(0, (downloadedMB / totalMB) * 100.0)).rounded())
            base = "\(Self.formatMB(downloadedMB, precise: true)) / \(Self.formatMB(totalMB, precise: true)) · \(pct)%"
        } else if downloadedMB > 0 {
            base = "\(Self.formatMB(downloadedMB, precise: true)) downloaded"
        } else {
            return "Starting download…"
        }
        if speedMBps >= 0.05 {
            return "\(base) · \(String(format: "%.1f MB/s", speedMBps))"
        }
        return base
    }

    static func formatMB(_ mb: Double, precise: Bool = false) -> String {
        if mb >= 1024 {
            return String(format: precise ? "%.2f GB" : "%.1f GB", mb / 1024.0)
        }
        return String(format: "%.0f MB", max(0, mb))
    }
}

struct ModelInventoryResponse: Decodable, Sendable {
    let models: [ModelInventoryItem]
}

struct SidecarHealth: Decodable, Sendable {
    let ok: Bool
    let ready: Bool
    let loading: Bool
    let loadingStage: String
    let lastError: String
    let loadedModels: [String]
    let memoryMB: Double
    let sttModel: String
    let llmModel: String
    let ttsModel: String
    let historyTurns: Int

    enum CodingKeys: String, CodingKey {
        case ok, ready, loading
        case loadingStage = "loading_stage"
        case lastError = "last_error"
        case loadedModels = "loaded_models"
        case memoryMB = "memory_mb"
        case sttModel = "stt_model"
        case llmModel = "llm_model"
        case ttsModel = "tts_model"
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
    let systemName: String
    let chipName: String
    let memoryGB: Int
    let isAppleSilicon: Bool

    static func detect() -> HardwareSummary {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var brand = [CChar](repeating: 0, count: max(1, size))
        sysctlbyname("machdep.cpu.brand_string", &brand, &size, nil, 0)
        let chip = String(cString: brand).trimmingCharacters(in: .whitespacesAndNewlines)

        let rawHost = ProcessInfo.processInfo.hostName
            .replacingOccurrences(of: ".local", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = rawHost.isEmpty ? "Mac" : rawHost

        let bytes = ProcessInfo.processInfo.physicalMemory
        let gb = Int(round(Double(bytes) / 1_073_741_824.0))

        #if arch(arm64)
        let arm = true
        #else
        let arm = false
        #endif

        return HardwareSummary(
            systemName: displayName,
            chipName: chip.isEmpty ? "Apple Silicon" : chip,
            memoryGB: gb,
            isAppleSilicon: arm
        )
    }
}

struct SystemResourceSnapshot: Sendable, Equatable {
    let ramUsedGB: Double
    let ramTotalGB: Double
    let diskUsedGB: Double
    let diskTotalGB: Double

    var ramFraction: Double {
        guard ramTotalGB > 0 else { return 0 }
        return min(1, max(0, ramUsedGB / ramTotalGB))
    }

    var diskFraction: Double {
        guard diskTotalGB > 0 else { return 0 }
        return min(1, max(0, diskUsedGB / diskTotalGB))
    }

    var diskFreeGB: Double {
        max(0, diskTotalGB - diskUsedGB)
    }

    static let empty = SystemResourceSnapshot(
        ramUsedGB: 0,
        ramTotalGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0,
        diskUsedGB: 0,
        diskTotalGB: 0
    )

    static func sample() -> SystemResourceSnapshot {
        let totalRAMBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let ramTotalGB = totalRAMBytes / 1_073_741_824.0
        var ramUsedBytes: Double = 0

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kerr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        if kerr == KERN_SUCCESS {
            let ps = Double(pageSize)
            let freePages = Double(vmStats.free_count)
            let externalPages = Double(vmStats.external_page_count)
            let availableBytes = (freePages + externalPages) * ps
            ramUsedBytes = min(totalRAMBytes, max(0, totalRAMBytes - availableBytes))
        }

        let rootURL = URL(fileURLWithPath: "/")
        let values = try? rootURL.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        let totalDiskBytes = Double(values?.volumeTotalCapacity ?? 0)
        let availableDiskBytes: Double
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            availableDiskBytes = Double(important)
        } else {
            availableDiskBytes = Double(values?.volumeAvailableCapacity ?? 0)
        }
        let usedDiskBytes = max(0, totalDiskBytes - availableDiskBytes)

        return SystemResourceSnapshot(
            ramUsedGB: ramUsedBytes / 1_073_741_824.0,
            ramTotalGB: ramTotalGB,
            diskUsedGB: usedDiskBytes / 1_000_000_000.0,
            diskTotalGB: totalDiskBytes / 1_000_000_000.0
        )
    }
}
