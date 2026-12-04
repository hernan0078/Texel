import Foundation
import Observation
import StoreKit
import UIKit

/// A native iOS game shown in the launcher. Data comes from Apple's public iTunes Search API.
struct StoreApp: Identifiable, Codable, Hashable {
    var id: Int
    var name: String
    var developer: String
    var genre: String
    var artworkURL: URL?
    var price: String?
    /// One line on why it is in the curated list. Empty for apps the user pinned.
    var blurb: String?
    /// Name of a Shortcuts shortcut that opens this game. When set, Texel runs it instead of showing the App Store.
    var shortcutName: String?
}

/// The iOS-games side of the launcher: apps the user pinned, plus Texel's curated picks.
@Observable
final class LauncherStore {
    private(set) var pinned: [StoreApp] = []
    private(set) var curated: [StoreApp] = []

    @ObservationIgnored private let fm = FileManager.default

    private var pinnedURL: URL {
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pinned-apps.json")
    }

    init() {
        if let data = try? Data(contentsOf: pinnedURL) {
            pinned = (try? JSONDecoder().decode([StoreApp].self, from: data)) ?? []
        }
        if let url = Bundle.main.url(forResource: "curated", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            curated = (try? JSONDecoder().decode([StoreApp].self, from: data)) ?? []
        }
        coverRevisions = Dictionary(uniqueKeysWithValues: AppArtFiles.savedIDs().map { ($0, 1) })
    }

    func isPinned(_ app: StoreApp) -> Bool {
        pinned.contains { $0.id == app.id }
    }

    func togglePin(_ app: StoreApp) {
        if isPinned(app) {
            pinned.removeAll { $0.id == app.id }
        } else {
            pinned.append(app)
            Task { @MainActor in await fetchCover(for: app) }
        }
        if let data = try? JSONEncoder().encode(pinned) {
            try? data.write(to: pinnedURL, options: .atomic)
        }
    }

    // MARK: Covers

    /// Apps with a chosen cover, each with a number that changes when the cover is replaced.
    private(set) var coverRevisions: [Int: Int] = [:]

    /// The cover chosen for this game, shown on its tile in grid view. Nil means the App Store icon.
    func cover(for app: StoreApp) -> UIImage? {
        guard let revision = coverRevisions[app.id] else { return nil }
        return AppArtFiles.image(for: app.id, revision: revision)
    }

    @discardableResult
    func setCover(_ data: Data, for app: StoreApp) -> Bool {
        guard (try? data.write(to: AppArtFiles.url(for: app.id), options: .atomic)) != nil else { return false }
        coverRevisions[app.id, default: 0] += 1
        iconOnly.remove(app.id)
        return true
    }

    /// Back to the App Store icon. Texel then leaves this game's tile alone: it won't fetch a cover for it again.
    func removeCover(for app: StoreApp) {
        try? fm.removeItem(at: AppArtFiles.url(for: app.id))
        coverRevisions[app.id] = nil
        iconOnly.insert(app.id)
    }

    /// True once the player chose the App Store icon for this game; automatic covers then skip it.
    func prefersIcon(_ app: StoreApp) -> Bool { iconOnly.contains(app.id) }

    /// Games whose player chose the App Store icon over a cover.
    private var iconOnly: Set<Int> {
        get { Set(UserDefaults.standard.array(forKey: "ios.iconOnly") as? [Int] ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "ios.iconOnly") }
    }

    /// Games already looked up this session, found or not, so the grid doesn't ask SteamGridDB again.
    @ObservationIgnored private var lookedUp: Set<Int> = []

    /// Fetches a portrait cover for each pinned and curated game that has none, the way console games get theirs on
    /// import. Only a SteamGridDB title that matches the whole App Store name is used. Dropping the subtitle is left to
    /// the artwork sheet, where the player sees the result: "Castlevania: SotN" without it found the 1986 Castlevania.
    /// A game with no exact match keeps its icon until the player picks a cover.
    @MainActor
    func fetchMissingCovers() async {
        if ScreenshotMode.isOn || SteamGridDB.key == nil { return }
        let skip = iconOnly
        for app in pinned + curated where coverRevisions[app.id] == nil && !skip.contains(app.id) && !lookedUp.contains(app.id) {
            if Task.isCancelled { return }
            await fetchCover(for: app)
        }
    }

