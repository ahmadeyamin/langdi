// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CryptoKit
import Foundation
import Observation
import Security

/// Metadata describing an available Langdi update from GitHub Releases.
public struct UpdateRelease: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let releaseNotes: String
    public let releasePageURL: URL
    public let assetName: String
    public let assetDownloadURL: URL
    public let assetSizeBytes: Int64?
    public let checksumsURL: URL?

    public init(
        version: String,
        tagName: String,
        releaseNotes: String,
        releasePageURL: URL,
        assetName: String,
        assetDownloadURL: URL,
        assetSizeBytes: Int64?,
        checksumsURL: URL?
    ) {
        self.version = version
        self.tagName = tagName
        self.releaseNotes = releaseNotes
        self.releasePageURL = releasePageURL
        self.assetName = assetName
        self.assetDownloadURL = assetDownloadURL
        self.assetSizeBytes = assetSizeBytes
        self.checksumsURL = checksumsURL
    }
}

/// Lifecycle state of the native macOS in-app updater.
public enum UpdateState: Equatable, Sendable {
    case idle
    case unconfigured
    case checking
    case upToDate
    case available(UpdateRelease)
    case downloading(UpdateRelease, progress: Double)
    case verifying(UpdateRelease)
    case readyToInstall(UpdateRelease, stagedAppURL: URL, canSelfReplace: Bool)
    case installing(UpdateRelease)
    case failed(String, fallbackURL: URL?)
}

