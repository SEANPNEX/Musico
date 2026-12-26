import XCTest
@testable import Musico

@MainActor
final class QueueStoreTests: XCTestCase {
    private var dir: URL!
    override func setUp() { dir = makeTempDir() }

    func testStartsWithOneQueue() {
        let store = QueueStore(directory: dir)
        XCTAssertEqual(store.queues.map(\.name), ["Queue 1"])
        XCTAssertEqual(store.active.id, store.activeID)
    }

    func testAddQueueUsesNextFreeDefaultName() {
        let store = QueueStore(directory: dir)
        store.addQueue(name: nil)
        store.addQueue(name: "Gym")
        store.addQueue(name: "  ")
        XCTAssertEqual(store.queues.map(\.name), ["Queue 1", "Queue 2", "Gym", "Queue 3"])
    }

    func testCannotDeleteLastQueue() {
        let store = QueueStore(directory: dir)
        store.delete(store.activeID)
        XCTAssertEqual(store.queues.count, 1)
    }

    func testDeletingActiveActivatesNeighbour() {
        let store = QueueStore(directory: dir)
        let first = store.activeID
        let second = store.addQueue(name: nil)
        store.setActive(second)
        store.delete(second)
        XCTAssertEqual(store.activeID, first)
        XCTAssertEqual(store.queues.count, 1)
    }

    func testEachQueueKeepsOwnIndexAndPosition() {
        let store = QueueStore(directory: dir)
        let first = store.activeID
        store.updateActive { $0.replace(with: ["a", "b"], startAt: 1); $0.position = 30 }
        let second = store.addQueue(name: nil)
        store.setActive(second)
        store.updateActive { $0.replace(with: ["x"], startAt: 0); $0.position = 5 }
        store.setActive(first)
        XCTAssertEqual(store.active.currentTrackID, "b")
        XCTAssertEqual(store.active.position, 30)
        store.setActive(UUID())
        XCTAssertEqual(store.activeID, first)
    }

    func testPersistsAcrossInstances() {
        let store = QueueStore(directory: dir)
        let second = store.addQueue(name: "Two")
        store.setActive(second)
        store.updateActive { $0.replace(with: ["a", "b"], startAt: 1); $0.position = 12 }
        store.flushPersistence()
        let reloaded = QueueStore(directory: dir)
        XCTAssertEqual(reloaded.queues, store.queues)
        XCTAssertEqual(reloaded.activeID, second)
    }

    func testRemoveTracksAppliesToAllQueues() {
        let store = QueueStore(directory: dir)
        store.updateActive { $0.replace(with: ["a", "b"], startAt: 1) }
        let second = store.addQueue(name: nil)
        store.update(second) { $0.replace(with: ["b", "c"], startAt: 0) }
        store.removeTracks(["b"])
        XCTAssertEqual(store.queues.map(\.trackIDs), [["a"], ["c"]])
        XCTAssertEqual(store.queues.map(\.currentTrackID), ["a", "c"])
    }

    func testPositionTicksStayInMemoryUntilSaved() {
        let store = QueueStore(directory: dir)
        store.updateActive { $0.replace(with: ["a", "b"], startAt: 0) }
        store.setActivePosition(42)
        XCTAssertEqual(store.active.position, 42)
        XCTAssertEqual(QueueStore(directory: dir).active.position, 0)
        store.save()
        XCTAssertEqual(QueueStore(directory: dir).active.position, 42)
    }

    func testViewedQueueInitializesToPlayingQueueAndSelectsIndependently() {
        let store = QueueStore(directory: dir)
        XCTAssertEqual(store.viewedQueueID, store.playingQueueID)
        XCTAssertEqual(store.playingQueueID, store.activeID)

        let second = store.addQueue(name: "Second")
        XCTAssertEqual(store.viewedQueueID, store.playingQueueID)

        store.selectViewedQueue(second)
        XCTAssertEqual(store.viewedQueueID, second)
        XCTAssertNotEqual(store.playingQueueID, second)

        // Deleting viewed queue falls back cleanly without changing playingQueueID
        store.delete(second)
        XCTAssertEqual(store.viewedQueueID, store.playingQueueID)
    }

