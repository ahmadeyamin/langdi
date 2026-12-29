import AppKit
import Foundation
import Observation

public enum DictationPhase: Equatable, Sendable {
    case loading
    case ready
    case listening
    case finalizing
    case downloading(packName: String, language: String, progress: Double)
    case pasted(text: String, language: String)
    case copied(text: String, language: String)
    case error(String)
}

public struct DictationHistoryItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let language: String
    public let timestamp: Date
    public let durationSeconds: Double
    public let processingMs: Int

    public init(text: String, language: String, durationSeconds: Double, processingMs: Int) {
        self.id = UUID()
        self.text = text
        self.language = language
        self.timestamp = Date()
        self.durationSeconds = durationSeconds
        self.processingMs = processingMs
    }
}

@MainActor
@Observable
public final class DictationController {
    public var settings: AppSettings {
        didSet {
            settings.save()
            if oldValue.hotkey != settings.hotkey {
                hotkeyMonitor?.updateChoice(settings.hotkey)
                if let monitor = hotkeyMonitor {
                    hotkeyStatus = monitor.status
                    isHotkeyTapActive = hotkeyStatus.isListening
                }
            }
            if oldValue.triggerMode != settings.triggerMode {
                hotkeyMonitor?.updateTriggerMode(settings.triggerMode)
            }
            if oldValue.enableParagraphs != settings.enableParagraphs {
                engine.setParagraphsEnabled(settings.enableParagraphs)
            }
            if oldValue.idleUnloadSeconds != settings.idleUnloadSeconds {
                scheduleIdleUnload()
            }
        }
    }

    public private(set) var phase: DictationPhase = .loading {
        didSet {
            switch phase {
            case .listening, .finalizing, .downloading:
                hotkeyMonitor?.isEscapeCancelEnabled = true
            default:
                hotkeyMonitor?.isEscapeCancelEnabled = false
            }
        }
    }
    public private(set) var engineInfo: LoadedEngineInfo?
    public private(set) var liveText: String = ""
    public private(set) var committedText: String = ""
    public private(set) var unstableText: String = ""
    public private(set) var detectedLanguage: String?
    public private(set) var audioLevel: Float = 0
    public private(set) var levelHistory: [Float] = Array(repeating: 0, count: 16)
    public private(set) var isAccessibilityGranted: Bool = false
    public private(set) var isInputMonitoringGranted: Bool = false
    public private(set) var isMicrophoneGranted: Bool = false
    public private(set) var isHotkeyTapActive: Bool = false
    public private(set) var hotkeyStatus: HotkeyMonitorStatus = .stopped
    public private(set) var history: [DictationHistoryItem] = []

    public var lastDictationText: String? {
        history.first?.text
    }

    // Dynamic model library state.
    public private(set) var installedPackIDs: Set<String> = []
    public private(set) var activePackIDs: Set<String> = []
    public private(set) var downloadProgress: [String: Double] = [:]
    public private(set) var installedDiskBytes: Int64 = 0
    public private(set) var modelError: String?
    public private(set) var currentMemoryMB: Double = 0

    public var isOverlayVisible: Bool {
        switch phase {
        case .listening, .finalizing, .downloading, .pasted, .copied, .error:
            true
        case .loading, .ready:
            false
        }
    }

    public var availableLanguagesForPicker: [String] {
        var seen = Set<String>()
        var langs: [String] = []
        let sortedIDs = installedPackIDs.sorted()
        for id in sortedIDs {
            guard let pack = ModelCatalog.pack(id: id) else { continue }
            for code in pack.languages {
                let norm = code.lowercased()
                if seen.insert(norm).inserted {
                    langs.append(code)
                }
            }
        }
        return langs
    }

