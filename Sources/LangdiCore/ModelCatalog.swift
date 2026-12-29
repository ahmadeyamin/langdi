import Foundation

public struct ModelPack: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let languages: [String]
    public let languageLabels: [String: String]
    public let compressedBytes: Int64
    public let priority: Int // Higher wins when multiple packs support the same language.

    public var filename: String { "\(id).tzf" }
    public var compressedFilename: String { "\(id).tzf.gz" }

    public var downloadURL: URL {
        URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/\(compressedFilename)")!
    }

    public var formattedDownloadSize: String {
        let mib = Double(compressedBytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mib)
    }

    public func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return true }
        if id.lowercased().contains(q) || displayName.lowercased().contains(q) {
            return true
        }
        return languages.contains { code in
            code.lowercased().contains(q) || (languageLabels[code]?.lowercased().contains(q) ?? false)
        }
    }
}

public enum ModelCatalog {
    public static let helperBaseURL = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/")!

    public static let packs: [ModelPack] = [
        ModelPack(
            id: "en-ru-uk",
            displayName: "English · Russian · Ukrainian",
            languages: ["en", "ru", "uk"],
            languageLabels: ["en": "English", "ru": "Русский", "uk": "Українська"],
            compressedBytes: 33_400_935,
            priority: 100
        ),
        ModelPack(
            id: "bn",
            displayName: "Bengali (বাংলা)",
            languages: ["bn"],
            languageLabels: ["bn": "বাংলা"],
            compressedBytes: 35_834_382,
            priority: 100
        ),
        ModelPack(
            id: "hi-mr-ur",
            displayName: "Hindi · Marathi · Urdu",
            languages: ["hi", "mr", "ur"],
            languageLabels: ["hi": "हिन्दी", "mr": "मराठी", "ur": "اردو"],
            compressedBytes: 31_845_582,
            priority: 90
        ),
        ModelPack(
            id: "ar",
            displayName: "Arabic (العربية)",
            languages: ["ar"],
            languageLabels: ["ar": "العربية"],
            compressedBytes: 31_288_180,
            priority: 90
        ),
        ModelPack(
            id: "en-es-it-pt",
            displayName: "Spanish · Portuguese · Italian · English",
            languages: ["es", "pt", "it", "en"],
            languageLabels: ["es": "Español", "pt": "Português", "it": "Italiano", "en": "English"],
            compressedBytes: 32_201_841,
            priority: 85
        ),
        ModelPack(
            id: "fr-de",
            displayName: "French · German",
            languages: ["fr", "de"],
            languageLabels: ["fr": "Français", "de": "Deutsch"],
            compressedBytes: 32_274_593,
            priority: 90
        ),
        ModelPack(
            id: "zh",
            displayName: "Chinese (中文)",
            languages: ["zh"],
            languageLabels: ["zh": "中文"],
            compressedBytes: 37_248_428,
            priority: 90
        ),
        ModelPack(
            id: "yue",
            displayName: "Cantonese (粵語)",
            languages: ["yue"],
            languageLabels: ["yue": "粵語"],
            compressedBytes: 39_728_127,
            priority: 90
        ),
        ModelPack(
            id: "ja",
            displayName: "Japanese (日本語)",
            languages: ["ja"],
            languageLabels: ["ja": "日本語"],
            compressedBytes: 38_764_152,
            priority: 90
        ),
        ModelPack(
            id: "ko",
            displayName: "Korean (한국어)",
            languages: ["ko"],
            languageLabels: ["ko": "한국어"],
            compressedBytes: 37_771_646,
            priority: 90
        ),
        ModelPack(
            id: "id-ms",
            displayName: "Indonesian · Malay",
            languages: ["id", "ms"],
            languageLabels: ["id": "Bahasa Indonesia", "ms": "Bahasa Melayu"],
            compressedBytes: 31_307_736,
            priority: 90
        ),
        ModelPack(
            id: "tr-az",
            displayName: "Turkish · Azerbaijani",
            languages: ["tr", "az"],
            languageLabels: ["tr": "Türkçe", "az": "Azərbaycan"],
            compressedBytes: 31_313_496,
            priority: 90
        ),
        ModelPack(
            id: "fa",
            displayName: "Persian (فارسی)",
            languages: ["fa"],
            languageLabels: ["fa": "فارسی"],
            compressedBytes: 35_815_690,
            priority: 95
        ),
        ModelPack(
            id: "en-fa",
            displayName: "Persian · English",
            languages: ["fa", "en"],
            languageLabels: ["fa": "فارسی", "en": "English"],
            compressedBytes: 30_111_631,
            priority: 60
        ),
        ModelPack(
            id: "ta-te-kn-ml",
            displayName: "Tamil · Telugu · Kannada · Malayalam",
            languages: ["ta", "te", "kn", "ml"],
            languageLabels: ["ta": "தமிழ்", "te": "తెలుగు", "kn": "ಕನ್ನಡ", "ml": "മലയാളം"],
            compressedBytes: 38_749_394,
            priority: 90
        ),
        ModelPack(
            id: "gu-bn-pa-si-or-as",
            displayName: "Gujarati · Punjabi · Sinhala · Odia · Assamese · Bengali",
            languages: ["gu", "pa", "si", "or", "as", "bn"],
            languageLabels: ["gu": "ગુજરાતી", "pa": "ਪੰਜਾਬੀ", "si": "සිංහල", "or": "ଓଡ଼ିଆ", "as": "অসমীয়া", "bn": "বাংলা"],
            compressedBytes: 38_290_793,
            priority: 70
        ),
        ModelPack(
            id: "vi",
            displayName: "Vietnamese (Tiếng Việt)",
            languages: ["vi"],
            languageLabels: ["vi": "Tiếng Việt"],
            compressedBytes: 36_794_068,
            priority: 90
        ),
        ModelPack(
            id: "th-lo",
            displayName: "Thai · Lao",
            languages: ["th", "lo"],
            languageLabels: ["th": "ไทย", "lo": "ລາວ"],
            compressedBytes: 36_804_870,
            priority: 90
        ),
        ModelPack(
            id: "en-km",
            displayName: "Khmer · English",
            languages: ["km", "en"],
            languageLabels: ["km": "ភាសាខ្មែរ", "en": "English"],
            compressedBytes: 30_127_841,
            priority: 80
        ),
        ModelPack(
            id: "my",
            displayName: "Burmese (မြန်မာ)",
            languages: ["my"],
            languageLabels: ["my": "မြန်မာ"],
            compressedBytes: 35_838_550,
            priority: 90
        ),
        ModelPack(
            id: "pl-cs-sk",
            displayName: "Polish · Czech · Slovak",
            languages: ["pl", "cs", "sk"],
            languageLabels: ["pl": "Polski", "cs": "Čeština", "sk": "Slovenčina"],
            compressedBytes: 31_813_763,
            priority: 90
        ),
        ModelPack(
            id: "nl-sv-no-da-is-af",
            displayName: "Dutch · Swedish · Norwegian · Danish · Icelandic · Afrikaans",
            languages: ["nl", "sv", "nb", "nn", "da", "is", "af"],
            languageLabels: ["nl": "Nederlands", "sv": "Svenska", "nb": "Norsk Bokmål", "nn": "Norsk Nynorsk", "da": "Dansk", "is": "Íslenska", "af": "Afrikaans"],
            compressedBytes: 38_278_216,
            priority: 90
        ),
        ModelPack(
            id: "hu-fi-et",
            displayName: "Hungarian · Finnish · Estonian",
            languages: ["hu", "fi", "et"],
            languageLabels: ["hu": "Magyar", "fi": "Suomi", "et": "Eesti"],
            compressedBytes: 37_774_766,
            priority: 90
        ),
        ModelPack(
            id: "bg-sr-hr-bs-sl-mk",
            displayName: "Bulgarian · Serbian · Croatian · Bosnian · Slovenian · Macedonian",
            languages: ["bg", "sr", "hr", "bs", "sl", "mk"],
            languageLabels: ["bg": "Български", "sr": "Српски", "hr": "Hrvatski", "bs": "Bosanski", "sl": "Slovenščina", "mk": "Македонски"],
            compressedBytes: 36_792_910,
            priority: 90
        ),
        ModelPack(
            id: "ro-sq",
            displayName: "Romanian · Albanian",
            languages: ["ro", "sq"],
            languageLabels: ["ro": "Română", "sq": "Shqip"],
            compressedBytes: 36_809_390,
            priority: 90
        ),
        ModelPack(
            id: "el",
            displayName: "Greek (Ελληνικά)",
            languages: ["el"],
            languageLabels: ["el": "Ελληνικά"],
            compressedBytes: 35_845_004,
            priority: 90
        ),
        ModelPack(
            id: "he",
            displayName: "Hebrew (עברית)",
            languages: ["he"],
            languageLabels: ["he": "עברית"],
            compressedBytes: 37_799_563,
            priority: 90
        ),
        ModelPack(
            id: "am",
            displayName: "Amharic (አማርኛ)",
            languages: ["am"],
            languageLabels: ["am": "አማርኛ"],
            compressedBytes: 36_730_123,
            priority: 90
        ),
        ModelPack(
            id: "be",
            displayName: "Belarusian (Беларуская)",
            languages: ["be"],
            languageLabels: ["be": "Беларуская"],
            compressedBytes: 36_771_925,
            priority: 90
        ),
        ModelPack(
            id: "lt-lv",
            displayName: "Lithuanian · Latvian",
            languages: ["lt", "lv"],
            languageLabels: ["lt": "Lietuvių", "lv": "Latviešu"],
            compressedBytes: 36_807_639,
            priority: 90
        ),
        ModelPack(
            id: "ka-hy",
            displayName: "Georgian · Armenian",
            languages: ["ka", "hy"],
            languageLabels: ["ka": "ქართული", "hy": "Հայերեն"],
            compressedBytes: 36_813_389,
            priority: 90
        ),
        ModelPack(
            id: "kk-ky",
            displayName: "Kazakh · Kyrgyz",
            languages: ["kk", "ky"],
            languageLabels: ["kk": "Қазақ", "ky": "Кыргыз"],
            compressedBytes: 37_766_858,
            priority: 90
        ),
        ModelPack(
            id: "uz",
            displayName: "Uzbek (Oʻzbek)",
            languages: ["uz"],
            languageLabels: ["uz": "Oʻzbek"],
            compressedBytes: 34_192_838,
            priority: 90
        ),
        ModelPack(
            id: "tg",
            displayName: "Tajik (Тоҷикӣ)",
            languages: ["tg"],
            languageLabels: ["tg": "Тоҷикӣ"],
            compressedBytes: 36_742_394,
            priority: 90
        ),
        ModelPack(
            id: "tk",
            displayName: "Turkmen (Türkmen)",
            languages: ["tk"],
            languageLabels: ["tk": "Türkmen"],
            compressedBytes: 36_778_359,
            priority: 90
        ),
        ModelPack(
            id: "tt-ba",
            displayName: "Tatar · Bashkir",
            languages: ["tt", "ba"],
            languageLabels: ["tt": "Татар", "ba": "Башҡорт"],
            compressedBytes: 37_754_681,
            priority: 90
        ),
        ModelPack(
            id: "ku",
            displayName: "Kurdish (Kurdî / کوردی)",
            languages: ["ku-Kurmanji", "ku-Sorani"],
            languageLabels: ["ku": "Kurdî", "ku-Kurmanji": "Kurmanji", "ku-Sorani": "Sorani"],
            compressedBytes: 36_787_158,
            priority: 90
        ),
        ModelPack(
            id: "mn",
            displayName: "Mongolian (Монгол)",
            languages: ["mn"],
            languageLabels: ["mn": "Монгол"],
            compressedBytes: 36_715_471,
            priority: 90
        )
    ]

