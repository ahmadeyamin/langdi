import Dispatch
import Foundation

public struct LiveTranscriptUpdate: Equatable, Sendable {
    public let sessionID: UUID
    public let detectedLanguage: String?
    public let languageProbability: Float?
    public let committedText: String
    public let unstableText: String
    public let isFinal: Bool
    private let assembledText: String?

    public init(
        sessionID: UUID,
        detectedLanguage: String?,
        languageProbability: Float?,
        committedText: String,
        unstableText: String,
        isFinal: Bool,
        assembledText: String? = nil
    ) {
        self.sessionID = sessionID
        self.detectedLanguage = detectedLanguage
        self.languageProbability = languageProbability
        self.committedText = committedText
        self.unstableText = unstableText
        self.isFinal = isFinal
        self.assembledText = assembledText
    }

    public var displayText: String {
        if let assembledText { return assembledText }
        if committedText.isEmpty { return unstableText }
        if unstableText.isEmpty { return committedText }
        return committedText + " " + unstableText
    }
}

public struct LoadedEngineInfo: Equatable, Sendable {
    public let libraryVersion: UInt32
    public let loadedPackIDs: [String]
    public let loadedLanguages: [String]
    public let hasLID: Bool
    public let hasParagraphModel: Bool
    public let loadDurationMs: Int
}

public struct TranscriptionResult: Equatable, Sendable {
    public let text: String
    public let language: String
    public let languageProbability: Float?
    public let audioDurationSeconds: Double
    public let processingDurationMs: Int
    public let redecodedFullPass: Bool
}

public enum SessionFinishOutcome: Sendable {
    case transcribed(TranscriptionResult)
    case needsPack(
        pack: ModelPack,
        language: String,
        probability: Float?,
        samples: [Float],
        contextTitle: String?,
        audioDurationSeconds: Double
    )
    case failed(String)
    case empty
}

