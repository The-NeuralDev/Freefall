import AppKit
import AVFoundation
import SwiftUI

struct ModelsVoicePopoverView: View {
    @Bindable var appState: AppState

    private var stackIDs: [String] {
        appState.activeStackModelIDs
    }

    private var extraCachedItems: [ModelInventoryItem] {
        let activeSet = Set(stackIDs)
        return appState.voice.sidecar.cachedInventoryItems.filter { !activeSet.contains($0.id) }
    }

    var body: some View {
        let sidecar = appState.voice.sidecar
        let missing = stackIDs.filter { !sidecar.inventoryItem(for: $0).downloaded && !sidecar.inventoryItem(for: $0).downloading }

        VStack(alignment: .leading, spacing: 12) {
            // Minimal header
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Models")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    HStack(spacing: 4) {
                        Text("\(ModelInventoryItem.formatMB(sidecar.totalCachedMB)) cached")
                            .foregroundStyle(FreefallTheme.textTertiary)
                        Text("·")
                            .foregroundStyle(FreefallTheme.textTertiary)
                        Text(String(format: "%.1f GB free", sidecar.freeDiskGB))
                            .foregroundStyle(sidecar.freeDiskGB < 3 ? FreefallTheme.warning : FreefallTheme.live)
                    }
                    .font(.system(size: 10.5, design: .monospaced))
                }

                Spacer(minLength: 8)

                if !missing.isEmpty && sidecar.activeDownloadCount == 0 {
                    Button {
                        sidecar.downloadModelsInParallel(missing)
                    } label: {
                        Text("Download All")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                } else if !sidecar.cachedInventoryItems.isEmpty && sidecar.activeDownloadCount == 0 {
                    Button {
                        Task { await sidecar.clearAllCachedModels() }
                    } label: {
                        Label("Delete All", systemImage: "trash")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .destructive, compact: true))
                    .help("Deletes all downloaded model files from disk.")
                }
            }

            Divider().overlay(FreefallTheme.border)

            // Clean single-line model rows
            VStack(spacing: 6) {
                if let llm = LLMModelOption.defaults.first {
                    compactModelRow(role: "LLM", modelID: llm.id, name: llm.label, estimatedSize: llm.sizeLabel)
                }
                if let stt = STTModelOption.defaults.first {
                    compactModelRow(role: "STT", modelID: stt.id, name: stt.label, estimatedSize: stt.sizeLabel)
                }
                if let tts = TTSModelOption.defaults.first {
                    compactModelRow(role: "TTS", modelID: tts.id, name: tts.label, estimatedSize: tts.sizeLabel)
                }

                ForEach(extraCachedItems) { item in
                    let size = sidecar.cachedSizeMB(for: item)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(item.downloaded ? FreefallTheme.live : FreefallTheme.warning)
                            .frame(width: 6, height: 6)
                        Text(displayName(for: item.id))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(FreefallTheme.textPrimary)
                            .lineLimit(1)
                        if !item.downloaded {
                            Text("Partial")
                                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                .foregroundStyle(FreefallTheme.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(FreefallTheme.warning.opacity(0.14)))
                        }
                        Spacer(minLength: 6)
                        Text(ModelInventoryItem.formatMB(size))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                        Button {
                            Task { await sidecar.deleteModel(item.id) }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 10.5))
                                .foregroundStyle(FreefallTheme.critical)
                                .frame(width: 24, height: 24)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FreefallTheme.critical.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .help("Delete \(displayName(for: item.id))")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(FreefallTheme.surface)
                    )
                }
            }

            Text("Engine starts and loads automatically. Adjust voice in Settings.")
                .font(.system(size: 10.5))
                .foregroundStyle(FreefallTheme.textTertiary)
        }
        .padding(14)
        .frame(width: 348)
        .background(FreefallTheme.sidebar)
        .environment(\.colorScheme, .dark)
        .task {
            await appState.voice.sidecar.refreshModelInventory()
        }
    }

    private func compactModelRow(
        role: String,
        modelID: String,
        name: String,
        estimatedSize: String
    ) -> some View {
        let sidecar = appState.voice.sidecar
        let item = sidecar.inventoryItem(for: modelID)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(
                        item.downloaded ? FreefallTheme.live
                            : item.downloading ? FreefallTheme.warning
                            : FreefallTheme.textTertiary.opacity(0.5)
                    )
                    .frame(width: 6, height: 6)

                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(FreefallTheme.textPrimary)
                    .lineLimit(1)

                Text(role)
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.white.opacity(0.06)))

                Spacer(minLength: 6)

                Text(item.downloaded ? item.formattedSize : estimatedSize)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(item.downloaded ? FreefallTheme.textSecondary : FreefallTheme.textTertiary)

                if item.downloading {
                    Button {
                        Task { await sidecar.cancelDownload(modelID) }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(FreefallTheme.warning)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FreefallTheme.warning.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                    .help("Stop download")
                } else if item.downloaded {
                    Button {
                        Task { await sidecar.deleteModel(modelID) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                            .foregroundStyle(FreefallTheme.critical)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(FreefallTheme.critical.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .help("Delete \(name) (\(item.formattedSize))")
                } else {
                    Button {
                        Task { await sidecar.downloadModel(modelID) }
                    } label: {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 11))
                            .foregroundStyle(FreefallTheme.textPrimary)
                            .frame(width: 24, height: 24)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.white.opacity(0.09)))
                    }
                    .buttonStyle(.plain)
                    .help("Download \(name)")
                }
            }

            if !item.error.isEmpty {
                Text(item.error)
                    .font(.system(size: 10))
                    .foregroundStyle(FreefallTheme.critical)
            } else if item.downloading {
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: item.progress, total: 1.0)
                        .tint(Color(red: 0.325, green: 0.824, blue: 0.863))
                    Text(item.formattedDownloadProgress)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(FreefallTheme.warning)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(FreefallTheme.surface)
        )
    }

    private func displayName(for modelID: String) -> String {
        if let llm = LLMModelOption.defaults.first(where: { $0.id == modelID }) { return llm.label }
        if let stt = STTModelOption.defaults.first(where: { $0.id == modelID }) { return stt.label }
        if let tts = TTSModelOption.defaults.first(where: { $0.id == modelID }) { return tts.label }
        return modelID.components(separatedBy: "/").last ?? modelID
    }
}

