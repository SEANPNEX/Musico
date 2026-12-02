import SwiftUI
import UIKit
import XCTest
@testable import Musico

final class AppLayoutTests: XCTestCase {
    func testWideRegularWindowUsesTheSidebar() {
        XCTAssertEqual(AppLayout.resolve(width: 1024, compactWidth: false, phone: false), .sidebar)
        XCTAssertEqual(AppLayout.resolve(width: AppLayout.minimumSidebarWidth, compactWidth: false, phone: false), .sidebar)
    }

    func testNarrowWindowKeepsTabs() {
        XCTAssertEqual(AppLayout.resolve(width: AppLayout.minimumSidebarWidth - 1, compactWidth: false, phone: false), .tabs)
    }

    func testCompactWidthKeepsTabsEvenWhenWide() {
        XCTAssertEqual(AppLayout.resolve(width: 1024, compactWidth: true, phone: false), .tabs)
    }

    func testPhoneKeepsTabsInLandscape() {
        XCTAssertEqual(AppLayout.resolve(width: 932, compactWidth: false, phone: true), .tabs)
    }

    func testMacCatalystAlwaysUsesInWindowPlayer() {
        XCTAssertTrue(AppLayout.usesInWindowPlayer(for: .tabs, isMacCatalyst: true))
        XCTAssertTrue(AppLayout.usesInWindowPlayer(for: .sidebar, isMacCatalyst: true))
        XCTAssertFalse(AppLayout.usesInWindowPlayer(for: .tabs, isMacCatalyst: false))
        XCTAssertTrue(AppLayout.usesInWindowPlayer(for: .sidebar, isMacCatalyst: false))
    }

    func testPlayerBarVolumeControlsThreshold() {
        XCTAssertFalse(PlayerBar.showsVolumeControls(forWidth: 740))
        XCTAssertFalse(PlayerBar.showsVolumeControls(forWidth: PlayerBar.volumeControlsMinWidth - 1))
        XCTAssertTrue(PlayerBar.showsVolumeControls(forWidth: PlayerBar.volumeControlsMinWidth))
        XCTAssertTrue(PlayerBar.showsVolumeControls(forWidth: 1200))
    }

    func testMiniPlayerExtendedTransportThreshold() {
        XCTAssertFalse(MiniPlayerView.showsExtendedTransport(forWidth: 420))
        XCTAssertFalse(MiniPlayerView.showsExtendedTransport(forWidth: MiniPlayerView.extendedTransportMinWidth - 1))
        XCTAssertTrue(MiniPlayerView.showsExtendedTransport(forWidth: MiniPlayerView.extendedTransportMinWidth))
        XCTAssertTrue(MiniPlayerView.showsExtendedTransport(forWidth: 680))
    }

    func testStableCardGridUsesFixedCardSizeOnCatalystAndRegularWidths() {
        XCTAssertTrue(StableCardGridLayout.usesFixedCardSize(compactWidth: false, isMacCatalyst: true))
        XCTAssertTrue(StableCardGridLayout.usesFixedCardSize(compactWidth: true, isMacCatalyst: true))
        XCTAssertTrue(StableCardGridLayout.usesFixedCardSize(compactWidth: false, isMacCatalyst: false))
        XCTAssertFalse(StableCardGridLayout.usesFixedCardSize(compactWidth: true, isMacCatalyst: false))
    }

    func testStableCardGridKeepsCardWidthConstantAcrossInspectorWidths() {
        let playlists = StableCardGridLayout.playlists
        let albums = StableCardGridLayout.albums
        let candidateWidths: [CGFloat] = [968, 768, 608, 440]

        for width in candidateWidths {
            XCTAssertEqual(playlists.resolvedCardWidth(forAvailableWidth: width), playlists.cardWidth)
            XCTAssertEqual(albums.resolvedCardWidth(forAvailableWidth: width), albums.cardWidth)
        }

        XCTAssertEqual(playlists.columnCount(forAvailableWidth: 968), 5)
        XCTAssertEqual(playlists.columnCount(forAvailableWidth: 608), 3)
        XCTAssertEqual(playlists.columns(forAvailableWidth: 608, usesFixedSize: true).count, 3)

        XCTAssertEqual(albums.columnCount(forAvailableWidth: 968), 5)
        XCTAssertEqual(albums.columnCount(forAvailableWidth: 608), 3)
        XCTAssertEqual(albums.columns(forAvailableWidth: 608, usesFixedSize: true).count, 3)

        XCTAssertEqual(playlists.resolvedCardWidth(forAvailableWidth: 120), 120)
        XCTAssertEqual(playlists.columnCount(forAvailableWidth: 120), 1)
    }

