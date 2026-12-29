import CTinyASR
import Darwin
import Dispatch
import Foundation

public enum TinyASRError: LocalizedError, Sendable {
    case loadFailed(String)
    case lidLoadFailed(String)
    case vadAttachFailed
    case sessionFailed(String)
    case paraLoadFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .loadFailed(msg): "Failed to load TinyASR model: \(msg)"
        case let .lidLoadFailed(msg): "Failed to load TinyLID model: \(msg)"
        case .vadAttachFailed: "Failed to attach Silero VAD to TinyLID."
        case let .sessionFailed(msg): "Failed to start TinyASR session: \(msg)"
        case let .paraLoadFailed(msg): "Failed to load TinyPar model: \(msg)"
        }
    }
}

private func gcdParallelFor(
    user _: UnsafeMutableRawPointer?,
    count: Int,
    task: (@convention(c) (UnsafeMutableRawPointer?, Int) -> Void)?,
    ctx: UnsafeMutableRawPointer?
) {
    guard let task, count > 0 else { return }
    if count == 1 {
        task(ctx, 0)
        return
    }
    let ctxAddress = ctx.map { UInt(bitPattern: $0) }
    DispatchQueue.concurrentPerform(iterations: count) { i in
        task(ctxAddress.flatMap { UnsafeMutableRawPointer(bitPattern: $0) }, i)
    }
}

private func performanceCoreCount() -> UInt32 {
    var count: Int32 = 0
    var size = MemoryLayout<Int32>.size
    if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 {
        return UInt32(count)
    }
    let fallback = ProcessInfo.processInfo.activeProcessorCount
    return UInt32(max(1, min(fallback, 4)))
}

