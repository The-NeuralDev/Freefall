import AppKit
import SwiftUI

@main
struct FreefallApp: App {
    @State private var appState = AppState.shared

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView(appState: appState)
                .frame(
                    minWidth: 880, idealWidth: 980, maxWidth: 1040,
                    minHeight: 580, idealHeight: 680, maxHeight: 760
                )
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.shutdown()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 680)
        .windowResizability(.contentSize)

        MenuBarExtra("Freefall", systemImage: "waveform") {
            MenuBarView(appState: appState)
        }
        .menuBarExtraStyle(.window)
    }
}

struct RootView: View {
    @Bindable var appState: AppState

    var body: some View {
        Group {
            switch appState.onboardingStep {
            case .welcome:
                WelcomeView {
                    appState.onboardingStep = .permissions
                }
            case .permissions:
                PermissionsView(appState: appState) {
                    appState.completePermissions()
                }
            case .ready:
                MainShellView(appState: appState)
            }
        }
        .preferredColorScheme(.dark)
    }
}
