import SwiftUI

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

enum Theme {
    static let u = Color(hex: 0x3B6BFF)
    static let v = Color(hex: 0x2EE6C5)
    static let violet = Color(hex: 0x8A5CFF)
    static let rose = Color(hex: 0xFF5C9A)
    static let graphite = Color(hex: 0x080A12)
    static let substrate = Color(hex: 0x141927)
    static let wafer = Color(hex: 0xEEF1F5)

    /// The signature sweep: violet through U blue into V mint.
    static let brand = LinearGradient(
        colors: [violet, u, v], startPoint: .topLeading, endPoint: .bottomTrailing)

    static let brandAngular = AngularGradient(
        colors: [violet, u, v, u, violet], center: .center)

    static func display(_ size: CGFloat, weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }

    /// Numbers, timers and small labels: the system font with even-width digits, so counters don't jitter.
    /// (It was a monospaced typewriter face, which read as retro.)
    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

/// The app's ground: a slow-moving mesh of the brand colours that falls away into graphite.
struct AuroraBackground: View {
    var intensity: Double = 1

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20)) { context in
            let t = Float(context.date.timeIntervalSinceReferenceDate)
            let a = sin(t * 0.21) * 0.08
            let b = cos(t * 0.17) * 0.08
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.5 + a, 0], [1, 0],
                    [0, 0.42 + b], [0.5 - b, 0.36 + a], [1, 0.46 - a],
                    [0, 1], [0.5 + b, 1], [1, 1],
                ],
                colors: [
                    Theme.violet.opacity(0.95 * intensity), Theme.u.opacity(0.95 * intensity), Theme.v.opacity(0.85 * intensity),
                    Color(hex: 0x1B1C5C).opacity(0.9), Color(hex: 0x10245E).opacity(0.9), Color(hex: 0x0B3A52).opacity(0.9),
                    // The bottom keeps some colour so the lower part of a screen never reads as a black band.
                    Color(hex: 0x1A1550), Color(hex: 0x0C1C4A), Color(hex: 0x073A44),
                ])
        }
        .background(Theme.graphite)
        .overlay(
            // A scrim over the whole mesh keeps white text and icons readable at the bright top edge.
            LinearGradient(
                colors: [Theme.graphite.opacity(0.34), Theme.graphite.opacity(0.6), Theme.graphite.opacity(0.5)],
                startPoint: .top, endPoint: .bottom))
        .ignoresSafeArea()
    }
}

extension View {
    /// Content fades softly under navigation and tool bars instead of meeting them at a hard line.
    @ViewBuilder
    func softScrollEdges() -> some View {
        if #available(iOS 26.0, *) {
            // Top only: at the bottom the effect blurs far too much of a cover grid.
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
    }

    /// Liquid Glass on iOS 26 and later, a material card before that.
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 24) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(.white.opacity(0.12)))
        }
    }

    /// The gradient ring and lift that mark the focused tile in controller mode.
    func focusRing(_ focused: Bool, cornerRadius: CGFloat) -> some View {
        self
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.brand, lineWidth: focused ? 4 : 0))
            .shadow(color: Theme.u.opacity(focused ? 0.65 : 0), radius: 22, y: 8)
            .scaleEffect(focused ? 1.07 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: focused)
    }
}

/// The foreground of the app icon. Each image set links to its original Icon Composer layer.
struct TexelMark: View {
    var body: some View {
        ZStack {
            layer(.texelRearIndigo)
            layer(.texelLeftViolet)
            layer(.texelRightBlue)
            layer(.texelFrontAqua)
            layer(.texelFloatingMint)
        }
        .aspectRatio(1, contentMode: .fit)
        // Reclaim the margin reserved for the icon mask when the mark is used on its own.
        .scaleEffect(1.16)
        .accessibilityHidden(true)
    }

    private func layer(_ asset: ImageResource) -> some View {
        Image(asset)
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
    }
}
