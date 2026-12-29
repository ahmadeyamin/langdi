import CoreGraphics
import Foundation
import Testing
import zlib
@testable import LangdiCore

@Suite("Core Reliability, Settings, Models & Hotkeys")
struct CoreReliabilityTests {
    @Test("AppSettings decodes legacy payload, clamps negative idle unload, and preserves defaults")
    func settingsLegacyMigrationAndClamping() throws {
        let legacyJSON = """
        {
          "languageMode": "bangla",
          "idleUnloadSeconds": -45,
          "hotkey": "rightOption",
          "triggerMode": "toggle"
        }
        """
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.selectedLanguage == "bn")
        #expect(decoded.idleUnloadSeconds == 0)
        #expect(decoded.hotkey == .rightOption)
        #expect(decoded.triggerMode == .toggle)
        #expect(decoded.automaticallyCheckForUpdates == true)
        #expect(decoded.hasCompletedOnboarding == false)

        var updated = decoded
        updated.automaticallyCheckForUpdates = false
        updated.hasCompletedOnboarding = true
        let reencoded = try JSONEncoder().encode(updated)
        let roundTrip = try JSONDecoder().decode(AppSettings.self, from: reencoded)
        #expect(roundTrip == updated)
    }

    @Test("ModelCatalog maps Norwegian no/nb and Kurdish script variants accurately")
    func norwegianAndKurdishResolution() {
        let csvItems = Set(ModelCatalog.allCandidateLanguageCSV.split(separator: ",").map(String.init))
        #expect(csvItems.contains("no"))
        #expect(csvItems.contains("nb"))
        #expect(csvItems.contains("ku-Kurmanji"))
        #expect(csvItems.contains("ku-Sorani"))

        #expect(ModelCatalog.canonicalCode(for: "no") == "nb")
        #expect(ModelCatalog.canonicalCode(for: "ckb") == "ku-Sorani")
        #expect(ModelCatalog.canonicalCode(for: "kmr") == "ku-Kurmanji")

        #expect(ModelCatalog.preferredPack(for: "no")?.id == "nl-sv-no-da-is-af")
        #expect(ModelCatalog.preferredPack(for: "ku")?.id == "ku")
        #expect(ModelCatalog.preferredPack(for: "ku-Sorani")?.id == "ku")
        #expect(ModelCatalog.preferredPack(for: "ku-Kurmanji")?.id == "ku")

        #expect(AutoLanguageEngine.sameLanguage("no", "nb") == true)
        #expect(AutoLanguageEngine.sameLanguage("en", "EN") == true)
        #expect(AutoLanguageEngine.sameLanguage("ku-Kurmanji", "ku-Sorani") == false)
        #expect(AutoLanguageEngine.sameLanguage("ku-Sorani", "ckb") == true)
    }

    @Test("ModelManager rejects non-gzip HTML captive portal and truncated/corrupt gzip streams")
    func gunzipRejectsNonGzipAndCorruptStreams() throws {
        let tmp = FileManager.default.temporaryDirectory
        let htmlURL = tmp.appendingPathComponent("langdi-html-\(UUID().uuidString).gz")
        let truncURL = tmp.appendingPathComponent("langdi-trunc-\(UUID().uuidString).gz")
        let corruptURL = tmp.appendingPathComponent("langdi-corrupt-\(UUID().uuidString).gz")
        let outURL = tmp.appendingPathComponent("langdi-out-\(UUID().uuidString).bin")
        defer {
            for u in [htmlURL, truncURL, corruptURL, outURL] {
                try? FileManager.default.removeItem(at: u)
            }
        }

        // 1. Plain HTML > 1 KB (simulates captive portal HTTP 200 response).
        let html = String(repeating: "<html><body>Sign in to Wi-Fi</body></html>\n", count: 80)
        try Data(html.utf8).write(to: htmlURL)
        #expect(throws: Error.self) {
            try ModelManager.gunzipStreaming(from: htmlURL, to: outURL)
        }

        // 2. Valid gzip file, then truncated & CRC-corrupted variants.
        let validGZ = tmp.appendingPathComponent("langdi-valid-\(UUID().uuidString).gz")
        defer { try? FileManager.default.removeItem(at: validGZ) }
        let payload = Data((0..<8192).map { UInt8(($0 * 17 + 3) % 251) })
        let gz = validGZ.path.withCString { gzopen($0, "wb") }
        try #require(gz != nil)
        payload.withUnsafeBytes { raw in
            _ = gzwrite(gz, raw.baseAddress, UInt32(raw.count))
        }
        #expect(gzclose(gz) == Z_OK)

        let gzBytes = try Data(contentsOf: validGZ)
        // Truncate before gzip trailer.
        try gzBytes.prefix(gzBytes.count / 2).write(to: truncURL)
        #expect(throws: Error.self) {
            try ModelManager.gunzipStreaming(from: truncURL, to: outURL)
        }

        // Flip a byte in the CRC32 trailer (last 8 bytes).
        var badCRC = gzBytes
        badCRC[badCRC.count - 5] ^= 0xFF
        try badCRC.write(to: corruptURL)
        #expect(throws: Error.self) {
            try ModelManager.gunzipStreaming(from: corruptURL, to: outURL)
        }
    }

    @Test("ModelManager validates TZF magic headers and ignores corrupt files on disk")
    func tzfValidationAndInstalledScan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("langdi-mm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = ModelManager(customDirectory: dir)

        // Write a bogus "bn.tzf" with HTML bytes -> must NOT be counted as installed.
        let bogusBN = manager.localURL(for: "bn")
        try Data(repeating: 0x41, count: 8192).write(to: bogusBN)
        #expect(manager.isInstalled(packID: "bn") == false)
        #expect(!manager.installedPackIDs().contains("bn"))

        // Write a valid TZF7 header + >=4096 bytes for "en-ru-uk" -> counted as installed.
        let validEN = manager.localURL(for: "en-ru-uk")
        var tzfData = Data("TZF7".utf8)
        tzfData.append(Data(repeating: 0, count: 8192))
        try tzfData.write(to: validEN)
        #expect(manager.isInstalled(packID: "en-ru-uk") == true)
        #expect(manager.installedPackIDs() == ["en-ru-uk"])
    }

    @Test("TranscriptAssembler handles CJK/Arabic punctuation and LiveTranscriptUpdate avoids stray spaces")
    func multilingualPunctuationAndLiveDisplayText() {
        let cjkWords = [
            ASRWord(text: "你好", start: 0, end: 0.3, join: true),
            ASRWord(text: "，", start: 0.3, end: 0.4),
            ASRWord(text: "世界", start: 0.4, end: 0.7, join: true),
            ASRWord(text: "。", start: 0.7, end: 0.8)
        ]
        #expect(TranscriptAssembler.join(cjkWords) == "你好，世界。")

        let arabicWords = [
            ASRWord(text: "مرحبا", start: 0, end: 0.4),
            ASRWord(text: "،", start: 0.4, end: 0.45),
            ASRWord(text: "كيف", start: 0.5, end: 0.8),
            ASRWord(text: "حالك", start: 0.8, end: 1.1),
            ASRWord(text: "؟", start: 1.1, end: 1.2)
        ]
        #expect(TranscriptAssembler.join(arabicWords) == "مرحبا، كيف حالك؟")

        let update = LiveTranscriptUpdate(
            sessionID: UUID(),
            detectedLanguage: "en",
            languageProbability: 0.99,
            committedText: "First paragraph.\n\n",
            unstableText: "Second",
            isFinal: false,
            assembledText: "First paragraph.\n\nSecond"
        )
        #expect(update.displayText == "First paragraph.\n\nSecond")
    }

    @Test("HotkeyMonitor distinguishes Right vs Left Option and Right vs Left Command via device masks")
    func deviceSpecificModifierMasks() {
        // Left Option only (0x20 | maskAlternate): Right Option must be false.
        let leftOpt = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x0000_0020)
        #expect(HotkeyMonitor.isRightOptionActive(leftOpt) == false)

        // Right Option only (0x40 | maskAlternate): Right Option must be true.
        let rightOpt = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x0000_0040)
        #expect(HotkeyMonitor.isRightOptionActive(rightOpt) == true)

        // Both Left + Right Option, then release Right Option -> Left Option only -> false.
        let bothOpt = CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x0000_0020 | 0x0000_0040)
        #expect(HotkeyMonitor.isRightOptionActive(bothOpt) == true)

        // Left Command only (0x08 | maskCommand): Right Command must be false.
        let leftCmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x0000_0008)
        #expect(HotkeyMonitor.isRightCommandActive(leftCmd) == false)

        // Right Command only (0x10 | maskCommand): Right Command must be true.
        let rightCmd = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x0000_0010)
        #expect(HotkeyMonitor.isRightCommandActive(rightCmd) == true)

        // Synthetic event without device bits falls back to maskAlternate / maskCommand.
        #expect(HotkeyMonitor.isRightOptionActive(.maskAlternate) == true)
        #expect(HotkeyMonitor.isRightCommandActive(.maskCommand) == true)
    }

    @Test("AutoLanguageEngine rejects key-click impulse and guards idle unload during active session")
    func engineSilenceRejectionAndIdleUnloadGuard() async {
        let engine = AutoLanguageEngine()
        let sessionID = UUID()
        engine.beginSession(
            id: sessionID,
            selectedLanguage: "en",
            installedPackIDs: [],
            allowMissingDetect: false,
            contextTitle: nil
        ) { _ in }

        // While a session is active, unloadAllPacksIfIdle must refuse to unload (returns nil).
        let busyUnload = await engine.unloadAllPacksIfIdle()
        #expect(busyUnload == nil)

        // Feed 0.3s silence with a single-sample mechanical key-click spike (peak = 0.25, RMS ~0.0036 < 0.008).
        var clickAudio = [Float](repeating: 0, count: 4_800)
        clickAudio[100] = 0.25
        engine.appendAudio(sessionID: sessionID, samples: clickAudio)

        let outcome = await engine.finishSession(id: sessionID)
        if case .empty = outcome {
            // Expected!
        } else {
            Issue.record("Expected .empty for key-click impulse, got \(outcome)")
        }

        // Now that session is finished, unloadAllPacksIfIdle succeeds.
        let idleUnload = await engine.unloadAllPacksIfIdle()
        #expect(idleUnload != nil)
    }

    @Test("TinyASRModel audio segmentation preserves short clips and splits long clips on pauses")
    func fullPassAudioSegmentation() {
        // Short 4 s clip stays a single segment.
        let short = [Float](repeating: 0.1, count: 16_000 * 4)
        let shortRanges = TinyASRModel.segmentAudioForFullPass(short)
        #expect(shortRanges == [0..<short.count])

        // 16 s clip with a 0.5 s silence pause at 6.0 s splits cleanly inside the pause.
        var long = [Float](repeating: 0.12, count: 16_000 * 16)
        let pauseStart = 16_000 * 6
        let pauseEnd = pauseStart + 8_000
        for i in pauseStart..<pauseEnd { long[i] = 0 }
        let longRanges = TinyASRModel.segmentAudioForFullPass(long)
        #expect(longRanges.count >= 2)
        #expect(longRanges.first?.lowerBound == 0)
        #expect(longRanges.last?.upperBound == long.count)
        let firstCut = longRanges[0].upperBound
        #expect(firstCut >= pauseStart && firstCut <= pauseEnd)
    }
}
