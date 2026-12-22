import Darwin
import Foundation
import Observation
import Security

/// Manages the local Python MLX sidecar process strictly bound to 127.0.0.1
/// with a per-launch random bearer token and parent PID watchdog.
@MainActor
@Observable
final class SidecarSupervisor {
    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var healthTask: Task<Void, Never>?

    private(set) var port: Int = 0
    private(set) var authToken: String = ""
    private(set) var connectionState: SidecarConnectionState = .stopped
    private(set) var lastHealth: SidecarHealth?
    private(set) var logs: [String] = []
    private(set) var sidecarDirectory: URL?

    // One-click in-app setup state
    private(set) var isSettingUp = false
    private(set) var setupProgress: Double = 0
    private(set) var setupStage: String = ""
    private(set) var setupError: String = ""
    private var setupProcess: Process?

    // Per-model cache inventory (downloaded / size / downloading / error)
    private(set) var modelInventory: [String: ModelInventoryItem] = [:]
    private(set) var freeDiskGB: Double = 0
    private(set) var customModelsPath: String = UserDefaults.standard.string(forKey: "freefall.modelsDirectory") ?? ""
    private(set) var mcpStatus: MCPStatusResponse?
    private var inventoryPollTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?

    /// All models occupying disk space inside `models/` (complete models plus any idle partial leftovers),
    /// sorted largest-first so the Cache popover matches real disk usage.
    var cachedInventoryItems: [ModelInventoryItem] {
        modelInventory.values
            .filter { $0.downloaded || (!$0.downloading && ($0.sizeMB > 0 || $0.downloadedMB > 0)) }
            .sorted { cachedSizeMB(for: $0) > cachedSizeMB(for: $1) }
    }

    func cachedSizeMB(for item: ModelInventoryItem) -> Double {
        item.downloaded ? item.sizeMB : max(item.sizeMB, item.downloadedMB)
    }

    var totalCachedMB: Double {
        cachedInventoryItems.reduce(0) { $0 + cachedSizeMB(for: $1) }
    }

    var activeDownloadCount: Int {
        modelInventory.values.filter(\.downloading).count
    }

    static let knownModels: [String] = [
        LLMModelOption.gemma4E4BID,
        STTModelOption.nemotronStreamingID,
        TTSModelOption.kokoroID
    ]

    var baseURL: URL? {
        guard port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    var setupCommand: String {
        let dir = locateSidecarDirectory()?.path ?? "Sidecar"
        return "\"\(dir)/setup.sh\""
    }

    var isVenvInstalled: Bool {
        guard let dir = sidecarDirectory ?? locateSidecarDirectory() else { return false }
        let fm = FileManager.default
        let venv = dir.appendingPathComponent(".venv")
        let py = venv.appendingPathComponent("bin/python3")
        let uvicorn = venv.appendingPathComponent("bin/uvicorn")
        guard fm.isExecutableFile(atPath: py.path),
              fm.isExecutableFile(atPath: uvicorn.path) else {
            return false
        }
        let readyMarker = venv.appendingPathComponent(".freefall_ready")
        if fm.fileExists(atPath: readyMarker.path) {
            return true
        }
        // Fallback for working venvs created before the ready marker existed.
        let libDir = venv.appendingPathComponent("lib")
        guard let pyDirs = try? fm.contentsOfDirectory(at: libDir, includingPropertiesForKeys: nil) else {
            return false
        }
        return pyDirs.contains { pyDir in
            let sp = pyDir.appendingPathComponent("site-packages")
            return fm.fileExists(atPath: sp.appendingPathComponent("mlx").path)
                && fm.fileExists(atPath: sp.appendingPathComponent("mlx_lm").path)
                && fm.fileExists(atPath: sp.appendingPathComponent("mlx_audio").path)
                && fm.fileExists(atPath: sp.appendingPathComponent("fastapi").path)
        }
    }

    init() {
        sidecarDirectory = locateSidecarDirectory()
        refreshLocalModelInventory()
        if !isVenvInstalled {
            connectionState = .setupRequired("One-click setup required.")
        }
    }

    func inventoryItem(for modelID: String) -> ModelInventoryItem {
        modelInventory[modelID] ?? ModelInventoryItem(id: modelID, downloaded: false, sizeMB: 0, downloading: false, error: "")
    }

    static let modelsDirectoryDefaultsKey = "freefall.modelsDirectory"

    static var defaultModelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents", isDirectory: true)
        return docs.appendingPathComponent("Freefall/models", isDirectory: true)
    }