/// Manages any subset of TinyASR `.tzf` language packs dynamically alongside
/// TinyLID (78-language auto-detection) and Silero VAD on a single high-priority queue.
public final class AutoLanguageEngine: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.langdi.asr.engine", qos: .userInteractive)

    private var helpers: HelperModelPaths?
    private var paragraphsEnabled = true
    private var modelsByPackID: [String: TinyASRModel] = [:]
    private var lidModel: TinyLIDModel?

    // Active streaming session state (accessed exclusively on `queue`).
    private var activeSessionID: UUID?
    private var activeSelectedLanguage: String = "auto"
    private var activeAllowMissingDetect = true
    private var activeInstalledPackIDs: Set<String> = []
    private var activeContextTitle: String?
    private var activeSession: TinyASRSession?
    private var activePackID: String?
    private var activeLanguage: String?
    private var activeProbability: Float?
    private var lastDetectedLanguage: String = "en"
    private var transcriptState = TranscriptState()
    private var fullAudioBuffer: [Float] = []
    private var pendingChunkBuffer: [Float] = []
    private var voicedSampleCount: Int = 0
    private var peakSample: Float = 0
    private var liveUpdateHandler: (@Sendable (LiveTranscriptUpdate) -> Void)?
    private var maxDurationHandler: (@Sendable (UUID) -> Void)?
    private var didHitMaxDuration = false
    private var didAttemptLiveLID = false
    private var liveLIDSampleCount = 0

    // Streaming constants (16 kHz mono).
    private static let sampleRate = 16_000
    private static let streamChunkSize = 5_120              // 320 ms (TinyASR native chunk)
    private static let minLiveLIDBuffer = 16_000            // 1.0 s buffered before live auto-LID
    private static let minLiveLIDVoiced = 6_400             // 0.4 s voiced energy before live auto-LID
    private static let minUtteranceSamples = 2_400          // 0.15 s minimum capture to decode
    private static let minVoicedSamples = 1_280             // 0.08 s voiced energy (rejects 10 ms key clicks)
    private static let minAutoDownloadSamples = 14_400      // 0.9 s before triggering a new download
    public static let maxSessionSamples = 16_000 * 60 * 10  // 10 min hard cap (~38 MB Float32)
    private static let voiceRMSThreshold: Float = 0.008
    private static let silencePeakThreshold: Float = 0.015
    private static let highConfidenceThreshold: Float = 0.88
    private static let autoDownloadMinConfidence: Float = 0.62
    private static let emptyLibraryAutoDownloadMinConfidence: Float = 0.40
    private static let lowConfidenceLIDFloor: Float = 0.25
    private static let liveStreamMinConfidenceWithOtherPacks: Float = 0.50

    public init() {}

    public func initialize(
        helpers: HelperModelPaths,
        enableParagraphs: Bool,
        initialPacks: [(id: String, url: URL)]
    ) async throws -> LoadedEngineInfo {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                do {
                    self.helpers = helpers
                    self.paragraphsEnabled = enableParagraphs
                    self.modelsByPackID.removeAll()

                    let lid: TinyLIDModel?
                    if let lidPath = helpers.lidPath {
                        lid = try TinyLIDModel(lidPath: lidPath, vadPath: helpers.vadPath)
                    } else {
                        lid = nil
                    }
                    self.lidModel = lid

                    let para = enableParagraphs ? helpers.paraPath : nil
                    for entry in initialPacks {
                        guard FileManager.default.fileExists(atPath: entry.url.path) else { continue }
                        let model = try TinyASRModel(
                            asrPath: entry.url.path,
                            vadPath: helpers.vadPath,
                            paraPath: para
                        )
                        self.modelsByPackID[entry.id] = model
                    }

                    continuation.resume(returning: self.snapshotInfoLocked(since: start))
                    MemoryUtilities.reclaimFreedMemory()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func setParagraphsEnabled(_ enabled: Bool) {
        queue.async {
            self.paragraphsEnabled = enabled
        }
    }

    public func load(paths: ModelPaths, enableParagraphs: Bool = true) async throws -> LoadedEngineInfo {
        let helpers = HelperModelPaths(
            vadPath: paths.vadModel,
            lidPath: paths.lidModel,
            paraPath: paths.paraModel
        )
        return try await initialize(
            helpers: helpers,
            enableParagraphs: enableParagraphs,
            initialPacks: [
                (id: "en-ru-uk", url: URL(fileURLWithPath: paths.englishModel)),
                (id: "bn", url: URL(fileURLWithPath: paths.banglaModel))
            ]
        )
    }

    public func loadPack(id: String, url: URL, evictOthers: Bool = false) async throws -> LoadedEngineInfo {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                guard let helpers = self.helpers else {
                    continuation.resume(throwing: TinyASRError.loadFailed("Engine helpers are not initialized."))
                    return
                }
                // Never evict the model currently driving an active dictation session.
                if evictOthers && self.activeSessionID == nil {
                    let others = self.modelsByPackID.keys.filter { $0 != id }
                    if !others.isEmpty {
                        for otherID in others {
                            self.modelsByPackID.removeValue(forKey: otherID)
                        }
                        MemoryUtilities.reclaimFreedMemory()
                    }
                }
                if self.modelsByPackID[id] != nil {
                    self.attachSessionIfAwaitingFixedPackLocked()
                    continuation.resume(returning: self.snapshotInfoLocked(since: start))
                    return
                }
                do {
                    let para = self.paragraphsEnabled ? helpers.paraPath : nil
                    let model = try TinyASRModel(
                        asrPath: url.path,
                        vadPath: helpers.vadPath,
                        paraPath: para
                    )
                    self.modelsByPackID[id] = model
                    self.attachSessionIfAwaitingFixedPackLocked()
                    continuation.resume(returning: self.snapshotInfoLocked(since: start))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func unloadPack(id: String) async -> LoadedEngineInfo {
        await withCheckedContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                if self.activePackID == id {
                    self.activeSession = nil
                    self.activePackID = nil
                }
                self.modelsByPackID.removeValue(forKey: id)
                MemoryUtilities.reclaimFreedMemory()
                continuation.resume(returning: self.snapshotInfoLocked(since: start))
            }
        }
    }

    /// Unloads all `.tzf` ASR models while keeping TinyLID + Silero VAD resident for instant detection.
    public func unloadAllPacks() async -> LoadedEngineInfo {
        await withCheckedContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                self.activeSession = nil
                self.activePackID = nil
                self.modelsByPackID.removeAll(keepingCapacity: false)
                self.fullAudioBuffer.removeAll(keepingCapacity: false)
                self.pendingChunkBuffer.removeAll(keepingCapacity: false)
                MemoryUtilities.reclaimFreedMemory()
                continuation.resume(returning: self.snapshotInfoLocked(since: start))
            }
        }
    }

    /// Race-safe idle unload: only unloads `.tzf` models if no dictation session is active on `queue`.
    /// Returns `nil` if a session started before this block ran.
    public func unloadAllPacksIfIdle() async -> LoadedEngineInfo? {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.activeSessionID == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                let start = ContinuousClock.now
                self.activeSession = nil
                self.activePackID = nil
                self.modelsByPackID.removeAll(keepingCapacity: false)
                self.fullAudioBuffer.removeAll(keepingCapacity: false)
                self.pendingChunkBuffer.removeAll(keepingCapacity: false)
                MemoryUtilities.reclaimFreedMemory()
                continuation.resume(returning: self.snapshotInfoLocked(since: start))
            }
        }
    }

    public func beginSession(
        id: UUID,
        selectedLanguage: String,
        installedPackIDs: Set<String>,
        allowMissingDetect: Bool,
        contextTitle: String?,
        onMaxDurationReached: (@Sendable (UUID) -> Void)? = nil,
        onUpdate: @escaping @Sendable (LiveTranscriptUpdate) -> Void
    ) {
        queue.async {
            self.resetSessionLocked()
            self.activeSessionID = id
            self.activeSelectedLanguage = selectedLanguage.lowercased()
            self.activeInstalledPackIDs = installedPackIDs
            self.activeAllowMissingDetect = allowMissingDetect
            self.activeContextTitle = contextTitle
            self.maxDurationHandler = onMaxDurationReached
            self.liveUpdateHandler = onUpdate

            if self.activeSelectedLanguage != "auto" {
                self.startASRSessionLocked(language: self.activeSelectedLanguage, probability: 1.0)
            } else if self.lidModel == nil, let first = self.modelsByPackID.keys.first,
                      let firstLang = self.modelsByPackID[first]?.languages.first {
                self.startASRSessionLocked(language: firstLang, probability: nil)
            }
        }
    }

    public func appendAudio(sessionID: UUID, samples: [Float]) {
        guard !samples.isEmpty else { return }
        queue.async {
            guard self.activeSessionID == sessionID, !self.didHitMaxDuration else { return }

            let remaining = Self.maxSessionSamples - self.fullAudioBuffer.count
            guard remaining > 0 else {
                self.didHitMaxDuration = true
                let handler = self.maxDurationHandler
                handler?(sessionID)
                return
            }

            let slice: [Float] = samples.count <= remaining ? samples : Array(samples.prefix(remaining))
            self.fullAudioBuffer.append(contentsOf: slice)

            var sumSq: Float = 0
            for s in slice {
                sumSq += s * s
                let absVal = abs(s)
                if absVal > self.peakSample {
                    self.peakSample = absVal
                }
            }
            let rms = sqrt(sumSq / Float(slice.count))
            if rms >= Self.voiceRMSThreshold {
                self.voicedSampleCount += slice.count
            }

            if let session = self.activeSession {
                self.pendingChunkBuffer.append(contentsOf: slice)
                self.flushStreamingChunksLocked(session: session)
            } else if self.activeSelectedLanguage == "auto" {
                self.maybeRunLiveLIDLocked()
            }

            if self.fullAudioBuffer.count >= Self.maxSessionSamples && !self.didHitMaxDuration {
                self.didHitMaxDuration = true
                let handler = self.maxDurationHandler
                handler?(sessionID)
            }
        }
    }

    public func cancelSession(id: UUID) {
        queue.async {
            guard self.activeSessionID == id else { return }
            self.resetSessionLocked()
        }
    }

    public func finishSession(id: UUID) async -> SessionFinishOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                guard self.activeSessionID == id else {
                    continuation.resume(returning: .empty)
                    return
                }

                let start = ContinuousClock.now
                let samples = self.fullAudioBuffer
                let selectedLang = self.activeSelectedLanguage
                let allowMissing = self.activeAllowMissingDetect
                let installedIDs = self.activeInstalledPackIDs
                let contextTitle = self.activeContextTitle
                let durationSec = Double(samples.count) / Double(Self.sampleRate)
                let peak = self.peakSample
                let voiced = self.voicedSampleCount
                let handler = self.liveUpdateHandler

                guard samples.count >= Self.minUtteranceSamples,
                      peak >= Self.silencePeakThreshold,
                      voiced >= Self.minVoicedSamples else {
                    self.resetSessionLocked()
                    continuation.resume(returning: .empty)
                    return
                }

                var finalLanguage: String?
                var finalProb: Float?

                if selectedLang != "auto" {
                    finalLanguage = ModelCatalog.canonicalCode(for: selectedLang)
                    finalProb = 1.0
                } else if let lid = self.lidModel {
                    let loadedCodes = self.loadedLanguageCSVLocked()
                    let installedCodes = Self.installedLanguageCSV(for: installedIDs)
                    let primaryInstalledCodes = Self.primaryLanguageCSV(for: installedIDs, loadedModels: self.modelsByPackID)
                    let allCodes = ModelCatalog.allCandidateLanguageCSV
                    let candidates = (allowMissing || installedIDs.isEmpty)
                        ? allCodes
                        : (installedCodes.isEmpty ? loadedCodes : installedCodes)

                    let initialProb = self.activeProbability ?? 0
                    let needsFullLID =
                        self.activeSession == nil ||
                        initialProb < Self.highConfidenceThreshold ||
                        (samples.count - self.liveLIDSampleCount >= Self.sampleRate)

                    if needsFullLID {
                        if let rawDet = lid.detect(samples: samples, candidates: candidates) {
                            let canonicalCode = ModelCatalog.canonicalCode(for: rawDet.code)
                            let globalDet = LanguageDetection(code: canonicalCode, probability: rawDet.probability)
                            let detectedLoaded = self.resolveLoadedModelLocked(for: globalDet.code) != nil
                            let detectedInstalled = ModelCatalog.preferredPack(for: globalDet.code, installedIDs: installedIDs).map { installedIDs.contains($0.id) } ?? false

                            if detectedLoaded || detectedInstalled {
                                let resolved = self.disambiguateLowConfidenceLocked(
                                    detection: globalDet,
                                    samples: samples,
                                    lid: lid,
                                    primaryCSV: primaryInstalledCodes,
                                    installedIDs: installedIDs
                                )
                                finalLanguage = resolved.code
                                finalProb = resolved.probability
                            } else {
                                let hasInstalledPacks = !installedIDs.isEmpty
                                let confidentEnough = globalDet.probability >= Self.autoDownloadMinConfidence &&
                                    samples.count >= Self.minAutoDownloadSamples
                                let freshInstallConfident = !hasInstalledPacks &&
                                    globalDet.probability >= Self.emptyLibraryAutoDownloadMinConfidence &&
                                    samples.count >= Self.minAutoDownloadSamples

                                if confidentEnough || freshInstallConfident {
                                    finalLanguage = globalDet.code
                                    finalProb = globalDet.probability
                                } else if !installedCodes.isEmpty,
                                          let fallbackRaw = lid.detect(samples: samples, candidates: installedCodes) {
                                    let fallbackDet = LanguageDetection(
                                        code: ModelCatalog.canonicalCode(for: fallbackRaw.code),
                                        probability: fallbackRaw.probability
                                    )
                                    let resolved = self.disambiguateLowConfidenceLocked(
                                        detection: fallbackDet,
                                        samples: samples,
                                        lid: lid,
                                        primaryCSV: primaryInstalledCodes,
                                        installedIDs: installedIDs
                                    )
                                    finalLanguage = resolved.code
                                    finalProb = resolved.probability
                                } else if !loadedCodes.isEmpty,
                                          let fallbackRaw = lid.detect(samples: samples, candidates: loadedCodes) {
                                    let fallbackDet = LanguageDetection(
                                        code: ModelCatalog.canonicalCode(for: fallbackRaw.code),
                                        probability: fallbackRaw.probability
                                    )
                                    let resolved = self.disambiguateLowConfidenceLocked(
                                        detection: fallbackDet,
                                        samples: samples,
                                        lid: lid,
                                        primaryCSV: primaryInstalledCodes,
                                        installedIDs: installedIDs
                                    )
                                    finalLanguage = resolved.code
                                    finalProb = resolved.probability
                                } else if let existing = self.activeLanguage {
                                    finalLanguage = existing
                                    finalProb = self.activeProbability
                                }
                            }
                        } else if let existing = self.activeLanguage {
                            finalLanguage = existing
                            finalProb = self.activeProbability
                        } else if voiced >= Self.minVoicedSamples,
                                  self.supportsLanguageLocked(self.lastDetectedLanguage, installedIDs: installedIDs) {
                            // Silero VAD inside tinylid_speech drops <250ms stretches ("Yes"/"OK"/"Hi");
                            // fall back to lastDetectedLanguage when we observed genuine voiced energy.
                            finalLanguage = self.lastDetectedLanguage
                            finalProb = nil
                        }
                    } else {
                        finalLanguage = self.activeLanguage
                        finalProb = self.activeProbability
                    }
                } else {
                    finalLanguage = self.activeLanguage ?? self.lastDetectedLanguage
                    finalProb = self.activeProbability
                }

                guard let chosenLanguage = finalLanguage else {
                    self.resetSessionLocked()
                    continuation.resume(returning: .empty)
                    return
                }
                self.lastDetectedLanguage = chosenLanguage

                if let session = self.activeSession,
                   let activeLang = self.activeLanguage,
                   Self.sameLanguage(activeLang, chosenLanguage) {
                    if !self.pendingChunkBuffer.isEmpty {
                        let events = session.push(samples: self.pendingChunkBuffer)
                        self.pendingChunkBuffer.removeAll(keepingCapacity: false)
                        self.transcriptState.apply(events)
                    }
                    let finishEvents = session.finish()
                    self.transcriptState.apply(finishEvents)
                    let text = self.transcriptState.fullText
                    self.resetSessionLocked()

                    handler?(LiveTranscriptUpdate(
                        sessionID: id,
                        detectedLanguage: activeLang,
                        languageProbability: finalProb,
                        committedText: text,
                        unstableText: "",
                        isFinal: true,
                        assembledText: text
                    ))

                    continuation.resume(returning: .transcribed(TranscriptionResult(
                        text: text,
                        language: activeLang,
                        languageProbability: finalProb,
                        audioDurationSeconds: durationSec,
                        processingDurationMs: Self.elapsedMs(since: start),
                        redecodedFullPass: false
                    )))
                    return
                }

                if let (_, model, resolvedLang) = self.resolveLoadedModelLocked(for: chosenLanguage) {
                    do {
                        let words = try model.transcribeFull(
                            samples: samples,
                            language: resolvedLang,
                            beam: 4,
                            contextTitle: contextTitle
                        )
                        let text = TranscriptAssembler.join(words)
                        self.resetSessionLocked()

                        handler?(LiveTranscriptUpdate(
                            sessionID: id,
                            detectedLanguage: resolvedLang,
                            languageProbability: finalProb,
                            committedText: text,
                            unstableText: "",
                            isFinal: true,
                            assembledText: text
                        ))

                        continuation.resume(returning: .transcribed(TranscriptionResult(
                            text: text,
                            language: resolvedLang,
                            languageProbability: finalProb,
                            audioDurationSeconds: durationSec,
                            processingDurationMs: Self.elapsedMs(since: start),
                            redecodedFullPass: true
                        )))
                    } catch {
                        self.resetSessionLocked()
                        continuation.resume(returning: .failed(error.localizedDescription))
                    }
                    return
                }

                self.resetSessionLocked()
                guard let pack = ModelCatalog.preferredPack(for: chosenLanguage, installedIDs: installedIDs) else {
                    continuation.resume(returning: .empty)
                    return
                }
                continuation.resume(returning: .needsPack(
                    pack: pack,
                    language: chosenLanguage,
                    probability: finalProb,
                    samples: samples,
                    contextTitle: contextTitle,
                    audioDurationSeconds: durationSec
                ))
            }
        }
    }

    public func transcribeWithLoadedPack(
        packID: String,
        samples: [Float],
        language: String,
        probability: Float?,
        contextTitle: String?
    ) async throws -> TranscriptionResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                let durationSec = Double(samples.count) / Double(Self.sampleRate)
                guard let model = self.modelsByPackID[packID] else {
                    continuation.resume(throwing: TinyASRError.loadFailed("Pack \(packID) is not loaded."))
                    return
                }
                let resolvedLang = self.matchingLanguage(in: model, for: language) ?? model.languages.first ?? language
                do {
                    let words = try model.transcribeFull(
                        samples: samples,
                        language: resolvedLang,
                        beam: 4,
                        contextTitle: contextTitle
                    )
                    continuation.resume(returning: TranscriptionResult(
                        text: TranscriptAssembler.join(words),
                        language: resolvedLang,
                        languageProbability: probability,
                        audioDurationSeconds: durationSec,
                        processingDurationMs: Self.elapsedMs(since: start),
                        redecodedFullPass: true
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func transcribeBuffer(
        samples: [Float],
        mode: LanguageMode = .auto,
        contextTitle: String? = nil
    ) async throws -> TranscriptionResult {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let start = ContinuousClock.now
                let durationSec = Double(samples.count) / Double(Self.sampleRate)
                let candidates = self.loadedLanguageCSVLocked()
                let loadedIDs = Set(self.modelsByPackID.keys)

                let lang: String
                let prob: Float?
                switch mode {
                case .english:
                    lang = "en"
                    prob = 1.0
                case .bangla:
                    lang = "bn"
                    prob = 1.0
                case .auto:
                    if let lid = self.lidModel,
                       let rawDet = lid.detect(samples: samples, candidates: candidates.isEmpty ? ModelCatalog.allCandidateLanguageCSV : candidates) {
                        let initial = LanguageDetection(
                            code: ModelCatalog.canonicalCode(for: rawDet.code),
                            probability: rawDet.probability
                        )
                        let primaryCSV = Self.primaryLanguageCSV(for: loadedIDs, loadedModels: self.modelsByPackID)
                        let resolved = self.disambiguateLowConfidenceLocked(
                            detection: initial,
                            samples: samples,
                            lid: lid,
                            primaryCSV: primaryCSV,
                            installedIDs: loadedIDs
                        )
                        lang = resolved.code
                        prob = resolved.probability
                    } else {
                        lang = self.lastDetectedLanguage
                        prob = nil
                    }
                }

                guard let (_, model, resolvedLang) = self.resolveLoadedModelLocked(for: lang) else {
                    continuation.resume(throwing: TinyASRError.loadFailed("No loaded model supports language '\(lang)'"))
                    return
                }

                do {
                    let words = try model.transcribeFull(
                        samples: samples,
                        language: resolvedLang,
                        beam: 4,
                        contextTitle: contextTitle
                    )
                    continuation.resume(returning: TranscriptionResult(
                        text: TranscriptAssembler.join(words),
                        language: resolvedLang,
                        languageProbability: prob,
                        audioDurationSeconds: durationSec,
                        processingDurationMs: Self.elapsedMs(since: start),
                        redecodedFullPass: true
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Private helpers (called only on `queue`)

    /// Guards short utterances (e.g. 1-word Bengali `"ধন্যবাদ"`) against low-confidence misrouting
    /// to secondary languages bundled inside a multi-language pack (like `uk`/`ru` inside `en-ru-uk`).
    private func disambiguateLowConfidenceLocked(
        detection: LanguageDetection,
        samples: [Float],
        lid: TinyLIDModel,
        primaryCSV: String,
        installedIDs: Set<String>
    ) -> LanguageDetection {
        guard detection.probability < Self.lowConfidenceLIDFloor else {
            return detection
        }

        if !primaryCSV.isEmpty,
           let primaryRaw = lid.detect(samples: samples, candidates: primaryCSV) {
            let primaryDet = LanguageDetection(
                code: ModelCatalog.canonicalCode(for: primaryRaw.code),
                probability: primaryRaw.probability
            )
            // Prefer primary pack languages over a <25% secondary-language guess.
            if primaryDet.probability >= detection.probability * 0.85 || !Self.isPrimaryLanguage(detection.code, in: installedIDs) {
                return primaryDet
            }
        }
        return detection
    }

    private static func isPrimaryLanguage(_ code: String, in packIDs: Set<String>) -> Bool {
        for id in packIDs {
            guard let first = ModelCatalog.pack(id: id)?.languages.first else { continue }
            if sameLanguage(first, code) {
                return true
            }
        }
        return false
    }

    private static func primaryLanguageCSV(
        for packIDs: Set<String>,
        loadedModels: [String: TinyASRModel]
    ) -> String {
        var seen = Set<String>()
        var codes: [String] = []
        let allIDs = packIDs.union(loadedModels.keys).sorted()
        for id in allIDs {
            let primaryLang: String? = ModelCatalog.pack(id: id)?.languages.first ?? loadedModels[id]?.languages.first
            guard let primaryLang else { continue }
            for candidate in ModelCatalog.lidCandidateCodes(for: primaryLang) {
                if seen.insert(candidate.lowercased()).inserted {
                    codes.append(candidate)
                }
            }
        }
        return codes.joined(separator: ",")
    }

    private func supportsLanguageLocked(_ language: String, installedIDs: Set<String>) -> Bool {
        if resolveLoadedModelLocked(for: language) != nil { return true }
        if let pack = ModelCatalog.preferredPack(for: language, installedIDs: installedIDs) {
            return installedIDs.contains(pack.id)
        }
        return false
    }

    private func attachSessionIfAwaitingFixedPackLocked() {
        guard activeSessionID != nil,
              activeSession == nil,
              activeSelectedLanguage != "auto" else {
            return
        }
        startASRSessionLocked(language: activeSelectedLanguage, probability: 1.0)
        guard let session = activeSession, !fullAudioBuffer.isEmpty else { return }
        replayFullBufferIntoSessionLocked(session: session)
    }

    private func replayFullBufferIntoSessionLocked(session: TinyASRSession) {
        var offset = 0
        let total = fullAudioBuffer.count
        while offset < total {
            let end = min(offset + Self.streamChunkSize, total)
            let chunk = Array(fullAudioBuffer[offset..<end])
            if chunk.count == Self.streamChunkSize {
                let events = session.push(samples: chunk)
                transcriptState.apply(events)
            } else {
                pendingChunkBuffer.append(contentsOf: chunk)
            }
            offset = end
        }
        emitLiveUpdateLocked()
    }

    private func maybeRunLiveLIDLocked() {
        guard let lid = lidModel, !modelsByPackID.isEmpty else { return }
        guard fullAudioBuffer.count >= Self.minLiveLIDBuffer,
              voicedSampleCount >= Self.minLiveLIDVoiced else {
            return
        }
        if didAttemptLiveLID && (fullAudioBuffer.count - liveLIDSampleCount) < 8_000 {
            return
        }
        didAttemptLiveLID = true
        liveLIDSampleCount = fullAudioBuffer.count

        let loadedCSV = loadedLanguageCSVLocked()
        guard !loadedCSV.isEmpty, let rawDetection = lid.detect(samples: fullAudioBuffer, candidates: loadedCSV) else {
            return
        }
        let detection = LanguageDetection(
            code: ModelCatalog.canonicalCode(for: rawDetection.code),
            probability: rawDetection.probability
        )

        // When other packs are installed on disk (e.g. `bn` unloaded while `en-ru-uk` is in RAM),
        // don't start live streaming on a weak match that would display garbled wrong-language text.
        let hasUnloadedInstalledPacks = activeInstalledPackIDs.contains { modelsByPackID[$0] == nil }
        if hasUnloadedInstalledPacks && detection.probability < Self.liveStreamMinConfidenceWithOtherPacks {
            return
        }

        lastDetectedLanguage = detection.code
        startASRSessionLocked(language: detection.code, probability: detection.probability)

        guard let session = activeSession else { return }
        replayFullBufferIntoSessionLocked(session: session)
    }

    private func startASRSessionLocked(language: String, probability: Float?) {
        guard let (packID, model, resolvedLang) = resolveLoadedModelLocked(for: language) else { return }
        guard let session = try? model.makeSession(
            language: resolvedLang,
            beam: 4,
            lowCPU: false,
            contextTitle: activeContextTitle
        ) else {
            return
        }
        activeSession = session
        activePackID = packID
        activeLanguage = session.language
        activeProbability = probability
        emitLiveUpdateLocked()
    }

    private func flushStreamingChunksLocked(session: TinyASRSession) {
        var didPush = false
        while pendingChunkBuffer.count >= Self.streamChunkSize {
            let chunk = Array(pendingChunkBuffer.prefix(Self.streamChunkSize))
            pendingChunkBuffer.removeFirst(Self.streamChunkSize)
            let events = session.push(samples: chunk)
            transcriptState.apply(events)
            didPush = true
        }
        if didPush {
            emitLiveUpdateLocked()
        }
    }

    private func emitLiveUpdateLocked() {
        guard let sessionID = activeSessionID, let handler = liveUpdateHandler else { return }
        handler(LiveTranscriptUpdate(
            sessionID: sessionID,
            detectedLanguage: activeLanguage,
            languageProbability: activeProbability,
            committedText: transcriptState.committedText,
            unstableText: transcriptState.unstableText,
            isFinal: false,
            assembledText: transcriptState.fullText
        ))
    }

    private func resolveLoadedModelLocked(for language: String) -> (packID: String, model: TinyASRModel, resolvedLanguage: String)? {
        let sortedIDs = modelsByPackID.keys.sorted { lhs, rhs in
            (ModelCatalog.pack(id: lhs)?.priority ?? 0) > (ModelCatalog.pack(id: rhs)?.priority ?? 0)
        }
        for packID in sortedIDs {
            guard let model = modelsByPackID[packID],
                  let resolved = matchingLanguage(in: model, for: language) else { continue }
            return (packID, model, resolved)
        }
        return nil
    }

    private func matchingLanguage(in model: TinyASRModel, for requested: String) -> String? {
        let canonical = ModelCatalog.canonicalCode(for: requested)
        let lower = canonical.lowercased()
        let base = ModelCatalog.baseCode(for: lower)
        if let exact = model.languages.first(where: { $0.lowercased() == lower }) {
            return exact
        }
        // Only fall back to base-code match when the requested code didn't ask for a specific different subtag.
        if lower.contains("-") {
            return nil
        }
        return model.languages.first(where: { ModelCatalog.baseCode(for: $0) == base })
    }

    private static func installedLanguageCSV(for packIDs: Set<String>) -> String {
        var seen = Set<String>()
        var codes: [String] = []
        for id in packIDs.sorted() {
            guard let pack = ModelCatalog.pack(id: id) else { continue }
            for lang in pack.languages {
                for candidate in ModelCatalog.lidCandidateCodes(for: lang) {
                    if seen.insert(candidate.lowercased()).inserted {
                        codes.append(candidate)
                    }
                }
            }
        }
        return codes.joined(separator: ",")
    }

    private func loadedLanguageCSVLocked() -> String {
        var seen = Set<String>()
        var codes: [String] = []
        for packID in modelsByPackID.keys.sorted() {
            guard let model = modelsByPackID[packID] else { continue }
            for lang in model.languages {
                for candidate in ModelCatalog.lidCandidateCodes(for: lang) {
                    let norm = candidate.lowercased()
                    if seen.insert(norm).inserted {
                        codes.append(candidate)
                    }
                }
            }
        }
        return codes.joined(separator: ",")
    }

    private func snapshotInfoLocked(since start: ContinuousClock.Instant) -> LoadedEngineInfo {
        let packIDs = modelsByPackID.keys.sorted()
        var seen = Set<String>()
        var langs: [String] = []
        for id in packIDs {
            guard let model = modelsByPackID[id] else { continue }
            for lang in model.languages {
                if seen.insert(lang.lowercased()).inserted {
                    langs.append(lang)
                }
            }
        }
        return LoadedEngineInfo(
            libraryVersion: TinyASRModel.libraryVersion,
            loadedPackIDs: packIDs,
            loadedLanguages: langs,
            hasLID: lidModel != nil,
            hasParagraphModel: paragraphsEnabled && helpers?.paraPath != nil,
            loadDurationMs: Self.elapsedMs(since: start)
        )
    }

    private func resetSessionLocked() {
        activeSessionID = nil
        activeContextTitle = nil
        activeSession = nil
        activePackID = nil
        activeLanguage = nil
        activeProbability = nil
        transcriptState.reset()
        fullAudioBuffer.removeAll(keepingCapacity: false)
        pendingChunkBuffer.removeAll(keepingCapacity: false)
        voicedSampleCount = 0
        peakSample = 0
        liveUpdateHandler = nil
        maxDurationHandler = nil
        didHitMaxDuration = false
        didAttemptLiveLID = false
        liveLIDSampleCount = 0
    }

    internal static func sameLanguage(_ lhs: String, _ rhs: String) -> Bool {
        let a = ModelCatalog.canonicalCode(for: lhs).lowercased()
        let b = ModelCatalog.canonicalCode(for: rhs).lowercased()
        if a == b { return true }
        // Distinct script/dialect subtags (e.g. "ku-kurmanji" vs "ku-sorani") are NOT identical.
        if a.contains("-") && b.contains("-") { return false }
        return ModelCatalog.baseCode(for: a) == ModelCatalog.baseCode(for: b)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: .now)
        return Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
