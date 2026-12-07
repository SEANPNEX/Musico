import XCTest
import SwiftUI
import UIKit
#if targetEnvironment(macCatalyst)
import CoreGraphics
import ObjectiveC.runtime
import QuartzCore
#endif
@testable import Musico

@MainActor
final class TransitionAndSearchUITests: XCTestCase {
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

    func testMusicoMotionRespectsReduceMotion() {
        XCTAssertNil(MusicoMotion.viewSwitch(reduceMotion: true))
        XCTAssertNil(MusicoMotion.panelToggle(reduceMotion: true))
        XCTAssertNil(MusicoMotion.playerPresentation(reduceMotion: true))
        XCTAssertNil(MusicoMotion.contentChange(reduceMotion: true))
        XCTAssertNil(MusicoMotion.microInteraction(reduceMotion: true))
        XCTAssertNil(MusicoMotion.symbolToggle(reduceMotion: true))

        XCTAssertNotNil(MusicoMotion.viewSwitch(reduceMotion: false))
        XCTAssertNotNil(MusicoMotion.panelToggle(reduceMotion: false))
        XCTAssertNotNil(MusicoMotion.playerPresentation(reduceMotion: false))
        XCTAssertNotNil(MusicoMotion.contentChange(reduceMotion: false))
        XCTAssertNotNil(MusicoMotion.microInteraction(reduceMotion: false))
        XCTAssertNotNil(MusicoMotion.symbolToggle(reduceMotion: false))

        XCTAssertGreaterThan(MusicoMotion.peerSlideOffset, 0)
    }

    func testLibrarySectionOrderingAndDirection() {
        XCTAssertEqual(LibraryView.Section.allCases.map(\.orderIndex), [0, 1, 2, 3])
        XCTAssertTrue(LibraryView.Section.isForward(from: .songs, to: .albums))
        XCTAssertTrue(LibraryView.Section.isForward(from: .albums, to: .playlists))
        XCTAssertTrue(LibraryView.Section.isForward(from: .artists, to: .artists))
        XCTAssertFalse(LibraryView.Section.isForward(from: .playlists, to: .artists))
        XCTAssertFalse(LibraryView.Section.isForward(from: .albums, to: .songs))
    }

    func testTrackRowSurfaceTransparencyAndFeedbackStates() {
        // Idle row stays completely transparent (opacity 0 -> Color.clear, never opaque systemBackground).
        XCTAssertEqual(TrackRowSurface.backgroundOpacity(), 0, accuracy: 0.0001)
        XCTAssertFalse(TrackRowSurface.usesAccentTint())

        // Hover uses a subtle neutral veil without accent tint.
        XCTAssertEqual(
            TrackRowSurface.backgroundOpacity(isHovered: true),
            TrackRowSurface.hoverOpacity,
            accuracy: 0.0001
        )
        XCTAssertFalse(TrackRowSurface.usesAccentTint(isActive: false))

        // Press / tap-flash on an idle row overrides hover with crisp instant feedback.
        XCTAssertEqual(
            TrackRowSurface.backgroundOpacity(isPressedOrFlashing: true, isHovered: true),
            TrackRowSurface.pressedOpacity,
            accuracy: 0.0001
        )

        // Active queue row uses translucent accent tint, intensifying on press/tap-flash.
        XCTAssertEqual(
            TrackRowSurface.backgroundOpacity(isActive: true, isHovered: true),
            TrackRowSurface.activeOpacity,
            accuracy: 0.0001
        )
        XCTAssertTrue(TrackRowSurface.usesAccentTint(isActive: true))
        XCTAssertEqual(
            TrackRowSurface.backgroundOpacity(isPressedOrFlashing: true, isActive: true, isHovered: true),
            TrackRowSurface.activePressedOpacity,
            accuracy: 0.0001
        )

        // Drop target takes highest visual precedence with accent tint.
        XCTAssertEqual(
            TrackRowSurface.backgroundOpacity(isDropTargeted: true, isPressedOrFlashing: true, isActive: true, isHovered: true),
            TrackRowSurface.dropTargetOpacity,
            accuracy: 0.0001
        )
        XCTAssertTrue(TrackRowSurface.usesAccentTint(isDropTargeted: true))

        // Press micro-scale respects Reduce Motion.
        XCTAssertEqual(
            TrackRowSurface.contentScale(isPressed: true, reduceMotion: false),
            TrackRowSurface.pressedScale,
            accuracy: 0.0001
        )
        XCTAssertEqual(TrackRowSurface.contentScale(isPressed: true, reduceMotion: true), 1.0, accuracy: 0.0001)
        XCTAssertEqual(TrackRowSurface.contentScale(isPressed: false, reduceMotion: false), 1.0, accuracy: 0.0001)
    }

    func testArtworkCacheMemoryPeekReturnsCachedImageSynchronously() throws {
        let dir = makeTempDir()
        let cache = ArtworkCache(directory: dir)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let img = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        let data = try XCTUnwrap(img.jpegData(compressionQuality: 0.85))
        let key = try XCTUnwrap(cache.store(data))

        XCTAssertNil(cache.cachedImage(forKey: key), "Cold key should not be in memory before first load")
        let loaded = try XCTUnwrap(cache.image(forKey: key))
        let peeked = try XCTUnwrap(cache.cachedImage(forKey: key))
        XCTAssertTrue(loaded === peeked, "Warm memory peek should synchronously return cached UIImage")
    }

