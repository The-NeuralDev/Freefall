import SwiftUI

struct MainShellView: View {
    @Bindable var appState: AppState

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 236)
                .background(FreefallTheme.sidebar)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(FreefallTheme.border)
                        .frame(width: 1)
                }

            ZStack {
                FreefallTheme.atmosphere
                    .ignoresSafeArea()

                switch appState.selectedSection {
                case .conversation:
                    ConversationView(appState: appState)
                case .models:
                    ModelsVoiceView(appState: appState)
                case .diagnostics:
                    DiagnosticsView(appState: appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header (clears hidden titlebar traffic lights)
            HStack(spacing: 10) {
                AIOrbView(
                    state: appState.orbState,
                    displaySize: 22,
                    presetBucket: .sm,
                    dotSizeMultiplier: 1.3,
                    audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : 0,
                    settleAfterSeconds: nil
                )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Freefall")
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text(sidecarStatusSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(sidecarStatusColor)
                        .lineLimit(1)
                }
                Spacer()
                if appState.isEngineBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 38)
            .padding(.bottom, 20)

            // Primary navigation
            VStack(spacing: 4) {
                ForEach(AppSection.allCases) { section in
                    let isSelected = appState.selectedSection == section
                    let isLocked = (section == .conversation && appState.isConversationLocked)
                    Button {
                        appState.selectedSection = section
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: section.systemImage)
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 18)
                                .foregroundStyle(isSelected ? FreefallTheme.textPrimary : FreefallTheme.textSecondary)

                            Text(section.title)
                                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? FreefallTheme.textPrimary : FreefallTheme.textSecondary)

                            Spacer()

                            if isLocked {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? FreefallTheme.surfaceElevated : .clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? FreefallTheme.border : .clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isLocked)
                    .opacity(isLocked ? 0.45 : 1)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            // Quick Mode Toggle Card
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Ultra-Low-Latency\nNative Audio")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(FreefallTheme.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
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

                Text(
                    appState.isUltraLowLatencyNativeAudioEnabled
                        ? "LFM2.5-Audio-1.5B · ~1.5 GB direct S2S"
                        : "Qwen3.5-9B Abliterated + Kokoro"
                )
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(FreefallTheme.textTertiary)
                .lineLimit(2)
            }
            .padding(12)
            .studioCard(cornerRadius: 12)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            // Floating Orb toggle + Hardware footer
            VStack(spacing: 8) {
                Button {
                    appState.toggleOrbVisibility()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: appState.isOrbVisible ? "circle.dotted" : "circle.dashed")
                            .font(.system(size: 12))
                        Text(appState.isOrbVisible ? "Floating Orb On" : "Floating Orb Off")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(appState.isOrbVisible ? "Hide" : "Show")
                            .font(.system(size: 10.5))
                            .foregroundStyle(FreefallTheme.textTertiary)
                    }
                    .foregroundStyle(FreefallTheme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(FreefallTheme.surface)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!appState.isSessionActive && !appState.isOrbVisible)
                .opacity((!appState.isSessionActive && !appState.isOrbVisible) ? 0.5 : 1)

                HStack {
                    Text("\(appState.hardware.chipName) · \(appState.hardware.memoryGB) GB")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(FreefallTheme.textTertiary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 14)
        }
    }

    private var sidecarStatusSummary: String {
        if appState.voice.sidecar.isSettingUp {
            return "Setting up…"
        }
        if appState.voice.sidecar.lastHealth?.loading == true {
            return "Loading model…"
        }
        switch appState.voice.sidecar.connectionState {
        case .ready:
            return appState.voice.sidecar.lastHealth?.ready == true ? "Local MLX ready" : "Sidecar online"
        case .starting:
            return "Starting sidecar…"
        case .loadingModels:
            return "Loading models…"
        case .setupRequired:
            return "Setup needed"
        case .error:
            return "Sidecar error"
        case .stopped:
            return appState.isSessionActive ? "Mic active" : "Standby"
        }
    }

    private var sidecarStatusColor: Color {
        switch appState.voice.sidecar.connectionState {
        case .ready: FreefallTheme.live
        case .starting, .loadingModels: FreefallTheme.warning
        case .error: FreefallTheme.critical
        case .setupRequired, .stopped: FreefallTheme.textTertiary
        }
    }
}
