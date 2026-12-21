import SwiftUI

struct WelcomeView: View {
    let onGetStarted: () -> Void

    @State private var appeared = false

    var body: some View {
        ZStack {
            FreefallTheme.atmosphere
                .ignoresSafeArea()

            VStack(spacing: 28) {
                Spacer()

                AIOrbView(
                    state: .listening,
                    displaySize: 96,
                    presetBucket: .lg,
                    dotSizeMultiplier: 1.0,
                    settleAfterSeconds: nil
                )
                .opacity(appeared ? 1 : 0)
                .scaleEffect(appeared ? 1 : 0.9)

                VStack(spacing: 10) {
                    Text("Freefall")
                        .font(.system(size: 48, weight: .semibold, design: .rounded))
                        .foregroundStyle(FreefallTheme.textPrimary)

                    Text("A fast, uncensored local voice companion.\nRuns entirely on your Mac.")
                        .font(.system(size: 16))
                        .foregroundStyle(FreefallTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 10)

                Button("Get Started", action: onGetStarted)
                    .buttonStyle(StudioButtonStyle(variant: .primary))
                    .opacity(appeared ? 1 : 0)
                    .padding(.top, 4)

                Spacer()
            }
            .padding(48)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.65)) {
                appeared = true
            }
        }
    }
}
