import Foundation
import Testing
import zlib
@testable import LangdiCore

@Suite("ModelCatalog & ModelManager")
struct ModelCatalogTests {
    @Test("Resolves preferred packs for English and Bengali")
    func preferredPackResolution() {
        #expect(ModelCatalog.preferredPack(for: "en")?.id == "en-ru-uk")
        #expect(ModelCatalog.preferredPack(for: "bn")?.id == "bn")
        #expect(ModelCatalog.preferredPack(for: "ja")?.id == "ja")
        #expect(ModelCatalog.preferredPack(for: "hi")?.id == "hi-mr-ur")
        #expect(ModelCatalog.preferredPack(for: "ku-Sorani")?.id == "ku")
    }

    @Test("Prefers already-installed pack over higher-priority uninstalled pack")
    func prefersInstalledPack() {
        let installed: Set<String> = ["en-es-it-pt", "gu-bn-pa-si-or-as"]
        #expect(ModelCatalog.preferredPack(for: "en", installedIDs: installed)?.id == "en-es-it-pt")
        #expect(ModelCatalog.preferredPack(for: "bn", installedIDs: installed)?.id == "gu-bn-pa-si-or-as")
    }

    @Test("Catalog includes all 38 HuggingFace packs and unique candidate CSV")
    func catalogIntegrity() {
        #expect(ModelCatalog.packs.count == 38)
        let csvItems = ModelCatalog.allCandidateLanguageCSV.split(separator: ",")
        #expect(csvItems.count >= 74)
        #expect(csvItems.contains("en"))
        #expect(csvItems.contains("bn"))
    }

    @Test("Streaming gunzip unpacks gzipped payload accurately")
    func gunzipRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory
        let gzURL = tmp.appendingPathComponent("langdi-test-\(UUID().uuidString).gz")
        let outURL = tmp.appendingPathComponent("langdi-test-\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: gzURL)
            try? FileManager.default.removeItem(at: outURL)
        }

        let payload = Data((0..<4096).map { UInt8($0 % 251) })
        let gz = gzURL.path.withCString { gzopen($0, "wb") }
        try #require(gz != nil)
        payload.withUnsafeBytes { raw in
            _ = gzwrite(gz, raw.baseAddress, UInt32(raw.count))
        }
        gzclose(gz)

        try ModelManager.gunzipStreaming(from: gzURL, to: outURL)
        let restored = try Data(contentsOf: outURL)
        #expect(restored == payload)
    }
}