    func testStableCardGridResolvedGridWidthMatchesColumnTrackSpan() {
        let albums = StableCardGridLayout.albums
        let playlists = StableCardGridLayout.playlists

        XCTAssertEqual(albums.resolvedGridWidth(forAvailableWidth: 1054), 904)
        XCTAssertEqual(albums.resolvedGridWidth(forAvailableWidth: 718), 536)
        XCTAssertEqual(albums.resolvedGridWidth(forAvailableWidth: 120), 120)

        XCTAssertEqual(playlists.resolvedGridWidth(forAvailableWidth: 968), 952)
        XCTAssertEqual(playlists.resolvedGridWidth(forAvailableWidth: 750), 564)

        for invalid in [CGFloat(0), CGFloat(-10), CGFloat.nan, CGFloat.infinity] {
            XCTAssertNil(albums.resolvedGridWidth(forAvailableWidth: invalid))
            XCTAssertNil(playlists.resolvedGridWidth(forAvailableWidth: invalid))
        }

        for width in [CGFloat(1278), 1054, 968, 750, 608, 440, 120] {
            let albumGridWidth = try? XCTUnwrap(albums.resolvedGridWidth(forAvailableWidth: width))
            let playlistGridWidth = try? XCTUnwrap(playlists.resolvedGridWidth(forAvailableWidth: width))
            XCTAssertNotNil(albumGridWidth)
            XCTAssertNotNil(playlistGridWidth)
            if let albumGridWidth {
                XCTAssertLessThanOrEqual(albumGridWidth, width)
            }
            if let playlistGridWidth {
                XCTAssertLessThanOrEqual(playlistGridWidth, width)
            }
        }
    }

    func testStableCardGridAvailableContentWidthAccountsForPadding() {
        XCTAssertEqual(
            StableCardGridLayout.availableContentWidth(
                containerWidth: 800,
                horizontalPadding: 20
            ),
            760
        )
        XCTAssertEqual(
            StableCardGridLayout.availableContentWidth(
                containerWidth: 32,
                horizontalPadding: 20
            ),
            0
        )
        XCTAssertEqual(
            StableCardGridLayout.availableContentWidth(
                containerWidth: .nan,
                horizontalPadding: 20
            ),
            0
        )
    }