struct ModelsVoiceView: View {
    @Bindable var appState: AppState

    var body: some View {
        ModelsVoicePopoverView(appState: appState)
    }
}

// MARK: - Dedicated Settings Tab

struct SettingsView: View {
    @Bindable var appState: AppState
    @State private var isLoadingPreview = false
    @State private var isPlayingPreview = false
    @State private var previewError = ""
    @State private var previewPlayer: AVAudioPlayer?
    @State private var previewDelegate: VoicePreviewDelegate?
    @State private var isClearingMemory = false
    @State private var memoryStatusMessage = ""
    @State private var showDeleteModelsConfirm = false
    @State private var showLicensesSheet = false

    private var appVersionLabel: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let cleaned = (short ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "1.0" {
            return "1.0.0"
        }
        return cleaned
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                orbCard
                voicePreferencesCard
                modelStorageCard
                mcpCard
                personaCard
                aboutFooter
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear {
            stopVoicePreview()
        }
        .task {
            await appState.voice.sidecar.refreshMCPStatus()
        }
        .sheet(isPresented: $showLicensesSheet) {
            OpenSourceLicensesSheet(version: appVersionLabel)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Settings")
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(FreefallTheme.textPrimary)
            Text("Floating orb, speech defaults, model storage, built-in tools, and persona.")
                .font(.system(size: 13))
                .foregroundStyle(FreefallTheme.textSecondary)
        }
        .padding(.trailing, 76)
    }

    // MARK: - Floating Orb & Appearance

    private var orbCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionEyebrow("Floating Orb")

