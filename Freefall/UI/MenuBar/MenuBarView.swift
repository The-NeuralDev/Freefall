import AppKit
import SwiftUI

struct MenuBarView: View {
    @Bindable var appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                        .font(.system(size: 13, weight: .semibold))
                    Text("Smart Uncensored")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(appState.orbState.shortLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(spacing: 6) {
                Button {
                    if appState.onboardingStep != .ready {
                        appState.onboardingStep = appState.micAuthorized ? .ready : .permissions
                    }
                    if !appState.voice.sidecar.isVenvInstalled {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                        appState.requestSetupConfirmation()
                    } else if appState.hasMissingModels && !appState.isSessionActive {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                        appState.makeReady()
                    } else {
                        appState.toggleSession()
                    }
                } label: {
                    Label(
                        appState.isEngineBusy ? "Preparing…"
                            : appState.isSessionActive ? "Stop Session"
                            : !appState.voice.sidecar.isVenvInstalled ? "Set Up & Start"
                            : appState.hasMissingModels ? "Make Freefall Ready"
                            : "Start Live Conversation",
                        systemImage: appState.isEngineBusy ? "hourglass"
                            : appState.isSessionActive ? "stop.circle.fill"
                            : (!appState.voice.sidecar.isVenvInstalled || appState.hasMissingModels) ? "arrow.down.circle.fill"
                            : "mic.circle.fill"
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(StudioButtonStyle(variant: .primary, compact: true))
                .disabled(appState.onboardingStep == .welcome || (appState.isEngineBusy && !appState.isSessionActive))

                HStack(spacing: 6) {
                    Button {
                        appState.toggleMute()
                    } label: {
                        Label(
                            appState.isMuted ? "Unmute" : "Mute",
                            systemImage: appState.isMuted ? "mic.slash.fill" : "mic.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                    .disabled(!appState.isSessionActive)

                    Button {
                        appState.toggleOrbVisibility()
                    } label: {
                        Label(
                            appState.isOrbVisible ? "Hide Orb" : "Show Orb",
                            systemImage: appState.isOrbVisible ? "eye.slash" : "eye"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(StudioButtonStyle(variant: .secondary, compact: true))
                    .disabled(!appState.isSessionActive && !appState.isOrbVisible)
                }
            }

            Divider()

            HStack {
                Button("Open Freefall") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))

                Spacer()

                Button("Quit") {
                    appState.shutdown()
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}
