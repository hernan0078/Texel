import AppIntents
import Foundation
import Observation

/// Carries a "open this game" request from a deep link or a Shortcut to the interface.
@Observable
final class DeepLink {
    static let shared = DeepLink()
    var pendingGameID: UUID?

    /// Handles texel://game/<uuid>. Returns false for any other URL.
    func handle(_ url: URL) -> Bool {
        guard url.scheme == "texel", url.host == "game",
              let id = UUID(uuidString: url.lastPathComponent) else { return false }
        pendingGameID = id
        return true
    }
}

struct GameEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Game"
    static var defaultQuery = GameQuery()

    var id: String
    var title: String
    var system: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(system)")
    }
}

struct GameQuery: EntityQuery {
    private func all() -> [GameEntity] {
        LibraryStore().games.map { GameEntity(id: $0.id.uuidString, title: $0.title, system: $0.system.name) }
    }

    func entities(for identifiers: [String]) async throws -> [GameEntity] {
        all().filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [GameEntity] {
        all()
    }
}

/// The Shortcuts action behind a Home Screen icon for a single game.
struct OpenGameIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Game"
    static var description = IntentDescription("Opens one game from your Texel library.")
    static var openAppWhenRun = true

    @Parameter(title: "Game")
    var game: GameEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        DeepLink.shared.pendingGameID = UUID(uuidString: game.id)
        return .result()
    }
}

struct TexelShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenGameIntent(),
            phrases: ["Open a game in \(.applicationName)"],
            shortTitle: "Open Game",
            systemImageName: "gamecontroller.fill")
    }
}
