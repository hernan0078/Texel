import Foundation
import GameController
import MetricKit
import Observation
import UIKit
import os

/// What Texel knew when a game stopped with an error, or when Texel closed while a game was running.
/// Kept on the phone (the last `CrashReportStore.limit`) and sent only when the player sends the email themselves.
/// It never holds key, BIOS or license contents, account names or e-mail addresses, and paths are made relative.
struct CrashReport: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        /// A player showed its error card.
        case gameStopped
        /// Texel was relaunched while a game was still marked as running in the foreground.
        case unexpectedClose
    }

    struct Field: Codable, Equatable {
        var label: String
        var value: String
    }

    struct Log: Codable, Equatable {
        var name: String
        var text: String
    }

    var id = UUID()
    var date = Date()
    var kind: Kind
    var gameID: UUID
    var gameTitle: String
    var console: String
    var consoleTag: String
    /// File name, extension and size.
    var file: [Field]
    /// Title ID, serial, product code or content ID, where Texel can read them.
    var identifiers: [Field]
    var engine: [Field]
    var message: String
    var details: String?
    var device: [Field]
    var settings: [Field]
    /// Yes or no per key, BIOS or firmware file the console can use. Never the contents.
    var systemFiles: [Field]
    var logs: [Log]
    /// When the game started, for an unexpected close (and for matching a MetricKit crash to it).
    var playStarted: Date?
    /// An `MXCrashDiagnostic` that arrived later and matches this report.
    var crashDiagnostic: String?
    /// The library still offers to send it once.
    var offerPending = false

    /// The subject of the email.
    var subject: String {
        String(format: "Texel crash report: %@ (%@)".localized, gameTitle, console)
    }

    /// Everything but the logs and the MetricKit diagnostic.
    var summary: String {
        var lines = ["Texel crash report"]
        lines.append(kind == .gameStopped ? "What happened: the game stopped with an error"
                                          : "What happened: Texel closed unexpectedly during the game")
        lines.append("Date: \(Self.dateText(date))")
        if let playStarted { lines.append("Game started: \(Self.dateText(playStarted))") }
        lines.append("Report ID: \(id.uuidString)")
        lines.append("")
        lines.append("Game: \(gameTitle)")
        lines.append("Console: \(console) (\(consoleTag))")
        for field in file + identifiers + engine { lines.append("\(field.label): \(field.value)") }
        lines.append("")
        lines.append("Message: \(message)")
        if let details, !details.isEmpty {
            lines.append("Details:")
            lines.append(details)
        }
        func section(_ title: String, _ fields: [Field]) {
            guard !fields.isEmpty else { return }
            lines.append("")
            lines.append("— \(title) —")
            for field in fields { lines.append("\(field.label): \(field.value)") }
        }
        section("Device", device)
        section("Game settings", settings)
        section("System files (installed or not; contents never included)", systemFiles)
        return lines.joined(separator: "\n")
    }

    /// The whole report as plain text: the summary, then each log, then the MetricKit diagnostic.
    var text: String {
        var parts = [summary]
        for log in logs {
            parts.append("=== \(log.name) ===\n\(log.text)")
        }
        if logs.isEmpty { parts.append("=== Logs ===\nNo engine log was available.") }
        if let crashDiagnostic { parts.append("=== MetricKit crash diagnostic ===\n\(crashDiagnostic)") }
        return parts.joined(separator: "\n\n")
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss ZZZZZ"
        return formatter.string(from: date)
    }
}

// MARK: - Building a report

/// Where the reporter reads from. Tests point it at a temporary folder.
struct CrashReportEnvironment {
    /// Application Support: the engines' log files live under it.
    var support = URL.applicationSupportDirectory
    /// The app's home folder, removed from every path in the report.
    var home = NSHomeDirectory()
    var frameworks = Bundle.main.privateFrameworksPath
    /// Lines per log kept in a report.
    var logLines = 200

    static let live = CrashReportEnvironment()
}

