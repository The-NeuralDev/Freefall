import SwiftUI

struct MainShellView: View {
    @Bindable var appState: AppState
    @State private var resources = SystemResourceSnapshot.sample()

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
                case .settings:
                    SettingsView(appState: appState)
                case .diagnostics:
                    DiagnosticsView(appState: appState)
                }
            }
            .overlay(alignment: .topTrailing) {
                if appState.selectedSection == .settings && appState.hasMissingModels {
                    modelsDropdownTrigger
                        .padding(.top, 26)
                        .padding(.trailing, 28)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            while !Task.isCancelled {
                resources = SystemResourceSnapshot.sample()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .sheet(isPresented: $appState.isSetupConsentPresented) {
            SetupConsentSheet(
                appState: appState,
                onAllowAndProceed: {
                    appState.confirmAndRunSetup()
                },
                onCancel: {
                    appState.isSetupConsentPresented = false
                }
            )
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Brand header (clears hidden titlebar traffic lights)
            HStack(spacing: 10) {
                if !appState.isOrbVisible {
                    AIOrbView(
                        state: appState.orbState,
                        displaySize: 22,
                        presetBucket: .sm,
                        dotSizeMultiplier: 1.3,
                        audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : 0,
                        settleAfterSeconds: nil
                    )
                } else {
                    Circle()
                        .fill(sidecarStatusColor)
                        .frame(width: 8, height: 8)
                        .padding(.horizontal, 7)
                }
                Text("Freefall")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(FreefallTheme.textPrimary)
                Spacer()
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected ? FreefallTheme.surfaceElevated : .clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(isSelected ? FreefallTheme.border : .clear, lineWidth: 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isLocked)
                    .opacity(isLocked ? 0.45 : 1)
                }
            }
            .padding(.horizontal, 10)

            Spacer()

            // System details card with live circular RAM & Space rings
            systemDetailsFooter
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
        }
    }

    private var systemDetailsFooter: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(appState.hardware.chipName) · \(appState.hardware.memoryGB) GB")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(FreefallTheme.textSecondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 10) {
                circularGauge(
                    title: "RAM",
                    fraction: resources.ramFraction,
                    detail: String(format: "%.1f/%.0fG", resources.ramUsedGB, resources.ramTotalGB)
                )
                circularGauge(
                    title: "Space",
                    fraction: resources.diskFraction,
                    detail: resources.diskTotalGB > 0
                        ? String(format: "%.0f/%.0fG", resources.diskUsedGB, resources.diskTotalGB)
                        : "—"
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FreefallTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(FreefallTheme.border, lineWidth: 1)
        )
    }

    private func circularGauge(title: String, fraction: Double, detail: String) -> some View {
        let clamped = min(1, max(0, fraction))
        let pct = Int((clamped * 100).rounded())
        let tint = usageColor(for: clamped)

        return HStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 3.5)
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.45), value: clamped)
                Text("\(pct)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textPrimary)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textSecondary)
                Text(detail)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help("\(title): \(detail) (\(pct)% used)")
    }

    private func usageColor(for fraction: Double) -> Color {
        if fraction >= 0.80 {
            return FreefallTheme.critical
        } else if fraction >= 0.60 {
            return FreefallTheme.warning
        } else {
            return FreefallTheme.live
        }
    }

    private var modelsDropdownTrigger: some View {
        let sidecar = appState.voice.sidecar

        return Button {
            appState.isModelsPopoverPresented.toggle()
        } label: {
            HStack(spacing: 7) {
                if sidecar.activeDownloadCount > 0 {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(FreefallTheme.textPrimary)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(FreefallTheme.textSecondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .freefallGlass(in: Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Download missing models")
        .accessibilityLabel("Download missing models")
        .popover(isPresented: $appState.isModelsPopoverPresented, arrowEdge: .bottom) {
            ModelsVoicePopoverView(appState: appState)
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
