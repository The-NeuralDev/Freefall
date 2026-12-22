import SwiftUI

// MARK: - Orb visual spec matching the 21st.dev `AiOrb` state table

struct AIOrbSpec: Equatable, Sendable {
    let mode: AIOrbMode
    let paused: Bool
    let settles: Bool
    let speed: Double
    let tone: AIOrbTone
    let statusLabel: String
}

extension OrbVisualState {
    var orbSpec: AIOrbSpec {
        switch self {
        case .idle:
            AIOrbSpec(mode: .ring, paused: false, settles: true, speed: 0.6, tone: .muted, statusLabel: "Assistant is ready")
        case .listening:
            AIOrbSpec(mode: .wave, paused: false, settles: true, speed: 1.0, tone: .primary, statusLabel: "Assistant is listening")
        case .thinking:
            AIOrbSpec(mode: .orbits, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is thinking")
        case .reasoning:
            AIOrbSpec(mode: .rubik, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is reasoning")
        case .toolCall:
            AIOrbSpec(mode: .globe, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is using a tool")
        case .toolResult:
            AIOrbSpec(mode: .web, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is reading tool results")
        case .speaking:
            AIOrbSpec(mode: .ribbon, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is writing the answer")
        case .waitingApproval:
            AIOrbSpec(mode: .morph, paused: false, settles: true, speed: 0.8, tone: .attention, statusLabel: "Assistant is waiting for your answer")
        case .weaving:
            AIOrbSpec(mode: .braid, paused: false, settles: false, speed: 1.0, tone: .primary, statusLabel: "Assistant is weaving context")
        case .muted:
            AIOrbSpec(mode: .ring, paused: true, settles: false, speed: 1.0, tone: .critical, statusLabel: "Microphone is muted")
        case .error:
            AIOrbSpec(mode: .ring, paused: true, settles: false, speed: 1.0, tone: .critical, statusLabel: "Assistant ran into an error")
        case .done:
            AIOrbSpec(mode: .ring, paused: false, settles: true, speed: 0.6, tone: .primary, statusLabel: "Assistant has finished")
        }
    }

    var shortLabel: String {
        switch self {
        case .idle: "idle"
        case .listening: "listening"
        case .thinking: "thinking"
        case .reasoning: "reasoning"
        case .toolCall: "tool-call"
        case .toolResult: "tool-result"
        case .speaking: "streaming"
        case .waitingApproval: "waiting-approval"
        case .weaving: "weaving"
        case .muted: "muted"
        case .error: "error"
        case .done: "done"
        }
    }
}

// MARK: - Core procedural Canvas orb (`ThinkingOrb` / `AiOrb` port)

struct AIOrbView: View {
    var state: OrbVisualState
    var displaySize: CGFloat = 64
    var presetBucket: AIOrbSizeBucket = .lg
    var dotSizeMultiplier: Double = 1.0
    var audioLevel: Float = 0
    var settleAfterSeconds: TimeInterval? = 5.0
    var customTint: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settledState: OrbVisualState?

    private var spec: AIOrbSpec { state.orbSpec }
    private var isDark: Bool { colorScheme == .dark }
    private var isSettled: Bool {
        guard spec.settles, settleAfterSeconds != nil else { return false }
        return settledState == state
    }

    private var transitionKey: String {
        "\(spec.mode.rawValue)-\(spec.tone.rawValue)"
    }

    var body: some View {
        let isPaused = spec.paused || reduceMotion || isSettled
        ZStack {
            AIOrbCanvas(
                mode: spec.mode,
                tone: spec.tone,
                speedMultiplier: spec.speed,
                presetBucket: presetBucket,
                dotSizeMultiplier: dotSizeMultiplier,
                paused: isPaused,
                audioLevel: Double(audioLevel),
                isDark: isDark,
                customTint: customTint
            )
            .id(transitionKey)
            .transition(.opacity)
        }
        .frame(width: displaySize, height: displaySize)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: transitionKey)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.statusLabel)
        .task(id: "\(state.rawValue)-\(settleAfterSeconds ?? -1)") {
            settledState = nil
            guard spec.settles, let delay = settleAfterSeconds, delay > 0 else { return }
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            settledState = state
        }
    }
}

private struct AIOrbCanvas: View {
    let mode: AIOrbMode
    let tone: AIOrbTone
    let speedMultiplier: Double
    let presetBucket: AIOrbSizeBucket
    let dotSizeMultiplier: Double
    let paused: Bool
    let audioLevel: Double
    let isDark: Bool
    let customTint: Color?

    @State private var frozenTime: TimeInterval = 0.6

    private var preset: AIOrbResolvedPreset {
        AIOrbEngine.resolvePreset(
            mode: mode,
            bucket: presetBucket,
            dotSizeMultiplier: dotSizeMultiplier
        )
    }

    private var logicalSize: Double {
        Double(presetBucket.rawValue)
    }

    var body: some View {
        let resolvedPreset = preset
        let usePalette = customTint == nil && (tone == .primary || tone == .muted)
        let paletteSoftness = tone == .muted ? 0.85 : 1.0
        let tintRGB = customTint.flatMap(rgbComponents(from:)) ?? tone.resolvedColor(isDark: isDark)
        let effectiveSpeed = resolvedPreset.speed * speedMultiplier

        TimelineView(.animation(paused: paused)) { timeline in
            Canvas(opaque: false, rendersAsynchronously: true) { context, canvasSize in
                let timeValue: Double = paused
                    ? frozenTime
                    : timeline.date.timeIntervalSinceReferenceDate * effectiveSpeed

                let frame = AIOrbEngine.frame(
                    mode: resolvedPreset.mode,
                    size: logicalSize,
                    time: timeValue,
                    opts: resolvedPreset.opts,
                    audioLevel: mode == .wave ? audioLevel : 0
                )

                let scaleX = Double(canvasSize.width) / logicalSize
                let scaleY = Double(canvasSize.height) / logicalSize
                context.scaleBy(x: scaleX, y: scaleY)

                if !frame.lines.isEmpty {
                    for line in frame.lines {
                        var path = Path()
                        path.move(to: CGPoint(x: line.x1, y: line.y1))
                        path.addLine(to: CGPoint(x: line.x2, y: line.y2))
                        let shading = usePalette
                            ? AIOrbEngine.paletteColor(
                                x: (line.x1 + line.x2) * 0.5,
                                y: (line.y1 + line.y2) * 0.5,
                                size: logicalSize,
                                time: timeValue,
                                white: line.white,
                                alpha: line.a,
                                softness: paletteSoftness
                            )
                            : AIOrbEngine.inkColor(white: line.white, alpha: line.a, isDark: isDark, tint: tintRGB)
                        context.stroke(path, with: shading, lineWidth: line.w)
                    }
                }

                for dot in frame.dots {
                    let rect = CGRect(
                        x: dot.x - dot.r,
                        y: dot.y - dot.r,
                        width: dot.r * 2,
                        height: dot.r * 2
                    )
                    let shading = usePalette
                        ? AIOrbEngine.paletteColor(
                            x: dot.x,
                            y: dot.y,
                            size: logicalSize,
                            time: timeValue,
                            white: dot.white,
                            alpha: dot.a,
                            softness: paletteSoftness
                        )
                        : AIOrbEngine.inkColor(white: dot.white, alpha: dot.a, isDark: isDark, tint: tintRGB)
                    context.fill(Path(ellipseIn: rect), with: shading)
                }
            }
        }
        .onChange(of: paused) { _, nowPaused in
            if nowPaused {
                frozenTime = Date.timeIntervalSinceReferenceDate * effectiveSpeed
            }
        }
        .onAppear {
            frozenTime = paused ? 0.6 : Date.timeIntervalSinceReferenceDate * effectiveSpeed
        }
    }

    private func rgbComponents(from color: Color) -> (Double, Double, Double)? {
        #if os(macOS)
        guard let cg = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return (Double(cg.redComponent), Double(cg.greenComponent), Double(cg.blueComponent))
        #else
        return nil
        #endif
    }
}

// MARK: - Backwards-compatible wrapper used across Freefall

struct OrbView: View {
    var pitch: Float = 0
    var level: Float = 0
    var state: OrbVisualState
    var size: CGFloat = 64
    var settleAfterSeconds: TimeInterval? = nil

    var body: some View {
        let bucket = AIOrbSizeBucket.nearest(for: Double(size))
        AIOrbView(
            state: state,
            displaySize: size,
            presetBucket: size >= 52 ? .lg : bucket,
            dotSizeMultiplier: size >= 52 ? 1.0 : bucket.defaultDotMultiplier,
            audioLevel: level,
            settleAfterSeconds: settleAfterSeconds
        )
    }
}

// MARK: - Floating top-center orb (smooth translucent black radial fade to transparent edges)

struct OrbChromeView: View {
    @Bindable var appState: AppState

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        stops: [
                            .init(color: Color.black.opacity(0.36), location: 0.00),
                            .init(color: Color.black.opacity(0.24), location: 0.32),
                            .init(color: Color.black.opacity(0.11), location: 0.58),
                            .init(color: Color.black.opacity(0.03), location: 0.80),
                            .init(color: .clear, location: 1.00)
                        ],
                        center: .center,
                        startRadius: 2,
                        endRadius: 56
                    )
                )
                .frame(width: 118, height: 118)

            AIOrbView(
                state: appState.orbState,
                displaySize: 84,
                presetBucket: .lg,
                dotSizeMultiplier: 1.08,
                audioLevel: appState.isSessionActive && !appState.isMuted ? appState.level : 0,
                settleAfterSeconds: nil
            )
            .shadow(color: Color.black.opacity(0.32), radius: 2, x: 0, y: 1)
        }
        .allowsHitTesting(false)
        .frame(width: 124, height: 124)
        .background(Color.clear)
        .environment(\.colorScheme, .dark)
    }
}
