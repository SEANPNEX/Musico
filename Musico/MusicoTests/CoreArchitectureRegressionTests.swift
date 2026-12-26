import Foundation
import Observation
import UIKit
import XCTest
@testable import Musico

@MainActor
final class CoreArchitectureRegressionTests: XCTestCase {

    // MARK: - 1. 10k-Track Scale Benchmark & O(subtree) LibraryIndex Parity

    func testLibraryIndexTenThousandTracksScaleAndReferenceParity() {
        let rootID = UUID()
        let folderCount = 200
        let artistCount = 250
        let totalTracks = 10_000
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)

        var tracks: [Track] = []
        tracks.reserveCapacity(totalTracks)
        for i in 0..<totalTracks {
            let group = (i % folderCount) / 10      // 20 top-level folders
            let sub = (i % folderCount) % 10        // 10 subfolders each = 200 leaf folders
            let artistIndex = i % artistCount
            let albumIndex = i % 500
            let relPath = "Group_\(String(format: "%02d", group))/Sub_\(String(format: "%02d", sub))/track_\(String(format: "%05d", i)).flac"
            tracks.append(Track(
                id: Track.makeID(rootID: rootID, relativePath: relPath),
                rootID: rootID,
                relativePath: relPath,
                title: "Song \(String(format: "%05d", i))",
                artist: "Artist \(String(format: "%03d", artistIndex))",
                album: "Album \(String(format: "%03d", albumIndex))",
                albumArtist: "Artist \(String(format: "%03d", artistIndex))",
                trackNumber: (i % 20) + 1,
                discNumber: 1,
                duration: 210,
                fileSize: 1024,
                modified: epoch.addingTimeInterval(Double(i)),
                hasEmbeddedLyrics: false,
                dateAdded: epoch,
                metadataOrigin: .embeddedTags
            ))
        }
        tracks.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        let index = LibraryIndex.build(tracks: tracks)
        XCTAssertEqual(index.trackCount(forRoot: rootID), totalTracks)
        XCTAssertEqual(index.byID.count, totalTracks)
        XCTAssertEqual(index.artists.count, artistCount)

