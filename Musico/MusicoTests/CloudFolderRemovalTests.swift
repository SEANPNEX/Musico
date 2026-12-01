import XCTest
import SwiftUI
#if !targetEnvironment(macCatalyst)
import UIKit
#endif
@testable import Musico

#if !targetEnvironment(macCatalyst)
@MainActor
final class CloudFolderRemovalTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func tearDown() async throws {
        if let previousLanguage {
            LanguageManager.shared.selection = previousLanguage
            self.previousLanguage = nil
        }
        try await super.tearDown()
    }

    // MARK: - 1. FoldersView Root Trailing Swipe Action

    func testFoldersViewTrailingSwipeActionIsNonDestructiveAndOpensConfirmDialog() async throws {
        let context = try await makeCloudContext(kind: .cloudExtension, trackCount: 3)
        defer { context.player.shutdown() }

        let cloudRoot = try XCTUnwrap(context.library.roots.first { $0.kind.isCloud })
        @Bindable var nav = context.navigation
        let host = ZStack {
            NavigationStack(path: $nav.foldersPath) {
                FoldersView()
                    .background { ThemeBackdropView() }
            }
            ToastOverlayView(bottomPadding: 64)
        }
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .environment(context.library)
        .environment(context.queues)
        .environment(context.player)
        .environment(context.history)
        .environment(\.lyricsStore, context.lyricsStore)
        .environment(\.appNavigation, context.navigation)
        .environment(\.downloadManager, context.downloadManager)
        .environment(\.extensionStore, context.extensionStore)
        .environment(\.languageManager, LanguageManager.shared)
        .environment(\.locale, LanguageManager.shared.effectiveLocale)
        .environment(\.toastManager, context.toastManager)
        .environment(\.themeManager, context.themeManager)

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        let collectionView = try await waitForCollectionView(
            in: window,
            expectedMinItemsInSection0: 2
        )
        let targetIndexPath = IndexPath(item: 1, section: 0)
        let config = try XCTUnwrap(
            trailingSwipeConfiguration(for: targetIndexPath, in: collectionView),
            "Expected trailing swipe configuration on cloud root row"
        )
        XCTAssertEqual(config.actions.count, 1)
        let removeAction = try XCTUnwrap(config.actions.first)
        XCTAssertEqual(
            removeAction.style,
            .normal,
            "Confirmation-gated folder swipe action must use .normal style, not .destructive, so UIKit does not delete the UICollectionView cell before confirmation"
        )

        let cell = collectionView.cellForItem(at: targetIndexPath) ?? UIView()
        let firstSwipeDone = expectation(description: "first swipe handler completed")
        var firstPerformed: Bool?
        removeAction.handler(removeAction, cell) { performed in
            firstPerformed = performed
            firstSwipeDone.fulfill()
        }
        await fulfillment(of: [firstSwipeDone], timeout: 2.0)
        XCTAssertNotNil(firstPerformed)

        let firstAlert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Cancel"), in: firstAlert))
        firstAlert.dismiss(animated: true)
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        XCTAssertNotNil(context.library.root(cloudRoot.id), "Cancelling dialog must keep cloud root")
        XCTAssertEqual(collectionView.numberOfItems(inSection: 0), 2)

        // Swipe again and confirm removal cleanly without UICollectionView inconsistency.
        let retryConfig = try XCTUnwrap(trailingSwipeConfiguration(for: targetIndexPath, in: collectionView))
        let retryAction = try XCTUnwrap(retryConfig.actions.first)
        XCTAssertEqual(retryAction.style, .normal)

        let secondSwipeDone = expectation(description: "second swipe handler completed")
        retryAction.handler(retryAction, collectionView.cellForItem(at: targetIndexPath) ?? UIView()) { _ in
            secondSwipeDone.fulfill()
        }
        await fulfillment(of: [secondSwipeDone], timeout: 2.0)

        let confirmAlert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: confirmAlert))
        confirmAlert.dismiss(animated: true)

        try await waitUntil("Cloud root removed from library.roots") {
            context.library.root(cloudRoot.id) == nil
        }
        try await waitUntil("FoldersView UICollectionView updated to 1 root") {
            window.layoutIfNeeded()
            return collectionView.numberOfItems(inSection: 0) == 1
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        XCTAssertTrue(context.library.tracks.filter { $0.rootID == cloudRoot.id }.isEmpty)
    }

    // MARK: - 2. FolderDetailView Subfolder Trailing Swipe Action

    func testFolderDetailSubfolderSwipeActionIsNonDestructive() async throws {
        let context = try await makeCloudContext(
            kind: .cloudGoogleDrive,
            customPaths: ["Disc 1/Song 1.mp3", "Disc 1/Song 2.mp3"]
        )
        defer { context.player.shutdown() }

        let cloudRoot = try XCTUnwrap(context.library.roots.first { $0.kind.isCloud })
        let host = NavigationStack {
            FolderDetailView(ref: FolderRef(root: cloudRoot.id, path: ""))
                .background { ThemeBackdropView() }
        }
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .environment(context.library)
        .environment(context.queues)
        .environment(context.player)
        .environment(context.history)
        .environment(\.lyricsStore, context.lyricsStore)
        .environment(\.appNavigation, context.navigation)
        .environment(\.downloadManager, context.downloadManager)
        .environment(\.extensionStore, context.extensionStore)
        .environment(\.languageManager, LanguageManager.shared)
        .environment(\.locale, LanguageManager.shared.effectiveLocale)
        .environment(\.toastManager, context.toastManager)
        .environment(\.themeManager, context.themeManager)

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        // Row 0 = PlayShuffleButtons, Row 1 = "Disc 1" subfolder.
        let collectionView = try await waitForCollectionView(
            in: window,
            expectedMinItemsInSection0: 2
        )
        let subfolderIndexPath = IndexPath(item: 1, section: 0)
        let config = try XCTUnwrap(
            trailingSwipeConfiguration(for: subfolderIndexPath, in: collectionView),
            "Expected trailing swipe configuration on subfolder row"
        )
        let removeAction = try XCTUnwrap(config.actions.first)
        XCTAssertEqual(
            removeAction.style,
            .normal,
            "Confirmation-gated subfolder swipe action must use .normal style, not .destructive"
        )

        let done = expectation(description: "subfolder swipe handler completed")
        removeAction.handler(removeAction, collectionView.cellForItem(at: subfolderIndexPath) ?? UIView()) { _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2.0)

        let alert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: alert))
        alert.dismiss(animated: true)

        try await waitUntil("Subfolder tracks removed cleanly") {
            context.library.tracks(under: cloudRoot.id, path: "Disc 1").isEmpty
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
    }

    // MARK: - 3. TrackRows Trailing Swipe Delete Action

    func testTrackRowsSwipeDeleteActionIsNonDestructive() async throws {
        let context = try await makeCloudContext(kind: .cloudExtension, trackCount: 2)
        defer { context.player.shutdown() }

        let targetTrack = try XCTUnwrap(context.library.tracks.first)
        let host = ObservedTrackRowsHost()
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .environment(context.library)
        .environment(context.queues)
        .environment(context.player)
        .environment(context.history)
        .environment(\.lyricsStore, context.lyricsStore)
        .environment(\.appNavigation, context.navigation)
        .environment(\.downloadManager, context.downloadManager)
        .environment(\.extensionStore, context.extensionStore)
        .environment(\.languageManager, LanguageManager.shared)
        .environment(\.locale, LanguageManager.shared.effectiveLocale)
        .environment(\.toastManager, context.toastManager)
        .environment(\.themeManager, context.themeManager)

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        let collectionView = try await waitForCollectionView(
            in: window,
            expectedMinItemsInSection0: 2
        )
        let trackIndexPath = IndexPath(item: 0, section: 0)
        let config = try XCTUnwrap(
            trailingSwipeConfiguration(for: trackIndexPath, in: collectionView),
            "Expected trailing swipe configuration on TrackRow"
        )
        let deleteAction = try XCTUnwrap(config.actions.first)
        XCTAssertEqual(
            deleteAction.style,
            .normal,
            "Confirmation-gated track swipe delete must use .normal style, not .destructive"
        )

        let done = expectation(description: "track swipe handler completed")
        deleteAction.handler(deleteAction, collectionView.cellForItem(at: trackIndexPath) ?? UIView()) { _ in
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2.0)

        let alert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: alert))
        alert.dismiss(animated: true)

        try await waitUntil("Track removed cleanly after dialog confirmation") {
            context.library.track(targetTrack.id) == nil
        }
        try await waitUntil("TrackRows UICollectionView updated to 1 item") {
            window.layoutIfNeeded()
            return collectionView.numberOfItems(inSection: 0) == 1
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
    }

    // MARK: - 4. Removing Cloud Root With Sync Error & Unavailable Extension Sections

    func testRemovingCloudRootWithSyncErrorAndUnavailableExtensionUpdatesListCleanly() async throws {
        let state = makeTempDir()
        let docs = makeTempDir()
        let sharedFetcher = DelayedCloudFetcher(
            result: CloudPlaylistResult(
                kind: .cloudGoogleDrive,
                remoteID: "drive-err",
                title: "Drive Fail",
                tracks: [
                    CloudTrackInfo(
                        remoteTrackID: "d1",
                        relativePath: "d1.mp3",
                        title: "D1",
                        artist: "Artist",
                        album: "Album",
                        trackNumber: 1,
                        duration: 120,
                        artworkURL: nil
                    )
                ],
                providerID: BuiltInProviderID.googleDrive
            )
        )
        let registry = CloudProviderRegistry()
        registry.registerExtension(TestYouTubeExtension())

        let seedLibrary = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork")),
            cloudFetcher: sharedFetcher,
            providerRegistry: registry,
            artworkDownloader: { _ in nil }
        )
        sharedFetcher.setResult(CloudPlaylistResult(
            kind: .cloudExtension,
            remoteID: "PLext",
            title: "Missing Later",
            tracks: [
                CloudTrackInfo(
                    remoteTrackID: "y1",
                    relativePath: "y1",
                    title: "Y1",
                    artist: "Artist",
                    album: "Album",
                    trackNumber: 1,
                    duration: 120,
                    artworkURL: nil
                )
            ],
            providerID: "ext.youtube-search"
        ))
        try await seedLibrary.addCloudRoot(sourceURL: "https://music.youtube.com/playlist?list=PLext")

        let emptyRegistry = CloudProviderRegistry()
        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork")),
            cloudFetcher: sharedFetcher,
            providerRegistry: emptyRegistry,
            extensionAvailability: { pid in
                pid == "ext.youtube-search" ? .missing(providerID: pid) : .available
            },
            artworkDownloader: { _ in nil }
        )
        sharedFetcher.setResult(CloudPlaylistResult(
            kind: .cloudGoogleDrive,
            remoteID: "drive-err",
            title: "Drive Fail",
            tracks: [
                CloudTrackInfo(
                    remoteTrackID: "d1",
                    relativePath: "d1.mp3",
                    title: "D1",
                    artist: "Artist",
                    album: "Album",
                    trackNumber: 1,
                    duration: 120,
                    artworkURL: nil
                )
            ],
            providerID: BuiltInProviderID.googleDrive
        ))
        try await library.addCloudRoot(sourceURL: "https://drive.google.com/drive/folders/drive-err")
        let driveRoot = try XCTUnwrap(library.roots.first { $0.kind == .cloudGoogleDrive })
        sharedFetcher.setError(CloudSourceError.networkError("Temporary network failure"))
        await library.rescan()
        XCTAssertNotNil(library.cloudSyncErrors[driveRoot.id])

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
        let nav = AppNavigation()
        let extensionStore = ExtensionStore(
            baseDirectory: state.appendingPathComponent("Extensions"),
            registry: emptyRegistry,
            transport: TestNoopTransport()
        )
        let lyricsStore = LyricsStore(directory: state.appendingPathComponent("Lyrics"))

        var capturedPrompt: DeleteItemPrompt?
        @Bindable var bindNav = nav
        let host = NavigationStack(path: $bindNav.foldersPath) {
            FoldersView()
                .background { ThemeBackdropView() }
        }
        .overlay {
            DeletePromptCaptureView { capturedPrompt = $0 }
        }
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .environment(library)
        .environment(queues)
        .environment(player)
        .environment(history)
        .environment(\.lyricsStore, lyricsStore)
        .environment(\.appNavigation, nav)
        .environment(\.downloadManager, DownloadManager())
        .environment(\.extensionStore, extensionStore)
        .environment(\.languageManager, LanguageManager.shared)
        .environment(\.locale, LanguageManager.shared.effectiveLocale)
        .environment(\.toastManager, ToastManager())
        .environment(\.themeManager, ThemeManager(directory: state.appendingPathComponent("Theme")))

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        // App folder + unavailable extension root + drive root = 3 items in section 0, plus extra sections.
        let collectionView = try await waitForCollectionView(
            in: window,
            expectedMinItemsInSection0: 3
        )
        XCTAssertGreaterThanOrEqual(collectionView.numberOfSections, 3)

        let prompt = try XCTUnwrap(capturedPrompt)
        prompt.confirmFolder(
            rootID: driveRoot.id,
            path: "",
            name: L10n.displayRootName(driveRoot),
            songCount: 1,
            isCloud: true,
            isAppFolderRoot: false,
            library: library,
            lyricsStore: lyricsStore
        )

        let alert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: alert))
        alert.dismiss(animated: true)

        try await waitUntil("Drive root and sync error cleared") {
            library.root(driveRoot.id) == nil && library.cloudSyncErrors[driveRoot.id] == nil
        }
        try await waitUntil("UICollectionView settled without Cloud Sync Issues section") {
            window.layoutIfNeeded()
            return collectionView.numberOfItems(inSection: 0) == 2 && collectionView.numberOfSections == 2
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
    }

    // MARK: - 5. Detail Dismiss & Active Playing Cloud Root

    func testRemovingCloudRootFromFolderDetailViewDismissesCleanly() async throws {
        let context = try await makeCloudContext(kind: .cloudGoogleDrive, trackCount: 4)
        defer { context.player.shutdown() }

        let cloudRoot = try XCTUnwrap(context.library.roots.first { $0.kind.isCloud })
        context.navigation.foldersPath.append(FolderRef(root: cloudRoot.id, path: ""))

        var capturedPrompt: DeleteItemPrompt?
        @Bindable var nav = context.navigation
        let host = ZStack {
            NavigationStack(path: $nav.foldersPath) {
                FoldersView()
                    .background { ThemeBackdropView() }
            }
            .overlay {
                DeletePromptCaptureView { capturedPrompt = $0 }
            }
            ToastOverlayView(bottomPadding: 64)
        }
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .environment(context.library)
        .environment(context.queues)
        .environment(context.player)
        .environment(context.history)
        .environment(\.lyricsStore, context.lyricsStore)
        .environment(\.appNavigation, context.navigation)
        .environment(\.downloadManager, context.downloadManager)
        .environment(\.extensionStore, context.extensionStore)
        .environment(\.languageManager, LanguageManager.shared)
        .environment(\.locale, LanguageManager.shared.effectiveLocale)
        .environment(\.toastManager, context.toastManager)
        .environment(\.themeManager, context.themeManager)

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        try await waitUntil("FolderDetailView captured prompt") {
            window.layoutIfNeeded()
            return capturedPrompt != nil
        }
        try await Task.sleep(for: .milliseconds(300))

        let prompt = try XCTUnwrap(capturedPrompt)
        prompt.confirmFolder(
            rootID: cloudRoot.id,
            path: "",
            name: L10n.displayRootName(cloudRoot),
            songCount: 4,
            isCloud: true,
            isAppFolderRoot: false,
            library: context.library,
            lyricsStore: context.lyricsStore,
            onCompleted: {
                if !context.navigation.foldersPath.isEmpty {
                    context.navigation.foldersPath.removeLast()
                }
            }
        )

        let alert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: alert))
        alert.dismiss(animated: true)

        try await waitUntil("Cloud root removed and detail popped") {
            context.library.root(cloudRoot.id) == nil && context.navigation.foldersPath.isEmpty
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
    }

    func testRemovingActivePlayingCloudRootClearsPlaybackCleanly() async throws {
        previousLanguage = LanguageManager.shared.selection
        LanguageManager.shared.selection = .simplifiedChinese

        let context = try await makeCloudContext(kind: .cloudExtension, trackCount: 2)
        defer { context.player.shutdown() }

        let cloudRoot = try XCTUnwrap(context.library.roots.first { $0.kind.isCloud })
        let trackIDs = context.library.tracks.filter { $0.rootID == cloudRoot.id }.map(\.id)
        context.queues.updateActive { $0.replace(with: trackIDs, startAt: 0) }
        context.player.restore()
        XCTAssertNotNil(context.player.currentTrack)

        context.navigation.selectedTab = .folders

        var capturedPrompt: DeleteItemPrompt?
        let host = RootView(showPlayer: false, layout: .tabs)
            .overlay {
                DeletePromptCaptureView { capturedPrompt = $0 }
            }
            .modifier(DeleteConfirmHostModifier())
            .environment(context.library)
            .environment(context.queues)
            .environment(context.player)
            .environment(context.history)
            .environment(\.lyricsStore, context.lyricsStore)
            .environment(\.appNavigation, context.navigation)
            .environment(\.downloadManager, context.downloadManager)
            .environment(\.extensionStore, context.extensionStore)
            .environment(\.languageManager, LanguageManager.shared)
            .environment(\.locale, LanguageManager.shared.effectiveLocale)
            .environment(\.toastManager, context.toastManager)
            .environment(\.themeManager, context.themeManager)

        let window = try hostInWindow(host, size: sceneSize())
        defer { tearDownWindow(window) }

        try await waitUntil("RootView captured prompt") {
            window.layoutIfNeeded()
            return capturedPrompt != nil
        }

        let prompt = try XCTUnwrap(capturedPrompt)
        prompt.confirmFolder(
            rootID: cloudRoot.id,
            path: "",
            name: L10n.displayRootName(cloudRoot),
            songCount: trackIDs.count,
            isCloud: true,
            isAppFolderRoot: false,
            library: context.library,
            lyricsStore: context.lyricsStore
        )

        let alert = try await waitForAlertController(from: window.rootViewController, timeoutSeconds: 2.0)
        XCTAssertTrue(triggerAlertAction(titled: L10n.tr("Remove from Library"), in: alert))
        alert.dismiss(animated: true)

        try await waitUntil("Active playing cloud root cleared") {
            context.library.root(cloudRoot.id) == nil && context.player.currentTrack == nil
        }
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
    }

    // MARK: - Context & UIKit Inspection Helpers

    private struct TestContext {
        let library: LibraryStore
        let queues: QueueStore
        let history: PlayHistoryStore
        let player: PlayerController
        let lyricsStore: LyricsStore
        let navigation: AppNavigation
        let downloadManager: DownloadManager
        let extensionStore: ExtensionStore
        let themeManager: ThemeManager
        let toastManager: ToastManager
    }

    private func makeCloudContext(
        kind: LibraryRoot.Kind,
        trackCount: Int = 2,
        customPaths: [String]? = nil,
        registerExtensionInStore: Bool = true
    ) async throws -> TestContext {
        let state = makeTempDir()
        let docs = makeTempDir()
        let registry = CloudProviderRegistry()
        if registerExtensionInStore {
            registry.registerExtension(TestYouTubeExtension())
        }

        let paths = customPaths ?? (1...trackCount).map { idx in
            kind == .cloudGoogleDrive ? "Song \(idx).mp3" : "track-\(idx)"
        }
        let items = paths.enumerated().map { offset, rel in
            CloudTrackInfo(
                remoteTrackID: "track-\(offset + 1)",
                relativePath: rel,
                title: "Cloud Song \(offset + 1)",
                artist: kind == .cloudGoogleDrive ? "Google Drive" : "Cloud Artist",
                album: "Cloud Mix",
                trackNumber: offset + 1,
                duration: 180,
                artworkURL: nil
            )
        }
        let result = CloudPlaylistResult(
            kind: kind,
            remoteID: kind == .cloudGoogleDrive ? "drive-folder-1" : "PLtest123",
            title: "Cloud Folder",
            tracks: items,
            providerID: kind == .cloudGoogleDrive ? BuiltInProviderID.googleDrive : "ext.youtube-search"
        )
        let fetcher = DelayedCloudFetcher(result: result)
        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork")),
            cloudFetcher: fetcher,
            providerRegistry: registry,
            artworkDownloader: { _ in nil }
        )

        if kind == .cloudGoogleDrive {
            try await library.addCloudRoot(sourceURL: "https://drive.google.com/drive/folders/drive-folder-1")
        } else if registerExtensionInStore {
            try await library.addCloudRoot(sourceURL: "https://music.youtube.com/playlist?list=PLtest123")
        }

        let queues = QueueStore(directory: state)
        let history = PlayHistoryStore(directory: state)
        let player = PlayerController(
            library: library,
            queues: queues,
            history: history,
            engine: AudioEngine(),
            settingsURL: state.appendingPathComponent("settings.json")
        )
        let extensionStore = ExtensionStore(
            baseDirectory: state.appendingPathComponent("Extensions"),
            registry: registry,
            transport: TestNoopTransport()
        )
        return TestContext(
            library: library,
            queues: queues,
            history: history,
            player: player,
            lyricsStore: LyricsStore(directory: state.appendingPathComponent("Lyrics")),
            navigation: AppNavigation(),
            downloadManager: DownloadManager(),
            extensionStore: extensionStore,
            themeManager: ThemeManager(directory: state.appendingPathComponent("Theme")),
            toastManager: ToastManager()
        )
    }

    private func sceneSize() -> CGSize {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.screen.bounds.size ?? CGSize(width: 390, height: 844)
    }

    private func hostInWindow<Content: View>(_ view: Content, size: CGSize) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func tearDownWindow(_ window: UIWindow) {
        if window.rootViewController?.presentedViewController != nil {
            window.rootViewController?.dismiss(animated: false)
        }
        window.isHidden = true
        window.rootViewController = nil
    }

    private func findCollectionViews(in view: UIView) -> [UICollectionView] {
        var result: [UICollectionView] = []
        if let cv = view as? UICollectionView {
            result.append(cv)
        }
        for subview in view.subviews {
            result.append(contentsOf: findCollectionViews(in: subview))
        }
        return result
    }

    private func waitForCollectionView(
        in window: UIWindow,
        expectedMinItemsInSection0: Int
    ) async throws -> UICollectionView {
        try await waitUntil("UICollectionView ready with >= \(expectedMinItemsInSection0) items") {
            window.layoutIfNeeded()
            return self.findCollectionViews(in: window).contains {
                $0.numberOfSections > 0 && $0.numberOfItems(inSection: 0) >= expectedMinItemsInSection0
            }
        }
        window.layoutIfNeeded()
        return try XCTUnwrap(findCollectionViews(in: window).first {
            $0.numberOfSections > 0 && $0.numberOfItems(inSection: 0) >= expectedMinItemsInSection0
        })
    }

    private func trailingSwipeConfiguration(
        for indexPath: IndexPath,
        in collectionView: UICollectionView
    ) -> UISwipeActionsConfiguration? {
        let layout = collectionView.collectionViewLayout
        let layoutSel = NSSelectorFromString("_trailingSwipeActionsConfigurationForIndexPath:")
        if layout.responds(to: layoutSel),
           let config = layout.perform(layoutSel, with: indexPath)?.takeUnretainedValue() as? UISwipeActionsConfiguration {
            return config
        }
        return nil
    }

    private func topmostPresented(from root: UIViewController?) -> UIViewController? {
        var current = root
        while let next = current?.presentedViewController {
            current = next
        }
        return current === root ? nil : current
    }

    private func waitForAlertController(
        from root: UIViewController?,
        timeoutSeconds: TimeInterval
    ) async throws -> UIAlertController {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let alert = topmostPresented(from: root) as? UIAlertController {
                return alert
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        return try XCTUnwrap(
            topmostPresented(from: root) as? UIAlertController,
            "Expected UIAlertController confirmation dialog"
        )
    }

    private func triggerAlertAction(titled title: String, in alert: UIAlertController) -> Bool {
        guard let action = alert.actions.first(where: { $0.title == title }),
              let handlerObj = action.value(forKey: "handler") else {
            return false
        }
        typealias HandlerBlock = @convention(block) (UIAlertAction) -> Void
        let block = unsafeBitCast(handlerObj as AnyObject, to: HandlerBlock.self)
        block(action)
        return true
    }

    private func waitUntil(_ message: String, timeoutSeconds: TimeInterval = 3.0, condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(condition(), "Timed out: \(message)")
    }
}

