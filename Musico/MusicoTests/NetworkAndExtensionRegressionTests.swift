import Foundation
import XCTest
@testable import Musico

final class NetworkAndExtensionRegressionTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        StreamingCapTestURLProtocol.reset()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MusicoNetExtTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - 1. Streaming HTTP 8 MB Cap Abort

    func testStreamingHTTP8MBCapAbortsTaskEarlyAndReturnsExactCappedBody() async throws {
        let capBytes = JSExtensionRuntime.maxHTTPBodyBytes // 8 MB
        let totalStreamBytes = 16 * 1024 * 1024 // 16 MB (>12 MB)
        let chunkSize = 64 * 1024 // 64 KB chunks

        let tracker = StreamingCapTracker()
        StreamingCapTestURLProtocol.configure(
            totalBytes: totalStreamBytes,
            chunkSize: chunkSize,
            tracker: tracker
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingCapTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let transport = URLSessionCloudTransport(session: session)
        let url = URL(string: "https://streamcap.fixture.test/huge.bin")!
        let response = try await transport.rawRequest(URLRequest(url: url), maxBytes: capBytes)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.data.count, capBytes, "Buffered body must be capped at exact 8 MB")

        // Verify exact deterministic content at start, middle, and final byte of the 8 MB window.
        XCTAssertEqual(response.data.first, 0x2A)
        XCTAssertEqual(response.data[capBytes / 2], 0x2A)
        XCTAssertEqual(response.data.last, 0x2A)

        // Allow URLSession's cancel -> stopLoading callback to settle briefly.
        try await Task.sleep(for: .milliseconds(50))
        let stats = tracker.snapshot()
        XCTAssertTrue(stats.didStopLoading, "Underlying URLSessionDataTask should be cancelled at cap")
        XCTAssertLessThan(
            stats.bytesEmitted,
            totalStreamBytes,
            "Streaming cap should abort transmission before emitting the full 16 MB body (emitted \(stats.bytesEmitted))"
        )
        XCTAssertLessThanOrEqual(
            stats.bytesEmitted,
            capBytes + 1024 * 1024,
            "Aborted stream should stop promptly near 8 MB (emitted \(stats.bytesEmitted))"
        )
    }

    func testJSExtensionRuntimeEnforces8MBStreamingCapEndToEnd() async throws {
        let capBytes = JSExtensionRuntime.maxHTTPBodyBytes
        let totalStreamBytes = 14 * 1024 * 1024
        let tracker = StreamingCapTracker()
        StreamingCapTestURLProtocol.configure(
            totalBytes: totalStreamBytes,
            chunkSize: 64 * 1024,
            tracker: tracker
        )

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingCapTestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let script = """
        var manifest = {
          apiVersion: 1,
          id: 'com.test.streamcap',
          name: 'Stream Cap Test',
          version: '1.0.0',
          capabilities: ['playlist', 'stream'],
          urlPatterns: ['^https?://streamcap\\\\.fixture\\\\.test/'],
          permissions: { hosts: ['streamcap.fixture.test'] }
        };
        function canHandle(input) {
          return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'cap', kind: 'playlist' };
        }
        async function fetchCollection(ctx, req) {
          var res = await ctx.http.request({ url: 'https://streamcap.fixture.test/oversized' });
          return {
            remoteId: 'cap',
            title: 'len=' + res.text.length,
            tracks: [{ remoteTrackId: 't1', title: 'Track', durationSec: 10 }]
          };
        }
        async function resolveStream() {
          return { url: 'https://streamcap.fixture.test/a.mp3', fileExtension: 'mp3' };
        }
        module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
        """

        let manifest = try await JSExtensionRuntime.extractManifest(from: script)
        let runtime = JSExtensionRuntime(
            manifest: manifest,
            scriptSource: script,
            transport: URLSessionCloudTransport(session: session)
        )
        let page = try await runtime.fetchCollection(
            url: "https://streamcap.fixture.test/list",
            cookie: nil,
            cursor: nil
        )
        XCTAssertEqual(page.title, "len=\(capBytes)")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(tracker.snapshot().bytesEmitted, totalStreamBytes)
    }

    // MARK: - 2. Non-Blocking JS canHandle & Timeout

    @MainActor
    func testJSExtensionCanHandleIsNonBlockingSyncAndTimesOutCleanlyAsync() async throws {
        // Extension 1: JS canHandle loops forever -> sync matchesURLPattern / canHandle must NOT run JS!
        let hangingScript = """
        var manifest = {
          apiVersion: 1,
          id: 'com.test.hang.canhandle',
          name: 'Hanging CanHandle',
          version: '1.0.0',
          capabilities: ['playlist', 'stream'],
          urlPatterns: ['^https?://hang\\\\.example/list/[a-zA-Z0-9_-]+$'],
          permissions: { hosts: ['hang.example'] }
        };
        function canHandle(input) {
          var deadline = Date.now() + 3000;
          while (Date.now() < deadline) {}
          return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'late', kind: 'playlist' };
        }
        async function fetchCollection() {
          return { remoteId: 'r1', title: 'T', tracks: [{ remoteTrackId: '1', title: 'A', durationSec: 10 }] };
        }
        async function resolveStream() {
          return { url: 'https://hang.example/a.mp3', fileExtension: 'mp3' };
        }
        module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
        """

        let hangManifest = try await JSExtensionRuntime.extractManifest(from: hangingScript)
        let host = InMemoryExtensionHostDelegate()
        let hangRuntime = JSExtensionRuntime(manifest: hangManifest, scriptSource: hangingScript, hostDelegate: host)
        let hangProvider = JSExtensionCloudProvider(manifest: hangManifest, runtime: hangRuntime)

        let targetURL = "https://hang.example/list/abc123"

        // Synchronous regex matching on @MainActor must complete immediately (zero JS execution).
        let syncStart = CFAbsoluteTimeGetCurrent()
        let patternMatch = hangProvider.matchesURLPattern(rawText: targetURL, extractedURL: targetURL)
        let syncMatch = hangProvider.canHandle(rawText: targetURL, extractedURL: targetURL)
        let nonMatch = hangProvider.matchesURLPattern(rawText: "https://other.example/x", extractedURL: "https://other.example/x")
        let syncElapsed = CFAbsoluteTimeGetCurrent() - syncStart

        XCTAssertNotNil(patternMatch)
        XCTAssertEqual(patternMatch, syncMatch)
        XCTAssertEqual(syncMatch?.providerID, "ext.com.test.hang.canhandle")
        XCTAssertNil(nonMatch)
        XCTAssertLessThan(syncElapsed, 0.05, "Sync matchesURLPattern/canHandle must not invoke JS")

        // Async canHandleAsync runs off-main-thread and enforces short timeout cleanly.
        let timeoutStart = CFAbsoluteTimeGetCurrent()
        let timedOutOutcome = await hangRuntime.canHandleAsync(
            rawText: targetURL,
            extractedURL: targetURL,
            timeoutMs: 80
        )
        let timeoutElapsed = CFAbsoluteTimeGetCurrent() - timeoutStart

        XCTAssertFalse(timedOutOutcome.matched)
        XCTAssertLessThan(timeoutElapsed, 0.5, "canHandleAsync timeout should return promptly without blocking")
        XCTAssertTrue(
            host.allLogs(for: hangManifest.id).contains { $0.level == .warn && $0.message.contains("timed out") }
        )

        // Extension 2: fast JS canHandle normalizes URL and extracts remoteId asynchronously.
        let fastScript = """
        var manifest = {
          apiVersion: 1,
          id: 'com.test.fast.canhandle',
          name: 'Fast CanHandle',
          version: '1.0.0',
          capabilities: ['playlist', 'stream'],
          urlPatterns: ['^https?://(?:www\\\\.)?fast\\\\.example/mix/[a-zA-Z0-9_-]+'],
          permissions: { hosts: ['fast.example'] }
        };
        function canHandle(input) {
          var m = String(input.extractedUrl || '').match(/\\/mix\\/([a-zA-Z0-9_-]+)/);
          if (!m) return { matched: false };
          return { matched: true, normalizedUrl: 'https://fast.example/mix/' + m[1], remoteId: m[1], kind: 'playlist' };
        }
        async function fetchCollection() {
          return { remoteId: 'r1', title: 'T', tracks: [{ remoteTrackId: '1', title: 'A', durationSec: 10 }] };
        }
        async function resolveStream() {
          return { url: 'https://fast.example/a.mp3', fileExtension: 'mp3' };
        }
        module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
        """

        let fastManifest = try await JSExtensionRuntime.extractManifest(from: fastScript)
        let fastRuntime = JSExtensionRuntime(manifest: fastManifest, scriptSource: fastScript)
        let fastProvider = JSExtensionCloudProvider(manifest: fastManifest, runtime: fastRuntime)

        let raw = "https://www.fast.example/mix/mix99?utm=1"
        let fastPattern = try XCTUnwrap(fastProvider.matchesURLPattern(rawText: raw, extractedURL: raw))
        XCTAssertEqual(fastPattern.normalizedURL, raw)
        XCTAssertNil(fastPattern.remoteID)

        let rawAsyncMatch = await fastProvider.canHandleAsync(rawText: raw, extractedURL: raw)
        let asyncMatch = try XCTUnwrap(rawAsyncMatch)
        XCTAssertEqual(asyncMatch.normalizedURL, "https://fast.example/mix/mix99")
        XCTAssertEqual(asyncMatch.remoteID, "mix99")
        XCTAssertEqual(asyncMatch.itemKind, "playlist")
    }

    // MARK: - 3. CloudAudioCache O(1) Stem Index

    func testCloudAudioCacheHasCachedFileSyncTracksStoreQualitySwitchRemoveAndEvict() async throws {
        let dir = makeTempDir()

        // Seed a pre-existing quality-partitioned file on disk before constructing CloudAudioCache
        // to verify lazy initial directory scan populates the O(1) index.
        let seededURL = dir.appendingPathComponent("seeded-track__standard.m4a")
        try Data(repeating: 0x11, count: 40).write(to: seededURL)

        let cache = CloudAudioCache(directory: dir, maxBytes: 120)
        XCTAssertTrue(cache.hasCachedFileSync(for: "seeded-track"))
        XCTAssertFalse(cache.hasCachedFileSync(for: "missing-track"))

        // Store track A with standard quality.
        let aStd = try await cache.storeData(
            Data(repeating: 0x22, count: 40),
            for: "track-a",
            qualityID: "standard",
            fileExtension: "m4a"
        )
        XCTAssertEqual(aStd.lastPathComponent, "track-a__standard.m4a")
        XCTAssertTrue(cache.hasCachedFileSync(for: "track-a"))

        // Quality switch for track A replaces standard with highest FLAC; index stays true.
        let aHigh = try await cache.storeData(
            Data(repeating: 0x33, count: 40),
            for: "track-a",
            qualityID: "highest",
            fileExtension: "flac"
        )
        XCTAssertEqual(aHigh.lastPathComponent, "track-a__highest.flac")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aStd.path))
        XCTAssertTrue(cache.hasCachedFileSync(for: "track-a"))

        // Ensure deterministic modification time ordering for LRU eviction.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: seededURL.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)], ofItemAtPath: aHigh.path)

        // Store track B (60 bytes): seeded(40) + aHigh(40) + b(60) = 140 > maxBytes(120) -> evicts seeded-track!
        let bURL = try await cache.storeData(
            Data(repeating: 0x44, count: 60),
            for: "track-b",
            qualityID: nil,
            fileExtension: "mp3"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: bURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: seededURL.path))
        XCTAssertFalse(cache.hasCachedFileSync(for: "seeded-track"), "Evicted file must be removed from stem index")
        XCTAssertTrue(cache.hasCachedFileSync(for: "track-a"))
        XCTAssertTrue(cache.hasCachedFileSync(for: "track-b"))

        // Explicit remove updates stem index immediately.
        await cache.remove(trackID: "track-a")
        XCTAssertFalse(cache.hasCachedFileSync(for: "track-a"))
        XCTAssertTrue(cache.hasCachedFileSync(for: "track-b"))

        // O(1) lookup throughput check (2,000 queries should take a few milliseconds with zero disk scans).
        let start = CFAbsoluteTimeGetCurrent()
        for i in 0..<2_000 {
            _ = cache.hasCachedFileSync(for: i % 2 == 0 ? "track-b" : "missing-\(i)")
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 0.1, "O(1) hasCachedFileSync took unexpectedly long: \(elapsed)s")
    }

    // MARK: - 4. GoogleDriveClient.streamCache 512 Cap & Expiry Pruning

    func testGoogleDriveClientStreamCacheEnforces512CapAndPrunesExpiredEntries() async throws {
        let transport = StubDriveStreamTransport()
        let client = GoogleDriveClient(transport: transport, retryDelaysNanoseconds: [])

        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)

        // 1. Expired entries are pruned on lookup & insert.
        let expiredResult = CloudStreamResult(
            url: URL(string: "https://drive.usercontent.google.com/download?id=expired1")!,
            headers: [:],
            fileExtension: "mp3",
            expiresAt: baseNow.addingTimeInterval(10) // inside 30s safety margin
        )
        let validResult = CloudStreamResult(
            url: URL(string: "https://drive.usercontent.google.com/download?id=valid1")!,
            headers: [:],
            fileExtension: "mp3",
            expiresAt: baseNow.addingTimeInterval(1800)
        )
        // Insert valid entry at baseNow, then advance time past its expiry to verify pruning.
        await client.cacheStream(validResult, for: "valid-id", now: baseNow)
        await client.cacheStream(expiredResult, for: "expired-id", now: baseNow)
        let expiredLookup = await client.cachedStream(for: "expired-id", now: baseNow)
        XCTAssertNil(expiredLookup)
        let validLookup = await client.cachedStream(for: "valid-id", now: baseNow)
        XCTAssertNotNil(validLookup)

        let afterExpiryLookup = await client.cachedStream(for: "valid-id", now: baseNow.addingTimeInterval(1805))
        XCTAssertNil(afterExpiryLookup)
        let countAfterExpiry = await client.streamCacheCount
        XCTAssertEqual(countAfterExpiry, 0)

        // 2. Resolving > 512 distinct tracks enforces the 512-entry LRU cap.
        let totalTracks = GoogleDriveClient.maxStreamCacheEntries + 30
        for i in 0..<totalTracks {
            _ = try await client.resolveStream(trackID: "file_\(i)", cookie: nil, fallbackExtension: "mp3")
        }

        let finalCount = await client.streamCacheCount
        XCTAssertEqual(finalCount, GoogleDriveClient.maxStreamCacheEntries)

        // Oldest entries (0..<30) were evicted; newest entry remains cached.
        let evictedFirst = await client.cachedStream(for: "file_0")
        let retainedLast = await client.cachedStream(for: "file_\(totalTracks - 1)")
        XCTAssertNil(evictedFirst)
        XCTAssertNotNil(retainedLast)
    }

    // MARK: - 5. ExtensionHostStorage Debounced Coalescing & Synchronous Flush

    func testExtensionHostStorageCoalescesRapidKVAndLogWritesAndFlushesSynchronously() async throws {
        let dir = makeTempDir()
        let writeCounts = WriteCounterBox()

        let storage = ExtensionHostStorage(
            baseDirectory: dir,
            persistenceDelay: 0.15,
            onDidWrite: { url in
                writeCounts.record(url.lastPathComponent)
            }
        )
        let extID = "com.test.debounced"

        // Burst 50 rapid KV mutations and 50 rapid log appends.
        for i in 0..<50 {
            storage.kvSet(extensionID: extID, key: "k\(i % 5)", value: "val-\(i)", ttlSeconds: nil)
            storage.appendLog(extensionID: extID, level: .info, message: "msg-\(i)")
        }

        // Immediately after the burst (before debounce elapses), disk writes should not have spammed 50x.
        let countsBeforeDebounce = writeCounts.snapshot()
        XCTAssertEqual(countsBeforeDebounce["kv.json"] ?? 0, 0)
        XCTAssertEqual(countsBeforeDebounce["logs.json"] ?? 0, 0)

        // Wait past debounce window -> coalesced into 1 write per file.
        try await Task.sleep(for: .milliseconds(350))
        let countsAfterDebounce = writeCounts.snapshot()
        XCTAssertEqual(countsAfterDebounce["kv.json"], 1)
        XCTAssertEqual(countsAfterDebounce["logs.json"], 1)

        // Now perform another burst and call synchronous flush() immediately (no sleep).
        for i in 50..<75 {
            storage.kvSet(extensionID: extID, key: "final", value: "v\(i)", ttlSeconds: nil)
            storage.appendLog(extensionID: extID, level: .warn, message: "flushed-\(i)")
        }
        storage.flush()

        let countsAfterFlush = writeCounts.snapshot()
        XCTAssertEqual(countsAfterFlush["kv.json"], 2)
        XCTAssertEqual(countsAfterFlush["logs.json"], 2)

        // Reloading from disk into a fresh ExtensionHostStorage sees all flushed state immediately.
        let reloaded = ExtensionHostStorage(baseDirectory: dir)
        reloaded.loadExtension(id: extID, settings: [:])
        XCTAssertEqual(reloaded.kvGet(extensionID: extID, key: "final"), "v74")
        XCTAssertEqual(reloaded.kvGet(extensionID: extID, key: "k4"), "val-49")
        let reloadedLogs = reloaded.logs(for: extID)
        XCTAssertEqual(reloadedLogs.count, 75)
        XCTAssertEqual(reloadedLogs.last?.message, "flushed-74")
        XCTAssertEqual(reloadedLogs.last?.level, .warn)
    }

    @MainActor
    func testExtensionStoreFlushHostStoragePersistsKVAndLogsSynchronously() async throws {
        let script = """
        var manifest = {
          apiVersion: 1,
          id: 'com.test.storeflush',
          name: 'Store Flush',
          version: '1.0.0',
          capabilities: ['playlist', 'stream'],
          urlPatterns: ['^https?://flush\\\\.example/'],
          permissions: { hosts: ['flush.example'] }
        };
        function canHandle(input) {
          return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'r1', kind: 'playlist' };
        }
        async function fetchCollection(ctx) {
          ctx.kv.set('token', 'persisted-value');
          ctx.log.info('wrote-token');
          return { remoteId: 'r1', title: 'T', tracks: [{ remoteTrackId: '1', title: 'A', durationSec: 10 }] };
        }
        async function resolveStream() {
          return { url: 'https://flush.example/a.mp3', fileExtension: 'mp3' };
        }
        module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
        """

        let baseDir = makeTempDir()
        let registry = CloudProviderRegistry(builtIns: [])
        let store = ExtensionStore(baseDirectory: baseDir, registry: registry)
        let installed = try await store.importPackageData(Data(script.utf8), fileName: "flush.musico.js", sourceURL: nil)
        store.approvePermissionsAndEnable(id: installed.id)

        let provider = try XCTUnwrap(registry.provider(forID: installed.providerID))
        _ = try await provider.fetchCollection(sourceURL: "https://flush.example/list", cookie: nil)

        // Flush synchronously and verify disk files exist immediately without waiting 0.5s.
        store.flushHostStorage()

        let extDir = baseDir.appendingPathComponent(installed.id, isDirectory: true)
        let kv = try XCTUnwrap(Persistence.load([String: ExtensionKVEntry].self, from: extDir.appendingPathComponent("kv.json")))
        let logs = try XCTUnwrap(Persistence.load([ExtensionLogEntry].self, from: extDir.appendingPathComponent("logs.json")))
        XCTAssertEqual(kv["token"]?.value, "persisted-value")
        XCTAssertTrue(logs.contains { $0.message == "wrote-token" })
    }
}