private func readCError(_ buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

public final class TinyASRModel: @unchecked Sendable {
    fileprivate let handle: OpaquePointer
    public let languages: [String]
    public let chunkMs: UInt32
    public let modelPath: String

    public init(asrPath: String, vadPath: String, paraPath: String? = nil, threads: UInt32? = nil) throws {
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let ptr = asrPath.withCString({ asrCStr in
            vadPath.withCString { vadCStr in
                tinyasr_load_file(asrCStr, vadCStr, &errBuf, errBuf.count)
            }
        }) else {
            throw TinyASRError.loadFailed(readCError(errBuf))
        }
        self.handle = ptr
        self.modelPath = asrPath

        let threadCount = threads ?? performanceCoreCount()
        tinyasr_set_parallel_for(ptr, gcdParallelFor, nil, threadCount)

        if let paraPath, FileManager.default.fileExists(atPath: paraPath) {
            var paraErr = [CChar](repeating: 0, count: 512)
            let ok = paraPath.withCString { tinyasr_set_para_file(ptr, $0, &paraErr, paraErr.count) }
            if ok != 1 {
                tinyasr_free(ptr)
                throw TinyASRError.paraLoadFailed(readCError(paraErr))
            }
        }

        let langCount = tinyasr_lang_count(ptr)
        var loadedLangs: [String] = []
        loadedLangs.reserveCapacity(Int(langCount))
        for i in 0..<langCount {
            if let cStr = tinyasr_lang(ptr, i) {
                loadedLangs.append(String(cString: cStr))
            }
        }
        self.languages = loadedLangs
        self.chunkMs = tinyasr_chunk_ms(ptr)
    }

    deinit {
        tinyasr_free(handle)
    }

    public func makeSession(
        language: String,
        beam: UInt32 = 4,
        lowCPU: Bool = false,
        contextTitle: String? = nil,
        contextDescription: String? = nil
    ) throws -> TinyASRSession {
        let session = try TinyASRSession(
            model: self,
            language: language,
            beam: beam,
            lowCPU: lowCPU
        )
        if contextTitle != nil || contextDescription != nil {
            session.setContext(title: contextTitle, description: contextDescription)
        }
        return session
    }

    /// Transcribes a complete mono 16 kHz Float32 buffer reliably without dropping sentences.
    /// Long buffers are split along natural low-energy pauses (~5–9 s segments) and decoded
    /// through `TinyASRSession(lowCPU: true)` + `finish()` (full-context `beam` pass + optional
    /// TinyPar paragraphing), avoiding upstream `tinyasr_file` sentence-drop bugs on EN/BN clips.
    public func transcribeFull(
        samples: [Float],
        language: String,
        beam: UInt32 = 4,
        contextTitle: String? = nil
    ) throws -> [ASRWord] {
        guard !samples.isEmpty else { return [] }

        let segments = Self.segmentAudioForFullPass(samples)
        var allWords: [ASRWord] = []

        for range in segments {
            let segment = Array(samples[range])
            let timeOffset = Double(range.lowerBound) / 16_000.0
            var words = try transcribeSegmentViaSession(
                samples: segment,
                language: language,
                beam: beam,
                contextTitle: contextTitle
            )
            if timeOffset > 0 {
                words = words.map { w in
                    ASRWord(text: w.text, start: w.start + timeOffset, end: w.end + timeOffset, join: w.join)
                }
            }
            allWords.append(contentsOf: words)
        }
        return allWords
    }

    private func transcribeSegmentViaSession(
        samples: [Float],
        language: String,
        beam: UInt32,
        contextTitle: String?
    ) throws -> [ASRWord] {
        let session = try makeSession(
            language: language,
            beam: beam,
            lowCPU: true,
            contextTitle: contextTitle
        )
        var state = TranscriptState()
        let chunkSize = max(1_600, Int(chunkMs > 0 ? chunkMs : 320) * 16)
        var offset = 0
        let total = samples.count
        while offset < total {
            let end = min(offset + chunkSize, total)
            let events = session.push(samples: Array(samples[offset..<end]))
            state.apply(events)
            offset = end
        }
        state.apply(session.finish())
        return state.committed + state.open + state.tail
    }

    /// Splits audio longer than ~9 s along natural silence valleys (targeting ~5–9 s segments)
    /// so every sentence is decoded reliably at full speed without upstream multi-sentence drops.
    internal static func segmentAudioForFullPass(_ samples: [Float]) -> [Range<Int>] {
        let sampleRate = 16_000
        let maxSinglePass = sampleRate * 9
        if samples.count <= maxSinglePass {
            return [0..<samples.count]
        }

        let frameLen = 320 // 20 ms
        let frameCount = samples.count / frameLen
        guard frameCount > 0 else { return [0..<samples.count] }

        var frameRMS = [Float](repeating: 0, count: frameCount)
        for f in 0..<frameCount {
            let base = f * frameLen
            var sumSq: Float = 0
            for i in 0..<frameLen {
                let s = samples[base + i]
                sumSq += s * s
            }
            frameRMS[f] = sqrt(sumSq / Float(frameLen))
        }

        let silenceThreshold: Float = 0.012
        let minPauseFrames = 10      // 200 ms pause
        let minSegmentFrames = 200   // 4.0 s minimum before cutting on a pause
        let targetMaxFrames = 450    // 9.0 s maximum before cutting at lowest-energy valley
        let searchMinFrames = 250    // 5.0 s earliest valley fallback

        var ranges: [Range<Int>] = []
        var segStartFrame = 0

        while segStartFrame < frameCount {
            let remaining = frameCount - segStartFrame
            if remaining <= targetMaxFrames {
                ranges.append((segStartFrame * frameLen)..<samples.count)
                break
            }

            // Look for a >=200ms silence pause between [segStart + 4s, segStart + 9s].
            let scanEnd = min(frameCount, segStartFrame + targetMaxFrames)
            var quietRun = 0
            var bestPauseMid: Int?
            var bestPauseRun = 0

            for f in (segStartFrame + minSegmentFrames)..<scanEnd {
                if frameRMS[f] < silenceThreshold {
                    quietRun += 1
                    if quietRun >= minPauseFrames && quietRun > bestPauseRun {
                        bestPauseRun = quietRun
                        bestPauseMid = f - (quietRun / 2)
                    }
                } else {
                    quietRun = 0
                }
            }

            let splitFrame: Int
            if let pauseMid = bestPauseMid {
                splitFrame = pauseMid
            } else {
                // Continuous speech with no 200ms pause: split at the lowest-RMS 100ms window in [5s, 9s].
                let win = 5 // 100 ms
                var lowestEnergy = Float.greatestFiniteMagnitude
                var lowestCenter = segStartFrame + targetMaxFrames - 25
                let lo = segStartFrame + searchMinFrames
                let hi = max(lo + 1, scanEnd - win)
                for f in lo..<hi {
                    var avg: Float = 0
                    for k in 0..<win { avg += frameRMS[f + k] }
                    if avg < lowestEnergy {
                        lowestEnergy = avg
                        lowestCenter = f + (win / 2)
                    }
                }
                splitFrame = lowestCenter
            }

            let startSample = segStartFrame * frameLen
            let endSample = min(samples.count, splitFrame * frameLen)
            if endSample > startSample {
                ranges.append(startSample..<endSample)
            }
            segStartFrame = max(segStartFrame + 1, splitFrame)
        }

        return ranges.isEmpty ? [0..<samples.count] : ranges
    }

    public static var libraryVersion: UInt32 {
        tinyasr_version()
    }
}

public final class TinyASRSession {
    private let model: TinyASRModel // Keep model alive for session lifetime.
    private let handle: OpaquePointer
    public let language: String

    fileprivate init(model: TinyASRModel, language: String, beam: UInt32, lowCPU: Bool) throws {
        self.model = model
        var errBuf = [CChar](repeating: 0, count: 512)
        guard let ptr = language.withCString({ langCStr in
            tinyasr_session_new(model.handle, langCStr, nil, beam, lowCPU ? 1 : 0, &errBuf, errBuf.count)
        }) else {
            throw TinyASRError.sessionFailed(readCError(errBuf))
        }
        self.handle = ptr
        if let resolved = tinyasr_session_lang(ptr) {
            self.language = String(cString: resolved)
        } else {
            self.language = language
        }
    }

    deinit {
        tinyasr_session_free(handle)
    }

    public func setContext(title: String?, description: String? = nil, caption: String? = nil, score: Float = 0) {
        let titleOpt = title?.isEmpty == false ? title : nil
        let descOpt = description?.isEmpty == false ? description : nil
        let capOpt = caption?.isEmpty == false ? caption : nil

        func callWithOptionalCStr(_ str: String?, _ body: (UnsafePointer<CChar>?) -> Void) {
            if let str {
                str.withCString { body($0) }
            } else {
                body(nil)
            }
        }

        callWithOptionalCStr(titleOpt) { tPtr in
            callWithOptionalCStr(descOpt) { dPtr in
                callWithOptionalCStr(capOpt) { cPtr in
                    tinyasr_session_set_context(handle, tPtr, dPtr, cPtr, score)
                }
            }
        }
    }

    public func push(samples: [Float]) -> [ASREvent] {
        guard !samples.isEmpty else { return [] }
        let json: String? = samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            guard let cStr = tinyasr_session_push(handle, base, buf.count) else { return nil }
            return String(cString: cStr)
        }
        guard let json else { return [] }
        return TranscriptAssembler.parseEvents(json: json)
    }

    public func finish() -> [ASREvent] {
        guard let cStr = tinyasr_session_finish(handle) else { return [] }
        let json = String(cString: cStr)
        return TranscriptAssembler.parseEvents(json: json)
    }
}

