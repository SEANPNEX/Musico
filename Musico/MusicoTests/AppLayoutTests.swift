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

    func testDetailHeroLayoutRespectsContainerWidthOnCatalyst() {
        XCTAssertFalse(AppLayout.usesWideDetailHero(forWidth: 375, isRegularSizeClass: true, isMacCatalyst: true))
        XCTAssertFalse(AppLayout.usesWideDetailHero(forWidth: 480, isRegularSizeClass: true, isMacCatalyst: true))
        XCTAssertFalse(AppLayout.usesWideDetailHero(forWidth: AppLayout.minimumWideHeroWidth - 1, isRegularSizeClass: true, isMacCatalyst: true))
        XCTAssertTrue(AppLayout.usesWideDetailHero(forWidth: AppLayout.minimumWideHeroWidth, isRegularSizeClass: false, isMacCatalyst: true))
        XCTAssertTrue(AppLayout.usesWideDetailHero(forWidth: 760, isRegularSizeClass: true, isMacCatalyst: true))
        XCTAssertFalse(AppLayout.usesWideDetailHero(forWidth: 600, isRegularSizeClass: false, isMacCatalyst: false))
        XCTAssertTrue(AppLayout.usesWideDetailHero(forWidth: 600, isRegularSizeClass: true, isMacCatalyst: false))
    }

    func testContentSizedSegmentedControlGivesNotLatelyAndFollowSystemBreathingRoom() {
        let font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]

        let enStats = ["Recent", "Plays", "Not Lately", "Never"]
        let enWidths = ContentSizedSegmentedControlLayout.segmentWidths(forTitles: enStats, font: font, availableWidth: 343)
        XCTAssertEqual(enWidths.count, 4)
        XCTAssertGreaterThan(enWidths[2], enWidths[1], "\"Not Lately\" should receive more width than \"Plays\"")
        for (title, width) in zip(enStats, enWidths) {
            let textWidth = ceil((title as NSString).size(withAttributes: attrs).width)
            XCTAssertGreaterThanOrEqual(width, textWidth + 16, "\(title) segment width \(width) too tight for text \(textWidth)")
        }
        XCTAssertLessThanOrEqual(enWidths.reduce(0, +), 343)

        let zhStats = ["最近播放", "播放次数", "久未播放", "从未播放"]
        let zhWidths = ContentSizedSegmentedControlLayout.segmentWidths(forTitles: zhStats, font: font, availableWidth: 343)
        XCTAssertEqual(zhWidths.count, 4)
        for (title, width) in zip(zhStats, zhWidths) {
            let textWidth = ceil((title as NSString).size(withAttributes: attrs).width)
            XCTAssertGreaterThanOrEqual(width, textWidth + 16, "\(title) segment width \(width) too tight for text \(textWidth)")
        }
        XCTAssertLessThanOrEqual(zhWidths.reduce(0, +), 343)

        let themeModes = ["Follow System", "Light", "Dark"]
        let themeWidths = ContentSizedSegmentedControlLayout.segmentWidths(forTitles: themeModes, font: font, availableWidth: 311)
        XCTAssertEqual(themeWidths.count, 3)
        XCTAssertGreaterThan(themeWidths[0], themeWidths[1], "\"Follow System\" should receive more width than \"Light\"")
        let followWidth = ceil(("Follow System" as NSString).size(withAttributes: attrs).width)
        XCTAssertGreaterThanOrEqual(themeWidths[0], followWidth + 16)
        XCTAssertLessThanOrEqual(themeWidths.reduce(0, +), 311)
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

    func testHeroHeaderBackdropLayoutSizingAndScrollFade() {
        XCTAssertEqual(HeroHeaderBackdropLayout.clampedTopSafeArea(-20), 0)
        XCTAssertEqual(HeroHeaderBackdropLayout.clampedTopSafeArea(.nan), 0)
        XCTAssertEqual(HeroHeaderBackdropLayout.clampedTopSafeArea(52), 52)
        XCTAssertEqual(HeroHeaderBackdropLayout.clampedTopSafeArea(400), 160)

        let styles: [HeroHeaderBackdropStyle] = [.album, .artist, .playlist]
        for style in styles {
            for inset in [CGFloat(0), CGFloat(52), CGFloat(98)] {
                let wide = HeroHeaderBackdropLayout.backdropHeight(for: style, usesWideHero: true, topSafeAreaInset: inset)
                let compact = HeroHeaderBackdropLayout.backdropHeight(for: style, usesWideHero: false, topSafeAreaInset: inset)
                XCTAssertGreaterThan(compact, wide, "Compact hero backdrop should be taller than wide for \(style)")
                XCTAssertEqual(
                    HeroHeaderBackdropLayout.backdropHeight(for: style, usesWideHero: true, topSafeAreaInset: inset) - inset,
                    HeroHeaderBackdropLayout.backdropHeight(for: style, usesWideHero: true, topSafeAreaInset: 0),
                    accuracy: 0.001
                )
            }
        }

        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .album, usesWideHero: true, topSafeAreaInset: 52), 288)
        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .artist, usesWideHero: true, topSafeAreaInset: 52), 258)
        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .playlist, usesWideHero: true, topSafeAreaInset: 52), 288)
        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .album, usesWideHero: false, topSafeAreaInset: 98), 474)
        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .artist, usesWideHero: false, topSafeAreaInset: 98), 384)
        XCTAssertEqual(HeroHeaderBackdropLayout.backdropHeight(for: .playlist, usesWideHero: false, topSafeAreaInset: 98), 474)

        let height: CGFloat = 288
        XCTAssertEqual(HeroHeaderBackdropLayout.scrollOpacity(scrollOffset: -40, backdropHeight: height), 1.0, accuracy: 0.0001)
        XCTAssertEqual(HeroHeaderBackdropLayout.scrollOpacity(scrollOffset: 0, backdropHeight: height), 1.0, accuracy: 0.0001)

        var previousOpacity = 1.0
        for offset in stride(from: CGFloat(20), through: CGFloat(320), by: 20) {
            let opacity = HeroHeaderBackdropLayout.scrollOpacity(scrollOffset: offset, backdropHeight: height)
            XCTAssertGreaterThanOrEqual(opacity, 0.0)
            XCTAssertLessThanOrEqual(opacity, previousOpacity)
            previousOpacity = opacity
        }
        XCTAssertEqual(HeroHeaderBackdropLayout.scrollOpacity(scrollOffset: 240, backdropHeight: height), 0.0, accuracy: 0.0001)

        XCTAssertEqual(HeroHeaderBackdropLayout.scrollVerticalOffset(scrollOffset: 100, backdropHeight: height, reduceMotion: true), 0)
        XCTAssertEqual(HeroHeaderBackdropLayout.scrollVerticalOffset(scrollOffset: -30, backdropHeight: height, reduceMotion: false), 0)
        XCTAssertLessThan(HeroHeaderBackdropLayout.scrollVerticalOffset(scrollOffset: 100, backdropHeight: height, reduceMotion: false), 0)
        XCTAssertEqual(
            HeroHeaderBackdropLayout.scrollVerticalOffset(scrollOffset: 1000, backdropHeight: height, reduceMotion: false),
            -height * 0.5,
            accuracy: 0.001
        )
    }

    @MainActor
    func testDetailBackdropScrollModelClampsPastFadeDistanceAndSuppressesJitter() {
        let model = DetailBackdropScrollModel()
        let backdropHeight: CGFloat = 288
        let fadeDistance = max(120, backdropHeight * 0.65)

        XCTAssertEqual(model.scrollOffset, 0)

        // Sub-1.5pt jitter is ignored.
        model.update(rawOffset: 1.0, backdropHeight: backdropHeight)
        XCTAssertEqual(model.scrollOffset, 0)

        // Meaningful scroll updates cleanly.
        model.update(rawOffset: 40, backdropHeight: backdropHeight)
        XCTAssertEqual(model.scrollOffset, 40, accuracy: 0.001)

        // Scrolling far past fadeDistance clamps so deep-list scrolling stops invalidating views.
        model.update(rawOffset: 1200, backdropHeight: backdropHeight)
        XCTAssertEqual(model.scrollOffset, fadeDistance, accuracy: 0.001)
        model.update(rawOffset: 4800, backdropHeight: backdropHeight)
        XCTAssertEqual(model.scrollOffset, fadeDistance, accuracy: 0.001)

        // Pull-down bounce resets cleanly to 0.
        model.update(rawOffset: -24, backdropHeight: backdropHeight)
        XCTAssertEqual(model.scrollOffset, 0)
    }

    #if targetEnvironment(macCatalyst)
    @MainActor
    func testCatalystRepeatedSidebarAndTabsTransitionsHostZeroTabBarControllers() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No active UIWindowScene available")
        }

        let state = makeTempDir()
        let docs = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: AppLayoutTests.self).url(forResource: "sample", withExtension: "mp3"))
        try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("sample.mp3"))

        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork"))
        )
        await library.rescan()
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
        if let firstTrackID = library.tracks.first?.id {
            player.play([firstTrackID], startAt: 0)
            player.pause()
        }

        let navigation = AppNavigation(defaults: nil)
        let lyrics = LyricsStore(directory: state.appendingPathComponent("Lyrics"))
        let downloads = DownloadManager()
        let updates = UpdateManager()

        let savedAnimations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(savedAnimations) }

        let hosted = RootView()
            .environment(library)
            .environment(queues)
            .environment(player)
            .environment(history)
            .environment(\.lyricsStore, lyrics)
            .environment(\.appNavigation, navigation)
            .environment(\.downloadManager, downloads)
            .environment(\.extensionStore, ExtensionStore.shared)
            .environment(\.languageManager, LanguageManager.shared)
            .environment(\.locale, LanguageManager.shared.effectiveLocale)
            .environment(\.toastManager, ToastManager.shared)
            .environment(\.updateManager, updates)
            .applyTheme(ThemeManager.shared)

        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let wideWidth: CGFloat = max(AppLayout.minimumSidebarWidth + 320, 1020)
        let narrowWidth: CGFloat = max(AppLayout.minimumSidebarWidth - 100, 560)
        window.frame = CGRect(x: 0, y: 0, width: wideWidth, height: 700)
        let hostingController = UIHostingController(rootView: hosted)
        window.rootViewController = hostingController
        window.makeKeyAndVisible()

        func pumpLayout(width: CGFloat) async throws {
            window.frame = CGRect(x: 0, y: 0, width: width, height: 700)
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(90))
            window.layoutIfNeeded()
        }

        func assertZeroTabBarHierarchy(context: String) {
            let tabBarControllers = collectViewControllers(in: hostingController, ofType: UITabBarController.self)
            let tabBars = collectViews(in: window, ofType: UITabBar.self)
            XCTAssertTrue(tabBarControllers.isEmpty, "Unexpected UITabBarController hosted during \(context)")
            XCTAssertTrue(tabBars.isEmpty, "Unexpected UITabBar hosted during \(context)")
        }

        // Cycle 1: .sidebar -> .tabs -> .sidebar -> .tabs -> .sidebar
        let phases: [(label: String, width: CGFloat, expectedLayout: AppLayout)] = [
            ("initial wide sidebar", wideWidth, .sidebar),
            ("first narrow tabs", narrowWidth, .tabs),
            ("return to wide sidebar", wideWidth, .sidebar),
            ("second narrow tabs", narrowWidth, .tabs),
            ("final wide sidebar", wideWidth, .sidebar)
        ]

        for phase in phases {
            try await pumpLayout(width: phase.width)
            assertZeroTabBarHierarchy(context: phase.label)

            let splitControllers = collectViewControllers(in: hostingController, ofType: UISplitViewController.self)
            let navControllers = collectViewControllers(in: hostingController, ofType: UINavigationController.self)

            switch phase.expectedLayout {
            case .sidebar:
                XCTAssertFalse(splitControllers.isEmpty, "Expected SidebarRootView UISplitViewController in \(phase.label)")
            case .tabs:
                XCTAssertTrue(splitControllers.isEmpty, "Expected SidebarRootView to unmount in \(phase.label)")
                XCTAssertEqual(navControllers.count, 1, "Expected single active tab NavigationStack in \(phase.label)")

                for tab in AppTab.allCases {
                    navigation.selectedTab = tab
                    try await Task.sleep(for: .milliseconds(60))
                    window.layoutIfNeeded()
                    XCTAssertEqual(navigation.selectedTab, tab)
                    assertZeroTabBarHierarchy(context: "\(phase.label) -> tab \(tab.rawValue)")
                    let activeNavs = collectViewControllers(in: hostingController, ofType: UINavigationController.self)
                    XCTAssertEqual(activeNavs.count, 1, "Expected single active NavigationStack for tab \(tab.rawValue)")
                }
            }
        }
    }

    @MainActor
    func testCatalystExplicitLayoutToggleSwitchesTabsCleanly() async throws {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            throw XCTSkip("No active UIWindowScene available")
        }

        let state = makeTempDir()
        let docs = makeTempDir()
        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork"))
        )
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

        let navigation = AppNavigation(defaults: nil)
        let lyrics = LyricsStore(directory: state.appendingPathComponent("Lyrics"))
        let downloads = DownloadManager()
        let updates = UpdateManager()
        let layoutHost = LayoutToggleHost()

        let savedAnimations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(savedAnimations) }

        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.frame = CGRect(x: 0, y: 0, width: 640, height: 700)
        let hostingController = UIHostingController(
            rootView: LayoutToggleRootWrapper(host: layoutHost)
                .environment(library)
                .environment(queues)
                .environment(player)
                .environment(history)
                .environment(\.lyricsStore, lyrics)
                .environment(\.appNavigation, navigation)
                .environment(\.downloadManager, downloads)
                .environment(\.extensionStore, ExtensionStore.shared)
                .environment(\.languageManager, LanguageManager.shared)
                .environment(\.locale, LanguageManager.shared.effectiveLocale)
                .environment(\.toastManager, ToastManager.shared)
                .environment(\.updateManager, updates)
                .applyTheme(ThemeManager.shared)
        )
        window.rootViewController = hostingController
        window.makeKeyAndVisible()

        let sequence: [AppLayout] = [.sidebar, .tabs, .sidebar, .tabs]
        for (index, targetLayout) in sequence.enumerated() {
            layoutHost.layout = targetLayout
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            window.layoutIfNeeded()

            XCTAssertTrue(
                collectViewControllers(in: hostingController, ofType: UITabBarController.self).isEmpty,
                "Unexpected UITabBarController at step \(index) (\(targetLayout))"
            )
            XCTAssertTrue(
                collectViews(in: window, ofType: UITabBar.self).isEmpty,
                "Unexpected UITabBar at step \(index) (\(targetLayout))"
            )

            if targetLayout == .tabs {
                navigation.selectedTab = .folders
                navigation.foldersPath.append(FolderRef(root: UUID(), path: "Albums"))
                navigation.selectedTab = .library
                try await Task.sleep(for: .milliseconds(50))
                window.layoutIfNeeded()
                XCTAssertEqual(navigation.selectedTab, .library)
                XCTAssertFalse(navigation.foldersPath.isEmpty, "Switching away from Folders should preserve foldersPath")

                navigation.selectedTab = .stats
                try await Task.sleep(for: .milliseconds(50))
                window.layoutIfNeeded()
                XCTAssertEqual(navigation.selectedTab, .stats)
            }
        }
    }

    @MainActor
    func testStatsViewSegmentedControlApportionsWidthByContent() async throws {
        let dir = makeTempDir()
        let library = LibraryStore(
            directory: dir,
            documentsURL: dir,
            reader: StubReader(),
            artwork: ArtworkCache(directory: dir.appendingPathComponent("Artwork"))
        )
        let history = PlayHistoryStore(directory: dir)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.frame = CGRect(x: 0, y: 0, width: 460, height: 700)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack {
                StatsView()
                    .environment(library)
                    .environment(history)
                    .applyTheme(ThemeManager.shared)
            }
            .frame(width: 460, height: 700)
        )
        window.makeKeyAndVisible()
        window.layoutIfNeeded()

        var foundControl: UISegmentedControl?
        for _ in 0..<40 {
            window.layoutIfNeeded()
            if let match = collectViews(in: window, ofType: UISegmentedControl.self).first(where: { $0.numberOfSegments == 4 }) {
                foundControl = match
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let control = try XCTUnwrap(foundControl, "StatsView should mount a 4-segment UISegmentedControl")
        XCTAssertTrue(control.apportionsSegmentWidthsByContent)
        XCTAssertGreaterThan(control.widthForSegment(at: 2), 0)
        XCTAssertGreaterThan(control.widthForSegment(at: 2), control.widthForSegment(at: 1))
    }

    private func collectViewControllers<T: UIViewController>(
        in root: UIViewController,
        ofType type: T.Type
    ) -> [T] {
        var result: [T] = []
        if let matched = root as? T {
            result.append(matched)
        }
        for child in root.children {
            result.append(contentsOf: collectViewControllers(in: child, ofType: type))
        }
        if let presented = root.presentedViewController {
            result.append(contentsOf: collectViewControllers(in: presented, ofType: type))
        }
        return result
    }

    private func collectViews<T: UIView>(in root: UIView, ofType type: T.Type) -> [T] {
        var result: [T] = []
        if let matched = root as? T {
            result.append(matched)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectViews(in: subview, ofType: type))
        }
        return result
    }
    #endif
}

#if targetEnvironment(macCatalyst)
@MainActor @Observable
private final class LayoutToggleHost {
    var layout: AppLayout = .sidebar
}

private struct LayoutToggleRootWrapper: View {
    let host: LayoutToggleHost

    var body: some View {
        RootView(showPlayer: false, layout: host.layout)
    }
}
#endif
