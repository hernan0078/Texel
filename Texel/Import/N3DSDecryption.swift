import Foundation
import Observation
import os
import UIKit

/// Decrypts an encrypted 3DS game on the phone, once, with the player's own `aes_keys.txt`, so Texel's 3DS engine
/// (Azahar, which refuses encrypted games) can start it. The work is done by `Tools/n3ds-crypto`:
/// - cartridge images (.3ds/.cci) and programs (.cxi/.app) are decrypted in place, with a journal next to the file so a
///   cancelled or killed run continues where it stopped the next time (`n3ds_decrypt_in_place`);
/// - a .cia becomes the decrypted game program, a .cxi next to it, because Azahar can't start a .cia
///   (`n3ds_decrypt_cia`, `N3DS_CIA_OUTPUT_CXI`). The .cia is removed afterwards and the library points at the .cxi.
enum N3DSDecryption {
    /// Why a decryption stopped: the library's status and its own (technical, English) message.
    struct Failure: Error, Equatable {
        let status: n3ds_status
        let message: String

        var isCancelled: Bool { status == N3DS_ERR_CANCELLED }

        /// What happened and what to do, in plain words for the player.
        var explanation: String {
            switch status {
            case N3DS_ERR_MISSING_KEY:
                let names = Self.missingKeyNames(in: message)
                return String(format: "Your aes_keys.txt is missing %@. Add it to the file, import the file again in Settings › System files › Nintendo 3DS, then press Play.".localized,
                              names.isEmpty ? "a key this game needs".localized : names)
            case N3DS_ERR_KEYS_FILE:
                return "Your aes_keys.txt can't be read. Import it again in Settings › System files › Nintendo 3DS.".localized
            case N3DS_ERR_NEEDS_SEED:
                return "This game also needs its seed: the small .dat file named after the game's title ID (or a seeddb.bin), from your own 3DS. Tap Add Seed File to pick it, or add it later in Settings › System files › Nintendo 3DS.".localized
            case N3DS_ERR_UNSUPPORTED_FORMAT:
                return "Texel can't decrypt this kind of 3DS file. Import the game itself (a .3ds, .cci, .cxi or .cia), not an update, DLC or DSiWare.".localized
            case N3DS_ERR_NO_SPACE:
                if let bytes = Self.neededBytes(in: message) {
                    return String(format: "There isn't enough free space. Free up at least %@ on your iPhone, then press Play.".localized,
                                  ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                return "There isn't enough free space on your iPhone. Free up some space, then press Play.".localized
            case N3DS_ERR_CORRUPT:
                return "The decrypted game didn't match its checksums, so nothing was changed. Your aes_keys.txt may have a wrong key, or this copy of the game is damaged.".localized
            case N3DS_ERR_NO_MEMORY:
                return "Your iPhone ran low on memory. Close other apps, then press Play: Texel continues where it stopped.".localized
            case N3DS_ERR_CANCELLED:
                return "Decryption paused. Press Play to continue where it stopped.".localized
            default:
                return "Texel couldn't read or write this game's files. Make sure there's free space, then press Play: Texel continues where it stopped.".localized
            }
        }

        /// The key names in "The keys file is missing: a, b."
        static func missingKeyNames(in message: String) -> String {
            guard let start = message.range(of: "missing: ")?.upperBound else { return "" }
            var names = message[start...].prefix { $0 != "." }
            if names.hasSuffix(" ") { names = names.dropLast() }
            return String(names)
        }

        /// "… (needs 812 MB free)." from the library's space check.
        static func neededBytes(in message: String) -> Int64? {
            guard let start = message.range(of: "needs ")?.upperBound,
                  let megabytes = Int64(message[start...].prefix(while: \.isNumber)) else { return nil }
            return megabytes << 20
        }
    }

    /// True when Play has to decrypt the game first: still encrypted, or an earlier run stopped part way.
    static func needsDecryption(_ launchFile: URL) -> Bool {
        N3DSContent.isEncrypted(launchFile) || isPartlyDecrypted(launchFile)
    }

    /// True when an earlier in-place run stopped part way (its journal is still next to the file).
    static func isPartlyDecrypted(_ launchFile: URL) -> Bool {
        FileManager.default.fileExists(atPath: launchFile.deletingLastPathComponent()
            .appendingPathComponent(".\(launchFile.lastPathComponent).texel-3ds-decrypt").path)
    }

    /// What a decrypted .cia becomes: the game program next to it.
    static func programFile(for cia: URL) -> URL {
        cia.deletingPathExtension().appendingPathExtension("cxi")
    }

    /// The .cxi a .cia became when the .cia is already gone but the library still names it (Texel closed between the
    /// two steps); nil otherwise.
    static func finishedProgram(for launchFile: URL) -> URL? {
        let fm = FileManager.default
        guard launchFile.pathExtension.lowercased() == "cia", !fm.fileExists(atPath: launchFile.path) else { return nil }
        let program = programFile(for: launchFile)
        return fm.fileExists(atPath: program.path) ? program : nil
    }

    // MARK: Keys file

    /// The names of the keys encrypted games may need that `text` lacks (empty when complete). Throws when the text
    /// names none of the 3DS AES keys.
    static func missingKeys(inKeysText text: String) throws -> [String] {
        var keys: OpaquePointer?
        var error = n3ds_error()
        let bytes = text.utf8CString
        let status = bytes.withUnsafeBufferPointer { n3ds_keys_parse($0.baseAddress, $0.count - 1, &keys, &error) }
        guard status == N3DS_OK, let keys else { throw Failure(status: status, message: error.text) }
        defer { n3ds_keys_free(keys) }
        guard n3ds_keys_count(keys) > 0 else {
            throw Failure(status: N3DS_ERR_KEYS_FILE, message: "The file names none of the 3DS AES keys.")
        }
        var buffer = [CChar](repeating: 0, count: 512)
        guard n3ds_keys_missing(keys, 1, &buffer, buffer.count) > 0 else { return [] }
        return String(cString: buffer).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Decrypting

    /// Decrypts `launchFile`. Blocks until done, so call it off the main thread. `progress` gets 0…1; `shouldCancel` is
    /// polled about every 2 MB. Returns the file to start: the same file, or for a .cia the new .cxi.
    static func run(launchFile: URL, keysFile: URL, seedsFile: URL?,
                    progress: @escaping (Double) -> Void, shouldCancel: @escaping () -> Bool) throws -> URL {
        var keys: OpaquePointer?
        var error = n3ds_error()
        guard n3ds_keys_load_file(keysFile.path, &keys, &error) == N3DS_OK, let keys else {
            throw Failure(status: error.code == N3DS_OK ? N3DS_ERR_KEYS_FILE : error.code, message: error.text)
        }
        defer { n3ds_keys_free(keys) }
        let context = ProgressContext(progress: progress, shouldCancel: shouldCancel)
        let callback: n3ds_progress_fn = { raw, done, total in
            guard let raw else { return 0 }
            let context = Unmanaged<ProgressContext>.fromOpaque(raw).takeUnretainedValue()
            context.progress(total == 0 ? 0 : min(1, Double(done) / Double(total)))
            #if DEBUG
            // Slows a run down for screenshots of the progress card (synthetic games decrypt in a blink).
            if let delay = ProcessInfo.processInfo.environment["TEXEL_3DS_DECRYPT_DELAY_MS"].flatMap(UInt32.init) {
                usleep(delay * 1000)
            }
            #endif
            return context.shouldCancel() ? 1 : 0
        }
        let seeds = seedsFile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil }
        let isCIA = isCIAFile(launchFile)
        let output = isCIA ? programFile(for: launchFile) : launchFile
        let status = withExtendedLifetime(context) {
            let raw = Unmanaged.passUnretained(context).toOpaque()
            if isCIA {
                return n3ds_decrypt_cia(launchFile.path, output.path, N3DS_CIA_OUTPUT_CXI, keys, seeds, callback, raw, &error)
            }
            return n3ds_decrypt_in_place(launchFile.path, keys, seeds, callback, raw, &error)
        }
        guard status == N3DS_OK else { throw Failure(status: status, message: error.text) }
        if isCIA { try? FileManager.default.removeItem(at: launchFile) }
        return output
    }

    /// A .cia by its header (Texel keeps the imported name, which may not say).
    static func isCIAFile(_ url: URL) -> Bool {
        var info = n3ds_file_info()
        var error = n3ds_error()
        return n3ds_inspect(url.path, &info, &error) == N3DS_OK && info.format == N3DS_FORMAT_CIA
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

private extension n3ds_error {
    var text: String {
        withUnsafeBytes(of: message) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

/// One 3DS decryption shown on screen: progress, cancel, and the phone kept awake and alive for a short app switch.
@MainActor @Observable
final class N3DSDecryptionJob: Identifiable {
    enum Phase: Equatable {
        case running, stopping, finished, paused
        case failed(N3DSDecryption.Failure)
    }

    let id = UUID()
    let title: String
    private(set) var launchFile: URL
    private let keysFile: URL
    private let seedsFile: URL?
    private(set) var phase: Phase = .running
    private(set) var progress: Double = 0
    private(set) var resuming = false
    /// Set when the game now starts from another file (a .cia became a .cxi).
    private(set) var replacementFile: URL?
    /// A .cia is converted into a new file, so a stopped run starts again instead of continuing.
    let restartsWhenStopped: Bool

    @ObservationIgnored private let cancelRequested = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var userCancelled = false
    @ObservationIgnored private var working = false
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var wasIdleTimerDisabled = false

    init(title: String, launchFile: URL, keysFile: URL, seedsFile: URL?) {
        self.title = title
        self.launchFile = launchFile
        self.keysFile = keysFile
        self.seedsFile = seedsFile
        restartsWhenStopped = N3DSDecryption.isCIAFile(launchFile)
    }

    /// A job for an encrypted 3DS game when the player's keys are installed; nil otherwise (Play then explains how to
    /// add them).
    static func prepare(launchFile: URL, title: String, keysFile: URL = SystemFile.n3dsKeysFile,
                        seedsFile: URL = SystemFile.n3dsSeedsFile) -> N3DSDecryptionJob? {
        guard N3DSDecryption.needsDecryption(launchFile), FileManager.default.fileExists(atPath: keysFile.path) else { return nil }
        return N3DSDecryptionJob(title: title, launchFile: launchFile, keysFile: keysFile, seedsFile: seedsFile)
    }

    func start() {
        guard !working else { return }
        working = true
        phase = .running
        resuming = N3DSDecryption.isPartlyDecrypted(launchFile)
        userCancelled = false
        cancelRequested.withLock { $0 = false }
        wasIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        // A short app switch keeps going; if iOS wants the time back, stop after the current chunk (the journal resumes).
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "3DS decryption") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cancelRequested.withLock { $0 = true }
                self.endBackgroundTask()
            }
        }
        let (file, keys, seeds, cancel) = (launchFile, keysFile, seedsFile, cancelRequested)
        // Holds the job until the run ends, so the idle timer and background task are always given back.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var last = -1.0
            let outcome = Result {
                try N3DSDecryption.run(launchFile: file, keysFile: keys, seedsFile: seeds, progress: { value in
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

    private func finish(_ outcome: Result<URL, Error>) {
        working = false
        UIApplication.shared.isIdleTimerDisabled = wasIdleTimerDisabled
        endBackgroundTask()
        switch outcome {
        case .success(let file):
            if file != launchFile { replacementFile = file }
            progress = 1
            phase = .finished
        case .failure(let failure as N3DSDecryption.Failure) where failure.isCancelled:
            phase = .paused
        case .failure(let failure as N3DSDecryption.Failure):
            phase = .failed(failure)
        case .failure(let error):
            phase = .failed(N3DSDecryption.Failure(status: N3DS_ERR_IO, message: error.localizedDescription))
        }
        if userCancelled, phase != .finished { phase = .paused }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
