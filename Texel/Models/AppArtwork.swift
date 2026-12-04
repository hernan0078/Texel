import Foundation
import UIKit

/// Cover art a player chose for an iOS game, so its tile in grid view looks like a console game's cover.
/// One JPEG per app, in Application Support/Covers next to the console games' art.
enum AppArtFiles {
    private static let prefix = "ios-"
    private static let suffix = "-portrait.jpg"

    static func url(for appID: Int) -> URL {
        CoverFiles.directory.appendingPathComponent("\(prefix)\(appID)\(suffix)")
    }

    /// The App Store ids that have a cover on disk.
    static func savedIDs() -> Set<Int> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: CoverFiles.directory.path)) ?? []
        return Set(names.compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return nil }
            return Int(name.dropFirst(prefix.count).dropLast(suffix.count))
        })
    }

    private static let cache = NSCache<NSString, UIImage>()

    /// The cover for an app. `revision` changes whenever the file is replaced, so a stale image is never served.
    static func image(for appID: Int, revision: Int) -> UIImage? {
        let key = "\(appID)-\(revision)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: url(for: appID).path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    /// A tiny color sample of the cover, to fill the margins when its shape doesn't match the tile.
    static func colorField(for image: UIImage, appID: Int, revision: Int) -> UIImage {
        let key = "\(appID)-\(revision)-matte" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let size = CGSize(width: 4, height: 4)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let field = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.interpolationQuality = .high
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        cache.setObject(field, forKey: key)
        return field
    }

    /// The game's App Store screenshots, from Apple's public lookup API. iPhone shots first, then iPad.
    static func storeScreenshots(for appID: Int) async -> [CoverArt.Option] {
        struct Response: Decodable {
            struct Item: Decodable {
                let trackName: String?
                let screenshotUrls: [URL]?
                let ipadScreenshotUrls: [URL]?
            }
            let results: [Item]
        }
        guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(appID)&country=us"),
              let (data, _) = try? await URLSession.shared.data(from: url),
              let item = (try? JSONDecoder().decode(Response.self, from: data))?.results.first else { return [] }
        let shots = (item.screenshotUrls ?? []) + (item.ipadScreenshotUrls ?? [])
        return shots.prefix(12).map { thumb in
            CoverArt.Option(name: item.trackName ?? "", kind: .gameplay, url: fullSize(thumb), thumb: thumb)
        }
    }

    /// Apple's image server sizes a picture from its file name ("320x480bb.jpg" fits it into 320 by 480).
    /// Asking for a 1200-point box gets a sharp cover without changing the shot's shape.
    static func fullSize(_ url: URL) -> URL {
        let name = url.lastPathComponent
        guard name.range(of: #"^\d+x\d+bb\.(jpg|png|webp)$"#, options: .regularExpression) != nil else { return url }
        return url.deletingLastPathComponent().appendingPathComponent("1200x1200bb.jpg")
    }

    /// Names to look up on SteamGridDB: the App Store name without symbols, then without its subtitle
    /// ("Game: Edition", "Game - Mobile").
    static func searchNames(for name: String) -> [String] {
        let clean = name.replacingOccurrences(of: #"[™®©]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        var names = [clean]
        for separator in [" - ", " – ", " — ", ": "] {
            if let range = clean.range(of: separator) {
                let head = String(clean[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                if head.count >= 3, !names.contains(head) { names.append(head) }
            }
        }
        return names
    }
}
