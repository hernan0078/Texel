import SwiftUI

/// A game's cover. Shows its box art when one has been found, otherwise a generated cover:
/// the system's gradient, a texel pattern seeded by the title, and the title itself.
struct GameArtwork: View {
    let game: Game
    var showsTitle = true
    /// The shape of artwork wanted here. The closest one the game has is shown.
    var art: ArtKind = .box
    /// Mixed collections share tile proportions across consoles with very different box shapes.
    var isMixedGrid = false
    /// The console's tag in the corner; off where the console is already named next to the artwork.
    var showsSystemTag = true

    private var seed: UInt64 {
        game.title.unicodeScalars.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1.value)) &* 1099511628211 }
    }

    var body: some View {
        Group {
            if let cover = CoverFiles.image(for: game, preferring: art, fitting: isMixedGrid ? art.aspectRatio() : nil) {
                boxArt(cover)
            } else {
                generated
            }
        }
        .overlay(alignment: .topTrailing) {
            if game.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(7)
                    .background(.black.opacity(0.45), in: Circle())
                    .padding(8)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(game.title), \(game.system.name)")
    }

    private func boxArt(_ cover: UIImage) -> some View {
        GeometryReader { geo in
            let aspect = geo.size.width / max(1, geo.size.height)
            ZStack {
                Theme.substrate
                if isMixedGrid, CoverFiles.coverage(of: cover, in: aspect) < 0.98 {
                    Image(uiImage: CoverFiles.colorField(for: cover, game: game, slot: art))
                        .resizable().interpolation(.high)
                        .overlay(.black.opacity(0.24))
                }
                Image(uiImage: cover).resizable().interpolation(.high).scaledToFit()
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showsSystemTag && (!isMixedGrid || showsTitle) { systemTag.padding(8) }
            }
        }
    }

    private var systemTag: some View {
        Text(game.system.tag)
            .font(Theme.mono(10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private var generated: some View {
        ZStack(alignment: .bottomLeading) {
            game.system.gradient

            Canvas { context, size in
                var state = seed
                func next() -> Double {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    return Double((state >> 33) & 0xFFFF) / 65535
                }
                let columns = 6
                let cell = size.width / CGFloat(columns)
                let rows = Int(ceil(size.height / cell))
                for row in 0..<rows {
                    for column in 0..<columns {
                        let value = next()
                        guard value > 0.52 else { continue }
                        let rect = CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)
                        context.fill(Path(rect), with: .color(.white.opacity((value - 0.5) * 0.42)))
                    }
                }
            }
            .blendMode(.overlay)

            LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom)

            if showsTitle {
                VStack(alignment: .leading, spacing: 6) {
                    systemTag
                    Text(game.title)
                        .font(Theme.display(16))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                        .multilineTextAlignment(.leading)
                }
                .foregroundStyle(.white)
                .padding(12)
            }
        }
    }
}