    var isUsingCustomModelsDirectory: Bool {
        !customModelsPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var modelsDirectory: URL? {
        let trimmed = customModelsPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return Self.defaultModelsDirectory
    }

    var displayModelsPath: String {
        let path = modelsDirectory?.path ?? Self.defaultModelsDirectory.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    func setModelsDirectory(_ url: URL?) {
        let fm = FileManager.default
        if let url {
            let cleanPath = url.standardizedFileURL.path
            let defaultPath = Self.defaultModelsDirectory.standardizedFileURL.path
            if cleanPath == defaultPath {
                customModelsPath = ""
                UserDefaults.standard.removeObject(forKey: Self.modelsDirectoryDefaultsKey)
            } else {
                customModelsPath = cleanPath
                UserDefaults.standard.set(cleanPath, forKey: Self.modelsDirectoryDefaultsKey)
            }
        } else {
            customModelsPath = ""
            UserDefaults.standard.removeObject(forKey: Self.modelsDirectoryDefaultsKey)
        }

        if let target = modelsDirectory {
            try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
        refreshLocalModelInventory()

        if let base = baseURL, let target = modelsDirectory {
            Task { [weak self] in
                guard let self else { return }
                var req = URLRequest(url: base.appendingPathComponent("v1/models/dir"))
                req.httpMethod = "POST"
                req.setValue("Bearer \(self.authToken)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try? JSONSerialization.data(withJSONObject: ["path": target.path])
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let decoded = try? JSONDecoder().decode(ModelInventoryResponse.self, from: data) {
                    var dict: [String: ModelInventoryItem] = [:]
                    for item in decoded.models { dict[item.id] = item }
                    self.modelInventory = dict
                }
            }
        }
    }

    private func modelDirectory(for modelID: String) -> URL? {
        guard let root = modelsDirectory else { return nil }
        let parts = modelID.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func refreshLocalModelInventory() {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfFileSystem(forPath: fm.homeDirectoryForCurrentUser.path),
           let free = attrs[.systemFreeSize] as? Int64 {
            freeDiskGB = Double(free) / 1_073_741_824.0
        }
        var updated: [String: ModelInventoryItem] = [:]
        for id in Self.knownModels {
            var totalBytes: Int64 = 0
            var incompleteBytes: Int64 = 0
            var hasWeights = false
            var hasIncomplete = false
            if let repoDir = modelDirectory(for: id),
               fm.fileExists(atPath: repoDir.path),
               let enumerator = fm.enumerator(at: repoDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
                let cachePrefix = repoDir.appendingPathComponent(".cache").path
                for case let url as URL in enumerator {
                    let name = url.lastPathComponent
                    if name.hasSuffix(".incomplete") {
                        hasIncomplete = true
                        if let attrs = try? fm.attributesOfItem(atPath: url.path),
                           let sz = attrs[.size] as? Int64 {
                            incompleteBytes += sz
                        }
                        continue
                    }
                    let path = url.path
                    if path == cachePrefix || path.hasPrefix(cachePrefix + "/") {
                        continue
                    }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
                    if let attrs = try? fm.attributesOfItem(atPath: path),
                       let sz = attrs[.size] as? Int64 {
                        totalBytes += sz
                        if name.hasSuffix(".safetensors")
                            || name.hasSuffix(".npz")
                            || name.hasSuffix(".gguf")
                            || name.hasSuffix(".bin")
                            || name.hasSuffix(".mlx") {
                            hasWeights = true
                        }
                    }
                }
                let indexURL = repoDir.appendingPathComponent("model.safetensors.index.json")
                if fm.fileExists(atPath: indexURL.path),
                   let data = try? Data(contentsOf: indexURL),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let weightMap = obj["weight_map"] as? [String: String] {
                    let shards = Set(weightMap.values)
                    if !shards.isEmpty {
                        let allPresent = shards.allSatisfy { fm.fileExists(atPath: repoDir.appendingPathComponent($0).path) }
                        if !allPresent {
                            hasWeights = false
                        } else if hasIncomplete {
                            hasIncomplete = false
                        }
                    }
                }
            }
            let prev = modelInventory[id]
            let isComplete = hasWeights && !hasIncomplete
            let isDownloading = prev?.downloading ?? false
            let sizeMB = Double(totalBytes) / (1024.0 * 1024.0)
            let dlMB = Double(totalBytes + incompleteBytes) / (1024.0 * 1024.0)
            updated[id] = ModelInventoryItem(
                id: id,
                downloaded: isComplete && !isDownloading,
                sizeMB: sizeMB,
                downloadedMB: isDownloading ? (prev?.downloadedMB ?? 0) : dlMB,
                totalMB: prev?.totalMB ?? 0,
                progress: isComplete && !isDownloading ? 1.0 : (prev?.progress ?? 0),
                downloading: isDownloading,
                speedMBps: isDownloading ? (prev?.speedMBps ?? 0) : 0,
                error: prev?.error ?? ""
            )
        }
        modelInventory = updated
    }

    func refreshModelInventory() async {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfFileSystem(forPath: fm.homeDirectoryForCurrentUser.path),
           let free = attrs[.systemFreeSize] as? Int64 {
            freeDiskGB = Double(free) / 1_073_741_824.0
        }
        guard let req = authorizedRequest(path: "/v1/models/inventory", timeout: 5) else {
            refreshLocalModelInventory()
            return
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                refreshLocalModelInventory()
                return
            }
            let decoded = try JSONDecoder().decode(ModelInventoryResponse.self, from: data)
            var dict: [String: ModelInventoryItem] = [:]
            for item in decoded.models {
                dict[item.id] = item
            }
            modelInventory = dict
            if dict.values.contains(where: { $0.downloading }) && inventoryPollTask == nil {
                startInventoryPolling()
            }
        } catch {
            refreshLocalModelInventory()
        }
    }

    func ensureStartedForDownloads() async {
        if let process, process.isRunning, baseURL != nil { return }
        if let existing = startTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] () -> Void in
            await self?.start()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    func downloadModel(_ modelID: String) async {
        // Flip row to downloading immediately so the cloud button feels instant.
        let prev = inventoryItem(for: modelID)
        if prev.downloading { return }
        modelInventory[modelID] = ModelInventoryItem(
            id: modelID,
            downloaded: prev.downloaded,
            sizeMB: prev.sizeMB,
            downloadedMB: 0,
            totalMB: prev.totalMB,
            progress: 0,
            downloading: true,
            speedMBps: 0,
            error: ""
        )

        if !isVenvInstalled {
            await runOneClickSetup()
            guard isVenvInstalled else {
                modelInventory[modelID] = ModelInventoryItem(
                    id: modelID,
                    downloaded: false,
                    sizeMB: 0,
                    downloading: false,
                    error: "Setup required first."
                )
                return
            }
        }

        await ensureStartedForDownloads()

        guard process?.isRunning == true, baseURL != nil else {
            let reason: String
            switch connectionState {
            case .error(let msg), .setupRequired(let msg):
                reason = msg
            default:
                reason = "Sidecar failed to start. Check Diagnostics → Sidecar Logs."
            }
            modelInventory[modelID] = ModelInventoryItem(
                id: modelID,
                downloaded: false,
                sizeMB: 0,
                downloading: false,
                error: reason
            )
            appendLog("ERROR starting download for \(modelID): \(reason)")
            return
        }

        guard let body = try? JSONSerialization.data(withJSONObject: ["model_id": modelID]),
              let req = authorizedRequest(path: "/v1/models/download", method: "POST", body: body, timeout: 15) else {
            modelInventory[modelID] = ModelInventoryItem(
                id: modelID,
                downloaded: false,
                sizeMB: 0,
                downloading: false,
                error: "Sidecar unavailable."
            )
            return
        }
        appendLog("Downloading model (parallel): \(modelID)…")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            if let decoded = try? JSONDecoder().decode(ModelInventoryResponse.self, from: data) {
                var dict: [String: ModelInventoryItem] = [:]
                for item in decoded.models { dict[item.id] = item }
                modelInventory = dict
            }
            startInventoryPolling()
        } catch {
            modelInventory[modelID] = ModelInventoryItem(
                id: modelID,
                downloaded: false,
                sizeMB: 0,
                downloading: false,
                error: error.localizedDescription
            )
            appendLog("ERROR starting download for \(modelID): \(error.localizedDescription)")
        }
    }

    func downloadModelsInParallel(_ modelIDs: [String]) {
        for id in modelIDs where !inventoryItem(for: id).downloaded && !inventoryItem(for: id).downloading {
            Task { await downloadModel(id) }
        }
    }

    /// Starts parallel downloads for any missing models in `modelIDs` and waits
    /// until all active downloads settle. Returns `true` only if every requested
    /// model is completely downloaded on disk.
    func downloadModelsAndWait(_ modelIDs: [String]) async -> Bool {
        await refreshModelInventory()
        let missing = modelIDs.filter { !inventoryItem(for: $0).downloaded }
        if missing.isEmpty {
            return true
        }

        appendLog("Auto-downloading \(missing.count) model(s) in parallel…")
        await withTaskGroup(of: Void.self) { group in
            for id in missing where !inventoryItem(for: id).downloading {
                group.addTask { @MainActor [weak self] in
                    await self?.downloadModel(id)
                }
            }
        }

        while !Task.isCancelled {
            let stillDownloading = missing.contains { inventoryItem(for: $0).downloading }
            if !stillDownloading {
                break
            }
            if inventoryPollTask == nil {
                await refreshModelInventory()
                if !missing.contains(where: { inventoryItem(for: $0).downloading }) {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(350))
        }

        guard !Task.isCancelled else { return false }
        await refreshModelInventory()
        return missing.allSatisfy { inventoryItem(for: $0).downloaded }
    }

    func cancelDownload(_ modelID: String) async {
        let prev = inventoryItem(for: modelID)
        modelInventory[modelID] = ModelInventoryItem(
            id: modelID,
            downloaded: prev.downloaded,
            sizeMB: prev.sizeMB,
            downloadedMB: prev.downloadedMB,
            totalMB: prev.totalMB,
            progress: prev.downloaded ? 1.0 : 0,
            downloading: false,
            error: ""
        )
        guard let body = try? JSONSerialization.data(withJSONObject: ["model_id": modelID]),
              let req = authorizedRequest(path: "/v1/models/cancel", method: "POST", body: body, timeout: 15) else {
            refreshLocalModelInventory()
            return
        }
        appendLog("Stopping download: \(modelID)…")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            if let decoded = try? JSONDecoder().decode(ModelInventoryResponse.self, from: data) {
                var dict: [String: ModelInventoryItem] = [:]
                for item in decoded.models { dict[item.id] = item }
                modelInventory = dict
            } else {
                refreshLocalModelInventory()
            }
            appendLog("Stopped download: \(modelID)")
        } catch {
            appendLog("ERROR stopping download for \(modelID): \(error.localizedDescription)")
            refreshLocalModelInventory()
        }
    }

    func clearAllCachedModels() async {
        let targets = cachedInventoryItems.map(\.id)
        for id in targets {
            await deleteModel(id)
        }
        await refreshModelInventory()
    }

    /// Unloads all resident MLX models, prompt KV caches, and Metal buffer cache from RAM
    /// without deleting any downloaded model files from disk.
    /// Returns the approximate amount of freed memory in MB, or `nil` if offline or failed.
    func clearMemory() async -> Double? {
        guard let req = authorizedRequest(path: "/v1/models/unload", method: "POST", timeout: 20) else {
            return nil
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                appendLog("Clear memory failed (HTTP \(code)).")
                return nil
            }
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let freedMB = (obj?["freed_mb"] as? NSNumber)?.doubleValue ?? 0
            let unloadedCount = (obj?["unloaded_count"] as? NSNumber)?.intValue ?? 0
            await refreshHealth()
            if freedMB > 0 {
                appendLog("Cleared memory: released \(ModelInventoryItem.formatMB(freedMB)) (\(unloadedCount) model(s) unloaded).")
            } else {
                appendLog("Cleared MLX memory cache (\(unloadedCount) model(s) unloaded).")
            }
            return freedMB
        } catch {
            appendLog("Clear memory error: \(error.localizedDescription)")
            return nil
        }
    }

    func deleteModel(_ modelID: String) async {
        if baseURL != nil,
           let body = try? JSONSerialization.data(withJSONObject: ["model_id": modelID]),
           let req = authorizedRequest(path: "/v1/models/delete", method: "POST", body: body, timeout: 30) {
            do {
                let (data, _) = try await URLSession.shared.data(for: req)
                if let decoded = try? JSONDecoder().decode(ModelInventoryResponse.self, from: data) {
                    var dict: [String: ModelInventoryItem] = [:]
                    for item in decoded.models { dict[item.id] = item }
                    modelInventory = dict
                } else {
                    refreshLocalModelInventory()
                }
                appendLog("Deleted model: \(modelID)")
                return
            } catch {
                appendLog("Sidecar delete failed, falling back to local delete: \(error.localizedDescription)")
            }
        }

        // Direct local delete when sidecar isn't running
        let fm = FileManager.default
        if let repoDir = modelDirectory(for: modelID), fm.fileExists(atPath: repoDir.path) {
            try? fm.removeItem(at: repoDir)
            if let root = modelsDirectory {
                let parent = repoDir.deletingLastPathComponent()
                if parent.standardizedFileURL != root.standardizedFileURL,
                   let items = try? fm.contentsOfDirectory(atPath: parent.path),
                   items.isEmpty {
                    try? fm.removeItem(at: parent)
                }
            }
        }
        appendLog("Deleted local model cache: \(modelID)")
        refreshLocalModelInventory()
    }

    private func startInventoryPolling() {
        inventoryPollTask?.cancel()
        inventoryPollTask = Task { @MainActor [weak self] in
            defer { self?.inventoryPollTask = nil }
            while let self, !Task.isCancelled {
                await self.refreshModelInventory()
                let stillDownloading = self.modelInventory.values.contains { $0.downloading }
                if !stillDownloading {
                    break
                }
                try? await Task.sleep(for: .milliseconds(350))
            }
        }
    }

    func runOneClickSetup(onReady: (@MainActor () async -> Void)? = nil) async {
        guard !isSettingUp else { return }
        guard let dir = locateSidecarDirectory() else {
            setupError = "Sidecar directory could not be found inside the project."
            connectionState = .error(setupError)
            return
        }
        let script = dir.appendingPathComponent("setup.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            setupError = "setup.sh not found."
            connectionState = .error(setupError)
            return
        }

        sidecarDirectory = dir
        isSettingUp = true
        setupProgress = 0.08
        setupStage = "Preparing local Python 3.12 environment…"
        setupError = ""
        connectionState = .loadingModels(setupStage)
        appendLog("Starting one-click setup…")

        let exitCode: Int32 = await withCheckedContinuation { continuation in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.currentDirectoryURL = dir
            proc.arguments = [script.path]

            let home = FileManager.default.homeDirectoryForCurrentUser.path
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home)/.local/bin:\(home)/.cargo/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["PYTHONUNBUFFERED"] = "1"
            proc.environment = env

            let out = Pipe()
            let err = Pipe()
            proc.standardOutput = out
            proc.standardError = err

            let handleLine: @Sendable (String) -> Void = { [weak self] chunk in
                Task { @MainActor [weak self] in
                    self?.consumeSetupOutput(chunk)
                }
            }

            out.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
                handleLine(str)
            }
            err.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
                handleLine(str)
            }

            proc.terminationHandler = { [weak self] p in
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                Task { @MainActor [weak self] in
                    self?.setupProcess = nil
                }
                continuation.resume(returning: p.terminationStatus)
            }

            do {
                try proc.run()
                self.setupProcess = proc
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                Task { @MainActor [weak self] in
                    self?.setupError = error.localizedDescription
                    self?.appendLog("Setup launch error: \(error.localizedDescription)")
                }
                continuation.resume(returning: -1)
            }
        }

