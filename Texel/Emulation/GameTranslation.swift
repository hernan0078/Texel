import SwiftUI
import Translation
import Vision

struct GameTextLine: Identifiable {
    /// The colour behind a block of game text, read from the picture, so the translation sits on the game's own box.
    struct Matte: Equatable, Sendable {
        let red: Double, green: Double, blue: Double

        var color: Color { Color(red: red, green: green, blue: blue) }
        var isLight: Bool { 0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.6 }
    }

    let id: Int
    let text: String
    let frame: CGRect
    /// Recognized lines joined into this block (a wrapped sentence keeps one block, so it is translated whole).
    var lineCount = 1
    var matte: Matte?

    /// Vision uses a bottom-left origin. CALayer.contentsRect uses a top-left crop.
    func displayBounds(in size: CGSize, crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> CGRect {
        guard crop.width > 0, crop.height > 0 else { return .zero }
        return CGRect(x: (frame.minX - crop.minX) * size.width / crop.width,
                      y: (1 - frame.maxY - crop.minY) * size.height / crop.height,
                      width: frame.width * size.width / crop.width, height: frame.height * size.height / crop.height)
    }

    func translated(using cache: [String: String]) -> Self? {
        guard let replacement = cache[text], replacement != text else { return nil }
        return Self(id: id, text: replacement, frame: frame, lineCount: lineCount, matte: matte)
    }
}

extension GameSystem {
    var supportsTextTranslation: Bool {
        switch self {
        case .gb, .gbc, .gba, .nes, .snes, .genesis, .ps1, .nds, .n3ds, .psp, .vita, .dreamcast: true
        default: false
        }
    }
}

/// A second display can reuse the recognized lines without starting another OCR or translation task.
/// Each block is drawn on the colour the game drew behind its text, in a rounded face sized to the original lines, and
/// cross-fades when the game's text changes.
struct TranslatedGamePicture: View {
    let lines: [GameTextLine]
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                ForEach(lines) { line in
                    TranslatedBlock(line: line, rect: line.displayBounds(in: geometry.size, crop: crop), bounds: geometry.size)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.18), value: lines.map(\.text))
        }
        .clipped()
        .allowsHitTesting(false)
    }
}

private struct TranslatedBlock: View {
    let line: GameTextLine
    let rect: CGRect
    var bounds: CGSize = .zero

    var body: some View {
        let lineHeight = rect.height / CGFloat(max(1, line.lineCount))
        let size = max(8, min(lineHeight * 0.92, 44))
        // A little room round the original glyphs, so no stroke of them shows at the edges.
        let pad = min(5, max(2, size * 0.14))
        let box = Self.widened(rect.insetBy(dx: -pad, dy: -pad * 0.6), for: line, size: size, pad: pad, within: bounds)
        let matte = line.matte ?? .init(red: 0.04, green: 0.04, blue: 0.06)
        let ink: Color = matte.isLight ? Color(white: 0.08) : .white
        let shape = RoundedRectangle(cornerRadius: min(8, size * 0.32), style: .continuous)
        Text(verbatim: line.text)
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .tracking(-0.1)
            .lineSpacing(size * 0.06)
            .foregroundStyle(ink)
            .shadow(color: matte.isLight ? .clear : .black.opacity(0.45), radius: 0, x: 0, y: max(0.5, size * 0.05))
            .minimumScaleFactor(0.5)
            .lineLimit(max(2, line.lineCount + 1))
            .multilineTextAlignment(.leading)
            .padding(.horizontal, pad).padding(.vertical, pad * 0.4)
            .frame(width: max(1, box.width), height: max(1, box.height), alignment: .leading)
            .background(shape.fill(matte.color))
            .position(x: box.midX, y: box.midY)
    }

    /// A one-line label ("はじめから") is often much narrower than its translation ("From the beginning"). Rather than
    /// shrink or wrap the translation, the box grows sideways around its centre, as far as the picture allows.
    static func widened(_ box: CGRect, for line: GameTextLine, size: CGFloat, pad: CGFloat, within bounds: CGSize) -> CGRect {
        guard line.lineCount == 1, bounds.width > 0 else { return box }
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        let rounded = font.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? font
        let needed = (line.text as NSString).size(withAttributes: [.font: rounded]).width + pad * 2 + 2
        guard needed > box.width else { return box }
        let width = min(needed, bounds.width)
        let x = min(max(0, box.midX - width / 2), bounds.width - width)
        return CGRect(x: x, y: box.minY, width: width, height: box.height)
    }
}

