import SwiftUI

struct AlbumsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var availableWidth: CGFloat = 0

    private var usesFixedCardSize: Bool {
        #if targetEnvironment(macCatalyst)
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: true)
        #else
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: false)
        #endif
    }

    var body: some View {
        ScrollView {
            if library.albums.isEmpty {
                ContentUnavailableView(
                    L10n.tr("No Albums Yet"),
                    systemImage: "square.stack",
                    description: Text(L10n.tr("Albums appear once your library has songs."))
                )
                .padding(.top, 80)
            } else {
                AlbumGrid(albums: library.albums, availableWidth: availableWidth, centered: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            StableCardGridLayout.availableContentWidth(
                containerWidth: proxy.size.width,
                horizontalPadding: 16
            )
        } action: { newWidth in
            var transaction = Transaction()
            transaction.animation = StableCardGridLayout.albums.shouldAnimateColumnReflow(
                previousAvailableWidth: availableWidth,
                newAvailableWidth: newWidth,
                usesFixedSize: usesFixedCardSize
            ) ? MusicoMotion.gridReflow(reduceMotion: reduceMotion) : nil
            withTransaction(transaction) {
                availableWidth = newWidth
            }
        }
        .navigationTitle(L10n.tr("Albums"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: LibraryStore.Album.self) {
            AlbumDetailView(album: $0)
                .background { ThemeBackdropView() }
        }
    }
}

struct AlbumGrid: View {
    let albums: [LibraryStore.Album]
    var availableWidth: CGFloat? = nil
    var centered: Bool = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredWidth: CGFloat = 0

    private var usesFixedCardSize: Bool {
        #if targetEnvironment(macCatalyst)
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: true)
        #else
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: false)
        #endif
    }

    var body: some View {
        let effectiveWidth = availableWidth ?? measuredWidth
        let gridColumns = StableCardGridLayout.albums.columns(
            forAvailableWidth: effectiveWidth,
            usesFixedSize: usesFixedCardSize
        )
        let fixedCardWidth: CGFloat? = usesFixedCardSize
            ? StableCardGridLayout.albums.resolvedCardWidth(forAvailableWidth: effectiveWidth)
            : nil
        let fixedGridWidth: CGFloat? = usesFixedCardSize
            ? StableCardGridLayout.albums.resolvedGridWidth(forAvailableWidth: effectiveWidth)
            : nil

        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20) {
            ForEach(albums) { album in
                AlbumGridCard(album: album, artworkSize: fixedCardWidth)
            }
        }
        .frame(maxWidth: centered ? (fixedGridWidth ?? .infinity) : .infinity, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { newWidth in
            guard availableWidth == nil else { return }
            var transaction = Transaction()
            transaction.animation = StableCardGridLayout.albums.shouldAnimateColumnReflow(
                previousAvailableWidth: measuredWidth,
                newAvailableWidth: newWidth,
                usesFixedSize: usesFixedCardSize
            ) ? MusicoMotion.gridReflow(reduceMotion: reduceMotion) : nil
            withTransaction(transaction) {
                measuredWidth = newWidth
            }
        }
    }
}