private struct DeletePromptCaptureView: View {
    let onCapture: (DeleteItemPrompt) -> Void
    @Environment(DeleteItemPrompt.self) private var deletePrompt: DeleteItemPrompt?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .onAppear {
                if let deletePrompt {
                    onCapture(deletePrompt)
                }
            }
    }
}

private struct ObservedTrackRowsHost: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        List {
            TrackRows(tracks: library.tracks)
        }
    }
}

private struct TestYouTubeExtension: CloudSourceProvider {
    let id = "ext.youtube-search"
    let displayName = "YouTube Search"
    let badgeLabel = "YouTube"
    let rootKind = LibraryRoot.Kind.cloudExtension
    let trackCloudSource = "ext.youtube-search"
    let supportsTree = false
    let supportsCookie = true
    var availableQualities: [CloudQualityOption] { [] }
    var defaultStreamQualityID: String? { nil }
    var defaultDownloadQualityID: String? { nil }

    func canHandle(rawText: String, extractedURL: String) -> CloudMatchResult? {
        let candidate = extractedURL.isEmpty ? rawText : extractedURL
        let lower = candidate.lowercased()
        guard lower.contains("youtube.com") || lower.contains("youtu.be") else { return nil }
        return CloudMatchResult(
            providerID: id,
            kind: .cloudExtension,
            extractedURL: candidate,
            normalizedURL: candidate,
            remoteID: "PLtest123",
            itemKind: "playlist"
        )
    }

