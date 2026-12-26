import Foundation
import Darwin

struct CloudDownloadProgress: Sendable, Equatable {
    var bytesDownloaded: Int64
    var totalBytes: Int64?
    var bytesPerSecond: Double

    var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesDownloaded) / Double(totalBytes), 0), 1)
    }
}

private final class DownloadProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var totalBytes: Int64?
    private var bytesDownloaded: Int64 = 0
    private var samples: [(Date, Int64)]
    private var lastEmitTime: Date = .distantPast
    private let onProgress: (@Sendable (CloudDownloadProgress) -> Void)?

    init(totalBytes: Int64?, onProgress: (@Sendable (CloudDownloadProgress) -> Void)?) {
        self.totalBytes = totalBytes
        self.onProgress = onProgress
        self.samples = [(Date(), 0)]
    }

    func setTotalBytes(_ total: Int64?) {
        guard let total, total > 0 else { return }
        lock.lock()
        totalBytes = total
        lock.unlock()
    }

    func add(bytes: Int64) {
        guard bytes != 0 else { return }
        let now = Date()
        var snapshot: CloudDownloadProgress?
        lock.lock()
        bytesDownloaded = max(bytesDownloaded + bytes, 0)
        samples.append((now, bytesDownloaded))
        let cutoff = now.addingTimeInterval(-1.5)
        while samples.count >= 2 && samples[1].0 <= cutoff {
            samples.removeFirst()
        }
        if now.timeIntervalSince(lastEmitTime) >= 0.12 {
            lastEmitTime = now
            let speed = computeSpeedLocked(now: now)
            snapshot = CloudDownloadProgress(
                bytesDownloaded: bytesDownloaded,
                totalBytes: totalBytes,
                bytesPerSecond: speed
            )
        }
        lock.unlock()
        if let snapshot {
            onProgress?(snapshot)
        }
    }

    func finish() {
        let now = Date()
        lock.lock()
        let speed = computeSpeedLocked(now: now)
        let snapshot = CloudDownloadProgress(
            bytesDownloaded: bytesDownloaded,
            totalBytes: totalBytes,
            bytesPerSecond: speed
        )
        lastEmitTime = now
        lock.unlock()
        onProgress?(snapshot)
    }

    private func computeSpeedLocked(now: Date) -> Double {
        guard let first = samples.first else { return 0 }
        let dt = max(now.timeIntervalSince(first.0), 0.05)
        let db = max(bytesDownloaded - first.1, 0)
        return Double(db) / dt
    }
}

private final class ProgressBroadcaster: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (CloudDownloadProgress) -> Void] = [:]
    private var latest: CloudDownloadProgress?

    func register(id: UUID, handler: (@Sendable (CloudDownloadProgress) -> Void)?) {
        guard let handler else { return }
        let snapshot: CloudDownloadProgress? = lock.withLock {
            handlers[id] = handler
            return latest
        }
        if let snapshot {
            handler(snapshot)
        }
    }

    func remove(id: UUID) {
        lock.withLock {
            _ = handlers.removeValue(forKey: id)
        }
    }

    func removeAll() {
        lock.withLock {
            handlers.removeAll()
        }
    }

    func broadcast(_ progress: CloudDownloadProgress) {
        let targets: [@Sendable (CloudDownloadProgress) -> Void] = lock.withLock {
            latest = progress
            return Array(handlers.values)
        }
        for handler in targets {
            handler(progress)
        }
    }
}

