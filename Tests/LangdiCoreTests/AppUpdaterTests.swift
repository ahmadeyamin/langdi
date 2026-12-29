// SPDX-License-Identifier: GPL-3.0-or-later

import CryptoKit
import Foundation
import Testing
@testable import LangdiCore

@Suite("AppUpdater & UpdateSecurity")
struct AppUpdaterTests {
    @Test("SemanticVersion parses tags, build metadata, and compares precedence accurately")
    func semanticVersionParsingAndComparison() throws {
        let v010 = try #require(SemanticVersion(parsing: "0.1.0"))
        let v010Tag = try #require(SemanticVersion(parsing: "v0.1.0"))
        let v020 = try #require(SemanticVersion(parsing: "v0.2.0"))
        let v100Beta1 = try #require(SemanticVersion(parsing: "1.0.0-beta.1"))
        let v100Beta2 = try #require(SemanticVersion(parsing: "1.0.0-beta.2"))
        let v100Beta10 = try #require(SemanticVersion(parsing: "1.0.0-beta.10"))
        let v100 = try #require(SemanticVersion(parsing: "v1.0.0+20261229"))
        let vShort = try #require(SemanticVersion(parsing: "1.2"))

        #expect(v010 == v010Tag)
        #expect(v010 < v020)
        #expect(v020 < v100Beta1)
        #expect(v100Beta1 < v100Beta2)
        #expect(v100Beta2 < v100Beta10)
        #expect(v100Beta10 < v100)
        #expect(vShort.major == 1 && vShort.minor == 2 && vShort.patch == 0)

        #expect(SemanticVersion(parsing: "") == nil)
        #expect(SemanticVersion(parsing: "release-1") == nil)
        #expect(SemanticVersion(parsing: "1.2.3.4") == nil)
        #expect(SemanticVersion(parsing: "1.2.-1") == nil)
        #expect(SemanticVersion(parsing: "1.2.3-") == nil)
    }

    @Test("Repository slug validation accepts clean owner/repo and rejects unsafe or placeholder values")
    func repositorySlugValidation() {
        #expect(UpdateSecurity.validatedRepositorySlug("eyamin/langdi") == "eyamin/langdi")
        #expect(UpdateSecurity.validatedRepositorySlug("my-org/Langdi.mac_v2") == "my-org/Langdi.mac_v2")
        #expect(UpdateSecurity.validatedRepositorySlug("  eyamin/langdi \n") == "eyamin/langdi")

        #expect(UpdateSecurity.validatedRepositorySlug(nil) == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("OWNER/REPO") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("your-org/langdi") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("https://github.com/a/b") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("a/b/c") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("../evil") == nil)
        #expect(UpdateSecurity.validatedRepositorySlug("owner/repo?foo=bar") == nil)
    }

    @Test("URL validation enforces HTTPS and GitHub host allowlist")
    func urlSecurityValidation() throws {
        #expect(UpdateSecurity.isAllowedAPIURL(try #require(URL(string: "https://api.github.com/repos/a/b/releases/latest"))))
        #expect(!UpdateSecurity.isAllowedAPIURL(try #require(URL(string: "http://api.github.com/repos/a/b/releases/latest"))))
        #expect(!UpdateSecurity.isAllowedAPIURL(try #require(URL(string: "https://evil.example.com/repos/a/b/releases/latest"))))

        #expect(UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "https://github.com/a/b/releases/download/v1.0.0/Langdi.app.zip"))))
        #expect(UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123"))))
        #expect(UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "https://release-assets.githubusercontent.com/file.zip"))))
        #expect(!UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "http://github.com/a/b/releases/download/v1.0.0/Langdi.app.zip"))))
        #expect(!UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "https://evil.com/Langdi.app.zip"))))
        #expect(!UpdateSecurity.isAllowedDownloadURL(try #require(URL(string: "https://user:pass@github.com/a/b/file.zip"))))
    }

