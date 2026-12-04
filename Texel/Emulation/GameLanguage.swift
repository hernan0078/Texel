import Foundation

/// The language a game is told to use, on the consoles whose core can tell the game which language the console is set
/// to. Games that include that language use it; others pick their own (usually by region).
///
/// A game with no choice of its own follows the default chosen in Settings; with no default there, it follows the
/// iPhone's preferred languages ("Automatic"), mapped to the closest language the console offers.
enum GameLanguage: String, Codable, CaseIterable, Identifiable {
    case english, britishEnglish, japanese, french, canadianFrench, german, italian, spanish, latinAmericanSpanish
    case dutch, portuguese, brazilianPortuguese, russian, korean, simplifiedChinese, traditionalChinese

    var id: Self { self }

    /// Where Settings keeps the default for every game. Missing or empty means Automatic.
    static let preferenceKey = "gameLanguage"

    static func global(_ defaults: UserDefaults = .standard) -> Self? {
        defaults.string(forKey: preferenceKey).flatMap(Self.init)
    }

    // MARK: Per-console mapping

    /// How a console's core receives the language.
    enum Setting: Equatable {
        /// A libretro core's option, set with the game's other core options before it loads.
        case coreOption(String, core: LibretroCore.Kind)
        /// An environment variable the engine reads once when the game starts.
        case environment(String)
        /// Cemu's `console_language` setting, set through the Wii U core before each boot (`CemuCore.setConsoleLanguage`).
        case cemuConfig
    }

    /// One console's language setting and the value for each language it offers, in the order the list shows them.
    struct Console {
        let setting: Setting
        let values: [(GameLanguage, String)]

        var languages: [GameLanguage] { values.map(\.0) }
        func value(for language: GameLanguage) -> String? { values.first { $0.0 == language }?.1 }
    }

    /// The whole mapping, one entry per console whose core takes a language. Consoles left out have no such setting:
    /// NES, Super NES, Genesis, Game Boy (Color/Advance), Nintendo 64 and PlayStation have no system language; the
    /// PS2 cores (ARMSX2, Play!) keep it in the BIOS's own settings and offer no core option for it.
    static func console(_ system: GameSystem) -> Console? {
        switch system {
        // DS (melonDS): the firmware language, used because Texel turns off `melonds_use_fw_settings`.
        case .nds:
            Console(setting: .coreOption("melonds_language", core: .melonds), values: [
                (.english, "English"), (.japanese, "Japanese"), (.french, "French"), (.german, "German"),
                (.italian, "Italian"), (.spanish, "Spanish"),
            ])
        // GameCube (Dolphin): the IPL language. `dolphin_language` holds DiscIO::Language; the core converts it to the
        // GameCube's own numbering, which has no Japanese, Korean or Chinese. NTSC games mostly ignore it.
        case .gamecube:
            Console(setting: .coreOption("dolphin_language", core: .dolphin), values: [
                (.english, "1"), (.german, "2"), (.french, "3"), (.spanish, "4"), (.italian, "5"), (.dutch, "6"),
            ])
        // Wii (Dolphin): the SYSCONF language. Chinese (7, 8) is left out: no retail Wii offers it.
        case .wii:
            Console(setting: .coreOption("dolphin_language", core: .dolphin), values: [
                (.english, "1"), (.japanese, "0"), (.german, "2"), (.french, "3"), (.spanish, "4"), (.italian, "5"),
                (.dutch, "6"), (.korean, "9"),
            ])
        // 3DS (Azahar): the system language. The core moves it to one the game's region allows when it doesn't fit.
        case .n3ds:
            Console(setting: .coreOption("citra_language_value", core: .azahar), values: [
                (.english, "English"), (.japanese, "Japanese"), (.french, "French"), (.spanish, "Spanish"),
                (.german, "German"), (.italian, "Italian"), (.dutch, "Dutch"), (.portuguese, "Portuguese"),
                (.russian, "Russian"), (.korean, "Korean"), (.simplifiedChinese, "Simplified Chinese"),
                (.traditionalChinese, "Traditional Chinese"),
            ])
        // PSP (PPSSPP): the system language. Its own "Automatic" asks the frontend, which Texel answers here instead.
        case .psp:
            Console(setting: .coreOption("ppsspp_language", core: .ppsspp), values: [
                (.english, "English"), (.japanese, "Japanese"), (.french, "French"), (.spanish, "Spanish"),
                (.german, "German"), (.italian, "Italian"), (.dutch, "Dutch"), (.portuguese, "Portuguese"),
                (.russian, "Russian"), (.korean, "Korean"), (.simplifiedChinese, "Chinese Simplified"),
                (.traditionalChinese, "Chinese Traditional"),
            ])
        // Dreamcast (Flycast): the BIOS language, which multi-language games follow.
        case .dreamcast:
            Console(setting: .coreOption("reicast_language", core: .flycast), values: [
                (.english, "English"), (.japanese, "Japanese"), (.german, "German"), (.french, "French"),
                (.spanish, "Spanish"), (.italian, "Italian"),
            ])
        // Vita (Texel's engine): SCE_SYSTEM_PARAM_LANG, answered through sceAppUtilSystemParamGetInt.
        case .vita:
            Console(setting: .environment("TEXEL_VITA_LANGUAGE"), values: [
                (.english, "1"), (.britishEnglish, "18"), (.japanese, "0"), (.french, "2"), (.spanish, "3"),
                (.german, "4"), (.italian, "5"), (.dutch, "6"), (.portuguese, "7"), (.brazilianPortuguese, "17"),
                (.russian, "8"), (.korean, "9"), (.simplifiedChinese, "11"), (.traditionalChinese, "10"),
            ])
        // Wii U (Cemu): a CafeConsoleLanguage number.
        case .wiiu:
            Console(setting: .cemuConfig, values: [
                (.english, "1"), (.japanese, "0"), (.french, "2"), (.german, "3"), (.italian, "4"), (.spanish, "5"),
                (.dutch, "8"), (.portuguese, "9"), (.russian, "10"), (.korean, "7"), (.simplifiedChinese, "6"),
                (.traditionalChinese, "11"),
            ])
        // Switch (Ryujinx engine): a SystemLanguage name. "Chinese" and "Taiwanese" are older names for the two Chinese.
        case .nintendoSwitch:
            Console(setting: .environment("TEXEL_SWITCH_LANGUAGE"), values: [
                (.english, "AmericanEnglish"), (.britishEnglish, "BritishEnglish"), (.japanese, "Japanese"),
                (.french, "French"), (.canadianFrench, "CanadianFrench"), (.german, "German"), (.italian, "Italian"),
                (.spanish, "Spanish"), (.latinAmericanSpanish, "LatinAmericanSpanish"), (.dutch, "Dutch"),
                (.portuguese, "Portuguese"), (.brazilianPortuguese, "BrazilianPortuguese"), (.russian, "Russian"),
                (.korean, "Korean"), (.simplifiedChinese, "SimplifiedChinese"), (.traditionalChinese, "TraditionalChinese"),
            ])
        default:
            nil
        }
    }