/// Coordinates belong to the current frame. Only source strings and translations go to disk.
actor GameTranslationCache {
    struct Key {
        let game: UUID
        let source: String
        let target: String
    }
    struct Entry: Codable, Equatable {
        let original: String
        let translation: String
    }

    static let shared = GameTranslationCache(root: URL.cachesDirectory.appendingPathComponent("GameTranslations"))
    private let root: URL
    private static let capacity = 512

    init(root: URL) { self.root = root }

    private func file(for key: Key) -> URL {
        let pair = Data((key.source + "\u{0}" + key.target).utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
        return root.appendingPathComponent(key.game.uuidString).appendingPathComponent(pair + ".json")
    }

    func load(_ key: Key) -> [Entry] {
        guard let data = try? Data(contentsOf: file(for: key)),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return Array(entries.suffix(Self.capacity))
    }

    static func merging(_ additions: [Entry], into existing: [Entry]) -> [Entry] {
        let replaced = Set(additions.map(\.original))
        return Array((existing.filter { !replaced.contains($0.original) } + additions).suffix(capacity))
    }

    func remember(_ additions: [Entry], for key: Key) {
        guard !additions.isEmpty else { return }
        let file = file(for: key), entries = Self.merging(additions, into: load(key))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
        } catch { /* A cache write failure does not interrupt this game's translations. */ }
    }
}

@MainActor
final class GameTranslationDialogue {
    private(set) var visible: [GameTextLine] = []
    private var entries: [GameTranslationCache.Entry] = []
    private var bySource: [String: String] = [:]
    let changes: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation

    init() {
        let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changes = stream.stream
        signal = stream.continuation
    }

    var missing: [String] {
        var seen = Set<String>()
        return visible.map(\.text).filter { bySource[$0] == nil && seen.insert($0).inserted }
    }

    var translated: [GameTextLine] { visible.compactMap { $0.translated(using: bySource) } }

    func observe(_ lines: [GameTextLine]) {
        visible = lines
        if !missing.isEmpty { signal.yield(()) }
    }

    func accept(_ additions: [GameTranslationCache.Entry]) {
        entries = GameTranslationCache.merging(additions, into: entries)
        bySource = Dictionary(entries.map { ($0.original, $0.translation) }, uniquingKeysWith: { _, new in new })
    }
}

struct GameTranslation: View {
    let session: EmulatorSession
    let gameID: UUID
    let source: String
    let target: String
    @State private var dialogue = GameTranslationDialogue()
    @State private var problem: String?
    @State private var needsTranslation = false