            HStack(spacing: 14) {
                // Mini orb preview matching the smooth translucent black radial fade
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                stops: [
                                    .init(color: Color.black.opacity(0.38), location: 0.00),
                                    .init(color: Color.black.opacity(0.25), location: 0.34),
                                    .init(color: Color.black.opacity(0.11), location: 0.62),
                                    .init(color: Color.black.opacity(0.03), location: 0.82),
                                    .init(color: .clear, location: 1.00)
                                ],
                                center: .center,
                                startRadius: 1,
                                endRadius: 22
                            )
                        )
                    AIOrbView(
                        state: appState.orbState,
                        displaySize: 34,
                        presetBucket: .sm,
                        dotSizeMultiplier: 1.25,
                        audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : 0,
                        settleAfterSeconds: nil
                    )
                }
                .frame(width: 44, height: 44)
                .opacity(appState.neverShowFloatingOrb ? 0.35 : 1)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Never show floating orb")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text("The floating orb appears automatically during live conversations. Turn this on to keep it hidden.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textSecondary)
                }

                Spacer(minLength: 12)

                if appState.isOrbVisible && !appState.neverShowFloatingOrb {
                    Button("Center") {
                        appState.orbPanel.positionTopCenter()
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                    .help("Snap the floating orb back to the top-center of your screen")
                }

                Toggle("Never show floating orb", isOn: $appState.neverShowFloatingOrb)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
    }

    // MARK: - Voice & Speech Preferences

    private var voicePreferencesCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                sectionEyebrow("Voice & Speech")
                Text("Default language, voice, and speaking pace.")
                    .font(.system(size: 12))
                    .foregroundStyle(FreefallTheme.textSecondary)
            }

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Speech Language")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Picker("", selection: $appState.selectedSTTLanguage) {
                        ForEach(STTLanguageOption.defaults) { lang in
                            Text(lang.label).tag(lang.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Streaming Delay")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Picker("", selection: $appState.selectedSTTDelayMs) {
                        ForEach(STTDelayOption.defaults) { delay in
                            Text(delay.label).tag(delay.ms)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider().overlay(FreefallTheme.border)

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Voice Settings")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Picker("", selection: $appState.selectedVoiceID) {
                        ForEach(KokoroVoiceOption.defaults) { voice in
                            Text(voice.label).tag(voice.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        if isPlayingPreview || isLoadingPreview {
                            stopVoicePreview()
                        } else {
                            playVoicePreview()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if isLoadingPreview {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Generating preview…")
                            } else {
                                Image(systemName: isPlayingPreview ? "stop.fill" : "play.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(isPlayingPreview ? "Stop Preview" : "Preview Voice")
                            }
                        }
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                    .disabled(!appState.voice.sidecar.inventoryItem(for: TTSModelOption.kokoroID).downloaded)
                    .padding(.top, 2)
                    .help(
                        appState.voice.sidecar.inventoryItem(for: TTSModelOption.kokoroID).downloaded
                            ? (isPlayingPreview ? "Stop voice preview" : "Listen to a short sample of the selected voice")
                            : "Download voice model to preview voices"
                    )

                    if !previewError.isEmpty {
                        Text(previewError)
                            .font(.system(size: 10.5))
                            .foregroundStyle(FreefallTheme.critical)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Speech Speed")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(FreefallTheme.textTertiary)
                        Spacer()
                        Text(String(format: "%.2f×", appState.speechSpeed))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textPrimary)
                    }
                    Slider(value: $appState.speechSpeed, in: 0.85...1.25, step: 0.05)
                        .tint(Color.white)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
    }

    // MARK: - Model Storage Path

    private var modelStorageCard: some View {
        let sidecar = appState.voice.sidecar

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    sectionEyebrow("Model Storage")
                    Text("Folder where local AI models are downloaded and stored.")
                        .font(.system(size: 12))
                        .foregroundStyle(FreefallTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    Text("\(ModelInventoryItem.formatMB(sidecar.totalCachedMB)) used")
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Text("·")
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Text(String(format: "%.1f GB free", sidecar.freeDiskGB))
                        .foregroundStyle(sidecar.freeDiskGB < 3 ? FreefallTheme.warning : FreefallTheme.live)
                }
                .font(.system(size: 10.5, design: .monospaced))
            }

            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(FreefallTheme.textSecondary)
                Text(sidecar.displayModelsPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(sidecar.modelsDirectory?.path ?? SidecarSupervisor.defaultModelsDirectory.path)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.black.opacity(0.24)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(FreefallTheme.border, lineWidth: 0.75))

            HStack(spacing: 8) {
                Button {
                    chooseModelsFolder()
                } label: {
                    Label("Choose Folder…", systemImage: "folder.badge.gearshape")
                }
                .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))

                Button {
                    if let url = sidecar.modelsDirectory {
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("Reveal", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))

                if sidecar.isUsingCustomModelsDirectory {
                    Button("Reset Default") {
                        sidecar.setModelsDirectory(nil)
                    }
                    .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
                }

                Spacer()

                let isLoadingSidecar: Bool = {
                    if case .loadingModels = sidecar.connectionState { return true }
                    return false
                }()
                let hasResidentMemory = sidecar.baseURL != nil
                    && (!(sidecar.lastHealth?.loadedModels.isEmpty ?? true) || (sidecar.lastHealth?.memoryMB ?? 0) > 0)
                let canClearMemory = hasResidentMemory && !isClearingMemory && !appState.isSessionActive && !isLoadingSidecar

                Button {
                    clearModelMemory()
                } label: {
                    if isClearingMemory {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Clearing…")
                        }
                    } else {
                        Label("Clear Memory", systemImage: "memorychip")
                    }
                }
                .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                .disabled(!canClearMemory)
                .help(
                    appState.isSessionActive
                        ? "Stop the active conversation before clearing memory."
                        : (sidecar.baseURL == nil
                            ? "Engine is offline — no models are loaded in memory."
                            : (hasResidentMemory
                                ? "Unload models and MLX cache from RAM without deleting files from disk."
                                : "No models are currently loaded in memory."))
                )

                if !sidecar.cachedInventoryItems.isEmpty && sidecar.activeDownloadCount == 0 {
                    Button {
                        showDeleteModelsConfirm = true
                    } label: {
                        Label("Delete Models", systemImage: "trash")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .destructive, compact: true))
                    .help("Deletes all downloaded model files from disk (frees \(ModelInventoryItem.formatMB(sidecar.totalCachedMB))).")
                }
            }

            if !memoryStatusMessage.isEmpty {
                Text(memoryStatusMessage)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(FreefallTheme.live)
            }
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
        .confirmationDialog(
            "Delete all downloaded models?",
            isPresented: $showDeleteModelsConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Models", role: .destructive) {
                Task { await sidecar.clearAllCachedModels() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes \(ModelInventoryItem.formatMB(sidecar.totalCachedMB)) of model files from disk. You can re-download them anytime.")
        }
    }

    private func clearModelMemory() {
        guard !isClearingMemory else { return }
        isClearingMemory = true
        memoryStatusMessage = ""
        Task {
            let freed = await appState.voice.sidecar.clearMemory()
            isClearingMemory = false
            if let freed {
                appState.metrics.memoryMB = 0
                memoryStatusMessage = freed > 0
                    ? "Released \(ModelInventoryItem.formatMB(freed)) from memory."
                    : "Memory released."
                try? await Task.sleep(for: .seconds(4))
                if !isClearingMemory {
                    memoryStatusMessage = ""
                }
            } else {
                memoryStatusMessage = "Could not release memory — engine unavailable."
            }
        }
    }

    private func chooseModelsFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Model Storage Folder"
        panel.prompt = "Select Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if let current = appState.voice.sidecar.modelsDirectory {
            panel.directoryURL = current
        }
        if panel.runModal() == .OK, let selected = panel.url {
            appState.voice.sidecar.setModelsDirectory(selected)
        }
    }

    // MARK: - Built-in Tools (MCP)

    private var mcpCard: some View {
        let sidecar = appState.voice.sidecar
        let servers = sidecar.mcpStatus?.servers ?? []
        let toolCount = sidecar.mcpStatus?.tools.count ?? 0
        let connectedCount = servers.filter(\.connected).count

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                sectionEyebrow("Built-in Tools (MCP)")
                Text(
                    sidecar.mcpStatus == nil
                        ? "Offline Mac helpers plus live web search, news, and webpage reading."
                        : "\(toolCount) tool\(toolCount == 1 ? "" : "s") active across \(connectedCount) server\(connectedCount == 1 ? "" : "s")."
                )
                .font(.system(size: 12))
                .foregroundStyle(FreefallTheme.textSecondary)
            }

            Spacer(minLength: 12)

            Button {
                Task { await sidecar.reloadMCPServers() }
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
            .disabled(sidecar.baseURL == nil)

            Toggle("Enable built-in tools", isOn: $appState.mcpToolsEnabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
    }

    // MARK: - System Persona

    private var personaCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionEyebrow("System Persona")
                Spacer()
                Button("Reset Default") {
                    appState.systemPrompt = AppState.defaultSystemPrompt
                }
                .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
            }

            TextEditor(text: $appState.systemPrompt)
                .font(.system(size: 12.5))
                .foregroundStyle(FreefallTheme.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 92)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.24)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FreefallTheme.border, lineWidth: 0.75))
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
    }

    // MARK: - Helpers

    private func playVoicePreview() {
        stopVoicePreview()
        previewError = ""
        isLoadingPreview = true
        let voiceID = appState.selectedVoiceID
        let speed = appState.speechSpeed

        Task {
            do {
                let wavData = try await appState.voice.sidecar.synthesizeVoicePreview(voiceID: voiceID, speed: speed)
                guard !Task.isCancelled else { return }
                let player = try AVAudioPlayer(data: wavData)
                let delegate = VoicePreviewDelegate {
                    Task { @MainActor in
                        self.isPlayingPreview = false
                        self.previewPlayer = nil
                        self.previewDelegate = nil
                    }
                }
                player.delegate = delegate
                player.prepareToPlay()
                self.previewDelegate = delegate
                self.previewPlayer = player
                self.isLoadingPreview = false
                self.isPlayingPreview = player.play()
                if !self.isPlayingPreview {
                    self.previewError = "Could not play preview."
                }
            } catch {
                self.isLoadingPreview = false
                self.isPlayingPreview = false
                self.previewError = error.localizedDescription
            }
        }
    }

    private func stopVoicePreview() {
        previewPlayer?.stop()
        previewPlayer = nil
        previewDelegate = nil
        isLoadingPreview = false
        isPlayingPreview = false
    }

    private var aboutFooter: some View {
        VStack(spacing: 10) {
            Divider()
                .overlay(FreefallTheme.border)
                .padding(.top, 4)

            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("Freefall V\(appVersionLabel)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(FreefallTheme.textSecondary)
                    Text("·")
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Text("Local-only · Open Source (MIT)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textTertiary)
                }

                Spacer()

                Button {
                    showLicensesSheet = true
                } label: {
                    Label("Open-Source Licenses", systemImage: "doc.text")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
            }
            .padding(.top, 2)
        }
        .padding(.bottom, 6)
    }

    private func sectionEyebrow(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(FreefallTheme.textTertiary)
            .tracking(0.6)
    }
}