    /// The languages a Switch game includes, which the engine writes from the game's own data (its NACP) to
    /// games/<title ID>/languages.json the first time the game starts. Nil before that, or if the file is unreadable:
    /// then every language is offered.
    static func switchGameLanguages(titleID: UInt64, dataDirectory: URL = SwitchCore.dataDirectory) -> [GameLanguage]? {
        let url = dataDirectory.appending(path: String(format: "games/%016llx/languages.json", titleID))
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let names = object["languages"] as? [String], let console = console(.nintendoSwitch) else { return nil }
        // Ryujinx's older names for the two Chinese.
        let aliases = ["Chinese": "SimplifiedChinese", "Taiwanese": "TraditionalChinese"]
        let wanted = Set(names.map { aliases[$0] ?? $0 })
        let languages = console.values.filter { wanted.contains($0.1) }.map(\.0)
        return languages.isEmpty ? nil : languages
    }

    static func supports(_ system: GameSystem) -> Bool {
        if system == .nintendoSwitch && !SwitchCore.engineReadsTexelSettings { return false }
        return console(system) != nil
    }

    // MARK: Choosing a language

    /// The closest languages to this one, best first, for a console that lacks the exact variant.
    var fallbacks: [GameLanguage] {
        switch self {
        case .english: [.english, .britishEnglish]
        case .britishEnglish: [.britishEnglish, .english]
        case .french: [.french, .canadianFrench]
        case .canadianFrench: [.canadianFrench, .french]
        case .spanish: [.spanish, .latinAmericanSpanish]
        case .latinAmericanSpanish: [.latinAmericanSpanish, .spanish]
        case .portuguese: [.portuguese, .brazilianPortuguese]
        case .brazilianPortuguese: [.brazilianPortuguese, .portuguese]
        case .simplifiedChinese: [.simplifiedChinese, .traditionalChinese]
        case .traditionalChinese: [.traditionalChinese, .simplifiedChinese]
        default: [self]
        }
    }

