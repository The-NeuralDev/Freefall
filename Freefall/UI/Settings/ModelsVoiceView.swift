import SwiftUI

struct ModelsVoiceView: View {
    @Bindable var appState: AppState

    private let smartStackIDs = [
        "lukey03/Qwen3.5-9B-abliterated-MLX-4bit",
        "mlx-community/parakeet-tdt-0.6b-v3",
        "mlx-community/Kokoro-82M-bf16"
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                sidecarCard
                modeSelector

                // Show both stacks clearly so users can download/delete any model in parallel
                // without flipping toggles back and forth.
                if appState.voiceMode == .nativeAudio {
                    nativeAudioConfig
                    smartStackConfig
                } else {
                    smartStackConfig
                    nativeAudioConfig
                }

                personaCard
            }
            .padding(28)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            await appState.voice.sidecar.refreshModelInventory()
        }
    }

    private var header: some View {
        let sidecar = appState.voice.sidecar
        return HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Models & Voice")
                    .font(.system(size: 24, weight: .semibold, design: .rounded))
                    .foregroundStyle(FreefallTheme.textPrimary)
                Text("Everything runs locally on \(appState.hardware.chipName) (\(appState.hardware.memoryGB) GB unified memory).")
                    .font(.system(size: 13))
                    .foregroundStyle(FreefallTheme.textSecondary)
            }

            Spacer()

            HStack(spacing: 10) {
                if sidecar.activeDownloadCount > 0 {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("\(sidecar.activeDownloadCount) downloading")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(FreefallTheme.warning)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .studioCard(cornerRadius: 10)
                }

                HStack(spacing: 6) {
                    Text(ModelInventoryItem.formatMB(sidecar.totalCachedMB))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text("cached")
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Text("·")
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Text(String(format: "%.1f GB", sidecar.freeDiskGB))
                        .foregroundStyle(sidecar.freeDiskGB < 3 ? FreefallTheme.warning : FreefallTheme.live)
                    Text("free")
                        .foregroundStyle(FreefallTheme.textTertiary)
                }
                .font(.system(size: 11, design: .monospaced))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .studioCard(cornerRadius: 10)
            }
        }
    }

    private var sidecarCard: some View {
        let sidecar = appState.voice.sidecar
        let isModelLoading = sidecar.lastHealth?.loading == true || appState.isLoadingMode
        let isBusy = sidecar.isSettingUp || isModelLoading
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Local MLX Engine")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text(sidecar.isSettingUp ? sidecar.setupStage : sidecar.connectionState.label)
                        .font(.system(size: 12))
                        .foregroundStyle(
                            isBusy ? FreefallTheme.warning
                                : (sidecar.connectionState.isReady && sidecar.lastHealth?.ready == true) ? FreefallTheme.live
                                : sidecar.isVenvInstalled ? FreefallTheme.textSecondary
                                : FreefallTheme.warning
                        )
                }

                Spacer()

                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else if sidecar.isVenvInstalled {
                    Button(sidecar.connectionState.isReady && sidecar.lastHealth?.ready == true ? "Reload Active Mode" : "Start & Load Mode") {
                        Task { await appState.voice.ensureModeLoaded(appState.voiceMode) }
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                } else {
                    Button(sidecar.setupError.isEmpty ? "Set Up Engine" : "Retry Setup") {
                        Task { await appState.setupEngineAndLoadActiveMode() }
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                }
            }

            if sidecar.isSettingUp {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: sidecar.setupProgress, total: 1.0)
                        .tint(Color.white)
                    Text("Setting up Python 3.12, MLX, and your selected voice model automatically — no Terminal needed.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textTertiary)
                }
            } else if isModelLoading {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Color.white)
                    Text("Loading weights into Apple Silicon unified memory — Conversation unlocks once ready.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textTertiary)
                }
            } else if !sidecar.isVenvInstalled {
                Text(
                    sidecar.setupError.isEmpty
                        ? "One click installs the local MLX runtime and starts the engine automatically."
                        : sidecar.setupError
                )
                .font(.system(size: 12))
                .foregroundStyle(sidecar.setupError.isEmpty ? FreefallTheme.textSecondary : FreefallTheme.critical)
            } else if let health = sidecar.lastHealth {
                HStack(spacing: 14) {
                    statChip(label: "Active Mode", value: health.mode == "native_audio" ? "Native Audio" : "Smart Uncensored")
                    statChip(label: "MLX Memory", value: "\(Int(health.memoryMB)) MB")
                    statChip(label: "Models Loaded", value: "\(health.loadedModels.count)")
                }
            }
        }
        .padding(16)
        .studioCard(cornerRadius: 14)
    }

    private var modeSelector: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Audio Pipeline")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textPrimary)
                Spacer()
                HStack(spacing: 8) {
                    Text("Ultra-Low-Latency Native Audio")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FreefallTheme.textSecondary)
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { appState.isUltraLowLatencyNativeAudioEnabled },
                            set: { appState.isUltraLowLatencyNativeAudioEnabled = $0 }
                        )
                    )
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(appState.isEngineBusy)
                }
            }

            HStack(spacing: 12) {
                ForEach(VoiceMode.allCases) { mode in
                    let selected = appState.voiceMode == mode
                    Button {
                        Task { await appState.voice.switchMode(mode) }
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(mode.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(FreefallTheme.textPrimary)
                                Spacer()
                                if selected {
                                    Text("Active")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color.black)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.white))
                                }
                            }
                            Text(mode.subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(FreefallTheme.textSecondary)
                                .multilineTextAlignment(.leading)

                            HStack(spacing: 10) {
                                Text(mode.estimatedRAMLabel)
                                Text("·")
                                Text(mode.expectedLatencyLabel)
                            }
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textTertiary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .fill(selected ? FreefallTheme.surfaceElevated : FreefallTheme.surface)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 13, style: .continuous)
                                .strokeBorder(selected ? FreefallTheme.borderStrong : FreefallTheme.border, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isEngineBusy)
                    .opacity(appState.isEngineBusy ? 0.55 : 1)
                }
            }
        }
    }

    private var smartStackConfig: some View {
        let sidecar = appState.voice.sidecar
        let missing = smartStackIDs.filter { !sidecar.inventoryItem(for: $0).downloaded && !sidecar.inventoryItem(for: $0).downloading }

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Text("Smart Uncensored Stack")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    if appState.voiceMode == .smartUncensored {
                        activeBadge
                    }
                }
                Spacer()
                if !missing.isEmpty {
                    Button {
                        sidecar.downloadModelsInParallel(missing)
                    } label: {
                        Label("Download All (\(missing.count))", systemImage: "icloud.and.arrow.down")
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Reasoning Model")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .padding(.horizontal, 6)

                ForEach(LLMModelOption.defaults) { option in
                    let selected = appState.selectedLLMModel == option.id
                    modelRow(
                        id: option.id,
                        title: option.label,
                        detail: option.detail,
                        estimatedSize: option.sizeLabel,
                        selected: selected,
                        onSelect: {
                            if appState.selectedLLMModel != option.id {
                                appState.selectedLLMModel = option.id
                                if appState.isSessionActive { appState.stopSession() }
                            }
                        }
                    )
                }

                Divider().overlay(FreefallTheme.border).padding(.vertical, 4)

                modelRow(
                    id: "mlx-community/parakeet-tdt-0.6b-v3",
                    title: "Parakeet TDT 0.6B v3 (STT)",
                    detail: "Speech-to-text · English + 25 European languages",
                    estimatedSize: "~1.2 GB",
                    selected: true,
                    showRadio: false,
                    onSelect: {}
                )

                modelRow(
                    id: "mlx-community/Kokoro-82M-bf16",
                    title: "Kokoro 82M (TTS)",
                    detail: "Studio-crisp streaming voice · 24 kHz",
                    estimatedSize: "~320 MB",
                    selected: true,
                    showRadio: false,
                    onSelect: {}
                )

                Divider().overlay(FreefallTheme.border).padding(.vertical, 4)

                HStack {
                    Text("Voice (Kokoro-82M)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FreefallTheme.textSecondary)
                    Spacer()
                    Picker("Voice", selection: $appState.selectedVoiceID) {
                        ForEach(KokoroVoiceOption.defaults) { v in
                            Text(v.label).tag(v.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 210)
                }
                .padding(.horizontal, 6)

                HStack(spacing: 12) {
                    Text("Speech Speed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(FreefallTheme.textSecondary)
                    Slider(value: $appState.speechSpeed, in: 0.85...1.3, step: 0.05)
                    Text(String(format: "%.2fx", appState.speechSpeed))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(FreefallTheme.textSecondary)
                        .frame(width: 44, alignment: .trailing)
                }
                .padding(.horizontal, 6)
            }
            .padding(12)
            .studioCard(cornerRadius: 14)
        }
    }

    private var nativeAudioConfig: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Ultra-Low-Latency Native Audio")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textPrimary)
                if appState.voiceMode == .nativeAudio {
                    activeBadge
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(NativeModelOption.defaults) { option in
                    let selected = appState.selectedNativeModel == option.id
                    modelRow(
                        id: option.id,
                        title: option.label,
                        detail: option.detail,
                        estimatedSize: option.sizeLabel,
                        selected: selected,
                        onSelect: {
                            if appState.selectedNativeModel != option.id {
                                appState.selectedNativeModel = option.id
                                if appState.isSessionActive { appState.stopSession() }
                            }
                        }
                    )
                }

                Text("Direct audio-in → audio-out keeps memory footprint tiny (~1.5 GB) and responds directly with 24 kHz audio frames. Pick bf16 for noticeably cleaner clarity over 5-bit.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.top, 4)
            }
            .padding(12)
            .studioCard(cornerRadius: 14)
        }
    }

    private var personaCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("System Persona")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textPrimary)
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
                .frame(minHeight: 88)
                .padding(10)
                .studioCard(cornerRadius: 12)
        }
    }

    private var activeBadge: some View {
        Text("ACTIVE")
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(FreefallTheme.live)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(FreefallTheme.live.opacity(0.14)))
    }

    private func modelRow(
        id: String,
        title: String,
        detail: String,
        estimatedSize: String,
        selected: Bool,
        showRadio: Bool = true,
        onSelect: @escaping () -> Void
    ) -> some View {
        let sidecar = appState.voice.sidecar
        let item = sidecar.inventoryItem(for: id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(action: onSelect) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(title)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(FreefallTheme.textPrimary)
                                if item.downloaded {
                                    Circle()
                                        .fill(FreefallTheme.live)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            Text(
                                !item.error.isEmpty ? item.error
                                    : item.downloading ? item.formattedDownloadProgress
                                    : detail
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(
                                !item.error.isEmpty ? FreefallTheme.critical
                                    : item.downloading ? FreefallTheme.warning
                                    : FreefallTheme.textSecondary
                            )
                            .lineLimit(2)
                        }
                        Spacer()
                        Text(item.downloaded ? item.formattedSize : estimatedSize)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(item.downloaded ? FreefallTheme.live.opacity(0.9) : FreefallTheme.textTertiary)
                        if showRadio {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected ? Color.white : FreefallTheme.textTertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                // Always allow parallel cloud downloads (never blocked by isEngineBusy!).
                if item.downloading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 30, height: 30)
                } else if item.downloaded {
                    Button {
                        Task { await sidecar.deleteModel(id) }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12.5))
                            .foregroundStyle(FreefallTheme.critical.opacity(0.9))
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FreefallTheme.critical.opacity(0.11)))
                    }
                    .buttonStyle(.plain)
                    .help("Delete cached model (\(item.formattedSize))")
                } else {
                    Button {
                        Task { await sidecar.downloadModel(id) }
                    } label: {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 13))
                            .foregroundStyle(FreefallTheme.textPrimary)
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.09)))
                    }
                    .buttonStyle(.plain)
                    .help("Download \(title) (runs in parallel)")
                }
            }

            if item.downloading {
                if item.totalMB > 0 {
                    ProgressView(value: item.progress, total: 1.0)
                        .tint(Color.white)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Color.white)
                }
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill((selected && showRadio) ? FreefallTheme.surfaceElevated : .clear)
        )
    }

    private func statChip(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(FreefallTheme.textTertiary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(FreefallTheme.textPrimary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black.opacity(0.28)))
    }
}