    @Test("Checksum parser matches shasum output and streaming SHA-256 handles multi-chunk files")
    func checksumParsingAndHashing() throws {
        // 192 KB payload exercises multiple 64 KB streaming chunks.
        let payload = Data((0..<(192 * 1024)).map { UInt8(($0 * 31) & 0xFF) })
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("langdi-sha-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        try payload.write(to: tmpFile)

        let actualHash = try UpdateSecurity.computeFileSHA256(at: tmpFile)
        let expected = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        #expect(actualHash == expected)

        let checksumsText = """
        # Langdi release checksums
        0000000000000000000000000000000000000000000000000000000000000000  Langdi-0.2.0-arm64.dmg
        \(actualHash.uppercased())  *dist/Langdi-0.2.0-arm64.app.zip
        """
        #expect(UpdateSecurity.expectedSHA256(for: "Langdi-0.2.0-arm64.app.zip", in: checksumsText) == actualHash)
        #expect(UpdateSecurity.expectedSHA256(for: "missing.zip", in: checksumsText) == nil)
    }

    @Test("Zip-slip archive path validator blocks traversal and absolute paths")
    func zipSlipValidation() {
        #expect(UpdateSecurity.validateArchiveEntryPaths([
            "Langdi.app/",
            "Langdi.app/Contents/Info.plist",
            "Langdi.app/Contents/MacOS/Langdi"
        ]))

        #expect(!UpdateSecurity.validateArchiveEntryPaths([]))
        #expect(!UpdateSecurity.validateArchiveEntryPaths(["../evil.app/Contents/MacOS/Langdi"]))
        #expect(!UpdateSecurity.validateArchiveEntryPaths(["Langdi.app/../../etc/passwd"]))
        #expect(!UpdateSecurity.validateArchiveEntryPaths(["/Applications/Langdi.app"]))
        #expect(!UpdateSecurity.validateArchiveEntryPaths(["Langdi.app\\Contents\\Info.plist"]))
    }

    @Test("GitHub release parser selects arm64 .app.zip and checksums.txt while rejecting drafts and unsafe hosts")
    func githubReleaseParserSelection() throws {
        let json = """
        {
          "tag_name": "v0.2.0",
          "body": "## What's New\\n- Native auto-updater",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/example/langdi/releases/tag/v0.2.0",
          "assets": [
            {
              "name": "Langdi-0.2.0-x86_64.app.zip",
              "size": 10000000,
              "browser_download_url": "https://github.com/example/langdi/releases/download/v0.2.0/Langdi-0.2.0-x86_64.app.zip"
            },
            {
              "name": "Langdi-0.2.0-arm64.dmg",
              "size": 10500000,
              "browser_download_url": "https://github.com/example/langdi/releases/download/v0.2.0/Langdi-0.2.0-arm64.dmg"
            },
            {
              "name": "Langdi-0.2.0-arm64.app.zip",
              "size": 10200000,
              "browser_download_url": "https://github.com/example/langdi/releases/download/v0.2.0/Langdi-0.2.0-arm64.app.zip"
            },
            {
              "name": "checksums.txt",
              "size": 256,
              "browser_download_url": "https://github.com/example/langdi/releases/download/v0.2.0/checksums.txt"
            }
          ]
        }
        """

        let parsed = try GitHubReleaseParser.parseRelease(from: Data(json.utf8))
        #expect(parsed.version == SemanticVersion(parsing: "0.2.0"))
        #expect(parsed.release.version == "0.2.0")
        #expect(parsed.release.assetName == "Langdi-0.2.0-arm64.app.zip")
        #expect(parsed.release.checksumsURL?.lastPathComponent == "checksums.txt")
        #expect(parsed.release.releaseNotes.contains("Native auto-updater"))

        let prereleaseJSON = json.replacingOccurrences(of: "\"prerelease\": false", with: "\"prerelease\": true")
        #expect(throws: GitHubReleaseParser.ParseError.draftOrPrerelease) {
            _ = try GitHubReleaseParser.parseRelease(from: Data(prereleaseJSON.utf8))
        }

        let unsafeHostJSON = json.replacingOccurrences(
            of: "https://github.com/example/langdi/releases/download/v0.2.0/Langdi-0.2.0-arm64.app.zip",
            with: "https://evil.example.com/Langdi-0.2.0-arm64.app.zip"
        )
        #expect(throws: GitHubReleaseParser.ParseError.noCompatibleAsset) {
            _ = try GitHubReleaseParser.parseRelease(from: Data(unsafeHostJSON.utf8))
        }
    }

    @Test("System version compatibility and self-replace writability checks behave accurately")
    func systemVersionAndSelfReplaceChecks() {
        let os15_2 = OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 0)
        #expect(UpdateSecurity.isSystemVersion(os15_2, compatibleWithMinimum: "15.0"))
        #expect(UpdateSecurity.isSystemVersion(os15_2, compatibleWithMinimum: "15.2"))
        #expect(!UpdateSecurity.isSystemVersion(os15_2, compatibleWithMinimum: "15.3"))
        #expect(!UpdateSecurity.isSystemVersion(os15_2, compatibleWithMinimum: "16.0"))

        #expect(!UpdateSecurity.canSelfReplaceBundle(at: URL(fileURLWithPath: "/Volumes/Langdi/Langdi.app")))
        #expect(!UpdateSecurity.canSelfReplaceBundle(at: URL(fileURLWithPath: "/private/var/folders/xx/AppTranslocation/abc/d/Langdi.app")))
        #expect(!UpdateSecurity.canSelfReplaceBundle(at: URL(fileURLWithPath: "/tmp/langdi-cli")))
    }

    @Test("Unconfigured AppUpdater stays cleanly in .unconfigured state")
    @MainActor
    func unconfiguredUpdaterState() async {
        let updater = AppUpdater(
            repository: nil,
            currentVersion: "0.1.0",
            bundleURL: URL(fileURLWithPath: "/tmp/Langdi.app")
        )
        #expect(updater.configuredRepository == nil)
        #expect(updater.state == .unconfigured)
        #expect(!updater.isUpdateAvailable)

        await updater.checkForUpdates(userInitiated: true)
        #expect(updater.state == .unconfigured)
    }
}