private struct AlbumGridCard: View {
    let album: LibraryStore.Album
    var artworkSize: CGFloat? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        NavigationLink(value: album) {
            VStack(alignment: .leading, spacing: 6) {
                ArtworkView(artworkKey: album.artworkKey)
                    .shadow(
                        color: .black.opacity(isHovered ? 0.18 : 0.06),
                        radius: isHovered ? 10 : 4,
                        y: isHovered ? 5 : 2
                    )
                Text(L10n.displayAlbum(album.title)).font(.subheadline.weight(.medium)).lineLimit(1)
                Text(L10n.displayArtist(album.artist)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: artworkSize, alignment: .leading)
            .geometryGroup()
            .scaleEffect(!reduceMotion && isHovered ? 1.025 : 1.0)
            .animation(MusicoMotion.microInteraction(reduceMotion: reduceMotion), value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .contextMenu { TrackMenuItems(ids: album.trackIDs) }
    }
}

enum HeroHeaderBackdropStyle: Equatable, Sendable {
    case album
    case artist
    case playlist
}

enum HeroHeaderBackdropLayout {
    static func clampedTopSafeArea(_ inset: CGFloat) -> CGFloat {
        guard inset.isFinite else { return 0 }
        return min(max(inset, 0), 160)
    }

    static func backdropHeight(
        for style: HeroHeaderBackdropStyle,
        usesWideHero: Bool,
        topSafeAreaInset: CGFloat
    ) -> CGFloat {
        let safeTop = clampedTopSafeArea(topSafeAreaInset)
        let contentHeight: CGFloat
        switch (style, usesWideHero) {
        case (.album, true):
            contentHeight = 236
        case (.album, false):
            contentHeight = 376
        case (.artist, true):
            contentHeight = 206
        case (.artist, false):
            contentHeight = 286
        case (.playlist, true):
            contentHeight = 236
        case (.playlist, false):
            contentHeight = 376
        }
        return safeTop + contentHeight
    }

    static func clampedScrollOffset(rawOffset: CGFloat, backdropHeight: CGFloat) -> CGFloat {
        guard rawOffset.isFinite, backdropHeight.isFinite, backdropHeight > 0 else { return 0 }
        let fadeDistance = max(120, backdropHeight * 0.65)
        return min(max(0, rawOffset), fadeDistance)
    }

    static func scrollOpacity(scrollOffset: CGFloat, backdropHeight: CGFloat) -> Double {
        guard scrollOffset.isFinite, backdropHeight.isFinite, backdropHeight > 0 else { return 1 }
        let clampedOffset = max(0, scrollOffset)
        let fadeDistance = max(120, backdropHeight * 0.65)
        return max(0, min(1, 1 - Double(clampedOffset / fadeDistance)))
    }

    static func scrollVerticalOffset(
        scrollOffset: CGFloat,
        backdropHeight: CGFloat,
        reduceMotion: Bool
    ) -> CGFloat {
        guard !reduceMotion, scrollOffset.isFinite, backdropHeight.isFinite, backdropHeight > 0 else {
            return 0
        }
        let clampedOffset = max(0, scrollOffset)
        return -min(clampedOffset * 0.35, backdropHeight * 0.5)
    }
}

@MainActor @Observable
final class DetailBackdropScrollModel {
    private(set) var scrollOffset: CGFloat = 0

    func update(rawOffset: CGFloat, backdropHeight: CGFloat) {
        let clamped = HeroHeaderBackdropLayout.clampedScrollOffset(
            rawOffset: rawOffset,
            backdropHeight: backdropHeight
        )
        if clamped == 0 {
            if scrollOffset != 0 { scrollOffset = 0 }
            return
        }
        let fadeDistance = max(120, backdropHeight * 0.65)
        if clamped >= fadeDistance {
            if scrollOffset != clamped { scrollOffset = clamped }
            return
        }
        if abs(clamped - scrollOffset) >= 1.5 {
            scrollOffset = clamped
        }
    }
}

struct DetailHeroButtonLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
            Text(title)
                .font(.subheadline.weight(.semibold))
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct DetailScrollOffsetModifier: ViewModifier {
    let scrollModel: DetailBackdropScrollModel
    let backdropHeight: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macCatalyst 18.0, *) {
            content.onScrollGeometryChange(for: CGFloat.self) { geometry in
                HeroHeaderBackdropLayout.clampedScrollOffset(
                    rawOffset: geometry.contentOffset.y + geometry.contentInsets.top,
                    backdropHeight: backdropHeight
                )
            } action: { _, newOffset in
                scrollModel.update(rawOffset: newOffset, backdropHeight: backdropHeight)
            }
        } else {
            content
        }
    }
}