extension CrashReport {
    /// A report for `game`. `coreLog` is Texel's own copy of the libretro core's recent log lines.
    static func make(kind: Kind, game: Game, fileURL: URL?, message: String, details: String?,
                     identifiers: [Field]? = nil, coreLog: [String], playStarted: Date? = nil,
                     environment: CrashReportEnvironment = .live) -> CrashReport {
        let clean = { (text: String) in ReportSanitizer.clean(text, home: environment.home) }
        let ext = (game.fileName as NSString).pathExtension.lowercased()
        let file = [
            Field(label: "File", value: clean(game.fileName)),
            Field(label: "Extension", value: ext.isEmpty ? "none" : "." + ext),
            Field(label: "Size", value: "\(ByteCountFormatter.string(fromByteCount: game.sizeBytes, countStyle: .file)) (\(game.sizeBytes) bytes)"),
        ]
        var logs: [Log] = []
        let lines = coreLog.suffix(environment.logLines)
        if !lines.isEmpty {
            logs.append(Log(name: "Core log (last \(lines.count) lines Texel received)", text: clean(lines.joined(separator: "\n"))))
        }
        logs += engineLogs(for: game, environment: environment)
        return CrashReport(
            kind: kind, gameID: game.id, gameTitle: game.title, console: game.system.name, consoleTag: game.system.tag,
            file: file,
            identifiers: (identifiers ?? fileURL.map { Self.identifiers(for: game.system, file: $0) } ?? []).map {
                Field(label: $0.label, value: clean($0.value))
            },
            engine: engine(for: game, environment: environment),
            message: clean(message), details: details.map(clean),
            device: deviceFields(), settings: settingsFields(for: game),
            systemFiles: systemFileFields(for: game.system),
            logs: logs, playStarted: playStarted)
    }

    /// Title IDs and serials Texel can read from the file without starting the game.
    static func identifiers(for system: GameSystem, file: URL) -> [Field] {
        var fields: [Field] = []
        switch system {
        case .nintendoSwitch:
            if let id = SwitchPackage.titleID(of: file) { fields.append(Field(label: "Title ID", value: String(format: "%016llX", id))) }
        case .vita:
            if let content = VitaContent.at(file) {
                fields.append(Field(label: "Title ID", value: content.titleID))
                if let id = content.contentID { fields.append(Field(label: "Content ID", value: id)) }
            }
        case .n3ds:
            if let code = threeDSProductCode(file) { fields.append(Field(label: "Product code", value: code)) }
        case .ps1, .ps2, .psp, .gamecube, .wii, .dreamcast:
            let extras = ["cue", "gdi", "m3u"].contains(file.pathExtension.lowercased()) ? ((try? DiscFiles.companions(of: file)) ?? []) : []
            if let serial = GameIdentifier.serial(primary: file, extras: extras, system: system) {
                fields.append(Field(label: [.gamecube, .wii].contains(system) ? "Game ID" : "Serial", value: serial))
            }
        default:
            break
        }
        return fields
    }

    /// The product code in a 3DS cartridge image's first NCCH header (CTR-P-XXXX), which is never encrypted.
    static func threeDSProductCode(_ url: URL) -> String? {
        func read(_ offset: UInt64, _ count: Int) -> Data? {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return data
        }
        var ncch: UInt64 = 0
        switch url.pathExtension.lowercased() {
        case "3ds", "cci":
            guard let header = read(0, 0x200), header[0x100..<0x104].elementsEqual("NCSD".utf8) else { return nil }
            let units = header[0x120..<0x124].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            ncch = units * 0x200
        case "cxi", "app":
            ncch = 0
        default:
            return nil
        }
        guard let header = read(ncch, 0x200), header[0x100..<0x104].elementsEqual("NCCH".utf8) else { return nil }
        let code = String(decoding: header[0x150..<0x160].prefix { $0 != 0 }, as: UTF8.self)
        guard !code.isEmpty, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return code
    }

    /// The engine that runs this console, with the version and build UUID of its binary when they can be read.
    static func engine(for game: Game, environment: CrashReportEnvironment = .live) -> [Field] {
        let name: String
        let binary: String?
        if game.system == .nintendoSwitch {
            (name, binary) = ("TexelSwitch (Ryujinx-based, interpreter)", "TexelSwitch")
        } else if game.system == .wiiu {
            (name, binary) = ("Cemu (Muffin, interpreter)", CemuCore.frameworkName)
        } else if game.usesWebPS2Core {
            (name, binary) = ("Play! web build", nil)
        } else if let kind = LibretroCore.Kind.forSystem(game.system) {
            (name, binary) = (kind.rawValue, kind.rawValue)
        } else {
            (name, binary) = ("none in this build", nil)
        }
        var fields = [Field(label: "Engine", value: name)]
        if let binary, let frameworks = environment.frameworks {
            let folder = URL(fileURLWithPath: frameworks).appending(path: "\(binary).framework", directoryHint: .isDirectory)
            if let info = NSDictionary(contentsOf: folder.appending(path: "Info.plist")) {
                let version = [info["CFBundleShortVersionString"], info["CFBundleVersion"]].compactMap { $0 as? String }
                if !version.isEmpty { fields.append(Field(label: "Engine version", value: version.joined(separator: " · "))) }
            }
            if let uuid = MachOUUID.read(folder.appending(path: binary)) {
                fields.append(Field(label: "Engine UUID", value: uuid))
            }
        }
        return fields
    }