    func testAppNavigationDefaultsToQueues() {
        let nav = AppNavigation()
        XCTAssertEqual(nav.selectedTab, .queues)
        XCTAssertEqual(nav.sidebarSelection, .queues)
        XCTAssertNil(nav.sidePanel)
        XCTAssertFalse(nav.showCommandPalette)
    }

    func testAppNavigationPersistsSidebarAndSidePanelAndTogglesPanel() {
        let suiteName = "AppNavigationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let nav = AppNavigation(defaults: defaults)
        nav.selectSidebar(.albums)
        nav.toggleSidePanel(.lyrics)
        XCTAssertEqual(nav.sidebarSelection, .albums)
        XCTAssertEqual(nav.sidePanel, .lyrics)

        // Playlist UUID selection should not overwrite top-level persistence.
        nav.selectSidebar(.playlist(UUID()))

        let reloaded = AppNavigation(defaults: defaults)
        XCTAssertEqual(reloaded.sidebarSelection, .albums)
        XCTAssertEqual(reloaded.sidePanel, .lyrics)

        reloaded.toggleSidePanel(.lyrics)
        XCTAssertNil(reloaded.sidePanel)
        reloaded.toggleSidePanel(.queue)
        XCTAssertEqual(reloaded.sidePanel, .queue)

        // Queue panel is suppressed when main selection is .queues.
        reloaded.selectSidebar(.queues)
        reloaded.toggleSidePanel(.queue)
        XCTAssertNil(reloaded.sidePanel)
    }

    func testRemapTracksUpdatesAllQueuesPreservingOrderAndCurrentIndex() {
        let store = QueueStore(directory: dir)
        store.updateActive {
            $0.replace(with: ["c1", "c2", "keep"], startAt: 1)
            $0.position = 42
        }
        let second = store.addQueue(name: "Secondary", trackIDs: ["c2", "c1"], startAt: 0)

        store.remapTracks(["c1": "l1", "c2": "l2"])

        XCTAssertEqual(store.active.trackIDs, ["l1", "l2", "keep"])
        XCTAssertEqual(store.active.currentIndex, 1)
        XCTAssertEqual(store.active.currentTrackID, "l2")
        XCTAssertEqual(store.active.position, 42)
        XCTAssertEqual(store.queues.first { $0.id == second }?.trackIDs, ["l2", "l1"])

        store.flushPersistence()
        let reloaded = QueueStore(directory: dir)
        XCTAssertEqual(reloaded.active.trackIDs, ["l1", "l2", "keep"])
        XCTAssertEqual(reloaded.queues.first { $0.id == second }?.trackIDs, ["l2", "l1"])
    }

    func testDeleteQueueWithUndoRefusesLastRemainingQueue() {
        let store = QueueStore(directory: dir)
        XCTAssertNil(store.deleteQueueWithUndo(store.activeID))
        XCTAssertNil(store.deleteQueueWithUndo(UUID()))
        XCTAssertEqual(store.queues.count, 1)
    }

