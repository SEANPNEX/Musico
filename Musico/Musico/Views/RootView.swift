import SwiftUI

func formatTime(_ time: TimeInterval) -> String {
    guard time.isFinite, time > 0 else { return "0:00" }
    let total = Int(time.rounded(.down))
    let (hours, minutes, seconds) = (total / 3600, (total % 3600) / 60, total % 60)
    return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds) : String(format: "%d:%02d", minutes, seconds)
}

struct RootView: View {
    @Environment(PlayerController.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(QueueStore.self) private var queues
    @Environment(PlayHistoryStore.self) private var history
    @Environment(\.appNavigation) private var navigation
    @Environment(\.downloadManager) private var downloadManager
    @Environment(\.extensionStore) private var extensionStore
    @Environment(\.lyricsStore) private var lyricsStore
    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var localShowPlayer: Bool
    @State private var didApplyInitialPlayerState = false
    @State private var showCompactLyrics = false
    @State private var previousNonQueueTab: AppTab? = nil
    private let fixedLayout: AppLayout?
    private let initialShowPlayer: Bool

    private static var isMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    /// - Parameters:
    ///   - showPlayer: open with the full player already showing (used by tests).
    ///   - layout: use this layout whatever the window size (used by tests).
    init(showPlayer: Bool = false, layout: AppLayout? = nil) {
        _localShowPlayer = State(initialValue: showPlayer)
        initialShowPlayer = showPlayer
        fixedLayout = layout
    }

    var body: some View {
        @Bindable var player = player
        GeometryReader { proxy in
            let layout = fixedLayout ?? AppLayout.resolve(width: proxy.size.width, compactWidth: sizeClass == .compact,
                                                          phone: UIDevice.current.userInterfaceIdiom == .phone)
            let inWindowPlayer = AppLayout.usesInWindowPlayer(for: layout, isMacCatalyst: Self.isMacCatalyst)
            let showingCompactLyricsOverlay = Self.isMacCatalyst && layout == .tabs && showCompactLyrics && !localShowPlayer
            ZStack {
                if layout == .tabs {
                    ThemeBackdropView()
                }
                Group {
                    switch layout {
                    case .tabs:
                        tabs
                    case .sidebar:
                        let activeSidebarSelection = navigation.sidebarSelection ?? .queues
                        let initialInspectorPresented = navigation.sidePanel != nil
                            && !(activeSidebarSelection == .queues && navigation.sidePanel == .queue)
                        SidebarRootView(
                            initialWindowWidth: proxy.size.width,
                            initialInspectorPresented: initialInspectorPresented
                        ) {
                            withAnimation(MusicoMotion.playerPresentation(reduceMotion: reduceMotion)) {
                                showCompactLyrics = false
                                localShowPlayer = true
                                navigation.showPlayer = true
                            }
                        }
                    }
                }
                .opacity(inWindowPlayer && localShowPlayer ? 0 : 1)
                .allowsHitTesting(!(inWindowPlayer && localShowPlayer) && !showingCompactLyricsOverlay)
                .accessibilityHidden((inWindowPlayer && localShowPlayer) || showingCompactLyricsOverlay)
                if Self.isMacCatalyst && showingCompactLyricsOverlay {
                    compactLyricsOverlay {
                        withAnimation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion)) {
                            showCompactLyrics = false
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1.0 : 0.985)))
                    .zIndex(1)
                }
                if inWindowPlayer && localShowPlayer {
                    fullPlayerView {
                        withAnimation(MusicoMotion.playerPresentation(reduceMotion: reduceMotion)) {
                            localShowPlayer = false
                            navigation.showPlayer = false
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        if !themeManager.hasCustomBackdrop {
                            Color(.systemBackground)
                        }
                    }
                    .transition(MusicoMotion.overlayBottomTransition(reduceMotion: reduceMotion))
                    .zIndex(1)
                }
                if !(inWindowPlayer && localShowPlayer) {
                    let toastPadding: CGFloat = layout == .sidebar
                        ? 96
                        : (player.currentTrack == nil ? 64 : 124)
                    ToastOverlayView(bottomPadding: toastPadding)
                        .zIndex(2)
                }
                if navigation.showCommandPalette {
                    Color.black.opacity(0.28)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            navigation.showCommandPalette = false
                        }
                        .zIndex(4)

                    CommandPaletteView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, 72)
                        .transition(MusicoMotion.overlayTopScaleTransition(reduceMotion: reduceMotion))
                        .zIndex(5)
                }
            }
            .animation(MusicoMotion.playerPresentation(reduceMotion: reduceMotion), value: localShowPlayer && inWindowPlayer)
            .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: showCompactLyrics)
            .animation(MusicoMotion.panelToggle(reduceMotion: reduceMotion), value: navigation.showCommandPalette)
            .onChange(of: layout) { _, newLayout in
                if newLayout == .sidebar && showCompactLyrics {
                    showCompactLyrics = false
                    navigation.sidePanel = .lyrics
                }
            }
            // The full player is a sheet over the tabs on iOS/iPadOS and an in-window overlay on macOS / wide windows.
            .sheet(isPresented: playerShown(when: !inWindowPlayer)) {
                fullPlayerView()
                    .presentationDragIndicator(.visible)
            }
        }
        .background {
            #if targetEnvironment(macCatalyst)
            MacWindowTransparencyApplier(
                isTranslucent: themeManager.isWindowTranslucent,
                hasCustomSidebarColor: themeManager.activeSidebarBackgroundColor != nil,
                refreshToken: localShowPlayer
            )
                .allowsHitTesting(false)
            #endif
        }
        .applyTheme(themeManager)
        .onAppear {
            if !didApplyInitialPlayerState {
                didApplyInitialPlayerState = true
                if initialShowPlayer {
                    navigation.showPlayer = true
                }
            }
        }
        .onChange(of: navigation.showPlayer) { _, newValue in
            if newValue {
                showCompactLyrics = false
            }
            localShowPlayer = newValue
        }
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .alert(L10n.tr("Playback Problem"), isPresented: Binding(get: { player.errorMessage != nil }, set: { if !$0 { player.errorMessage = nil } })) {
            Button(L10n.tr("OK"), role: .cancel) {}
        } message: {
            Text(player.errorMessage ?? "")
        }
    }

    @ViewBuilder
    private var tabs: some View {
        #if targetEnvironment(macCatalyst)
        catalystCompactTabs
        #else
        if #available(iOS 26.0, *) {
            modernTabs
        } else {
            legacyTabs
        }
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private var catalystCompactTabs: some View {
        @Bindable var navigation = navigation
        return VStack(spacing: 0) {
            CatalystCompactTabBar(
                selectedTab: Binding(
                    get: { navigation.selectedTab },
                    set: { newTab in
                        showCompactLyrics = false
                        previousNonQueueTab = nil
                        if newTab != navigation.selectedTab,
                           navigation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            navigation.isSearchPresented = false
                        }
                        navigation.selectedTab = newTab
                    }
                ),
                onReselect: handleCatalystTabReselect
            )

            catalystActiveTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if player.currentTrack != nil {
                Divider().opacity(0.35)
                miniPlayer(isGlassAccessory: false)
                    .background {
                        ThemeBackdropView(role: .playerBar)
                    }
            }
        }
        .background {
            if !themeManager.hasCustomBackdrop {
                Color(.systemBackground)
            }
        }
    }

    @ViewBuilder
    private var catalystActiveTabContent: some View {
        @Bindable var navigation = navigation
        switch navigation.selectedTab {
        case .folders:
            NavigationStack(path: $navigation.foldersPath) {
                FoldersView()
                    .background { ThemeBackdropView() }
            }
        case .library:
            NavigationStack(path: $navigation.libraryPath) {
                LibraryView()
                    .background { ThemeBackdropView() }
            }
        case .queues:
            NavigationStack {
                QueuesView()
                    .background { ThemeBackdropView() }
            }
        case .stats:
            NavigationStack {
                StatsView()
                    .background { ThemeBackdropView() }
            }
        }
    }

    private func handleCatalystTabReselect(_ tab: AppTab) {
        showCompactLyrics = false
        switch tab {
        case .folders:
            if !navigation.foldersPath.isEmpty {
                navigation.foldersPath = NavigationPath()
            }
        case .library:
            if !navigation.libraryPath.isEmpty {
                navigation.libraryPath = NavigationPath()
            }
        case .queues, .stats:
            break
        }
    }
    #else
    @available(iOS 26.0, *)
    @ViewBuilder
    private var modernTabs: some View {
        @Bindable var navigation = navigation
        let baseTabs = TabView(selection: $navigation.selectedTab) {
            Tab(L10n.tr("Folders"), systemImage: "folder", value: AppTab.folders) {
                NavigationStack(path: $navigation.foldersPath) { FoldersView().background { ThemeBackdropView() } }
            }
            Tab(L10n.tr("Library"), systemImage: "music.note.list", value: AppTab.library) {
                NavigationStack(path: $navigation.libraryPath) { LibraryView().background { ThemeBackdropView() } }
            }
            Tab(L10n.tr("Queues"), systemImage: "list.bullet", value: AppTab.queues) {
                NavigationStack { QueuesView().background { ThemeBackdropView() } }
            }
            Tab(L10n.tr("Stats"), systemImage: "chart.bar", value: AppTab.stats) {
                NavigationStack { StatsView().background { ThemeBackdropView() } }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)

        if #available(iOS 26.1, *) {
            baseTabs.tabViewBottomAccessory(isEnabled: player.currentTrack != nil) {
                miniPlayer(isGlassAccessory: true)
            }
        } else {
            baseTabs.tabViewBottomAccessory {
                if player.currentTrack != nil {
                    miniPlayer(isGlassAccessory: true)
                }
            }
        }
    }

    private var legacyTabs: some View {
        @Bindable var navigation = navigation
        return TabView(selection: $navigation.selectedTab) {
            tab(L10n.tr("Folders"), "folder", tag: .folders, path: $navigation.foldersPath) { FoldersView() }
            tab(L10n.tr("Library"), "music.note.list", tag: .library, path: $navigation.libraryPath) { LibraryView() }
            tab(L10n.tr("Queues"), "list.bullet", tag: .queues) { QueuesView() }
            tab(L10n.tr("Stats"), "chart.bar", tag: .stats) { StatsView() }
        }
    }
    #endif

    private func playerShown(when active: Bool) -> Binding<Bool> {
        Binding(
            get: { localShowPlayer && active },
            set: { newValue in
                guard active else { return }
                localShowPlayer = newValue
                navigation.showPlayer = newValue
            }
        )
    }

    // The stores are handed over explicitly: on the Mac the player is first evaluated before it
    // inherits them from this view, and reading a missing store stops the app.
    private func fullPlayerView(onClose: (() -> Void)? = nil) -> some View {
        FullPlayerView(onClose: onClose)
            .environment(player)
            .environment(library)
            .environment(queues)
            .environment(history)
            .environment(\.appNavigation, navigation)
            .environment(\.downloadManager, downloadManager)
            .environment(\.extensionStore, extensionStore)
            .environment(\.lyricsStore, lyricsStore)
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
    }

    private func compactLyricsOverlay(onDone: @escaping () -> Void) -> some View {
        LyricsView(isOverlay: true, onDone: onDone)
            .environment(player)
            .environment(library)
            .environment(queues)
            .environment(history)
            .environment(\.appNavigation, navigation)
            .environment(\.downloadManager, downloadManager)
            .environment(\.extensionStore, extensionStore)
            .environment(\.lyricsStore, lyricsStore)
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
    }

    private func miniPlayer(isGlassAccessory: Bool) -> some View {
        let open = {
            if Self.isMacCatalyst {
                withAnimation(MusicoMotion.playerPresentation(reduceMotion: reduceMotion)) {
                    showCompactLyrics = false
                    localShowPlayer = true
                    navigation.showPlayer = true
                }
            } else {
                localShowPlayer = true
                navigation.showPlayer = true
            }
        }
        let toggleLyrics = {
            withAnimation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion)) {
                showCompactLyrics.toggle()
            }
        }
        let toggleQueue = {
            withAnimation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion)) {
                showCompactLyrics = false
                if navigation.selectedTab != .queues {
                    previousNonQueueTab = navigation.selectedTab
                    navigation.selectedTab = .queues
                } else if let prev = previousNonQueueTab {
                    navigation.selectedTab = prev
                    previousNonQueueTab = nil
                }
            }
        }
        return MiniPlayerView(
            isGlassAccessory: isGlassAccessory,
            isLyricsActive: showCompactLyrics,
            onLyrics: toggleLyrics,
            isQueueActive: !showCompactLyrics && navigation.selectedTab == .queues,
            onQueue: toggleQueue,
            onOpen: open
        )
    }

    #if !targetEnvironment(macCatalyst)
    private func tab(_ title: String, _ icon: String, tag: AppTab, path: Binding<NavigationPath>? = nil, @ViewBuilder content: () -> some View) -> some View {
        Group {
            if let path {
                NavigationStack(path: path) { content().background { ThemeBackdropView() } }
            } else {
                NavigationStack { content().background { ThemeBackdropView() } }
            }
        }
            // The inset below does not reach lists inside the navigation stack, so their last
            // rows would stay hidden behind the mini player without this margin.
            .contentMargins(.bottom, player.currentTrack == nil ? 0 : MiniPlayerView.height, for: .scrollContent)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if player.currentTrack != nil {
                    miniPlayer(isGlassAccessory: false)
                }
            }
            .tabItem { Label(title, systemImage: icon) }
            .tag(tag)
    }
    #endif
}