public struct LanguageDetection: Equatable, Sendable {
    public let code: String
    public let probability: Float

    public init(code: String, probability: Float) {
        self.code = code
        self.probability = probability
    }
}

public final class TinyLIDModel: @unchecked Sendable {
    private let handle: OpaquePointer
    public let hasVAD: Bool

    public init(lidPath: String, vadPath: String? = nil, threads: UInt32? = nil) throws {
        let lidData = try Data(contentsOf: URL(fileURLWithPath: lidPath), options: .mappedIfSafe)
        guard let ptr = lidData.withUnsafeBytes({ rawBuf -> OpaquePointer? in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return tinylid_load(base, rawBuf.count)
        }) else {
            throw TinyASRError.lidLoadFailed("Invalid TinyLID file at \(lidPath)")
        }
        self.handle = ptr

        let threadCount = threads ?? performanceCoreCount()
        tinylid_set_parallel_for(ptr, gcdParallelFor, nil, threadCount)

        if let vadPath, FileManager.default.fileExists(atPath: vadPath) {
            let vadData = try Data(contentsOf: URL(fileURLWithPath: vadPath), options: .mappedIfSafe)
            let status = vadData.withUnsafeBytes { rawBuf -> Int32 in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return tinylid_set_vad(ptr, base, rawBuf.count)
            }
            if status != 0 {
                tinylid_free(ptr)
                throw TinyASRError.vadAttachFailed
            }
            self.hasVAD = true
        } else {
            self.hasVAD = false
        }
    }

    deinit {
        tinylid_free(handle)
    }

    /// Detects the likeliest spoken language among comma-separated candidate codes (e.g. "en,bn").
    /// Returns nil if no speech is detected or candidates are invalid.
    public func detect(samples: [Float], candidates: String = "en,bn") -> LanguageDetection? {
        guard !samples.isEmpty else { return nil }
        var langBuf = [CChar](repeating: 0, count: 32)
        var prob: Float = 0

        let status = samples.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return candidates.withCString { candCStr in
                tinylid_detect(handle, base, buf.count, candCStr, &langBuf, langBuf.count, &prob)
            }
        }
        guard status == 1 else { return nil }
        let code = readCError(langBuf)
        guard !code.isEmpty else { return nil }
        return LanguageDetection(code: code, probability: prob)
    }
}
