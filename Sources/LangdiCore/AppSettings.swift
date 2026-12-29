import Foundation

public enum LanguageMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case english
    case bangla

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "Auto (EN / বাংলা)"
        case .english: "English"
        case .bangla: "বাংলা (Bangla)"
        }
    }

    public var shortBadge: String {
        switch self {
        case .auto: "AUTO"
        case .english: "EN"
        case .bangla: "BN"
        }
    }
}

public enum HotkeyChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case rightOption
    case rightCommand
    case fnGlobe
    case f5Key
    case optionSpace

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .rightOption: "Right Option (⌥)"
        case .rightCommand: "Right Command (⌘)"
        case .fnGlobe: "Fn / Globe"
        case .f5Key: "F5"
        case .optionSpace: "Option + Space (⌥␣)"
        }
    }

    public var shortHint: String {
        switch self {
        case .rightOption: "Right ⌥"
        case .rightCommand: "Right ⌘"
        case .fnGlobe: "Fn"
        case .f5Key: "F5"
        case .optionSpace: "⌥␣"
        }
    }
}

public enum TriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case holdToTalk
    case toggle

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .holdToTalk: "Hold to Talk"
        case .toggle: "Press to Toggle"
        }
    }
}

public enum PillPlacement: String, CaseIterable, Identifiable, Codable, Sendable {
    case bottomCenter
    case topCenter

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bottomCenter: "Bottom Center"
        case .topCenter: "Top / Under Notch"
        }
    }
}

public struct AppSettings: Equatable, Codable, Sendable {
    /// `"auto"` or any TinyASR language code (`"en"`, `"bn"`, `"es"`, `"ja"`, etc.).
    public var selectedLanguage: String = "auto"
    /// Pack IDs kept active/loaded in memory (empty on fresh install means all installed packs).
    public var activePackIDs: [String] = []
    /// Automatically download missing language packs when TinyLID detects them.
    public var autoDownloadMissingModels: Bool = true
    /// Seconds of inactivity before unloading ASR models from RAM (0 = never).
    public var idleUnloadSeconds: Int = 120
    /// Keep at most one ASR `.tzf` model in RAM at a time to minimize memory footprint.
    public var keepOnlyOneModelInRAM: Bool = true
    public var hotkey: HotkeyChoice = .optionSpace
    public var triggerMode: TriggerMode = .holdToTalk
    public var pillPlacement: PillPlacement = .bottomCenter
    public var showLivePreviewText: Bool = true
    public var useContextBiasing: Bool = true
    public var restoreClipboard: Bool = true
    public var enableParagraphs: Bool = true
    public var appendTrailingSpace: Bool = false
    public var automaticallyCheckForUpdates: Bool = true
    public var hasCompletedOnboarding: Bool = false

    public init() {}