    @MainActor
    func fetchCover(for app: StoreApp) async {
        guard coverRevisions[app.id] == nil, !lookedUp.contains(app.id) else { return }
        lookedUp.insert(app.id)
        guard let name = AppArtFiles.searchNames(for: app.name).first,
              let game = await SteamGridDB.game(for: name, exactOnly: true),
              let first = await SteamGridDB.images(.portrait, for: game, limit: 1).first,
              let data = await CoverArt.shared.download(first) else { return }
        // The player may have picked a cover while this one was downloading.
        if coverRevisions[app.id] == nil, !iconOnly.contains(app.id) { setCover(data, for: app) }
    }

    func setShortcut(_ name: String?, for app: StoreApp) {
        guard let index = pinned.firstIndex(where: { $0.id == app.id }) else { return }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        pinned[index].shortcutName = (trimmed?.isEmpty ?? true) ? nil : trimmed
        if let data = try? JSONEncoder().encode(pinned) {
            try? data.write(to: pinnedURL, options: .atomic)
        }
    }

    /// Refreshes names, icons and prices for the curated list. The bundled copy is used when offline.
    func refreshCurated() async {
        guard !curated.isEmpty else { return }
        let ids = curated.map { String($0.id) }.joined(separator: ",")
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(ids)&country=us&entity=software"),
              let fresh = await Self.fetch(url) else { return }
        let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        curated = curated.map { bundled in
            guard var live = byID[bundled.id] else { return bundled }
            live.blurb = bundled.blurb
            live.shortcutName = bundled.shortcutName
            return live
        }
    }

    func search(_ term: String) async -> [StoreApp] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            .init(name: "term", value: term), .init(name: "entity", value: "software"),
            .init(name: "genreId", value: "6014"), .init(name: "country", value: "us"), .init(name: "limit", value: "25"),
        ]
        guard let url = components.url else { return [] }
        return await Self.fetch(url) ?? []
    }

    private static func fetch(_ url: URL) async -> [StoreApp]? {
        struct Response: Decodable {
            struct Item: Decodable {
                let trackId: Int?
                let trackName: String?
                let sellerName: String?
                let primaryGenreName: String?
                let artworkUrl512: URL?
                let artworkUrl100: URL?
                let formattedPrice: String?
            }
            let results: [Item]
        }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let response = try? JSONDecoder().decode(Response.self, from: data) else { return nil }
        return response.results.compactMap { item in
            guard let id = item.trackId, let name = item.trackName else { return nil }
            return StoreApp(
                id: id, name: name, developer: item.sellerName ?? "", genre: item.primaryGenreName ?? "Games",
                artworkURL: item.artworkUrl512 ?? item.artworkUrl100, price: item.formattedPrice)
        }
    }
}

/// Opens an iOS game. iOS gives apps no way to list or directly launch other installed apps,
/// so Texel shows the App Store sheet, whose button reads Open when the game is installed.
enum StoreOpener {
    private final class Dismisser: NSObject, SKStoreProductViewControllerDelegate {
        func productViewControllerDidFinish(_ viewController: SKStoreProductViewController) {
            viewController.dismiss(animated: true)
        }
    }

    private static let dismisser = Dismisser()

    /// The URL that runs a shortcut by name in the Shortcuts app.
    static func shortcutURL(named name: String) -> URL? {
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        return components.url
    }

    static func open(_ app: StoreApp) {
        if let name = app.shortcutName, let url = shortcutURL(named: name) {
            UIApplication.shared.open(url)
            return
        }
        #if targetEnvironment(simulator)
        openStorePage(app)
        #else
        guard let presenter = topViewController() else { return openStorePage(app) }
        let sheet = SKStoreProductViewController()
        sheet.delegate = dismisser
        sheet.loadProduct(withParameters: [SKStoreProductParameterITunesItemIdentifier: app.id])
        presenter.present(sheet, animated: true)
        #endif
    }

    static func openStorePage(_ app: StoreApp) {
        guard let url = URL(string: "https://apps.apple.com/app/id\(app.id)") else { return }
        UIApplication.shared.open(url)
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
