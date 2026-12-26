import SwiftUI
import UIKit
import XCTest
@testable import Musico

@MainActor
final class UIPerformanceRegressionTests: XCTestCase {
    private var savedAnimationsEnabled = true

    override func setUp() async throws {
        try await super.setUp()
        savedAnimationsEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
    }

    override func tearDown() async throws {
        UIView.setAnimationsEnabled(savedAnimationsEnabled)
        try await super.tearDown()
    }

    private func tearDownWindow(_ window: UIWindow) {
        if window.rootViewController?.presentedViewController != nil {
            window.rootViewController?.dismiss(animated: false)
        }
        window.isHidden = true
        window.rootViewController = nil
    }

    private func makeJPEGData(width: Int, height: Int, color: UIColor) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let img = renderer.image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(img.jpegData(compressionQuality: 0.9))
    }

    // MARK: - 1. ArtworkCache: 64 MB Cost Limit, Dedupe, Thumbnail Sizing & Prune

    func testArtworkCacheHas64MBTotalCostLimitAndComputesDecodedByteCost() throws {
        let dir = makeTempDir()
        let cache = ArtworkCache(directory: dir)
        XCTAssertEqual(cache.memoryTotalCostLimit, 64 * 1024 * 1024)

        let data = try makeJPEGData(width: 200, height: 100, color: .systemBlue)
        let key = try XCTUnwrap(cache.store(data))
        let image = try XCTUnwrap(cache.image(forKey: key))
        let cost = ArtworkCache.decodedByteCost(for: image)
        XCTAssertGreaterThanOrEqual(cost, 200 * 100 * 4)
    }

    func testArtworkCacheDeduplicatesConcurrentLoadsForSameKeyAndPixelSize() async throws {
        let dir = makeTempDir()
        let cache = ArtworkCache(directory: dir) {
            Thread.sleep(forTimeInterval: 0.08)
        }
        let data = try makeJPEGData(width: 600, height: 600, color: .systemIndigo)
        let key = try XCTUnwrap(cache.store(data))

        let results: [UIImage?] = await withTaskGroup(of: UIImage?.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    await cache.loadImage(forKey: key, targetPixelSize: 88)
                }
            }
            var collected: [UIImage?] = []
            for await image in group {
                collected.append(image)
            }
            return collected
        }

        XCTAssertEqual(results.count, 12)
        let first = try XCTUnwrap(results.first ?? nil)
        for img in results {
            let unwrapped = try XCTUnwrap(img)
            XCTAssertTrue(unwrapped === first, "All concurrent callers should share the exact deduplicated UIImage")
        }
        XCTAssertEqual(cache.diskDecodeCount, 1, "Concurrent loads for the same (key, pixelBucket) must decode from disk once")
    }

    func testArtworkCachePreparingThumbnailRespectsTargetSizeAndCoexistsWithFullSize() async throws {
        let dir = makeTempDir()
        let cache = ArtworkCache(directory: dir)
        let data = try makeJPEGData(width: 600, height: 600, color: .systemOrange)
        let key = try XCTUnwrap(cache.store(data))

        let loadedThumb = await cache.loadImage(forKey: key, targetPixelSize: 96)
        let thumb = try XCTUnwrap(loadedThumb)
        let thumbMaxPx = max(thumb.size.width * thumb.scale, thumb.size.height * thumb.scale)
        XCTAssertLessThanOrEqual(thumbMaxPx, 96.5, "Thumbnail pixel size should respect target pixel bucket")
        XCTAssertGreaterThan(thumbMaxPx, 0)

        let full = try XCTUnwrap(cache.image(forKey: key))
        let fullMaxPx = max(full.size.width * full.scale, full.size.height * full.scale)
        XCTAssertGreaterThanOrEqual(fullMaxPx, 599, "Full-size decode should retain 600px stored art")
        XCTAssertFalse(thumb === full, "Thumbnail and full-size buckets should remain distinct in memory")

        // Synchronous memory peek returns exact bucket hit
        let cachedThumb = try XCTUnwrap(cache.cachedImage(forKey: key, targetPixelSize: 96))
        XCTAssertTrue(cachedThumb === thumb)
        let cachedFull = try XCTUnwrap(cache.cachedImage(forKey: key))
        XCTAssertTrue(cachedFull === full)

        // Pruning removes all buckets for unreferenced keys
        cache.prune(keeping: [])
        XCTAssertNil(cache.cachedImage(forKey: key, targetPixelSize: 96))
        XCTAssertNil(cache.cachedImage(forKey: key))
    }

    // MARK: - 2. ArtworkView Stale-Key Guard

    func testArtworkViewStaleKeyGuardNeverDisplaysPreviousTrackArtwork() throws {
        let dir = makeTempDir()
        let cache = ArtworkCache(directory: dir)
        let keyA = try XCTUnwrap(cache.store(try makeJPEGData(width: 128, height: 128, color: .systemRed)))
        let keyB = try XCTUnwrap(cache.store(try makeJPEGData(width: 128, height: 128, color: .systemGreen)))

        let imgA = try XCTUnwrap(cache.image(forKey: keyA))
        let imgB = try XCTUnwrap(cache.image(forKey: keyB))

        let taskKeyA = ArtworkView.makeTaskKey(artworkKey: keyA, remoteArtworkURL: nil, pixelBucket: 96)
        let taskKeyB = ArtworkView.makeTaskKey(artworkKey: keyB, remoteArtworkURL: nil, pixelBucket: 96)

        // Matching loaded key displays loaded image.
        let matched = ArtworkView.resolvedImage(
            loaded: (key: taskKeyA, image: imgA),
            taskKey: taskKeyA,
            cachedArtwork: nil,
            cachedRemote: nil
        )
        XCTAssertTrue(matched === imgA)

        // Stale loaded key (still holding Track A while Track B is cold) MUST NOT flash Track A's image.
        let coldSwitch = ArtworkView.resolvedImage(
            loaded: (key: taskKeyA, image: imgA),
            taskKey: taskKeyB,
            cachedArtwork: nil,
            cachedRemote: nil
        )
        XCTAssertNil(coldSwitch, "Stale loaded image from Track A must not be displayed while Track B is loading")

        // Stale loaded key with Track B warm in memory immediately displays Track B's cached image.
        let warmSwitch = ArtworkView.resolvedImage(
            loaded: (key: taskKeyA, image: imgA),
            taskKey: taskKeyB,
            cachedArtwork: imgB,
            cachedRemote: nil
        )
        XCTAssertTrue(warmSwitch === imgB)
    }

    // MARK: - 3. TransparentNavigationContainerApplier Diff Skip & Work Item Coalescing

    func testTransparentNavigationContainerApplierSkipsIdenticalStateAndCoalescesUpdates() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let rootVC = UIViewController()
        let nav = UINavigationController(rootViewController: rootVC)
        window.rootViewController = nav
        window.makeKeyAndVisible()
        defer { tearDownWindow(window) }

        let probe = TransparentNavigationContainerApplier.ProbeView()
        rootVC.view.addSubview(probe)
        window.layoutIfNeeded()

        // First enable walks the hierarchy and marks the nav container transparent.
        probe.configure(isEnabled: true, refreshTrigger: AnyHashable("initial"))
        XCTAssertTrue(TransparentNavigationContainerApplier.isMarkedTransparent(nav.view))

        // Wait for coalesced async + 80ms delayed follow-ups to settle.
        try await Task.sleep(for: .milliseconds(150))
        let settledWalks = probe.hierarchyWalkCount
        XCTAssertGreaterThan(settledWalks, 0)

        // Repeated configure calls with identical (isEnabled, refreshTrigger, interfaceStyle, windowID)
        // and repeated layoutSubviews passes MUST perform zero redundant hierarchy walks.
        for _ in 0..<25 {
            probe.configure(isEnabled: true, refreshTrigger: AnyHashable("initial"))
            probe.layoutSubviews()
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(
            probe.hierarchyWalkCount,
            settledWalks,
            "Identical AppliedState must skip redundant hierarchy walks"
        )

        // Rapid distinct refreshTrigger changes cancel prior pending items and coalesce cleanly.
        probe.configure(isEnabled: true, refreshTrigger: AnyHashable("trigger-1"))
        probe.configure(isEnabled: true, refreshTrigger: AnyHashable("trigger-2"))
        probe.configure(isEnabled: true, refreshTrigger: AnyHashable("trigger-3"))
        let walksImmediatelyAfterBurst = probe.hierarchyWalkCount
        XCTAssertEqual(walksImmediatelyAfterBurst, settledWalks + 3)

        // Only the final coalesced async + delayed pair runs after the burst (+2, not +6).
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(probe.hierarchyWalkCount, walksImmediatelyAfterBurst + 2)

        // Disabling cancels pending work and resets lastAppliedState so re-enabling re-applies.
        probe.configure(isEnabled: false, refreshTrigger: AnyHashable("trigger-3"))
        XCTAssertNil(probe.lastAppliedState)
        let countWhileDisabled = probe.hierarchyWalkCount
        probe.configure(isEnabled: true, refreshTrigger: AnyHashable("trigger-3"))
        XCTAssertEqual(probe.hierarchyWalkCount, countWhileDisabled + 1)
    }

    // MARK: - 4. LyricsView 4 Hz Isolation & Equatable Parity

    func testTimedLyricsContentViewEquatableSkipsIntermediate4HzTicks() {
        let lyrics = Lyrics(lines: [
            LyricLine(id: 0, time: 0.0, text: "First line"),
            LyricLine(id: 1, time: 4.0, text: "Second line"),
            LyricLine(id: 2, time: 8.0, text: "Third line")
        ], isTimed: true)

        let idxAt1 = LyricsView.activeLineIndex(in: lyrics, at: 1.0)
        let idxAt1_25 = LyricsView.activeLineIndex(in: lyrics, at: 1.25)
        let idxAt3_75 = LyricsView.activeLineIndex(in: lyrics, at: 3.75)
        let idxAt4_25 = LyricsView.activeLineIndex(in: lyrics, at: 4.25)

        XCTAssertEqual(idxAt1, 0)
        XCTAssertEqual(idxAt1_25, 0)
        XCTAssertEqual(idxAt3_75, 0)
        XCTAssertEqual(idxAt4_25, 1)

        let viewAt1 = TimedLyricsContentView(lyrics: lyrics, lyricsToken: 1, activeIndex: idxAt1)
        let viewAt1_25 = TimedLyricsContentView(lyrics: lyrics, lyricsToken: 1, activeIndex: idxAt1_25)
        let viewAt4_25 = TimedLyricsContentView(lyrics: lyrics, lyricsToken: 1, activeIndex: idxAt4_25)

        XCTAssertEqual(viewAt1, viewAt1_25, "Intermediate 4 Hz ticks on the same lyric line must compare equal")
        XCTAssertNotEqual(viewAt1, viewAt4_25, "Advancing to a new lyric line must invalidate TimedLyricsContentView")
    }

    // MARK: - 5. SongsView Cached Sort Key & Sort Parity

    func testSongsViewSortTracksAndCacheKeyParity() {
        let rootID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let tracks = [
            Track(id: "1", rootID: rootID, relativePath: "a.mp3", title: "Alpha", artist: "Zed", album: "Moon", albumArtist: "Zed", trackNumber: 1, discNumber: 1, duration: 180, fileSize: 100, modified: baseDate, hasEmbeddedLyrics: false, dateAdded: baseDate.addingTimeInterval(10)),
            Track(id: "2", rootID: rootID, relativePath: "b.mp3", title: "Beta", artist: "Amy", album: "Sun", albumArtist: "Amy", trackNumber: 2, discNumber: 1, duration: 200, fileSize: 100, modified: baseDate, hasEmbeddedLyrics: false, dateAdded: baseDate.addingTimeInterval(30)),
            Track(id: "3", rootID: rootID, relativePath: "c.mp3", title: "Gamma", artist: "Amy", album: "Arc", albumArtist: "Amy", trackNumber: 3, discNumber: 1, duration: 150, fileSize: 100, modified: baseDate, hasEmbeddedLyrics: false, dateAdded: baseDate.addingTimeInterval(20))
        ]

        XCTAssertEqual(SongsView.sortTracks(tracks, by: .title).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(SongsView.sortTracks(tracks, by: .artist).map(\.id), ["2", "3", "1"])
        XCTAssertEqual(SongsView.sortTracks(tracks, by: .album).map(\.id), ["3", "1", "2"])
        XCTAssertEqual(SongsView.sortTracks(tracks, by: .dateAdded).map(\.id), ["2", "3", "1"])

        let key1 = SongsView.DisplayedSongsCacheKey(tracksVersion: 1, sort: .artist, trimmedQuery: "", searchField: .keyword, isCloudMode: false)
        let key2 = SongsView.DisplayedSongsCacheKey(tracksVersion: 1, sort: .artist, trimmedQuery: "", searchField: .keyword, isCloudMode: false)
        let key3 = SongsView.DisplayedSongsCacheKey(tracksVersion: 2, sort: .artist, trimmedQuery: "", searchField: .keyword, isCloudMode: false)
        XCTAssertEqual(key1, key2)
        XCTAssertNotEqual(key1, key3)
    }

    // MARK: - 6. CloudFolderSheets Non-Blocking Fast Match & Render / Environment Parity

    func testCloudFolderSheetsUseNonBlockingMatchFastAndRenderCleanly() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: UIPerformanceRegressionTests.self).url(forResource: "sample", withExtension: "mp3"))
        try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("sample.mp3"))

        let artwork = ArtworkCache(directory: state.appendingPathComponent("Artwork"))
        let library = LibraryStore(directory: state, documentsURL: docs, reader: StubReader(), artwork: artwork)
        await library.rescan()
        let trackID = try XCTUnwrap(library.tracks.first?.id)

        // Store test artwork after rescan so rescan's prune(keeping:) does not delete the unreferenced fixture.
        let artKey = try XCTUnwrap(artwork.store(try makeJPEGData(width: 400, height: 400, color: .systemPurple)))

        // Verify BackdropBlurCache off-main ambient blur matches FullPlayerView's parameters.
        let loadedSourceArt = await artwork.loadImage(forKey: artKey, targetPixelSize: 360)
        let sourceArt = try XCTUnwrap(loadedSourceArt)
        let blurred = await Task.detached(priority: .utility) {
            BackdropBlurCache.shared.processedImage(
                from: sourceArt,
                cacheKey: "ambient:art:\(artKey)",
                blurRadius: 56,
                saturation: 1.25,
                maxDimension: 360
            )
        }.value
        XCTAssertLessThanOrEqual(max(blurred.size.width * blurred.scale, blurred.size.height * blurred.scale), 360.5)

        let queues = QueueStore(directory: state)
        let history = PlayHistoryStore(directory: state)
        let player = PlayerController(
            library: library,
            queues: queues,
            history: history,
            engine: AudioEngine(),
            settingsURL: state.appendingPathComponent("settings.json")
        )
        defer { player.shutdown() }
        player.play([trackID], startAt: 0)
        player.pause()

        // Verify mock provider's matchesURLPattern is called while blocking sync canHandle is NOT.
        let probeProvider = FastOnlyTestProvider()
        let registry = CloudProviderRegistry(builtIns: [probeProvider])
        let extracted = CloudSourceInput.extractFast(from: "https://fast-only.example/list/42", registry: registry)
        let fastMatch = registry.matchFast(rawText: "https://fast-only.example/list/42", extractedURL: extracted)
        XCTAssertEqual(fastMatch?.providerID, probeProvider.id)
        XCTAssertEqual(probeProvider.syncCanHandleCalls, 0, "extractFast/matchFast must never invoke sync canHandle when matchesURLPattern is overridden")
        XCTAssertGreaterThan(probeProvider.fastMatchCalls, 0)

        let cloudRoot = LibraryRoot(
            id: UUID(),
            name: "Cloud Mix",
            kind: .cloudGoogleDrive,
            bookmark: nil,
            sourceURL: "https://drive.google.com/drive/folders/fld123",
            remoteID: "fld123"
        )

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let viewsToRender: [(String, AnyView)] = [
            ("MiniPlayerView.bar", AnyView(MiniPlayerView(isGlassAccessory: false, onOpen: {}))),
            ("MiniPlayerView.glass", AnyView(MiniPlayerView(isGlassAccessory: true, onOpen: {}))),
            ("LyricsView.sheet", AnyView(LyricsView())),
            ("LyricsView.embedded", AnyView(LyricsView(embedded: true))),
            ("LyricsView.overlay", AnyView(LyricsView(isOverlay: true))),
            ("SongsView", AnyView(NavigationStack { SongsView() })),
            ("FoldersView", AnyView(NavigationStack { FoldersView() })),
            ("FullPlayerView", AnyView(FullPlayerView(onClose: {}))),
            ("AddCloudFolderSheet", AnyView(AddCloudFolderSheet(library: library))),
            ("SaveCloudPlaylistSheet", AnyView(SaveCloudPlaylistSheet(root: cloudRoot, library: library))),
            ("UpdateTrackedFolderSheet", AnyView(UpdateTrackedFolderSheet(root: cloudRoot, library: library))),
            ("EditCloudTrackingSheet", AnyView(EditCloudTrackingSheet(root: cloudRoot, library: library)))
        ]

        for (name, view) in viewsToRender {
            let window = UIWindow(windowScene: scene)
            let appeared = expectation(description: "rendered \(name)")
            var didFulfill = false
            let hosted = view
                .onAppear {
                    guard !didFulfill else { return }
                    didFulfill = true
                    appeared.fulfill()
                }
                .modifier(NewPlaylistAlert())
                .modifier(CloudExportHostModifier())
                .modifier(SongInfoHostModifier())
                .modifier(DeleteConfirmHostModifier())
                .environment(library)
                .environment(queues)
                .environment(player)
                .environment(history)

            window.rootViewController = UIHostingController(rootView: hosted)
            window.makeKeyAndVisible()
            defer { tearDownWindow(window) }
            await fulfillment(of: [appeared], timeout: 10)
            try await Task.sleep(for: .milliseconds(40))
            tearDownWindow(window)
        }
    }
}