    static func deviceFields() -> [Field] {
        let device = UIDevice.current
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        let bytes = { (count: Int64) in ByteCountFormatter.string(fromByteCount: count, countStyle: .memory) }
        let free = (try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        // 0 where iOS sets no limit (the simulator).
        let available = os_proc_available_memory()
        let controllers = GCController.controllers().compactMap { $0.vendorName ?? $0.productCategory }
        var fields = [
            Field(label: "Model", value: "\(DiagnosticReport.modelIdentifier) (\(device.model))"),
            Field(label: "System", value: "\(device.systemName) \(device.systemVersion)"),
            Field(label: "Texel", value: DiagnosticReport.appVersion),
            Field(label: "App language", value: "\(Bundle.main.preferredLocalizations.first ?? "?") · device \(Locale.preferredLanguages.prefix(3).joined(separator: ", "))"),
            Field(label: "Free storage", value: free.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "?"),
            Field(label: "Thermal state", value: thermal + (ProcessInfo.processInfo.isLowPowerModeEnabled ? " · Low Power Mode on" : "")),
            Field(label: "Memory", value: "Texel uses \(bytes(Int64(MemoryInfo.footprint))), "
                  + (available > 0 ? "\(bytes(Int64(available))) more available, " : "")
                  + "\(bytes(Int64(ProcessInfo.processInfo.physicalMemory))) in the device"),
            Field(label: "Controllers", value: controllers.isEmpty ? "none" : controllers.joined(separator: ", ")),
        ]
        if device.userInterfaceIdiom == .pad { fields.append(Field(label: "Layout", value: "iPad")) }
        return fields
    }

    /// The performance profile and every per-game option, as Texel stores them.
    static func settingsFields(for game: Game) -> [Field] {
        let preferences = GamePreferences.read(game.id)
        var fields = [Field(label: "Performance profile", value: preferences.profile().rawValue
                            + (preferences.performanceProfile == nil ? " (from Settings)" : " (this game)"))]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(preferences), let json = String(data: data, encoding: .utf8) {
            fields.append(Field(label: "Game options", value: json))
        }
        if game.system == .ps2 { fields.append(Field(label: "PS2 core", value: game.usesWebPS2Core ? "web" : LibretroCore.Kind.playStation2.rawValue)) }
        return fields
    }

    static func systemFileFields(for system: GameSystem) -> [Field] {
        var fields = SystemFile.allCases.filter { $0.system == system }.map {
            Field(label: $0.title, value: $0.installed.isEmpty ? "no" : "yes")
        }
        if system == .vita {
            fields.append(Field(label: "Personal Vita firmware", value: VitaSystemFiles().usesPersonalFiles ? "yes" : "no"))
        }
        return fields
    }

    /// The tails of the log files the engine for this console writes itself.
    static func engineLogs(for game: Game, environment: CrashReportEnvironment) -> [Log] {
        let support = environment.support
        var files: [(String, URL)] = []
        switch game.system {
        case .nintendoSwitch:
            files = [("Switch errors.log", support.appending(path: "Switch/Logs/errors.log")),
                     ("Switch a64-fault.txt (interpreter faults)", support.appending(path: "Switch/Logs/a64-fault.txt"))]
        case .wiiu:
            files = [("Wii U log.txt", support.appending(path: "WiiU/mlc/log.txt"))]
        case .gamecube, .wii:
            files = [("dolphin.log", support.appending(path: "System/User/Logs/dolphin.log"))]
        case .ps2:
            files = [("PS2 emulog.txt", support.appending(path: "GameSystems/\(game.id.uuidString)/pcsx2/logs/emulog.txt"))]
        default:
            break
        }
        return files.compactMap { name, url in
            guard let tail = LogTail.read(url, lines: environment.logLines), !tail.text.isEmpty else { return nil }
            let modified = tail.modified.map { ", changed \(CrashReport.dateText($0))" } ?? ""
            return Log(name: "\(name) (last \(tail.count) lines\(modified))", text: ReportSanitizer.clean(tail.text, home: environment.home))
        }
    }
}

/// The last lines of a text file, read from its end so a large log costs little.
enum LogTail {
    static func read(_ url: URL, lines: Int, maxBytes: Int = 48 * 1024) -> (text: String, count: Int, modified: Date?)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        var all = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        if start > 0, !all.isEmpty { all.removeFirst() } // A partial first line.
        while all.last?.isEmpty == true { all.removeLast() }
        let kept = Array(all.suffix(lines))
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return (kept.joined(separator: "\n"), kept.count, modified)
    }
}

