import SwiftUI

/// The paywall's rewind demo: a tiny pixel runner misses a jump, the game rewinds a few seconds along the
/// timeline, and the second try clears the gap. Drawn in code (no game art ships with Texel), 8 seconds per loop.
/// With Reduce Motion it holds one frame from the middle of the rewind.
struct RewindDemo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let s = reduceMotion ? 4.4 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.loop)
                let frame = Self.frame(at: s)
                VStack(spacing: 0) {
                    Canvas { ctx, size in Self.drawScene(frame, in: &ctx, size: size) }
                        .overlay(alignment: .topLeading) { badge(frame) }
                    timeline(frame)
                }
            }
            .aspectRatio(2.05, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 1)
            }
            Text("Missed a jump? Rewind and try again.")
                .font(.subheadline)
                .foregroundStyle(Theme.wafer.opacity(0.8))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Animation: a character misses a jump, the game rewinds a few seconds, and the second try clears it.")
    }

    private func badge(_ frame: Frame) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "backward.fill").font(.system(size: 10, weight: .bold))
            Text("Rewind").font(Theme.display(12, weight: .bold))
        }
        .foregroundStyle(Theme.graphite)
        .padding(.horizontal, 9).frame(height: 22)
        .background(Theme.v, in: Capsule())
        .padding(10)
        .opacity(frame.rewinding)
        .accessibilityHidden(true)
    }

    /// The save timeline under the picture: saved moments as ticks, the playhead where the game is.
    private func timeline(_ frame: Frame) -> some View {
        Canvas { ctx, size in
            let inset: CGFloat = 14
            let width = size.width - inset * 2
            let y = size.height / 2
            let head = inset + width * frame.progress
            var track = Path()
            track.addRoundedRect(in: CGRect(x: inset, y: y - 1.5, width: width, height: 3), cornerSize: CGSize(width: 1.5, height: 1.5))
            ctx.fill(track, with: .color(.white.opacity(0.16)))
            var done = Path()
            done.addRoundedRect(in: CGRect(x: inset, y: y - 1.5, width: max(0, head - inset), height: 3), cornerSize: CGSize(width: 1.5, height: 1.5))
            ctx.fill(done, with: .color(frame.rewinding > 0.5 ? Theme.v : Theme.u))
            for tick in stride(from: 0.125, through: 0.9, by: 0.125) {
                let x = inset + width * tick
                ctx.fill(Path(CGRect(x: x - 0.75, y: y - 5, width: 1.5, height: 10)), with: .color(.white.opacity(0.3)))
            }
            let knob = CGRect(x: head - 6, y: y - 6, width: 12, height: 12)
            ctx.fill(Path(ellipseIn: knob.insetBy(dx: -4 * frame.rewinding, dy: -4 * frame.rewinding)),
                     with: .color(Theme.v.opacity(0.3 * frame.rewinding)))
            ctx.fill(Path(ellipseIn: knob), with: .color(.white))
        }
        .frame(height: 26)
        .background(Color(hex: 0x0D1020))
    }

    // MARK: The story

    static let loop = 8.0

    struct Frame {
        /// Game time in seconds, which runs backwards while rewinding.
        var game: Double
        /// Which attempt is playing: the miss, or the jump that clears the gap.
        var secondTry: Bool
        /// 0...1, how far into the rewind look (badge, tint).
        var rewinding: Double
        /// The playhead, 0...1 along the timeline.
        var progress: Double
        /// The runner fades out at the end of the loop and in at its start.
        var visible: Double
    }

    private static let endGame = 3.8

    static func frame(at s: Double) -> Frame {
        func smooth(_ x: Double) -> Double { let t = min(max(x, 0), 1); return t * t * (3 - 2 * t) }
        let visible = min(smooth(s / 0.3), smooth((loop - s) / 0.35))
        switch s {
        case ..<3.0:
            return Frame(game: s, secondTry: false, rewinding: 0, progress: s / endGame, visible: visible)
        case ..<3.4:
            return Frame(game: 3.0, secondTry: false, rewinding: smooth((s - 3.0) / 0.3), progress: 3.0 / endGame, visible: 1)
        case ..<5.0:
            let g = 3.0 - 1.8 * smooth((s - 3.4) / 1.6)
            return Frame(game: g, secondTry: false, rewinding: 1, progress: g / endGame, visible: 1)
        case ..<5.4:
            return Frame(game: 1.2, secondTry: true, rewinding: 1 - smooth((s - 5.0) / 0.35), progress: 1.2 / endGame, visible: 1)
        default:
            let g = 1.2 + (s - 5.4)
            return Frame(game: g, secondTry: true, rewinding: 0, progress: min(1, g / endGame), visible: visible)
        }
    }

    // MARK: Drawing (in cells of a 120 x 50 pixel screen)

    private static let columns = 120.0, rows = 50.0
    private static let ground = 38.0
    private static let gap = 52.0...70.0
    private static let jumpAt = 1.6

    /// The runner's feet, in cells. The miss jumps short and falls into the gap; the second try jumps long.
    static func runner(_ frame: Frame) -> (x: Double, y: Double, airborne: Bool) {
        let g = frame.game
        if g < jumpAt { return (8 + 20 * g, ground, false) }
        let t = g - jumpAt
        if !frame.secondTry {
            // Apex 8 cells after 0.4 s; lands at x 56, inside the gap, and keeps falling.
            let height = 40 * t - 50 * t * t
            return (40 + 20 * t, ground - height, true)
        }
        // Apex 12 cells; 1.5 s in the air at 24 cells/s lands at x 76, past the gap.
        let flight = 1.5
        if t < flight {
            let height = 32 * t - (64.0 / 3) * t * t
            return (40 + 24 * t, ground - height, true)
        }
        return (min(76 + 20 * (t - flight), 100), ground, false)
    }

    static func drawScene(_ frame: Frame, in ctx: inout GraphicsContext, size: CGSize) {
        let cell = size.width / columns
        func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect {
            CGRect(x: x * cell, y: y * cell, width: w * cell + 0.5, height: h * cell + 0.5)
        }
        // Sky.
        ctx.fill(Path(CGRect(origin: .zero, size: size)),
                 with: .linearGradient(Gradient(colors: [Color(hex: 0x1B1450), Color(hex: 0x3A2A8C), Color(hex: 0x6A3FA8)]),
                                       startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        for (i, star) in [(9, 6), (23, 11), (37, 4), (58, 9), (71, 5), (86, 12), (99, 7), (112, 10), (64, 16), (30, 17)].enumerated() {
            ctx.fill(Path(rect(Double(star.0), Double(star.1), 1, 1)), with: .color(.white.opacity(i % 3 == 0 ? 0.9 : 0.5)))
        }
        // A far moon and hills, two steps of parallax-free scenery.
        ctx.fill(Path(ellipseIn: rect(92, 4, 10, 10)), with: .color(Color(hex: 0xF4E9C8).opacity(0.85)))
        for hill in [(0.0, 30.0, 30.0), (24.0, 27.0, 34.0), (60.0, 29.0, 30.0), (86.0, 26.0, 40.0)] {
            ctx.fill(Path(ellipseIn: rect(hill.0, hill.1, hill.2, 24)), with: .color(Color(hex: 0x2A1F6E)))
        }
        // Ground: two platforms of tiles with a gap between them.
        for (start, end) in [(0.0, gap.lowerBound), (gap.upperBound, columns)] {
            ctx.fill(Path(rect(start, ground, end - start, rows - ground)), with: .color(Color(hex: 0x157A85)))
            ctx.fill(Path(rect(start, ground, end - start, 2)), with: .color(Theme.v))
            var x = start
            while x < end {
                ctx.fill(Path(rect(x, ground + 5, 1, rows - ground - 5)), with: .color(.black.opacity(0.18)))
                x += 6
            }
        }
        // The goal flag.
        ctx.fill(Path(rect(108, 24, 1, 14)), with: .color(Theme.wafer))
        ctx.fill(Path(rect(109, 24, 6, 4)), with: .color(Theme.v))

        // The runner: 5 x 7 cells, legs alternating while running.
        let r = runner(frame)
        let legs = r.airborne ? 2 : Int(frame.game * 10) % 2
        let body = Color(hex: 0xFF5C9A)
        let left = r.x - 2.5, top = r.y - 7
        var sprite = ctx
        sprite.opacity = frame.visible
        for (x, y, w, h) in [(1.0, 0.0, 3.0, 2.0), (0.0, 2.0, 5.0, 3.0)] {
            sprite.fill(Path(rect(left + x, top + y, w, h)), with: .color(body))
        }
        sprite.fill(Path(rect(left + 3, top + 0.5, 1, 1)), with: .color(Theme.wafer))
        let legCells: [(Double, Double)] = legs == 0 ? [(1, 5), (3, 5)] : legs == 1 ? [(0.5, 5), (3.5, 5)] : [(0.5, 5), (3.5, 4.5)]
        for leg in legCells {
            sprite.fill(Path(rect(left + leg.0, top + leg.1, 1, 2)), with: .color(Color(hex: 0xC33D78)))
        }

        // While rewinding the picture cools and gains scanlines, like the in-game timeline's dimmed preview.
        if frame.rewinding > 0 {
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(hex: 0x0A1230).opacity(0.35 * frame.rewinding)))
            var lines = Path()
            var y = 0.0
            while y < rows {
                lines.addRect(rect(0, y, columns, 0.35))
                y += 2
            }
            ctx.fill(lines, with: .color(Theme.v.opacity(0.10 * frame.rewinding)))
        }
    }
}

#Preview {
    RewindDemo().padding().background(Theme.graphite)
}
