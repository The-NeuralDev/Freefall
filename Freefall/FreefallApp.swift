import AppKit
import SwiftUI

@main
struct FreefallApp: App {
    @State private var appState = AppState.shared

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView(appState: appState)
                .frame(width: 1120, height: 700)
                .modifier(FixedWindowSizeModifier())
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.shutdown()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 700)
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

private struct FixedWindowSizeModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .windowResizeBehavior(.disabled)
                .windowFullScreenBehavior(.disabled)
        } else {
            content
        }
    }
}