/// SemVer 2.0.0 parser & comparator (handles optional leading `v`/`V`, pre-release, and `+build`).
public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public var description: String {
        let core = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? core : "\(core)-\(prerelease.joined(separator: "."))"
    }

    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // Strip build metadata (+...) per SemVer 2.0.0.
        let withoutBuild = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        guard !withoutBuild.isEmpty else { return nil }

        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreString = String(parts[0])
        let coreSegments = coreString.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(coreSegments.count) else { return nil }

        var nums: [Int] = []
        for seg in coreSegments {
            guard !seg.isEmpty, seg.allSatisfy(\.isASCII), seg.allSatisfy(\.isNumber),
                  let val = Int(seg), val >= 0 else {
                return nil
            }
            nums.append(val)
        }

        var pre: [String] = []
        if parts.count == 2 {
            let preString = String(parts[1])
            guard !preString.isEmpty else { return nil }
            let ids = preString.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.contains(where: \.isEmpty) else { return nil }
            pre = ids
        }

        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums.count == 3 ? nums[2] : 0
        self.prerelease = pre
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // Stable release > pre-release.
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = min(lhs.prerelease.count, rhs.prerelease.count)
        for idx in 0..<count {
            let a = lhs.prerelease[idx]
            let b = rhs.prerelease[idx]
            if a == b { continue }
            let aNum = Int(a)
            let bNum = Int(b)
            switch (aNum, bNum) {
            case let (ai?, bi?):
                return ai < bi
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Pure security & parsing helpers used by `AppUpdater` (unit-tested directly).
public enum UpdateSecurity: Sendable {
    public static let infoPlistRepositoryKey = "LangdiGitHubRepository"
    public static let expectedDefaultBundleIdentifier = "com.langdi.app"
    public static let maxChecksumFileBytes = 64 * 1024
    public static let maxAssetDownloadBytes: Int64 = 512 * 1024 * 1024

    public static let allowedDownloadHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
        "codeload.github.com"
    ]

    /// Validates an `owner/repo` slug from `Info.plist`. Rejects placeholders and path traversal.
    public static func validatedRepositorySlug(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let owner = String(parts[0])
        let repo = String(parts[1])
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        for part in [owner, repo] {
            guard !part.isEmpty,
                  part.count <= 100,
                  part != ".",
                  part != "..",
                  !part.contains(".."),
                  part.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
                return nil
            }
        }
        // Reject obvious unconfigured template placeholders.
        let lower = trimmed.lowercased()
        if lower == "owner/repo" || lower == "your-org/langdi" || lower == "your-username/langdi" {
            return nil
        }
        return "\(owner)/\(repo)"
    }

    public static func isAllowedAPIURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              host == "api.github.com" else {
            return false
        }
        return true
    }

    public static func isAllowedReleasePageURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              host == "github.com" else {
            return false
        }
        return true
    }

    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              allowedDownloadHosts.contains(host) else {
            return false
        }
        return true
    }

    /// Parses standard `shasum -a 256` / `sha256sum` output to locate the expected hex digest for `assetName`.
    public static func expectedSHA256(for assetName: String, in checksumsText: String) -> String? {
        let targetName = URL(fileURLWithPath: assetName).lastPathComponent
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")

        for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let tokens = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count == 2 else { continue }

            let hash = String(tokens[0])
            guard hash.count == 64, hash.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
                continue
            }

            var fileToken = String(tokens[1]).trimmingCharacters(in: .whitespaces)
            if fileToken.hasPrefix("*") {
                fileToken.removeFirst()
            }
            let fileBase = URL(fileURLWithPath: fileToken).lastPathComponent
            if fileToken == assetName || fileBase == targetName {
                return hash.lowercased()
            }
        }
        return nil
    }

    /// Streams SHA-256 over a file in 64 KB chunks (~64 KB RAM overhead).
    public static func computeFileSHA256(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Rejects zip-slip traversal paths (absolute paths, `..` segments, NUL bytes, backslashes).
    public static func validateArchiveEntryPaths(_ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        for rawPath in paths {
            if rawPath.isEmpty || rawPath.contains("\0") || rawPath.contains("\\") {
                return false
            }
            if rawPath.hasPrefix("/") {
                return false
            }
            let components = rawPath.split(separator: "/", omittingEmptySubsequences: false)
            if components.contains("..") {
                return false
            }
        }
        return true
    }

    /// Checks whether a macOS version string (e.g. `"15.0"` or `"15.2.1"`) is supported on `currentOS`.
    public static func isSystemVersion(
        _ currentOS: OperatingSystemVersion,
        compatibleWithMinimum minimumString: String?
    ) -> Bool {
        guard let minimumString, !minimumString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let parts = minimumString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".")
            .compactMap { Int($0) }
        guard !parts.isEmpty else { return true }
        let reqMajor = parts[0]
        let reqMinor = parts.count > 1 ? parts[1] : 0
        let reqPatch = parts.count > 2 ? parts[2] : 0

        if currentOS.majorVersion != reqMajor { return currentOS.majorVersion > reqMajor }
        if currentOS.minorVersion != reqMinor { return currentOS.minorVersion > reqMinor }
        return currentOS.patchVersion >= reqPatch
    }

    /// Determines whether `bundleURL` is a real `.app` bundle on a writable volume (not DMG / AppTranslocation).
    public static func canSelfReplaceBundle(at bundleURL: URL, fileManager: FileManager = .default) -> Bool {
        guard bundleURL.pathExtension == "app" else { return false }
        let resolvedPath = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedPath.hasPrefix("/Volumes/") || resolvedPath.contains("/AppTranslocation/") {
            return false
        }
        let parentPath = bundleURL.deletingLastPathComponent().path
        return fileManager.isWritableFile(atPath: resolvedPath)
            && fileManager.isWritableFile(atPath: parentPath)
    }

    /// Reads the Apple `TeamIdentifier` from a code-signed bundle via Security framework.
    /// Returns `nil` for ad-hoc or unsigned bundles.
    public static func teamIdentifier(forBundleAt url: URL) -> String? {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else { return nil }

        var infoCF: CFDictionary?
        let copyStatus = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard copyStatus == errSecSuccess,
              let info = infoCF as? [String: Any],
              let team = info[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else {
            return nil
        }
        return team
    }
}

/// Decodes GitHub Releases API JSON and selects the safest macOS arm64 release artifact.
public enum GitHubReleaseParser: Sendable {
    struct APIRelease: Decodable {
        let tagName: String
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let htmlURL: String
        let assets: [APIAsset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case draft
            case prerelease
            case htmlURL = "html_url"
            case assets
        }
    }

