import AppKit
import SwiftUI

struct DiagnosticsView: View {
    @Bindable var appState: AppState
    @State private var copiedLogs = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            performanceStrip
            logsSection
                .frame(maxHeight: .infinity)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