// MARK: - Test Helpers

private final class StreamingCapTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesEmitted = 0
    private var didStopLoading = false

    func addEmitted(_ count: Int) {
        lock.withLock { bytesEmitted += count }
    }

    func markStopped() {
        lock.withLock { didStopLoading = true }
    }

    func snapshot() -> (bytesEmitted: Int, didStopLoading: Bool) {
        lock.withLock { (bytesEmitted, didStopLoading) }
    }
}

private final class StreamingCapTestURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var totalBytes = 0
    private static var chunkSize = 65_536
    private static var tracker: StreamingCapTracker?

    private let stopLock = NSLock()
    private var stopped = false

    static func configure(totalBytes: Int, chunkSize: Int, tracker: StreamingCapTracker) {
        lock.withLock {
            self.totalBytes = totalBytes
            self.chunkSize = chunkSize
            self.tracker = tracker
        }
    }

    static func reset() {
        lock.withLock {
            self.totalBytes = 0
            self.chunkSize = 65_536
            self.tracker = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "streamcap.fixture.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let (total, chunkLen, tracker) = Self.lock.withLock {
            (Self.totalBytes, Self.chunkSize, Self.tracker)
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/octet-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        let chunk = Data(repeating: 0x2A, count: chunkLen)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var sent = 0
            while sent < total {
                if self.isStopped() {
                    return
                }
                let toSend = min(chunkLen, total - sent)
                let slice = toSend == chunkLen ? chunk : Data(repeating: 0x2A, count: toSend)
                tracker?.addEmitted(toSend)
                self.client?.urlProtocol(self, didLoad: slice)
                sent += toSend
                // Brief yield between batches so URLSession's cancel -> stopLoading propagates immediately.
                if (sent / chunkLen) % 8 == 0 {
                    usleep(1_000)
                }
            }
            if !self.isStopped() {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stopLock.withLock { stopped = true }
        Self.lock.withLock { Self.tracker }?.markStopped()
    }

    private func isStopped() -> Bool {
        stopLock.withLock { stopped }
    }
}

private struct StubDriveStreamTransport: CloudHTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let url = request.url ?? URL(string: "https://drive.usercontent.google.com/download")!
        return HTTPResponseData(
            statusCode: 206,
            headers: [
                "Content-Type": "audio/mpeg",
                "Content-Range": "bytes 0-0/1024000"
            ],
            data: Data([0x00]),
            finalURL: url
        )
    }
}

private final class WriteCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func record(_ fileName: String) {
        lock.withLock {
            counts[fileName, default: 0] += 1
        }
    }

    func snapshot() -> [String: Int] {
        lock.withLock { counts }
    }
}