    /// Concise language list for the menu tray: primary language of each downloaded pack
    /// (e.g. `bn` -> বাংলা, `en-ru-uk` -> English), plus the currently selected language if different.
    public var trayLanguages: [String] {
        var seen = Set<String>()
        var langs: [String] = []
        for id in installedPackIDs.sorted() {
            guard let pack = ModelCatalog.pack(id: id),
                  let primary = pack.languages.first else { continue }
            let norm = primary.lowercased()
            if seen.insert(norm).inserted {
                langs.append(primary)
            }
        }
        let selected = settings.selectedLanguage.lowercased()
        if selected != "auto",
           availableLanguagesForPicker.contains(where: { $0.lowercased() == selected }),
           seen.insert(selected).inserted {
            langs.append(settings.selectedLanguage)
        }
        return langs
    }

    public var modelsDirectoryURL: URL {
        modelManager.storageDirectory
    }

    private let engine = AutoLanguageEngine()
    private let modelManager = ModelManager()
    private let audioCapture = AudioCapture()
    private let textInjector = TextInjector()
    private var hotkeyMonitor: HotkeyMonitor?
    private var activeSessionID: UUID?
    private var activeOverlayDownloadPackID: String?
    private var targetAppPID: pid_t?
    private var shouldInjectCurrentSession: Bool = true
    private var dismissTask: Task<Void, Never>?
    private var idleUnloadTask: Task<Void, Never>?

    public init(settings: AppSettings = .load()) {
        self.settings = settings
        refreshPermissions()
        refreshInstalledModelsState()
        refreshMemoryUsage()
    }

    public func bootstrap() async {
        refreshPermissions()
        refreshInstalledModelsState()

        guard let helpers = modelManager.resolveHelperPaths() else {
            phase = .error("Core VAD helper not found in app bundle.")
            return
        }

        // Ultra-low-memory startup: load ONLY TinyLID + Silero VAD (~10-20 MB).
        // ASR `.tzf` language packs are loaded lazily when dictation starts and
        // automatically unloaded after `idleUnloadSeconds` of inactivity.
        do {
            let info = try await engine.initialize(
                helpers: helpers,
                enableParagraphs: settings.enableParagraphs,
                initialPacks: []
            )
            engineInfo = info
            activePackIDs = []
            phase = .ready
            refreshMemoryUsage()
            setupHotkeyMonitor()
        } catch {
            phase = .error(error.localizedDescription)
        }
    }

    public func refreshMemoryUsage() {
        currentMemoryMB = MemoryUtilities.currentFootprintMB()
    }

    public func freeMemoryNow() {
        switch phase {
        case .listening, .finalizing, .downloading:
            return
        default:
            break
        }
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        Task {
            guard let info = await engine.unloadAllPacksIfIdle() else { return }
            engineInfo = info
            activePackIDs = Set(info.loadedPackIDs)
            MemoryUtilities.reclaimFreedMemory()
            refreshMemoryUsage()
        }
    }

