import Foundation

/// Artwork from SteamGridDB, matched by game name: wide (920×430), portrait (600×900) and banner (1920×620) images.
enum SteamGridDB {
    /// The API key, read from Secrets.plist in the app bundle. Nil when the file isn't there.
    static let key: String? = {
        guard let url = Bundle.main.url(forResource: "Secrets", withExtension: "plist"),
              let values = NSDictionary(contentsOf: url) as? [String: Any],
              let key = values["SteamGridDBKey"] as? String, !key.isEmpty else { return nil }
        return key
    }()

    private static func get<T: Decodable>(_ path: String, as type: T.Type) async -> T? {
        guard let key, let url = URL(string: "https://www.steamgriddb.com/api/v2/" + path) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private struct Search: Decodable {
        struct Game: Decodable { let id: Int; let name: String }
        let data: [Game]
    }

    private struct Images: Decodable {
        struct Item: Decodable {
            let url: URL
            let thumb: URL?
            let width: Int?
            let height: Int?
        }
        let data: [Item]
    }

    struct Game {
        let id: Int
        let name: String
    }

    /// The service's entry for a title. With `exactOnly`, a title it doesn't know by that name returns nil instead of its nearest guess.
    static func game(for title: String, exactOnly: Bool) async -> Game? {
        guard let term = title.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)?
            .replacingOccurrences(of: "/", with: "%2F"),
              let search = await get("search/autocomplete/\(term)", as: Search.self) else { return nil }
        let wanted = CoverArt.key(title)
        let exact = search.data.first { CoverArt.key($0.name) == wanted }
        return (exact ?? (exactOnly ? nil : search.data.first)).map { Game(id: $0.id, name: $0.name) }
    }

    /// Images of one kind for a game, most popular first. Box scans are not from this service.
    static func images(_ kind: ArtKind, for game: Game, limit: Int = 12, offerOtherShapes: Bool = false) async -> [CoverArt.Option] {
        let path: String
        switch kind {
        case .wide: path = "grids/game/\(game.id)?dimensions=920x430,460x215&types=static&nsfw=false&humor=false"
        case .portrait: path = "grids/game/\(game.id)?dimensions=600x900&types=static&nsfw=false&humor=false"
        case .hero: path = "heroes/game/\(game.id)?types=static&nsfw=false&humor=false"
        case .box: return []
        }
        guard let images = await get(path, as: Images.self) else { return [] }
        if images.data.isEmpty, offerOtherShapes, kind == .wide || kind == .portrait {
            let path = "grids/game/\(game.id)?types=static&nsfw=false&humor=false"
            let all = await get(path, as: Images.self)
            return (all?.data ?? []).prefix(limit).compactMap { item in
                guard let width = item.width, let height = item.height, width > 0, height > 0 else { return nil }
                let shape: CoverArt.Option.Kind
                if width == height { shape = .square } else { shape = width > height ? .wide : .portrait }
                return CoverArt.Option(name: game.name, kind: shape, url: item.url, thumb: item.thumb)
            }
        }
        let optionKind: CoverArt.Option.Kind = kind == .wide ? .wide : (kind == .hero ? .banner : .portrait)
        return images.data.prefix(limit).map { CoverArt.Option(name: game.name, kind: optionKind, url: $0.url, thumb: $0.thumb) }
    }
}
