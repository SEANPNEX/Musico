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
}
