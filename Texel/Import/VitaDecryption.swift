import Foundation
import Observation
import os
import UIKit

/// Decrypts a protected Vita game folder (one with `sce_pfs`) in place on the phone, with the player's own keys file
/// and the game's NoNpDrm license. The work is done by `Tools/vita-crypto` (`vita_decrypt_game`), which keeps a journal
/// in the folder, so a cancelled or killed run continues where it stopped the next time it is called.
enum VitaDecryption {
    /// Why a decryption stopped: the library's status and its own (technical, English) message.
    struct Failure: Error, Equatable {
        let status: vita_status
        let message: String

        var isCancelled: Bool { status == VITA_ERR_CANCELLED }

        /// What happened and what to do, in plain words for the player.
        var explanation: String {
            switch status {
            case VITA_ERR_MISSING_KEY:
                let names = Self.missingKeyNames(in: message)
                return String(format: "Your vita_keys.txt is missing %@. Add it to the file, import the file again in Settings › System files › PlayStation Vita, then press Play.".localized,
                              names.isEmpty ? "a key this game needs".localized : names)
            case VITA_ERR_KEYS_FILE:
                return "Your vita_keys.txt can't be read. Fix the line named below, then import the file again in Settings › System files › PlayStation Vita.".localized
            case VITA_ERR_NO_LICENSE:
                return "Texel can't find this game's license. Attach its work.bin file or zRIF code in Vita options, then press Play.".localized
            case VITA_ERR_WRONG_LICENSE:
                return "The license doesn't match this game, or the keys don't fit it. Attach the license for this exact game and edition, then press Play.".localized
            case VITA_ERR_UNSUPPORTED_LICENSE:
                return "This license is tied to the Vita it came from, so it can't be used on another device. Attach a NoNpDrm license for this game (its work.bin file or zRIF code).".localized
            case VITA_ERR_UNSUPPORTED_FORMAT:
                return "Texel can't decrypt this kind of content yet. Decrypt it on your Vita or in Vita3K, then import the decrypted folder.".localized
            case VITA_ERR_NO_SPACE:
                if let bytes = Self.neededBytes(in: message) {
                    return String(format: "There isn't enough free space. Free up at least %@ on your iPhone, then press Play: Texel continues where it stopped.".localized,
                                  ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                return "There isn't enough free space on your iPhone. Free up some space, then press Play: Texel continues where it stopped.".localized
            case VITA_ERR_CORRUPT:
                return "Part of this game is damaged or missing. Delete it, copy the complete game folder to your iPhone again, and import it.".localized
            case VITA_ERR_NO_MEMORY:
                return "Your iPhone ran low on memory. Close other apps, then press Play: Texel continues where it stopped.".localized
            case VITA_ERR_CANCELLED:
                return "Decryption paused. Press Play to continue where it stopped.".localized
            default:
                return "Texel couldn't read or write this game's files. Make sure there's free space, then press Play: Texel continues where it stopped.".localized
            }
        }

        /// The key names in "The keys file is missing: a, b." or "The keys file has no a. …".
        static func missingKeyNames(in message: String) -> String {
            for marker in ["missing: ", "has no "] {
                guard let start = message.range(of: marker)?.upperBound else { continue }
                var names = message[start...].prefix { $0 != "." }
                if names.hasSuffix(" ") { names = names.dropLast() }
                return String(names)
            }
            return ""
        }

        /// "… (needs 812 MB free)." from the library's space check.
        static func neededBytes(in message: String) -> Int64? {
            guard let start = message.range(of: "needs ")?.upperBound,
                  let megabytes = Int64(message[start...].prefix(while: \.isNumber)) else { return nil }
            return megabytes << 20
        }
    }

    /// A game folder Texel can decrypt on the phone: an installed folder (not a `.pkg`) that still has `sce_pfs`.
    static func isProtectedFolder(_ launchFile: URL) -> Bool {
        launchFile.pathExtension.lowercased() != "pkg"
            && FileManager.default.fileExists(atPath: launchFile.deletingLastPathComponent().appendingPathComponent("sce_pfs/files.db").path)
    }

    /// True when an earlier run stopped part way (its journal is still in the folder).
    static func isPartlyDecrypted(_ gameFolder: URL) -> Bool {
        FileManager.default.fileExists(atPath: gameFolder.appendingPathComponent(".texel-vita-decrypt").path)
    }

    /// 1: still encrypted, 0: plain SELF, nil: not a Vita SELF (or unreadable).
    static func selfIsEncrypted(_ file: URL) -> Bool? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        let result = data.withUnsafeBytes { vita_self_is_encrypted($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
        return result < 0 ? nil : result == 1
    }

    // MARK: Keys file

    /// Parses a keys file and returns the names of the keys protected games need that it lacks (empty when complete).
    /// Throws when the text isn't a keys file the library accepts, or names none of the keys it knows.
    static func missingGameKeys(inKeysText text: String) throws -> [String] {
        let keys = try parseKeys(text)
        defer { vita_keys_free(keys) }
        let all = UInt32(VITA_KEYSET_GAME) | UInt32(VITA_KEYSET_SELF_USER) | UInt32(VITA_KEYSET_SEALEDKEY)
        let empty = try parseKeys("")
        defer { vita_keys_free(empty) }
        guard vita_keys_missing(keys, all, nil, 0) < vita_keys_missing(empty, all, nil, 0) else {
            throw Failure(status: VITA_ERR_KEYS_FILE, message: "The file names none of the Vita keys Texel uses.")
        }
        return missing(UInt32(VITA_KEYSET_GAME), in: keys)
    }

    private static func parseKeys(_ text: String) throws -> OpaquePointer {
        var keys: OpaquePointer?
        var error = vita_error()
        let bytes = text.utf8CString // NUL-terminated, so never empty
        let status = bytes.withUnsafeBufferPointer { vita_keys_parse($0.baseAddress, $0.count - 1, &keys, &error) }
        guard status == VITA_OK, let keys else { throw Failure(status: status, message: error.text) }
        return keys
    }

    private static func missing(_ sets: UInt32, in keys: OpaquePointer) -> [String] {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard vita_keys_missing(keys, sets, &buffer, buffer.count) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Decrypting

    /// Decrypts `gameFolder` in place. Blocks until done, so call it off the main thread. `progress` gets 0…1;
    /// `shouldCancel` is polled about once per megabyte. `license` is an attached .rif, or nil for the game's own
    /// `sce_sys/package/work.bin`.
    static func run(gameFolder: URL, keysFile: URL, license: URL?,
                    progress: @escaping (Double) -> Void, shouldCancel: @escaping () -> Bool) throws {
        var keys: OpaquePointer?
        var error = vita_error()
        guard vita_keys_load_file(keysFile.path, &keys, &error) == VITA_OK, let keys else {
            throw Failure(status: error.code == VITA_OK ? VITA_ERR_KEYS_FILE : error.code, message: error.text)
        }
        defer { vita_keys_free(keys) }
        let context = ProgressContext(progress: progress, shouldCancel: shouldCancel)
        let status = withExtendedLifetime(context) {
            vita_decrypt_game(gameFolder.path, keys, license?.path, { raw, done, total in
                guard let raw else { return 0 }
                let context = Unmanaged<ProgressContext>.fromOpaque(raw).takeUnretainedValue()
                context.progress(total == 0 ? 0 : min(1, Double(done) / Double(total)))
                #if DEBUG
                // Slows a run down for screenshots of the progress card (synthetic games decrypt in a blink).
                if let delay = ProcessInfo.processInfo.environment["TEXEL_VITA_DECRYPT_DELAY_MS"].flatMap(UInt32.init) {
                    usleep(delay * 1000)
                }
                #endif
                return context.shouldCancel() ? 1 : 0
            }, Unmanaged.passUnretained(context).toOpaque(), &error)
        }
        guard status == VITA_OK else { throw Failure(status: status, message: error.text) }
    }

    private final class ProgressContext {
        let progress: (Double) -> Void
        let shouldCancel: () -> Bool
        init(progress: @escaping (Double) -> Void, shouldCancel: @escaping () -> Bool) {
            self.progress = progress
            self.shouldCancel = shouldCancel
        }
    }
}

private extension vita_error {
    var text: String {
        withUnsafeBytes(of: message) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

/// One decryption shown on screen: progress, cancel, and the phone kept awake and alive for a short app switch.
@MainActor @Observable
final class VitaDecryptionJob: Identifiable {
    enum Phase: Equatable {
        case running, stopping, finished, paused
        case failed(VitaDecryption.Failure)
    }

    let id = UUID()
    let title: String
    let gameFolder: URL
    private let keysFile: URL
    private let license: URL?
    private(set) var phase: Phase = .running
    private(set) var progress: Double = 0
    private(set) var resuming = false

    @ObservationIgnored private let cancelRequested = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var userCancelled = false
    @ObservationIgnored private var working = false
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var wasIdleTimerDisabled = false

    init(title: String, gameFolder: URL, keysFile: URL, license: URL?) {
        self.title = title
        self.gameFolder = gameFolder
        self.keysFile = keysFile
        self.license = license
    }

    /// A job for a protected game folder that has its license and the player's keys file; nil otherwise (the game
    /// page then explains what's missing).
    static func prepare(launchFile: URL, title: String, keysFile: URL = SystemFile.vitaKeysFile,
                        licenses: VitaLicenseStore = VitaLicenseStore()) -> VitaDecryptionJob? {
        guard VitaDecryption.isProtectedFolder(launchFile), FileManager.default.fileExists(atPath: keysFile.path),
              let content = VitaContent.at(launchFile),
              let match = licenses.resolve(for: content, launchFile: launchFile) else { return nil }
        return VitaDecryptionJob(title: content.title.isEmpty ? title : content.title,
                                 gameFolder: launchFile.deletingLastPathComponent(), keysFile: keysFile,
                                 license: match.source == .attached ? match.file : nil)
    }

    func start() {
        guard !working else { return }
        working = true
        phase = .running
        resuming = VitaDecryption.isPartlyDecrypted(gameFolder)
        userCancelled = false
        cancelRequested.withLock { $0 = false }
        wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        // A short app switch keeps going; if iOS wants the time back, stop at the next megabyte (the journal resumes).
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Vita decryption") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cancelRequested.withLock { $0 = true }
                self.endBackgroundTask()
            }
        }
        let (folder, keys, license, cancel) = (gameFolder, keysFile, license, cancelRequested)
        // Holds the job until the run ends, so the idle timer and background task are always given back.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var last = -1.0
            let outcome = Result {
                try VitaDecryption.run(gameFolder: folder, keysFile: keys, license: license, progress: { value in
                    guard value - last >= 0.004 || value >= 1 else { return }
                    last = value
                    Task { @MainActor in self.progress = max(self.progress, value) }
                }, shouldCancel: { cancel.withLock { $0 } })
            }
            Task { @MainActor in self.finish(outcome) }
        }
    }

    func cancel() {
        guard phase == .running else { return }
        userCancelled = true
        phase = .stopping
        cancelRequested.withLock { $0 = true }
    }

    private func finish(_ outcome: Result<Void, Error>) {
        working = false
        UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
        endBackgroundTask()
        switch outcome {
        case .success:
            progress = 1
            phase = .finished
        case .failure(let failure as VitaDecryption.Failure) where failure.isCancelled:
            phase = .paused
        case .failure(let failure as VitaDecryption.Failure):
            phase = .failed(failure)
        case .failure(let error):
            phase = .failed(VitaDecryption.Failure(status: VITA_ERR_IO, message: error.localizedDescription))
        }
        if userCancelled, phase != .finished { phase = .paused }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
