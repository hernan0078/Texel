import Foundation

/// Switch games compressed with the nsz tool: .nsz (a compressed .nsp) and .xcz (a compressed .xci). Their parts
/// are .ncz files, NCAs compressed with zstd. The import turns them back into an .nsp or .xci on the phone
/// (Tools/nsz/nsz_convert.c); the keys needed for that are inside the file, so no console keys are involved.
enum SwitchCompressed {
    /// Containers Texel converts at import.
    static let containerExtensions: Set<String> = ["nsz", "xcz"]
    /// A single compressed part, which isn't a game by itself.
    static let partExtension = "ncz"

    static func isContainer(_ url: URL) -> Bool { containerExtensions.contains(url.pathExtension.lowercased()) }

    /// "Game.nsz" becomes "Game.nsp"; "Game.xcz" becomes "Game.xci".
    static func convertedName(for url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem + (url.pathExtension.lowercased() == "xcz" ? ".xci" : ".nsp")
    }

    struct Failure: Error {
        enum Kind { case damaged, unsupported, noSpace, cancelled, other }
        let kind: Kind
        /// The converter's own explanation, in English, for logs and the "other" case.
        let detail: String
    }

    /// The converted file's exact size, read from the headers.
    static func convertedSize(of url: URL) throws -> Int64 {
        var error = [CChar](repeating: 0, count: 512)
        let size = nsz_converted_size(url.path, &error, error.count)
        if size < 0 { throw failure(Int32(size), error) }
        return size
    }

    /// Writes the .nsp or .xci for `url` to `destination`, replacing it. Nothing is left at `destination` on failure.
    static func convert(_ url: URL, to destination: URL) throws {
        var error = [CChar](repeating: 0, count: 512)
        let code = nsz_convert(url.path, destination.path, nil, nil, &error, error.count)
        if code != 0 { throw failure(code, error) }
    }

    private static func failure(_ code: Int32, _ error: [CChar]) -> Failure {
        let detail = String(cString: error)
        let kind: Failure.Kind = switch Int(code) {
        case Int(NSZ_ERROR_FORMAT), Int(NSZ_ERROR_VERIFY): .damaged
        case Int(NSZ_ERROR_UNSUPPORTED): .unsupported
        case Int(NSZ_ERROR_NO_SPACE): .noSpace
        case Int(NSZ_ERROR_CANCELLED): .cancelled
        default: .other
        }
        return Failure(kind: kind, detail: detail)
    }
}