    struct APIAsset: Decodable {
        let name: String
        let size: Int64?
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadURL = "browser_download_url"
        }
    }

    public enum ParseError: LocalizedError, Equatable, Sendable {
        case invalidJSON
        case draftOrPrerelease
        case invalidTagVersion(String)
        case invalidReleasePageURL
        case noCompatibleAsset

        public var errorDescription: String? {
            switch self {
            case .invalidJSON:
                "Could not read release information from GitHub."
            case .draftOrPrerelease:
                "Latest release is a draft or pre-release."
            case let .invalidTagVersion(tag):
                "Release tag '\(tag)' is not a valid semantic version."
            case .invalidReleasePageURL:
                "Release page URL failed security validation."
            case .noCompatibleAsset:
                "No compatible Apple Silicon macOS .zip update was found in the latest release."
            }
        }
    }

    public static func parseRelease(from data: Data) throws -> (release: UpdateRelease, version: SemanticVersion) {
        let decoded: APIRelease
        do {
            decoded = try JSONDecoder().decode(APIRelease.self, from: data)
        } catch {
            throw ParseError.invalidJSON
        }

        guard !decoded.draft, !decoded.prerelease else {
            throw ParseError.draftOrPrerelease
        }
        guard let semver = SemanticVersion(parsing: decoded.tagName) else {
            throw ParseError.invalidTagVersion(decoded.tagName)
        }
        guard let pageURL = URL(string: decoded.htmlURL),
              UpdateSecurity.isAllowedReleasePageURL(pageURL) else {
            throw ParseError.invalidReleasePageURL
        }

        let validAssets: [(asset: APIAsset, url: URL)] = decoded.assets.compactMap { asset in
            guard let url = URL(string: asset.browserDownloadURL),
                  UpdateSecurity.isAllowedDownloadURL(url) else {
                return nil
            }
            return (asset, url)
        }

        guard let selected = selectBestMacZipAsset(from: validAssets) else {
            throw ParseError.noCompatibleAsset
        }

        let checksums = validAssets.first { entry in
            let lower = entry.asset.name.lowercased()
            return lower == "checksums.txt" || lower == "sha256sums.txt" || lower == "sha256sums"
        }

        let release = UpdateRelease(
            version: semver.description,
            tagName: decoded.tagName,
            releaseNotes: (decoded.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            releasePageURL: pageURL,
            assetName: selected.asset.name,
            assetDownloadURL: selected.url,
            assetSizeBytes: selected.asset.size,
            checksumsURL: checksums?.url
        )
        return (release, semver)
    }

    private static func selectBestMacZipAsset(
        from assets: [(asset: APIAsset, url: URL)]
    ) -> (asset: APIAsset, url: URL)? {
        let excludedTokens = ["x86_64", "amd64", "intel", "linux", "windows", "win32", "win64", "source"]
        let candidates = assets.filter { entry in
            let lower = entry.asset.name.lowercased()
            guard lower.hasSuffix(".zip") else { return false }
            return !excludedTokens.contains(where: { lower.contains($0) })
        }

        func score(_ name: String) -> Int {
            let lower = name.lowercased()
            var s = 0
            if lower.hasSuffix(".app.zip") { s += 40 }
            if lower.contains("arm64") || lower.contains("aarch64") || lower.contains("apple-silicon") { s += 30 }
            if lower.contains("langdi") { s += 10 }
            if lower.contains("macos") || lower.contains("darwin") { s += 5 }
            return s
        }

        return candidates.max { score($0.asset.name) < score($1.asset.name) }
    }
}

private enum UpdaterError: LocalizedError {
    case httpError(Int, String)
    case insecureRedirect(String)
    case downloadTooLarge
    case checksumFileTooLarge
    case checksumMissingEntry(String)
    case checksumMismatch(expected: String, actual: String)
    case unsafeArchiveEntries
    case unpackFailed(String)
    case appBundleNotFound
    case symlinkEscapeDetected
    case invalidBundleInfo(String)
    case bundleIdentifierMismatch(expected: String, actual: String)
    case versionDowngrade(expected: String, actual: String)
    case unsupportedMacOSVersion(String)
    case codeSignatureInvalid(String)
    case teamIdentifierMismatch
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case let .httpError(code, detail):
            "Update server returned HTTP \(code)\(detail.isEmpty ? "" : " (\(detail))")."
        case let .insecureRedirect(host):
            "Blocked redirect to untrusted update host (\(host))."
        case .downloadTooLarge:
            "Update archive exceeds maximum allowed size."
        case .checksumFileTooLarge:
            "Release checksums file is unexpectedly large."
        case let .checksumMissingEntry(asset):
            "Release checksums.txt does not contain a SHA-256 entry for \(asset)."
        case let .checksumMismatch(expected, actual):
            "SHA-256 checksum mismatch (expected \(expected.prefix(12))…, got \(actual.prefix(12))…)."
        case .unsafeArchiveEntries:
            "Update archive contains unsafe file paths and was rejected."
        case let .unpackFailed(msg):
            "Failed to unpack update archive: \(msg)"
        case .appBundleNotFound:
            "No Langdi.app bundle was found inside the downloaded archive."
        case .symlinkEscapeDetected:
            "Update archive contains symbolic links escaping the staging folder."
        case let .invalidBundleInfo(msg):
            "Downloaded app metadata is invalid: \(msg)"
        case let .bundleIdentifierMismatch(expected, actual):
            "Bundle identifier mismatch (expected \(expected), got \(actual))."
        case let .versionDowngrade(expected, actual):
            "Downloaded app version (\(actual)) is older than advertised release (\(expected))."
        case let .unsupportedMacOSVersion(minOS):
            "This update requires macOS \(minOS) or newer."
        case let .codeSignatureInvalid(detail):
            "Code signature verification failed\(detail.isEmpty ? "" : ": \(detail)")."
        case .teamIdentifierMismatch:
            "Update signing identity does not match the currently installed Langdi app."
        case let .installFailed(msg):
            "Could not install update automatically: \(msg)"
        }
    }
}