    private static let packsByID: [String: ModelPack] = Dictionary(uniqueKeysWithValues: packs.map { ($0.id, $0) })

    public static func pack(id: String) -> ModelPack? {
        packsByID[id]
    }

    public static let allCandidateLanguageCSV: String = {
        var seen = Set<String>()
        var codes: [String] = []
        for pack in packs {
            for lang in pack.languages {
                for candidate in lidCandidateCodes(for: lang) {
                    let normalized = candidate.lowercased()
                    if seen.insert(normalized).inserted {
                        codes.append(candidate)
                    }
                }
            }
        }
        return codes.joined(separator: ",")
    }()

    /// Maps TinyLID output aliases to canonical TinyASR language codes.
    /// TinyLID uses `"no"` for Norwegian (while TinyASR uses `"nb"` / `"nn"`),
    /// and legacy `tinylid.bin` files may carry `"ckb"` / `"kmr"` for Kurdish variants.
    public static func canonicalCode(for code: String) -> String {
        switch code.lowercased() {
        case "no": return "nb"
        case "ckb": return "ku-Sorani"
        case "kmr": return "ku-Kurmanji"
        default: return code
        }
    }

    /// Expands a pack language code into the candidate codes TinyLID recognizes.
    public static func lidCandidateCodes(for languageCode: String) -> [String] {
        switch languageCode.lowercased() {
        case "nb", "nn":
            return [languageCode, "no"]
        default:
            return [languageCode]
        }
    }

