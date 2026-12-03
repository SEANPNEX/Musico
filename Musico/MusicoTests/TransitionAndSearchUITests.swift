import XCTest
import SwiftUI
import UIKit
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

    func testMacToolbarSearchStateButtonExpandAndFocusHandoff() {
        var state = MacToolbarSearchState()
        XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))
        XCTAssertFalse(state.shouldRenderVisuallyExpanded(query: ""))

        state.beginExpand()
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)
        XCTAssertTrue(state.shouldShowExpandedBar(isFocused: false, query: ""))
        XCTAssertTrue(state.shouldRenderVisuallyExpanded(query: ""))

        let navAction = state.syncFromNavigation(presented: true, isFocused: false, query: "")
        XCTAssertEqual(navAction, .scheduleFocus)
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // Transient focus bounce during mount must not collapse the bar.
        let bounceAction = state.syncFromFocus(wasFocused: true, focused: false, query: "")
        XCTAssertEqual(bounceAction, .none)
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // Focus acquired clears the handoff guard.
        let focusAction = state.syncFromFocus(wasFocused: false, focused: true, query: "")
        XCTAssertEqual(focusAction, .setNavigationPresented(true, animateCollapse: false))
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertFalse(state.isAwaitingFocus)

        // Real blur with empty query starts a two-phase animated collapse.
        let blurAction = state.syncFromFocus(wasFocused: true, focused: false, query: "")
        XCTAssertEqual(blurAction, .setNavigationPresented(false, animateCollapse: true))
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)
        XCTAssertFalse(state.shouldRenderVisuallyExpanded(query: ""))

        // Completing the collapse unmounts the field back to the native button.
        state.finishCollapse(isFocused: false, query: "")
        XCTAssertFalse(state.isMounted)
        XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))
    }

    func testMacToolbarSearchStateBlurWithNonEmptyQueryStaysExpanded() {
        var state = MacToolbarSearchState()
        state.beginExpand()
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: "jazz"),
            .setNavigationPresented(true, animateCollapse: false)
        )

        let blurAction = state.syncFromFocus(wasFocused: true, focused: false, query: "jazz")
        XCTAssertEqual(blurAction, .setNavigationPresented(false, animateCollapse: false))
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.shouldShowExpandedBar(isFocused: false, query: "jazz"))
        XCTAssertTrue(state.shouldRenderVisuallyExpanded(query: "jazz"))
    }

    func testMacToolbarSearchStateCmdFAndDismissal() {
        var state = MacToolbarSearchState()
        XCTAssertEqual(
            state.syncFromNavigation(presented: true, isFocused: false, query: ""),
            .scheduleFocus
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // Navigation dismissal with empty query starts two-phase collapse; repeated dismissal is a no-op.
        XCTAssertEqual(
            state.syncFromNavigation(presented: false, isFocused: false, query: ""),
            .beginAnimatedCollapse
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)
        XCTAssertFalse(state.isAwaitingFocus)
        XCTAssertEqual(
            state.syncFromNavigation(presented: false, isFocused: false, query: ""),
            .none
        )

        state.finishCollapse(isFocused: false, query: "")
        XCTAssertFalse(state.isMounted)

        // Navigation dismissal with non-empty query keeps expanded.
        XCTAssertEqual(
            state.syncFromNavigation(presented: true, isFocused: false, query: "city"),
            .scheduleFocus
        )
        XCTAssertEqual(
            state.syncFromNavigation(presented: false, isFocused: false, query: "city"),
            .none
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertFalse(state.isAwaitingFocus)

        // Explicit collapse begins exit transition and finishCollapse unmounts once query is cleared.
        state.beginCollapse()
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)
        state.finishCollapse(isFocused: false, query: "")
        XCTAssertFalse(state.isMounted)
        XCTAssertFalse(state.isAwaitingFocus)
    }

    func testMacToolbarSearchStateInterruptsCollapseOnCmdF() {
        var state = MacToolbarSearchState()
        state.beginExpand()
        _ = state.syncFromFocus(wasFocused: false, focused: true, query: "")
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: true, focused: false, query: ""),
            .setNavigationPresented(false, animateCollapse: true)
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)

        // Pressing Cmd+F mid-collapse cancels visual collapse and schedules focus again.
        XCTAssertEqual(
            state.syncFromNavigation(presented: true, isFocused: false, query: ""),
            .scheduleFocus
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // Any stale finishCollapse call must be ignored while expanded.
        state.finishCollapse(isFocused: false, query: "")
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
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

        for _ in 0..<5 {
            // Cmd+F expand
            XCTAssertEqual(state.beginExpand(isFocused: false), .scheduleFocus)
            XCTAssertTrue(state.isMounted)
            XCTAssertTrue(state.isVisualExpanded)
            XCTAssertTrue(state.isAwaitingFocus)

            // Focus acquired
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: false, focused: true, query: ""),
                .setNavigationPresented(true, animateCollapse: false)
            )
            XCTAssertFalse(state.isAwaitingFocus)

            // Pressing Cmd+F while already expanded & focused must not re-arm isAwaitingFocus.
            XCTAssertEqual(state.beginExpand(isFocused: true), .none)
            XCTAssertFalse(state.isAwaitingFocus)

            // Cancel via Escape / xmark
            state.beginCollapse()
            XCTAssertTrue(state.isMounted)
            XCTAssertFalse(state.isVisualExpanded)
            XCTAssertFalse(state.isAwaitingFocus)

            // Late focus-loss callback after beginCollapse() must not restart collapse animation.
            XCTAssertEqual(
                state.syncFromFocus(wasFocused: true, focused: false, query: ""),
                .setNavigationPresented(false, animateCollapse: false)
            )

            // Complete collapse unmount
            state.finishCollapse(isFocused: false, query: "")
            XCTAssertFalse(state.isMounted)
            XCTAssertFalse(state.isVisualExpanded)
            XCTAssertFalse(state.isAwaitingFocus)
            XCTAssertFalse(state.shouldShowExpandedBar(isFocused: false, query: ""))
        }
    }

    func testMacToolbarSearchStateMidCollapseReopenAndBlurDuringHandoff() {
        var state = MacToolbarSearchState()

        // Expand and focus, then begin collapsing.
        state.beginExpand()
        _ = state.syncFromFocus(wasFocused: false, focused: true, query: "")
        state.beginCollapse()
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)

        // Immediate 0ms Cmd+F before UIKit delivers the blur from beginCollapse() re-arms isAwaitingFocus.
        XCTAssertEqual(state.beginExpand(isFocused: true), .scheduleFocus)
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // The delayed blur from the cancelled collapse must be ignored during handoff.
        XCTAssertEqual(state.syncFromFocus(wasFocused: true, focused: false, query: ""), .none)
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)

        // After handoff window finishes, bar remains open and a fresh Cmd+F still schedules focus
        // even if navigation.isSearchPresented was already true.
        state.finishFocusHandoff()
        XCTAssertFalse(state.isAwaitingFocus)
        XCTAssertEqual(state.beginExpand(isFocused: false), .scheduleFocus)
        XCTAssertTrue(state.isMounted)
        XCTAssertTrue(state.isVisualExpanded)
        XCTAssertTrue(state.isAwaitingFocus)

        // Mounting with a pre-existing non-empty query keeps collapse smooth when later cleared.
        var restored = MacToolbarSearchState()
        restored.syncMountedForNonEmptyQuery()
        XCTAssertTrue(restored.isMounted)
        XCTAssertTrue(restored.isVisualExpanded)
        restored.beginCollapse()
        XCTAssertTrue(restored.isMounted)
        XCTAssertFalse(restored.isVisualExpanded)
        restored.finishCollapse(isFocused: false, query: "")
        XCTAssertFalse(restored.isMounted)
    }

    func testMacToolbarSearchStateRejectsLateFocusDuringCollapse() {
        var state = MacToolbarSearchState()
        state.beginExpand()
        state.beginCollapse()
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)

        // A stale/late focus event arriving while collapsing an empty search bar must be rejected
        // instead of popping the bar back open or flipping navigation.isSearchPresented back to true.
        XCTAssertEqual(
            state.syncFromFocus(wasFocused: false, focused: true, query: ""),
            .clearFocus
        )
        XCTAssertTrue(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)

        // Once the collapse timer completes, the field unmounts cleanly.
        state.finishCollapse(isFocused: false, query: "")
        XCTAssertFalse(state.isMounted)
        XCTAssertFalse(state.isVisualExpanded)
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
