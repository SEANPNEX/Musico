import SwiftUI

/// Songs, albums, artists and playlists on one tab, switched from the navigation bar.
struct LibraryView: View {
    enum Section: String, CaseIterable, Identifiable {
        case songs = "Songs", albums = "Albums", artists = "Artists", playlists = "Playlists"
        var id: String { rawValue }

        @MainActor
        var localizedTitle: String { L10n.tr(rawValue) }

        var orderIndex: Int {
            switch self {
            case .songs: 0
            case .albums: 1
            case .artists: 2
            case .playlists: 3
            }
        }

        static func isForward(from old: Section, to new: Section) -> Bool {
            new.orderIndex >= old.orderIndex
        }
    }

    @AppStorage("librarySection") private var storedSection: Section = .songs
    @Environment(\.appNavigation) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var transitionForward = true
    @State private var didRestoreStoredSection = false
    @State private var lastObservedSection: Section = .songs
    @State private var containerWidth: CGFloat = 0

    private var showsSectionSwitcherInHeader: Bool {
        #if targetEnvironment(macCatalyst)
        return containerWidth > 0
            && containerWidth < 560
            && navigation.librarySection == .songs
            && navigation.isSearchPresented
        #else
        return false
        #endif
    }

    private func selectSection(_ newValue: Section) {
        guard newValue != navigation.librarySection else { return }
        if navigation.librarySection == .songs && newValue != .songs
            && navigation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            navigation.isSearchPresented = false
        }
        transitionForward = Section.isForward(from: navigation.librarySection, to: newValue)
        lastObservedSection = newValue
        storedSection = newValue
        withAnimation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion)) {
            navigation.librarySection = newValue
        }
    }

    private var sectionSwitcher: some View {
        ContentSizedSegmentedControl(
            items: Section.allCases,
            selection: Binding(
                get: { navigation.librarySection },
                set: { selectSection($0) }
            ),
            title: { $0.localizedTitle },
            onSelect: { selectSection($0) }
        )
    }

    var body: some View {
        let transition = MusicoMotion.peerSwitchTransition(forward: transitionForward, reduceMotion: reduceMotion)
        VStack(spacing: 0) {
            if showsSectionSwitcherInHeader {
                HStack {
                    Spacer(minLength: 0)
                    sectionSwitcher
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            ZStack {
                switch navigation.librarySection {
                case .songs:
                    SongsView().transition(transition)
                case .albums:
                    AlbumsView().transition(transition)
                case .artists:
                    ArtistsView().transition(transition)
                case .playlists:
                    PlaylistsView().transition(transition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { containerWidth = $0 }
        .animation(MusicoMotion.viewSwitch(reduceMotion: reduceMotion), value: navigation.librarySection)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didRestoreStoredSection {
                didRestoreStoredSection = true
                if !navigation.isSearchPresented && navigation.libraryPath.isEmpty {
                    navigation.librarySection = storedSection
                }
            }
            lastObservedSection = navigation.librarySection
        }
        .onChange(of: navigation.librarySection) { oldValue, newValue in
            guard oldValue != newValue else { return }
            if oldValue == .songs && newValue != .songs
                && navigation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                navigation.isSearchPresented = false
            }
            if lastObservedSection != newValue {
                transitionForward = Section.isForward(from: lastObservedSection, to: newValue)
                lastObservedSection = newValue
            }
            storedSection = newValue
        }
        .toolbar {
            if !showsSectionSwitcherInHeader {
                ToolbarItem(placement: .principal) {
                    sectionSwitcher
                }
            }
        }
    }
}