    func fetchCollection(sourceURL: String, cookie: String?) async throws -> CloudPlaylistResult {
        CloudPlaylistResult(kind: .cloudExtension, remoteID: "PLtest123", title: "Test YT", tracks: [], providerID: id)
    }

    func resolveStream(track: Track, root: LibraryRoot?, forceRefresh: Bool) async throws -> CloudStreamResult {
        CloudStreamResult(url: URL(string: "https://cdn.example/yt.m4a")!, headers: [:], fileExtension: "m4a", expiresAt: Date().addingTimeInterval(600))
    }
}

private final class DelayedCloudFetcher: CloudPlaylistFetching, @unchecked Sendable {
    private let lock = NSLock()
    private var result: CloudPlaylistResult
    private var error: Error?

    init(result: CloudPlaylistResult) {
        self.result = result
    }

    func setResult(_ result: CloudPlaylistResult) {
        lock.withLock { self.result = result }
    }

    func setError(_ error: Error?) {
        lock.withLock { self.error = error }
    }

    func fetchPlaylist(sourceURL: String, cookie: String?, kindHint: LibraryRoot.Kind?) async throws -> CloudPlaylistResult {
        if let err = lock.withLock({ self.error }) {
            throw err
        }
        return lock.withLock { self.result }
    }
}

private final class TestNoopTransport: CloudHTTPTransport, @unchecked Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        HTTPResponseData(statusCode: 200, headers: [:], data: Data(), finalURL: request.url)
    }
}
#endif
