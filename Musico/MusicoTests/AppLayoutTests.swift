import SwiftUI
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
