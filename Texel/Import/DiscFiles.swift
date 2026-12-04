import Foundation

/// The files a local PlayStation cue sheet or playlist needs, with their paths relative to the descriptor.
enum DiscFiles {
    static func isDescriptor(_ url: URL) -> Bool { ["cue", "m3u", "gdi"].contains(url.pathExtension.lowercased()) }

    static func companions(of primary: URL) throws -> [URL] {
        guard isDescriptor(primary) else { return [] }
        let root = primary.deletingLastPathComponent().standardizedFileURL
        let allowed = root.resolvingSymlinksInPath().pathComponents
        var visited: Set<URL> = [primary.standardizedFileURL]
        var result: [URL] = []

        func visit(_ descriptor: URL) throws {
            let text: String
            do { text = try String(contentsOf: descriptor, encoding: .utf8) }
            catch { text = try String(contentsOf: descriptor, encoding: .isoLatin1) }
            let isGDI = descriptor.pathExtension.lowercased() == "gdi"
            var lines = text.components(separatedBy: .newlines)
            if isGDI {
                lines = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard let first = lines.first, Int(first) == lines.count - 1, lines.count > 1 else { throw CocoaError(.fileReadCorruptFile) }
                lines.removeFirst()
            }
            let isCue = descriptor.pathExtension.lowercased() == "cue"
            for line in lines {
                var name = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{feff}")))
                if isCue {
                    let fields = name.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                    guard fields.count == 2, fields[0].uppercased() == "FILE",
                          let end = fields[1].lastIndex(where: \.isWhitespace) else { continue }
                    name = String(fields[1][..<end]).trimmingCharacters(in: .whitespaces)
                } else if isGDI {
                    let fields = name.split(maxSplits: 4, whereSeparator: \.isWhitespace)
                    guard fields.count == 5, fields.prefix(4).allSatisfy({ UInt($0) != nil }),
                          let end = fields[4].lastIndex(where: \.isWhitespace),
                          UInt(fields[4][end...].trimmingCharacters(in: .whitespaces)) != nil else { throw CocoaError(.fileReadCorruptFile) }
                    name = String(fields[4][..<end]).trimmingCharacters(in: .whitespaces)
                } else if name.isEmpty || name.hasPrefix("#") { continue }
                if name.first == "\"", name.last == "\"", name.count >= 2 { name = String(name.dropFirst().dropLast()) }
                let requested = descriptor.deletingLastPathComponent().appendingPathComponent(name).standardizedFileURL
                let file = isCue ? resolvedCueTrack(requested, under: root) : requested
                guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\\"), !name.contains("://"),
                      file.pathComponents.starts(with: root.pathComponents),
                      file.resolvingSymlinksInPath().pathComponents.starts(with: allowed),
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError, userInfo: [
                        NSLocalizedDescriptionKey: String(format: "Couldn’t import “%@” referenced by %@. Select the folder containing the disc files.".localized,
                                                          name, descriptor.lastPathComponent)
                    ])
                }
                guard visited.insert(file).inserted else { continue }
                result.append(file)
                if !isCue, !isGDI, isDescriptor(file) { try visit(file) }
            }
        }
        try visit(primary)
        return result
    }

    /// A separated track sometimes loses the region or spaces during renaming. Require an
    /// unambiguous match for the same title, track number and extension within the same folder.
    private static func resolvedCueTrack(_ requested: URL, under root: URL) -> URL {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: requested.path),
              requested.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents.starts(with: root.resolvingSymlinksInPath().pathComponents),
              requested.lastPathComponent.range(of: #"(?i)\(track\s+\d+\)"#, options: .regularExpression) != nil else { return requested }
        func trackKey(_ url: URL) -> String {
            url.lastPathComponent.lowercased()
                .replacingOccurrences(of: #"\((usa|europe|japan|world)\)"#, with: "", options: .regularExpression)
                .filter { !$0.isWhitespace }
        }
        let key = trackKey(requested)
        let neighbors = (try? fm.contentsOfDirectory(at: requested.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        let matches = neighbors.filter { trackKey($0) == key }
        return matches.count == 1 ? matches[0].standardizedFileURL : requested
    }

    /// The importer calls this only on its staged copies. The normalized sheet travels with its tracks.
    static func repairStagedCue(_ cue: URL, under root: URL) throws {
        let original: String
        do { original = try String(contentsOf: cue, encoding: .utf8) }
        catch { original = try String(contentsOf: cue, encoding: .isoLatin1) }
        let parent = cue.deletingLastPathComponent()
        var changed = false
        let lines = original.components(separatedBy: "\n").map { line -> String in
            let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0].uppercased() == "FILE",
                  let end = fields[1].lastIndex(where: \.isWhitespace) else { return line }
            let token = String(fields[1][..<end]).trimmingCharacters(in: .whitespaces)
            let name = token.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !name.hasPrefix("/"), !name.contains("\\"), !name.contains("://") else { return line }
            let requested = parent.appendingPathComponent(name).standardizedFileURL
            let resolved = resolvedCueTrack(requested, under: root)
            guard resolved != requested,
                  resolved.resolvingSymlinksInPath().pathComponents.starts(with: root.resolvingSymlinksInPath().pathComponents),
                  let range = line.range(of: token) else { return line }
            let path = (name as NSString).deletingLastPathComponent
            let replacement = path.isEmpty ? resolved.lastPathComponent : (path as NSString).appendingPathComponent(resolved.lastPathComponent)
            changed = true
            return line.replacingCharacters(in: range, with: "\"" + replacement + "\"")
        }
        if changed { try lines.joined(separator: "\n").write(to: cue, atomically: true, encoding: .utf8) }
    }

    static func copy(_ file: URL, beside primary: URL, into folder: URL) throws -> URL {
        let root = primary.deletingLastPathComponent().standardizedFileURL.pathComponents
        let relative = file.standardizedFileURL.pathComponents.dropFirst(root.count)
        let destination = relative.reduce(folder) { $0.appendingPathComponent($1) }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: file, to: destination)
        return destination
    }
}
