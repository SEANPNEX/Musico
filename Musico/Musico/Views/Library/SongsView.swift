import SwiftUI
#if targetEnvironment(macCatalyst)
import QuartzCore
import UIKit
#endif

enum SongSort: String, CaseIterable, Identifiable {
    case title = "Title", artist = "Artist", album = "Album", dateAdded = "Recently Added"
    var id: String { rawValue }

    @MainActor
    var localizedTitle: String { L10n.tr(rawValue) }
}

enum MacToolbarSearchTransition {
    static let duration: TimeInterval = 0.26
    static let collapsedStartWidth: CGFloat = 76

    static func startWidth(forTargetWidth targetWidth: CGFloat) -> CGFloat {
        guard targetWidth.isFinite, targetWidth > 0 else {
            return collapsedStartWidth
        }
        return min(targetWidth, collapsedStartWidth)
    }

    static func easedProgress(_ rawProgress: Double) -> Double {
        let clamped = min(max(rawProgress, 0), 1)
        return 1.0 - pow(1.0 - clamped, 3.2)
    }

    static func interpolatedWidth(
        progress: Double,
        startWidth: CGFloat,
        targetWidth: CGFloat
    ) -> CGFloat {
        let eased = CGFloat(easedProgress(progress))
        let width = startWidth + (targetWidth - startWidth) * eased
        return min(targetWidth, max(startWidth, width))
    }

    static func textFieldAlpha(progress: Double) -> CGFloat {
        let normalized = (progress - 0.15) / (0.70 - 0.15)
        return CGFloat(min(max(normalized, 0), 1))
    }

    static func clearButtonAlpha(progress: Double) -> CGFloat {
        let normalized = (progress - 0.35) / (0.85 - 0.35)
        return CGFloat(min(max(normalized, 0), 1))
    }
}

struct MacToolbarSearchState: Equatable {
    static let focusProtectionDuration: TimeInterval = 0.50
    static let maxExpandedCapsuleWidth: CGFloat = 240
    static let minExpandedCapsuleWidth: CGFloat = 140

