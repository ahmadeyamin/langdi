import Darwin
import Foundation
import zlib

public enum ModelManagerError: LocalizedError, Sendable {
    case downloadFailed(String)
    case decompressionFailed(String)
    case invalidPack(String)
    case insufficientDiskSpace(String)

    public var errorDescription: String? {
        switch self {
        case let .downloadFailed(msg): "Model download failed: \(msg)"
        case let .decompressionFailed(msg): "Failed to unpack model: \(msg)"
        case let .invalidPack(msg): "Invalid model pack: \(msg)"
        case let .insufficientDiskSpace(msg): msg
        }
    }
}

public struct HelperModelPaths: Equatable, Sendable {
    public let vadPath: String
    public let lidPath: String?
    public let paraPath: String?
}

/// Manages downloadable `.tzf` language packs inside
/// `~/Library/Application Support/Langdi/models` while reading tiny helper models
/// (`silero_vad.onnx`, `tinylid.bin`, `tinypar.tpar`) from the minimal app bundle.
public final class ModelManager: @unchecked Sendable {
    public let storageDirectory: URL
    private let fileManager = FileManager.default
    private let lock = NSLock()
    private var inFlightDownloads: [String: InFlightDownload] = [:]

    private final class InFlightDownload: @unchecked Sendable {
        var task: URLSessionDownloadTask?
        var isCancelled = false
        var waiters: [UUID: (onProgress: @Sendable (Double) -> Void, continuation: CheckedContinuation<URL, Error>)] = [:]
        var lastProgress: Double = 0
    }

    public init(customDirectory: URL? = nil) {
        if let customDirectory {
            self.storageDirectory = customDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.storageDirectory = appSupport.appendingPathComponent("Langdi/models", isDirectory: true)
        }
        try? fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
    }

    public func resolveHelperPaths() -> HelperModelPaths? {
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("models").path)
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent()
        candidates.append(exeDir.appendingPathComponent("models").path)
        candidates.append(exeDir.appendingPathComponent("../Resources/models").standardized.path)
        candidates.append(exeDir.appendingPathComponent("../../../models").standardized.path)
        candidates.append(fileManager.currentDirectoryPath + "/models")
        candidates.append(storageDirectory.path)

