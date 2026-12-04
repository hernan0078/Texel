import Foundation

/// What a player screen needs from a running game, whichever core runs it.
/// `EmulatorSession` (libretro cores) and `WiiUSession` (the Cemu-based core) both conform.
protocol GameSession: AnyObject {
    var phase: EmulatorSession.Phase { get }
    /// Frames the game produced per second, measured by the core.
    var measuredFPS: Double { get }
    /// The on-screen pad and keyboard write the held buttons here.
    var input: GameInput { get }

    func start(game: Game, fileURL: URL)
    func pause()
    func resume()
    func stop()
}

extension EmulatorSession: GameSession {}