private struct LicenseEntry: Identifiable {
    let id = UUID()
    let name: String
    let license: String
    let role: String
    let url: String
}

private struct OpenSourceLicensesSheet: View {
    let version: String
    @Environment(\.dismiss) private var dismiss

    private let softwareLicenses: [LicenseEntry] = [
        LicenseEntry(name: "Freefall", license: "MIT License", role: "macOS voice companion & local sidecar", url: "https://opensource.org/licenses/MIT"),
        LicenseEntry(name: "MLX / mlx-lm", license: "MIT License", role: "Apple Silicon tensor runtime & LLM inference", url: "https://github.com/ml-explore/mlx"),
        LicenseEntry(name: "mlx-audio", license: "MIT License", role: "Local speech recognition & TTS bindings for MLX", url: "https://github.com/Blaizzy/mlx-audio"),
        LicenseEntry(name: "FastAPI / Uvicorn / Pydantic", license: "MIT / BSD-3-Clause", role: "Loopback-only local inference API", url: "https://fastapi.tiangolo.com"),
        LicenseEntry(name: "Hugging Face Hub", license: "Apache-2.0", role: "Local model download & cache management", url: "https://github.com/huggingface/huggingface_hub"),
        LicenseEntry(name: "Misaki", license: "Apache-2.0", role: "Grapheme-to-phoneme engine for Kokoro", url: "https://github.com/hexgrad/misaki"),
        LicenseEntry(name: "spaCy", license: "MIT License", role: "Linguistic tokenization for English G2P", url: "https://spacy.io"),
        LicenseEntry(name: "Phonemizer / eSpeak NG", license: "GPL-3.0", role: "Fallback phonemization runtime", url: "https://github.com/espeak-ng/espeak-ng"),
        LicenseEntry(name: "ddgs & requests", license: "MIT / Apache-2.0", role: "Optional live web search MCP helper", url: "https://github.com/deedy5/ddgs"),
        LicenseEntry(name: "ai-orb (21st.dev)", license: "MIT-style reference port", role: "Particle orb visual inspiration (konsstepnov/ai-orb)", url: "https://21st.dev")
    ]

