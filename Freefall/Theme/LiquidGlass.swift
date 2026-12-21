import SwiftUI

enum FreefallTheme {
    // Obsidian / Zinc studio palette — pairs cleanly with the monochrome 21st.dev Orb
    static let canvas = Color(red: 0.055, green: 0.057, blue: 0.068)
    static let sidebar = Color(red: 0.072, green: 0.075, blue: 0.088)
    static let surface = Color.white.opacity(0.045)
    static let surfaceElevated = Color.white.opacity(0.075)
    static let surfaceHover = Color.white.opacity(0.095)
    static let border = Color.white.opacity(0.09)
    static let borderStrong = Color.white.opacity(0.18)

    static let textPrimary = Color.white.opacity(0.95)
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.40)

    static let accent = Color.white
    static let live = Color(red: 0.25, green: 0.85, blue: 0.56)
    static let warning = Color(red: 0.98, green: 0.65, blue: 0.18)
    static let critical = Color(red: 0.96, green: 0.42, blue: 0.42)

    static let atmosphere = LinearGradient(
        colors: [
            Color(red: 0.048, green: 0.050, blue: 0.060),
            Color(red: 0.064, green: 0.066, blue: 0.078),
            Color(red: 0.045, green: 0.046, blue: 0.055)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

extension View {
    func studioCard(cornerRadius: CGFloat = 14, elevated: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return self
            .background(shape.fill(elevated ? FreefallTheme.surfaceElevated : FreefallTheme.surface))
            .overlay(shape.strokeBorder(FreefallTheme.border, lineWidth: 1))
    }

    @ViewBuilder
    func freefallGlass(in shape: some InsettableShape = RoundedRectangle(cornerRadius: 16, style: .continuous)) -> some View {
        if #available(macOS 26.0, *) {
            self
                .glassEffect(.regular.interactive(), in: shape)
                .overlay(shape.strokeBorder(FreefallTheme.border, lineWidth: 0.75))
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(FreefallTheme.border, lineWidth: 0.75))
        }
    }
}

struct StudioButtonStyle: ButtonStyle {
    enum Variant {
        case primary
        case secondary
        case ghost
        case destructive
    }

    var variant: Variant = .secondary
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let fg: Color = switch variant {
        case .primary: Color.black
        case .secondary: FreefallTheme.textPrimary
        case .ghost: FreefallTheme.textSecondary
        case .destructive: FreefallTheme.critical
        }

        let bg: Color = switch variant {
        case .primary: Color.white.opacity(configuration.isPressed ? 0.85 : 0.96)
        case .secondary: Color.white.opacity(configuration.isPressed ? 0.14 : 0.08)
        case .ghost: Color.white.opacity(configuration.isPressed ? 0.08 : 0.0)
        case .destructive: FreefallTheme.critical.opacity(configuration.isPressed ? 0.24 : 0.14)
        }

        let stroke: Color = switch variant {
        case .primary: Color.clear
        case .secondary: FreefallTheme.borderStrong
        case .ghost: Color.clear
        case .destructive: FreefallTheme.critical.opacity(0.32)
        }

        configuration.label
            .font(compact ? .system(size: 12, weight: .medium) : .system(size: 13, weight: .medium))
            .foregroundStyle(fg)
            .padding(.horizontal, compact ? 11 : 15)
            .padding(.vertical, compact ? 6 : 8)
            .background(
                Capsule(style: .continuous)
                    .fill(bg)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(stroke, lineWidth: 1)
            )
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