    public func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        let delaySeconds = settings.idleUnloadSeconds
        guard delaySeconds > 0, !activePackIDs.isEmpty else { return }

        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            switch self.phase {
            case .listening, .finalizing, .downloading:
                return
            default:
                break
            }
            guard let info = await self.engine.unloadAllPacksIfIdle() else { return }
            self.engineInfo = info
            self.activePackIDs = Set(info.loadedPackIDs)
            MemoryUtilities.reclaimFreedMemory()
            self.refreshMemoryUsage()
        }
    }

    // MARK: - Model Management

    public func refreshInstalledModelsState() {
        installedPackIDs = modelManager.installedPackIDs()
        installedDiskBytes = modelManager.installedDiskBytes()
    }

    public func downloadAndActivatePack(_ pack: ModelPack, showOverlayProgress: Bool = false) async -> Bool {
        if installedPackIDs.contains(pack.id) {
            return await setPackActive(pack.id, active: true)
        }

        modelError = nil
        if downloadProgress[pack.id] == nil {
            downloadProgress[pack.id] = 0.0
        }
        if showOverlayProgress {
            activeOverlayDownloadPackID = pack.id
            phase = .downloading(
                packName: pack.displayName,
                language: detectedLanguage ?? pack.languages.first ?? pack.id,
                progress: downloadProgress[pack.id] ?? 0.0
            )
        }
        defer {
            if showOverlayProgress && activeOverlayDownloadPackID == pack.id {
                activeOverlayDownloadPackID = nil
            }
        }

        do {
            let localURL = try await modelManager.downloadPack(pack) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.downloadProgress[pack.id] = progress
                    if showOverlayProgress, self.activeOverlayDownloadPackID == pack.id {
                        self.phase = .downloading(
                            packName: pack.displayName,
                            language: self.detectedLanguage ?? pack.languages.first ?? pack.id,
                            progress: progress
                        )
                    }
                }
            }

            let info = try await engine.loadPack(
                id: pack.id,
                url: localURL,
                evictOthers: settings.keepOnlyOneModelInRAM
            )
            engineInfo = info
            downloadProgress.removeValue(forKey: pack.id)
            refreshInstalledModelsState()
            activePackIDs = Set(info.loadedPackIDs)
            refreshMemoryUsage()
            scheduleIdleUnload()
            return true
        } catch is CancellationError {
            downloadProgress.removeValue(forKey: pack.id)
            if showOverlayProgress, case .downloading = phase {
                clearTransientText()
                phase = .ready
            }
            return false
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            downloadProgress.removeValue(forKey: pack.id)
            if showOverlayProgress, case .downloading = phase {
                clearTransientText()
                phase = .ready
            }
            return false
        } catch {
            downloadProgress.removeValue(forKey: pack.id)
            modelError = error.localizedDescription
            if showOverlayProgress {
                showTransientError(error.localizedDescription)
            }
            return false
        }
    }

    public func cancelPackDownload(_ packID: String) {
        modelManager.cancelDownload(packID: packID)
        downloadProgress.removeValue(forKey: packID)
        if activeOverlayDownloadPackID == packID {
            activeOverlayDownloadPackID = nil
            if case .downloading = phase {
                activeSessionID = nil
                clearTransientText()
                phase = .ready
            }
        }
    }

    @discardableResult
    public func setPackActive(_ packID: String, active: Bool) async -> Bool {
        if active {
            guard installedPackIDs.contains(packID) else { return false }
            if activePackIDs.contains(packID) { return true }
            do {
                let info = try await engine.loadPack(
                    id: packID,
                    url: modelManager.localURL(for: packID),
                    evictOthers: settings.keepOnlyOneModelInRAM
                )
                engineInfo = info
                activePackIDs = Set(info.loadedPackIDs)
                refreshMemoryUsage()
                scheduleIdleUnload()
                return true
            } catch {
                modelError = error.localizedDescription
                return false
            }
        } else {
            let info = await engine.unloadPack(id: packID)
            engineInfo = info
            activePackIDs = Set(info.loadedPackIDs)
            refreshMemoryUsage()
            return true
        }
    }

    public func deletePack(_ packID: String) async {
        _ = await setPackActive(packID, active: false)
        do {
            try modelManager.deletePack(id: packID)
            refreshInstalledModelsState()
            if settings.selectedLanguage != "auto" {
                let stillSupported = ModelCatalog.preferredPack(
                    for: settings.selectedLanguage,
                    installedIDs: installedPackIDs
                ).map { installedPackIDs.contains($0.id) } ?? false
                if !stillSupported {
                    settings.selectedLanguage = "auto"
                }
            }
        } catch {
            modelError = error.localizedDescription
        }
    }

    public func revealModelsFolder() {
        NSWorkspace.shared.open(modelManager.storageDirectory)
    }

    // MARK: - Permissions & Hotkey

    public func refreshPermissions() {
        isAccessibilityGranted = HotkeyMonitor.isAccessibilityTrusted(prompt: false)
        isInputMonitoringGranted = HotkeyMonitor.isInputMonitoringGranted()
        isMicrophoneGranted = AudioCapture.authorizationStatus() == .authorized
        if engineInfo != nil {
            let hasAnyEventTapPermission = isAccessibilityGranted || isInputMonitoringGranted
            let needsTapRetry = hotkeyStatus != .activeEventTap && hotkeyStatus != .activeCarbonAndTap
            if hasAnyEventTapPermission && needsTapRetry {
                setupHotkeyMonitor()
            }
        }
    }

    /// Prompts for microphone permission ONLY if status is `.notDetermined` (never opens System Settings on launch).
    public func requestMicrophonePermissionIfNotDetermined() async {
        let status = AudioCapture.authorizationStatus()
        switch status {
        case .authorized:
            isMicrophoneGranted = true
        case .notDetermined:
            let granted = await AudioCapture.requestPermission()
            isMicrophoneGranted = granted
        case .denied, .restricted:
            isMicrophoneGranted = false
        @unknown default:
            isMicrophoneGranted = false
        }
    }

    public func requestMicrophonePermission() async {
        let status = AudioCapture.authorizationStatus()
        if status == .denied || status == .restricted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            isMicrophoneGranted = false
            return
        }
        let granted = await AudioCapture.requestPermission()
        isMicrophoneGranted = granted
    }

    public func requestAccessibilityPermission() {
        let trusted = HotkeyMonitor.isAccessibilityTrusted(prompt: true)
        if !trusted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    public func requestInputMonitoringPermission() {
        let granted = HotkeyMonitor.requestInputMonitoringAccess()
        if !granted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    public func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    public func setupHotkeyMonitor() {
        if hotkeyMonitor == nil {
            hotkeyMonitor = HotkeyMonitor(choice: settings.hotkey) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleHotkeyEvent(event)
                }
            }
        } else {
            hotkeyMonitor?.updateChoice(settings.hotkey)
        }
        hotkeyMonitor?.updateTriggerMode(settings.triggerMode)
        let status = hotkeyMonitor?.start() ?? .stopped
        hotkeyStatus = status
        isHotkeyTapActive = status.isListening
    }

    public func shutdown() {
        dismissTask?.cancel()
        idleUnloadTask?.cancel()
        if let packID = activeOverlayDownloadPackID {
            modelManager.cancelDownload(packID: packID)
            activeOverlayDownloadPackID = nil
        }
        hotkeyMonitor?.stop()
        hotkeyStatus = .stopped
        isHotkeyTapActive = false
        audioCapture.stop()
        if let id = activeSessionID {
            engine.cancelSession(id: id)
            activeSessionID = nil
        }
    }

    public func handleHotkeyEvent(_ event: HotkeyEvent) {
        switch event {
        case .pressed:
            switch settings.triggerMode {
            case .holdToTalk:
                startDictation()
            case .toggle:
                if phase == .listening {
                    stopAndTranscribe()
                } else {
                    startDictation()
                }
            }
        case .released:
            if settings.triggerMode == .holdToTalk && phase == .listening {
                stopAndTranscribe()
            }
        case .cancel:
            switch phase {
            case .listening, .finalizing, .downloading:
                cancelDictation()
            default:
                break
            }
        }
    }

    // MARK: - Dictation Flow

    public func startDictation(injectIntoActiveApp: Bool = true) {
        guard engineInfo != nil else { return }
        switch phase {
        case .listening, .finalizing, .downloading:
            return
        default:
            break
        }

        dismissTask?.cancel()
        dismissTask = nil
        idleUnloadTask?.cancel()
        idleUnloadTask = nil

        if AudioCapture.authorizationStatus() != .authorized {
            Task {
                let granted = await AudioCapture.requestPermission()
                isMicrophoneGranted = granted
                if !granted {
                    showTransientError("Microphone permission required")
                }
            }
            return
        }

        isMicrophoneGranted = true
        let sessionID = UUID()
        activeSessionID = sessionID
        shouldInjectCurrentSession = injectIntoActiveApp
        targetAppPID = injectIntoActiveApp ? textInjector.frontmostApplicationPID() : nil
        liveText = ""
        committedText = ""
        unstableText = ""
        audioLevel = 0
        levelHistory = Array(repeating: 0, count: 16)
        detectedLanguage = settings.selectedLanguage == "auto" ? nil : settings.selectedLanguage

        let context = (injectIntoActiveApp && settings.useContextBiasing)
            ? textInjector.captureActiveContext()
            : ActiveWindowContext()

        engine.beginSession(
            id: sessionID,
            selectedLanguage: settings.selectedLanguage,
            installedPackIDs: installedPackIDs,
            allowMissingDetect: settings.autoDownloadMissingModels || activePackIDs.isEmpty,
            contextTitle: context.contextTitle,
            onMaxDurationReached: { [weak self] hitSessionID in
                Task { @MainActor [weak self] in
                    guard let self, self.activeSessionID == hitSessionID, self.phase == .listening else { return }
                    self.stopAndTranscribe()
                }
            }
        ) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == update.sessionID else { return }
                self.detectedLanguage = update.detectedLanguage
                self.committedText = update.committedText
                self.unstableText = update.unstableText
                self.liveText = update.displayText
            }
        }

        phase = .listening

        if self.settings.selectedLanguage != "auto" {
            let targetLang = self.settings.selectedLanguage
            if let pack = ModelCatalog.preferredPack(for: targetLang, installedIDs: self.installedPackIDs),
               self.installedPackIDs.contains(pack.id),
               !self.activePackIDs.contains(pack.id) {
                Task {
                    _ = await self.setPackActive(pack.id, active: true)
                }
            }
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.audioCapture.startAsync(
                    onSamples: { [weak self] samples, level in
                        guard let self else { return }
                        self.engine.appendAudio(sessionID: sessionID, samples: samples)
                        Task { @MainActor [weak self] in
                            guard let self, self.activeSessionID == sessionID, self.phase == .listening else { return }
                            self.audioLevel = level
                            self.levelHistory.removeFirst()
                            self.levelHistory.append(level)
                        }
                    },
                    onError: { [weak self] error in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeSessionID == sessionID, self.phase == .listening else { return }
                            self.engine.cancelSession(id: sessionID)
                            self.activeSessionID = nil
                            self.showTransientError(error.localizedDescription)
                        }
                    }
                )
                // If user stopped or cancelled while AUHAL/Bluetooth was still waking up, stop immediately.
                if self.activeSessionID != sessionID || self.phase != .listening {
                    self.audioCapture.stop()
                }
            } catch {
                guard self.activeSessionID == sessionID else { return }
                self.engine.cancelSession(id: sessionID)
                self.activeSessionID = nil
                self.showTransientError(error.localizedDescription)
            }
        }
    }

    public func stopAndTranscribe() {
        guard phase == .listening, let sessionID = activeSessionID else { return }
        audioCapture.stop()
        audioLevel = 0
        phase = .finalizing

        Task {
            let outcome = await engine.finishSession(id: sessionID)
            guard self.activeSessionID == sessionID else { return }

            switch outcome {
            case .empty:
                self.activeSessionID = nil
                self.clearTransientText()
                self.phase = .ready
                self.scheduleIdleUnload()
                self.refreshMemoryUsage()

            case let .failed(message):
                self.activeSessionID = nil
                self.showTransientError(message)
                self.scheduleIdleUnload()
                self.refreshMemoryUsage()

            case let .transcribed(result):
                self.activeSessionID = nil
                self.completeWithResult(result)

            case let .needsPack(pack, language, probability, samples, contextTitle, _):
                self.detectedLanguage = language
                let alreadyOnDisk = self.installedPackIDs.contains(pack.id)

                if alreadyOnDisk {
                    let loaded = await self.setPackActive(pack.id, active: true)
                    guard self.activeSessionID == sessionID else { return }
                    guard loaded else {
                        self.activeSessionID = nil
                        self.showTransientError("Could not load \(pack.displayName). Try re-downloading in Settings.")
                        return
                    }
                } else if self.settings.autoDownloadMissingModels || self.activePackIDs.isEmpty {
                    let ok = await self.downloadAndActivatePack(pack, showOverlayProgress: true)
                    guard self.activeSessionID == sessionID else { return }
                    guard ok else {
                        self.activeSessionID = nil
                        if case .error = self.phase { return }
                        if case .ready = self.phase { return } // User cancelled download cleanly.
                        self.showTransientError("Download failed for \(ModelCatalog.displayLabel(for: language))")
                        return
                    }
                    self.phase = .finalizing
                } else {
                    self.activeSessionID = nil
                    self.showTransientError("Download \(pack.displayName) in Settings")
                    return
                }

                guard self.activeSessionID == sessionID else { return }
                self.activeSessionID = nil
                do {
                    let result = try await self.engine.transcribeWithLoadedPack(
                        packID: pack.id,
                        samples: samples,
                        language: language,
                        probability: probability,
                        contextTitle: contextTitle
                    )
                    self.completeWithResult(result)
                } catch {
                    self.showTransientError(error.localizedDescription)
                }
            }
        }
    }

    private func completeWithResult(_ result: TranscriptionResult) {
        let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearTransientText()
            phase = .ready
            scheduleIdleUnload()
            refreshMemoryUsage()
            return
        }

        let output = settings.appendTrailingSpace ? trimmed + " " : trimmed
        detectedLanguage = result.language
        liveText = trimmed
        committedText = trimmed
        unstableText = ""

        history.insert(
            DictationHistoryItem(
                text: trimmed,
                language: result.language,
                durationSeconds: result.audioDurationSeconds,
                processingMs: result.processingDurationMs
            ),
            at: 0
        )
        if history.count > 20 {
            history.removeLast(history.count - 20)
        }

        if !shouldInjectCurrentSession {
            phase = .copied(text: trimmed, language: result.language)
            scheduleDismiss(after: .milliseconds(2200))
        } else {
            let injection = textInjector.inject(
                text: output,
                restoreClipboard: settings.restoreClipboard,
                expectedAppPID: targetAppPID
            )
            switch injection {
            case .pasted:
                phase = .pasted(text: trimmed, language: result.language)
                scheduleDismiss(after: .milliseconds(900))
            case .copiedOnlyNoAccessibility, .copiedOnlySecureField, .copiedOnlyFocusChanged:
                phase = .copied(text: trimmed, language: result.language)
                scheduleDismiss(after: .milliseconds(2200))
            case .empty:
                phase = .ready
            }
        }

        scheduleIdleUnload()
        MemoryUtilities.reclaimFreedMemory()
        refreshMemoryUsage()
    }

    public func cancelDictation() {
        audioCapture.stop()
        audioLevel = 0
        if let packID = activeOverlayDownloadPackID {
            activeOverlayDownloadPackID = nil
            modelManager.cancelDownload(packID: packID)
            downloadProgress.removeValue(forKey: packID)
        }
        if let id = activeSessionID {
            engine.cancelSession(id: id)
            activeSessionID = nil
        }
        clearTransientText()
        phase = .ready
        scheduleIdleUnload()
        refreshMemoryUsage()
    }

    public func setSelectedLanguage(_ code: String) {
        settings.selectedLanguage = code
    }

    public func setLanguageMode(_ mode: LanguageMode) {
        settings.languageMode = mode
    }

    public func clearHistory() {
        history.removeAll()
    }

    private func clearTransientText() {
        liveText = ""
        committedText = ""
        unstableText = ""
    }

    private func showTransientError(_ message: String) {
        phase = .error(message)
        scheduleDismiss(after: .seconds(3.0))
    }

    private func scheduleDismiss(after duration: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            switch self.phase {
            case .pasted, .copied, .error:
                self.clearTransientText()
                if self.engineInfo != nil {
                    self.phase = .ready
                }
            default:
                break
            }
        }
    }
}
