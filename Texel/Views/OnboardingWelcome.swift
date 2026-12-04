import SwiftUI

/// The welcome tour's first page, in motion: the Texel logo builds itself from its five tiles, the consoles scroll past
/// in two rows, and faint tiles drift up behind everything. With Reduce Motion it all stands still.

/// The logo from its five tile pictures (they share one canvas, so stacked they form the icon). The four base tiles
/// fly in from their own sides and lock together, then the mint tile drops onto them and keeps floating.
struct WelcomeLogo: View {
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assembled = false
    @State private var floating = false

    private struct Tile {
        let image: String
        let from: CGSize
        let delay: Double
    }

    private var tiles: [Tile] {
        [Tile(image: "TexelRearIndigo", from: CGSize(width: 0, height: -0.7), delay: 0),
         Tile(image: "TexelLeftViolet", from: CGSize(width: -0.8, height: 0.1), delay: 0.09),
         Tile(image: "TexelRightBlue", from: CGSize(width: 0.8, height: 0.1), delay: 0.18),
         Tile(image: "TexelFrontAqua", from: CGSize(width: 0, height: 0.75), delay: 0.27)]
    }

    var body: some View {
        let shown = assembled || reduceMotion
        ZStack {
            // A soft brand glow that breathes with the floating tile.
            Circle()
                .fill(Theme.brandAngular)
                .frame(width: size * 0.72, height: size * 0.72)
                .blur(radius: size * 0.2)
                .opacity(shown ? 0.5 : 0)
                .scaleEffect(floating ? 1.12 : 0.9)
            ForEach(tiles, id: \.image) { tile in
                Image(tile.image)
                    .resizable().scaledToFit()
                    .offset(x: shown ? 0 : tile.from.width * size, y: shown ? 0 : tile.from.height * size)
                    .rotationEffect(.degrees(shown ? 0 : (tile.from.width >= 0 ? 18 : -18)))
                    .opacity(shown ? 1 : 0)
                    .animation(.spring(response: 0.62, dampingFraction: 0.7).delay(tile.delay), value: shown)
            }
            Image("TexelFloatingMint")
                .resizable().scaledToFit()
                .offset(y: shown ? (floating ? -size * 0.05 : size * 0.015) : -size * 0.9)
                .opacity(shown ? 1 : 0)
                .animation(.spring(response: 0.55, dampingFraction: 0.55).delay(0.55), value: shown)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            assembled = true
            withAnimation(.easeInOut(duration: 2.2).repeatForever(autoreverses: true).delay(1.2)) { floating = true }
        }
    }
}

/// Fades a view in and lifts it into place, once, after `delay`.
struct RiseIn: ViewModifier {
    let delay: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .opacity(shown || reduceMotion ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 18)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 0.6).delay(delay)) { shown = true }
            }
    }
}

/// The consoles in two rows sliding opposite ways, each chip with its console's colour.
struct ConsoleMarquee: View {
    let big: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let systems = GameSystem.allCases
        let half = systems.count / 2
        VStack(alignment: .leading, spacing: big ? 14 : 10) {
            MarqueeRow(systems: Array(systems[..<half]), big: big, speed: 26, reversed: false, still: reduceMotion)
            MarqueeRow(systems: Array(systems[half...]), big: big, speed: 22, reversed: true, still: reduceMotion)
        }
        .mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                                   .init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
                           startPoint: .leading, endPoint: .trailing)
        }
        .accessibilityElement()
        .accessibilityLabel(systems.map(\.name).joined(separator: ", "))
    }
}

private struct MarqueeRow: View {
    let systems: [GameSystem]
    let big: Bool
    /// Points per second.
    let speed: Double
    let reversed: Bool
    let still: Bool
    @State private var rowWidth: CGFloat = 0

    var body: some View {
        let spacing: CGFloat = big ? 12 : 8
        // The row takes the width it is offered; the chips scroll inside it (laid out at their own width, they
        // widened the whole page past the screen).
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: big ? 42 : 30)
            .overlay(alignment: .leading) {
                TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { context in
                    let travel = rowWidth > 0 && !still ? (context.date.timeIntervalSinceReferenceDate * speed).truncatingRemainder(dividingBy: Double(rowWidth)) : 0
                    HStack(spacing: spacing) {
                        chips(spacing: spacing).onGeometryChange(for: CGFloat.self) { $0.size.width + spacing } action: { rowWidth = $0 }
                        chips(spacing: spacing)
                    }
                    .fixedSize()
                    .offset(x: reversed ? CGFloat(travel) - rowWidth : -CGFloat(travel))
                }
            }
            .clipped()
    }

    private func chips(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(systems) { system in
                HStack(spacing: 7) {
                    Circle()
                        .fill(LinearGradient(colors: system.colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: big ? 11 : 8, height: big ? 11 : 8)
                    Text(system.tag)
                        .font((big ? Font.headline : .caption).weight(.heavy))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.92))
                }
                .padding(.horizontal, big ? 14 : 10).padding(.vertical, big ? 9 : 6)
                .background(.white.opacity(0.1), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
            }
        }
    }
}

/// Faint isometric tiles rising slowly behind the welcome page, in the brand's colours.
struct TexelDrift: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Mote {
        let x: Double, speed: Double, size: Double, phase: Double, colour: Color, sway: Double
    }

    private let motes: [Mote] = (0..<16).map { i in
        let seed = Double(i)
        let colours = [Theme.violet, Theme.u, Theme.v, Color(hex: 0x8EF5DF)]
        return Mote(x: (seed * 0.137 + 0.05).truncatingRemainder(dividingBy: 1),
                    speed: 0.018 + (seed * 0.0071).truncatingRemainder(dividingBy: 0.03),
                    size: 10 + (seed * 7).truncatingRemainder(dividingBy: 22),
                    phase: (seed * 0.293).truncatingRemainder(dividingBy: 1),
                    colour: colours[i % colours.count],
                    sway: 6 + (seed * 3).truncatingRemainder(dividingBy: 14))
    }

    var body: some View {
        if reduceMotion {
            Color.clear
        } else {
            TimelineView(.animation(minimumInterval: 1 / 30)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                Canvas { canvas, size in
                    for mote in motes {
                        let progress = (mote.phase + t * mote.speed).truncatingRemainder(dividingBy: 1)
                        let y = size.height * (1.08 - progress * 1.16)
                        let x = size.width * mote.x + sin(t * 0.6 + mote.phase * 6) * mote.sway
                        // Brightest mid-screen, fading at the top and bottom.
                        let alpha = 0.22 * sin(progress * .pi)
                        let w = mote.size, h = mote.size * 0.58
                        var diamond = Path()
                        diamond.move(to: CGPoint(x: x, y: y - h / 2))
                        diamond.addLine(to: CGPoint(x: x + w / 2, y: y))
                        diamond.addLine(to: CGPoint(x: x, y: y + h / 2))
                        diamond.addLine(to: CGPoint(x: x - w / 2, y: y))
                        diamond.closeSubpath()
                        canvas.fill(diamond, with: .color(mote.colour.opacity(alpha)))
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