        isSettingUp = false

        if exitCode == 0 && isVenvInstalled {
            setupProgress = 0.96
            setupStage = "Starting local voice engine…"
            appendLog("One-click setup complete — starting sidecar…")
            await start()
            if let onReady {
                await onReady()
            }
            setupProgress = 1.0
            setupStage = lastHealth?.ready == true ? "Ready" : "Engine ready"
        } else {
            let msg = setupError.isEmpty ? "Setup exited with code \(exitCode). Check Diagnostics → Sidecar Logs." : setupError
            setupError = msg
            setupStage = "Setup failed"
            connectionState = .setupRequired(msg)
            appendLog("ERROR: \(msg)")
        }
    }

    private func consumeSetupOutput(_ raw: String) {
        let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
        for line in lines where !line.isEmpty {
            appendLog(line)
            if line.hasPrefix("STAGE:") {
                let stage = String(line.dropFirst(6))
                setupStage = stage
                connectionState = .loadingModels(stage)
                if stage.localizedCaseInsensitiveContains("installer") {
                    setupProgress = max(setupProgress, 0.25)
                } else if stage.localizedCaseInsensitiveContains("python 3.12") {
                    setupProgress = max(setupProgress, 0.42)
                } else if stage.localizedCaseInsensitiveContains("mlx runtime") || stage.localizedCaseInsensitiveContains("verifying") {
                    setupProgress = max(setupProgress, 0.90)
                } else if stage.localizedCaseInsensitiveContains("mlx") {
                    setupProgress = max(setupProgress, 0.55)
                }
            } else if line.contains("Using Python:") {
                setupProgress = max(setupProgress, 0.14)
                setupStage = "Found Python 3.12…"
            } else if line.contains("Creating virtual environment") {
                setupProgress = max(setupProgress, 0.24)
                setupStage = "Creating local environment…"
            } else if line.contains("Downloading ") || line.contains("Collecting ") {
                setupProgress = min(0.82, max(setupProgress, 0.58) + 0.01)
            } else if line.contains("Installing collected packages") {
                setupProgress = max(setupProgress, 0.85)
                setupStage = "Installing MLX & audio packages…"
            } else if line.contains("environment is ready") {
                setupProgress = max(setupProgress, 0.94)
                setupStage = "Finalizing…"
            } else if line.contains("ERROR:") {
                setupError = line
                continue
            }
            connectionState = .loadingModels(setupStage)
        }
    }

    func start() async {
        if let process, process.isRunning {
            return
        }
        guard let dir = locateSidecarDirectory() else {
            connectionState = .setupRequired("Sidecar folder not found.")
            appendLog("ERROR: Could not locate Sidecar/server.py")
            return
        }
        sidecarDirectory = dir

        guard isVenvInstalled, let python = locatePythonExecutable() else {
            connectionState = .setupRequired("MLX virtual environment not installed yet.")
            appendLog("INFO: Run \(setupCommand) to install Python 3.12 + mlx-lm + mlx-audio.")
            return
        }

        let selectedPort = Self.findFreeLoopbackPort()
        guard selectedPort > 0 else {
            connectionState = .error("Could not allocate a local loopback port.")
            return
        }

        port = selectedPort
        authToken = Self.generateToken()
        connectionState = .starting
        appendLog("Starting MLX sidecar on 127.0.0.1:\(selectedPort)…")

        let proc = Process()
        proc.executableURL = python
        proc.currentDirectoryURL = dir
        proc.arguments = [
            "-m", "uvicorn",
            "server:app",
            "--host", "127.0.0.1",
            "--port", "\(selectedPort)",
            "--log-level", "warning"
        ]

        var env = ProcessInfo.processInfo.environment
        env["FREEFALL_TOKEN"] = authToken
        env["FREEFALL_PARENT_PID"] = "\(getpid())"
        let targetModelsDir = modelsDirectory ?? Self.defaultModelsDirectory
        try? FileManager.default.createDirectory(at: targetModelsDir, withIntermediateDirectories: true)
        env["FREEFALL_MODELS_DIR"] = targetModelsDir.path
        env["PYTHONUNBUFFERED"] = "1"
        proc.environment = env

        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        stdoutPipe = out
        stderrPipe = err

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in self?.appendMultiline(line) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let line = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor [weak self] in self?.appendMultiline(line) }
        }

        proc.terminationHandler = { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
                self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
                self.appendLog("Sidecar exited (status \(p.terminationStatus)).")
                self.process = nil
                self.port = 0
                if case .stopped = self.connectionState { return }
                if p.terminationStatus != 0 {
                    self.connectionState = .error("Sidecar exited unexpectedly (status \(p.terminationStatus)). Check Diagnostics → Sidecar Logs.")
                } else {
                    self.connectionState = .stopped
                }
            }
        }

        do {
            try proc.run()
            process = proc
            await waitUntilHealthy()
            if process?.isRunning == true {
                startHealthLoop()
            }
        } catch {
            port = 0
            connectionState = .error("Failed to launch sidecar: \(error.localizedDescription)")
            appendLog("ERROR: \(error.localizedDescription)")
        }
    }

    func stop() {
        healthTask?.cancel()
        healthTask = nil
        inventoryPollTask?.cancel()
        inventoryPollTask = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        connectionState = .stopped
        lastHealth = nil
        mcpStatus = nil
        port = 0

        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        if let sp = setupProcess, sp.isRunning {
            sp.terminate()
        }
        setupProcess = nil
    }

    func authorizedRequest(path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 30) -> URLRequest? {
        guard let baseURL else { return nil }
        let url = baseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if !authToken.isEmpty {
            req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func refreshHealth() async -> SidecarHealth? {
        guard let req = authorizedRequest(path: "/health", timeout: 4) else { return nil }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(SidecarHealth.self, from: data)
            lastHealth = decoded
            if decoded.loading {
                connectionState = .loadingModels(decoded.loadingStage)
            } else if !decoded.lastError.isEmpty {
                connectionState = .error(decoded.lastError)
            } else {
                connectionState = .ready
            }
            return decoded
        } catch {
            return nil
        }
    }

    private func waitUntilHealthy() async {
        for _ in 0..<40 {
            guard process?.isRunning == true else { return }
            if await refreshHealth() != nil {
                appendLog("Sidecar healthy on 127.0.0.1:\(port).")
                await refreshMCPStatus()
                return
            }
            try? await Task.sleep(for: .milliseconds(350))
        }
        if !connectionState.isReady {
            connectionState = .error("Sidecar did not respond to /health in time.")
        }
    }

    private func startHealthLoop() {
        healthTask?.cancel()
        healthTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, self.process?.isRunning == true {
                _ = await self.refreshHealth()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func appendMultiline(_ raw: String) {
        let lines = raw.split(whereSeparator: \.isNewline).map(String.init)
        for line in lines where !line.isEmpty {
            appendLog(line)
        }
    }

    func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        logs.append("[\(formatter.string(from: Date()))] \(message)")
        if logs.count > 200 {
            logs.removeFirst(logs.count - 200)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - MCP Servers

    func refreshMCPStatus() async {
        guard let req = authorizedRequest(path: "/v1/mcp/status", timeout: 5) else { return }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            mcpStatus = try JSONDecoder().decode(MCPStatusResponse.self, from: data)
        } catch {
            appendLog("MCP status error: \(error.localizedDescription)")
        }
    }

    func reloadMCPServers() async {
        guard let req = authorizedRequest(path: "/v1/mcp/reload", method: "POST", timeout: 15) else { return }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            mcpStatus = try JSONDecoder().decode(MCPStatusResponse.self, from: data)
            appendLog("MCP servers reloaded (\(mcpStatus?.tools.count ?? 0) tools).")
        } catch {
            appendLog("MCP reload error: \(error.localizedDescription)")
        }
    }

    func setMCPServerEnabled(_ name: String, enabled: Bool) async {
        guard let body = try? JSONSerialization.data(withJSONObject: ["name": name, "enabled": enabled]),
              let req = authorizedRequest(path: "/v1/mcp/server/toggle", method: "POST", body: body, timeout: 15) else {
            return
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            mcpStatus = try JSONDecoder().decode(MCPStatusResponse.self, from: data)
            appendLog("MCP server '\(name)' \(enabled ? "enabled" : "disabled").")
        } catch {
            appendLog("MCP toggle error: \(error.localizedDescription)")
        }
    }

    // MARK: - Locators

    private func locateSidecarDirectory() -> URL? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Sidecar"),
           fm.fileExists(atPath: bundled.appendingPathComponent("server.py").path) {
            return prepareWritableSidecarDirectory(from: bundled)
        }

        // Source-relative lookup for Xcode development runs
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<5 {
            let candidate = dir.appendingPathComponent("Sidecar")
            if fm.fileExists(atPath: candidate.appendingPathComponent("server.py").path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }
        return nil
    }

    /// Copies the lightweight bundled Sidecar scripts into ~/Library/Application Support/Freefall/Sidecar/
    /// so setup.sh can safely create .venv/.tools without modifying the signed /Applications/Freefall.app bundle.
    private func prepareWritableSidecarDirectory(from bundled: URL) -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return bundled
        }
        let target = appSupport.appendingPathComponent("Freefall/Sidecar", isDirectory: true)
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            let files = try fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: [.isDirectoryKey])
            for src in files {
                let name = src.lastPathComponent
                if name == ".venv" || name == ".tools" || name == "__pycache__" || name.hasPrefix(".DS_Store") {
                    continue
                }
                let dst = target.appendingPathComponent(name)
                if fm.fileExists(atPath: dst.path) {
                    if fm.contentsEqual(atPath: src.path, andPath: dst.path) {
                        continue
                    }
                    try fm.removeItem(at: dst)
                }
                try fm.copyItem(at: src, to: dst)
                if name == "setup.sh" {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dst.path)
                }
            }
            return target
        } catch {
            appendLog("ERROR preparing Sidecar directory: \(error.localizedDescription)")
            return bundled
        }
    }

    private func locatePythonExecutable() -> URL? {
        guard let dir = locateSidecarDirectory() else { return nil }
        let venvPy = dir.appendingPathComponent(".venv/bin/python3")
        if FileManager.default.isExecutableFile(atPath: venvPy.path) {
            return venvPy
        }
        return nil
    }

    // MARK: - Security & Networking Helpers

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func findFreeLoopbackPort() -> Int {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return 0 }
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return 0 }

        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        guard nameResult == 0 else { return 0 }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    func synthesizeVoicePreview(voiceID: String, speed: Double) async throws -> Data {
        if baseURL == nil {
            await start()
        }
        guard let base = baseURL else {
            throw NSError(domain: "Freefall", code: 1, userInfo: [NSLocalizedDescriptionKey: "Engine is not running."])
        }
        var req = URLRequest(url: base.appendingPathComponent("v1/tts/preview"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "voice": voiceID,
            "speed": speed,
            "text": "Hey, I am Freefall. This is how I sound."
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            let msg: String
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let detail = obj["detail"] as? String {
                msg = detail
            } else {
                msg = "Preview failed (\(http.statusCode))."
            }
            throw NSError(domain: "Freefall", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return data
    }
}