    func testDeleteQueueWithUndoRestoresAtOriginalIndexAndActiveViewedState() throws {
        let store = QueueStore(directory: dir)
        let first = store.activeID
        let second = store.addQueue(name: "Middle", trackIDs: ["t1", "t2"], startAt: 1)
        let third = store.addQueue(name: "Third", trackIDs: ["t3"], startAt: 0)
        store.update(second) { $0.position = 42 }

        // Case 1: Deleted queue is both active and viewed.
        store.setActive(second)
        store.selectViewedQueue(second)
        let activeViewedRecord = try XCTUnwrap(store.deleteQueueWithUndo(second))
        XCTAssertEqual(activeViewedRecord.index, 1)
        XCTAssertTrue(activeViewedRecord.wasActive)
        XCTAssertTrue(activeViewedRecord.wasViewed)
        XCTAssertEqual(activeViewedRecord.queue.trackIDs, ["t1", "t2"])
        XCTAssertEqual(activeViewedRecord.queue.position, 42)
        XCTAssertEqual(store.queues.map(\.id), [first, third])
        XCTAssertEqual(store.activeID, third)
        XCTAssertEqual(store.viewedQueueID, third)

        store.restoreDeletedQueue(activeViewedRecord)
        XCTAssertEqual(store.queues.map(\.id), [first, second, third])
        XCTAssertEqual(store.activeID, second)
        XCTAssertEqual(store.viewedQueueID, second)
        XCTAssertEqual(store.active.trackIDs, ["t1", "t2"])
        XCTAssertEqual(store.active.currentIndex, 1)
        XCTAssertEqual(store.active.position, 42)

        // Persisted across reload.
        store.flushPersistence()
        let reloaded = QueueStore(directory: dir)
        XCTAssertEqual(reloaded.queues.map(\.id), [first, second, third])
        XCTAssertEqual(reloaded.activeID, second)

        // Case 2: Deleted queue is viewed only (not active).
        store.setActive(first)
        store.selectViewedQueue(second)
        let viewedOnlyRecord = try XCTUnwrap(store.deleteQueueWithUndo(second))
        XCTAssertFalse(viewedOnlyRecord.wasActive)
        XCTAssertTrue(viewedOnlyRecord.wasViewed)
        XCTAssertEqual(store.activeID, first)
        XCTAssertEqual(store.viewedQueueID, third)

        store.restoreDeletedQueue(viewedOnlyRecord)
        XCTAssertEqual(store.queues.map(\.id), [first, second, third])
        XCTAssertEqual(store.activeID, first)
        XCTAssertEqual(store.viewedQueueID, second)

        // Case 3: Deleted queue is active only (not viewed).
        store.setActive(second)
        store.selectViewedQueue(third)
        let activeOnlyRecord = try XCTUnwrap(store.deleteQueueWithUndo(second))
        XCTAssertTrue(activeOnlyRecord.wasActive)
        XCTAssertFalse(activeOnlyRecord.wasViewed)
        XCTAssertEqual(store.activeID, third)
        XCTAssertEqual(store.viewedQueueID, third)

        store.restoreDeletedQueue(activeOnlyRecord)
        XCTAssertEqual(store.queues.map(\.id), [first, second, third])
        XCTAssertEqual(store.activeID, second)
        XCTAssertEqual(store.viewedQueueID, third)

        // Restoring an already-existing queue ID is a no-op.
        store.restoreDeletedQueue(activeOnlyRecord)
        XCTAssertEqual(store.queues.count, 3)

        // Clamps insertion index safely if other queues were removed before undo.
        store.setActive(first)
        store.selectViewedQueue(first)
        let thirdRecord = try XCTUnwrap(store.deleteQueueWithUndo(third))
        XCTAssertEqual(thirdRecord.index, 2)
        store.delete(second)
        XCTAssertEqual(store.queues.count, 1)
        store.restoreDeletedQueue(thirdRecord)
        XCTAssertEqual(store.queues.map(\.id), [first, third])
    }