    @MainActor
    func testSidebarAutoCollapseThresholdForInspector() {
        XCTAssertTrue(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 834, inspectorPresented: true))
        XCTAssertTrue(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 939, inspectorPresented: true))
        XCTAssertFalse(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 834, inspectorPresented: false))
        XCTAssertFalse(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 940, inspectorPresented: true))
        XCTAssertFalse(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 1032, inspectorPresented: true))
        XCTAssertFalse(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 1200, inspectorPresented: true))
        XCTAssertFalse(SidebarRootView.shouldCollapseLeadingSidebar(forWindowWidth: 0, inspectorPresented: true))
    }

    func testStableCardGridColumnsRemainCompressible() {
        let layout = StableCardGridLayout.playlists
        let columns = layout.columns(forAvailableWidth: 608, usesFixedSize: true)
        XCTAssertEqual(columns.count, 3)
        for column in columns {
            if case .flexible(let minimum, let maximum) = column.size {
                XCTAssertEqual(minimum, 0)
                XCTAssertEqual(maximum, layout.cardWidth)
            } else {
                XCTFail("Expected .flexible GridItem, got \(column.size)")
            }
        }
    }

    func testStableCardGridShouldAnimateColumnReflowOnlyOnLineChanges() {
        let albums = StableCardGridLayout.albums
        XCTAssertFalse(albums.shouldAnimateColumnReflow(previousAvailableWidth: 0, newAvailableWidth: 752, usesFixedSize: true))
        XCTAssertEqual(albums.columnCount(forAvailableWidth: 752), 4)
        XCTAssertEqual(albums.columnCount(forAvailableWidth: 724), 4)
        XCTAssertFalse(albums.shouldAnimateColumnReflow(previousAvailableWidth: 752, newAvailableWidth: 724, usesFixedSize: true))
        XCTAssertTrue(albums.shouldAnimateColumnReflow(previousAvailableWidth: 752, newAvailableWidth: 452, usesFixedSize: true))
        XCTAssertFalse(albums.shouldAnimateColumnReflow(previousAvailableWidth: 752, newAvailableWidth: 452, usesFixedSize: false))
        XCTAssertFalse(albums.shouldAnimateColumnReflow(previousAvailableWidth: 150, newAvailableWidth: 100, usesFixedSize: true))

        let playlists = StableCardGridLayout.playlists
        XCTAssertTrue(playlists.shouldAnimateColumnReflow(previousAvailableWidth: 600, newAvailableWidth: 400, usesFixedSize: true))
    }

    @MainActor
    func testSelectSidebarClearsPushedExtensionDetailRoute() {
        let navigation = AppNavigation(defaults: nil)
        navigation.selectSidebar(.extensions)
        navigation.sidebarDetailPath.append(ExtensionDetailRoute(extensionID: "com.test.ext"))
        XCTAssertFalse(navigation.sidebarDetailPath.isEmpty)

        navigation.selectSidebar(.playlists)
        XCTAssertTrue(navigation.sidebarDetailPath.isEmpty)
        XCTAssertEqual(navigation.sidebarSelection, .playlists)
    }

    @MainActor
    func testPlaylistsAndAlbumsGridsShrinkCleanlyWithoutHorizontalOverflow() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No active UIWindowScene available")
        }

        let state = makeTempDir()
        let docs = makeTempDir()
        let reader = StubReader()
        for index in 1...6 {
            let fileName = "album-\(index).mp3"
            try Data("x".utf8).write(to: docs.appendingPathComponent(fileName))
            reader.byName[fileName] = TrackMetadata(
                title: "Song \(index)",
                artist: "Artist \(index)",
                album: "Album \(index)",
                duration: 120
            )
        }
        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: reader,
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork"))
        )
        await library.rescan()
        XCTAssertEqual(library.albums.count, 6)
        for index in 1...6 {
            _ = library.createPlaylist(name: "Playlist \(index)")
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
        defer { player.shutdown() }

        let savedAnimations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(savedAnimations) }

        let views: [AnyView] = [
            AnyView(NavigationStack { PlaylistsView() }),
            AnyView(NavigationStack { AlbumsView() })
        ]

        for rootView in views {
            let window = UIWindow(windowScene: scene)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            window.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
            window.rootViewController = UIHostingController(
                rootView: rootView
                    .environment(library)
                    .environment(queues)
                    .environment(player)
                    .environment(history)
            )
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))

            for narrowedWidth in [CGFloat(452), CGFloat(260)] {
                window.frame = CGRect(x: 0, y: 0, width: narrowedWidth, height: 700)
                window.setNeedsLayout()
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(80))
                window.layoutIfNeeded()

                let scrollViews = collectScrollViews(in: window)
                for scrollView in scrollViews {
                    XCTAssertLessThanOrEqual(
                        scrollView.contentSize.width,
                        window.bounds.width + 1,
                        "Scroll view latched wider than window bounds (\(scrollView.contentSize.width) > \(window.bounds.width))"
                    )
                }
            }
        }
    }

    private func collectScrollViews(in root: UIView) -> [UIScrollView] {
        var result: [UIScrollView] = []
        if let scroll = root as? UIScrollView {
            result.append(scroll)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectScrollViews(in: subview))
        }
        return result
    }

    @MainActor
    func testPlayShuffleButtonsUseCompactWidthOnCatalystAndRegularWidths() {
        XCTAssertTrue(PlayShuffleButtons.usesCompactWidth(compactWidth: false, isMacCatalyst: true))
        XCTAssertTrue(PlayShuffleButtons.usesCompactWidth(compactWidth: true, isMacCatalyst: true))
        XCTAssertTrue(PlayShuffleButtons.usesCompactWidth(compactWidth: false, isMacCatalyst: false))
        XCTAssertFalse(PlayShuffleButtons.usesCompactWidth(compactWidth: true, isMacCatalyst: false))
    }

    @MainActor
    func testSidebarMinWidthMatchesIdealWidthToPreventInspectorCompression() {
        XCTAssertEqual(SidebarRootView.sidebarMinWidth, SidebarRootView.sidebarIdealWidth)
        XCTAssertGreaterThanOrEqual(SidebarRootView.sidebarMaxWidth, SidebarRootView.sidebarIdealWidth)
    }
}