/// LRU disk cache for resolved cloud audio streams, capped at 500 MB in `Caches/CloudAudio`.
actor CloudAudioCache {
    static let defaultMaxBytes: Int64 = 500 * 1024 * 1024
    static let streamingThresholdBytes: Int64 = 6 * 1024 * 1024
    static let chunkSizeBytes: Int64 = 4 * 1024 * 1024

    static let shared: CloudAudioCache = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return CloudAudioCache(directory: caches.appendingPathComponent("CloudAudio"))
    }()

    private static let supportedExtensions = ["m4a", "mp4", "flac", "mp3", "aac", "wav", "ogg", "opus", "webm", "aif", "aiff", "alac", "caf"]
    private static let supportedExtensionsSet = Set(supportedExtensions)
    private static let maxConcurrentChunks = 4

    /// Lock-protected O(1) index of cached audio files keyed by `Track.safeCacheStem(for:)`.
    /// Lazily scanned once from disk and updated on store, move, remove, and LRU eviction so
    /// synchronous UI queries (`hasCachedFileSync`) never hit `FileManager.contentsOfDirectory`.
    private final class CachedStemIndex: @unchecked Sendable {
        private let lock = NSLock()
        private let directory: URL
        private var didInitialScan = false
        private var cachedFilesByStem: [String: Set<String>] = [:]
        private var stemByFileName: [String: String] = [:]

        init(directory: URL) {
            self.directory = directory
        }

        func hasCachedFile(forStem stem: String) -> Bool {
            lock.withLock {
                ensureScannedLocked()
                guard let files = cachedFilesByStem[stem] else { return false }
                return !files.isEmpty
            }
        }

        func record(stem: String, fileName: String) {
            lock.withLock {
                ensureScannedLocked()
                insertLocked(stem: stem, fileName: fileName)
            }
        }

        /// Removes all indexed filenames for `stem` and returns them so the caller can unlink them.
        func removeAll(forStem stem: String) -> Set<String> {
            lock.withLock {
                ensureScannedLocked()
                guard let removed = cachedFilesByStem.removeValue(forKey: stem) else {
                    return []
                }
                for name in removed {
                    stemByFileName.removeValue(forKey: name)
                }
                return removed
            }
        }

        func removeFile(named fileName: String) {
            lock.withLock {
                ensureScannedLocked()
                let stem = stemByFileName.removeValue(forKey: fileName) ?? Self.stem(fromFileName: fileName)
                guard let stem, var files = cachedFilesByStem[stem] else { return }
                files.remove(fileName)
                if files.isEmpty {
                    cachedFilesByStem.removeValue(forKey: stem)
                } else {
                    cachedFilesByStem[stem] = files
                }
            }
        }

        private func ensureScannedLocked() {
            guard !didInitialScan else { return }
            didInitialScan = true
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return
            }
            for url in urls {
                let name = url.lastPathComponent
                if let stem = Self.stem(fromFileName: name) {
                    insertLocked(stem: stem, fileName: name)
                }
            }
        }

        private func insertLocked(stem: String, fileName: String) {
            var set = cachedFilesByStem[stem] ?? []
            set.insert(fileName)
            cachedFilesByStem[stem] = set
            stemByFileName[fileName] = stem
        }

        private static func stem(fromFileName fileName: String) -> String? {
            guard !fileName.isEmpty, !fileName.hasPrefix(".") else { return nil }
            let ext = (fileName as NSString).pathExtension.lowercased()
            guard CloudAudioCache.supportedExtensionsSet.contains(ext) else { return nil }
            let base = (fileName as NSString).deletingPathExtension
            guard !base.isEmpty else { return nil }
            if let sep = base.range(of: "__") {
                let prefix = String(base[..<sep.lowerBound])
                return prefix.isEmpty ? base : prefix
            }
            return base
        }
    }

    private final class InFlightEntry {
        let id = UUID()
        var task: Task<URL, Error>?
        var waiters: [UUID: CheckedContinuation<URL, Error>] = [:]
        let broadcaster = ProgressBroadcaster()
    }

    let directory: URL
    let maxBytes: Int64
    let usesCustomDownloader: Bool
    private let resolver: any CloudStreamResolving
    private let downloader: (@Sendable (URL, [String: String]) async throws -> (tempFile: URL, statusCode: Int, contentType: String?))?
    private let stemIndex: CachedStemIndex
    private var inFlight: [String: InFlightEntry] = [:]

    init(
        directory: URL,
        maxBytes: Int64 = CloudAudioCache.defaultMaxBytes,
        resolver: any CloudStreamResolving = LiveCloudService.shared,
        downloader: (@Sendable (URL, [String: String]) async throws -> (tempFile: URL, statusCode: Int, contentType: String?))? = nil
    ) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.resolver = resolver
        self.downloader = downloader
        self.usesCustomDownloader = downloader != nil
        self.stemIndex = CachedStemIndex(directory: directory)
    }

    // MARK: Public API

    nonisolated static func sanitizeQuality(_ qualityID: String?) -> String? {
        guard let raw = qualityID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let cleaned = raw
            .replacingOccurrences(of: #"[^A-Za-z0-9_-]+"#, with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.isEmpty ? nil : cleaned
    }

    private nonisolated static func inFlightKey(trackID: String, qualityID: String?) -> String {
        "\(trackID)|\(sanitizeQuality(qualityID) ?? "")"
    }

    func effectiveQualityID(
        for track: Track,
        root: LibraryRoot?,
        purpose: CloudStreamPurpose = .stream,
        overrideQualityID: String? = nil
    ) -> String? {
        resolver.effectiveQualityID(for: track, root: root, purpose: purpose, overrideQualityID: overrideQualityID)
    }

    func cachedURLIfPresent(for trackID: String, qualityID: String? = nil) -> URL? {
        for ext in Self.supportedExtensions {
            let candidate = fileURL(trackID: trackID, qualityID: qualityID, ext: ext)
            if FileManager.default.fileExists(atPath: candidate.path) {
                stemIndex.record(stem: Track.safeCacheStem(for: trackID), fileName: candidate.lastPathComponent)
                touch(candidate)
                return candidate
            }
        }
        return nil
    }

    nonisolated func hasCachedFileSync(for trackID: String) -> Bool {
        stemIndex.hasCachedFile(forStem: Track.safeCacheStem(for: trackID))
    }

    func resolveStream(
        track: Track,
        root: LibraryRoot?,
        purpose: CloudStreamPurpose = .stream,
        qualityID: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> CloudStreamResult {
        try Task.checkCancellation()
        let effectiveQuality = effectiveQualityID(for: track, root: root, purpose: purpose, overrideQualityID: qualityID)
        return try await resolver.resolveStream(
            track: track,
            root: root,
            purpose: purpose,
            qualityID: effectiveQuality,
            forceRefresh: forceRefresh
        )
    }

    func resolveAndCache(
        track: Track,
        root: LibraryRoot?,
        purpose: CloudStreamPurpose = .stream,
        qualityID: String? = nil,
        forceRefresh: Bool = false,
        onProgress: (@Sendable (CloudDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        let effectiveQuality = effectiveQualityID(for: track, root: root, purpose: purpose, overrideQualityID: qualityID)
        if forceRefresh {
            remove(trackID: track.id)
        } else if let cached = cachedURLIfPresent(for: track.id, qualityID: effectiveQuality) {
            return cached
        }

        let cacheKey = Self.inFlightKey(trackID: track.id, qualityID: effectiveQuality)
        let entry: InFlightEntry
        if let existing = inFlight[cacheKey] {
            entry = existing
        } else {
            let created = InFlightEntry()
            inFlight[cacheKey] = created
            let entryID = created.id
            let broadcaster = created.broadcaster
            created.task = Task<URL, Error> { [self] in
                do {
                    let url = try await self.performFetchAndStore(
                        track: track,
                        root: root,
                        purpose: purpose,
                        qualityID: effectiveQuality,
                        forceRefresh: forceRefresh,
                        onProgress: { progress in
                            broadcaster.broadcast(progress)
                        }
                    )
                    await self.finishInFlight(cacheKey: cacheKey, entryID: entryID, result: .success(url))
                    return url
                } catch {
                    await self.finishInFlight(cacheKey: cacheKey, entryID: entryID, result: .failure(error))
                    throw error
                }
            }
            entry = created
        }

        let entryID = entry.id
        let waiterID = UUID()
        let entryBroadcaster = entry.broadcaster

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    if entry.waiters.isEmpty {
                        entry.task?.cancel()
                        entryBroadcaster.removeAll()
                        if inFlight[cacheKey]?.id == entryID {
                            inFlight[cacheKey] = nil
                        }
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                entry.waiters[waiterID] = continuation
                entryBroadcaster.register(id: waiterID, handler: onProgress)
            }
        } onCancel: {
            entryBroadcaster.remove(id: waiterID)
            Task {
                await self.cancelWaiter(cacheKey: cacheKey, entryID: entryID, waiterID: waiterID)
            }
        }
    }

    func prefetch(track: Track, root: LibraryRoot?, purpose: CloudStreamPurpose = .stream) async {
        let effectiveQuality = effectiveQualityID(for: track, root: root, purpose: purpose, overrideQualityID: nil)
        let cacheKey = Self.inFlightKey(trackID: track.id, qualityID: effectiveQuality)
        guard track.isCloud, cachedURLIfPresent(for: track.id, qualityID: effectiveQuality) == nil, inFlight[cacheKey] == nil else { return }
        _ = try? await resolveAndCache(track: track, root: root, purpose: purpose, qualityID: effectiveQuality, forceRefresh: false)
    }

    func remove(trackID: String) {
        let stem = Track.safeCacheStem(for: trackID)
        let indexedFiles = stemIndex.removeAll(forStem: stem)
        for name in indexedFiles {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        for ext in Self.supportedExtensions {
            let candidate = fileURL(trackID: trackID, qualityID: nil, ext: ext)
            if !indexedFiles.contains(candidate.lastPathComponent) {
                try? FileManager.default.removeItem(at: candidate)
            }
        }
    }

    /// Writes `data` atomically into the cache and enforces the LRU size limit. Useful for tests too.
    @discardableResult
    func storeData(_ data: Data, for trackID: String, qualityID: String? = nil, fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        remove(trackID: trackID)
        let ext = sanitizeExtension(fileExtension)
        let destination = fileURL(trackID: trackID, qualityID: qualityID, ext: ext)
        let temp = directory.appendingPathComponent(".tmp-\(UUID().uuidString).\(ext)")
        try data.write(to: temp, options: .atomic)
        try FileManager.default.moveItem(at: temp, to: destination)
        stemIndex.record(stem: Track.safeCacheStem(for: trackID), fileName: destination.lastPathComponent)
        touch(destination)
        evictIfNeeded(protecting: destination)
        return destination
    }

    func totalCachedBytes() -> Int64 {
        cachedEntries().reduce(0) { $0 + $1.size }
    }

    // MARK: Waiter Management

    private func cancelWaiter(cacheKey: String, entryID: UUID, waiterID: UUID) {
        guard let entry = inFlight[cacheKey], entry.id == entryID else { return }
        entry.broadcaster.remove(id: waiterID)
        guard let continuation = entry.waiters.removeValue(forKey: waiterID) else {
            if entry.waiters.isEmpty {
                entry.task?.cancel()
                entry.broadcaster.removeAll()
                inFlight[cacheKey] = nil
            }
            return
        }
        continuation.resume(throwing: CancellationError())
        if entry.waiters.isEmpty {
            entry.task?.cancel()
            entry.broadcaster.removeAll()
            inFlight[cacheKey] = nil
        }
    }

    private func finishInFlight(cacheKey: String, entryID: UUID, result: Result<URL, Error>) {
        guard let entry = inFlight[cacheKey], entry.id == entryID else { return }
        inFlight[cacheKey] = nil
        entry.broadcaster.removeAll()
        let continuations = Array(entry.waiters.values)
        entry.waiters.removeAll()
        for continuation in continuations {
            continuation.resume(with: result)
        }
    }

    // MARK: Internal

    private func performFetchAndStore(
        track: Track,
        root: LibraryRoot?,
        purpose: CloudStreamPurpose,
        qualityID: String?,
        forceRefresh: Bool,
        onProgress: (@Sendable (CloudDownloadProgress) -> Void)?
    ) async throws -> URL {
        try Task.checkCancellation()
        var stream = try await resolver.resolveStream(
            track: track,
            root: root,
            purpose: purpose,
            qualityID: qualityID,
            forceRefresh: forceRefresh
        )
        var attempts = [stream.url] + stream.fallbackURLs
        var lastError: Error = CloudSourceError.noPlayableStream

        for attemptIndex in 0..<2 {
            try Task.checkCancellation()
            for candidateURL in attempts {
                try Task.checkCancellation()
                do {
                    let result: (tempFile: URL, statusCode: Int, contentType: String?)
                    if let customDownloader = downloader {
                        result = try await customDownloader(candidateURL, stream.headers)
                    } else {
                        result = try await Self.downloadSmart(
                            url: candidateURL,
                            headers: stream.headers,
                            contentLength: stream.contentLength,
                            onProgress: onProgress
                        )
                    }
                    defer { try? FileManager.default.removeItem(at: result.tempFile) }
                    try Task.checkCancellation()

                    if let ct = result.contentType?.lowercased(), ct.contains("text/html") {
                        throw CloudSourceError.noPlayableStream
                    }
                    guard (200..<300).contains(result.statusCode) else {
                        throw CloudSourceError.networkError(L10n.trNonisolated("Stream returned HTTP %@.", String(result.statusCode)))
                    }
                    let attrs = try FileManager.default.attributesOfItem(atPath: result.tempFile.path)
                    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                    guard size > 0 else {
                        throw CloudSourceError.noPlayableStream
                    }

                    return try moveTempFileIntoCache(
                        tempFile: result.tempFile,
                        trackID: track.id,
                        qualityID: qualityID,
                        fileExtension: stream.fileExtension
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled { throw CancellationError() }
                    lastError = error
                }
            }
            // If first pass failed (e.g. expired cached stream URL returning 403), force-refresh stream once.
            if attemptIndex == 0 && !forceRefresh && !Task.isCancelled {
                if let refreshed = try? await resolver.resolveStream(
                    track: track,
                    root: root,
                    purpose: purpose,
                    qualityID: qualityID,
                    forceRefresh: true
                ) {
                    stream = refreshed
                    attempts = [stream.url] + stream.fallbackURLs
                    continue
                }
            }
            break
        }
        throw lastError
    }

    private func moveTempFileIntoCache(tempFile: URL, trackID: String, qualityID: String?, fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        remove(trackID: trackID)
        let sniffedExt = AudioHeaderParser.detectFormat(url: tempFile)?.fileExtension
        let ext = sanitizeExtension(sniffedExt ?? fileExtension)
        let destination = fileURL(trackID: trackID, qualityID: qualityID, ext: ext)
        let staged = directory.appendingPathComponent(".tmp-\(UUID().uuidString).\(ext)")
        if (try? FileManager.default.moveItem(at: tempFile, to: staged)) == nil {
            try FileManager.default.copyItem(at: tempFile, to: staged)
        }
        do {
            try FileManager.default.moveItem(at: staged, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        stemIndex.record(stem: Track.safeCacheStem(for: trackID), fileName: destination.lastPathComponent)
        touch(destination)
        evictIfNeeded(protecting: destination)
        return destination
    }

    private nonisolated func fileURL(trackID: String, qualityID: String? = nil, ext: String) -> URL {
        let stem = Track.safeCacheStem(for: trackID)
        if let cleanQ = Self.sanitizeQuality(qualityID) {
            return directory.appendingPathComponent("\(stem)__\(cleanQ).\(ext)")
        }
        return directory.appendingPathComponent("\(stem).\(ext)")
    }

    private func sanitizeExtension(_ ext: String) -> String {
        let lower = ext.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return Self.supportedExtensions.contains(lower) ? lower : "m4a"
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private struct CacheEntry {
        let url: URL
        let size: Int64
        let modified: Date
    }

    private func cachedEntries() -> [CacheEntry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls.compactMap { url -> CacheEntry? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { return nil }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            return CacheEntry(url: url, size: size, modified: modified)
        }
    }

    func evictIfNeeded(protecting protectedURL: URL? = nil) {
        var entries = cachedEntries()
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }

        // Oldest modification date first (LRU).
        entries.sort { $0.modified < $1.modified }
        let protectedPath = protectedURL?.standardizedFileURL.path
        for entry in entries {
            guard total > maxBytes else { break }
            if let protectedPath, entry.url.standardizedFileURL.path == protectedPath { continue }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                total -= entry.size
                stemIndex.removeFile(named: entry.url.lastPathComponent)
            }
        }
    }

    // MARK: Smart Parallel / Streaming Downloader

    private nonisolated static func downloadSmart(
        url: URL,
        headers: [String: String],
        contentLength: Int64?,
        onProgress: (@Sendable (CloudDownloadProgress) -> Void)?
    ) async throws -> (tempFile: URL, statusCode: Int, contentType: String?) {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = maxConcurrentChunks + 2
        let session = URLSession(configuration: config)

        let meter = DownloadProgressMeter(totalBytes: contentLength, onProgress: onProgress)

        return try await withTaskCancellationHandler {
            defer { session.invalidateAndCancel() }
            try Task.checkCancellation()

            if let contentLength, contentLength > chunkSizeBytes {
                let result = try await downloadParallelChunks(
                    session: session,
                    url: url,
                    headers: headers,
                    totalLength: contentLength,
                    meter: meter
                )
                meter.finish()
                return result
            }

            let result = try await downloadStreaming(
                session: session,
                url: url,
                headers: headers,
                knownTotal: contentLength,
                meter: meter
            )
            meter.finish()
            return result
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private nonisolated static func downloadParallelChunks(
        session: URLSession,
        url: URL,
        headers: [String: String],
        totalLength: Int64,
        meter: DownloadProgressMeter
    ) async throws -> (tempFile: URL, statusCode: Int, contentType: String?) {
        let persistentTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("musico-dl-\(UUID().uuidString)")
        let fd = Darwin.open(persistentTemp.path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw CloudSourceError.networkError(String(cString: strerror(errno)))
        }

        var didClose = false
        func closeFD() {
            if !didClose {
                Darwin.close(fd)
                didClose = true
            }
        }
        defer { closeFD() }

        do {
            if Darwin.ftruncate(fd, off_t(totalLength)) != 0 {
                throw CloudSourceError.networkError(String(cString: strerror(errno)))
            }

            var resolvedContentType: String?
            var ranges: [(start: Int64, end: Int64)] = []
            var cursor: Int64 = 0
            while cursor < totalLength {
                let end = min(cursor + chunkSizeBytes - 1, totalLength - 1)
                ranges.append((cursor, end))
                cursor = end + 1
            }

            try await withThrowingTaskGroup(of: String?.self) { group in
                var nextIndex = 0
                let initialBatch = min(maxConcurrentChunks, ranges.count)
                for _ in 0..<initialBatch {
                    let range = ranges[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await downloadChunkWithRetry(
                            session: session,
                            url: url,
                            headers: headers,
                            start: range.start,
                            end: range.end,
                            fd: fd,
                            meter: meter
                        )
                    }
                }

                while let ct = try await group.next() {
                    if resolvedContentType == nil, let ct {
                        resolvedContentType = ct
                    }
                    if nextIndex < ranges.count {
                        try Task.checkCancellation()
                        let range = ranges[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            try await downloadChunkWithRetry(
                                session: session,
                                url: url,
                                headers: headers,
                                start: range.start,
                                end: range.end,
                                fd: fd,
                                meter: meter
                            )
                        }
                    }
                }
            }

            try Task.checkCancellation()
            closeFD()
            return (persistentTemp, 206, resolvedContentType)
        } catch {
            closeFD()
            try? FileManager.default.removeItem(at: persistentTemp)
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private final class ChunkWriteState: @unchecked Sendable {
        var statusCode: Int = 0
        var contentType: String?
        var localWritten: Int64 = 0
    }

    private nonisolated static func downloadChunkWithRetry(
        session: URLSession,
        url: URL,
        headers: [String: String],
        start: Int64,
        end: Int64,
        fd: Int32,
        meter: DownloadProgressMeter
    ) async throws -> String? {
        let expectedCount = end - start + 1

        for attempt in 0..<2 {
            try Task.checkCancellation()
            let state = ChunkWriteState()
            do {
                var req = URLRequest(url: url)
                for (key, value) in headers {
                    req.setValue(value, forHTTPHeaderField: key)
                }
                req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")

                _ = try await ChunkedURLSessionStream.stream(
                    request: req,
                    session: session,
                    onResponse: { http in
                        let contentType = http.value(forHTTPHeaderField: "Content-Type")
                        if let ct = contentType?.lowercased(), ct.contains("text/html") {
                            throw CloudSourceError.noPlayableStream
                        }
                        guard http.statusCode == 206 || (http.statusCode == 200 && start == 0) else {
                            if http.statusCode == 200 && start > 0 {
                                throw CloudSourceError.networkError("Server ignored Range header.")
                            }
                            throw CloudSourceError.networkError(L10n.trNonisolated("Stream returned HTTP %@.", String(http.statusCode)))
                        }
                        state.statusCode = http.statusCode
                        state.contentType = contentType
                        return true
                    },
                    onChunk: { chunk in
                        if Task.isCancelled { throw CancellationError() }
                        if state.statusCode == 200 {
                            let remaining = expectedCount - state.localWritten
                            if remaining <= 0 {
                                return false
                            }
                            let slice = Int64(chunk.count) > remaining ? chunk.prefix(Int(remaining)) : chunk
                            try pwriteAll(fd: fd, data: slice, offset: start + state.localWritten)
                            let delta = Int64(slice.count)
                            state.localWritten += delta
                            meter.add(bytes: delta)
                            return state.localWritten < expectedCount
                        } else {
                            try pwriteAll(fd: fd, data: chunk, offset: start + state.localWritten)
                            let delta = Int64(chunk.count)
                            state.localWritten += delta
                            meter.add(bytes: delta)
                            return true
                        }
                    }
                )
                return state.contentType
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                if state.localWritten > 0 {
                    meter.add(bytes: -state.localWritten)
                }
                if attempt == 0 {
                    continue
                }
                throw error
            }
        }
        throw CloudSourceError.noPlayableStream
    }

    private final class StreamingFileState: @unchecked Sendable {
        var statusCode: Int = 0
        var contentType: String?
        var tempURL: URL?
        var handle: FileHandle?

        func closeAndCleanup(deleteFile: Bool) {
            if let handle {
                try? handle.close()
                self.handle = nil
            }
            if deleteFile, let tempURL {
                try? FileManager.default.removeItem(at: tempURL)
                self.tempURL = nil
            }
        }
    }

    private nonisolated static func downloadStreaming(
        session: URLSession,
        url: URL,
        headers: [String: String],
        knownTotal: Int64?,
        meter: DownloadProgressMeter
    ) async throws -> (tempFile: URL, statusCode: Int, contentType: String?) {
        var req = URLRequest(url: url)
        for (key, value) in headers {
            req.setValue(value, forHTTPHeaderField: key)
        }

        let state = StreamingFileState()
        do {
            _ = try await ChunkedURLSessionStream.stream(
                request: req,
                session: session,
                onResponse: { http in
                    let contentType = http.value(forHTTPHeaderField: "Content-Type")
                    if let ct = contentType?.lowercased(), ct.contains("text/html") {
                        throw CloudSourceError.noPlayableStream
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        throw CloudSourceError.networkError(L10n.trNonisolated("Stream returned HTTP %@.", String(http.statusCode)))
                    }
                    if let total = parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range")) {
                        meter.setTotalBytes(total)
                    } else if knownTotal == nil, http.expectedContentLength > 0 {
                        meter.setTotalBytes(http.expectedContentLength)
                    }

                    let persistentTemp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("musico-dl-\(UUID().uuidString)")
                    guard FileManager.default.createFile(atPath: persistentTemp.path, contents: nil) else {
                        throw CloudSourceError.networkError("Could not create temporary download file.")
                    }
                    state.tempURL = persistentTemp
                    state.handle = try FileHandle(forWritingTo: persistentTemp)
                    state.statusCode = http.statusCode
                    state.contentType = contentType
                    return true
                },
                onChunk: { chunk in
                    if Task.isCancelled { throw CancellationError() }
                    guard let handle = state.handle else {
                        throw CloudSourceError.networkError("Temporary download file is not open.")
                    }
                    try handle.write(contentsOf: chunk)
                    meter.add(bytes: Int64(chunk.count))
                    return true
                }
            )

            guard let tempURL = state.tempURL else {
                throw CloudSourceError.networkError(L10n.trNonisolated("Invalid download response."))
            }
            state.closeAndCleanup(deleteFile: false)
            return (tempURL, state.statusCode, state.contentType)
        } catch {
            state.closeAndCleanup(deleteFile: true)
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private nonisolated static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let baseAddress = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let result = Darwin.pwrite(
                    fd,
                    baseAddress.advanced(by: written),
                    raw.count - written,
                    off_t(offset) + off_t(written)
                )
                if result < 0 {
                    if errno == EINTR { continue }
                    throw CloudSourceError.networkError(String(cString: strerror(errno)))
                }
                if result == 0 {
                    throw CloudSourceError.networkError("Short write to temporary file.")
                }
                written += result
            }
        }
    }

    private nonisolated static func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let totalPart = header[header.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard totalPart != "*", let total = Int64(totalPart), total > 0 else { return nil }
        return total
    }
}