        // Benchmark O(subtree) and O(1) indexed queries — must stay well under 200ms total.
        let queryStart = DispatchTime.now().uptimeNanoseconds
        let rootContents = index.folderContents(rootID: rootID, path: "", knownSubfolders: nil, root: nil, isFlatCloud: false)
        let groupContents = index.folderContents(rootID: rootID, path: "Group_03", knownSubfolders: nil, root: nil, isFlatCloud: false)
        let leafContents = index.folderContents(rootID: rootID, path: "Group_03/Sub_04", knownSubfolders: nil, root: nil, isFlatCloud: false)
        let subtreeOrdered = index.orderedTracks(
            under: rootID,
            path: "Group_03",
            folderOrders: [:],
            knownSubfolders: nil,
            root: nil,
            isFlatCloud: false,
            playCount: { _ in 0 },
            lastPlayed: { _ in nil }
        )
        let artistTracks = index.tracks(byArtist: "Artist 042")
        let artistAlbums = index.albums(byArtist: "Artist 042")
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - queryStart) / 1_000_000.0

        XCTAssertLessThan(elapsedMs, 200.0, "Indexed 10k-track queries took \(elapsedMs)ms (budget < 200ms)")

        // Reference parity checks
        XCTAssertEqual(rootContents.folders.count, 20)
        XCTAssertTrue(rootContents.tracks.isEmpty)
        XCTAssertEqual(groupContents.folders.count, 10)
        XCTAssertTrue(groupContents.tracks.isEmpty)

        let expectedLeaf = tracks
            .filter { $0.folderPath == "Group_03/Sub_04" }
            .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        XCTAssertEqual(leafContents.tracks.map(\.id), expectedLeaf.map(\.id))

        let expectedSubtree = tracks
            .filter { $0.relativePath.hasPrefix("Group_03/") }
            .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        XCTAssertEqual(subtreeOrdered.count, expectedSubtree.count)
        XCTAssertEqual(Set(subtreeOrdered.map(\.id)), Set(expectedSubtree.map(\.id)))

        let expectedArtistTracks = tracks.filter { $0.artist == "Artist 042" }
        XCTAssertEqual(artistTracks.map(\.id), expectedArtistTracks.map(\.id))

        let expectedArtistAlbums = index.albums.filter { album in
            album.artist == "Artist 042" || album.trackIDs.contains { index.byID[$0]?.artist == "Artist 042" }
        }
        XCTAssertEqual(artistAlbums, expectedArtistAlbums)
    }

    // MARK: - 2. Debounced Persistence Coalescing & Timestamped .corrupt Rotation

    func testDebouncedPersistenceCoalescesFiftyRapidMutationsAndFlushesSynchronously() async throws {
        let dir = makeTempDir()
        let url = dir.appendingPathComponent("debounced.json")
        let writeCount = AtomicCounter()

        var value = 0
        let writer = MainActorDebouncedWriter<[String: Int]>(
            url: url,
            delay: 0.12,
            onDidWrite: { _ in writeCount.increment() },
            snapshot: { ["count": value] }
        )

        for i in 1...50 {
            value = i
            writer.schedule()
        }

        // Wait past debounce window for the single coalesced write.
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(writeCount.value, 1, "50 rapid mutations must coalesce to 1 disk write")
        XCTAssertEqual(Persistence.load([String: Int].self, from: url), ["count": 50])

        // Synchronous flush commits immediately without waiting for debounce timer.
        value = 99
        writer.schedule()
        writer.flush()
        XCTAssertEqual(writeCount.value, 2)
        XCTAssertEqual(Persistence.load([String: Int].self, from: url), ["count": 99])

        // SerialDebouncedWriter also coalesces rapid writes and flushes synchronously.
        let serialURL = dir.appendingPathComponent("serial.json")
        let serialWrites = AtomicCounter()
        let serialState = AtomicCounter()
        let serialWriter = SerialDebouncedWriter<[String: Int]>(
            url: serialURL,
            delay: 0.12,
            onDidWrite: { _ in serialWrites.increment() },
            snapshot: { ["v": serialState.value] }
        )
        for _ in 1...50 {
            serialState.increment()
            serialWriter.schedule()
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(serialWrites.value, 1)
        XCTAssertEqual(Persistence.load([String: Int].self, from: serialURL), ["v": 50])

        serialState.increment()
        serialWriter.schedule()
        serialWriter.flush()
        XCTAssertEqual(serialWrites.value, 2)
        XCTAssertEqual(Persistence.load([String: Int].self, from: serialURL), ["v": 51])
    }

    func testTimestampedCorruptRotationIsCollisionSafeAndCappedAtFive() throws {
        let dir = makeTempDir()
        let url = dir.appendingPathComponent("library.json")
        for i in 0..<9 {
            try Data("{invalid-json-\(i)".utf8).write(to: url)
            XCTAssertNil(Persistence.load([Track].self, from: url))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        let backups = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("library.json.") && $0.hasSuffix(".corrupt") }
        XCTAssertEqual(backups.count, 5)
        XCTAssertEqual(Set(backups).count, 5)
    }

    // MARK: - 3. Batch Probe Coalescing & Off-Main Artwork Store

    func testBatchProbeCoalescingAndOffMainArtworkStorage() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        let artworkDir = state.appendingPathComponent("Artwork")
        let artworkCache = ArtworkCache(directory: artworkDir)

        let pngData = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }

        // Verify off-main helper actually runs off main thread.
        let storedKey = await CloudSyncCoordinator.storeArtworkOffMain(pngData, artwork: artworkCache)
        XCTAssertNotNil(storedKey)

        let suiteName = "CoreArchProbeTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let probeCount = AtomicCounter()
        let mainThreadHits = AtomicCounter()
        let prober = CloudMetadataProber(
            defaults: defaults,
            networkGate: AlwaysAllowedGate(),
            probeExecutor: { track, _ in
                if Thread.isMainThread {
                    mainThreadHits.increment()
                }
                probeCount.increment()
                return .success(
                    TrackMetadata(
                        title: "Probed \(track.relativePath)",
                        artist: "Probed Artist",
                        album: "Probed Album",
                        duration: 180,
                        artwork: pngData
                    ),
                    discoveredTotalLength: 500_000
                )
            }
        )

        let items = (0..<30).map { i in
            CloudTrackInfo(
                remoteTrackID: "f-\(i)",
                relativePath: "track_\(String(format: "%02d", i)).flac",
                title: "track_\(i)",
                artist: "Google Drive",
                album: "Drive",
                trackNumber: nil,
                duration: 0,
                artworkURL: nil
            )
        }
        let fetcher = StaticCloudPlaylistFetcher(result: CloudPlaylistResult(
            kind: .cloudGoogleDrive,
            remoteID: "fld-probe-30",
            title: "Probe Drive",
            tracks: items,
            providerID: BuiltInProviderID.googleDrive
        ))

        let writeCount = AtomicCounter()
        let store = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: artworkCache,
            cloudFetcher: fetcher,
            artworkDownloader: { _ in nil },
            cloudMetadataProber: prober,
            persistenceDelay: 0.25,
            onLibraryDidWrite: { _ in writeCount.increment() }
        )

        try await store.addCloudRoot(sourceURL: "https://drive.google.com/drive/folders/fld-probe-30")
        let versionAfterAdd = store.tracksVersion

        // Wait until all 30 tracks are probed and flushed.
        for _ in 0..<80 {
            if probeCount.value >= 30 {
                store.flushPendingProbes()
                if store.tracks.allSatisfy({ $0.artist == "Probed Artist" }) {
                    break
                }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        XCTAssertEqual(probeCount.value, 30)
        XCTAssertEqual(mainThreadHits.value, 0, "Probing must run off @MainActor")
        XCTAssertTrue(store.tracks.allSatisfy { $0.artist == "Probed Artist" && $0.artworkKey != nil })

        let versionDelta = store.tracksVersion - versionAfterAdd
        XCTAssertGreaterThanOrEqual(versionDelta, 1)
        XCTAssertLessThan(versionDelta, 10, "30 rapid probes must coalesce into batched index commits (got \(versionDelta))")

        store.flushPersistence()
        XCTAssertLessThan(writeCount.value, 5, "30 rapid probes must coalesce disk writes (got \(writeCount.value))")
    }

    // MARK: - 4. Buffering-Excluded Listening Stats

    func testBufferingTicksDoNotAddListeningSecondsOrCountPlays() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: CoreArchitectureRegressionTests.self).url(forResource: "sample", withExtension: "mp3"))
        try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("a.mp3"))

        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Art"))
        )
        await library.rescan()
        let trackID = try XCTUnwrap(library.tracks.first?.id)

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
        XCTAssertTrue(player.isPlaying)

        // Simulate active buffering while playing: ticks must NOT add listening time or mark recent/played.
        player.setBufferingForTesting(true)
        let baselineSeconds = history.totalSeconds
        for _ in 0..<40 {
            player.tick()
        }
        XCTAssertEqual(history.totalSeconds, baselineSeconds, accuracy: 0.0001)
        XCTAssertEqual(history.count(for: trackID), 0)
        XCTAssertNil(history.lastPlayed(for: trackID))

        // Resume non-buffering playback: ticks resume counting normally.
        player.setBufferingForTesting(false)
        for _ in 0..<24 {
            player.tick()
        }
        XCTAssertEqual(history.totalSeconds, baselineSeconds + 24 * PlayerController.tickInterval, accuracy: 0.001)
        XCTAssertNotNil(history.lastPlayed(for: trackID))
    }

    // MARK: - 5. Structured rescan(skippingCloudRootID:) Re-entrancy

    func testRescanSkippingCloudRootReentrancyRunsFullFollowUpPassBeforeWaitersResume() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        for i in 0..<8 {
            let url = docs.appendingPathComponent("local_\(i).mp3")
            try Data("audio".utf8).write(to: url)
        }

        let slowReader = StubReader()
        let fetchCount = AtomicCounter()
        let fetcher = CountingCloudPlaylistFetcher(
            fetchCounter: fetchCount,
            initialResult: CloudPlaylistResult(
                kind: .cloudExtension,
                remoteID: "PLreentrant",
                title: "Cloud Root",
                tracks: [
                    CloudTrackInfo(remoteTrackID: "c1", relativePath: "c1", title: "Initial Cloud", artist: "A", album: "Al", trackNumber: 1, duration: 120, artworkURL: nil)
                ],
                providerID: "ext.reentrant"
            ),
            updatedResult: CloudPlaylistResult(
                kind: .cloudExtension,
                remoteID: "PLreentrant",
                title: "Cloud Root",
                tracks: [
                    CloudTrackInfo(remoteTrackID: "c1", relativePath: "c1", title: "Initial Cloud", artist: "A", album: "Al", trackNumber: 1, duration: 120, artworkURL: nil),
                    CloudTrackInfo(remoteTrackID: "c2", relativePath: "c2", title: "Followup Cloud", artist: "B", album: "Al", trackNumber: 2, duration: 150, artworkURL: nil)
                ],
                providerID: "ext.reentrant"
            )
        )

        let registry = CloudProviderRegistry()
        registry.registerExtension(ReentrantTestProvider())

        let store = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: slowReader,
            artwork: ArtworkCache(directory: state.appendingPathComponent("Art")),
            cloudFetcher: fetcher,
            providerRegistry: registry,
            artworkDownloader: { _ in nil }
        )

        try await store.addCloudRoot(sourceURL: "https://reentrant.example/playlist/PLreentrant", preferredProviderID: "ext.reentrant")
        let cloudRootID = try XCTUnwrap(store.roots.first(where: { $0.kind.isCloud })?.id)
        XCTAssertEqual(fetchCount.value, 1)

        // Make local files take ~120ms so we can overlap a skip rescan and a full rescan cleanly.
        slowReader.delayNanos = 60_000_000
        fetcher.switchToUpdatedResult()

        let skipTask = Task {
            await store.rescan(skippingCloudRootID: cloudRootID)
        }
        // Let skip pass begin scanning local files; cloud root is skipped on this pass.
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(store.isScanning)
        XCTAssertEqual(fetchCount.value, 1, "Skip pass must not fetch the skipped cloud root")

        // Overlapping full rescan arrives while skip pass is active.
        let fullTask = Task {
            await store.rescan(skippingCloudRootID: nil)
        }

        await fullTask.value
        // Before waiters resume, the full follow-up pass must have fetched the cloud root!
        XCTAssertEqual(fetchCount.value, 2, "Full follow-up pass must complete before waiters resume")
        XCTAssertTrue(store.tracks.contains { $0.relativePath == "c2" }, "Updated cloud track must be present")
        XCTAssertTrue(store.tracks.contains { $0.relativePath == "c1" }, "Existing cloud track must be preserved")

        await skipTask.value
        XCTAssertFalse(store.isScanning)
    }

    func testCloudSyncCoordinatorPreservesMultipleSkippedRootsBeforeFullFollowUpPass() async throws {
        let coordinator = CloudSyncCoordinator()
        let rootA = UUID()
        let rootB = UUID()
        let rootC = UUID()

        var observedSkipSets: [Set<UUID>] = []
        let passStarted = CheckedContinuationBox()

        let task1 = Task {
            await coordinator.runRescan(
                skippingCloudRootID: rootA,
                onScanningChanged: { _ in },
                scanOnce: { skipIDs in
                    observedSkipSets.append(skipIDs)
                    if observedSkipSets.count == 1 {
                        passStarted.resumeIfNeeded()
                        try? await Task.sleep(nanoseconds: 60_000_000)
                    }
                }
            )
        }

        await passStarted.wait()

        // Two distinct overlapping skip callers + one full rescan caller arrive while pass 1 is active.
        let task2 = Task {
            await coordinator.runRescan(skippingCloudRootID: rootB, onScanningChanged: { _ in }, scanOnce: { _ in })
        }
        let task3 = Task {
            await coordinator.runRescan(skippingCloudRootID: rootC, onScanningChanged: { _ in }, scanOnce: { _ in })
        }
        let task4 = Task {
            await coordinator.runRescan(skippingCloudRootID: nil, onScanningChanged: { _ in }, scanOnce: { _ in })
        }

        await task1.value
        await task2.value
        await task3.value
        await task4.value

        XCTAssertEqual(observedSkipSets, [[rootA], [rootB, rootC], []])
    }

    func testLibraryRootDecodesLegacyJSONWithRemovedProxyURLKey() throws {
        let legacyJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "Legacy Cloud",
          "kind": "cloudGoogleDrive",
          "sourceURL": "https://drive.google.com/drive/folders/abc123",
          "remoteID": "abc123",
          "proxyURL": "https://legacy-proxy.example"
        }
        """
        let decoded = try JSONDecoder().decode(LibraryRoot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.name, "Legacy Cloud")
        XCTAssertEqual(decoded.remoteID, "abc123")
    }

    // MARK: - 6. Additional Wave 1 Checks

    func testQueueStoreSetActivePositionDoesNotInvalidateQueuesObservation() {
        let dir = makeTempDir()
        let store = QueueStore(directory: dir)
        store.updateActive { $0.replace(with: ["t1", "t2"], startAt: 0) }

        var invalidated = false
        withObservationTracking {
            _ = store.queues
        } onChange: {
            invalidated = true
        }

        store.setActivePosition(42.5)
        XCTAssertFalse(invalidated, "setActivePosition must not invalidate @Observable queues observers")
        XCTAssertEqual(store.active.position, 42.5, accuracy: 0.001)
    }

    func testPlayInNamedQueueCoalescesToSinglePersistenceWrite() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: CoreArchitectureRegressionTests.self).url(forResource: "sample", withExtension: "mp3"))
        try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("a.mp3"))
        try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("b.mp3"))

        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Art"))
        )
        await library.rescan()
        let ids = library.tracks.map(\.id)

        let writeCount = AtomicCounter()
        let queues = QueueStore(directory: state, persistenceDelay: 0.08, onDidWrite: { _ in writeCount.increment() })
        let history = PlayHistoryStore(directory: state)
        let player = PlayerController(
            library: library,
            queues: queues,
            history: history,
            engine: AudioEngine(),
            settingsURL: state.appendingPathComponent("settings.json")
        )
        defer { player.shutdown() }

        player.playInNamedQueue(ids, name: "Album Mix", startAt: 0, shuffle: true)
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertEqual(writeCount.value, 1, "playInNamedQueue must coalesce create/activate/shuffle to 1 disk write")
        XCTAssertEqual(queues.active.name, "Album Mix")
        XCTAssertTrue(queues.active.shuffle)
    }

    func testSortFavouritesParity() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        for name in ["a.mp3", "b.mp3", "c.mp3"] {
            try Data("x".utf8).write(to: docs.appendingPathComponent(name))
        }
        let reader = StubReader()
        reader.byName["a.mp3"] = TrackMetadata(title: "Zeta", duration: 10)
        reader.byName["b.mp3"] = TrackMetadata(title: "Alpha", duration: 10)
        reader.byName["c.mp3"] = TrackMetadata(title: "Beta", duration: 10)

        let store = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: reader,
            artwork: ArtworkCache(directory: state.appendingPathComponent("Art"))
        )
        await store.rescan()

        let zeta = try XCTUnwrap(store.tracks.first { $0.title == "Zeta" })
        let alpha = try XCTUnwrap(store.tracks.first { $0.title == "Alpha" })
        let beta = try XCTUnwrap(store.tracks.first { $0.title == "Beta" })

        store.toggleFavourite(zeta.id)
        store.toggleFavourite(alpha.id)
        store.toggleFavourite(beta.id)

        let history = PlayHistoryStore(directory: state)
        history.recordPlay(beta.id)
        history.recordPlay(beta.id)
        history.recordPlay(zeta.id)

        store.sortFavourites(by: .nameAscending, history: history)
        XCTAssertEqual(store.favouritesOrder, [alpha.id, beta.id, zeta.id])
        XCTAssertEqual(store.orderedFavourites(history: history).map(\.id), [alpha.id, beta.id, zeta.id])

        store.sortFavourites(by: .nameDescending, history: history)
        XCTAssertEqual(store.favouritesOrder, [zeta.id, beta.id, alpha.id])
        XCTAssertEqual(store.orderedFavourites(history: history).map(\.id), [zeta.id, beta.id, alpha.id])

        store.sortFavourites(by: .mostPlayed, history: history)
        XCTAssertEqual(store.favouritesOrder, [beta.id, zeta.id, alpha.id])
        XCTAssertEqual(store.orderedFavourites(history: history).map(\.id), [beta.id, zeta.id, alpha.id])
    }

    func testMetadataReaderSiblingArtworkCacheScansDirectoryOncePerFolder() async throws {
        let dir = makeTempDir()
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        try png.write(to: dir.appendingPathComponent("track_0.png"))
        try png.write(to: dir.appendingPathComponent("track_5.jpg"))

        var urls: [URL] = []
        for i in 0..<10 {
            let fileURL = dir.appendingPathComponent("track_\(i).webm")
            try Data("placeholder".utf8).write(to: fileURL)
            urls.append(fileURL)
        }

        let cache = SiblingArtworkCache()
        let reader = MetadataReader()
        var foundArtworkCount = 0
        for url in urls {
            let meta = await reader.read(url, siblingCache: cache)
            if meta.artwork != nil {
                foundArtworkCount += 1
            }
        }

        XCTAssertEqual(cache.directoryScanCount, 1, "SiblingArtworkCache must scan the directory only once for all 10 files")
        XCTAssertEqual(foundArtworkCount, 2)
    }

    func testAudioHeaderParserNonFLACAndTruncatedFLACSafety() async throws {
        let mp3URL = try XCTUnwrap(Bundle(for: CoreArchitectureRegressionTests.self).url(forResource: "art-v23", withExtension: "mp3"))
        XCTAssertNotEqual(AudioHeaderParser.detectFormat(url: mp3URL), .flac)

        let flacSource = try XCTUnwrap(Bundle(for: CoreArchitectureRegressionTests.self).url(forResource: "art", withExtension: "flac"))
        let flacData = try Data(contentsOf: flacSource)
        let dir = makeTempDir()
        for length in [0, 3, 4, 7, 50, 200, 2000] {
            let truncatedURL = dir.appendingPathComponent("trunc_\(length).flac")
            try flacData.prefix(length).write(to: truncatedURL)
            _ = AudioHeaderParser.detectFormat(url: truncatedURL)
            _ = await AudioHeaderParser.parse(url: truncatedURL)
        }
    }

    func testFolderScannerScanRootCollectsFilesAndManifestsInSinglePass() throws {
        let root = makeTempDir()
        let sub = root.appendingPathComponent("AlbumA")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: sub.appendingPathComponent("song.flac"))
        let manifest = CloudFolderManifest(
            sourceURL: "https://drive.google.com/drive/folders/abc123",
            remoteID: "abc123",
            cloudKind: .cloudGoogleDrive,
            lastSyncedEpochMs: 1_700_000_000_000,
            tracks: ["id1": "song.flac"],
            providerID: BuiltInProviderID.googleDrive
        )
        try CloudExporter.saveManifest(manifest, in: sub)

        let scanned = try XCTUnwrap(FolderScanner.scanRoot(root: root))
        XCTAssertEqual(scanned.files.map(\.relativePath), ["AlbumA/song.flac"])
        XCTAssertEqual(scanned.manifests["AlbumA"]?.remoteID, "abc123")
    }
}

// MARK: - Test Helpers

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int { lock.withLock { _value } }

    func increment() {
        lock.withLock { _value += 1 }
    }
}

@MainActor
private final class CheckedContinuationBox {
    private var resumed = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if resumed { return }
        await withCheckedContinuation { cont in
            if resumed {
                cont.resume()
            } else {
                continuation = cont
            }
        }
    }

    func resumeIfNeeded() {
        guard !resumed else { return }
        resumed = true
        continuation?.resume()
        continuation = nil
    }
}

private actor AlwaysAllowedGate: CloudProbeNetworkGate {
    func isAllowed(wifiOnly: Bool) async -> Bool { true }
    func setOnBecameAllowed(_ handler: (@Sendable () -> Void)?) async {}
}

private struct StaticCloudPlaylistFetcher: CloudPlaylistFetching {
    let result: CloudPlaylistResult
    func fetchPlaylist(sourceURL: String, cookie: String?, kindHint: LibraryRoot.Kind?) async throws -> CloudPlaylistResult {
        result
    }
}

private final class CountingCloudPlaylistFetcher: CloudPlaylistFetching, @unchecked Sendable {
    private let lock = NSLock()
    private let fetchCounter: AtomicCounter
    private var currentResult: CloudPlaylistResult
    private let updatedResult: CloudPlaylistResult

    init(fetchCounter: AtomicCounter, initialResult: CloudPlaylistResult, updatedResult: CloudPlaylistResult) {
        self.fetchCounter = fetchCounter
        self.currentResult = initialResult
        self.updatedResult = updatedResult
    }

    func switchToUpdatedResult() {
        lock.withLock { currentResult = updatedResult }
    }

    func fetchPlaylist(sourceURL: String, cookie: String?, kindHint: LibraryRoot.Kind?) async throws -> CloudPlaylistResult {
        fetchCounter.increment()
        return lock.withLock { currentResult }
    }
}

private struct ReentrantTestProvider: CloudSourceProvider {
    let id = "ext.reentrant"
    let displayName = "Reentrant Test"
    let badgeLabel = "Reentrant"
    let rootKind = LibraryRoot.Kind.cloudExtension
    let trackCloudSource = "ext.reentrant"
    let supportsTree = false
    let supportsCookie = false

    func canHandle(rawText: String, extractedURL: String) -> CloudMatchResult? {
        let candidate = extractedURL.isEmpty ? rawText : extractedURL
        guard candidate.contains("reentrant.example") else { return nil }
        return CloudMatchResult(
            providerID: id,
            kind: .cloudExtension,
            extractedURL: candidate,
            normalizedURL: candidate,
            remoteID: "PLreentrant",
            itemKind: "playlist"
        )
    }

    func fetchCollection(sourceURL: String, cookie: String?) async throws -> CloudPlaylistResult {
        CloudPlaylistResult(kind: .cloudExtension, remoteID: "PLreentrant", title: "Cloud Root", tracks: [], providerID: id)
    }

    func resolveStream(track: Track, root: LibraryRoot?, forceRefresh: Bool) async throws -> CloudStreamResult {
        CloudStreamResult(url: URL(string: "https://reentrant.example/stream.mp3")!, headers: [:], fileExtension: "mp3", expiresAt: Date().addingTimeInterval(600))
    }
}