    private var key: GameTranslationCache.Key { .init(game: gameID, source: source, target: target) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if needsTranslation, let problem {
                Label(problem.localized, systemImage: "character.bubble")
                    .font(.system(.caption, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.ultraThinMaterial.opacity(0.9), in: Capsule())
                    .background(Color.black.opacity(0.35), in: Capsule())
                    .padding(.top, 8)
            }
        }
        .allowsHitTesting(false)
        .onDisappear {
            dialogue.observe([])
            session.translatedLines = []
        }
        .task(id: session.translationScreens) {
            dialogue.observe([])
            session.translatedLines = []
            let saved = await GameTranslationCache.shared.load(key)
            guard !Task.isCancelled else { return }
            dialogue.accept(saved)
            do {
                while !Task.isCancelled {
                    var lines: [GameTextLine] = []
                    if session.phase == .running, let capture = try await session.translationCapture() {
                        lines = try await GameTextRecognition.recognize(capture.image, language: source, screens: capture.screens)
                    }
                    try Task.checkCancellation()
                    dialogue.observe(lines)
                    needsTranslation = !dialogue.missing.isEmpty
                    session.translatedLines = dialogue.translated
                    try await Task.sleep(for: .milliseconds(950))
                }
            } catch {
                if !Task.isCancelled {
                    dialogue.observe([])
                    session.translatedLines = []
                    needsTranslation = true
                    problem = error.localizedDescription
                }
            }
        }
        .translationTask(source: Locale.Language(identifier: source), target: Locale.Language(identifier: target)) { translator in
            var prepared = false
            do {
                for await _ in dialogue.changes {
                    try Task.checkCancellation()
                    guard !dialogue.missing.isEmpty else { continue }
                    if !prepared {
                        let supported = await LanguageAvailability().status(from: Locale.Language(identifier: source),
                                                                           to: Locale.Language(identifier: target))
                        try Task.checkCancellation()
                        guard supported != .unsupported else {
                            problem = "Translation is unavailable for this language pair."
                            return
                        }
                        try await translator.prepareTranslation()
                        try Task.checkCancellation()
                        prepared = true
                    }
                    // Frame recognition continues while the language pack or a translation is pending.
                    let requests = dialogue.missing.map { TranslationSession.Request(sourceText: $0, clientIdentifier: $0) }
                    guard !requests.isEmpty else { continue }
                    let results = try await translator.translations(from: requests)
                    try Task.checkCancellation()
                    let additions = results.compactMap { response -> GameTranslationCache.Entry? in
                        guard let original = response.clientIdentifier, !response.targetText.isEmpty else { return nil }
                        return .init(original: original, translation: response.targetText)
                    }
                    dialogue.accept(additions)
                    session.translatedLines = dialogue.translated
                    needsTranslation = !dialogue.missing.isEmpty
                    await GameTranslationCache.shared.remember(additions, for: key)
                }
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }
}

/// Screen rectangles in the composed game picture, before any user-selected display stretching.
enum GameTextScreens: Equatable {
    case single
    case ds
    case threeDS(DualScreenLayout?)
    case panels([CGRect])

    func crops(for image: CGImage) -> [CGRect] {
        switch self {
        case .single:
            return [CGRect(x: 0, y: 0, width: 1, height: 1)]
        case .panels(let rectangles):
            return rectangles
        case .ds:
            return [0, 1].map { DualScreenLayout.dsSourceCrop($0, sideBySide: image.width > image.height) }
        case .threeDS(let wideLayout):
            let layout = wideLayout ?? .largeRight
            let landscape = wideLayout != nil
            let native = CGSize(width: layout.aspect(system: .n3ds, landscape: landscape), height: 1)
            let normalize = CGAffineTransform(scaleX: 1 / native.width, y: 1)
            return layout.threeDSScreens(in: native, landscape: landscape).map { $0.applying(normalize) }
        }
    }
}

enum GameTextRecognition {
    static func recognize(_ image: CGImage, language: String, screens: GameTextScreens = .single) async throws -> [GameTextLine] {
        let recognition = Task.detached(priority: .utility) { () throws -> [GameTextLine] in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            let supported = try request.supportedRecognitionLanguages()
            let matched = supported.first { $0.caseInsensitiveCompare(language) == .orderedSame }
                ?? supported.first { $0.lowercased().hasPrefix(language.lowercased() + "-") }
            guard let matched else { throw RecognitionError.languageUnavailable }
            request.recognitionLanguages = [matched]
            request.usesLanguageCorrection = false
            // Each panel can contain unrelated dialogue at the same height.
            let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
            var lines: [GameTextLine] = []
            for crop in screens.crops(for: image) {
                try Task.checkCancellation()
                let pixels = crop.applying(CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
                guard let panel = crop == whole ? image : image.cropping(to: pixels) else { continue }
                try VNImageRequestHandler(cgImage: enlargedForRecognition(panel)).perform([request])
                try Task.checkCancellation()
                var found: [GameTextLine] = []
                for observation in (request.results ?? []).prefix(24) {
                    guard let text = observation.topCandidates(1).first,
                          text.confidence >= GameTextFilter.minimumConfidence(language: language),
                          !text.string.isEmpty else { continue }
                    let box = observation.boundingBox
                    let frame = CGRect(x: crop.minX + box.minX * crop.width,
                                       y: 1 - crop.maxY + box.minY * crop.height,
                                       width: box.width * crop.width, height: box.height * crop.height)
                    found.append(GameTextLine(id: 0, text: text.string, frame: frame))
                }
                for block in GameTextBlocks.group(GameTextFilter.keep(found, language: language), language: language) {
                    lines.append(GameTextLine(id: lines.count, text: block.text, frame: block.frame, lineCount: block.lineCount,
                                              matte: GameTextBlocks.matte(behind: block.frame, in: image)))
                }
            }
            return lines
        }
        return try await withTaskCancellationHandler { try await recognition.value } onCancel: { recognition.cancel() }
    }

    private enum RecognitionError: LocalizedError {
        case languageUnavailable
        var errorDescription: String? { "Text recognition is unavailable for the selected game language." }
    }

    /// Scale small game glyphs without blurring their edges. Normalized Vision coordinates stay unchanged.
    private static func enlargedForRecognition(_ image: CGImage) -> CGImage {
        let scale = min(4, 960 / max(image.width, image.height))
        guard scale > 1 else { return image }
        let width = image.width * scale, height = image.height * scale
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}

/// Which recognized lines are worth translating.
///
/// For Japanese, Chinese and Korean, Vision reports only a few confidence levels (0.3, 0.5, 1.0), and real game text
/// often comes back at 0.3 or 0.5: a dialogue box or a dimmed menu item. So those languages take every level and judge
/// the text instead: a line needs at least two characters of the language (kana, kanji, hangul), which drops symbols,
/// "???" placeholders and stray Latin letters. A screen of single characters is a keyboard: there only real sentences
/// are kept, not the keys.
enum GameTextFilter {
    static func usesCharacterScript(_ language: String) -> Bool {
        ["ja", "zh", "ko"].contains { language.lowercased().hasPrefix($0) }
    }

    static func minimumConfidence(language: String) -> Float {
        usesCharacterScript(language) ? 0.3 : 0.55
    }

    /// Kana, kanji and hangul (not punctuation or full-width symbols).
    static func scriptCharacters(in text: String) -> Int {
        text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x3041...0x3096, 0x30A1...0x30FA, 0x30FC, 0x31F0...0x31FF, 0xFF66...0xFF9D: true  // kana, ー
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF: true                          // kanji / hanzi
            case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3131...0x318E: true                          // hangul
            default: false
            }
        }.count
    }

    static func keep(_ lines: [GameTextLine], language: String) -> [GameTextLine] {
        guard usesCharacterScript(language) else { return lines }
        let keyboard = lines.filter { scriptCharacters(in: $0.text) <= 1 }.count >= 10
        return lines.filter { line in
            let script = scriptCharacters(in: line.text)
            guard script >= 2 else { return false }
            guard keyboard else { return true }
            let visible = line.text.filter { !$0.isWhitespace }.count
            return script >= 5 && Double(script) >= 0.7 * Double(visible)
        }
    }
}

/// Joins the lines of one wrapped sentence into a block, so it is translated whole, and reads the colour behind it.
enum GameTextBlocks {
    /// Conservative on purpose: a menu's items stay separate. A line continues the one above when it sits right under
    /// it, starts at the same left edge with the same letter height, and starts mid-sentence (lowercase). Languages
    /// without capitals continue a line that is long enough to have wrapped.
    static func group(_ lines: [GameTextLine], language: String) -> [GameTextLine] {
        let unspaced = ["ja", "zh"].contains { language.lowercased().hasPrefix($0) }
        // Vision frames have a bottom-left origin: the top line has the largest maxY.
        var blocks: [[GameTextLine]] = []
        for line in lines.sorted(by: { $0.frame.maxY > $1.frame.maxY }) {
            if let index = blocks.lastIndex(where: { continues($0, with: line, unspaced: unspaced) }) {
                blocks[index].append(line)
            } else {
                blocks.append([line])
            }
        }
        return blocks.map { parts in
            guard parts.count > 1 else { return parts[0] }
            var text = parts[0].text
            for part in parts.dropFirst() {
                if unspaced { text += part.text }
                else if text.hasSuffix("-") { text = String(text.dropLast()) + part.text }
                else { text += " " + part.text }
            }
            let frame = parts.dropFirst().reduce(parts[0].frame) { $0.union($1.frame) }
            return GameTextLine(id: 0, text: text, frame: frame, lineCount: parts.count)
        }
    }

    private static func continues(_ block: [GameTextLine], with line: GameTextLine, unspaced: Bool) -> Bool {
        let above = block[block.count - 1]
        let height = above.frame.height
        guard height > 0, (0.7...1.4).contains(line.frame.height / height) else { return false }
        let gap = above.frame.minY - line.frame.maxY
        guard gap > -0.3 * height, gap < 0.9 * height, abs(above.frame.minX - line.frame.minX) < 0.035 else { return false }
        if unspaced {
            // Games break these lines by hand, often after a short phrase, so a line may be longer than the one just
            // above it; it must not be wider than the block's widest line (or it is the next menu item).
            let widest = block.map(\.frame.width).max() ?? above.frame.width
            return block[0].text.count >= 8 && line.frame.width <= widest * 1.05
        }
        guard let first = line.text.first(where: \.isLetter), first.isLowercase else { return false }
        return above.text.split(separator: " ").count >= 2
    }

    /// The colour of the box the text is drawn on: the median of a thin ring just outside the letters.
    static func matte(behind frame: CGRect, in image: CGImage) -> GameTextLine.Matte? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let glyphs = CGRect(x: frame.minX * width, y: (1 - frame.maxY) * height, width: frame.width * width, height: frame.height * height)
        let margin = max(2, glyphs.height * 0.3)
        let ring = glyphs.insetBy(dx: -margin, dy: -margin).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !ring.isEmpty, let region = image.cropping(to: ring) else { return nil }
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .low
        context.draw(region, in: CGRect(x: 0, y: 0, width: side, height: side))
        var edge: [(Double, Double, Double)] = []
        for y in 0..<side {
            for x in 0..<side where x == 0 || y == 0 || x == side - 1 || y == side - 1 {
                let i = (y * side + x) * 4
                edge.append((Double(pixels[i]) / 255, Double(pixels[i + 1]) / 255, Double(pixels[i + 2]) / 255))
            }
        }
        let sorted = edge.sorted { 0.2126 * $0.0 + 0.7152 * $0.1 + 0.0722 * $0.2 < 0.2126 * $1.0 + 0.7152 * $1.1 + 0.0722 * $1.2 }
        let median = sorted[sorted.count / 2]
        return .init(red: median.0, green: median.1, blue: median.2)
    }
}