private final class FastOnlyTestProvider: CloudSourceProvider, @unchecked Sendable {
    let id = "ext.test.fast-only"
    let displayName = "Fast Only Test"
    let badgeLabel = "Fast"
    let rootKind: LibraryRoot.Kind = .cloudExtension
    let trackCloudSource = "ext.test.fast-only"
    let supportsTree = false
    let supportsCookie = false

    private let lock = NSLock()
    private var _syncCanHandleCalls = 0
    private var _fastMatchCalls = 0

    var syncCanHandleCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _syncCanHandleCalls
    }

    var fastMatchCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _fastMatchCalls
    }

    func canHandle(rawText: String, extractedURL: String) -> CloudMatchResult? {
        lock.lock()
        _syncCanHandleCalls += 1
        lock.unlock()
        return nil
    }

    func matchesURLPattern(rawText: String, extractedURL: String) -> CloudMatchResult? {
        lock.lock()
        _fastMatchCalls += 1
        lock.unlock()
        guard extractedURL.contains("fast-only.example") else { return nil }
        return CloudMatchResult(
            providerID: id,
            kind: .cloudExtension,
            extractedURL: extractedURL,
            normalizedURL: extractedURL,
            remoteID: "42",
            itemKind: "playlist"
        )
    }

    func fetchCollection(sourceURL: String, cookie: String?) async throws -> CloudPlaylistResult {
        CloudPlaylistResult(kind: .cloudExtension, remoteID: "42", title: "Empty", tracks: [])
    }

    func resolveStream(track: Track, root: LibraryRoot?, forceRefresh: Bool) async throws -> CloudStreamResult {
        CloudStreamResult(
            url: URL(string: "https://fast-only.example/audio.mp3")!,
            headers: [:],
            fileExtension: "mp3",
            expiresAt: Date().addingTimeInterval(3600)
        )
    }
}
