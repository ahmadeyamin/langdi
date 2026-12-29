import AVFoundation
import Foundation
import LangdiCore

private func loadWAVAs16kMonoFloat(path: String) throws -> [Float] {
    let url = URL(fileURLWithPath: path)
    let file = try AVAudioFile(forReading: url)
    let inputFormat = file.processingFormat
    let frameCount = AVAudioFrameCount(file.length)
    guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: frameCount) else {
        throw NSError(domain: "LangdiProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate audio buffer"])
    }
    try file.read(into: inputBuffer)

    let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
        throw NSError(domain: "LangdiProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create audio converter"])
    }
    let ratio = targetFormat.sampleRate / inputFormat.sampleRate
    let expectedTotal = Int((Double(inputBuffer.frameLength) * ratio).rounded(.up)) + 64
    let chunkCapacity: AVAudioFrameCount = 16_384
    guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkCapacity) else {
        throw NSError(domain: "LangdiProbe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate output buffer"])
    }

    final class State: @unchecked Sendable {
        var sent = false
        let buf: AVAudioPCMBuffer
        init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
    }
    let state = State(inputBuffer)
    var samples: [Float] = []
    samples.reserveCapacity(expectedTotal)

    while true {
        outBuffer.frameLength = 0
        var err: NSError?
        let status = converter.convert(to: outBuffer, error: &err) { _, outStatus in
            if state.sent {
                outStatus.pointee = .endOfStream
                return nil
            }
            state.sent = true
            outStatus.pointee = .haveData
            return state.buf
        }
        if let err { throw err }
        if status == .error {
            throw NSError(domain: "LangdiProbe", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio conversion failed"])
        }
        if outBuffer.frameLength > 0, let ptr = outBuffer.floatChannelData?[0] {
            samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(outBuffer.frameLength)))
        }
        if status == .endOfStream || outBuffer.frameLength == 0 {
            break
        }
    }
    return samples
}

@main
struct LangdiProbe {
    static func main() async {
        do {
            guard let paths = ModelPaths.resolve() else {
                fputs("ERROR: Could not locate models directory (en-ru-uk.tzf, bn.tzf, silero_vad.onnx)\n", stderr)
                exit(1)
            }
            print("Models dir: \(paths.directory)")
            let engine = AutoLanguageEngine()
            let info = try await engine.load(paths: paths, enableParagraphs: true)
            print("TinyASR v\(info.libraryVersion) loaded in \(info.loadDurationMs) ms")
            print("  Loaded packs: \(info.loadedPackIDs.joined(separator: ", "))")
            print("  Loaded langs: \(info.loadedLanguages.joined(separator: ", "))")
            print("  TinyLID ready: \(info.hasLID), TinyPar ready: \(info.hasParagraphModel)")

            let args = Array(CommandLine.arguments.dropFirst())
            if args.isEmpty {
                print("\nUsage: langdi-probe <audio.wav|aiff|m4a> [auto|en|bn]")
                return
            }

            let audioPath = args[0]
            let mode: LanguageMode = switch args.dropFirst().first?.lowercased() {
            case "en": .english
            case "bn": .bangla
            default: .auto
            }

            let samples = try loadWAVAs16kMonoFloat(path: audioPath)
            let secs = Double(samples.count) / 16_000.0
            print(String(format: "\nLoaded %@ (%.2f s, %d samples)", audioPath, secs, samples.count))

            let result = try await engine.transcribeBuffer(samples: samples, mode: mode)
            let rtf = result.processingDurationMs > 0
                ? secs / (Double(result.processingDurationMs) / 1000.0)
                : 0
            let probStr = result.languageProbability.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
            print(String(format: "Detected lang: %@ (conf: %@) | %d ms (%.1fx realtime)",
                         result.language, probStr, result.processingDurationMs, rtf))
            print("Transcript: \(result.text)")
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
