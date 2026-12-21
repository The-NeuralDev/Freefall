import SwiftUI

/// Kept for Xcode preview compatibility; the live app uses `RootView` in `FreefallApp`.
struct ContentView: View {
    var body: some View {
        RootView(appState: AppState.shared)
    }
}

#Preview {
    ContentView()
}