#if targetEnvironment(macCatalyst)
private extension AppTab {
    @MainActor
    var localizedTitle: String {
        switch self {
        case .folders: L10n.tr("Folders")
        case .library: L10n.tr("Library")
        case .queues: L10n.tr("Queues")
        case .stats: L10n.tr("Stats")
        }
    }

    var systemImage: String {
        switch self {
        case .folders: "folder"
        case .library: "music.note.list"
        case .queues: "list.bullet"
        case .stats: "chart.bar"
        }
    }
}

/// Self-contained SwiftUI top tab switcher for narrow Mac Catalyst windows.
/// Avoids UIKit's `UITabBarController`, which injects a floating tab pill into
/// `UIWindowScene.titlebar` / `NSToolbar` on macOS 26 and leaks across layout switches.
private struct CatalystCompactTabBar: View {
    @Binding var selectedTab: AppTab
    let onReselect: (AppTab) -> Void

    @Environment(\.themeManager) private var themeManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionNamespace
    @State private var hoveredTab: AppTab?
    @State private var containerWidth: CGFloat = 0

    private var isTightWidth: Bool {
        containerWidth > 0 && containerWidth < 420
    }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            pillSwitcher
            Spacer(minLength: 0)
        }
        .padding(.horizontal, isTightWidth ? 8 : 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            containerWidth = newWidth
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("catalyst.compactTabBar")
    }

    @ViewBuilder
    private var pillSwitcher: some View {
        let tabsRow = HStack(spacing: isTightWidth ? 1 : 2) {
            ForEach(AppTab.allCases, id: \.self) { tab in
                tabButton(for: tab)
            }
        }
        .padding(3)

        if #available(macCatalyst 26.0, *) {
            GlassEffectContainer(spacing: 4) {
                tabsRow
                    .glassEffect(.regular.interactive(), in: Capsule())
            }
        } else {
            tabsRow
                .background {
                    Capsule()
                        .fill(.regularMaterial)
                        .overlay {
                            Capsule()
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                        }
                        .allowsHitTesting(false)
                }
        }
    }

    private func tabButton(for tab: AppTab) -> some View {
        let isSelected = selectedTab == tab
        let isHovered = hoveredTab == tab
        let labelFont: Font = isTightWidth
            ? .footnote.weight(isSelected ? .semibold : .medium)
            : .subheadline.weight(isSelected ? .semibold : .medium)
        let iconFont: Font = isTightWidth
            ? .footnote.weight(isSelected ? .semibold : .regular)
            : .subheadline.weight(isSelected ? .semibold : .regular)
        return Button {
            if isSelected {
                onReselect(tab)
            } else {
                withAnimation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion)) {
                    selectedTab = tab
                }
            }
        } label: {
            HStack(spacing: isTightWidth ? 4 : 5) {
                Image(systemName: tab.systemImage)
                    .font(iconFont)
                    .foregroundStyle(isSelected ? themeManager.accentColor : .secondary)
                    .fixedSize()
                Text(tab.localizedTitle)
                    .font(labelFont)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .padding(.horizontal, isTightWidth ? 7 : 9)
            .padding(.vertical, 6)
            .background {
                if isSelected {
                    selectedPillBackground
                } else if isHovered {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(
            CatalystCompactTabButtonStyle(
                isSelected: isSelected,
                accentColor: themeManager.accentColor,
                reduceMotion: reduceMotion
            )
        )
        .onHover { hovering in
            if hovering {
                hoveredTab = tab
            } else if hoveredTab == tab {
                hoveredTab = nil
            }
        }
        .animation(MusicoMotion.microInteraction(reduceMotion: reduceMotion), value: hoveredTab)
        .accessibilityLabel(tab.localizedTitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("catalyst.compactTab.\(tab.rawValue)")
    }

    @ViewBuilder
    private var selectedPillBackground: some View {
        let thumbFill = Capsule()
            .fill(colorScheme == .dark ? Color.white.opacity(0.16) : Color.primary.opacity(0.08))
            .overlay {
                Capsule()
                    .strokeBorder(
                        Color.white.opacity(colorScheme == .dark ? 0.20 : 0.45),
                        lineWidth: 0.5
                    )
            }
        if reduceMotion {
            thumbFill
        } else {
            thumbFill.matchedGeometryEffect(id: "activeTabIndicator", in: selectionNamespace)
        }
    }
}

private struct CatalystCompactTabButtonStyle: ButtonStyle {
    let isSelected: Bool
    let accentColor: Color
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed {
                    Capsule()
                        .fill(isSelected ? accentColor.opacity(0.10) : Color.primary.opacity(0.08))
                }
            }
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.98 : 1.0)
            .animation(MusicoMotion.microInteraction(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
#endif