    static func expandedCapsuleWidth(
        forContainerWidth containerWidth: CGFloat,
        showsTrailingActions: Bool
    ) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return maxExpandedCapsuleWidth
        }
        let reservedChrome: CGFloat = showsTrailingActions ? 280 : 140
        let available = containerWidth - reservedChrome
        return min(maxExpandedCapsuleWidth, max(minExpandedCapsuleWidth, available))
    }

    enum ExpandAction: Equatable {
        case none
        case scheduleFocus
    }

    enum FocusSyncAction: Equatable {
        case none
        case clearFocus
        case reassertFocus
        case setNavigationPresented(Bool)
    }

    var isExpanded = false
    var focusProtectionUntil: TimeInterval? = nil

    func shouldShowExpandedBar(isFocused: Bool, query: String) -> Bool {
        isExpanded || isFocused || !query.isEmpty
    }

    func isFocusProtected(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let deadline = focusProtectionUntil else { return false }
        return now < deadline
    }

    @discardableResult
    mutating func beginExpand(
        isFocused: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ExpandAction {
        isExpanded = true
        focusProtectionUntil = now + Self.focusProtectionDuration
        return isFocused ? .none : .scheduleFocus
    }

    mutating func syncFromNavigation(
        presented: Bool,
        isFocused: Bool,
        query: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ExpandAction {
        if presented {
            return beginExpand(isFocused: isFocused, now: now)
        } else {
            focusProtectionUntil = nil
            if query.isEmpty {
                isExpanded = false
            }
            return .none
        }
    }

    mutating func syncFromFocus(
        wasFocused: Bool,
        focused: Bool,
        query: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> FocusSyncAction {
        if focused {
            if !isExpanded && query.isEmpty {
                return .clearFocus
            }
            isExpanded = true
            return .setNavigationPresented(true)
        }
        if isExpanded && isFocusProtected(at: now) {
            return .reassertFocus
        }
        return .none
    }

    mutating func syncMountedForNonEmptyQuery() {
        isExpanded = true
        focusProtectionUntil = nil
    }

    mutating func collapse() {
        isExpanded = false
        focusProtectionUntil = nil
    }
}

struct SongsView: View {
    struct DisplayedSongsCacheKey: Equatable {
        let tracksVersion: UInt64
        let sort: SongSort
        let trimmedQuery: String
        let searchField: SearchField
        let isCloudMode: Bool
    }

    private static let rowInsets = EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)
    private struct PreviewTarget: Identifiable {
        let extensionDescriptor: CloudSearchExtensionDescriptor
        let item: CloudSearchResult
        var id: String { item.id }
    }

    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(QueueStore.self) private var queues: QueueStore?
    @Environment(CloudExportPrompt.self) private var cloudExport: CloudExportPrompt?
    @Environment(\.appNavigation) private var navigation
    @Environment(\.extensionStore) private var extensionStore
    @Environment(\.downloadManager) private var downloadManager
    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("songSort") private var sort: SongSort = .title

    @State private var previewTarget: PreviewTarget?
    @State private var showExtensionManager = false
    @State private var extensionManagerTargetID: String?
    @State private var addFolderError: String?
    @State private var isSelecting = false
    @State private var selectedTrackIDs: Set<String> = []
    @State private var batchEditTarget: BatchTagEditTarget?
    @State private var macSearchState = MacToolbarSearchState()
    @State private var macSearchFocusGeneration = 0
    @State private var lastHandledSearchFocusTrigger = 0
    @State private var cachedSongsKey: DisplayedSongsCacheKey?
    @State private var cachedSongs: [Track] = []
    #if targetEnvironment(macCatalyst)
    @State private var macContainerWidth: CGFloat = 0
    @State private var macSearchFocusRequestID = 0
    @State private var macSearchIsFocused = false
    #else
    @FocusState private var isSearchFieldFocused: Bool
    #endif

    private var activeSearchExtensions: [CloudSearchExtensionDescriptor] {
        extensionStore.activeSearchExtensions
    }

    private var selectedCloudExtension: CloudSearchExtensionDescriptor? {
        guard case .cloud(let extID) = navigation.searchSource else { return nil }
        return activeSearchExtensions.first { $0.id == extID }
    }

    private var isCloudMode: Bool {
        selectedCloudExtension != nil
    }

    private var trimmedQuery: String {
        navigation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchingLocal: Bool {
        !isCloudMode && !trimmedQuery.isEmpty
    }

    #if targetEnvironment(macCatalyst)
    private var shouldShowMacExpandedBar: Bool {
        macSearchState.shouldShowExpandedBar(isFocused: macSearchIsFocused, query: navigation.searchQuery)
    }
    #endif

    private var displayedSongsKey: DisplayedSongsCacheKey {
        DisplayedSongsCacheKey(
            tracksVersion: library.tracksVersion,
            sort: sort,
            trimmedQuery: trimmedQuery,
            searchField: navigation.searchField,
            isCloudMode: isCloudMode
        )
    }

    static func sortTracks(_ tracks: [Track], by sort: SongSort) -> [Track] {
        func ascending(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
        switch sort {
        case .title: return tracks
        case .artist: return tracks.sorted { $0.artist == $1.artist ? ascending($0.title, $1.title) : ascending($0.artist, $1.artist) }
        case .album: return tracks.sorted { $0.album == $1.album ? ascending($0.title, $1.title) : ascending($0.album, $1.album) }
        case .dateAdded: return tracks.sorted { $0.dateAdded > $1.dateAdded }
        }
    }

    private func computeSongs(for key: DisplayedSongsCacheKey) -> [Track] {
        if key.isCloudMode { return [] }
        if !key.trimmedQuery.isEmpty {
            return library.search(key.trimmedQuery, field: key.searchField)
        }
        return Self.sortTracks(library.tracks, by: key.sort)
    }

    private var searchPrompt: String {
        if let ext = selectedCloudExtension {
            return L10n.tr("Search %@…", ext.name)
        }
        return L10n.tr("Songs, artists, albums, genres")
    }

    var body: some View {
        let cloudSearch = navigation.cloudSearch
        let searchExtensions = activeSearchExtensions
        let selectedExt = selectedCloudExtension
        let songsKey = displayedSongsKey
        let displayedSongs = (cachedSongsKey == songsKey) ? cachedSongs : computeSongs(for: songsKey)
        let searchTextBinding = Binding<String>(
            get: { navigation.searchQuery },
            set: { navigation.updateSearchQueryFromUser($0) }
        )

        VStack(spacing: 0) {
            #if !targetEnvironment(macCatalyst)
            iosSearchHeader(
                extensions: searchExtensions,
                selectedExtension: selectedExt,
                cloudSearch: cloudSearch,
                searchText: searchTextBinding
            )
            Divider()
            #else
            if !searchExtensions.isEmpty {
                searchControlsHeader(extensions: searchExtensions, selectedExtension: selectedExt, cloudSearch: cloudSearch)
                Divider()
            }
            #endif

            List {
                if let selectedExt {
                    cloudSearchListBody(ext: selectedExt, cloudSearch: cloudSearch)
                } else {
                    localListBody(songs: displayedSongs)
                }
            }
            .listStyle(.plain)
            .preventSplitViewLeadingSwipeGap()
            .hiddenScrollBackgroundIfThemed(themeManager)
            #if !targetEnvironment(macCatalyst)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .refreshable {
                if let selectedExt {
                    if !trimmedQuery.isEmpty {
                        cloudSearch.submitSearch(query: trimmedQuery, descriptor: selectedExt, extensionStore: extensionStore)
                        await cloudSearch.waitForCurrentTask()
                    }
                } else {
                    await library.rescan()
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            macContainerWidth = newWidth
        }
        #endif
        .navigationTitle(L10n.tr("Songs"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: navigation.searchFocusTrigger) { _, trigger in
            handleSearchFocusTrigger(trigger)
        }
        .onChange(of: navigation.isSearchPresented) { _, presented in
            syncFocusFromNavigation(presented: presented)
        }
        #if !targetEnvironment(macCatalyst)
        .onChange(of: isSearchFieldFocused) { oldFocused, focused in
            syncNavigationFromFocus(wasFocused: oldFocused, focused: focused)
        }
        #endif
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: sort)
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: trimmedQuery)
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: navigation.searchSource)
        .toolbar {
            #if targetEnvironment(macCatalyst)
            if shouldShowMacExpandedBar {
                let showsTrailingActions = !isCloudMode && !library.tracks.isEmpty
                let capsuleWidth = MacToolbarSearchState.expandedCapsuleWidth(
                    forContainerWidth: macContainerWidth,
                    showsTrailingActions: showsTrailingActions
                )
                ToolbarItem(placement: .topBarTrailing) {
                    MacCatalystToolbarSearchField(
                        searchPrompt: searchPrompt,
                        text: searchTextBinding,
                        isQueryEmpty: navigation.searchQuery.isEmpty,
                        capsuleWidth: capsuleWidth,
                        accentColor: themeManager.accentColor,
                        colorScheme: colorScheme,
                        reduceMotion: reduceMotion,
                        animateOnMount: macSearchState.isFocusProtected(),
                        focusRequestID: macSearchFocusRequestID,
                        onFocusChange: { focused in
                            let previous = macSearchIsFocused
                            macSearchIsFocused = focused
                            syncNavigationFromFocus(wasFocused: previous, focused: focused)
                        },
                        onSubmit: {
                            if let selectedExt {
                                cloudSearch.submitSearch(
                                    query: trimmedQuery,
                                    descriptor: selectedExt,
                                    extensionStore: extensionStore
                                )
                            }
                        },
                        onCollapse: {
                            collapseMacSearch()
                        }
                    )
                    .frame(
                        maxWidth: capsuleWidth,
                        minHeight: ToolbarSearchCapsuleView.fixedHeight,
                        maxHeight: ToolbarSearchCapsuleView.fixedHeight
                    )
                    .fixedSize()
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("Search"), systemImage: "magnifyingglass") {
                        DispatchQueue.main.async {
                            navigation.openSearchFocus()
                        }
                    }
                    .help(L10n.tr("Search"))
                }
            }
            #endif

            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isCloudMode && !displayedSongs.isEmpty {
                    let selectableIDs = displayedSongs.filter { !$0.isEphemeral }.map(\.id)
                    let allSelected = !selectableIDs.isEmpty && selectableIDs.allSatisfy { selectedTrackIDs.contains($0) }
                    if isSelecting {
                        Button(allSelected ? L10n.tr("Deselect All") : L10n.tr("Select All")) {
                            if allSelected {
                                selectedTrackIDs.removeAll()
                            } else {
                                selectedTrackIDs = Set(selectableIDs)
                            }
                        }
                        Button(L10n.tr("Done")) {
                            isSelecting = false
                            selectedTrackIDs.removeAll()
                        }
                        .fontWeight(.semibold)
                    } else {
                        Button(L10n.tr("Select")) {
                            selectedTrackIDs.removeAll()
                            isSelecting = true
                        }
                        Menu {
                            Picker(L10n.tr("Sort By"), selection: $sort) {
                                ForEach(SongSort.allCases) { Text($0.localizedTitle).tag($0) }
                            }
                        } label: {
                            ToolbarMenuIcon(title: L10n.tr("Sort"), systemImage: "arrow.up.arrow.down")
                        }
                        .tint(themeManager.toolbarForegroundColor)
                        .help(L10n.tr("Sort"))
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting && !isCloudMode {
                let selectableIDs = displayedSongs.filter { !$0.isEphemeral }.map(\.id)
                BatchSelectionBottomBar(
                    selectedCount: selectedTrackIDs.count,
                    totalCount: selectableIDs.count,
                    onToggleSelectAll: {
                        let allSelected = !selectableIDs.isEmpty && selectableIDs.allSatisfy { selectedTrackIDs.contains($0) }
                        if allSelected {
                            selectedTrackIDs.removeAll()
                        } else {
                            selectedTrackIDs = Set(selectableIDs)
                        }
                    },
                    onEditTags: {
                        let ordered = selectableIDs.filter { selectedTrackIDs.contains($0) }
                        if !ordered.isEmpty {
                            batchEditTarget = BatchTagEditTarget(trackIDs: ordered)
                        }
                    },
                    onDone: {
                        isSelecting = false
                        selectedTrackIDs.removeAll()
                    }
                )
            }
        }
        .onChange(of: isCloudMode) { _, cloud in
            if cloud {
                isSelecting = false
                selectedTrackIDs.removeAll()
            }
        }
        .sheet(item: $batchEditTarget) { target in
            BatchTagEditSheet(trackIDs: target.trackIDs, library: library) {
                isSelecting = false
                selectedTrackIDs.removeAll()
            }
            .environment(library)
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
        }
        .onAppear {
            if cachedSongsKey != songsKey {
                cachedSongs = displayedSongs
                cachedSongsKey = songsKey
            }
            cloudSearch.reconcileActiveExtensions(searchExtensions, navigation: navigation)
            lastHandledSearchFocusTrigger = navigation.searchFocusTrigger
            if navigation.isSearchPresented {
                #if targetEnvironment(macCatalyst)
                expandMacSearch()
                #else
                syncFocusFromNavigation(presented: true)
                #endif
            } else {
                #if targetEnvironment(macCatalyst)
                if !navigation.searchQuery.isEmpty {
                    macSearchState.syncMountedForNonEmptyQuery()
                } else if macSearchState.isExpanded {
                    macSearchFocusGeneration += 1
                    macSearchState.collapse()
                }
                #endif
            }
        }
        #if targetEnvironment(macCatalyst)
        .onDisappear {
            macSearchFocusGeneration += 1
            macSearchIsFocused = false
            if !navigation.isSearchPresented && navigation.searchQuery.isEmpty {
                macSearchState.collapse()
            }
        }
        #endif
        .onChange(of: searchExtensions) { _, updated in
            cloudSearch.reconcileActiveExtensions(updated, navigation: navigation)
        }
        .onChange(of: songsKey) { _, newKey in
            guard cachedSongsKey != newKey else { return }
            cachedSongs = (newKey == songsKey) ? displayedSongs : computeSongs(for: newKey)
            cachedSongsKey = newKey
        }
        .sheet(item: $previewTarget) { target in
            CloudCollectionPreviewSheet(
                extensionDescriptor: target.extensionDescriptor,
                item: target.item,
                library: library,
                player: player,
                extensionStore: extensionStore,
                downloadManager: downloadManager
            )
            .environment(library)
            .environment(player)
            .environment(\.extensionStore, extensionStore)
            .environment(\.downloadManager, downloadManager)
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
        }
        .sheet(isPresented: $showExtensionManager) {
            NavigationStack {
                if let extID = extensionManagerTargetID, extensionStore.extension(forID: extID) != nil {
                    ExtensionDetailView(extensionID: extID, extensionStore: extensionStore)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button(L10n.tr("Done")) { showExtensionManager = false }
                            }
                        }
                } else {
                    ExtensionsView(extensionStore: extensionStore, showDoneButton: true)
                }
            }
            .environment(\.extensionStore, extensionStore)
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
        }
        .alert(
            L10n.tr("Couldn’t Add Cloud Folder"),
            isPresented: Binding(get: { addFolderError != nil }, set: { if !$0 { addFolderError = nil } })
        ) {
            Button(L10n.tr("OK"), role: .cancel) {}
        } message: {
            Text(addFolderError ?? "")
        }
    }

    private func handleSearchFocusTrigger(_ trigger: Int) {
        guard trigger != lastHandledSearchFocusTrigger else { return }
        lastHandledSearchFocusTrigger = trigger
        #if targetEnvironment(macCatalyst)
        expandMacSearch()
        #else
        syncFocusFromNavigation(presented: true)
        #endif
    }

    private func syncFocusFromNavigation(presented: Bool) {
        #if targetEnvironment(macCatalyst)
        if presented {
            if !(macSearchState.isExpanded && macSearchState.isFocusProtected()) {
                expandMacSearch()
            }
        } else {
            macSearchFocusGeneration += 1
            macSearchIsFocused = false
            withAnimation(macSearchCollapseAnimation) {
                _ = macSearchState.syncFromNavigation(
                    presented: false,
                    isFocused: false,
                    query: navigation.searchQuery
                )
            }
        }
        #else
        if isSearchFieldFocused != presented {
            isSearchFieldFocused = presented
        }
        #endif
    }

    private func syncNavigationFromFocus(wasFocused: Bool, focused: Bool) {
        #if targetEnvironment(macCatalyst)
        let action = macSearchState.syncFromFocus(
            wasFocused: wasFocused,
            focused: focused,
            query: navigation.searchQuery
        )
        switch action {
        case .none:
            break
        case .clearFocus:
            macSearchFocusGeneration += 1
            macSearchIsFocused = false
        case .reassertFocus:
            scheduleMacSearchFocus()
        case .setNavigationPresented(let desiredPresented):
            if !desiredPresented {
                macSearchFocusGeneration += 1
            }
            if navigation.isSearchPresented != desiredPresented {
                navigation.isSearchPresented = desiredPresented
            }
        }
        #else
        if navigation.isSearchPresented != focused {
            navigation.isSearchPresented = focused
        }
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private var macSearchExpandAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.24, dampingFraction: 0.88)
    }

    private var macSearchCollapseAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.14) : .easeOut(duration: 0.18)
    }

    private func expandMacSearch() {
        let wasExpanded = macSearchState.isExpanded
        let action: MacToolbarSearchState.ExpandAction
        if wasExpanded {
            action = macSearchState.beginExpand(isFocused: macSearchIsFocused)
        } else {
            action = withAnimation(macSearchExpandAnimation) {
                macSearchState.beginExpand(isFocused: macSearchIsFocused)
            }
        }
        if !navigation.isSearchPresented {
            navigation.isSearchPresented = true
        }
        if action == .scheduleFocus {
            scheduleMacSearchFocus()
        }
    }

    private func scheduleMacSearchFocus() {
        macSearchFocusGeneration += 1
        macSearchFocusRequestID += 1
    }

    private func collapseMacSearch() {
        macSearchFocusGeneration += 1
        macSearchIsFocused = false
        navigation.updateSearchQueryFromUser("")
        navigation.isSearchPresented = false
        withAnimation(macSearchCollapseAnimation) {
            macSearchState.collapse()
        }
    }

    // MARK: - macOS Toolbar Search Field

    private final class ToolbarSearchTextField: UITextField {
        var onEscape: (() -> Void)?

        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(handleEscapeCommand)
            )
            escape.wantsPriorityOverSystemBehavior = true
            return (super.keyCommands ?? []) + [escape]
        }

        @objc private func handleEscapeCommand() {
            onEscape?()
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            if presses.contains(where: { $0.key?.keyCode == .keyboardEscape }) {
                onEscape?()
                return
            }
            super.pressesBegan(presses, with: event)
        }
    }

    private final class ToolbarSearchCapsuleView: UIView {
        static let fixedHeight: CGFloat = 28

        let textField = ToolbarSearchTextField()
        let clearButton = UIButton(type: .custom)

        private let contentStack = UIStackView()
        private let iconView = UIImageView()
        private let clearBadgeView = UIView()
        private let clearIconView = UIImageView()

        private var targetWidth: CGFloat
        private(set) var displayedWidth: CGFloat
        private var reduceMotion: Bool
        private var animateOnMount: Bool
        private var hasAnimatedIn = false
        private var openDisplayLink: CADisplayLink?
        private var openAnimationStartTime: CFTimeInterval = 0
        private var openAnimationStartWidth: CGFloat = 0
        private var lastHandledFocusRequestID = 0
        private var pendingFocusRequest = false

        private weak var constrainedHostView: UIView?
        private var hostExactWidthConstraint: NSLayoutConstraint?
        private var hostMaxWidthConstraint: NSLayoutConstraint?

        var onCollapse: (() -> Void)?

        private var shouldAnimateWidthOnOpen: Bool {
            animateOnMount && !reduceMotion && UIView.areAnimationsEnabled
        }

        init(initialWidth: CGFloat, animateOnMount: Bool, reduceMotion: Bool) {
            let clamped = Self.clampWidth(initialWidth)
            self.targetWidth = clamped
            self.animateOnMount = animateOnMount
            self.reduceMotion = reduceMotion
            if animateOnMount && !reduceMotion && UIView.areAnimationsEnabled {
                let start = MacToolbarSearchTransition.startWidth(forTargetWidth: clamped)
                self.displayedWidth = start
                self.openAnimationStartWidth = start
            } else {
                self.displayedWidth = clamped
                self.openAnimationStartWidth = clamped
            }
            super.init(frame: CGRect(x: 0, y: 0, width: self.displayedWidth, height: Self.fixedHeight))
            configureHierarchy()
            prepareInitialAnimationStateIfNeeded()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        private static func clampWidth(_ width: CGFloat) -> CGFloat {
            guard width.isFinite, width > 0 else {
                return MacToolbarSearchState.maxExpandedCapsuleWidth
            }
            return min(
                MacToolbarSearchState.maxExpandedCapsuleWidth,
                max(MacToolbarSearchState.minExpandedCapsuleWidth, width)
            )
        }

        private func configureHierarchy() {
            clipsToBounds = true
            backgroundColor = .clear
            setContentHuggingPriority(.required, for: .horizontal)
            setContentCompressionResistancePriority(.required, for: .horizontal)
            setContentHuggingPriority(.required, for: .vertical)
            setContentCompressionResistancePriority(.required, for: .vertical)

            let iconConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            iconView.image = UIImage(systemName: "magnifyingglass", withConfiguration: iconConfig)
            iconView.contentMode = .scaleAspectFit
            iconView.setContentHuggingPriority(.required, for: .horizontal)
            iconView.setContentCompressionResistancePriority(.required, for: .horizontal)

            textField.borderStyle = .none
            textField.backgroundColor = .clear
            textField.font = .systemFont(ofSize: 14)
            textField.clearButtonMode = .never
            textField.returnKeyType = .search
            textField.autocorrectionType = .no
            textField.autocapitalizationType = .none
            textField.spellCheckingType = .no
            textField.setContentHuggingPriority(.defaultLow, for: .horizontal)
            textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            textField.onEscape = { [weak self] in
                self?.triggerCollapse()
            }

            clearButton.translatesAutoresizingMaskIntoConstraints = false
            clearButton.accessibilityIdentifier = "mac-toolbar-search-close"
            clearButton.setContentHuggingPriority(.required, for: .horizontal)
            clearButton.setContentCompressionResistancePriority(.required, for: .horizontal)
            clearButton.addTarget(self, action: #selector(handleClearButtonTap), for: .touchUpInside)

            clearBadgeView.translatesAutoresizingMaskIntoConstraints = false
            clearBadgeView.isUserInteractionEnabled = false
            clearBadgeView.layer.cornerRadius = 8
            clearBadgeView.clipsToBounds = true
            clearButton.addSubview(clearBadgeView)

            let xmarkConfig = UIImage.SymbolConfiguration(pointSize: 7, weight: .bold)
            clearIconView.translatesAutoresizingMaskIntoConstraints = false
            clearIconView.isUserInteractionEnabled = false
            clearIconView.image = UIImage(systemName: "xmark", withConfiguration: xmarkConfig)
            clearIconView.contentMode = .scaleAspectFit
            clearBadgeView.addSubview(clearIconView)

            NSLayoutConstraint.activate([
                clearButton.widthAnchor.constraint(equalToConstant: 24),
                clearButton.heightAnchor.constraint(equalToConstant: 24),
                clearBadgeView.widthAnchor.constraint(equalToConstant: 16),
                clearBadgeView.heightAnchor.constraint(equalToConstant: 16),
                clearBadgeView.centerXAnchor.constraint(equalTo: clearButton.centerXAnchor),
                clearBadgeView.centerYAnchor.constraint(equalTo: clearButton.centerYAnchor),
                clearIconView.centerXAnchor.constraint(equalTo: clearBadgeView.centerXAnchor),
                clearIconView.centerYAnchor.constraint(equalTo: clearBadgeView.centerYAnchor)
            ])

            contentStack.axis = .horizontal
            contentStack.alignment = .center
            contentStack.distribution = .fill
            contentStack.spacing = 6
            contentStack.translatesAutoresizingMaskIntoConstraints = false
            contentStack.addArrangedSubview(iconView)
            contentStack.addArrangedSubview(textField)
            contentStack.addArrangedSubview(clearButton)
            addSubview(contentStack)

            let trailingConstraint = contentStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
            trailingConstraint.priority = UILayoutPriority(999)
            NSLayoutConstraint.activate([
                contentStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                trailingConstraint,
                contentStack.topAnchor.constraint(equalTo: topAnchor),
                contentStack.bottomAnchor.constraint(equalTo: bottomAnchor),
                contentStack.heightAnchor.constraint(equalToConstant: Self.fixedHeight)
            ])
        }

        private func prepareInitialAnimationStateIfNeeded() {
            guard animateOnMount && UIView.areAnimationsEnabled else { return }
            if reduceMotion {
                contentStack.alpha = 0
            } else {
                iconView.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
                textField.alpha = 0
                textField.transform = CGAffineTransform(translationX: 10, y: 0)
                clearButton.alpha = 0
                clearButton.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
            }
        }

        override var intrinsicContentSize: CGSize {
            CGSize(width: displayedWidth, height: Self.fixedHeight)
        }

        override func sizeThatFits(_ size: CGSize) -> CGSize {
            CGSize(width: displayedWidth, height: Self.fixedHeight)
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            syncHostWidthConstraints()
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil {
                stopOpenAnimation(snapToFinal: false)
                clearHostWidthConstraints()
            }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                stopOpenAnimation(snapToFinal: false)
                clearHostWidthConstraints()
                return
            }
            syncHostWidthConstraints()
            DispatchQueue.main.async { [weak self] in
                self?.syncHostWidthConstraints()
            }
            if !hasAnimatedIn {
                hasAnimatedIn = true
                if !animateOnMount || !UIView.areAnimationsEnabled {
                    finishOpenAnimation()
                } else if reduceMotion {
                    displayedWidth = targetWidth
                    invalidateIntrinsicContentSize()
                    syncHostWidthConstraints()
                    contentStack.alpha = 0
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.window != nil else { return }
                        UIView.animate(
                            withDuration: 0.15,
                            delay: 0,
                            options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
                        ) {
                            self.contentStack.alpha = 1
                        }
                    }
                } else {
                    openAnimationStartWidth = MacToolbarSearchTransition.startWidth(forTargetWidth: targetWidth)
                    displayedWidth = openAnimationStartWidth
                    invalidateIntrinsicContentSize()
                    syncHostWidthConstraints()
                    DispatchQueue.main.async { [weak self] in
                        self?.startOpenAnimation()
                    }
                }
            }
            if pendingFocusRequest {
                attemptFocus(forRequestID: lastHandledFocusRequestID)
            }
        }

        private func startOpenAnimation() {
            guard window != nil else { return }
            stopOpenAnimation(snapToFinal: false)
            openAnimationStartTime = CACurrentMediaTime()
            let link = CADisplayLink(target: self, selector: #selector(handleOpenAnimationTick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            openDisplayLink = link
        }

        @objc private func handleOpenAnimationTick(_ link: CADisplayLink) {
            guard window != nil else {
                stopOpenAnimation(snapToFinal: false)
                return
            }
            let elapsed = max(0, link.timestamp - openAnimationStartTime)
            let progress = min(1.0, elapsed / MacToolbarSearchTransition.duration)
            let eased = CGFloat(MacToolbarSearchTransition.easedProgress(progress))
            let nextWidth = MacToolbarSearchTransition.interpolatedWidth(
                progress: progress,
                startWidth: openAnimationStartWidth,
                targetWidth: targetWidth
            )

            displayedWidth = nextWidth
            invalidateIntrinsicContentSize()
            syncHostWidthConstraints()
            constrainedHostView?.superview?.setNeedsLayout()

            let iconScale = 0.92 + 0.08 * eased
            iconView.transform = CGAffineTransform(scaleX: iconScale, y: iconScale)

            let fieldAlpha = MacToolbarSearchTransition.textFieldAlpha(progress: progress)
            textField.alpha = fieldAlpha
            textField.transform = CGAffineTransform(translationX: 10 * (1 - eased), y: 0)

            let closeAlpha = MacToolbarSearchTransition.clearButtonAlpha(progress: progress)
            clearButton.alpha = closeAlpha
            let closeScale = 0.78 + 0.22 * closeAlpha
            clearButton.transform = CGAffineTransform(scaleX: closeScale, y: closeScale)

            if progress >= 1.0 {
                finishOpenAnimation()
            }
        }

        private func finishOpenAnimation() {
            stopOpenAnimation(snapToFinal: true)
        }

        func stopOpenAnimation(snapToFinal: Bool) {
            openDisplayLink?.invalidate()
            openDisplayLink = nil
            if snapToFinal {
                displayedWidth = targetWidth
                contentStack.alpha = 1
                iconView.transform = .identity
                textField.alpha = 1
                textField.transform = .identity
                clearButton.alpha = 1
                clearButton.transform = .identity
                invalidateIntrinsicContentSize()
                syncHostWidthConstraints()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            syncHostWidthConstraints()
        }

        func updateAppearance(
            searchPrompt: String,
            text: String,
            isQueryEmpty: Bool,
            capsuleWidth: CGFloat,
            accentColor: Color,
            colorScheme: ColorScheme,
            reduceMotion: Bool
        ) {
            self.reduceMotion = reduceMotion
            if textField.placeholder != searchPrompt {
                textField.placeholder = searchPrompt
            }
            if textField.markedTextRange == nil && textField.text != text {
                textField.text = text
            }
            iconView.tintColor = UIColor(accentColor)
            clearBadgeView.backgroundColor = UIColor.secondaryLabel.withAlphaComponent(isQueryEmpty ? 0.25 : 0.85)
            clearIconView.tintColor = colorScheme == .dark
                ? UIColor.black.withAlphaComponent(isQueryEmpty ? 0.75 : 0.85)
                : .white
            clearButton.accessibilityLabel = isQueryEmpty ? L10n.tr("Close Search") : L10n.tr("Clear Filter")
            updateTargetWidth(capsuleWidth)
        }

        func updateTargetWidth(_ width: CGFloat) {
            let clamped = Self.clampWidth(width)
            let widthChanged = clamped != targetWidth
            targetWidth = clamped
            if openDisplayLink == nil {
                let desiredDisplayWidth = (!hasAnimatedIn && shouldAnimateWidthOnOpen)
                    ? MacToolbarSearchTransition.startWidth(forTargetWidth: clamped)
                    : clamped
                if desiredDisplayWidth != displayedWidth || widthChanged {
                    displayedWidth = desiredDisplayWidth
                    invalidateIntrinsicContentSize()
                }
            }
            syncHostWidthConstraints()
        }

        func handleFocusRequest(id: Int) {
            guard id > 0, id != lastHandledFocusRequestID else { return }
            lastHandledFocusRequestID = id
            pendingFocusRequest = true
            attemptFocus(forRequestID: id)
        }

        func clearPendingFocus() {
            pendingFocusRequest = false
        }

        private func attemptFocus(forRequestID requestID: Int) {
            if window != nil && !textField.isFirstResponder {
                _ = textField.becomeFirstResponder()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.lastHandledFocusRequestID == requestID,
                      self.window != nil,
                      !self.textField.isFirstResponder else {
                    return
                }
                _ = self.textField.becomeFirstResponder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(110)) { [weak self] in
                guard let self,
                      self.lastHandledFocusRequestID == requestID,
                      self.window != nil,
                      !self.textField.isFirstResponder else {
                    return
                }
                _ = self.textField.becomeFirstResponder()
            }
        }

        @objc private func handleClearButtonTap() {
            triggerCollapse()
        }

        private func triggerCollapse() {
            stopOpenAnimation(snapToFinal: false)
            pendingFocusRequest = false
            onCollapse?()
            _ = textField.resignFirstResponder()
        }

        func clearHostWidthConstraints() {
            hostExactWidthConstraint?.isActive = false
            hostMaxWidthConstraint?.isActive = false
            hostExactWidthConstraint = nil
            hostMaxWidthConstraint = nil
            constrainedHostView = nil
        }

        private func syncHostWidthConstraints() {
            guard window != nil else {
                clearHostWidthConstraints()
                return
            }
            guard let hostView = findEnclosingBarButtonCustomView() else { return }

            let appliedWidth = min(targetWidth, displayedWidth)
            let desiredMaxPriority: UILayoutPriority = hostView.translatesAutoresizingMaskIntoConstraints
                ? UILayoutPriority(999)
                : .required

            if constrainedHostView === hostView,
               let exact = hostExactWidthConstraint,
               let max = hostMaxWidthConstraint,
               exact.isActive,
               max.isActive,
               exact.constant == appliedWidth,
               max.constant == appliedWidth,
               max.priority == desiredMaxPriority,
               hostView.contentHuggingPriority(for: .horizontal) == .required,
               hostView.contentCompressionResistancePriority(for: .horizontal) == .required {
                return
            }

            if constrainedHostView !== hostView {
                clearHostWidthConstraints()
            }

            hostView.setContentHuggingPriority(.required, for: .horizontal)
            hostView.setContentCompressionResistancePriority(.required, for: .horizontal)
            hostView.clipsToBounds = true

            if let exact = hostExactWidthConstraint,
               let max = hostMaxWidthConstraint,
               constrainedHostView === hostView {
                exact.constant = appliedWidth
                max.constant = appliedWidth
                max.priority = desiredMaxPriority
                exact.isActive = true
                max.isActive = true
            } else {
                let maxConstraint = hostView.widthAnchor.constraint(lessThanOrEqualToConstant: appliedWidth)
                maxConstraint.priority = desiredMaxPriority
                let exactConstraint = hostView.widthAnchor.constraint(equalToConstant: appliedWidth)
                exactConstraint.priority = UILayoutPriority(999)
                NSLayoutConstraint.activate([maxConstraint, exactConstraint])
                constrainedHostView = hostView
                hostExactWidthConstraint = exactConstraint
                hostMaxWidthConstraint = maxConstraint
            }
            hostView.invalidateIntrinsicContentSize()
        }

        private func findEnclosingBarButtonCustomView() -> UIView? {
            let candidateWindows: [UIWindow]
            if let sceneWindows = window?.windowScene?.windows, !sceneWindows.isEmpty {
                candidateWindows = sceneWindows
            } else if let window {
                candidateWindows = [window]
            } else {
                return nil
            }

            for candidateWindow in candidateWindows {
                if let match = findCustomView(in: candidateWindow.rootViewController) {
                    return match
                }
            }
            return nil
        }

        private func findCustomView(in controller: UIViewController?) -> UIView? {
            guard let controller else { return nil }

            let items = controller.navigationItem.trailingItemGroups.flatMap(\.barButtonItems)
                + (controller.navigationItem.rightBarButtonItems ?? [])
            for item in items {
                if let customView = item.customView, self.isDescendant(of: customView) {
                    return customView
                }
            }

            if let navController = controller as? UINavigationController {
                if let match = findCustomView(in: navController.topViewController) {
                    return match
                }
                if navController.visibleViewController !== navController.topViewController,
                   let match = findCustomView(in: navController.visibleViewController) {
                    return match
                }
            }

            for child in controller.children {
                if let match = findCustomView(in: child) {
                    return match
                }
            }

            if let presented = controller.presentedViewController,
               let match = findCustomView(in: presented) {
                return match
            }

            return nil
        }
    }

    private struct MacCatalystToolbarSearchField: UIViewRepresentable {
        let searchPrompt: String
        let text: Binding<String>
        let isQueryEmpty: Bool
        let capsuleWidth: CGFloat
        let accentColor: Color
        let colorScheme: ColorScheme
        let reduceMotion: Bool
        let animateOnMount: Bool
        let focusRequestID: Int
        let onFocusChange: (Bool) -> Void
        let onSubmit: () -> Void
        let onCollapse: () -> Void

        final class Coordinator: NSObject, UITextFieldDelegate {
            var parent: MacCatalystToolbarSearchField
            weak var capsuleView: ToolbarSearchCapsuleView?

            init(parent: MacCatalystToolbarSearchField) {
                self.parent = parent
            }

            @objc func textDidChange(_ sender: UITextField) {
                let updated = sender.text ?? ""
                if parent.text.wrappedValue != updated {
                    parent.text.wrappedValue = updated
                }
            }

            func textFieldDidBeginEditing(_ textField: UITextField) {
                capsuleView?.clearPendingFocus()
                parent.onFocusChange(true)
            }

            func textFieldDidEndEditing(_ textField: UITextField) {
                parent.onFocusChange(false)
            }

            func textFieldShouldReturn(_ textField: UITextField) -> Bool {
                parent.onSubmit()
                return true
            }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(parent: self)
        }

        func makeUIView(context: Context) -> ToolbarSearchCapsuleView {
            let view = ToolbarSearchCapsuleView(
                initialWidth: capsuleWidth,
                animateOnMount: animateOnMount,
                reduceMotion: reduceMotion
            )
            context.coordinator.capsuleView = view
            view.textField.delegate = context.coordinator
            view.textField.addTarget(
                context.coordinator,
                action: #selector(Coordinator.textDidChange(_:)),
                for: .editingChanged
            )
            view.onCollapse = {
                context.coordinator.parent.onCollapse()
            }
            view.updateAppearance(
                searchPrompt: searchPrompt,
                text: text.wrappedValue,
                isQueryEmpty: isQueryEmpty,
                capsuleWidth: capsuleWidth,
                accentColor: accentColor,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion
            )
            view.handleFocusRequest(id: focusRequestID)
            return view
        }

        func updateUIView(_ uiView: ToolbarSearchCapsuleView, context: Context) {
            context.coordinator.parent = self
            context.coordinator.capsuleView = uiView
            uiView.onCollapse = {
                context.coordinator.parent.onCollapse()
            }
            uiView.updateAppearance(
                searchPrompt: searchPrompt,
                text: text.wrappedValue,
                isQueryEmpty: isQueryEmpty,
                capsuleWidth: capsuleWidth,
                accentColor: accentColor,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion
            )
            uiView.handleFocusRequest(id: focusRequestID)
        }

        static func dismantleUIView(_ uiView: ToolbarSearchCapsuleView, coordinator: Coordinator) {
            uiView.stopOpenAnimation(snapToFinal: false)
            uiView.clearHostWidthConstraints()
        }

        func sizeThatFits(
            _ proposal: ProposedViewSize,
            uiView: ToolbarSearchCapsuleView,
            context: Context
        ) -> CGSize? {
            let maxAllowed = min(
                MacToolbarSearchState.maxExpandedCapsuleWidth,
                max(MacToolbarSearchState.minExpandedCapsuleWidth, capsuleWidth)
            )
            let width = min(maxAllowed, max(MacToolbarSearchTransition.collapsedStartWidth, uiView.displayedWidth))
            return CGSize(width: width, height: ToolbarSearchCapsuleView.fixedHeight)
        }
    }
    #endif

    // MARK: - Search Source Switcher & Kind Pills

    #if !targetEnvironment(macCatalyst)
    @ViewBuilder
    private func iosSearchHeader(
        extensions: [CloudSearchExtensionDescriptor],
        selectedExtension: CloudSearchExtensionDescriptor?,
        cloudSearch: CloudSearchController,
        searchText: Binding<String>
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    TextField(searchPrompt, text: searchText)
                        .focused($isSearchFieldFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .submitLabel(.search)
                        .accessibilityIdentifier("ios-songs-search-field")
                        .onSubmit {
                            if let selectedExtension {
                                cloudSearch.submitSearch(
                                    query: trimmedQuery,
                                    descriptor: selectedExtension,
                                    extensionStore: extensionStore
                                )
                            }
                        }

                    if !navigation.searchQuery.isEmpty {
                        Button {
                            navigation.updateSearchQueryFromUser("")
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(L10n.tr("Clear Filter"))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemFill), in: Capsule())

                if isSearchFieldFocused {
                    Button {
                        navigation.updateSearchQueryFromUser("")
                        isSearchFieldFocused = false
                        navigation.isSearchPresented = false
                    } label: {
                        Text(L10n.tr("Cancel"))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(themeManager.accentColor)
                    .layoutPriority(1)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }

            if !extensions.isEmpty {
                sourceChipsRow(
                    extensions: extensions,
                    selectedExtension: selectedExtension,
                    cloudSearch: cloudSearch
                )
            }

            if let selectedExtension {
                kindFilterRow(
                    selectedExtension: selectedExtension,
                    cloudSearch: cloudSearch
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: isSearchFieldFocused)
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: navigation.searchSource)
    }
    #endif

    #if targetEnvironment(macCatalyst)
    @ViewBuilder
    private func searchControlsHeader(
        extensions: [CloudSearchExtensionDescriptor],
        selectedExtension: CloudSearchExtensionDescriptor?,
        cloudSearch: CloudSearchController
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sourceChipsRow(
                extensions: extensions,
                selectedExtension: selectedExtension,
                cloudSearch: cloudSearch
            )

            if let selectedExtension {
                kindFilterRow(
                    selectedExtension: selectedExtension,
                    cloudSearch: cloudSearch
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }
    #endif

    @ViewBuilder
    private func sourceChipsRow(
        extensions: [CloudSearchExtensionDescriptor],
        selectedExtension: CloudSearchExtensionDescriptor?,
        cloudSearch: CloudSearchController
    ) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    sourceChip(
                        title: L10n.tr("Local"),
                        isSelected: navigation.searchSource == .local
                    ) {
                        cloudSearch.switchSource(
                            to: .local,
                            currentQuery: trimmedQuery,
                            activeExtensions: extensions,
                            navigation: navigation,
                            extensionStore: extensionStore
                        )
                    }

                    ForEach(extensions) { ext in
                        let source = SongsSearchSource.cloud(extensionID: ext.id)
                        sourceChip(
                            title: ext.badgeLabel,
                            isSelected: navigation.searchSource == source
                        ) {
                            cloudSearch.switchSource(
                                to: source,
                                currentQuery: trimmedQuery,
                                activeExtensions: extensions,
                                navigation: navigation,
                                extensionStore: extensionStore
                            )
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if let selectedExtension {
                Button {
                    cloudSearch.submitSearch(
                        query: trimmedQuery,
                        descriptor: selectedExtension,
                        extensionStore: extensionStore
                    )
                } label: {
                    if cloudSearch.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 8)
                    } else {
                        Text(L10n.tr("Search"))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(themeManager.accentColor)
                .foregroundStyle(themeManager.prominentAccentForegroundColor)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .disabled(trimmedQuery.isEmpty || cloudSearch.isLoading)
            }
        }
    }

    @ViewBuilder
    private func kindFilterRow(
        selectedExtension: CloudSearchExtensionDescriptor,
        cloudSearch: CloudSearchController
    ) -> some View {
        let kindOptions = cloudSearch.kindOptions(for: selectedExtension)
        if !kindOptions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(kindOptions) { kind in
                        let isSelected = cloudSearch.selectedKind == kind
                        Button {
                            cloudSearch.selectKind(
                                kind,
                                currentQuery: trimmedQuery,
                                descriptor: selectedExtension,
                                extensionStore: extensionStore
                            )
                        } label: {
                            Text(kind.localizedTitle)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    isSelected ? themeManager.accentColor.opacity(0.18) : Color(.secondarySystemFill),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? themeManager.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func sourceChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    isSelected ? themeManager.accentColor : Color(.secondarySystemFill),
                    in: Capsule()
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Local Library Body

    @ViewBuilder
    private func localListBody(songs: [Track]) -> some View {
        if isSearchingLocal && navigation.searchField != .keyword {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .foregroundStyle(themeManager.accentColor)
                Text("\(navigation.searchField.localizedTitle): \(trimmedQuery)")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Button {
                    navigation.clearSearchFieldTag()
                } label: {
                    Text(L10n.tr("Clear Filter"))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .layoutPriority(1)
            }
            .listRowSeparator(.hidden)
            .listRowBackground(TrackRowSurface.transparentRowBackground)
            .listRowInsets(Self.rowInsets)
        }
        if library.tracks.isEmpty {
            ContentUnavailableView(
                L10n.tr("No Songs Yet"),
                systemImage: "music.note",
                description: Text(L10n.tr("Add a folder in the Folders tab to build your library."))
            )
            .listRowBackground(TrackRowSurface.transparentRowBackground)
        } else if songs.isEmpty {
            ContentUnavailableView.search(text: trimmedQuery)
                .listRowBackground(TrackRowSurface.transparentRowBackground)
        } else {
            if !isSearchingLocal {
                PlayShuffleButtons(ids: songs.map(\.id), queueName: "Songs")
                    .listRowInsets(Self.rowInsets)
            }
            TrackRows(
                tracks: songs,
                queueName: isSearchingLocal ? nil : "Songs",
                subtitle: { sort == .album || isSearchingLocal ? "\(L10n.displayArtist($0.artist)) — \(L10n.displayAlbum($0.album))" : L10n.displayArtist($0.artist) },
                onTap: isSearchingLocal ? { index, _ in
                    let queueName = SearchField.queueName(field: navigation.searchField, query: trimmedQuery)
                    player.playInNewQueue(songs.map(\.id), startAt: index, name: queueName)
                } : nil,
                isSelecting: isSelecting,
                selectedIDs: $selectedTrackIDs
            )
            .listRowInsets(Self.rowInsets)
        }
    }

    // MARK: - Cloud Search Body

    @ViewBuilder
    private func cloudSearchListBody(
        ext: CloudSearchExtensionDescriptor,
        cloudSearch: CloudSearchController
    ) -> some View {
        if cloudSearch.isLoading && cloudSearch.results.isEmpty {
            SkeletonTrackListPlaceholder(count: 6)
        } else if let error = cloudSearch.error, cloudSearch.results.isEmpty {
            cloudErrorView(error: error, ext: ext, cloudSearch: cloudSearch)
                .listRowSeparator(.hidden)
                .listRowBackground(TrackRowSurface.transparentRowBackground)
        } else if !cloudSearch.hasSubmitted && cloudSearch.results.isEmpty {
            ContentUnavailableView(
                L10n.tr("Search %@", ext.name),
                systemImage: "magnifyingglass",
                description: Text(L10n.tr("Enter a query and press Search to search %@.", ext.name))
            )
            .listRowSeparator(.hidden)
            .listRowBackground(TrackRowSurface.transparentRowBackground)
        } else if cloudSearch.results.isEmpty {
            ContentUnavailableView(
                L10n.tr("No Results Found"),
                systemImage: "magnifyingglass",
                description: Text(L10n.tr("Try another keyword or switch search filter."))
            )
            .listRowSeparator(.hidden)
            .listRowBackground(TrackRowSurface.transparentRowBackground)
        } else {
            let loadedTrackResults = cloudSearch.trackResults
            ForEach(cloudSearch.results) { item in
                switch item.kind {
                case .track:
                    cloudTrackRow(item: item, ext: ext, allTrackResults: loadedTrackResults, activeQuery: cloudSearch.activeQuery)
                        .listRowInsets(Self.rowInsets)
                case .playlist, .album:
                    cloudCollectionRow(item: item, ext: ext)
                        .listRowInsets(Self.rowInsets)
                }
            }

            if cloudSearch.isLoadingMore {
                HStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.tr("Loading more…"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 12)
                .listRowSeparator(.hidden)
                .listRowBackground(TrackRowSurface.transparentRowBackground)
            } else if let loadMoreErr = cloudSearch.loadMoreError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(loadMoreErr.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        cloudSearch.retry(currentQuery: trimmedQuery, descriptor: ext, extensionStore: extensionStore)
                    } label: {
                        Text(L10n.tr("Retry"))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .layoutPriority(1)
                }
                .padding(.vertical, 8)
                .listRowSeparator(.hidden)
                .listRowBackground(TrackRowSurface.transparentRowBackground)
            } else if cloudSearch.nextCursor != nil {
                HStack {
                    Spacer()
                    Button(L10n.tr("Load More")) {
                        cloudSearch.loadMore(descriptor: ext, extensionStore: extensionStore)
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
                .padding(.vertical, 10)
                .listRowSeparator(.hidden)
                .listRowBackground(TrackRowSurface.transparentRowBackground)
            }
        }
    }

    @ViewBuilder
    private func cloudErrorView(
        error: CloudSearchErrorInfo,
        ext: CloudSearchExtensionDescriptor,
        cloudSearch: CloudSearchController
    ) -> some View {
        ContentUnavailableView {
            Label(
                error.kind == .authRequired ? L10n.tr("Authentication Required") : L10n.tr("Search Failed"),
                systemImage: error.kind == .authRequired ? "key.fill" : "exclamationmark.triangle"
            )
        } description: {
            if error.kind == .authRequired {
                Text(L10n.tr("Configure a Cookie for “%@” in Extension Manager, then retry.", ext.name))
            } else {
                Text(error.message)
            }
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    if error.kind == .authRequired {
                        cloudErrorAuthButton(ext: ext)
                    }
                    cloudErrorRetryButton(ext: ext, cloudSearch: cloudSearch)
                }
                VStack(spacing: 10) {
                    if error.kind == .authRequired {
                        cloudErrorAuthButton(ext: ext)
                    }
                    cloudErrorRetryButton(ext: ext, cloudSearch: cloudSearch)
                }
            }
        }
        .padding(.vertical, 20)
    }

    private func cloudErrorAuthButton(ext: CloudSearchExtensionDescriptor) -> some View {
        Button {
            extensionManagerTargetID = ext.id
            showExtensionManager = true
        } label: {
            Text(ext.supportsCookie ? L10n.tr("Configure Cookie…") : L10n.tr("Open Extension Manager"))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.bordered)
    }

    private func cloudErrorRetryButton(
        ext: CloudSearchExtensionDescriptor,
        cloudSearch: CloudSearchController
    ) -> some View {
        Button {
            cloudSearch.retry(currentQuery: trimmedQuery, descriptor: ext, extensionStore: extensionStore)
        } label: {
            Text(L10n.tr("Retry"))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.borderedProminent)
        .tint(themeManager.accentColor)
        .foregroundStyle(themeManager.prominentAccentForegroundColor)
    }

    @ViewBuilder
    private func cloudTrackRow(
        item: CloudSearchResult,
        ext: CloudSearchExtensionDescriptor,
        allTrackResults: [CloudSearchResult],
        activeQuery: String
    ) -> some View {
        let ephemeralID = item.remoteTrackID.map { Track.makeEphemeralID(extensionID: ext.id, remoteTrackID: $0) }
        let isCurrent = ephemeralID != nil && player.currentTrack?.id == ephemeralID
        let subtitleParts = [item.artist, item.album]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let subtitle = subtitleParts.isEmpty ? ext.badgeLabel : subtitleParts.joined(separator: " — ")

        InteractiveTrackListRow {
            playSearchTracks(from: item, in: allTrackResults, ext: ext, query: activeQuery)
        } content: {
            HStack(spacing: 12) {
                CloudThumbnailView(urlString: item.artworkUrl, placeholderSymbol: "music.note", size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .foregroundStyle(isCurrent ? themeManager.accentColor : .primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                        .foregroundStyle(themeManager.accentColor)
                        .symbolEffect(.variableColor.iterative, isActive: player.isPlaying)
                }
                if let duration = item.durationSec, duration > 0 {
                    Text(formatTime(duration))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .contextMenu {
            if let track = item.makeEphemeralTrack() {
                Button(L10n.tr("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") {
                    library.registerEphemeralTracks([track])
                    player.playNext([track.id])
                }
                Button(L10n.tr("Add to Queue"), systemImage: "text.append") {
                    library.registerEphemeralTracks([track])
                    player.addToQueue([track.id], queue: nil)
                }
                if let queues, queues.queues.count > 1 {
                    Menu(L10n.tr("Add to Another Queue"), systemImage: "rectangle.stack.badge.plus") {
                        ForEach(queues.queues.filter { $0.id != queues.viewedQueueID }) { queue in
                            Button(L10n.displayQueueName(queue.name)) {
                                library.registerEphemeralTracks([track])
                                player.addToQueue([track.id], queue: queue.id)
                            }
                        }
                    }
                }
                Button(L10n.tr("Play in New Queue"), systemImage: "plus.rectangle.on.rectangle") {
                    library.registerEphemeralTracks([track])
                    player.playInNewQueue([track.id])
                }
                if ext.supportsStream, let cloudExport {
                    Divider()
                    Button(L10n.tr("Save to Local Folder…"), systemImage: "square.and.arrow.down") {
                        cloudExport.request = CloudExportPrompt.Request(track: track, root: nil) { [library] savedURL in
                            if library.containsLocalURL(savedURL) {
                                await library.rescan()
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cloudCollectionRow(item: CloudSearchResult, ext: CloudSearchExtensionDescriptor) -> some View {
        let kindLabel = item.kind == .album ? L10n.tr("Album") : L10n.tr("Playlist")
        let placeholder = item.kind == .album ? "square.stack" : "music.note.list"
        let hasSourceURL = (item.sourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)

        InteractiveTrackListRow {
            previewTarget = PreviewTarget(extensionDescriptor: ext, item: item)
        } content: {
            HStack(spacing: 12) {
                CloudThumbnailView(urlString: item.artworkUrl, placeholderSymbol: placeholder, size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(kindLabel)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(themeManager.accentColor.opacity(0.14), in: Capsule())
                            .foregroundStyle(themeManager.accentColor)
                            .layoutPriority(1)
                        if let artist = item.artist, !artist.isEmpty {
                            Text(artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let count = item.trackCount, count > 0 {
                            Text("· \(L10n.songCount(count))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .contextMenu {
            Button(L10n.tr("Open Preview"), systemImage: "eye") {
                previewTarget = PreviewTarget(extensionDescriptor: ext, item: item)
            }
            if hasSourceURL {
                Button(L10n.tr("Add as Cloud Folder"), systemImage: "folder.badge.plus") {
                    addCollectionAsCloudFolder(item: item, ext: ext)
                }
            }
        }
    }

    private func playSearchTracks(
        from tappedItem: CloudSearchResult,
        in trackResults: [CloudSearchResult],
        ext: CloudSearchExtensionDescriptor,
        query: String
    ) {
        let pairs: [(result: CloudSearchResult, track: Track)] = trackResults.compactMap { res in
            guard let track = res.makeEphemeralTrack() else { return nil }
            return (res, track)
        }
        guard !pairs.isEmpty else { return }
        let startIndex = pairs.firstIndex(where: { $0.result.id == tappedItem.id }) ?? 0
        let tracks = pairs.map(\.track)
        library.registerEphemeralTracks(tracks)
        let queueQuery = query.isEmpty ? trimmedQuery : query
        let queueName = "Search (\(ext.badgeLabel)): \(queueQuery)"
        player.playInNamedQueue(tracks.map(\.id), name: queueName, startAt: startIndex, shuffle: false)
    }

    private func addCollectionAsCloudFolder(item: CloudSearchResult, ext: CloudSearchExtensionDescriptor) {
        guard let sourceUrl = item.sourceUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sourceUrl.isEmpty else {
            return
        }
        let cookie = ext.supportsCookie ? extensionStore.cookie(forExtensionID: ext.id) : nil
        Task {
            do {
                try await library.addCloudRoot(
                    sourceURL: sourceUrl,
                    cookie: cookie,
                    preferredProviderID: ext.providerID
                )
            } catch LibraryError.duplicateRoot {
                // Already mounted in Folders.
            } catch {
                addFolderError = error.localizedDescription
            }
        }
    }
}
