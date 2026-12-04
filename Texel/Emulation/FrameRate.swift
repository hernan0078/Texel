import SwiftUI

/// The frame rate players see: an optional counter on the game screen, and a note of how fast each game ran the last
/// time it was played, which "How does it run?" shows and adds to the report.
enum FrameRate {
    /// Settings › Show the frame rate while playing.
    static let showKey = "showFPSInGame"
}

/// The counter on the game screen: whole frames per second, readable over any picture.
struct FrameRateBadge: View {
    let fps: Double

    var body: some View {
        Text(verbatim: "\(Int(fps.rounded())) fps")
            .font(Theme.mono(12, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 8).frame(height: 24)
            .background(.black.opacity(0.4), in: Capsule())
            .accessibilityLabel(Text(String(format: "%d frames per second".localized, Int(fps.rounded()))))
    }
}

/// How fast a game ran the last time it was played: one reading a second while the game was in front and not paused.
@MainActor
final class FrameRateLog {
    static let shared = FrameRateLog()

    struct Record: Codable, Equatable {
        /// The middle reading: what the game usually ran at.
        var typical: Double
        /// The lowest twentieth of the readings, so a single hiccup doesn't count but a slow stretch does.
        var lowest: Double
        var seconds: Int
        var date: Date
    }

    /// Readings from the first seconds of a session are left out: loading screens and the core starting up.
    static let skippedSeconds = 10
    /// Fewer readings than this make no record.
    static let minimumSeconds = 20

    private var readings: [UUID: [Double]] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func add(_ fps: Double, game: UUID) {
        guard fps >= 1, fps.isFinite else { return }
        readings[game, default: []].append(fps)
    }

    /// Ends the game's session and keeps its record if it played long enough.
    func finish(game: UUID) {
        guard let all = readings.removeValue(forKey: game), all.count >= Self.skippedSeconds + Self.minimumSeconds else { return }
        let sorted = all.dropFirst(Self.skippedSeconds).sorted()
        let record = Record(typical: sorted[sorted.count / 2], lowest: sorted[sorted.count / 20], seconds: sorted.count,
                            date: Date())
        if let data = try? JSONEncoder().encode(record) { defaults.set(data, forKey: Self.key(game)) }
    }

    func record(for game: UUID) -> Record? {
        defaults.data(forKey: Self.key(game)).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private static func key(_ game: UUID) -> String { "frameRate." + game.uuidString }
}

extension View {
    /// Reads the game's frame rate once a second while `running`, and keeps the session's record when the view goes.
    func recordsFrameRate(game: UUID, running: Bool, fps: @escaping @MainActor () -> Double) -> some View {
        task(id: running) {
            guard running else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { break }
                FrameRateLog.shared.add(fps(), game: game)
            }
        }
        .onDisappear { FrameRateLog.shared.finish(game: game) }
    }
}