    func testPlayerControllerDeleteQueueWithUndoRestoresPlaybackAndEphemeralTracks() async throws {
        let stateDir = makeTempDir()
        let docsDir = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: QueueStoreTests.self).url(forResource: "sample", withExtension: "mp3"))
        for name in ["a.mp3", "b.mp3"] {
            try FileManager.default.copyItem(at: fixture, to: docsDir.appendingPathComponent(name))
        }
        let library = LibraryStore(
            directory: stateDir,
            documentsURL: docsDir,
            reader: StubReader(),
            artwork: ArtworkCache(directory: stateDir.appendingPathComponent("Art"))
        )
        await library.rescan()

        let queues = QueueStore(directory: stateDir)
        let history = PlayHistoryStore(directory: stateDir)
        let player = PlayerController(
            library: library,
            queues: queues,
            history: history,
            engine: AudioEngine(),
            settingsURL: stateDir.appendingPathComponent("settings.json")
        )
        defer { player.shutdown() }

        let aID = try XCTUnwrap(library.tracks.first { $0.relativePath == "a.mp3" }?.id)
        let bID = try XCTUnwrap(library.tracks.first { $0.relativePath == "b.mp3" }?.id)
        let firstID = queues.activeID

        // Refuses deleting the only remaining queue.
        XCTAssertNil(player.deleteQueueWithUndo(firstID))
        XCTAssertEqual(queues.queues.count, 1)

        player.play([aID], startAt: 0)
        XCTAssertTrue(player.isPlaying)

        // Register an ephemeral track and place it in a middle queue.
        let ephemeralID = "\(Track.ephemeralIDPrefix)com.test.ext:song-42"
        let ephemeralTrack = Track(
            id: ephemeralID,
            rootID: UUID(),
            relativePath: "song-42",
            title: "Ephemeral Song",
            artist: "Cloud Artist",
            album: "Cloud Album",
            albumArtist: "Cloud Artist",
            trackNumber: 1,
            discNumber: 1,
            duration: 180,
            fileSize: 0,
            modified: Date(timeIntervalSince1970: 0),
            hasEmbeddedLyrics: false,
            dateAdded: Date(timeIntervalSince1970: 0),
            cloudSource: "com.test.ext",
            remoteTrackID: "song-42",
            isEphemeral: true
        )
        library.registerEphemeralTracks([ephemeralTrack])

        let middleID = queues.addQueue(name: "Ephemeral Queue", trackIDs: [ephemeralID, bID], startAt: 0)
        let tailID = queues.addQueue(name: "Tail Queue", trackIDs: [bID], startAt: 0)
        queues.selectViewedQueue(middleID)
        XCTAssertNotNil(library.track(ephemeralID))

        // Deleting inactive queue prunes its unreferenced ephemeral track without disturbing active playback.
        let removedInactive = try XCTUnwrap(player.deleteQueueWithUndo(middleID))
        XCTAssertEqual(removedInactive.index, 1)
        XCTAssertFalse(removedInactive.wasActive)
        XCTAssertTrue(removedInactive.wasViewed)
        XCTAssertFalse(removedInactive.wasPlaying)
        XCTAssertEqual(removedInactive.ephemeralTracks.map(\.id), [ephemeralID])
        XCTAssertNil(library.track(ephemeralID))
        XCTAssertEqual(queues.queues.map(\.id), [firstID, tailID])
        XCTAssertEqual(queues.activeID, firstID)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentTrack?.id, aID)

        // Restoring inactive queue re-inserts it at index 1, restores viewedQueueID, and re-registers ephemeral tracks.
        player.restoreDeletedQueue(removedInactive)
        XCTAssertEqual(queues.queues.map(\.id), [firstID, middleID, tailID])
        XCTAssertEqual(queues.viewedQueueID, middleID)
        XCTAssertEqual(queues.activeID, firstID)
        XCTAssertNotNil(library.track(ephemeralID))
        XCTAssertTrue(player.isPlaying)

        // Deleting active playing queue captures position & playing state, pauses playback, and switches to fallback.
        player.playTrack(inQueue: tailID, at: 0)
        queues.selectViewedQueue(tailID)
        player.seek(to: 15)
        XCTAssertTrue(player.isPlaying)

        let removedActive = try XCTUnwrap(player.deleteQueueWithUndo(tailID))
        XCTAssertEqual(removedActive.index, 2)
        XCTAssertTrue(removedActive.wasActive)
        XCTAssertTrue(removedActive.wasViewed)
        XCTAssertTrue(removedActive.wasPlaying)
        XCTAssertEqual(removedActive.queue.position, 15, accuracy: 0.6)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNotEqual(queues.activeID, tailID)

        // Restoring active queue resumes playback at the saved position and index.
        player.restoreDeletedQueue(removedActive)
        XCTAssertEqual(queues.queues.map(\.id), [firstID, middleID, tailID])
        XCTAssertEqual(queues.activeID, tailID)
        XCTAssertEqual(queues.viewedQueueID, tailID)
        XCTAssertEqual(player.currentTrack?.id, bID)
        XCTAssertEqual(player.currentTime, 15, accuracy: 0.6)
        XCTAssertTrue(player.isPlaying)

        // Deleting a paused active queue restores it paused.
        player.pause()
        XCTAssertFalse(player.isPlaying)
        let removedPaused = try XCTUnwrap(player.deleteQueueWithUndo(tailID))
        XCTAssertFalse(removedPaused.wasPlaying)
        player.restoreDeletedQueue(removedPaused)
        XCTAssertEqual(queues.activeID, tailID)
        XCTAssertEqual(player.currentTrack?.id, bID)
        XCTAssertFalse(player.isPlaying)
    }
}