    public static func baseCode(for code: String) -> String {
        let lower = canonicalCode(for: code).lowercased()
        if let dash = lower.firstIndex(of: "-") {
            return String(lower[..<dash])
        }
        return lower
    }

    public static func preferredPack(for languageCode: String, installedIDs: Set<String> = []) -> ModelPack? {
        let canonical = canonicalCode(for: languageCode)
        let lower = canonical.lowercased()
        let base = baseCode(for: lower)

        let matching = packs.filter { pack in
            pack.languages.contains { candidate in
                let c = candidate.lowercased()
                return c == lower || baseCode(for: c) == base
            }
        }
        guard !matching.isEmpty else { return nil }

        // Prefer an already-installed pack first (avoiding unnecessary downloads).
        let installedMatches = matching.filter { installedIDs.contains($0.id) }
        if let bestInstalled = installedMatches.max(by: { $0.priority < $1.priority }) {
            return bestInstalled
        }
        return matching.max(by: { $0.priority < $1.priority })
    }

    public static func displayLabel(for languageCode: String) -> String {
        let canonical = canonicalCode(for: languageCode)
        let lower = canonical.lowercased()
        let base = baseCode(for: lower)
        for pack in packs {
            if let exact = pack.languageLabels.first(where: { $0.key.lowercased() == lower })?.value {
                return exact
            }
            if let fallback = pack.languageLabels.first(where: { $0.key.lowercased() == base })?.value {
                return fallback
            }
        }
        return canonical.uppercased()
    }

    public static func shortBadge(for languageCode: String) -> String {
        let base = baseCode(for: languageCode)
        switch base {
        case "bn": return "বাংলা"
        case "ar": return "عربي"
        case "hi": return "हिन्दी"
        case "ur": return "اردو"
        case "fa": return "فارسی"
        case "zh": return "中文"
        case "yue": return "粵語"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "th": return "ไทย"
        case "he": return "עברית"
        case "el": return "ΕΛ"
        default: return base.uppercased()
        }
    }
}
