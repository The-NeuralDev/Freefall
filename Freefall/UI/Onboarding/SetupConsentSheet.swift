import SwiftUI

struct SetupConsentSheet: View {
    @Bindable var appState: AppState
    let onAllowAndProceed: () -> Void
    let onCancel: () -> Void

    private struct DownloadItem: Identifiable {
        let id: String
        let icon: String
        let title: String
        let detail: String
        let sizeLabel: String
        let isReady: Bool
        let readyLabel: String
        let estimatedGB: Double
    }

    private var items: [DownloadItem] {
        let sidecar = appState.voice.sidecar
        let selectedLLM = LLMModelOption.defaults.first(where: { $0.id == appState.selectedLLMModel })
            ?? LLMModelOption.defaults[0]
        let llmGB: Double = 4.8

        let selectedSTT = appState.activeSTTOption
        let sttID = selectedSTT.id
        let sttGB: Double = selectedSTT.id == STTModelOption.nemotronStreamingID ? 0.72 : 2.3
        let selectedTTS = appState.activeTTSOption
        let ttsID = selectedTTS.id
        let ttsGB: Double = 0.37

        let llmInv = sidecar.inventoryItem(for: selectedLLM.id)
        let sttInv = sidecar.inventoryItem(for: sttID)
        let ttsInv = sidecar.inventoryItem(for: ttsID)

        return [
            DownloadItem(
                id: "runtime",
                icon: "terminal",
                title: "Local MLX Voice Runtime",
                detail: "Python 3.12 (via uv if missing) · mlx, mlx-lm, mlx-audio, fastapi, uvicorn, misaki, spacy, huggingface-hub",
                sizeLabel: "Runtime",
                isReady: sidecar.isVenvInstalled,
                readyLabel: "Installed",
                estimatedGB: 0
            ),
            DownloadItem(
                id: selectedLLM.id,
                icon: "brain",
                title: selectedLLM.label,
                detail: selectedLLM.id,
                sizeLabel: llmInv.downloaded ? llmInv.formattedSize : selectedLLM.sizeLabel,
                isReady: llmInv.downloaded,
                readyLabel: "Cached",
                estimatedGB: llmInv.downloaded ? 0 : llmGB
            ),
            DownloadItem(
                id: sttID,
                icon: "waveform",
                title: selectedSTT.label,
                detail: sttID,
                sizeLabel: sttInv.downloaded ? sttInv.formattedSize : selectedSTT.sizeLabel,
                isReady: sttInv.downloaded,
                readyLabel: "Cached",
                estimatedGB: sttInv.downloaded ? 0 : sttGB
            ),
            DownloadItem(
                id: ttsID,
                icon: "speaker.wave.2",
                title: selectedTTS.label,
                detail: ttsID,
                sizeLabel: ttsInv.downloaded ? ttsInv.formattedSize : selectedTTS.sizeLabel,
                isReady: ttsInv.downloaded,
                readyLabel: "Cached",
                estimatedGB: ttsInv.downloaded ? 0 : ttsGB
            )
        ]
    }

    private var totalModelDownloadGB: Double {
        items.reduce(0) { $0 + $1.estimatedGB }
    }

    private var downloadSummaryText: String {
        let needsRuntime = !appState.voice.sidecar.isVenvInstalled
        if totalModelDownloadGB > 0 && needsRuntime {
            return String(format: "~%.1f GB models + runtime packages", totalModelDownloadGB)
        } else if totalModelDownloadGB > 0 {
            return String(format: "~%.1f GB models", totalModelDownloadGB)
        } else if needsRuntime {
            return "Runtime packages only"
        } else {
            return "All components cached · will verify & start"
        }
    }

    var body: some View {
        let sidecar = appState.voice.sidecar
        let hasLowDisk = sidecar.freeDiskGB > 0 && sidecar.freeDiskGB < max(8.0, totalModelDownloadGB + 2.0)

        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(FreefallTheme.textPrimary)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Set Up Local Voice Engine")
                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    Text("Review what Freefall will download and install on your Mac.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(FreefallTheme.textSecondary)
                }

                Spacer()
            }

            // Download list
            VStack(spacing: 6) {
                ForEach(items) { item in
                    itemRow(item)
                }
            }
            .padding(10)
            .studioCard(cornerRadius: 14)

            // Summary & disk info
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Estimated Download")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Spacer()
                    Text(downloadSummaryText)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(FreefallTheme.textPrimary)
                }

                HStack {
                    Text("Available Disk Space")
                        .font(.system(size: 11.5))
                        .foregroundStyle(FreefallTheme.textTertiary)
                    Spacer()
                    Text(sidecar.freeDiskGB > 0 ? String(format: "%.1f GB free", sidecar.freeDiskGB) : "—")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(hasLowDisk ? FreefallTheme.warning : FreefallTheme.live)
                }

                Text("Stored locally in Freefall/Sidecar/.venv and Freefall/models/. Models run entirely offline once downloaded.")
                    .font(.system(size: 11))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 4)

            // Actions
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(StudioButtonStyle(variant: .secondary))
                    .keyboardShortcut(.cancelAction)

                Button("Allow and Proceed", action: onAllowAndProceed)
                    .buttonStyle(StudioButtonStyle(variant: .primary))
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 2)
        }
        .padding(24)
        .frame(width: 520)
        .background(FreefallTheme.canvas)
        .preferredColorScheme(.dark)
    }

    private func itemRow(_ item: DownloadItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(item.isReady ? FreefallTheme.live : FreefallTheme.textPrimary)
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(item.isReady ? FreefallTheme.live.opacity(0.12) : FreefallTheme.surfaceElevated)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(FreefallTheme.textPrimary)
                    if item.isReady {
                        Text(item.readyLabel)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(FreefallTheme.live)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(FreefallTheme.live.opacity(0.14)))
                    }
                }
                Text(item.detail)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(FreefallTheme.textTertiary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Text(item.sizeLabel)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(item.isReady ? FreefallTheme.live.opacity(0.9) : FreefallTheme.textSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(FreefallTheme.surface)
        )
    }
}