struct ScrollFadingHeroBackdrop: View {
    let artworkKey: String?
    let fallbackColor: Color
    let height: CGFloat
    let scrollModel: DetailBackdropScrollModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let scrollOffset = scrollModel.scrollOffset
        HeroHeaderBackdrop(
            artworkKey: artworkKey,
            fallbackColor: fallbackColor,
            height: height
        )
        .opacity(HeroHeaderBackdropLayout.scrollOpacity(scrollOffset: scrollOffset, backdropHeight: height))
        .offset(y: HeroHeaderBackdropLayout.scrollVerticalOffset(
            scrollOffset: scrollOffset,
            backdropHeight: height,
            reduceMotion: reduceMotion
        ))
        .ignoresSafeArea(.container, edges: .top)
    }
}

struct HeroHeaderBackdrop: View {
    let artworkKey: String?
    var fallbackColor: Color
    var height: CGFloat? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: UIImage?

    var body: some View {
        let backdrop = ZStack(alignment: .top) {
            LinearGradient(
                colors: [fallbackColor.opacity(0.24), fallbackColor.opacity(0.06), .clear],
                startPoint: .top,
                endPoint: .bottom
            )

            if let image {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .opacity(0.32)
                            .scaleEffect(1.15)
                    }
                    .clipped()
                    .mask(
                        LinearGradient(
                            colors: [.white, .white.opacity(0.65), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(MusicoMotion.contentChange(reduceMotion: reduceMotion), value: image != nil)
        .task(id: artworkKey) {
            guard let artworkKey else {
                image = nil
                return
            }
            let cache = library.artwork
            let loaded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = cache.image(forKey: artworkKey) else { return nil }
                return BackdropBlurCache.shared.processedImage(
                    from: raw,
                    cacheKey: "hero:\(artworkKey)",
                    blurRadius: 28,
                    saturation: 1.25,
                    maxDimension: 240
                )
            }.value
            if !Task.isCancelled {
                image = loaded
            }
        }

        if let height {
            backdrop.frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .top)
        } else {
            backdrop.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

struct ArtistAvatarView: View {
    let artist: String
    let artworkKey: String?
    var size: CGFloat = 44

    @Environment(LibraryStore.self) private var library
    @Environment(\.themeManager) private var themeManager
    @State private var image: UIImage?

    private var monogram: String {
        let display = L10n.displayArtist(artist).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = display.first else { return "?" }
        return String(first).uppercased()
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [themeManager.accentColor.opacity(0.26), themeManager.accentColor.opacity(0.11)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(monogram)
                        .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                        .foregroundStyle(themeManager.accentColor)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle()
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
        }
        .task(id: artworkKey) {
            guard let artworkKey else {
                image = nil
                return
            }
            let cache = library.artwork
            image = await Task.detached { cache.image(forKey: artworkKey) }.value
        }
    }
}

struct AlbumDetailView: View {
    let album: LibraryStore.Album
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSelecting = false
    @State private var selectedTrackIDs: Set<String> = []
    @State private var batchEditTarget: BatchTagEditTarget?
    @State private var availableWidth: CGFloat = 0
    @State private var topSafeAreaInset: CGFloat = 0
    @State private var backdropScroll = DetailBackdropScrollModel()

    private var usesWideHero: Bool {
        #if targetEnvironment(macCatalyst)
        return AppLayout.usesWideDetailHero(
            forWidth: availableWidth,
            isRegularSizeClass: sizeClass == .regular,
            isMacCatalyst: true
        )
        #else
        return AppLayout.usesWideDetailHero(
            forWidth: availableWidth,
            isRegularSizeClass: sizeClass == .regular,
            isMacCatalyst: false
        )
        #endif
    }

    var body: some View {
        // Use the live album if it still exists so a rescan updates this screen.
        let album = library.albums.first { $0.id == self.album.id } ?? self.album
        let tracks = library.tracks(album.trackIDs)
        let selectableIDs = tracks.filter { !$0.isEphemeral }.map(\.id)
        let allSelected = !selectableIDs.isEmpty && selectableIDs.allSatisfy { selectedTrackIDs.contains($0) }
        let totalDuration = tracks.reduce(0) { $0 + $1.duration }
        let queueName = "Album: \(album.title)"
        let backdropHeight = HeroHeaderBackdropLayout.backdropHeight(
            for: .album,
            usesWideHero: usesWideHero,
            topSafeAreaInset: topSafeAreaInset
        )

        ZStack(alignment: .top) {
            ScrollFadingHeroBackdrop(
                artworkKey: album.artworkKey,
                fallbackColor: themeManager.accentColor,
                height: backdropHeight,
                scrollModel: backdropScroll
            )

            List {
                heroHeader(album: album, tracks: tracks, totalDuration: totalDuration, queueName: queueName)
                    .listRowSeparator(.hidden)
                    .listRowBackground(TrackRowSurface.transparentRowBackground)

                if !usesWideHero {
                    PlayShuffleButtons(ids: album.trackIDs, queueName: queueName)
                        .listRowBackground(TrackRowSurface.transparentRowBackground)
                }

                TrackRows(
                    tracks: tracks,
                    queueName: queueName,
                    subtitle: { track in
                        let artist = L10n.displayArtist(track.artist)
                        return track.trackNumber.map { "\($0) · \(artist)" } ?? artist
                    },
                    isSelecting: isSelecting,
                    selectedIDs: $selectedTrackIDs
                )
            }
            .listStyle(.plain)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .modifier(DetailScrollOffsetModifier(scrollModel: backdropScroll, backdropHeight: backdropHeight))
            .scrollContentBackground(.hidden)
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topSafeAreaInset = $0 }
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isSelecting {
                BatchSelectionBottomBar(
                    selectedCount: selectedTrackIDs.count,
                    totalCount: selectableIDs.count,
                    onToggleSelectAll: {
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
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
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
                    if !selectableIDs.isEmpty {
                        Button(L10n.tr("Select")) {
                            selectedTrackIDs.removeAll()
                            isSelecting = true
                        }
                    }
                    Menu {
                        if !selectableIDs.isEmpty {
                            Button(L10n.tr("Edit All Songs' Tags…"), systemImage: "tag") {
                                batchEditTarget = BatchTagEditTarget(trackIDs: selectableIDs)
                            }
                            Divider()
                        }
                        TrackMenuItems(ids: album.trackIDs)
                    } label: {
                        ToolbarMenuIcon(title: L10n.tr("More"), systemImage: "ellipsis.circle")
                    }
                    .tint(themeManager.toolbarForegroundColor)
                    .help(L10n.tr("More"))
                }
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
    }

    @ViewBuilder
    private func heroHeader(
        album: LibraryStore.Album,
        tracks: [Track],
        totalDuration: TimeInterval,
        queueName: String
    ) -> some View {
        let metadata = "\(L10n.songCount(tracks.count)) · \(formatTime(totalDuration))"
        Group {
            if usesWideHero {
                HStack(alignment: .bottom, spacing: 22) {
                    ArtworkView(artworkKey: album.artworkKey, size: 180, cornerRadius: 14)
                        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.tr("Album"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(themeManager.accentColor)
                            .textCase(.uppercase)

                        Text(L10n.displayAlbum(album.title))
                            .font(.title.bold())
                            .lineLimit(2)

                        Text(L10n.displayArtist(album.artist))
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Text(metadata)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        let playButton = Button {
                            player.playInNamedQueue(album.trackIDs, name: queueName, startAt: 0, shuffle: false)
                        } label: {
                            DetailHeroButtonLabel(title: L10n.tr("Play"), systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(themeManager.accentColor)
                        .foregroundStyle(themeManager.prominentAccentForegroundColor)
                        .disabled(album.trackIDs.isEmpty)

                        let shuffleButton = Button {
                            let start = Int.random(in: 0..<max(album.trackIDs.count, 1))
                            player.playInNamedQueue(album.trackIDs, name: queueName, startAt: start, shuffle: true)
                        } label: {
                            DetailHeroButtonLabel(title: L10n.tr("Shuffle"), systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered)
                        .disabled(album.trackIDs.isEmpty)

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                playButton
                                shuffleButton
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                playButton
                                shuffleButton
                            }
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 10) {
                    ArtworkView(artworkKey: album.artworkKey, size: 210, cornerRadius: 16)
                        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
                    Text(L10n.displayAlbum(album.title))
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(L10n.displayArtist(album.artist))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(metadata)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .padding(.vertical, 4)
    }
}

struct ArtistsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.themeManager) private var themeManager

    var body: some View {
        List {
            if library.artists.isEmpty {
                ContentUnavailableView(
                    L10n.tr("No Artists Yet"),
                    systemImage: "music.mic",
                    description: Text(L10n.tr("Artists appear once your library has songs."))
                )
                .listRowBackground(TrackRowSurface.transparentRowBackground)
            }
            ForEach(library.artists, id: \.self) { artist in
                let artistAlbums = library.albums(byArtist: artist)
                let artistTracks = library.tracks(byArtist: artist)
                let artworkKey = artistAlbums.lazy.compactMap(\.artworkKey).first
                    ?? artistTracks.lazy.compactMap(\.artworkKey).first
                NavigationLink(value: artist) {
                    HStack(spacing: 12) {
                        ArtistAvatarView(artist: artist, artworkKey: artworkKey, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.displayArtist(artist))
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                            Text("\(L10n.albumCount(artistAlbums.count)) · \(L10n.songCount(artistTracks.count))")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listRowBackground(TrackRowSurface.transparentRowBackground)
                .contextMenu { TrackMenuItems(ids: artistTracks.map(\.id)) }
            }
        }
        .listStyle(.plain)
        .hiddenScrollBackgroundIfThemed(themeManager)
        .navigationTitle(L10n.tr("Artists"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: String.self) {
            ArtistDetailView(artist: $0)
                .background { ThemeBackdropView() }
        }
        .navigationDestination(for: LibraryStore.Album.self) {
            AlbumDetailView(album: $0)
                .background { ThemeBackdropView() }
        }
    }
}

struct ArtistDetailView: View {
    let artist: String
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.themeManager) private var themeManager
    @State private var availableWidth: CGFloat = 0
    @State private var topSafeAreaInset: CGFloat = 0
    @State private var backdropScroll = DetailBackdropScrollModel()

    private var usesFixedCardSize: Bool {
        #if targetEnvironment(macCatalyst)
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: true)
        #else
        return StableCardGridLayout.usesFixedCardSize(compactWidth: sizeClass == .compact, isMacCatalyst: false)
        #endif
    }

    private var usesWideHero: Bool {
        #if targetEnvironment(macCatalyst)
        return AppLayout.usesWideDetailHero(
            forWidth: availableWidth,
            isRegularSizeClass: sizeClass == .regular,
            isMacCatalyst: true
        )
        #else
        return AppLayout.usesWideDetailHero(
            forWidth: availableWidth,
            isRegularSizeClass: sizeClass == .regular,
            isMacCatalyst: false
        )
        #endif
    }

    var body: some View {
        let tracks = library.tracks(byArtist: artist)
        let albums = library.albums(byArtist: artist)
        let trackIDs = tracks.map(\.id)
        let totalDuration = tracks.reduce(0) { $0 + $1.duration }
        let artworkKey = albums.lazy.compactMap(\.artworkKey).first
            ?? tracks.lazy.compactMap(\.artworkKey).first
        let queueName = "Artist: \(artist)"
        let backdropHeight = HeroHeaderBackdropLayout.backdropHeight(
            for: .artist,
            usesWideHero: usesWideHero,
            topSafeAreaInset: topSafeAreaInset
        )

        ZStack(alignment: .top) {
            ScrollFadingHeroBackdrop(
                artworkKey: artworkKey,
                fallbackColor: themeManager.accentColor,
                height: backdropHeight,
                scrollModel: backdropScroll
            )

            List {
                heroHeader(
                    artworkKey: artworkKey,
                    albumsCount: albums.count,
                    tracksCount: tracks.count,
                    totalDuration: totalDuration,
                    trackIDs: trackIDs,
                    queueName: queueName
                )
                .listRowSeparator(.hidden)
                .listRowBackground(TrackRowSurface.transparentRowBackground)

                if !usesWideHero {
                    PlayShuffleButtons(ids: trackIDs, queueName: queueName)
                        .listRowBackground(TrackRowSurface.transparentRowBackground)
                }

                if !albums.isEmpty {
                    Section(L10n.tr("Albums")) {
                        AlbumGrid(albums: albums, availableWidth: availableWidth)
                            .listRowSeparator(.hidden)
                            .listRowBackground(TrackRowSurface.transparentRowBackground)
                    }
                }

                Section(L10n.tr("Songs")) {
                    TrackRows(tracks: tracks, queueName: queueName) { L10n.displayAlbum($0.album) }
                }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                StableCardGridLayout.availableContentWidth(
                    containerWidth: proxy.size.width,
                    horizontalPadding: 16
                )
            } action: { newWidth in
                var transaction = Transaction()
                transaction.animation = StableCardGridLayout.albums.shouldAnimateColumnReflow(
                    previousAvailableWidth: availableWidth,
                    newAvailableWidth: newWidth,
                    usesFixedSize: usesFixedCardSize
                ) ? MusicoMotion.gridReflow(reduceMotion: reduceMotion) : nil
                withTransaction(transaction) {
                    availableWidth = newWidth
                }
            }
            .modifier(DetailScrollOffsetModifier(scrollModel: backdropScroll, backdropHeight: backdropHeight))
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topSafeAreaInset = $0 }
        .navigationTitle(L10n.displayArtist(artist))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                TrackMenuItems(ids: trackIDs)
            } label: {
                ToolbarMenuIcon(title: L10n.tr("More"), systemImage: "ellipsis.circle")
            }
            .tint(themeManager.toolbarForegroundColor)
            .help(L10n.tr("More"))
        }
    }

    @ViewBuilder
    private func heroHeader(
        artworkKey: String?,
        albumsCount: Int,
        tracksCount: Int,
        totalDuration: TimeInterval,
        trackIDs: [String],
        queueName: String
    ) -> some View {
        let metadata = "\(L10n.albumCount(albumsCount)) · \(L10n.songCount(tracksCount)) · \(formatTime(totalDuration))"
        Group {
            if usesWideHero {
                HStack(alignment: .bottom, spacing: 22) {
                    ArtistAvatarView(artist: artist, artworkKey: artworkKey, size: 136)
                        .shadow(color: .black.opacity(0.20), radius: 16, y: 8)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.tr("Artist"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(themeManager.accentColor)
                            .textCase(.uppercase)

                        Text(L10n.displayArtist(artist))
                            .font(.title.bold())
                            .lineLimit(2)

                        Text(metadata)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        let playButton = Button {
                            player.playInNamedQueue(trackIDs, name: queueName, startAt: 0, shuffle: false)
                        } label: {
                            DetailHeroButtonLabel(title: L10n.tr("Play"), systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(themeManager.accentColor)
                        .foregroundStyle(themeManager.prominentAccentForegroundColor)
                        .disabled(trackIDs.isEmpty)

                        let shuffleButton = Button {
                            let start = Int.random(in: 0..<max(trackIDs.count, 1))
                            player.playInNamedQueue(trackIDs, name: queueName, startAt: start, shuffle: true)
                        } label: {
                            DetailHeroButtonLabel(title: L10n.tr("Shuffle"), systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered)
                        .disabled(trackIDs.isEmpty)

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                playButton
                                shuffleButton
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                playButton
                                shuffleButton
                            }
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 10) {
                    ArtistAvatarView(artist: artist, artworkKey: artworkKey, size: 120)
                        .shadow(color: .black.opacity(0.20), radius: 14, y: 6)
                    Text(L10n.displayArtist(artist))
                        .font(.title2.weight(.bold))
                        .multilineTextAlignment(.center)
                    Text(metadata)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(16)
        .padding(.vertical, 4)
    }
}