    func testMacToolbarSearchStateSurvivesAppKitCmdFFocusBounce() {
        var state = MacToolbarSearchState()
        XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))

        // Cmd+F expands and starts the 500ms focus-protection window.
        XCTAssertEqual(state.beginExpand(isFocused: false, now: 10.0), .scheduleFocus)
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.isFocusProtected(at: 10.0))

        // Brief focus acquired on Task.yield() MUST NOT disarm focus protection early.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: "", now: 10.01),
            .setNavigationPresented(true)
        )
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.isFocusProtected(at: 10.05))

        // Spurious AppKit Cmd+F menu-flash / Liquid Glass toolbar morph blur must NOT collapse
        // and must instruct SongsView to reassert focus.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: true, focused: false, query: "", now: 10.06),
            .reassertFocus
        )
        XCTAssertTrue(state.isExpanded)

        // A second bounce within the 500ms window still stays expanded and reasserts focus.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: true, focused: false, query: "", now: 10.20),
            .reassertFocus
        )
        XCTAssertTrue(state.isExpanded)

        // Focus settles cleanly.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: "", now: 10.25),
            .setNavigationPresented(true)
        )
        XCTAssertTrue(state.isExpanded)

        // Focus loss after the 500ms protection window must NOT auto-collapse on Mac Catalyst.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: true, focused: false, query: "", now: 10.60),
            .none
        )
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.shouldShowExpandedBar(isFocused: false, query: ""))

        // Explicit collapse resets expanded state immediately.
        state.collapse()
        XCTAssertFalse(state.isExpanded)
        XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))
    }

    func testMacToolbarSearchStateExplicitCollapseWorksImmediatelyDuringProtectionWindow() {
        var state = MacToolbarSearchState()
        XCTAssertEqual(state.beginExpand(isFocused: false, now: 10.0), .scheduleFocus)
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.isFocusProtected(at: 10.02))

        // Explicit cancel (xmark / Escape) collapses immediately even 20ms after Cmd+F.
        state.collapse()
        XCTAssertFalse(state.isExpanded)
        XCTAssertNil(state.focusProtectionUntil)
        XCTAssertFalse(state.isFocusProtected(at: 10.02))

        // A stale late focus event arriving after explicit collapse is rejected via .clearFocus.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: "", now: 10.03),
            .clearFocus
        )
        XCTAssertFalse(state.isExpanded)
    }

    func testMacToolbarSearchStateBlurWithNonEmptyQueryStaysExpanded() {
        var state = MacToolbarSearchState()
        state.beginExpand(now: 10.0)
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: "jazz", now: 10.02),
            .setNavigationPresented(true)
        )

        let blurAction = state.syncFromFocus(wasFocused: true, focused: false, query: "jazz", now: 11.0)
        XCTAssertEqual(blurAction, .none)
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.shouldShowExpandedBar(isFocused: false, query: "jazz"))
    }

    func testMacToolbarSearchStateExpandedCapsuleWidthClamping() {
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 0, showsTrailingActions: true),
            MacToolbarSearchState.maxExpandedCapsuleWidth
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: -100, showsTrailingActions: false),
            MacToolbarSearchState.maxExpandedCapsuleWidth
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: .nan, showsTrailingActions: true),
            MacToolbarSearchState.maxExpandedCapsuleWidth
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: .infinity, showsTrailingActions: true),
            MacToolbarSearchState.maxExpandedCapsuleWidth
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 1000, showsTrailingActions: true),
            240
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 1000, showsTrailingActions: false),
            240
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 460, showsTrailingActions: true),
            180
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 460, showsTrailingActions: false),
            240
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 360, showsTrailingActions: true),
            140
        )
        XCTAssertEqual(
            MacToolbarSearchState.expandedCapsuleWidth(forContainerWidth: 220, showsTrailingActions: false),
            140
        )
    }

    func testMacToolbarSearchTransitionBoundsAndStaggeredReveal() {
        for targetWidth in [CGFloat(140), CGFloat(180), CGFloat(240)] {
            let start = MacToolbarSearchTransition.startWidth(forTargetWidth: targetWidth)
            XCTAssertGreaterThanOrEqual(start, MacToolbarSearchTransition.collapsedStartWidth)
            XCTAssertLessThanOrEqual(start, targetWidth)

            var previousWidth: CGFloat = 0
            for step in 0...20 {
                let progress = Double(step) / 20.0
                let width = MacToolbarSearchTransition.interpolatedWidth(
                    progress: progress,
                    startWidth: start,
                    targetWidth: targetWidth
                )
                XCTAssertGreaterThanOrEqual(width, start)
                XCTAssertLessThanOrEqual(width, targetWidth, "Width must never overshoot targetWidth \(targetWidth)")
                XCTAssertGreaterThanOrEqual(width, previousWidth, "Open width interpolation must be monotonic")
                previousWidth = width
            }

            XCTAssertEqual(
                MacToolbarSearchTransition.interpolatedWidth(progress: 1.5, startWidth: start, targetWidth: targetWidth),
                targetWidth
            )
            XCTAssertEqual(
                MacToolbarSearchTransition.interpolatedWidth(progress: -0.5, startWidth: start, targetWidth: targetWidth),
                start
            )
        }

        // Anti-ghosting staggered reveal: text field reveals before close button, both reach 1.0 cleanly.
        XCTAssertEqual(MacToolbarSearchTransition.textFieldAlpha(progress: 0.0), 0)
        XCTAssertEqual(MacToolbarSearchTransition.textFieldAlpha(progress: 0.10), 0)
        XCTAssertGreaterThan(MacToolbarSearchTransition.textFieldAlpha(progress: 0.45), 0)
        XCTAssertEqual(MacToolbarSearchTransition.textFieldAlpha(progress: 1.0), 1)

        XCTAssertEqual(MacToolbarSearchTransition.clearButtonAlpha(progress: 0.0), 0)
        XCTAssertEqual(MacToolbarSearchTransition.clearButtonAlpha(progress: 0.30), 0)
        XCTAssertGreaterThan(
            MacToolbarSearchTransition.textFieldAlpha(progress: 0.45),
            MacToolbarSearchTransition.clearButtonAlpha(progress: 0.45)
        )
        XCTAssertEqual(MacToolbarSearchTransition.clearButtonAlpha(progress: 1.0), 1)
    }

    func testMacToolbarSearchStateCmdFAndDismissal() {
        var state = MacToolbarSearchState()
        XCTAssertEqual(
            state.syncFromNavigation(presented: true, isFocused: false, query: "", now: 20.0),
            .scheduleFocus
        )
        XCTAssertTrue(state.isExpanded)
        XCTAssertTrue(state.isFocusProtected(at: 20.1))

        // Navigation dismissal with empty query collapses immediately and clears focus protection.
        XCTAssertEqual(
            state.syncFromNavigation(presented: false, isFocused: false, query: "", now: 20.1),
            .none
        )
        XCTAssertFalse(state.isExpanded)
        XCTAssertNil(state.focusProtectionUntil)

        // Navigation dismissal with non-empty query keeps expanded.
        XCTAssertEqual(
            state.syncFromNavigation(presented: true, isFocused: false, query: "city", now: 21.0),
            .scheduleFocus
        )
        XCTAssertEqual(
            state.syncFromNavigation(presented: false, isFocused: false, query: "city", now: 21.1),
            .none
        )
        XCTAssertTrue(state.isExpanded)

        // Explicit collapse resets everything.
        state.collapse()
        XCTAssertFalse(state.isExpanded)
        XCTAssertNil(state.focusProtectionUntil)
    }

    func testAppNavigationSearchFocusTriggerIsMonotonicAndClearsOnLeavingSongs() {
        let navigation = AppNavigation()
        XCTAssertEqual(navigation.searchFocusTrigger, 0)
        XCTAssertFalse(navigation.isSearchPresented)

        navigation.openSearchFocus()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertEqual(navigation.searchFocusTrigger, 1)
        XCTAssertEqual(navigation.sidebarSelection, .songs)
        XCTAssertEqual(navigation.librarySection, .songs)

        // Calling openSearchFocus() again while isSearchPresented is ALREADY true must still bump the trigger.
        navigation.openSearchFocus()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertEqual(navigation.searchFocusTrigger, 2)

        // openSearch(query:field:) bumps the trigger for non-empty queries and ignores whitespace-only queries.
        navigation.openSearch(query: "   ", field: .artist)
        XCTAssertEqual(navigation.searchFocusTrigger, 2)

        navigation.openSearch(query: "Miles", field: .artist)
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertEqual(navigation.searchFocusTrigger, 3)
        XCTAssertEqual(navigation.searchQuery, "Miles")
        XCTAssertEqual(navigation.searchField, .artist)

        // Leaving Songs with a non-empty query preserves search presentation; with empty query clears it.
        navigation.selectSidebar(.albums)
        XCTAssertTrue(navigation.isSearchPresented)

        navigation.openSearchFocus()
        XCTAssertEqual(navigation.searchFocusTrigger, 4)
        navigation.updateSearchQueryFromUser("")
        navigation.navigateToArtist("Miles")
        XCTAssertFalse(navigation.isSearchPresented)
    }

    func testMacToolbarSearchStateRepeatedCmdFCancelReopenCycles() {
        var state = MacToolbarSearchState()

        for cycle in 0..<5 {
            let t0 = TimeInterval(cycle * 5)

            // Cmd+F expand
            XCTAssertEqual(state.beginExpand(isFocused: false, now: t0), .scheduleFocus)
            XCTAssertTrue(state.isExpanded)

            // Focus acquired -> spurious AppKit bounce -> reasserted -> settled
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: false, focused: true, query: "", now: t0 + 0.01),
                .setNavigationPresented(true)
            )
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: true, focused: false, query: "", now: t0 + 0.06),
                .reassertFocus
            )
            XCTAssertTrue(state.isExpanded)
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: false, focused: true, query: "", now: t0 + 0.12),
                .setNavigationPresented(true)
            )

            // Pressing Cmd+F while already expanded & focused keeps expanded and refreshes protection.
            XCTAssertEqual(state.beginExpand(isFocused: true, now: t0 + 0.30), .none)
            XCTAssertTrue(state.isExpanded)
            XCTAssertTrue(state.isFocusProtected(at: t0 + 0.60))

            // Explicit cancel via Escape / xmark collapses immediately.
            state.collapse()
            XCTAssertFalse(state.isExpanded)
            XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))

            // Late blur after explicit collapse is harmless.
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: true, focused: false, query: "", now: t0 + 0.65),
                .none
            )
            XCTAssertFalse(state.isExpanded)
        }

        // Mounting with a pre-existing non-empty query restores expanded state cleanly.
        var restored = MacToolbarSearchState()
        restored.syncMountedForNonEmptyQuery()
        XCTAssertTrue(restored.isExpanded)
        restored.collapse()
        XCTAssertFalse(restored.isExpanded)
    }

    #if targetEnvironment(macCatalyst)
    func testMacCatalystToolbarSearchButtonIsNativeAndOpensSearchField() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        var foundSearchItem: UIBarButtonItem?
        try await waitUntil("Mac Catalyst SongsView should expose a native Search toolbar button") {
            window.layoutIfNeeded()
            let items = self.collectTrailingBarButtonItems(in: window)
            if let match = items.first(where: { self.isSearchBarButtonItem($0) }) {
                foundSearchItem = match
                return true
            }
            return false
        }

        let searchItem = try XCTUnwrap(foundSearchItem)
        XCTAssertNil(
            searchItem.customView,
            "Collapsed Search toolbar button on Mac Catalyst should be bridged as a native UIBarButtonItem rather than a customView hosting view"
        )
        XCTAssertTrue(collectAllTextFields(in: window).isEmpty)

        triggerBarButtonItem(searchItem)

        try await waitUntil("Clicking the Mac Catalyst Search toolbar button should expand and mount a UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && !self.collectAllTextFields(in: window).isEmpty
        }
    }

    func testMacCatalystCmdFSearchFocusMountsTextField() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        try await waitUntil("Initial SongsView toolbar should settle before Cmd+F") {
            window.layoutIfNeeded()
            return !self.collectTrailingBarButtonItems(in: window).isEmpty
        }
        XCTAssertTrue(collectAllTextFields(in: window).isEmpty)

        navigation.openSearchFocus()

        try await waitUntil("Cmd+F search focus on Mac Catalyst should expand and mount a UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && !self.collectAllTextFields(in: window).isEmpty
        }

        navigation.isSearchPresented = false

        var restoredSearchItem: UIBarButtonItem?
        try await waitUntil("Dismissing empty search on Mac Catalyst should animate collapse back to the native Search button") {
            window.layoutIfNeeded()
            let items = self.collectTrailingBarButtonItems(in: window)
            if let match = items.first(where: { self.isSearchBarButtonItem($0) }),
               self.collectAllTextFields(in: window).isEmpty {
                restoredSearchItem = match
                return true
            }
            return false
        }
        let restored = try XCTUnwrap(restoredSearchItem)
        XCTAssertNil(restored.customView)
    }

    func testMacCatalystRepeatedClickAndCmdFCancelCycles() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        // Cycle 1: Native Search toolbar button click -> expand -> cancel -> collapse
        var initialSearchItem: UIBarButtonItem?
        try await waitUntil("Initial native Search toolbar button should appear") {
            window.layoutIfNeeded()
            if let match = self.collectTrailingBarButtonItems(in: window).first(where: { self.isSearchBarButtonItem($0) }) {
                initialSearchItem = match
                return true
            }
            return false
        }
        let searchButton = try XCTUnwrap(initialSearchItem)
        XCTAssertNil(searchButton.customView)
        XCTAssertTrue(collectAllTextFields(in: window).isEmpty)

        triggerBarButtonItem(searchButton)

        try await waitUntil("Cycle 1: Clicking native Search button should mount a visible UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }

        navigation.isSearchPresented = false
        try await waitUntil("Cycle 1: Cancelling should collapse back to native Search button") {
            window.layoutIfNeeded()
            let item = self.collectTrailingBarButtonItems(in: window).first(where: { self.isSearchBarButtonItem($0) })
            return item != nil && item?.customView == nil && self.collectAllTextFields(in: window).isEmpty
        }

        // Cycles 2..4: Repeated Cmd+F -> expand -> cancel -> collapse
        for cycle in 2...4 {
            navigation.openSearchFocus()

            try await waitUntil("Cycle \(cycle): Cmd+F should expand and mount a visible UITextField") {
                window.layoutIfNeeded()
                return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
            }

            navigation.isSearchPresented = false

            try await waitUntil("Cycle \(cycle): Cancelling should unmount UITextField and restore native Search button") {
                window.layoutIfNeeded()
                let item = self.collectTrailingBarButtonItems(in: window).first(where: { self.isSearchBarButtonItem($0) })
                return item != nil && item?.customView == nil && self.collectAllTextFields(in: window).isEmpty
            }
        }

        // Cycle 5: Final Cmd+F still expands cleanly
        navigation.openSearchFocus()
        try await waitUntil("Cycle 5: Cmd+F after repeated cancellations should mount a visible UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }
    }

    func testMacCatalystCmdFExpandsEvenWhenIsSearchPresentedAlreadyTrue() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        try await waitUntil("Initial SongsView toolbar should settle") {
            window.layoutIfNeeded()
            return self.collectTrailingBarButtonItems(in: window).contains(where: { self.isSearchBarButtonItem($0) })
        }

        // Open once so navigation.isSearchPresented is true.
        navigation.openSearchFocus()
        try await waitUntil("First Cmd+F should mount UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }

        // Dismiss and immediately press Cmd+F in the same turn (0ms):
        // isSearchPresented coalesces true -> false -> true, so only searchFocusTrigger changes.
        navigation.isSearchPresented = false
        navigation.openSearchFocus()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertEqual(navigation.searchFocusTrigger, 2)

        // Wait past the collapse timer to verify the field stays mounted and visible.
        try await Task.sleep(for: .milliseconds(320))
        window.layoutIfNeeded()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertTrue(hasVisibleMountedTextField(in: window))

        // Pressing Cmd+F again while isSearchPresented is already true must still keep the field mounted and visible.
        navigation.openSearchFocus()
        XCTAssertEqual(navigation.searchFocusTrigger, 3)
        try await Task.sleep(for: .milliseconds(120))
        window.layoutIfNeeded()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertTrue(hasVisibleMountedTextField(in: window))
    }

    func testMacCatalystCmdFMidCollapseKeepsTextFieldMountedAndVisible() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        try await waitUntil("Initial SongsView toolbar should settle before mid-collapse test") {
            window.layoutIfNeeded()
            return self.collectTrailingBarButtonItems(in: window).contains(where: { self.isSearchBarButtonItem($0) })
        }

        navigation.openSearchFocus()
        try await waitUntil("Cmd+F should mount UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }

        // Begin collapse, then press Cmd+F 50ms later (well inside the 190ms collapse window).
        navigation.isSearchPresented = false
        try await Task.sleep(for: .milliseconds(50))
        navigation.openSearchFocus()

        // Wait well past the 190ms collapse window to confirm the stale collapse timer was cancelled.
        try await Task.sleep(for: .milliseconds(350))
        window.layoutIfNeeded()
        XCTAssertTrue(navigation.isSearchPresented)
        XCTAssertTrue(
            hasVisibleMountedTextField(in: window),
            "Cmd+F mid-collapse must keep UITextField mounted and visually opaque past the collapse duration"
        )
    }

    func testMacCatalystCmdFFromAlbumsExpandsAndNormalTabReturnDoesNotSpuriouslyExpand() async throws {
        let savedLibrarySection = UserDefaults.standard.object(forKey: "librarySection")
        UserDefaults.standard.set(LibraryView.Section.albums.rawValue, forKey: "librarySection")
        defer {
            if let savedLibrarySection {
                UserDefaults.standard.set(savedLibrarySection, forKey: "librarySection")
            } else {
                UserDefaults.standard.removeObject(forKey: "librarySection")
            }
        }

        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .albums
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                LibraryView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        try await Task.sleep(for: .milliseconds(120))
        window.layoutIfNeeded()
        XCTAssertEqual(navigation.librarySection, .albums)
        XCTAssertTrue(collectAllTextFields(in: window).isEmpty)

        // Cmd+F from Albums navigates to Songs and mounts the expanded search field.
        navigation.openSearchFocus()
        try await waitUntil("Cmd+F from Albums should switch to Songs and mount a visible UITextField") {
            window.layoutIfNeeded()
            return navigation.librarySection == .songs
                && navigation.isSearchPresented
                && self.hasVisibleMountedTextField(in: window)
        }

        // Dismiss search cleanly.
        navigation.isSearchPresented = false
        try await waitUntil("Dismissing search should restore the native Search button") {
            window.layoutIfNeeded()
            return self.collectAllTextFields(in: window).isEmpty
                && self.collectTrailingBarButtonItems(in: window).contains(where: { self.isSearchBarButtonItem($0) })
        }

        // Navigate away to Albums and back to Songs without Cmd+F; search must stay collapsed.
        navigation.librarySection = .albums
        try await Task.sleep(for: .milliseconds(120))
        navigation.librarySection = .songs
        try await Task.sleep(for: .milliseconds(180))
        window.layoutIfNeeded()
        XCTAssertFalse(navigation.isSearchPresented)
        XCTAssertTrue(
            collectAllTextFields(in: window).isEmpty,
            "Returning to Songs normally after an earlier Cmd+F must not spuriously expand the search bar"
        )

        // Pressing Cmd+F again expands cleanly.
        navigation.openSearchFocus()
        try await waitUntil("Subsequent Cmd+F after tab round-trip should expand and mount UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }
    }

    func testMacCatalystOpenSearchWithQueryBlurAndCmdFReopenCycle() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let window = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(window) }

        try await waitUntil("Initial native Search toolbar button should settle") {
            window.layoutIfNeeded()
            return self.collectTrailingBarButtonItems(in: window).contains(where: { self.isSearchBarButtonItem($0) })
        }

        // Open search with a non-empty query (e.g. from SongInfoSheet tag tap).
        navigation.openSearch(query: "sample", field: .artist)
        try await waitUntil("openSearch(query:field:) should expand and mount a visible UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }

        // Blurring while query is non-empty keeps the expanded search bar mounted.
        navigation.isSearchPresented = false
        try await Task.sleep(for: .milliseconds(260))
        window.layoutIfNeeded()
        XCTAssertTrue(hasVisibleMountedTextField(in: window))

        // Cmd+F while blurred with non-empty query re-presents cleanly.
        navigation.openSearchFocus()
        try await waitUntil("Cmd+F after blur with non-empty query should re-present search") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }

        // Clearing query and dismissing collapses cleanly back to native Search button.
        navigation.updateSearchQueryFromUser("")
        navigation.isSearchPresented = false
        try await waitUntil("Clearing query and dismissing should restore the native Search button") {
            window.layoutIfNeeded()
            let item = self.collectTrailingBarButtonItems(in: window).first(where: { self.isSearchBarButtonItem($0) })
            return item != nil && item?.customView == nil && self.collectAllTextFields(in: window).isEmpty
        }

        // Post-collapse (500ms later) Cmd+F expands cleanly again.
        try await Task.sleep(for: .milliseconds(320))
        navigation.openSearchFocus()
        try await waitUntil("Post-collapse Cmd+F should expand and mount a visible UITextField") {
            window.layoutIfNeeded()
            return navigation.isSearchPresented && self.hasVisibleMountedTextField(in: window)
        }
    }

    func testMacCatalystSearchFieldWidthIsStrictlyBoundedAndDoesNotCollapseOnBlur() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let longQuery = String(repeating: "a", count: 60)

        // Wide window (1000x700): expanded capsule must stay <= 240pt (+12pt tolerance) even with long query,
        // and resigning first responder past the 500ms protection window must NOT collapse it.
        let wideNav = AppNavigation()
        wideNav.selectedTab = .library
        wideNav.librarySection = .songs
        wideNav.searchSource = .local

        let wideWindow = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, wideNav)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(wideWindow) }

        try await waitUntil("Wide SongsView toolbar should settle before Cmd+F") {
            wideWindow.layoutIfNeeded()
            return self.collectTrailingBarButtonItems(in: wideWindow).contains(where: { self.isSearchBarButtonItem($0) })
        }

        wideNav.openSearchFocus()
        try await waitUntil("Wide Cmd+F should mount visible UITextField") {
            wideWindow.layoutIfNeeded()
            return wideNav.isSearchPresented && self.hasVisibleMountedTextField(in: wideWindow)
        }

        wideNav.updateSearchQueryFromUser(longQuery)
        try await Task.sleep(for: .milliseconds(150))
        wideWindow.layoutIfNeeded()

        let wideMaxAllowed = MacToolbarSearchState.maxExpandedCapsuleWidth + 12
        let wideTextField = try XCTUnwrap(collectAllTextFields(in: wideWindow).first)
        XCTAssertGreaterThan(wideTextField.frame.width, 0)
        XCTAssertLessThanOrEqual(
            wideTextField.frame.width,
            wideMaxAllowed,
            "Wide search UITextField width (\(wideTextField.frame.width)) exceeded hard cap \(wideMaxAllowed)"
        )
        let wideCustomView = try XCTUnwrap(
            collectTrailingBarButtonItems(in: wideWindow)
                .compactMap(\.customView)
                .first(where: { !collectViews(UITextField.self, in: $0).isEmpty }),
            "Expanded Mac Catalyst search bar should expose a toolbar customView"
        )
        XCTAssertGreaterThan(wideCustomView.frame.width, 0)
        XCTAssertLessThanOrEqual(
            wideCustomView.frame.width,
            wideMaxAllowed,
            "Wide toolbar search customView width (\(wideCustomView.frame.width)) exceeded hard cap \(wideMaxAllowed)"
        )
        XCTAssertEqual(wideCustomView.contentHuggingPriority(for: .horizontal), .required)
        XCTAssertTrue(
            wideCustomView.constraints.contains { $0.firstAttribute == .width && $0.isActive && $0.constant <= wideMaxAllowed },
            "Wide toolbar search customView must carry active UIKit width constraints <= \(wideMaxAllowed)"
        )

        // Clear query, resign first responder, and wait past the 500ms focus-protection window:
        // search bar must remain open until explicitly dismissed.
        wideNav.updateSearchQueryFromUser("")
        _ = wideTextField.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(600))
        wideWindow.layoutIfNeeded()
        XCTAssertTrue(wideNav.isSearchPresented, "Resigning focus must not collapse Mac Catalyst search")
        XCTAssertTrue(hasVisibleMountedTextField(in: wideWindow), "UITextField must remain mounted after blur")

        // Explicit dismissal collapses back to the native Search UIBarButtonItem.
        wideNav.isSearchPresented = false
        try await waitUntil("Explicit dismissal should restore native Search toolbar button") {
            wideWindow.layoutIfNeeded()
            let item = self.collectTrailingBarButtonItems(in: wideWindow).first(where: { self.isSearchBarButtonItem($0) })
            return item != nil && item?.customView == nil && self.collectAllTextFields(in: wideWindow).isEmpty
        }

        // Narrow window (460x700): expanded capsule must clamp to narrow container width (180pt + 12pt tolerance).
        let narrowNav = AppNavigation()
        narrowNav.selectedTab = .library
        narrowNav.librarySection = .songs
        narrowNav.searchSource = .local

        let narrowWindow = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, narrowNav)
            }
            .frame(width: 460, height: 700),
            size: CGSize(width: 460, height: 700)
        )
        defer { tearDownWindow(narrowWindow) }

        try await waitUntil("Narrow SongsView toolbar should settle before Cmd+F") {
            narrowWindow.layoutIfNeeded()
            return self.collectTrailingBarButtonItems(in: narrowWindow).contains(where: { self.isSearchBarButtonItem($0) })
        }

        narrowNav.openSearchFocus()
        try await waitUntil("Narrow Cmd+F should mount visible UITextField") {
            narrowWindow.layoutIfNeeded()
            return narrowNav.isSearchPresented && self.hasVisibleMountedTextField(in: narrowWindow)
        }

        narrowNav.updateSearchQueryFromUser(longQuery)
        try await Task.sleep(for: .milliseconds(150))
        narrowWindow.layoutIfNeeded()

        let narrowMaxAllowed = MacToolbarSearchState.expandedCapsuleWidth(
            forContainerWidth: 460,
            showsTrailingActions: true
        ) + 12
        let narrowTextField = try XCTUnwrap(collectAllTextFields(in: narrowWindow).first)
        XCTAssertGreaterThan(narrowTextField.frame.width, 0)
        XCTAssertLessThanOrEqual(
            narrowTextField.frame.width,
            narrowMaxAllowed,
            "Narrow search UITextField width (\(narrowTextField.frame.width)) exceeded narrow cap \(narrowMaxAllowed)"
        )
        let narrowCustomView = try XCTUnwrap(
            collectTrailingBarButtonItems(in: narrowWindow)
                .compactMap(\.customView)
                .first(where: { !collectViews(UITextField.self, in: $0).isEmpty }),
            "Narrow expanded Mac Catalyst search bar should expose a toolbar customView"
        )
        XCTAssertGreaterThan(narrowCustomView.frame.width, 0)
        XCTAssertLessThanOrEqual(
            narrowCustomView.frame.width,
            narrowMaxAllowed,
            "Narrow toolbar search customView width (\(narrowCustomView.frame.width)) exceeded narrow cap \(narrowMaxAllowed)"
        )
        XCTAssertEqual(narrowCustomView.contentHuggingPriority(for: .horizontal), .required)
        XCTAssertTrue(
            narrowCustomView.constraints.contains { $0.firstAttribute == .width && $0.isActive && $0.constant <= narrowMaxAllowed },
            "Narrow toolbar search customView must carry active UIKit width constraints <= \(narrowMaxAllowed)"
        )
    }

    func testMacCatalystClickExpandRepeatedlyEnforcesHostWidthConstraintsAndCloseButton() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let longQuery = String(repeating: "z", count: 60)
        let maxAllowed = MacToolbarSearchState.maxExpandedCapsuleWidth + 12

        // Part 1: Repeated click-expand -> long query -> verify UIKit host constraints -> close button tap in NavigationStack.
        let nav = AppNavigation()
        nav.selectedTab = .library
        nav.librarySection = .songs
        nav.sidebarSelection = .songs
        nav.searchSource = .local

        let stackWindow = try hostInWindow(
            NavigationStack {
                SongsView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, nav)
            },
            size: CGSize(width: 1000, height: 700)
        )
        defer { tearDownWindow(stackWindow) }

        for cycle in 1...3 {
            var searchItem: UIBarButtonItem?
            try await waitUntil("Stack cycle \(cycle): native Search toolbar button should appear") {
                stackWindow.layoutIfNeeded()
                if let match = self.collectTrailingBarButtonItems(in: stackWindow).first(where: { self.isSearchBarButtonItem($0) }) {
                    searchItem = match
                    return true
                }
                return false
            }
            let buttonItem = try XCTUnwrap(searchItem)
            XCTAssertNil(buttonItem.customView)

            triggerBarButtonItem(buttonItem)

            try await waitUntil("Stack cycle \(cycle): clicking Search should mount visible UITextField") {
                stackWindow.layoutIfNeeded()
                return nav.isSearchPresented && self.hasVisibleMountedTextField(in: stackWindow)
            }

            nav.updateSearchQueryFromUser(longQuery)
            try await Task.sleep(for: .milliseconds(120))
            stackWindow.layoutIfNeeded()

            let textField = try XCTUnwrap(collectAllTextFields(in: stackWindow).first)
            let customView = try XCTUnwrap(
                collectTrailingBarButtonItems(in: stackWindow)
                    .compactMap(\.customView)
                    .first(where: { !collectViews(UITextField.self, in: $0).isEmpty })
            )
            XCTAssertGreaterThan(textField.frame.width, 0)
            XCTAssertLessThanOrEqual(textField.frame.width, maxAllowed)
            XCTAssertGreaterThan(customView.frame.width, 0)
            XCTAssertLessThanOrEqual(customView.frame.width, maxAllowed)
            XCTAssertEqual(customView.contentHuggingPriority(for: .horizontal), .required)
            XCTAssertTrue(
                customView.constraints.contains { $0.firstAttribute == .width && $0.isActive && $0.constant <= maxAllowed },
                "Stack cycle \(cycle): host customView missing active width constraint <= \(maxAllowed)"
            )

            // Close via the trailing UIButton inside the search capsule.
            let closeButton = try XCTUnwrap(
                collectViews(UIButton.self, in: customView)
                    .first(where: { $0.accessibilityIdentifier == "mac-toolbar-search-close" }),
                "Stack cycle \(cycle): expanded search capsule should expose a close UIButton"
            )
            closeButton.sendActions(for: .touchUpInside)

            try await waitUntil("Stack cycle \(cycle): close button should clear query and restore native Search button") {
                stackWindow.layoutIfNeeded()
                let item = self.collectTrailingBarButtonItems(in: stackWindow).first(where: { self.isSearchBarButtonItem($0) })
                return !nav.isSearchPresented
                    && nav.searchQuery.isEmpty
                    && item != nil
                    && item?.customView == nil
                    && self.collectAllTextFields(in: stackWindow).isEmpty
            }
        }

        // Part 2: SidebarRootView (NavigationSplitView) with Songs selected — click-expand + Cmd+F + blur + close.
        let sidebarNav = AppNavigation()
        sidebarNav.selectedTab = .library
        sidebarNav.librarySection = .songs
        sidebarNav.sidebarSelection = .songs
        sidebarNav.searchSource = .local

        let sidebarWindow = try hostInWindow(
            RootView(showPlayer: false, layout: .sidebar)
                .environment(stores.library)
                .environment(stores.queues)
                .environment(stores.player)
                .environment(stores.history)
                .environment(\.lyricsStore, LyricsStore(directory: makeTempDir()))
                .environment(\.appNavigation, sidebarNav)
                .environment(\.downloadManager, DownloadManager())
                .environment(\.extensionStore, ExtensionStore.shared)
                .environment(\.languageManager, LanguageManager.shared)
                .environment(\.locale, LanguageManager.shared.effectiveLocale)
                .environment(\.toastManager, ToastManager.shared)
                .environment(\.updateManager, UpdateManager())
                .applyTheme(ThemeManager.shared),
            size: CGSize(width: 1100, height: 700)
        )
        defer { tearDownWindow(sidebarWindow) }

        var sidebarSearchItem: UIBarButtonItem?
        try await waitUntil("SidebarRootView Songs toolbar should expose native Search button") {
            sidebarWindow.layoutIfNeeded()
            if let match = self.collectTrailingBarButtonItems(in: sidebarWindow).first(where: { self.isSearchBarButtonItem($0) }) {
                sidebarSearchItem = match
                return true
            }
            return false
        }
        let sidebarButton = try XCTUnwrap(sidebarSearchItem)
        XCTAssertNil(sidebarButton.customView)

        triggerBarButtonItem(sidebarButton)
        try await waitUntil("SidebarRootView click-expand should mount visible UITextField") {
            sidebarWindow.layoutIfNeeded()
            return sidebarNav.isSearchPresented && self.hasVisibleMountedTextField(in: sidebarWindow)
        }

        sidebarNav.updateSearchQueryFromUser(longQuery)
        try await Task.sleep(for: .milliseconds(150))
        sidebarWindow.layoutIfNeeded()

        let sidebarTextField = try XCTUnwrap(collectAllTextFields(in: sidebarWindow).first)
        let sidebarCustomView = try XCTUnwrap(
            collectTrailingBarButtonItems(in: sidebarWindow)
                .compactMap(\.customView)
                .first(where: { !collectViews(UITextField.self, in: $0).isEmpty })
        )
        XCTAssertGreaterThan(sidebarTextField.frame.width, 0)
        XCTAssertLessThanOrEqual(sidebarTextField.frame.width, maxAllowed)
        XCTAssertGreaterThan(sidebarCustomView.frame.width, 0)
        XCTAssertLessThanOrEqual(sidebarCustomView.frame.width, maxAllowed)
        XCTAssertEqual(sidebarCustomView.contentHuggingPriority(for: .horizontal), .required)
        XCTAssertTrue(
            sidebarCustomView.constraints.contains { $0.firstAttribute == .width && $0.isActive && $0.constant <= maxAllowed },
            "SidebarRootView search customView must carry active UIKit width constraints <= \(maxAllowed)"
        )

        // Resign focus past 500ms protection window: must stay open.
        sidebarNav.updateSearchQueryFromUser("")
        _ = sidebarTextField.resignFirstResponder()
        try await Task.sleep(for: .milliseconds(600))
        sidebarWindow.layoutIfNeeded()
        XCTAssertTrue(sidebarNav.isSearchPresented)
        XCTAssertTrue(hasVisibleMountedTextField(in: sidebarWindow))

        // Close button collapses back cleanly to native Search UIBarButtonItem.
        let sidebarCloseButton = try XCTUnwrap(
            collectViews(UIButton.self, in: sidebarCustomView)
                .first(where: { $0.accessibilityIdentifier == "mac-toolbar-search-close" })
        )
        sidebarCloseButton.sendActions(for: .touchUpInside)
        try await waitUntil("SidebarRootView close button should restore native Search button") {
            sidebarWindow.layoutIfNeeded()
            let item = self.collectTrailingBarButtonItems(in: sidebarWindow).first(where: { self.isSearchBarButtonItem($0) })
            return !sidebarNav.isSearchPresented
                && item != nil
                && item?.customView == nil
                && self.collectAllTextFields(in: sidebarWindow).isEmpty
        }
    }

    private func hasVisibleMountedTextField(in window: UIWindow) -> Bool {
        let fields = collectAllTextFields(in: window)
        guard !fields.isEmpty else { return false }
        return fields.contains { field in
            var current: UIView? = field
            while let view = current {
                if view.isHidden || view.alpha < 0.5 {
                    return false
                }
                current = view.superview
            }
            return true
        }
    }

    private func collectTrailingBarButtonItems(in window: UIWindow) -> [UIBarButtonItem] {
        var items: [UIBarButtonItem] = []
        let navControllers = collectViewControllers(UINavigationController.self, from: window.rootViewController)
        for navController in navControllers {
            let candidates = [navController.topViewController, navController.visibleViewController]
                .compactMap { $0 }
            for vc in candidates {
                items.append(contentsOf: vc.navigationItem.trailingItemGroups.flatMap(\.barButtonItems))
                items.append(contentsOf: vc.navigationItem.rightBarButtonItems ?? [])
            }
        }
        return items
    }

    private func isSearchBarButtonItem(_ item: UIBarButtonItem) -> Bool {
        let searchLabel = L10n.tr("Search")
        if item.title == searchLabel || item.accessibilityLabel == searchLabel {
            return true
        }
        if item.primaryAction?.title == searchLabel {
            return true
        }
        return false
    }

    private func triggerBarButtonItem(_ item: UIBarButtonItem) {
        if let action = item.primaryAction {
            action.performWithSender(item, target: nil)
            return
        }
        if let selector = item.action {
            UIApplication.shared.sendAction(selector, to: item.target, from: item, for: nil)
        }
    }

    private func collectAllTextFields(in window: UIWindow) -> [UITextField] {
        var fields = collectViews(UITextField.self, in: window)
        let items = collectTrailingBarButtonItems(in: window)
        for item in items {
            if let customView = item.customView {
                fields.append(contentsOf: collectViews(UITextField.self, in: customView))
            }
        }
        return fields
    }

    func testTransparentSongListsScrollViaNSEventBeforeAndAfterClick() async throws {
        let prevAnimations = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(true)
        defer { UIView.setAnimationsEnabled(prevAnimations) }

        // Verify the hit-testable clear color stays visually imperceptible (< 0.5/255) yet non-zero.
        var alpha: CGFloat = 0
        XCTAssertTrue(MacWindowTransparencyApplier.BackdropProbeView.scrollHitTestableClearColor.getWhite(nil, alpha: &alpha))
        XCTAssertGreaterThan(alpha, 0)
        XCTAssertLessThan(alpha, 0.005)

        let state = makeTempDir()
        let docs = makeTempDir()
        let fixture = try XCTUnwrap(Bundle(for: TransitionAndSearchUITests.self).url(forResource: "sample", withExtension: "mp3"))
        for i in 0..<40 {
            try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent(String(format: "scroll-%03d.mp3", i)))
        }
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
        player.play(library.tracks.map(\.id), startAt: 0)
        player.pause()

        let cases: [(String, Bool, Bool)] = [
            ("Queues_OpaqueWallpaper", true, false),
            ("Queues_Translucent", true, true),
            ("Songs_OpaqueWallpaper", false, false),
            ("Songs_Translucent", false, true),
        ]

        for (label, isQueues, isTranslucent) in cases {
            let themeManager = ThemeManager(directory: makeTempDir())
            themeManager.setSidebarBackgroundPreset(.blossom)
            themeManager.setBackgroundPreset(.paper)
            themeManager.setBackgroundOpacity(isTranslucent ? 0.85 : 1.0)
            let nav = AppNavigation()
            nav.sidebarSelection = isQueues ? .queues : .songs

            let content: AnyView = isQueues
                ? AnyView(NavigationStack { QueuesView().background { ThemeBackdropView() } })
                : AnyView(NavigationStack { SongsView().background { ThemeBackdropView() } })

            let hosted = content
                .background {
                    MacWindowTransparencyApplier(
                        isTranslucent: themeManager.isWindowTranslucent,
                        hasCustomSidebarColor: themeManager.activeSidebarBackgroundColor != nil
                    ).allowsHitTesting(false)
                }
                .environment(library)
                .environment(player)
                .environment(queues)
                .environment(history)
                .environment(\.appNavigation, nav)
                .applyTheme(themeManager)

            let window = try hostInWindow(hosted, size: CGSize(width: 1024, height: 768))
            defer {
                tearDownWindow(window)
                window.windowScene = nil
            }
            try await Task.sleep(for: .milliseconds(300))
            window.layoutIfNeeded()

            let nsWindow = try XCTUnwrap(matchingNSWindow(for: window))
            let cv = try XCTUnwrap(collectViews(UICollectionView.self, in: window).max {
                ($0.contentSize.height * $0.bounds.width) < ($1.contentSize.height * $1.bounds.width)
            })
            let cells = cv.visibleCells.sorted { $0.frame.minY < $1.frame.minY }
            XCTAssertGreaterThan(cells.count, 3, "\(label) should render visible rows")
            let pt2 = CGPoint(x: cells[2].convert(cells[2].bounds, to: window).midX + 40, y: cells[2].convert(cells[2].bounds, to: window).midY)
            let pt3 = CGPoint(x: cells[3].convert(cells[3].bounds, to: window).midX + 40, y: cells[3].convert(cells[3].bounds, to: window).midY)

            // Cold scroll before clicking.
            let beforeCold = cv.contentOffset.y
            await dispatchContinuousScrollBurst(at: pt3, uiWindow: window, nsWindow: nsWindow)
            XCTAssertGreaterThan(cv.contentOffset.y - beforeCold, 100, "\(label) must scroll before clicking")

            // Click row 2, wait for tap-flash to finish, then scroll again.
            cv.setContentOffset(.zero, animated: false)
            try await Task.sleep(for: .milliseconds(40))
            await dispatchMouseClick(at: pt2, uiWindow: window, nsWindow: nsWindow)
            try await Task.sleep(for: .milliseconds(350))
            let beforePostClick = cv.contentOffset.y
            await dispatchContinuousScrollBurst(at: pt3, uiWindow: window, nsWindow: nsWindow)
            XCTAssertGreaterThan(cv.contentOffset.y - beforePostClick, 100, "\(label) must remain scrollable after tap-flash ends")
        }
    }

    func testToolbarMenuIconsFollowGlobalTextColorOnLightAndDarkThemes() async throws {
        let testThemes: [(String, BackgroundColorPreset, String?, UIColor)] = [
            ("LightPaper", .paper, nil, try XCTUnwrap(UIColor(hex: AppearanceSettings.darkForegroundHex))),
            ("DarkMidnight", .midnight, nil, try XCTUnwrap(UIColor(hex: AppearanceSettings.lightForegroundHex))),
            ("CustomBlueText", .paper, "#224466", try XCTUnwrap(UIColor(hex: "#224466"))),
        ]

        for (label, preset, customFg, expectedColor) in testThemes {
            let themeManager = ThemeManager(directory: makeTempDir())
            themeManager.setBackgroundPreset(preset)
            themeManager.setForegroundPreset(.rose)
            themeManager.setCustomForegroundHex(customFg)

            let view = NavigationStack {
                Color.clear
                    .navigationTitle("Toolbar Contrast")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            TrackSortMenu(selection: .custom) { _ in }
                            Menu {
                                Button(L10n.tr("Edit All Songs' Tags…"), systemImage: "tag") {}
                            } label: {
                                ToolbarMenuIcon(title: L10n.tr("More"), systemImage: "ellipsis.circle")
                            }
                            .tint(themeManager.toolbarForegroundColor)
                        }
                    }
            }
            .applyTheme(themeManager)

            let window = try hostInWindow(view, size: CGSize(width: 900, height: 320))
            defer {
                tearDownWindow(window)
                window.windowScene = nil
            }
            try await Task.sleep(for: .milliseconds(300))
            window.layoutIfNeeded()

            let navBar = try XCTUnwrap(collectViews(UINavigationBar.self, in: window).first)
            let buttons = collectViews(UIButton.self, in: navBar)
            XCTAssertGreaterThanOrEqual(buttons.count, 2, "\(label) should render both toolbar menu buttons")

            var er: CGFloat = 0, eg: CGFloat = 0, eb: CGFloat = 0, ea: CGFloat = 0
            XCTAssertTrue(expectedColor.getRed(&er, green: &eg, blue: &eb, alpha: &ea))
            let expectedLuma = 0.2126 * er + 0.7152 * eg + 0.0722 * eb

            for btn in buttons {
                let actual = try XCTUnwrap(btn.tintColor, "\(label) toolbar menu button must carry a tintColor")
                var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
                XCTAssertTrue(actual.getRed(&ar, green: &ag, blue: &ab, alpha: &aa))
                // macOS Catalyst desaturates non-key toolbar bar buttons to their luminance grayscale;
                // checking perceived luminance verifies exact foreground tracking in both key and background runs.
                let actualLuma = 0.2126 * ar + 0.7152 * ag + 0.0722 * ab
                XCTAssertEqual(actualLuma, expectedLuma, accuracy: 0.04, "\(label) luminance mismatch (\(actual.hexString ?? "nil"))")
            }
        }
    }

    func testPlayShuffleButtonsRenderWithProminentAccentForeground() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        let themeManager = ThemeManager(directory: makeTempDir())
        themeManager.setBackgroundPreset(.paper)
        themeManager.setForegroundPreset(.rose)
        XCTAssertEqual(themeManager.prominentAccentForegroundHex, "#FFFFFF")

        let view = List {
            PlayShuffleButtons(ids: stores.library.tracks.map(\.id), queueName: "Test")
        }
        .listStyle(.plain)
        .environment(stores.player)
        .environment(stores.queues)
        .applyTheme(themeManager)

        let window = try hostInWindow(view, size: CGSize(width: 800, height: 300))
        defer {
            tearDownWindow(window)
            window.windowScene = nil
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        XCTAssertNotNil(window.rootViewController?.view)
    }

    private func matchingNSWindow(for uiWindow: UIWindow) -> NSObject? {
        guard let cls = NSClassFromString("NSApplication") as? AnyObject,
              let app = cls.perform(NSSelectorFromString("sharedApplication"))?.takeUnretainedValue() as? NSObject,
              let windows = app.perform(NSSelectorFromString("windows"))?.takeUnretainedValue() as? [NSObject] else { return nil }
        let uiWinsSel = NSSelectorFromString("uiWindows")
        return windows.first(where: { win in
            guard win.responds(to: uiWinsSel),
                  let list = win.perform(uiWinsSel)?.takeUnretainedValue() as? [AnyObject] else { return false }
            return list.contains { $0 === uiWindow }
        }) ?? windows.first
    }

    private func nsWindowBounds(_ obj: AnyObject, selector: String) -> CGRect? {
        let sel = NSSelectorFromString(selector)
        guard obj.responds(to: sel), let method = class_getInstanceMethod(type(of: obj), sel) else { return nil }
        typealias IMPType = @convention(c) (AnyObject, Selector) -> CGRect
        return unsafeBitCast(method_getImplementation(method), to: IMPType.self)(obj, sel)
    }

    private func nsWindowInt(_ obj: AnyObject, selector: String) -> Int? {
        let sel = NSSelectorFromString(selector)
        guard obj.responds(to: sel), let method = class_getInstanceMethod(type(of: obj), sel) else { return nil }
        typealias IMPType = @convention(c) (AnyObject, Selector) -> Int
        return unsafeBitCast(method_getImplementation(method), to: IMPType.self)(obj, sel)
    }

    private func nsWindowLocalPoints(for uiPoint: CGPoint, uiWindow: UIWindow, nsWindow: NSObject) -> (nsWinPt: CGPoint, cgPt: CGPoint) {
        let contentView = nsWindow.perform(NSSelectorFromString("contentView"))?.takeUnretainedValue() as? NSObject
        let contentBounds = contentView.flatMap { nsWindowBounds($0, selector: "bounds") } ?? CGRect(origin: .zero, size: uiWindow.bounds.size)
        let scaleX = uiWindow.bounds.width > 0 ? (contentBounds.width / uiWindow.bounds.width) : 1
        let scaleY = uiWindow.bounds.height > 0 ? (contentBounds.height / uiWindow.bounds.height) : 1
        let nsWinPt = CGPoint(x: uiPoint.x * scaleX, y: contentBounds.height - (uiPoint.y * scaleY))
        let mainScreenH = CGDisplayBounds(CGMainDisplayID()).height
        return (nsWinPt, CGPoint(x: nsWinPt.x, y: mainScreenH - nsWinPt.y))
    }

    private func dispatchContinuousScrollBurst(at uiPoint: CGPoint, uiWindow: UIWindow, nsWindow: NSObject) async {
        guard let nsEventClass = NSClassFromString("NSEvent") as? NSObject.Type,
              let fromCGSel = Optional(NSSelectorFromString("eventWithCGEvent:")),
              let fromCGMethod = class_getClassMethod(nsEventClass, fromCGSel) else { return }
        typealias FromCGIMP = @convention(c) (AnyObject, Selector, CGEvent) -> AnyObject?
        let makeEvent = unsafeBitCast(method_getImplementation(fromCGMethod), to: FromCGIMP.self)
        let (_, cgPt) = nsWindowLocalPoints(for: uiPoint, uiWindow: uiWindow, nsWindow: nsWindow)

        func sendTick(wheel1: Int32, phase: Int64) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: wheel1, wheel2: 0, wheel3: 0) else { return }
            cg.location = cgPt
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(wheel1))
            if let nsEvent = makeEvent(nsEventClass, fromCGSel, cg) as? NSObject {
                _ = nsWindow.perform(NSSelectorFromString("sendEvent:"), with: nsEvent)
            }
        }

        sendTick(wheel1: 0, phase: 1)
        try? await Task.sleep(for: .milliseconds(16))
        for _ in 0..<8 {
            sendTick(wheel1: -40, phase: 2)
            try? await Task.sleep(for: .milliseconds(16))
        }
        sendTick(wheel1: 0, phase: 4)
        try? await Task.sleep(for: .milliseconds(60))
    }

    private func dispatchMouseClick(at uiPoint: CGPoint, uiWindow: UIWindow, nsWindow: NSObject) async {
        guard let nsEventClass = NSClassFromString("NSEvent") as? NSObject.Type,
              let sel = Optional(NSSelectorFromString("mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:")),
              let method = class_getClassMethod(nsEventClass, sel) else { return }
        typealias MouseIMP = @convention(c) (
            AnyObject, Selector, UInt, CGPoint, UInt, TimeInterval, Int, AnyObject?, Int, Int, Float
        ) -> AnyObject?
        let makeMouse = unsafeBitCast(method_getImplementation(method), to: MouseIMP.self)
        let (nsWinPt, _) = nsWindowLocalPoints(for: uiPoint, uiWindow: uiWindow, nsWindow: nsWindow)
        let winNum = nsWindowInt(nsWindow, selector: "windowNumber") ?? 0
        if let down = makeMouse(nsEventClass, sel, 1, nsWinPt, 0, ProcessInfo.processInfo.systemUptime, winNum, nil, 101, 1, 1.0) as? NSObject {
            _ = nsWindow.perform(NSSelectorFromString("sendEvent:"), with: down)
        }
        try? await Task.sleep(for: .milliseconds(25))
        if let up = makeMouse(nsEventClass, sel, 2, nsWinPt, 0, ProcessInfo.processInfo.systemUptime, winNum, nil, 102, 1, 0.0) as? NSObject {
            _ = nsWindow.perform(NSSelectorFromString("sendEvent:"), with: up)
        }
    }

    private func findFirstArtworkLayerWinX(in root: CALayer, windowLayer: CALayer) -> CGFloat? {
        let size = root.bounds.size
        if abs(size.width - 44) <= 2 && abs(size.height - 44) <= 2 {
            return root.convert(root.bounds, to: windowLayer).minX
        }
        for sub in root.sublayers ?? [] {
            if let x = findFirstArtworkLayerWinX(in: sub, windowLayer: windowLayer) {
                return x
            }
        }
        return nil
    }

    private func invokeCGFloatGetter(_ obj: AnyObject, selectorName: String) -> CGFloat? {
        let sel = NSSelectorFromString(selectorName)
        guard obj.responds(to: sel), let method = class_getInstanceMethod(type(of: obj), sel) else { return nil }
        typealias GetterIMP = @convention(c) (AnyObject, Selector) -> CGFloat
        return unsafeBitCast(method_getImplementation(method), to: GetterIMP.self)(obj, sel)
    }

    func testQueuesLeadingSwipeInSplitViewHasNoSidebarSafeAreaGap() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }
        let sampleID = try XCTUnwrap(stores.library.tracks.first?.id)
        stores.player.play(Array(repeating: sampleID, count: 6), startAt: 0)
        stores.player.pause()

        let themeManager = ThemeManager(directory: makeTempDir())
        themeManager.setBackgroundPreset(.paper)
        themeManager.setSidebarBackgroundPreset(.blossom)

        let nav = AppNavigation()
        nav.sidebarSelection = .queues

        let window = try hostInWindow(
            RootView(showPlayer: false, layout: .sidebar)
                .environment(stores.library)
                .environment(stores.queues)
                .environment(stores.player)
                .environment(stores.history)
                .environment(\.lyricsStore, LyricsStore(directory: makeTempDir()))
                .environment(\.appNavigation, nav)
                .environment(\.downloadManager, DownloadManager())
                .environment(\.extensionStore, ExtensionStore.shared)
                .environment(\.languageManager, LanguageManager.shared)
                .environment(\.locale, LanguageManager.shared.effectiveLocale)
                .environment(\.toastManager, ToastManager.shared)
                .environment(\.updateManager, UpdateManager())
                .applyTheme(themeManager),
            size: CGSize(width: 1200, height: 760)
        )
        defer {
            tearDownWindow(window)
            window.windowScene = nil
        }

        let targetIndexPath = IndexPath(item: 1, section: 0)
        var queueCollectionView: UICollectionView?
        try await waitUntil("Queues split-view list should mount with swipe gesture and visible cells") {
            window.layoutIfNeeded()
            if let cv = self.collectViews(UICollectionView.self, in: window).first(where: { c in
                (c.gestureRecognizers ?? []).contains { String(describing: type(of: $0)).contains("SwipeActionPan") }
                    && c.bounds.width > 500
                    && c.cellForItem(at: targetIndexPath) != nil
            }) {
                queueCollectionView = cv
                return true
            }
            return false
        }

        let cv = try XCTUnwrap(queueCollectionView)
        let cell = try XCTUnwrap(cv.cellForItem(at: targetIndexPath))

        XCTAssertEqual(
            cv.safeAreaInsets.left,
            0,
            accuracy: 0.5,
            "Queues list must not bleed into NavigationSplitView's leading sidebar safe area"
        )
        XCTAssertGreaterThanOrEqual(cell.frame.height, 70, "Queue row height should remain compact-pill tall (~74pt)")
        XCTAssertLessThanOrEqual(cell.frame.height, 78, "Queue row height should remain compact-pill tall (~74pt)")

        let beforeArtX = try XCTUnwrap(
            findFirstArtworkLayerWinX(in: cell.contentView.layer, windowLayer: window.layer),
            "Queue row should render a 44x44 artwork layer"
        )
        XCTAssertGreaterThanOrEqual(beforeArtX, 240, "Queue row leading margin must stay at ~20pt past the 224pt sidebar")
        XCTAssertLessThanOrEqual(beforeArtX, 248, "Queue row leading margin must stay at ~20pt past the 224pt sidebar")

        let swipeGR = try XCTUnwrap((cv.gestureRecognizers ?? []).first {
            String(describing: type(of: $0)).contains("SwipeActionPan")
        })
        let handler = try XCTUnwrap(swipeGR.delegate as? NSObject)
        let controller = try XCTUnwrap(
            handler.perform(NSSelectorFromString("swipeController"))?.takeUnretainedValue() as? NSObject
        )

        let dirSel = NSSelectorFromString("_swipeDirectionForLeadingEdge:")
        let cfgSel = NSSelectorFromString("_swipeActionsConfigurationForSwipeDirection:indexPath:")
        let swipeSel = NSSelectorFromString("swipeItemAtIndexPath:configuration:direction:animated:completion:")
        let resetSel = NSSelectorFromString("resetSwipedItemAnimated:completion:")

        typealias DirIMP = @convention(c) (AnyObject, Selector, ObjCBool) -> UInt
        typealias CfgIMP = @convention(c) (AnyObject, Selector, UInt, NSIndexPath) -> AnyObject?
        typealias SwipeIMP = @convention(c) (AnyObject, Selector, NSIndexPath, AnyObject?, UInt, ObjCBool, AnyObject?) -> Void
        typealias ResetIMP = @convention(c) (AnyObject, Selector, ObjCBool, AnyObject?) -> Void

        let dirFn = unsafeBitCast(method_getImplementation(try XCTUnwrap(class_getInstanceMethod(type(of: controller), dirSel))), to: DirIMP.self)
        let cfgFn = unsafeBitCast(method_getImplementation(try XCTUnwrap(class_getInstanceMethod(type(of: controller), cfgSel))), to: CfgIMP.self)
        let swipeFn = unsafeBitCast(method_getImplementation(try XCTUnwrap(class_getInstanceMethod(type(of: controller), swipeSel))), to: SwipeIMP.self)
        let resetFn = unsafeBitCast(method_getImplementation(try XCTUnwrap(class_getInstanceMethod(type(of: controller), resetSel))), to: ResetIMP.self)

        // Leading swipe ("Play Next")
        let leadingDir = dirFn(controller, dirSel, ObjCBool(true))
        let leadingCfg = cfgFn(controller, cfgSel, leadingDir, targetIndexPath as NSIndexPath)
        swipeFn(controller, swipeSel, targetIndexPath as NSIndexPath, leadingCfg, leadingDir, ObjCBool(false), nil)
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()

        let swipeViews = collectViews(UIView.self, in: window).filter {
            String(describing: type(of: $0)).localizedCaseInsensitiveContains("swipe")
        }
        let openThreshold: CGFloat = try XCTUnwrap(
            swipeViews.compactMap { invokeCGFloatGetter($0, selectorName: "openThreshold") }.first,
            "Leading swipe must create a pull view with an openThreshold"
        )
        let buttonView: UIView = try XCTUnwrap(
            swipeViews.first { String(describing: type(of: $0)).contains("DynamicButtonView") },
            "Leading swipe must create a dynamic action button view"
        )
        let buttonWinFrame = buttonView.convert(buttonView.bounds, to: window)
        let openContentWin = cell.contentView.convert(cell.contentView.bounds, to: window)
        let openArtX = try XCTUnwrap(findFirstArtworkLayerWinX(in: cell.contentView.layer, windowLayer: window.layer))

        XCTAssertLessThanOrEqual(openThreshold, 100, "Leading openThreshold must not include the 224pt sidebar width")
        XCTAssertGreaterThanOrEqual(buttonWinFrame.minX, 228, "Action button should sit cleanly to the right of the 224pt sidebar")
        XCTAssertLessThanOrEqual(buttonWinFrame.maxX, 310, "Action button should stay compact near the sidebar edge")
        XCTAssertLessThanOrEqual(
            openContentWin.minX - buttonWinFrame.maxX,
            20,
            "Empty gap between leading swipe button and row content must stay compact (~10pt, not ~234pt)"
        )
        XCTAssertLessThanOrEqual(
            openArtX - beforeArtX,
            100,
            "Swiped row artwork shift must match openThreshold (~80pt, not ~304pt)"
        )

        resetFn(controller, resetSel, ObjCBool(false), nil)
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()

        // Trailing swipe ("Remove") must continue working normally.
        let trailingDir = dirFn(controller, dirSel, ObjCBool(false))
        let trailingCfg = cfgFn(controller, cfgSel, trailingDir, targetIndexPath as NSIndexPath)
        swipeFn(controller, swipeSel, targetIndexPath as NSIndexPath, trailingCfg, trailingDir, ObjCBool(false), nil)
        try await Task.sleep(for: .milliseconds(100))
        window.layoutIfNeeded()

        let trailingArtX = try XCTUnwrap(findFirstArtworkLayerWinX(in: cell.contentView.layer, windowLayer: window.layer))
        let trailingShift = trailingArtX - beforeArtX
        XCTAssertLessThanOrEqual(trailingShift, -60, "Trailing swipe should still shift row left by ~80pt")
        XCTAssertGreaterThanOrEqual(trailingShift, -100, "Trailing swipe should not over-shift row left")

        resetFn(controller, resetSel, ObjCBool(false), nil)
    }
    #endif

    #if !targetEnvironment(macCatalyst)

    func testIOSSongsSearchFieldVisibleImmediatelyWithoutClickingCloudSource() async throws {
        let stores = try await makeStores()
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs
        navigation.searchSource = .local

        let host = LibraryView()
            .environment(stores.library)
            .environment(stores.player)
            .environment(stores.queues)
            .environment(stores.history)
            .environment(\.appNavigation, navigation)
        let window = try hostInWindow(NavigationStack { host }, size: CGSize(width: 390, height: 844))
        defer { tearDownWindow(window) }

        try await waitUntil("iOS SongsView should render its search field immediately without cloud source selection") {
            window.layoutIfNeeded()
            return !self.collectViews(UITextField.self, in: window).isEmpty
        }

        let navControllers = collectViewControllers(UINavigationController.self, from: window.rootViewController)
        for navController in navControllers {
            XCTAssertNil(navController.topViewController?.navigationItem.searchController)
        }
    }

    func testIOSSwitchingCloudSourceDoesNotForceSearchPresentation() async throws {
        let store = ExtensionStore(
            baseDirectory: makeTempDir(),
            registry: CloudProviderRegistry(),
            transport: NoopCloudHTTPTransport()
        )
        let controller = CloudSearchController { _, _, _, _, _ in
            CloudSearchPage(items: [], nextCursor: nil)
        }
        let navigation = AppNavigation()
        XCTAssertFalse(navigation.isSearchPresented)

        let descriptor = CloudSearchExtensionDescriptor(
            id: "ext.ios",
            providerID: "ext.ios.provider",
            name: "Ext iOS",
            badgeLabel: "Ext",
            searchKinds: [.track],
            supportsStream: true,
            supportsCollection: false,
            supportsCookie: false
        )

        controller.switchSource(
            to: .cloud(extensionID: "ext.ios"),
            currentQuery: "",
            activeExtensions: [descriptor],
            navigation: navigation,
            extensionStore: store
        )

        XCTAssertEqual(navigation.searchSource, .cloud(extensionID: "ext.ios"))
        XCTAssertFalse(navigation.isSearchPresented)
    }

    func testLibrarySubtabSwitchingRendersCleanly() async throws {
        let stores = try await makeStores()
        defer { stores.player.shutdown() }

        let navigation = AppNavigation()
        navigation.selectedTab = .library
        navigation.librarySection = .songs

        let window = try hostInWindow(
            NavigationStack {
                LibraryView()
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
            },
            size: CGSize(width: 390, height: 844)
        )
        defer { tearDownWindow(window) }

        for section in [LibraryView.Section.albums, .artists, .playlists, .songs] {
            navigation.librarySection = section
            try await Task.sleep(for: .milliseconds(80))
            window.layoutIfNeeded()
            XCTAssertEqual(navigation.librarySection, section)
        }
    }

    func testFullPlayerTwoColumnLyricsToQueueSwitchRendersCleanly() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        if let id = stores.library.tracks.first?.id {
            stores.player.play([id], startAt: 0)
            stores.player.pause()
        }

        let navigation = AppNavigation()
        let window = try hostInWindow(
            FullPlayerView(onClose: {})
                .environment(stores.library)
                .environment(stores.player)
                .environment(stores.queues)
                .environment(stores.history)
                .environment(\.appNavigation, navigation),
            size: CGSize(width: 960, height: 700)
        )
        defer { tearDownWindow(window) }

        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        XCTAssertNotNil(window.rootViewController?.view)
    }

    func testFullPlayerSingleColumnAndOverlayLyricsRenderCleanly() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        if let id = stores.library.tracks.first?.id {
            stores.player.play([id], startAt: 0)
            stores.player.pause()
        }

        let navigation = AppNavigation()
        let window = try hostInWindow(
            ZStack {
                FullPlayerView(onClose: {})
                LyricsView(isOverlay: true, onDone: {})
            }
            .environment(stores.library)
            .environment(stores.player)
            .environment(stores.queues)
            .environment(stores.history)
            .environment(\.appNavigation, navigation),
            size: CGSize(width: 390, height: 844)
        )
        defer { tearDownWindow(window) }

        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        XCTAssertNotNil(window.rootViewController?.view)
    }
    #endif

    func testFullPlayerThemedPlayButtonAndBottomDockRenderAcrossThemesAndSizes() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }

        if let id = stores.library.tracks.first?.id {
            stores.player.play([id], startAt: 0)
            stores.player.pause()
        }

        let cases: [(name: String, bg: BackgroundColorPreset, fg: ForegroundColorPreset, size: CGSize)] = [
            ("blossom_coral_compact", .blossom, .coral, CGSize(width: 390, height: 844)),
            ("paper_coral_wide", .paper, .coral, CGSize(width: 960, height: 700)),
            ("paper_amber_compact", .paper, .amber, CGSize(width: 390, height: 844)),
            ("obsidian_coral_wide", .obsidian, .coral, CGSize(width: 960, height: 700)),
        ]

        for entry in cases {
            let themeDir = makeTempDir()
            let themeManager = ThemeManager(directory: themeDir)
            themeManager.setBackgroundPreset(entry.bg)
            themeManager.setForegroundPreset(entry.fg)

            let ratio = ThemeColorHex.contrastRatio(
                hexA: themeManager.prominentAccentForegroundHex,
                hexB: themeManager.activeAccentHex
            ) ?? 0
            XCTAssertGreaterThanOrEqual(ratio, 3.0, "Expected high contrast for \(entry.name)")

            let navigation = AppNavigation()
            let window = try hostInWindow(
                FullPlayerView(onClose: {})
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(stores.queues)
                    .environment(stores.history)
                    .environment(\.appNavigation, navigation)
                    .applyTheme(themeManager),
                size: entry.size
            )
            defer { tearDownWindow(window) }

            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
            XCTAssertNotNil(window.rootViewController?.view)
        }
    }

    #if targetEnvironment(macCatalyst)
    func testFullPlayerQueueNavigationStackIsTransparentImmediatelyAfterFolderPlayback() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }
        let trackIDs = stores.library.tracks.map(\.id)
        XCTAssertFalse(trackIDs.isEmpty)

        let defaults = UserDefaults.standard
        let previousSidePane = defaults.object(forKey: "playerSidePane")
        defaults.set(FullPlayerView.SidePane.queue.rawValue, forKey: "playerSidePane")
        defer {
            if let previousSidePane {
                defaults.set(previousSidePane, forKey: "playerSidePane")
            } else {
                defaults.removeObject(forKey: "playerSidePane")
            }
        }

        let cases: [(name: String, bg: BackgroundColorPreset, sidebar: BackgroundColorPreset)] = [
            ("blossom_opaque", .blossom, .blossom),
            ("default_system_opaque", .default, .default),
        ]

        func effectiveAlpha(_ color: UIColor?, traits: UITraitCollection) -> CGFloat {
            guard let resolved = color?.resolvedColor(with: traits) else { return 0 }
            var a: CGFloat = 0
            if resolved.getRed(nil, green: nil, blue: nil, alpha: &a) { return a }
            if resolved.getWhite(nil, alpha: &a) { return a }
            return resolved.cgColor.alpha
        }

        for entry in cases {
            let themeManager = ThemeManager(directory: makeTempDir())
            themeManager.setBackgroundPreset(entry.bg)
            themeManager.setSidebarBackgroundPreset(entry.sidebar)
            themeManager.setBackgroundOpacity(1.0)

            let nav = AppNavigation()
            nav.sidebarSelection = .folders
            nav.showPlayer = false

            let window = try hostInWindow(
                RootView(showPlayer: false, layout: .sidebar)
                    .frame(width: 1024, height: 768)
                    .environment(stores.library)
                    .environment(stores.queues)
                    .environment(stores.player)
                    .environment(stores.history)
                    .environment(\.lyricsStore, LyricsStore(directory: makeTempDir()))
                    .environment(\.appNavigation, nav)
                    .environment(\.downloadManager, DownloadManager())
                    .environment(\.extensionStore, ExtensionStore.shared)
                    .environment(\.languageManager, LanguageManager.shared)
                    .environment(\.locale, LanguageManager.shared.effectiveLocale)
                    .environment(\.toastManager, ToastManager.shared)
                    .environment(\.updateManager, UpdateManager())
                    .applyTheme(themeManager),
                size: CGSize(width: 1024, height: 768)
            )
            defer {
                tearDownWindow(window)
                window.windowScene = nil
            }

            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()

            // Simulate playing from a folder while the dedicated full player is closed.
            stores.player.playInNamedQueue(trackIDs, name: "Folder Queue", startAt: 0, shuffle: false)
            stores.player.pause()
            stores.queues.selectViewedQueue(stores.queues.playingQueueID)
            try await Task.sleep(for: .milliseconds(100))

            // Open the dedicated full player directly onto the Queue pane without switching queues or importing lyrics.
            nav.showPlayer = true

            var rightPaneNavs: [UINavigationController] = []
            try await waitUntil("Expected embedded right-pane UINavigationController with populated queue list for \(entry.name)") {
                window.layoutIfNeeded()
                let navControllers = self.collectViewControllers(UINavigationController.self, from: window.rootViewController)
                rightPaneNavs = navControllers.filter { navVC in
                    guard navVC.isViewLoaded, navVC.view.window === window, !navVC.view.isHidden, navVC.view.alpha > 0.5 else {
                        return false
                    }
                    let frame = navVC.view.convert(navVC.view.bounds, to: window)
                    return frame.width > 120 && frame.height > 200 && frame.minX > window.bounds.midX - 60
                }
                return !rightPaneNavs.isEmpty && rightPaneNavs.allSatisfy { !self.collectViews(UICollectionView.self, in: $0.view).isEmpty }
            }
            // Allow scheduled transparency passes (including +0.08s post-transition pass) to settle.
            try await Task.sleep(for: .milliseconds(150))
            window.layoutIfNeeded()

            for navVC in rightPaneNavs {
                let navAlpha = effectiveAlpha(navVC.view.backgroundColor, traits: navVC.traitCollection)
                XCTAssertFalse(navVC.view.isOpaque, "\(entry.name): navVC.view should not be opaque")
                XCTAssertLessThan(navAlpha, 0.01, "\(entry.name): navVC.view should be transparent (got alpha=\(navAlpha))")

                if let topView = navVC.topViewController?.view {
                    let topAlpha = effectiveAlpha(topView.backgroundColor, traits: navVC.traitCollection)
                    XCTAssertFalse(topView.isOpaque, "\(entry.name): topViewController.view should not be opaque")
                    XCTAssertLessThan(topAlpha, 0.01, "\(entry.name): topViewController.view should be transparent (got alpha=\(topAlpha))")
                }

                let collectionViews = collectViews(UICollectionView.self, in: navVC.view)
                XCTAssertFalse(collectionViews.isEmpty, "\(entry.name): expected populated queue UICollectionView")
                for cv in collectionViews {
                    let cvAlpha = effectiveAlpha(cv.backgroundColor, traits: cv.traitCollection)
                    XCTAssertFalse(cv.isOpaque, "\(entry.name): queue UICollectionView should not be opaque")
                    XCTAssertGreaterThan(cvAlpha, 0, "\(entry.name): queue UICollectionView should retain hit-testable clear alpha")
                    XCTAssertLessThan(cvAlpha, 0.005, "\(entry.name): queue UICollectionView should remain visually transparent (got alpha=\(cvAlpha))")
                }
            }
        }
    }
    #endif

    func testLyricsEmptyStateAndCloudLyricsPickerRenderWithHighContrastButtons() async throws {
        let stores = try await makeStores(withSampleTrack: true)
        defer { stores.player.shutdown() }
        let track = try XCTUnwrap(stores.library.tracks.first)
        stores.player.play([track.id], startAt: 0)
        stores.player.pause()

        let cases: [(name: String, bg: BackgroundColorPreset, fg: ForegroundColorPreset)] = [
            ("paper_coral", .paper, .coral),
            ("paper_amber", .paper, .amber),
            ("obsidian_coral", .obsidian, .coral),
        ]

        for entry in cases {
            let themeManager = ThemeManager(directory: makeTempDir())
            themeManager.setBackgroundPreset(entry.bg)
            themeManager.setForegroundPreset(entry.fg)

            let ratio = ThemeColorHex.contrastRatio(
                hexA: themeManager.prominentAccentForegroundHex,
                hexB: themeManager.activeAccentHex
            ) ?? 0
            XCTAssertGreaterThanOrEqual(ratio, 3.0, "Expected prominent accent contrast >= 3.0 for \(entry.name)")
            XCTAssertNotNil(themeManager.primaryForegroundColor, "Expected resolved primary foreground for \(entry.name)")

            let lyricsWindow = try hostInWindow(
                LyricsView(embedded: true)
                    .background { ThemeBackdropView() }
                    .environment(stores.library)
                    .environment(stores.player)
                    .environment(\.lyricsStore, LyricsStore(directory: makeTempDir()))
                    .environment(\.extensionStore, ExtensionStore.shared)
                    .environment(\.languageManager, LanguageManager.shared)
                    .environment(\.locale, LanguageManager.shared.effectiveLocale)
                    .environment(\.toastManager, ToastManager.shared)
                    .applyTheme(themeManager),
                size: CGSize(width: 480, height: 640)
            )
            defer { tearDownWindow(lyricsWindow) }
            try await Task.sleep(for: .milliseconds(250))
            lyricsWindow.layoutIfNeeded()
            XCTAssertNotNil(lyricsWindow.rootViewController?.view)

            let pickerWindow = try hostInWindow(
                CloudLyricsPickerSheet(track: track, canExportSidecar: true) { _, _ in }
                    .environment(\.extensionStore, ExtensionStore.shared)
                    .environment(\.languageManager, LanguageManager.shared)
                    .environment(\.locale, LanguageManager.shared.effectiveLocale)
                    .applyTheme(themeManager),
                size: CGSize(width: 780, height: 580)
            )
            defer { tearDownWindow(pickerWindow) }
            try await Task.sleep(for: .milliseconds(250))
            pickerWindow.layoutIfNeeded()
            XCTAssertNotNil(pickerWindow.rootViewController?.view)
        }
    }

    // MARK: - Helpers

    private struct TestStores {
        let library: LibraryStore
        let queues: QueueStore
        let history: PlayHistoryStore
        let player: PlayerController
    }

    private func makeStores(withSampleTrack: Bool = false) async throws -> TestStores {
        let state = makeTempDir()
        let docs = makeTempDir()
        if withSampleTrack {
            let fixture = try XCTUnwrap(Bundle(for: TransitionAndSearchUITests.self).url(forResource: "sample", withExtension: "mp3"))
            try FileManager.default.copyItem(at: fixture, to: docs.appendingPathComponent("sample.mp3"))
        }
        let library = LibraryStore(
            directory: state,
            documentsURL: docs,
            reader: StubReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork"))
        )
        if withSampleTrack {
            await library.rescan()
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
        return TestStores(library: library, queues: queues, history: history, player: player)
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

    private func collectViews<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
        var result: [T] = []
        if let match = root as? T {
            result.append(match)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectViews(type, in: subview))
        }
        return result
    }

    private func collectViewControllers<T: UIViewController>(_ type: T.Type, from root: UIViewController?) -> [T] {
        guard let root else { return [] }
        var result: [T] = []
        if let match = root as? T {
            result.append(match)
        }
        for child in root.children {
            result.append(contentsOf: collectViewControllers(type, from: child))
        }
        if let presented = root.presentedViewController {
            result.append(contentsOf: collectViewControllers(type, from: presented))
        }
        return result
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

private final class NoopCloudHTTPTransport: CloudHTTPTransport, @unchecked Sendable {
    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        HTTPResponseData(statusCode: 200, headers: [:], data: Data(), finalURL: request.url)
    }
}