    public var languageMode: LanguageMode {
        get {
            switch selectedLanguage.lowercased() {
            case "auto": .auto
            case "en": .english
            case "bn": .bangla
            default: .auto
            }
        }
        set {
            switch newValue {
            case .auto: selectedLanguage = "auto"
            case .english: selectedLanguage = "en"
            case .bangla: selectedLanguage = "bn"
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case selectedLanguage
        case languageMode
        case activePackIDs
        case autoDownloadMissingModels
        case idleUnloadSeconds
        case keepOnlyOneModelInRAM
        case hotkey
        case triggerMode
        case pillPlacement
        case showLivePreviewText
        case useContextBiasing
        case restoreClipboard
        case enableParagraphs
        case appendTrailingSpace
        case automaticallyCheckForUpdates
        case hasCompletedOnboarding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let lang = try c.decodeIfPresent(String.self, forKey: .selectedLanguage) {
            selectedLanguage = lang
        } else if let legacy = try c.decodeIfPresent(LanguageMode.self, forKey: .languageMode) {
            selectedLanguage = switch legacy {
            case .auto: "auto"
            case .english: "en"
            case .bangla: "bn"
            }
        }
        activePackIDs = try c.decodeIfPresent([String].self, forKey: .activePackIDs) ?? []
        autoDownloadMissingModels = try c.decodeIfPresent(Bool.self, forKey: .autoDownloadMissingModels) ?? true
        idleUnloadSeconds = max(0, try c.decodeIfPresent(Int.self, forKey: .idleUnloadSeconds) ?? 120)
        keepOnlyOneModelInRAM = try c.decodeIfPresent(Bool.self, forKey: .keepOnlyOneModelInRAM) ?? true
        hotkey = try c.decodeIfPresent(HotkeyChoice.self, forKey: .hotkey) ?? .optionSpace
        triggerMode = try c.decodeIfPresent(TriggerMode.self, forKey: .triggerMode) ?? .holdToTalk
        pillPlacement = try c.decodeIfPresent(PillPlacement.self, forKey: .pillPlacement) ?? .bottomCenter
        showLivePreviewText = try c.decodeIfPresent(Bool.self, forKey: .showLivePreviewText) ?? true
        useContextBiasing = try c.decodeIfPresent(Bool.self, forKey: .useContextBiasing) ?? true
        restoreClipboard = try c.decodeIfPresent(Bool.self, forKey: .restoreClipboard) ?? true
        enableParagraphs = try c.decodeIfPresent(Bool.self, forKey: .enableParagraphs) ?? true
        appendTrailingSpace = try c.decodeIfPresent(Bool.self, forKey: .appendTrailingSpace) ?? false
        automaticallyCheckForUpdates = try c.decodeIfPresent(Bool.self, forKey: .automaticallyCheckForUpdates) ?? true
        hasCompletedOnboarding = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedOnboarding) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(selectedLanguage, forKey: .selectedLanguage)
        try c.encode(activePackIDs, forKey: .activePackIDs)
        try c.encode(autoDownloadMissingModels, forKey: .autoDownloadMissingModels)
        try c.encode(idleUnloadSeconds, forKey: .idleUnloadSeconds)
        try c.encode(keepOnlyOneModelInRAM, forKey: .keepOnlyOneModelInRAM)
        try c.encode(hotkey, forKey: .hotkey)
        try c.encode(triggerMode, forKey: .triggerMode)
        try c.encode(pillPlacement, forKey: .pillPlacement)
        try c.encode(showLivePreviewText, forKey: .showLivePreviewText)
        try c.encode(useContextBiasing, forKey: .useContextBiasing)
        try c.encode(restoreClipboard, forKey: .restoreClipboard)
        try c.encode(enableParagraphs, forKey: .enableParagraphs)
        try c.encode(appendTrailingSpace, forKey: .appendTrailingSpace)
        try c.encode(automaticallyCheckForUpdates, forKey: .automaticallyCheckForUpdates)
        try c.encode(hasCompletedOnboarding, forKey: .hasCompletedOnboarding)
    }

    private static let defaultsKey = "com.langdi.app.settings.v1"

    public static func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

public struct ModelPaths: Equatable, Sendable {
    public let englishModel: String
    public let banglaModel: String
    public let vadModel: String
    public let lidModel: String?
    public let paraModel: String?
    public let directory: String

    public static func resolve(customDirectory: String? = nil) -> ModelPaths? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let customDirectory {
            candidates.append(customDirectory)
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("models").path)
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent()
        candidates.append(exeDir.appendingPathComponent("models").path)
        candidates.append(exeDir.appendingPathComponent("../Resources/models").standardized.path)
        candidates.append(exeDir.appendingPathComponent("../../../models").standardized.path)
        candidates.append(fm.currentDirectoryPath + "/models")
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidates.append(appSupport.appendingPathComponent("Langdi/models").path)
        }

        for dir in candidates {
            let enPath = "\(dir)/en-ru-uk.tzf"
            let bnPath = "\(dir)/bn.tzf"
            let vadPath = "\(dir)/silero_vad.onnx"
            if fm.fileExists(atPath: enPath),
               fm.fileExists(atPath: bnPath),
               fm.fileExists(atPath: vadPath) {
                let lidPath = "\(dir)/tinylid.bin"
                let paraPath = "\(dir)/tinypar.tpar"
                return ModelPaths(
                    englishModel: enPath,
                    banglaModel: bnPath,
                    vadModel: vadPath,
                    lidModel: fm.fileExists(atPath: lidPath) ? lidPath : nil,
                    paraModel: fm.fileExists(atPath: paraPath) ? paraPath : nil,
                    directory: dir
                )
            }
        }
        return nil
    }
}