    private let modelLicenses: [LicenseEntry] = [
        LicenseEntry(name: "Gemma 4 E4B IT (4-bit MLX)", license: "Gemma Terms of Use", role: "Local reasoning & tool-calling LLM (Google / mlx-community)", url: "https://ai.google.dev/gemma/terms"),
        LicenseEntry(name: "Nemotron 3.5 ASR Streaming 0.6B", license: "NVIDIA Open Model License", role: "Streaming speech recognition (NVIDIA / mlx-community)", url: "https://huggingface.co/mlx-community"),
        LicenseEntry(name: "Kokoro-82M-bf16", license: "Apache-2.0", role: "Local 24 kHz neural text-to-speech (hexgrad / mlx-community)", url: "https://huggingface.co/hexgrad/Kokoro-82M")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open-Source Licenses")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text("Freefall V\(version) · Third-party software & model notices")
                        .font(.system(size: 12))
                        .foregroundStyle(FreefallTheme.textSecondary)
                }
                Spacer()
                Button("Done") {
                    dismiss()
                }
                .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
            }

            Divider().overlay(FreefallTheme.border)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    licenseSection(title: "SOFTWARE & LIBRARIES", entries: softwareLicenses)
                    licenseSection(title: "LOCAL AI MODELS (DOWNLOADED SEPARATELY)", entries: modelLicenses)

                    Text("Freefall bundles no model weights inside the application image. Models are downloaded directly from Hugging Face to your chosen local folder and remain subject to their respective upstream licenses. eSpeak NG / Phonemizer are installed as separate Python dependencies under GPL-3.0 during one-click setup.")
                        .font(.system(size: 11))
                        .foregroundStyle(FreefallTheme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(22)
        .frame(width: 540, height: 500)
        .background(FreefallTheme.sidebar)
        .environment(\.colorScheme, .dark)
    }

    private func licenseSection(title: String, entries: [LicenseEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(FreefallTheme.textTertiary)
                .tracking(0.6)

            VStack(spacing: 6) {
                ForEach(entries) { entry in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(FreefallTheme.textPrimary)
                            Text(entry.role)
                                .font(.system(size: 11))
                                .foregroundStyle(FreefallTheme.textSecondary)
                        }
                        Spacer(minLength: 8)
                        Text(entry.license)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                        if let link = URL(string: entry.url) {
                            Button {
                                NSWorkspace.shared.open(link)
                            } label: {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(FreefallTheme.textTertiary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Open \(entry.url)")
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(FreefallTheme.surface)
                    )
                }
            }
        }
    }
}

private final class VoicePreviewDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    private let onFinish: () -> Void

    init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }
}