    /// The language a locale identifier ("es-MX", "pt-BR", "zh-Hant-HK") names, or nil for one no console offers.
    static func matching(locale identifier: String) -> GameLanguage? {
        let language = Locale.Language(identifier: identifier)
        let region = language.region?.identifier
        switch language.languageCode?.identifier {
        case "en": return ["GB", "IE", "AU", "NZ", "IN", "ZA"].contains(region ?? "") ? .britishEnglish : .english
        case "es": return region == nil || region == "ES" ? .spanish : .latinAmericanSpanish
        case "pt": return region == "PT" ? .portuguese : .brazilianPortuguese
        case "fr": return region == "CA" ? .canadianFrench : .french
        case "zh":
            let traditional = language.script?.identifier == "Hant" || ["TW", "HK", "MO"].contains(region ?? "")
            return traditional ? .traditionalChinese : .simplifiedChinese
        case "ja": return .japanese
        case "de": return .german
        case "it": return .italian
        case "nl": return .dutch
        case "ru": return .russian
        case "ko": return .korean
        default: return nil
        }
    }

    /// The language this one becomes on a console: itself, else its closest variant there.
    func closest(in console: Console) -> GameLanguage? {
        fallbacks.first { console.value(for: $0) != nil }
    }

    /// Automatic: the first of the iPhone's preferred languages the console offers (or a close variant of), else English.
    static func automatic(for system: GameSystem, preferred: [String] = Locale.preferredLanguages) -> GameLanguage? {
        guard let console = console(system) else { return nil }
        for identifier in preferred {
            if let match = matching(locale: identifier)?.closest(in: console) { return match }
        }
        return GameLanguage.english.closest(in: console) ?? console.languages.first
    }

    /// Settings' default language for every game, without the console: Automatic follows the first preferred language.
    static func automatic(preferred: [String] = Locale.preferredLanguages) -> GameLanguage {
        preferred.lazy.compactMap(matching(locale:)).first ?? .english
    }

    /// The language a game starts in: its own choice, else the Settings default, else Automatic. Nil on a console
    /// that takes no language.
    static func resolve(_ chosen: GameLanguage?, for system: GameSystem, global: GameLanguage? = global(),
                        preferred: [String] = Locale.preferredLanguages) -> GameLanguage? {
        guard let console = console(system) else { return nil }
        if let chosen, console.value(for: chosen) != nil { return chosen }
        if let global, let match = global.closest(in: console) { return match }
        return automatic(for: system, preferred: preferred)
    }

    /// The libretro core options that set the language: empty for consoles that take it some other way, or not at all,
    /// and for any core other than the one the option belongs to.
    static func coreOptions(for system: GameSystem, kind: LibretroCore.Kind, language: GameLanguage?) -> [String: String] {
        guard let console = console(system), case .coreOption(let key, let core) = console.setting, core == kind,
              let language, let value = console.value(for: language) else { return [:] }
        return [key: value]
    }

    /// The environment variable and value that set the language, for the engines that read one.
    static func environment(for system: GameSystem, language: GameLanguage?) -> (name: String, value: String)? {
        guard let console = console(system), case .environment(let name) = console.setting,
              let language, let value = console.value(for: language) else { return nil }
        return (name, value)
    }

    // MARK: Names

    /// Each language in its own name, as language lists usually show them. A regional variant is named only on a
    /// console that offers both variants (the Switch's two Spanish, say); elsewhere it is plain "Español".
    func title(among languages: [GameLanguage]) -> String {
        let both = Set(fallbacks).isSubset(of: languages) && fallbacks.count > 1
        switch self {
        case .english: return both ? "English (US)" : "English"
        case .britishEnglish: return both ? "English (UK)" : "English"
        case .japanese: return "日本語"
        case .french: return both ? "Français (France)" : "Français"
        case .canadianFrench: return both ? "Français (Canada)" : "Français"
        case .german: return "Deutsch"
        case .italian: return "Italiano"
        case .spanish: return both ? "Español (España)" : "Español"
        case .latinAmericanSpanish: return both ? "Español (Latinoamérica)" : "Español"
        case .dutch: return "Nederlands"
        case .portuguese: return both ? "Português (Portugal)" : "Português"
        case .brazilianPortuguese: return both ? "Português (Brasil)" : "Português"
        case .russian: return "Русский"
        case .korean: return "한국어"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        }
    }

    /// The name in Settings' list, which names every variant.
    var title: String { title(among: GameLanguage.allCases) }
}