/// URLSession delegate enforcing HTTPS + GitHub host allowlist on every redirect.
private final class StrictRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateSecurity.isAllowedDownloadURL(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

/// Streaming download delegate with strict redirect checking and throttled progress reporting.
private final class UpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let expectedBytes: Int64?
    private let onProgress: @Sendable (Double) -> Void
    private let onFinish: @Sendable (Result<URL, Error>) -> Void
    private let lock = NSLock()
    private var resumed = false
    private var lastReported: Double = -1
    private var blockedRedirectHost: String?

    init(
        destinationURL: URL,
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void,
        onFinish: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        self.destinationURL = destinationURL
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        onFinish(result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let url = request.url, UpdateSecurity.isAllowedDownloadURL(url) else {
            let host = request.url?.host ?? request.url?.scheme ?? "unknown"
            lock.withLock { blockedRedirectHost = host }
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > UpdateSecurity.maxAssetDownloadBytes {
            downloadTask.cancel()
            finish(.failure(UpdaterError.downloadTooLarge))
            return
        }
        let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (expectedBytes ?? 0)
        guard denom > 0 else { return }
        let progress = min(0.99, max(0.0, Double(totalBytesWritten) / Double(denom)))
        let shouldReport = lock.withLock { () -> Bool in
            if progress - lastReported >= 0.01 || progress >= 0.99 {
                lastReported = progress
                return true
            }
            return false
        }
        if shouldReport {
            onProgress(progress)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(.failure(UpdaterError.httpError(http.statusCode, "")))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)
            finish(.success(destinationURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let blocked = lock.withLock({ blockedRedirectHost }) {
            finish(.failure(UpdaterError.insecureRedirect(blocked)))
            return
        }
        if let error {
            finish(.failure(error))
        }
    }
}

/// Zero-dependency, native macOS in-app auto-updater backed by GitHub Releases.
@MainActor
@Observable
public final class AppUpdater {
    public private(set) var state: UpdateState

    public var currentVersion: String {
        resolvedCurrentVersion
    }

    public var configuredRepository: String? {
        resolvedRepository
    }

    public var isUpdateAvailable: Bool {
        switch state {
        case .available, .downloading, .verifying, .readyToInstall, .installing:
            true
        case .idle, .unconfigured, .checking, .upToDate, .failed:
            false
        }
    }

    private let resolvedRepository: String?
    private let resolvedCurrentVersion: String
    private let currentBundleURL: URL
    private let currentBundleIdentifier: String
    private let userDefaults: UserDefaults

    private var activeDownloadTask: URLSessionDownloadTask?
    private var activeDownloadSwiftTask: Task<Void, Never>?
    private var backgroundCheckTask: Task<Void, Never>?
    private var stagingRootURL: URL?

    private static let lastBackgroundCheckKey = "com.langdi.app.updater.lastBackgroundCheck"
    private static let backgroundCheckInterval: TimeInterval = 24 * 60 * 60
    private static let initialBackgroundDelaySeconds: UInt64 = 10

    public init() {
        let info = Bundle.main.infoDictionary
        let rawRepo = info?[UpdateSecurity.infoPlistRepositoryKey] as? String
        let validatedRepo = UpdateSecurity.validatedRepositorySlug(rawRepo)
        let rawVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        self.resolvedRepository = validatedRepo
        self.resolvedCurrentVersion = (rawVersion?.isEmpty == false ? rawVersion : nil) ?? "0.1.0"
        self.currentBundleURL = Bundle.main.bundleURL
        self.currentBundleIdentifier = Bundle.main.bundleIdentifier ?? UpdateSecurity.expectedDefaultBundleIdentifier
        self.userDefaults = .standard
        self.state = validatedRepo == nil ? .unconfigured : .idle
    }

    internal init(
        repository: String?,
        currentVersion: String,
        bundleURL: URL,
        bundleIdentifier: String = UpdateSecurity.expectedDefaultBundleIdentifier,
        userDefaults: UserDefaults = .standard
    ) {
        let validatedRepo = UpdateSecurity.validatedRepositorySlug(repository)
        self.resolvedRepository = validatedRepo
        self.resolvedCurrentVersion = currentVersion
        self.currentBundleURL = bundleURL
        self.currentBundleIdentifier = bundleIdentifier
        self.userDefaults = userDefaults
        self.state = validatedRepo == nil ? .unconfigured : .idle
    }

    /// Checks GitHub Releases API for a newer version.
    public func checkForUpdates(userInitiated: Bool) async {
        guard let repo = resolvedRepository else {
            state = .unconfigured
            return
        }

        switch state {
        case .checking, .downloading, .verifying, .installing:
            return
        case .available where !userInitiated,
             .readyToInstall where !userInitiated,
             .upToDate where !userInitiated:
            return
        case .readyToInstall:
            cleanupStagingDirectory()
        default:
            break
        }

        let fallbackReleasesURL = URL(string: "https://github.com/\(repo)/releases")
        guard let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest"),
              UpdateSecurity.isAllowedAPIURL(apiURL) else {
            state = .failed("Invalid update repository configuration.", fallbackURL: fallbackReleasesURL)
            return
        }

        state = .checking
        userDefaults.set(Date().timeIntervalSince1970, forKey: Self.lastBackgroundCheckKey)

        do {
            var request = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            request.setValue("Langdi/\(resolvedCurrentVersion)", forHTTPHeaderField: "User-Agent")

            let (data, response) = try await Self.fetchDataStrictly(request: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdaterError.httpError(0, "Invalid response")
            }

            if http.statusCode == 404 {
                state = .upToDate
                return
            }
            if http.statusCode == 403 || http.statusCode == 429 {
                let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining")
                if remaining == "0" || http.statusCode == 429 {
                    if userInitiated {
                        state = .failed(
                            "GitHub API rate limit reached. Try again later or check Releases directly.",
                            fallbackURL: fallbackReleasesURL
                        )
                    } else {
                        state = .idle
                    }
                    return
                }
            }
            guard (200...299).contains(http.statusCode) else {
                throw UpdaterError.httpError(http.statusCode, "")
            }

            let (release, remoteVersion) = try GitHubReleaseParser.parseRelease(from: data)
            let localVersion = SemanticVersion(parsing: resolvedCurrentVersion)

            if let localVersion, remoteVersion <= localVersion {
                state = .upToDate
            } else {
                state = .available(release)
            }
        } catch is CancellationError {
            state = .idle
        } catch {
            if userInitiated {
                state = .failed(error.localizedDescription, fallbackURL: fallbackReleasesURL)
            } else {
                // Background checks fail silently so offline users are never bothered.
                state = .idle
            }
        }
    }

    /// Schedules a gentle, throttled background check (delayed 10s post-launch, at most once per 24h).
    public func scheduleBackgroundCheckIfEnabled(_ enabled: Bool) {
        backgroundCheckTask?.cancel()
        backgroundCheckTask = nil

        guard enabled, resolvedRepository != nil else { return }

        let now = Date().timeIntervalSince1970
        let lastCheck = userDefaults.double(forKey: Self.lastBackgroundCheckKey)
        let elapsed = now - lastCheck
        let delaySeconds: UInt64
        if lastCheck > 0 && elapsed < Self.backgroundCheckInterval {
            let remaining = max(Double(Self.initialBackgroundDelaySeconds), Self.backgroundCheckInterval - elapsed)
            delaySeconds = UInt64(remaining.rounded(.up))
        } else {
            delaySeconds = Self.initialBackgroundDelaySeconds
        }

        backgroundCheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, let self else { return }
            await self.checkForUpdates(userInitiated: false)
        }
    }

    /// Downloads, SHA-256 verifies, safely unpacks, and code-sign validates the available release.
    public func downloadUpdate() async {
        guard case let .available(release) = state else {
            return
        }

        guard UpdateSecurity.isAllowedDownloadURL(release.assetDownloadURL) else {
            state = .failed("Release download URL failed security validation.", fallbackURL: release.releasePageURL)
            return
        }

        cleanupStagingDirectory()
        let workDir: URL
        do {
            workDir = try Self.makePrivateStagingDirectory()
            stagingRootURL = workDir
        } catch {
            state = .failed("Could not create temporary staging folder.", fallbackURL: release.releasePageURL)
            return
        }

        let archiveURL = workDir.appendingPathComponent("update.zip")
        state = .downloading(release, progress: 0.0)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.performDownload(
                    from: release.assetDownloadURL,
                    to: archiveURL,
                    expectedBytes: release.assetSizeBytes
                ) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(release, progress: progress)
                    }
                }

                try Task.checkCancellation()
                self.state = .verifying(release)

                let currentBundle = self.currentBundleURL
                let expectedBundleID = self.currentBundleIdentifier
                let stagedAppURL = try await Task.detached(priority: .userInitiated) {
                    try await Self.verifyAndUnpackArchive(
                        archiveURL: archiveURL,
                        workDir: workDir,
                        release: release,
                        expectedBundleID: expectedBundleID,
                        installedBundleURL: currentBundle
                    )
                }.value

                try Task.checkCancellation()
                let canSelfReplace = UpdateSecurity.canSelfReplaceBundle(at: currentBundle)
                self.state = .readyToInstall(
                    release,
                    stagedAppURL: stagedAppURL,
                    canSelfReplace: canSelfReplace
                )
            } catch is CancellationError {
                self.cleanupStagingDirectory()
                if case .downloading = self.state {
                    self.state = .available(release)
                } else if case .verifying = self.state {
                    self.state = .available(release)
                }
            } catch let urlErr as URLError where urlErr.code == .cancelled {
                self.cleanupStagingDirectory()
                self.state = .available(release)
            } catch {
                self.cleanupStagingDirectory()
                self.state = .failed(error.localizedDescription, fallbackURL: release.releasePageURL)
            }
        }

        activeDownloadSwiftTask = task
        await task.value
        activeDownloadSwiftTask = nil
        activeDownloadTask = nil
    }

    public func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        activeDownloadSwiftTask?.cancel()
        activeDownloadSwiftTask = nil
        cleanupStagingDirectory()

        switch state {
        case let .downloading(release, _), let .verifying(release):
            state = .available(release)
        default:
            break
        }
    }

    /// Atomically swaps and relaunches the verified app if writable, or reveals the verified copy in `~/Downloads`.
    public func installDownloadedUpdate() async {
        guard case let .readyToInstall(release, stagedAppURL, canSelfReplace) = state else {
            return
        }

        guard FileManager.default.fileExists(atPath: stagedAppURL.path) else {
            state = .failed("Staged update is no longer available. Please download again.", fallbackURL: release.releasePageURL)
            return
        }

        if !canSelfReplace {
            revealVerifiedUpdateInDownloads(stagedAppURL: stagedAppURL, release: release)
            return
        }

        state = .installing(release)

        let fm = FileManager.default
        let targetAppURL = currentBundleURL.resolvingSymlinksInPath().standardizedFileURL
        let parentDir = targetAppURL.deletingLastPathComponent()
        let token = UUID().uuidString
        let sameVolumeStaged = parentDir.appendingPathComponent(".Langdi.update-\(token).app")
        let backupApp = parentDir.appendingPathComponent(".Langdi.backup-\(token).app")

        do {
            try fm.moveItem(at: stagedAppURL, to: sameVolumeStaged)
        } catch {
            // If moving onto the target volume fails (e.g., permissions changed), fall back gracefully.
            revealVerifiedUpdateInDownloads(stagedAppURL: stagedAppURL, release: release)
            return
        }

        let cleanupPath = stagingRootURL?.path ?? ""
        // Clear ownership so cleanup does not race the detached helper.
        stagingRootURL = nil

        do {
            try Self.launchDetachedSwapHelper(
                parentPID: ProcessInfo.processInfo.processIdentifier,
                targetPath: targetAppURL.path,
                backupPath: backupApp.path,
                stagedPath: sameVolumeStaged.path,
                cleanupPath: cleanupPath
            )
            NSApplication.shared.terminate(nil)
        } catch {
            try? fm.removeItem(at: sameVolumeStaged)
            state = .failed(error.localizedDescription, fallbackURL: release.releasePageURL)
        }
    }

    public func openReleasePage() {
        let url: URL?
        switch state {
        case let .available(rel),
             let .downloading(rel, _),
             let .verifying(rel),
             let .readyToInstall(rel, _, _),
             let .installing(rel):
            url = rel.releasePageURL
        case let .failed(_, fallback):
            url = fallback
        case .idle, .unconfigured, .checking, .upToDate:
            url = resolvedRepository.flatMap { URL(string: "https://github.com/\($0)/releases") }
        }
        guard let url, UpdateSecurity.isAllowedReleasePageURL(url) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Private Helpers

    private func revealVerifiedUpdateInDownloads(stagedAppURL: URL, release: UpdateRelease) {
        let fm = FileManager.default
        let downloadsDir = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        var destination = downloadsDir.appendingPathComponent("Langdi-\(release.version).app")
        if fm.fileExists(atPath: destination.path) {
            destination = downloadsDir.appendingPathComponent("Langdi-\(release.version)-\(UUID().uuidString.prefix(6)).app")
        }

        do {
            try fm.moveItem(at: stagedAppURL, to: destination)
            cleanupStagingDirectory()
            NSWorkspace.shared.activateFileViewerSelecting([destination])
            state = .failed(
                "Langdi cannot replace itself in its current location. The verified update was saved to Downloads — drag it into Applications.",
                fallbackURL: release.releasePageURL
            )
        } catch {
            state = .failed(
                "Langdi cannot replace itself here (\(error.localizedDescription)). Download the update from GitHub Releases.",
                fallbackURL: release.releasePageURL
            )
        }
    }

    private func cleanupStagingDirectory() {
        if let dir = stagingRootURL {
            try? FileManager.default.removeItem(at: dir)
            stagingRootURL = nil
        }
    }

    private func performDownload(
        from url: URL,
        to destinationURL: URL,
        expectedBytes: Int64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let box = DownloadTaskBox()
        try await withTaskCancellationHandler {
            let _: URL = try await withCheckedThrowingContinuation { continuation in
                let delegate = UpdateDownloadDelegate(
                    destinationURL: destinationURL,
                    expectedBytes: expectedBytes,
                    onProgress: onProgress
                ) { result in
                    continuation.resume(with: result)
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 600
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                var request = URLRequest(url: url)
                request.setValue("Langdi/\(self.resolvedCurrentVersion)", forHTTPHeaderField: "User-Agent")
                let downloadTask = session.downloadTask(with: request)
                box.set(downloadTask)
                Task { @MainActor [weak self] in
                    self?.activeDownloadTask = downloadTask
                }
                downloadTask.resume()
                session.finishTasksAndInvalidate()
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func fetchDataStrictly(request: URLRequest) async throws -> (Data, URLResponse) {
        let delegate = StrictRedirectDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await session.data(for: request)
    }

    private static func makePrivateStagingDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("langdi-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        return dir
    }

    private static func verifyAndUnpackArchive(
        archiveURL: URL,
        workDir: URL,
        release: UpdateRelease,
        expectedBundleID: String,
        installedBundleURL: URL
    ) async throws -> URL {
        // 1. Verify SHA-256 against release checksums.txt whenever present.
        if let checksumsURL = release.checksumsURL {
            guard UpdateSecurity.isAllowedDownloadURL(checksumsURL) else {
                throw UpdaterError.insecureRedirect(checksumsURL.host ?? "unknown")
            }
            var req = URLRequest(url: checksumsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("Langdi-Updater", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await fetchDataStrictly(request: req)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw UpdaterError.httpError(http.statusCode, "checksums")
            }
            guard data.count <= UpdateSecurity.maxChecksumFileBytes else {
                throw UpdaterError.checksumFileTooLarge
            }
            let text = String(decoding: data, as: UTF8.self)
            guard let expectedHash = UpdateSecurity.expectedSHA256(for: release.assetName, in: text) else {
                throw UpdaterError.checksumMissingEntry(release.assetName)
            }
            let actualHash = try UpdateSecurity.computeFileSHA256(at: archiveURL)
            guard actualHash == expectedHash else {
                throw UpdaterError.checksumMismatch(expected: expectedHash, actual: actualHash)
            }
        }

        // 2. Inspect archive entry paths before extraction (zip-slip guard).
        let listResult = try runProcess(executable: "/usr/bin/unzip", arguments: ["-Z1", archiveURL.path])
        guard listResult.exitCode == 0 else {
            throw UpdaterError.unpackFailed(listResult.stderr.isEmpty ? "Corrupt zip archive" : listResult.stderr)
        }
        let entries = listResult.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        guard UpdateSecurity.validateArchiveEntryPaths(entries) else {
            throw UpdaterError.unsafeArchiveEntries
        }

        // 3. Extract safely with macOS `ditto` into an isolated private directory.
        let unpackDir = workDir.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(
            at: unpackDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        let dittoResult = try runProcess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", archiveURL.path, unpackDir.path]
        )
        guard dittoResult.exitCode == 0 else {
            throw UpdaterError.unpackFailed(dittoResult.stderr)
        }

        // 4. Verify no symlinks escape unpackDir.
        try verifyNoEscapingSymlinks(inside: unpackDir)

        // 5. Locate the unpacked `.app` bundle.
        let topLevel = try FileManager.default.contentsOfDirectory(
            at: unpackDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let appBundles = topLevel.filter { $0.pathExtension == "app" && $0.lastPathComponent != "__MACOSX" }
        guard appBundles.count == 1, let stagedApp = appBundles.first else {
            throw UpdaterError.appBundleNotFound
        }

        // 6. Validate Info.plist metadata (bundle ID, executable, non-downgrade version, min macOS).
        let plistURL = stagedApp.appendingPathComponent("Contents/Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw UpdaterError.invalidBundleInfo("Missing or unreadable Info.plist")
        }

        guard let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw UpdaterError.invalidBundleInfo("Missing CFBundleIdentifier")
        }
        guard bundleID == expectedBundleID else {
            throw UpdaterError.bundleIdentifierMismatch(expected: expectedBundleID, actual: bundleID)
        }

        guard let executableName = plist["CFBundleExecutable"] as? String,
              !executableName.isEmpty,
              !executableName.contains("/"),
              executableName != "..",
              executableName != "." else {
            throw UpdaterError.invalidBundleInfo("Invalid CFBundleExecutable")
        }
        let execURL = stagedApp.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard FileManager.default.isExecutableFile(atPath: execURL.path) else {
            throw UpdaterError.invalidBundleInfo("Executable binary missing inside app bundle")
        }

        guard let appVersionStr = plist["CFBundleShortVersionString"] as? String,
              let stagedSemVer = SemanticVersion(parsing: appVersionStr) else {
            throw UpdaterError.invalidBundleInfo("Invalid CFBundleShortVersionString")
        }
        if let expectedSemVer = SemanticVersion(parsing: release.version), stagedSemVer < expectedSemVer {
            throw UpdaterError.versionDowngrade(expected: release.version, actual: appVersionStr)
        }

        let minOS = plist["LSMinimumSystemVersion"] as? String
        if !UpdateSecurity.isSystemVersion(ProcessInfo.processInfo.operatingSystemVersion, compatibleWithMinimum: minOS) {
            throw UpdaterError.unsupportedMacOSVersion(minOS ?? "unknown")
        }

        // 7. Verify code signature + TeamIdentifier continuity.
        let signResult = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", stagedApp.path]
        )
        guard signResult.exitCode == 0 else {
            throw UpdaterError.codeSignatureInvalid(signResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        if let installedTeam = UpdateSecurity.teamIdentifier(forBundleAt: installedBundleURL) {
            let stagedTeam = UpdateSecurity.teamIdentifier(forBundleAt: stagedApp)
            guard stagedTeam == installedTeam else {
                throw UpdaterError.teamIdentifierMismatch
            }
        }

        return stagedApp
    }

    private static func verifyNoEscapingSymlinks(inside root: URL) throws {
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else {
            return
        }
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                if let rawDest = try? FileManager.default.destinationOfSymbolicLink(atPath: itemURL.path) {
                    if rawDest.hasPrefix("/") {
                        throw UpdaterError.symlinkEscapeDetected
                    }
                    let combined = itemURL.deletingLastPathComponent()
                        .appendingPathComponent(rawDest)
                        .standardizedFileURL.path
                    if combined != resolvedRoot && !combined.hasPrefix(prefix) {
                        throw UpdaterError.symlinkEscapeDetected
                    }
                }
                let targetPath = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
                if targetPath != resolvedRoot && !targetPath.hasPrefix(prefix) {
                    throw UpdaterError.symlinkEscapeDetected
                }
            }
        }
    }

    private static func runProcess(
        executable: String,
        arguments: [String]
    ) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    /// Spawns a detached helper with a fixed literal shell script and argv-only parameters (zero shell injection).
    private static func launchDetachedSwapHelper(
        parentPID: Int32,
        targetPath: String,
        backupPath: String,
        stagedPath: String,
        cleanupPath: String
    ) throws {
        let helperScript = """
        trap '' HUP
        pid="$1"
        target="$2"
        backup="$3"
        staged="$4"
        cleanup="$5"
        i=0
        while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 150 ]; do
          sleep 0.1
          i=$((i + 1))
        done
        if ! mv "$target" "$backup"; then
          rm -rf "$staged" "$cleanup"
          exit 1
        fi
        if ! mv "$staged" "$target"; then
          mv "$backup" "$target" 2>/dev/null || true
          rm -rf "$staged" "$cleanup"
          exit 1
        fi
        rm -rf "$backup" "$cleanup"
        /usr/bin/open -n "$target"
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            helperScript,
            "langdi-updater",
            String(parentPID),
            targetPath,
            backupPath,
            stagedPath,
            cleanupPath
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

private final class DownloadTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false

    func set(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let t = task
        lock.unlock()
        t?.cancel()
    }
}