/// Removes what could identify the player: the app's container paths (which on a Mac or simulator include the
/// user's name), user folders, e-mail addresses and long hexadecimal strings, which is what keys look like.
enum ReportSanitizer {
    private static let rules: [(NSRegularExpression, String)] = [
        // An app container anywhere: /var/mobile/Containers/Data/Application/<UUID>, a simulator's, an app group.
        (#"[^\s"'(<>=]*/Containers/(?:Data|Bundle|Shared)/(?:Application|AppGroup)/[0-9A-Fa-f-]{36}(?:/[^/\s"']+\.app)?"#, "~"),
        (#"/Users/[^/\s"']+"#, "/Users/<user>"),
        (#"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, "<email>"),
        // AES keys are 32 or 64 hexadecimal digits; title IDs (16) and UUIDs (with dashes) stay.
        (#"\b[0-9A-Fa-f]{32,}\b"#, "<hex removed>"),
    ].map { (try! NSRegularExpression(pattern: $0.0, options: [.caseInsensitive]), $0.1) }

    static func clean(_ text: String, home: String = NSHomeDirectory()) -> String {
        var result = text
        if !home.isEmpty, home != "/" {
            result = result.replacingOccurrences(of: "/private" + home, with: "~").replacingOccurrences(of: home, with: "~")
        }
        for (pattern, replacement) in rules {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: replacement)
        }
        return result
    }
}

/// The build UUID (LC_UUID) of a Mach-O file, read from disk without loading it.
enum MachOUUID {
    static func read(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        func bytes(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            try? handle.seek(toOffset: offset)
            guard let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        func little(_ b: [UInt8], _ at: Int) -> UInt32 { b[at...at + 3].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        func big(_ b: [UInt8], _ at: Int) -> UInt32 { b[at...at + 3].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        guard let magic = bytes(0, 8) else { return nil }
        var base: UInt64 = 0
        if big(magic, 0) == 0xCAFE_BABE {
            // A universal binary: use its arm64 slice.
            let count = Int(big(magic, 4))
            guard count < 16, let arches = bytes(8, count * 20) else { return nil }
            guard let slice = (0..<count).first(where: { big(arches, $0 * 20) == 0x0100_000C }) else { return nil }
            base = UInt64(big(arches, slice * 20 + 8))
        }
        guard let header = bytes(base, 32), little(header, 0) == 0xFEED_FACF else { return nil }
        let commands = Int(little(header, 16)), size = Int(little(header, 20))
        guard size < 1 << 20, let table = bytes(base + 32, size) else { return nil }
        var at = 0
        for _ in 0..<commands where at + 8 <= table.count {
            let command = little(table, at), length = Int(little(table, at + 4))
            if command == 0x1B, at + 24 <= table.count {
                return UUID(uuid: (table[at + 8], table[at + 9], table[at + 10], table[at + 11], table[at + 12], table[at + 13],
                                   table[at + 14], table[at + 15], table[at + 16], table[at + 17], table[at + 18], table[at + 19],
                                   table[at + 20], table[at + 21], table[at + 22], table[at + 23])).uuidString
            }
            guard length > 0 else { break }
            at += length
        }
        return nil
    }
}

enum MemoryInfo {
    /// The app's memory footprint, the figure iOS compares with its limit.
    static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

// MARK: - The core's log lines

/// The last lines libretro cores sent through the log callback (`LibretroHost`). While a game runs they are also
/// written to disk every few seconds, so a report after a crash still has them.
final class CoreLogBuffer: @unchecked Sendable {
    static let shared = CoreLogBuffer()
    static let capacity = 200

    private let lock = NSLock()
    private var lines: [String] = []
    private var persistURL: URL?
    private var flushScheduled = false
    private let queue = DispatchQueue(label: "texel.crash-report.core-log", qos: .utility)

    func append(level: Int32, _ message: UnsafePointer<CChar>) {
        let names = ["debug", "info", "warn", "error"]
        var text = String(cString: message)
        while text.last?.isNewline == true { text.removeLast() }
        if text.count > 600 { text = String(text.prefix(600)) + "…" }
        let line = "[\(names[Int(max(0, min(3, level)))])] \(text)"
        let flush: Bool = lock.withLock {
            lines.append(line)
            if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
            guard persistURL != nil, !flushScheduled else { return false }
            flushScheduled = true
            return true
        }
        if flush { queue.asyncAfter(deadline: .now() + 2) { [self] in write() } }
    }

    func note(_ text: String) {
        lock.withLock {
            lines.append("— \(text) —")
            if lines.count > Self.capacity { lines.removeFirst(lines.count - Self.capacity) }
        }
    }

    var snapshot: [String] { lock.withLock { lines } }

    /// While set, the lines are mirrored to this file.
    func persist(to url: URL?) {
        lock.withLock { persistURL = url }
        if url != nil { queue.async { [self] in write() } }
    }

    private func write() {
        let (url, text): (URL?, String) = lock.withLock {
            flushScheduled = false
            return (persistURL, lines.joined(separator: "\n"))
        }
        guard let url else { return }
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    #if DEBUG
    func removeAll() { lock.withLock { lines.removeAll() } }
    #endif
}

// MARK: - Storage

/// The reports on disk, one JSON file each, and the marker for a game in progress.
struct CrashReportStore {
    static let limit = 10
    let directory: URL

    static let live = CrashReportStore(directory: URL.applicationSupportDirectory.appending(path: "CrashReports", directoryHint: .isDirectory))

    /// What the marker records about the running game.
    struct GameInProgress: Codable {
        var game: Game
        var identifiers: [CrashReport.Field]?
        var started: Date
        /// Texel is in the background, where iOS may close it without anything having gone wrong.
        var inBackground = false
    }

    var markerURL: URL { directory.appending(path: "game-in-progress.json") }
    var coreLogURL: URL { directory.appending(path: "core-log.txt") }

    private func prepare() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(values)
    }

    private func url(for id: UUID) -> URL { directory.appending(path: "report-\(id.uuidString).json") }

    func all() -> [CrashReport] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.lastPathComponent.hasPrefix("report-") && $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(CrashReport.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date > $1.date }
    }

    /// Saves the report, then deletes the oldest beyond `limit`.
    func save(_ report: CrashReport) {
        prepare()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(report) else { return }
        try? data.write(to: url(for: report.id), options: .atomic)
        for old in all().dropFirst(Self.limit) { delete(old.id) }
    }

    func delete(_ id: UUID) { try? FileManager.default.removeItem(at: url(for: id)) }

    func writeMarker(_ marker: GameInProgress) {
        prepare()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(marker) { try? data.write(to: markerURL, options: .atomic) }
    }

    func readMarker() -> GameInProgress? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: markerURL)).flatMap { try? decoder.decode(GameInProgress.self, from: $0) }
    }

    func clearMarker() {
        try? FileManager.default.removeItem(at: markerURL)
        try? FileManager.default.removeItem(at: coreLogURL)
    }

    /// At launch: a marker still there means Texel ended while a game was on screen. Turns it into a report
    /// (offered once in the library) and removes the marker. A game left in the background is not reported.
    @discardableResult
    func reportLeftoverMarker(environment: CrashReportEnvironment = .live) -> CrashReport? {
        guard let marker = readMarker() else { return nil }
        let coreLog = (try? String(contentsOf: coreLogURL, encoding: .utf8))?.components(separatedBy: "\n").filter { !$0.isEmpty } ?? []
        clearMarker()
        guard !marker.inBackground else { return nil }
        let minutes = max(0, Int(Date().timeIntervalSince(marker.started) / 60))
        var report = CrashReport.make(
            kind: .unexpectedClose, game: marker.game, fileURL: nil,
            message: "Texel closed unexpectedly while playing \(marker.game.title).",
            details: "The game had been running for about \(minutes) min. Device details below are from the next launch.",
            identifiers: marker.identifiers ?? [], coreLog: coreLog, playStarted: marker.started, environment: environment)
        report.offerPending = true
        save(report)
        return report
    }
}

// MARK: - The reporter

/// Records reports for the players and the library. Nothing is sent from here: the player sends the email.
@MainActor @Observable
final class CrashReporter {
    static let shared = CrashReporter()

    private(set) var reports: [CrashReport] = []
    @ObservationIgnored var store = CrashReportStore.live
    @ObservationIgnored private var marker: CrashReportStore.GameInProgress?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var metrics: MetricSubscriber?
    @ObservationIgnored private var launched = false

    /// The newest report the library still offers to send.
    var offer: CrashReport? { reports.first { $0.offerPending } }

    private var enabled: Bool {
        if ScreenshotMode.isOn { return false }
        return NSClassFromString("XCTestCase") == nil || store.directory != CrashReportStore.live.directory
    }

    /// Once per launch: turns a leftover marker into a report and starts listening for MetricKit crashes.
    func launch() {
        guard !launched, enabled else { return }
        launched = true
        store.reportLeftoverMarker()
        reload()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { CrashReporter.shared.setBackground(true) }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { CrashReporter.shared.setBackground(false) }
            },
        ]
        let subscriber = MetricSubscriber()
        metrics = subscriber
        MXMetricManager.shared.add(subscriber)
        Self.attach(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    func reload() { reports = store.all() }

    // MARK: Game in progress

    func gameStarted(_ game: Game, file: URL) {
        guard enabled else { return }
        let started = Date()
        marker = CrashReportStore.GameInProgress(game: game, started: started)
        store.writeMarker(marker!)
        CoreLogBuffer.shared.note("\(game.title) (\(game.system.tag)) started")
        CoreLogBuffer.shared.persist(to: store.coreLogURL)
        // Serials and title IDs read the file; keep that off the main thread.
        Task.detached(priority: .utility) {
            let identifiers = CrashReport.identifiers(for: game.system, file: file)
            await MainActor.run {
                guard var current = CrashReporter.shared.marker, current.started == started else { return }
                current.identifiers = identifiers
                CrashReporter.shared.marker = current
                CrashReporter.shared.store.writeMarker(current)
            }
        }
    }

    /// The player left the game normally (or after its error card).
    func gameEnded() {
        marker = nil
        CoreLogBuffer.shared.persist(to: nil)
        store.clearMarker()
    }

    private func setBackground(_ background: Bool) {
        guard var current = marker else { return }
        current.inBackground = background
        marker = current
        store.writeMarker(current)
    }

    // MARK: Reports

    /// A player's error card appeared. Returns the saved report (the same one if the card is shown again).
    @discardableResult
    func recordStop(game: Game, file: URL?, message: String, details: String?) -> CrashReport {
        if let recent = reports.first, recent.gameID == game.id, recent.kind == .gameStopped, recent.message == ReportSanitizer.clean(message),
           Date().timeIntervalSince(recent.date) < 30 {
            return recent
        }
        let report = CrashReport.make(kind: .gameStopped, game: game, fileURL: file, message: message, details: details,
                                      identifiers: marker?.identifiers, coreLog: CoreLogBuffer.shared.snapshot,
                                      playStarted: marker?.started)
        if enabled { store.save(report) }
        // The game is over; a crash from here on is not this game's.
        if marker != nil {
            marker = nil
            CoreLogBuffer.shared.persist(to: nil)
            store.clearMarker()
        }
        reload()
        if !enabled { reports.insert(report, at: 0) }
        return report
    }

    func dismissOffer(_ id: UUID) {
        guard var report = reports.first(where: { $0.id == id }), report.offerPending else { return }
        report.offerPending = false
        store.save(report)
        reload()
    }

    func delete(_ id: UUID) {
        store.delete(id)
        reload()
    }

    // MARK: MetricKit

    nonisolated static func attach(_ payloads: [MXDiagnosticPayload]) {
        let crashes = payloads.flatMap { payload in
            (payload.crashDiagnostics ?? []).map { (String(decoding: $0.jsonRepresentation(), as: UTF8.self),
                                                    payload.timeStampBegin, payload.timeStampEnd) }
        }
        guard !crashes.isEmpty else { return }
        Task { @MainActor in
            for crash in crashes { CrashReporter.shared.attachCrash(crash.0, from: crash.1, to: crash.2) }
        }
    }

    /// Puts a MetricKit crash on the newest unexpected-close report whose game was running in that window.
    func attachCrash(_ json: String, from begin: Date, to end: Date) {
        let clean = ReportSanitizer.clean(json)
        guard !reports.contains(where: { $0.crashDiagnostic == clean }) else { return }
        guard var report = reports.first(where: {
            $0.kind == .unexpectedClose && $0.crashDiagnostic == nil
                && end >= ($0.playStarted ?? $0.date).addingTimeInterval(-60) && begin <= $0.date
        }) else { return }
        report.crashDiagnostic = clean
        store.save(report)
        reload()
    }
}

private final class MetricSubscriber: NSObject, MXMetricManagerSubscriber {
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        CrashReporter.attach(payloads)
    }
}
