import SwiftUI

struct DiagnosticsView: View {
    @Bindable var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Diagnostics")
                        .font(.system(size: 24, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text("Live audio levels, Voice Activity Detection tuning, latency telemetry, and local sidecar logs.")
                        .font(.system(size: 13))
                        .foregroundStyle(FreefallTheme.textSecondary)
                }

                // Latency Grid
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                    metricTile("STT", appState.metrics.sttMs > 0 ? "\(Int(appState.metrics.sttMs)) ms" : "—")
                    metricTile("First Token", appState.metrics.ttftMs > 0 ? "\(Int(appState.metrics.ttftMs)) ms" : "—")
                    metricTile("First Audio", appState.metrics.firstAudioMs > 0 ? "\(Int(appState.metrics.firstAudioMs)) ms" : "—")
                    metricTile("MLX Memory", appState.metrics.memoryMB > 0 ? "\(Int(appState.metrics.memoryMB)) MB" : "—")
                }

                // Audio + VAD tuning
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Audio Pipeline")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(FreefallTheme.textPrimary)
                        Spacer()
                        Text(appState.voice.audioEngine.aecEnabled ? "Hardware AEC On" : "AEC Off")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(appState.voice.audioEngine.aecEnabled ? FreefallTheme.live : FreefallTheme.warning)
                    }

                    // Live RMS input meter with VAD threshold marker
                    GeometryReader { geo in
                        let thresholdRatio = CGFloat(min(1, max(0, appState.vadThreshold * 10.0)))
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.08))
                            Capsule()
                                .fill(appState.level >= Float(thresholdRatio) ? FreefallTheme.live : Color.white.opacity(0.85))
                                .frame(width: max(4, geo.size.width * CGFloat(appState.level)))
                                .animation(.linear(duration: 0.06), value: appState.level)
                            Rectangle()
                                .fill(FreefallTheme.warning)
                                .frame(width: 2, height: 12)
                                .offset(x: geo.size.width * thresholdRatio - 1)
                        }
                    }
                    .frame(height: 10)

                    HStack(spacing: 12) {
                        Text("VAD Threshold")
                            .font(.system(size: 12))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .frame(width: 120, alignment: .leading)
                        Slider(value: $appState.vadThreshold, in: 0.004...0.08, step: 0.002)
                        Text(String(format: "%.3f", appState.vadThreshold))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .frame(width: 48, alignment: .trailing)
                    }

                    HStack(spacing: 12) {
                        Text("End-of-Turn Pause")
                            .font(.system(size: 12))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .frame(width: 120, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { Double(appState.endOfTurnSilenceMs) },
                                set: { appState.endOfTurnSilenceMs = Int($0) }
                            ),
                            in: 300...1500,
                            step: 50
                        )
                        Text("\(appState.endOfTurnSilenceMs) ms")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(FreefallTheme.textSecondary)
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                .padding(16)
                .studioCard(cornerRadius: 14)

                // Sidecar logs
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Sidecar Logs")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(FreefallTheme.textPrimary)
                        Spacer()
                        Button("Clear") {
                            appState.voice.sidecar.clearLogs()
                        }
                        .buttonStyle(StudioButtonStyle(variant: .ghost, compact: true))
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
                    .frame(minHeight: 180, maxHeight: 280)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.black.opacity(0.45)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(FreefallTheme.border, lineWidth: 1))
                }
            }
            .padding(28)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func metricTile(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(FreefallTheme.textTertiary)
            Text(value)
                .font(.system(size: 18, weight: .semibold, design: .monospaced))
                .foregroundStyle(FreefallTheme.textPrimary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .studioCard(cornerRadius: 12)
    }
}
