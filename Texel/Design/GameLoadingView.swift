import SwiftUI

/// What a game's screen shows while its core boots: the game's own artwork far out of focus, the Texel logo's
/// blocks hopping up and down one after another (the loading indicator), then the console and title.
/// It fills the game's screen (not the controls) and scales from a small portrait screen to a full TV picture.
/// It fades in after a moment, so a game that starts at once never flashes it.
struct GameLoadingView: View {
    let game: Game
    var status = "Starting game"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let compact = size.height < 300
            let mark = min(size.height * (compact ? 0.38 : 0.30), size.width * 0.26, 150)
            ZStack {
                backdrop
                VStack(spacing: compact ? 8 : 14) {
                    LoadingMark(animated: !reduceMotion)
                        .frame(width: mark, height: mark)
                    VStack(spacing: compact ? 2 : 5) {
                        Text(game.system.name.uppercased())
                            .font(.custom("Oxanium-Bold", size: compact ? 10 : 12, relativeTo: .caption2))
                            .tracking(1.6)
                            .foregroundStyle(Theme.v)
                        Text(game.title)
                            .font(Theme.display(compact ? 17 : 24))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    Text(status.localized)
                        .font(.system(size: compact ? 11 : 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 16)
            }
            .frame(width: size.width, height: size.height)
        }
        .clipped()
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.35).delay(0.3)) { shown = true } }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(format: "Starting %@".localized, game.title))
    }

    private var backdrop: some View {
        ZStack {
            Theme.graphite
            GameArtwork(game: game, showsTitle: false, art: .wide, showsSystemTag: false)
                .scaledToFill()
                .blur(radius: 22)
                .opacity(0.75)
                .scaleEffect(1.2)
            LinearGradient(colors: [Theme.violet.opacity(0.22), Theme.u.opacity(0.10), Theme.v.opacity(0.16)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Theme.graphite.opacity(0.35), Theme.graphite.opacity(0.7)], center: .center, startRadius: 20, endRadius: 420)
        }
    }
}

/// The app icon's blocks as the loading indicator: each one hops up and settles in turn, round the logo (back,
/// right, front, left), then the mint texel on top makes the biggest hop and the wave starts again.
private struct LoadingMark: View {
    let animated: Bool

    /// One wave round the logo, in seconds.
    private static let cycle = 1.5

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !animated)) { context in
            // With Reduce Motion: a still frame with the mint texel raised.
            let t = animated ? context.date.timeIntervalSinceReferenceDate : Self.cycle * 0.62
            let position = (t / Self.cycle).truncatingRemainder(dividingBy: 1)
            GeometryReader { geometry in
                let s = geometry.size.width
                let mint = hop(position, start: 0.52, length: 0.40)
                ZStack {
                    block(.texelRearIndigo, lift: hop(position, start: 0.00, length: 0.30), size: s)
                    block(.texelLeftViolet, lift: hop(position, start: 0.36, length: 0.30), size: s)
                    block(.texelRightBlue, lift: hop(position, start: 0.12, length: 0.30), size: s)
                    block(.texelFrontAqua, lift: hop(position, start: 0.24, length: 0.30), size: s)
                    // The light the mint texel throws on the block under it, fainter the higher it goes.
                    Ellipse()
                        .fill(Theme.v.opacity(0.40 - mint * 0.25))
                        .frame(width: s * 0.36, height: s * 0.15)
                        .blur(radius: s * 0.06)
                        .offset(y: -s * 0.08)
                    layer(.texelFloatingMint)
                        .offset(y: -s * (0.02 + mint * 0.17))
                        .shadow(color: Theme.v.opacity(0.3 + mint * 0.3), radius: s * 0.08)
                }
                .frame(width: s, height: s)
            }
            .aspectRatio(1, contentMode: .fit)
            .scaleEffect(1.16)
        }
    }

    /// 0 at rest, up to 1 at the top of a hop that starts at `start` and lasts `length` (fractions of the cycle).
    private func hop(_ position: Double, start: Double, length: Double) -> Double {
        let x = (position - start) / length
        guard x > 0, x < 1 else { return 0 }
        return sin(.pi * x)
    }

    private func block(_ asset: ImageResource, lift: Double, size: Double) -> some View {
        layer(asset)
            .offset(y: -size * 0.13 * lift)
            .brightness(lift * 0.18)
    }

    private func layer(_ asset: ImageResource) -> some View {
        Image(asset).renderingMode(.original).resizable().scaledToFit()
    }
}