        for dir in candidates {
            let vad = "\(dir)/silero_vad.onnx"
            if fileManager.fileExists(atPath: vad) {
                let lid = "\(dir)/tinylid.bin"
                let para = "\(dir)/tinypar.tpar"
                return HelperModelPaths(
                    vadPath: vad,
                    lidPath: fileManager.fileExists(atPath: lid) ? lid : nil,
                    paraPath: fileManager.fileExists(atPath: para) ? para : nil
                )
            }
        }
        return nil
    }

    /// `storageDirectory` is the single source of truth for downloaded packs.
    public func localURL(for packID: String) -> URL {
        storageDirectory.appendingPathComponent("\(packID).tzf")
    }

    public func isInstalled(packID: String) -> Bool {
        let url = localURL(for: packID)
        return (try? Self.validateTZFFile(at: url)) != nil
    }

    public func installedPackIDs() -> Set<String> {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: storageDirectory.path) else {
            return []
        }
        var result = Set<String>()
        for entry in entries where entry.hasSuffix(".tzf") {
            let id = String(entry.dropLast(4))
            guard ModelCatalog.pack(id: id) != nil else { continue }
            if (try? Self.validateTZFFile(at: localURL(for: id))) != nil {
                result.insert(id)
            }
        }
        return result
    }

    public func installedDiskBytes() -> Int64 {
        guard let entries = try? fileManager.contentsOfDirectory(atPath: storageDirectory.path) else {
            return 0
        }
        var total: Int64 = 0
        for entry in entries where entry.hasSuffix(".tzf") {
            let path = storageDirectory.appendingPathComponent(entry).path
            if let attrs = try? fileManager.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }

    public func deletePack(id: String) throws {
        cancelDownload(packID: id)
        let url = localURL(for: id)
        if fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    public func cancelDownload(packID: String) {
        let entry: InFlightDownload?
        let waiters: [CheckedContinuation<URL, Error>]
        lock.lock()
        entry = inFlightDownloads.removeValue(forKey: packID)
        if let entry {
            entry.isCancelled = true
            waiters = entry.waiters.values.map(\.continuation)
            entry.waiters.removeAll()
        } else {
            waiters = []
        }
        lock.unlock()

        entry?.task?.cancel()
        for continuation in waiters {
            continuation.resume(throwing: CancellationError())
        }
    }

    public func downloadPack(
        _ pack: ModelPack,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let destination = localURL(for: pack.id)
        if (try? Self.validateTZFFile(at: destination)) != nil {
            onProgress(1.0)
            return destination
        }

        try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        try checkDiskSpace(requiredBytes: max(100_000_000, pack.compressedBytes * 3))

        let waiterID = UUID()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var shouldStartNew = false
                let entry: InFlightDownload
                var initialProgress: Double = 0

                lock.lock()
                if let existing = inFlightDownloads[pack.id], !existing.isCancelled {
                    entry = existing
                    initialProgress = existing.lastProgress
                    existing.waiters[waiterID] = (onProgress, continuation)
                } else {
                    entry = InFlightDownload()
                    entry.waiters[waiterID] = (onProgress, continuation)
                    inFlightDownloads[pack.id] = entry
                    shouldStartNew = true
                }
                lock.unlock()

                onProgress(initialProgress)

                if shouldStartNew {
                    startDownloadPipeline(pack: pack, destination: destination, entry: entry)
                }
            }
        } onCancel: {
            self.cancelWaiter(packID: pack.id, waiterID: waiterID)
        }
    }

    private func cancelWaiter(packID: String, waiterID: UUID) {
        var waiterContinuation: CheckedContinuation<URL, Error>?
        var taskToCancel: URLSessionDownloadTask?

        lock.lock()
        if let entry = inFlightDownloads[packID] {
            waiterContinuation = entry.waiters.removeValue(forKey: waiterID)?.continuation
            if entry.waiters.isEmpty {
                entry.isCancelled = true
                inFlightDownloads.removeValue(forKey: packID)
                taskToCancel = entry.task
            }
        }
        lock.unlock()

        taskToCancel?.cancel()
        waiterContinuation?.resume(throwing: CancellationError())
    }

    private func broadcastProgress(packID: String, entry: InFlightDownload, progress: Double) {
        let callbacks: [@Sendable (Double) -> Void] = lock.withLock {
            guard inFlightDownloads[packID] === entry, !entry.isCancelled else { return [] }
            entry.lastProgress = progress
            return entry.waiters.values.map(\.onProgress)
        }
        for cb in callbacks {
            cb(progress)
        }
    }

    private func finishInFlight(packID: String, entry: InFlightDownload, result: Result<URL, Error>) {
        let waiters: [CheckedContinuation<URL, Error>] = lock.withLock {
            if inFlightDownloads[packID] === entry {
                inFlightDownloads.removeValue(forKey: packID)
            }
            let list = entry.waiters.values.map(\.continuation)
            entry.waiters.removeAll()
            return list
        }
        for continuation in waiters {
            continuation.resume(with: result)
        }
    }

    private func startDownloadPipeline(
        pack: ModelPack,
        destination: URL,
        entry: InFlightDownload
    ) {
        final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let expectedBytes: Int64
            let onProgress: @Sendable (Double) -> Void
            let onFinish: @Sendable (Result<URL, Error>) -> Void
            private let lock = NSLock()
            private var resumed = false
            private var lastReported: Double = -1

            init(
                expectedBytes: Int64,
                onProgress: @escaping @Sendable (Double) -> Void,
                onFinish: @escaping @Sendable (Result<URL, Error>) -> Void
            ) {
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
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                let denom = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
                guard denom > 0 else { return }
                let progress = min(0.94, max(0.0, Double(totalBytesWritten) / Double(denom) * 0.94))
                let shouldReport = lock.withLock { () -> Bool in
                    if progress - lastReported >= 0.01 || progress >= 0.94 {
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
                    finish(.failure(ModelManagerError.downloadFailed("HTTP \(http.statusCode)")))
                    return
                }
                let tempGZ = FileManager.default.temporaryDirectory
                    .appendingPathComponent("langdi-\(UUID().uuidString).tzf.gz")
                do {
                    try FileManager.default.moveItem(at: location, to: tempGZ)
                    finish(.success(tempGZ))
                } catch {
                    finish(.failure(error))
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    finish(.failure(error))
                }
            }
        }

        let delegate = DownloadDelegate(
            expectedBytes: pack.compressedBytes,
            onProgress: { [weak self] progress in
                self?.broadcastProgress(packID: pack.id, entry: entry, progress: progress)
            },
            onFinish: { [weak self] downloadResult in
                guard let self else { return }
                switch downloadResult {
                case let .failure(error):
                    self.finishInFlight(packID: pack.id, entry: entry, result: .failure(error))
                case let .success(tempGZURL):
                    // Run decompression and TZF verification off the URLSession delegate & cooperative pool.
                    DispatchQueue.global(qos: .utility).async {
                        defer { try? FileManager.default.removeItem(at: tempGZURL) }
                        if self.lock.withLock({ entry.isCancelled }) {
                            self.finishInFlight(packID: pack.id, entry: entry, result: .failure(CancellationError()))
                            return
                        }
                        self.broadcastProgress(packID: pack.id, entry: entry, progress: 0.95)
                        let tempUnpacked = self.storageDirectory
                            .appendingPathComponent(".\(pack.id).tmp-\(UUID().uuidString).tzf")
                        defer { try? FileManager.default.removeItem(at: tempUnpacked) }

                        do {
                            try Self.gunzipStreaming(from: tempGZURL, to: tempUnpacked) {
                                self.lock.withLock { entry.isCancelled }
                            }
                            try Self.validateTZFFile(at: tempUnpacked)
                            try Self.atomicInstall(from: tempUnpacked, to: destination)
                            self.broadcastProgress(packID: pack.id, entry: entry, progress: 1.0)
                            self.finishInFlight(packID: pack.id, entry: entry, result: .success(destination))
                        } catch {
                            self.finishInFlight(packID: pack.id, entry: entry, result: .failure(error))
                        }
                    }
                }
            }
        )

        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: pack.downloadURL)

        let cancelledEarly = lock.withLock { () -> Bool in
            if entry.isCancelled { return true }
            entry.task = task
            return false
        }
        if cancelledEarly {
            session.invalidateAndCancel()
            return
        }

        task.resume()
        session.finishTasksAndInvalidate()
    }

    private func checkDiskSpace(requiredBytes: Int64) throws {
        guard let values = try? storageDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return
        }
        if available < requiredBytes {
            let needMB = Int((Double(requiredBytes) / (1024 * 1024)).rounded(.up))
            let availMB = Int(Double(available) / (1024 * 1024))
            throw ModelManagerError.insufficientDiskSpace(
                "Not enough free disk space to download model (need ~\(needMB) MB, \(availMB) MB available)."
            )
        }
    }

    private static func atomicInstall(from tempURL: URL, to destinationURL: URL) throws {
        let rc = tempURL.path.withCString { src in
            destinationURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        if rc != 0 {
            let err = String(cString: strerror(errno))
            throw ModelManagerError.decompressionFailed("Could not install model file: \(err)")
        }
    }

    /// Validates that an unpacked `.tzf` model file has a valid TinyASR header (`TZF1`..`TZF7`)
    /// and a plausible non-trivial size.
    public static func validateTZFFile(at url: URL) throws {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size >= 4_096 else {
            throw ModelManagerError.invalidPack("Model file is missing or unexpectedly small.")
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ModelManagerError.invalidPack("Could not read model header.")
        }
        defer { try? handle.close() }
        guard let magicData = try? handle.read(upToCount: 4), magicData.count == 4 else {
            throw ModelManagerError.invalidPack("Could not read model magic bytes.")
        }
        let validMagics: Set<[UInt8]> = [
            Array("TZF1".utf8), Array("TZF2".utf8), Array("TZF3".utf8),
            Array("TZF4".utf8), Array("TZF5".utf8), Array("TZF6".utf8), Array("TZF7".utf8)
        ]
        guard validMagics.contains(Array(magicData)) else {
            throw ModelManagerError.invalidPack("Downloaded file is not a valid TinyASR (.tzf) model.")
        }
    }

    /// Streams `.tzf.gz` decompression via system `zlib` with constant 64 KB RAM overhead.
    /// Rejects non-gzip transparent passthrough (e.g., captive-portal HTML), truncated streams,
    /// and CRC32 mismatches.
    public static func gunzipStreaming(
        from sourceURL: URL,
        to destinationURL: URL,
        isCancelled: (() -> Bool)? = nil
    ) throws {
        guard let gz = sourceURL.path.withCString({ gzopen($0, "rb") }) else {
            throw ModelManagerError.decompressionFailed("Could not open downloaded gzip file.")
        }
        var gzClosed = false
        defer {
            if !gzClosed {
                _ = gzclose(gz)
            }
        }

        let fd = destinationURL.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        }
        guard fd >= 0 else {
            throw ModelManagerError.decompressionFailed("Could not create destination model file.")
        }
        defer { _ = Darwin.close(fd) }

        let bufferSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        var totalWritten: Int64 = 0
        var checkedGzipHeader = false

        while true {
            if isCancelled?() == true || Task.isCancelled {
                throw CancellationError()
            }

            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return gzread(gz, base, UInt32(bufferSize))
            }

            if !checkedGzipHeader {
                checkedGzipHeader = true
                // Reject zlib transparent mode (non-gzip payload such as captive portal HTML).
                if gzdirect(gz) != 0 {
                    throw ModelManagerError.decompressionFailed("Downloaded file is not a valid gzip archive.")
                }
            }

            if bytesRead > 0 {
                try buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    let target = Int(bytesRead)
                    while written < target {
                        let n = Darwin.write(fd, base.advanced(by: written), target - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            let msg = String(cString: strerror(errno))
                            throw ModelManagerError.decompressionFailed("Disk write failed: \(msg)")
                        }
                        written += n
                    }
                }
                totalWritten += Int64(bytesRead)
            } else if bytesRead == 0 {
                var errNum: Int32 = 0
                let errPtr = gzerror(gz, &errNum)
                if errNum != Z_OK && errNum != Z_STREAM_END {
                    let msg = errPtr.map { String(cString: $0) } ?? "zlib error \(errNum)"
                    throw ModelManagerError.decompressionFailed(msg)
                }
                if gzeof(gz) == 0 {
                    throw ModelManagerError.decompressionFailed("Gzip stream ended unexpectedly.")
                }
                break
            } else {
                var errNum: Int32 = 0
                let msg = gzerror(gz, &errNum).map { String(cString: $0) } ?? "zlib error \(errNum)"
                throw ModelManagerError.decompressionFailed(msg)
            }
        }

        gzClosed = true
        let closeStatus = gzclose(gz)
        if closeStatus != Z_OK {
            throw ModelManagerError.decompressionFailed("Gzip integrity verification failed (code \(closeStatus)).")
        }

        if totalWritten < 1024 {
            throw ModelManagerError.decompressionFailed("Unpacked file was unexpectedly small.")
        }
    }
}
