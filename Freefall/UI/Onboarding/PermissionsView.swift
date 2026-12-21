import AppKit
import SwiftUI

struct PermissionsView: View {
    @Bindable var appState: AppState
    let onContinue: () -> Void

    var body: some View {
        ZStack {
            FreefallTheme.atmosphere
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Microphone Access")
                        .font(.system(size: 28, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)

                    Text("Freefall listens locally with hardware echo cancellation so you can interrupt naturally. Audio never leaves your Mac.")
                        .font(.system(size: 13.5))
                        .foregroundStyle(FreefallTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 14) {
                    Image(systemName: appState.micAuthorized ? "checkmark.circle.fill" : "mic.circle")
                        .font(.system(size: 24))
                        .foregroundStyle(appState.micAuthorized ? FreefallTheme.live : FreefallTheme.textPrimary)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Microphone")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(FreefallTheme.textPrimary)
                        Text(appState.micAuthorized ? "Granted" : "Required for live voice conversation")
                            .font(.system(size: 12))
                            .foregroundStyle(FreefallTheme.textSecondary)
                    }

                    Spacer()

                    if appState.micAuthorized {
                        Text("Ready")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(FreefallTheme.live)
                    } else {
                        Button("Allow") {
                            Task { _ = await appState.requestMicrophoneAccess() }
                        }
                        .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                    }
                }
                .padding(16)
                .studioCard(cornerRadius: 14)

                HStack {
                    if !appState.micAuthorized {
                        Button("Open System Settings") {
                            appState.openMicrophoneSettings()
                        }
                        .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                    }
                    Spacer()
                    Button("Continue", action: onContinue)
                        .buttonStyle(StudioButtonStyle(variant: .primary))
                        .disabled(!appState.micAuthorized)
                        .opacity(appState.micAuthorized ? 1 : 0.45)
                }
            }
            .padding(28)
            .frame(maxWidth: 480)
            .studioCard(cornerRadius: 20, elevated: true)
        }
        .onAppear {
            appState.refreshMicrophoneAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshMicrophoneAuthorization()
        }
    }
}
