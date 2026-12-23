import AppKit
import SwiftUI

struct DiagnosticsView: View {
    @Bindable var appState: AppState
    @State private var copiedLogs = false
    @State private var copiedAX = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            performanceStrip
            macControlSection
            logsSection
                .frame(maxHeight: .infinity)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            appState.refreshAccessibilityAuthorizationAsync()
            appState.startPermissionWatcherIfNeeded()
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Diagnostics")
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .foregroundStyle(FreefallTheme.textPrimary)
            Text("Response speed and engine logs.")
                .font(.system(size: 13))
                .foregroundStyle(FreefallTheme.textSecondary)
        }
    }

    // MARK: - Performance Metrics

    private var performanceStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionEyebrow("Performance")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                metricTile(
                    label: "Speech-to-Text",
                    value: appState.metrics.sttMs > 0 ? "\(Int(appState.metrics.sttMs)) ms" : "—",
                    systemImage: "waveform",
                    hint: "Time to finish transcribing your speech"
                )
                metricTile(
                    label: "First Token",
                    value: appState.metrics.ttftMs > 0 ? "\(Int(appState.metrics.ttftMs)) ms" : "—",
                    systemImage: "brain",
                    hint: "Time until the model begins replying"
                )
                metricTile(
                    label: "First Audio",
                    value: appState.metrics.firstAudioMs > 0 ? "\(Int(appState.metrics.firstAudioMs)) ms" : "—",
                    systemImage: "speaker.wave.2",
                    hint: "Time until Freefall starts speaking"
                )
                metricTile(
                    label: "MLX Memory",
                    value: appState.metrics.memoryMB > 0 ? formatMemory(appState.metrics.memoryMB) : "—",
                    systemImage: "memorychip",
                    hint: "Unified memory used by local models"
                )
            }
        }
    }

    // MARK: - Mac Control (Accessibility)

    private var macControlSection: some View {
        let trusted = appState.accessibilityAuthorized
        let canType = appState.postEventsAuthorized
        let snapshot = appState.lastAXSnapshot
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                sectionEyebrow("Mac Control")
                Spacer()

                if trusted && canType {
                    Button("Inspect Last App") {
                        appState.inspectLastExternalAppAX()
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))

                    Button("Settings") {
                        AccessibilityPermissions.openSystemSettings()
                    }
                    .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
                } else {
                    Button(trusted ? "Open Settings" : "Grant Access") {
                        appState.requestAccessibilityAccess()
                    }
                    .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                }
            }

            HStack(spacing: 8) {
                macStatusChip(
                    label: trusted ? "AX Granted" : "Needs AX",
                    dotColor: trusted ? FreefallTheme.live : FreefallTheme.warning,
                    active: trusted
                )
                macStatusChip(
                    label: canType ? "Typing Ready" : "Typing Blocked",
                    dotColor: canType ? FreefallTheme.live : FreefallTheme.critical,
                    active: canType
                )
                macShortcutChip(
                    keys: "⌃Space",
                    label: "Toggle",
                    dotColor: nil
                )
                macShortcutChip(
                    keys: "Esc Esc",
                    label: appState.isKillSwitchRunning ? "Kill Switch Active" : "Kill Switch Off",
                    dotColor: appState.isKillSwitchRunning ? FreefallTheme.live : FreefallTheme.warning
                )
                Spacer(minLength: 0)
            }

            if let snapshot {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(String(format: "%@ · %d nodes · %.1f ms%@", snapshot.appName, snapshot.nodes.count, snapshot.durationMs, snapshot.truncated ? " (truncated)" : ""))
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                        Spacer()
                        Button(copiedAX ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(snapshot.compactTree, forType: .string)
                            copiedAX = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copiedAX = false
                            }
                        }
                        .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
                    }

                    ScrollView {
                        Text(snapshot.compactTree)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity, maxHeight: 130)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.black.opacity(0.45)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(FreefallTheme.border, lineWidth: 1))
                }
            } else {
                Text(
                    trusted && canType
                        ? "Switch to any app (e.g. Notes or Safari), come back, and click Inspect Last App to preview its native Accessibility tree."
                        : (trusted
                            ? "AX reading/clicking works, but macOS hasn't granted Post Event (typing) to this running build yet. In Privacy & Security → \(AccessibilityPermissions.settingsPaneName), ensure this Freefall build is allowed — status updates automatically."
                            : "Optional for voice-only chat. Enable \(AccessibilityPermissions.settingsPaneName) so Freefall can read controls, type, use double-Esc stop, and control apps without screenshots.")
                )
                .font(.system(size: 11.5))
                .foregroundStyle(FreefallTheme.textTertiary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .studioCard(cornerRadius: 14)
    }

    private func macStatusChip(label: String, dotColor: Color, active: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active ? FreefallTheme.textPrimary.opacity(0.9) : dotColor)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            Capsule()
                .fill(active ? Color.white.opacity(0.05) : dotColor.opacity(0.08))
        )
        .overlay(
            Capsule()
                .strokeBorder(active ? FreefallTheme.border : dotColor.opacity(0.28), lineWidth: 1)
        )
    }

    private func macShortcutChip(keys: String, label: String, dotColor: Color?) -> some View {
        HStack(spacing: 6) {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(FreefallTheme.textPrimary.opacity(0.88))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.white.opacity(0.09))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 5, height: 5)
            }

            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(FreefallTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(.leading, 5)
        .padding(.trailing, 10)
        .padding(.vertical, 3.5)
        .fixedSize(horizontal: true, vertical: false)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.035))
        )
        .overlay(
            Capsule()
                .strokeBorder(FreefallTheme.border, lineWidth: 1)
        )
    }

    // MARK: - Engine Logs

    private var logsSection: some View {
        let logCount = appState.voice.sidecar.logs.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    sectionEyebrow("Engine Logs")
                    if logCount > 0 {
                        Text("\(logCount)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                    }
                }

                Spacer()

                if logCount > 0 {
                    Button(copiedLogs ? "Copied" : "Copy") {
                        let text = appState.voice.sidecar.logs.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                        copiedLogs = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            copiedLogs = false
                        }
                    }
                    .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))

                    Button("Clear") {
                        appState.voice.sidecar.clearLogs()
                    }
                    .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if appState.voice.sidecar.logs.isEmpty {
                        Text("No logs yet.")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textTertiary)
                    } else {
                        ForEach(Array(appState.voice.sidecar.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(FreefallTheme.textSecondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FreefallTheme.border, lineWidth: 1))
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .studioCard(cornerRadius: 14)
    }

    // MARK: - Helpers

    private func sectionEyebrow(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(FreefallTheme.textTertiary)
            .tracking(0.6)
    }

    private func metricTile(label: String, value: String, systemImage: String, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5))
                    .foregroundStyle(FreefallTheme.textTertiary)
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(value == "—" ? FreefallTheme.textTertiary : FreefallTheme.textPrimary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard(cornerRadius: 12)
        .help(hint)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label): \(value)")
        .accessibilityHint(hint)
    }

    private func formatMemory(_ mb: Double) -> String {
        if mb >= 1024 {
            return String(format: "%.1f GB", mb / 1024.0)
        }
        return "\(Int(mb)) MB"
    }
}
