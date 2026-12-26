import SwiftUI

struct ArtworkView: View {
    let artworkKey: String?
    /// Optional remote `https://` artwork URL loaded via the in-memory thumbnail cache when `artworkKey` is nil.
    var remoteArtworkURL: String? = nil
    /// Fixed edge length, or nil to fill the available width as a square.
    var size: CGFloat?
    var cornerRadius: CGFloat? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (key: String, image: UIImage)?

    private var targetPixelSize: CGFloat? {
        guard let size, size.isFinite, size > 0 else { return nil }
        let scale = (displayScale.isFinite && displayScale > 0) ? displayScale : 2.0
        return size * scale
    }

    private var pixelBucket: Int {
        ArtworkCache.pixelBucket(for: targetPixelSize)
    }

    private var taskKey: String {
        Self.makeTaskKey(artworkKey: artworkKey, remoteArtworkURL: remoteArtworkURL, pixelBucket: pixelBucket)
    }

    static func makeTaskKey(artworkKey: String?, remoteArtworkURL: String?, pixelBucket: Int) -> String {
        "\(artworkKey ?? "")|\(remoteArtworkURL ?? "")|\(pixelBucket)"
    }

    static func resolvedImage(
        loaded: (key: String, image: UIImage)?,
        taskKey: String,
        cachedArtwork: UIImage?,
        cachedRemote: UIImage?
    ) -> UIImage? {
        if let loaded, loaded.key == taskKey {
            return loaded.image
        }
        return cachedArtwork ?? cachedRemote
    }

    var body: some View {
        let currentTaskKey = taskKey
        let targetPixels = targetPixelSize
        let cachedArtwork = artworkKey.flatMap {
            library.artwork.cachedImage(forKey: $0, targetPixelSize: targetPixels)
        }
        let cachedRemote = remoteArtworkURL.flatMap {
            CloudThumbnailCache.shared.cachedImage(for: $0)
        }
        let displayImage = Self.resolvedImage(
            loaded: loaded,
            taskKey: currentTaskKey,
            cachedArtwork: cachedArtwork,
            cachedRemote: cachedRemote
        )

        Color(.tertiarySystemFill)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let displayImage {
                    Image(uiImage: displayImage).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: (size ?? 120) * 0.4))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius ?? ((size ?? 160) * 0.1), style: .continuous))
            .task(id: currentTaskKey) {
                if let artworkKey {
                    if let cached = library.artwork.cachedImage(forKey: artworkKey, targetPixelSize: targetPixels) {
                        if loaded?.key != currentTaskKey || loaded?.image !== cached {
                            loaded = (key: currentTaskKey, image: cached)
                        }
                        return
                    }
                    let decoded = await library.artwork.loadImage(forKey: artworkKey, targetPixelSize: targetPixels)
                    if !Task.isCancelled {
                        loaded = decoded.map { (key: currentTaskKey, image: $0) }
                    }
                    return
                }
                if let remoteArtworkURL {
                    if let cached = CloudThumbnailCache.shared.cachedImage(for: remoteArtworkURL) {
                        if loaded?.key != currentTaskKey || loaded?.image !== cached {
                            loaded = (key: currentTaskKey, image: cached)
                        }
                        return
                    }
                    loaded = nil
                    let decoded = await CloudThumbnailCache.shared.loadImage(from: remoteArtworkURL)
                    if !Task.isCancelled {
                        loaded = decoded.map { (key: currentTaskKey, image: $0) }
                    }
                    return
                }
                loaded = nil
            }
    }
}

struct TrackRow: View {
    let track: Track
    var subtitle: String?

    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(\.themeManager) private var themeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isCurrent = player.currentTrack?.id == track.id
        HStack(spacing: 12) {
            ArtworkView(artworkKey: track.artworkKey, remoteArtworkURL: track.remoteArtworkURL, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .foregroundStyle(isCurrent ? themeManager.accentColor : .primary)
                    .lineLimit(1)
                Text(subtitle ?? L10n.displayArtist(track.artist))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isCurrent {
                Image(systemName: player.isPlaying ? "waveform" : "pause.fill")
                    .foregroundStyle(themeManager.accentColor)
                    .symbolEffect(.variableColor.iterative, isActive: player.isPlaying && !reduceMotion)
            }
            Text(formatTime(track.duration))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .contentShape(Rectangle())
        .opacity(library.isAvailable(track) ? 1 : 0.4)
    }
}

enum TrackRowSurface {
    static let hoverOpacity: Double = 0.05
    static let pressedOpacity: Double = 0.11
    static let activeOpacity: Double = 0.12
    static let activePressedOpacity: Double = 0.22
    static let dropTargetOpacity: Double = 0.20
    static let pressedScale: CGFloat = 0.992
    static let tapFlashHoldNanoseconds: UInt64 = 120_000_000

    static func backgroundOpacity(
        isDropTargeted: Bool = false,
        isPressedOrFlashing: Bool = false,
        isActive: Bool = false,
        isHovered: Bool = false
    ) -> Double {
        if isDropTargeted { return dropTargetOpacity }
        if isPressedOrFlashing { return isActive ? activePressedOpacity : pressedOpacity }
        if isActive { return activeOpacity }
        if isHovered { return hoverOpacity }
        return 0
    }

    static func usesAccentTint(
        isDropTargeted: Bool = false,
        isActive: Bool = false
    ) -> Bool {
        isDropTargeted || isActive
    }

    /// Visually identical to `Color.clear` (`0.001 * 255 < 0.5`, i.e. 0/255 in 8-bit sRGB),
    /// while keeping Mac Catalyst scroll-wheel hit-testing active over transparent list rows
    /// even inside newly pushed navigation views before window-level probes re-run.
    static var transparentRowBackground: Color {
        #if targetEnvironment(macCatalyst)
        Color.primary.opacity(0.001)
        #else
        .clear
        #endif
    }

    static func backgroundColor(
        accentColor: Color,
        isDropTargeted: Bool = false,
        isPressedOrFlashing: Bool = false,
        isActive: Bool = false,
        isHovered: Bool = false
    ) -> Color {
        let opacity = backgroundOpacity(
            isDropTargeted: isDropTargeted,
            isPressedOrFlashing: isPressedOrFlashing,
            isActive: isActive,
            isHovered: isHovered
        )
        guard opacity > 0 else { return transparentRowBackground }
        return usesAccentTint(isDropTargeted: isDropTargeted, isActive: isActive)
            ? accentColor.opacity(opacity)
            : Color.primary.opacity(opacity)
    }

    static func contentScale(isPressed: Bool, reduceMotion: Bool) -> CGFloat {
        (!reduceMotion && isPressed) ? pressedScale : 1.0
    }

    @ViewBuilder
    static func rowBackgroundView(
        accentColor: Color,
        isDropTargeted: Bool = false,
        isPressedOrFlashing: Bool = false,
        isActive: Bool = false,
        isHovered: Bool = false
    ) -> some View {
        backgroundColor(
            accentColor: accentColor,
            isDropTargeted: isDropTargeted,
            isPressedOrFlashing: isPressedOrFlashing,
            isActive: isActive,
            isHovered: isHovered
        )
    }
}

/// Prevents SwiftUI plain `List` inside `NavigationSplitView(.balanced)` from
/// bleeding into the leading sidebar safe area, which triggers a UIKit
/// `UISwipeActionDynamicPullView` bug where `safeAreaInsets.left` is counted
/// both in `cell.contentView` and in `openThreshold`.
struct SplitViewLeadingSwipeFixModifier: ViewModifier {
    @Environment(\.isInSplitViewDetail) private var isInSplitViewDetail

    func body(content: Content) -> some View {
        content.padding(.leading, isInSplitViewDetail ? 0.5 : 0)
    }
}

extension View {
    func preventSplitViewLeadingSwipeGap() -> some View {
        modifier(SplitViewLeadingSwipeFixModifier())
    }
}

struct TrackRowPressButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    let onPressedChange: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(TrackRowSurface.contentScale(isPressed: configuration.isPressed, reduceMotion: reduceMotion))
            .animation(
                configuration.isPressed ? nil : MusicoMotion.microInteraction(reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
            .onChange(of: configuration.isPressed) { _, pressed in
                onPressedChange(pressed)
            }
    }
}

struct InteractiveTrackListRow<Content: View>: View {
    var isActive: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @Environment(\.themeManager) private var themeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isPressed = false
    @State private var isTapFlashing = false
    @State private var tapFlashToken = 0

    var body: some View {
        Button {
            triggerTapFlash()
            action()
        } label: {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(TrackRowPressButtonStyle(reduceMotion: reduceMotion) { isPressed = $0 })
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .listRowBackground(
            TrackRowSurface.rowBackgroundView(
                accentColor: themeManager.accentColor,
                isPressedOrFlashing: isPressed || isTapFlashing,
                isActive: isActive,
                isHovered: isHovered
            )
        )
    }

    private func triggerTapFlash() {
        let nextToken = tapFlashToken + 1
        tapFlashToken = nextToken
        isTapFlashing = true
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .nanoseconds(Int(TrackRowSurface.tapFlashHoldNanoseconds))
        ) {
            guard tapFlashToken == nextToken else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isTapFlashing = false
            }
        }
    }
}

/// Rows for a list of songs. Tapping one plays the whole list from that song.
struct TrackRows: View {
    let tracks: [Track]
    /// The list to play when `tracks` is only the start of a longer one.
    var queue: [Track]?
    var queueName: String? = nil
    var subtitle: ((Track) -> String)?
    var onTap: ((Int, Track) -> Void)?
    var isSelecting: Bool = false
    var selectedIDs: Binding<Set<String>>? = nil

    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(DeleteItemPrompt.self) private var deletePrompt: DeleteItemPrompt?
    @Environment(\.lyricsStore) private var lyricsStore
    @Environment(\.themeManager) private var themeManager
    @Environment(\.toastManager) private var toastManager

    var body: some View {
        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
            let isSelected = selectedIDs?.wrappedValue.contains(track.id) == true
            InteractiveTrackListRow(isDisabled: !isSelecting && !library.isAvailable(track)) {
                if isSelecting {
                    guard !track.isEphemeral, let selectedIDs else { return }
                    if selectedIDs.wrappedValue.contains(track.id) {
                        selectedIDs.wrappedValue.remove(track.id)
                    } else {
                        selectedIDs.wrappedValue.insert(track.id)
                    }
                } else if let onTap {
                    onTap(index, track)
                } else if let queueName {
                    player.playInNamedQueue((queue ?? tracks).map(\.id), name: queueName, startAt: index)
                } else {
                    player.play((queue ?? tracks).map(\.id), startAt: index)
                }
            } content: {
                HStack(spacing: 10) {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? themeManager.accentColor : Color.secondary)
                    }
                    TrackRow(track: track, subtitle: subtitle?(track))
                }
            }
            .contextMenu {
                if !isSelecting {
                    TrackMenuItems(ids: [track.id], favouriteID: track.isEphemeral ? nil : track.id)
                }
            }
            #if !targetEnvironment(macCatalyst)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if !isSelecting && library.isAvailable(track) {
                    Button {
                        player.playNext([track.id])
                        toastManager.show(L10n.tr("Playing next"), systemImage: "text.line.first.and.arrowtriangle.forward")
                    } label: {
                        Label(L10n.tr("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward")
                    }
                    .tint(themeManager.accentColor)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !isSelecting && !track.isEphemeral {
                    Button {
                        deletePrompt?.confirmTrack(track, library: library, lyricsStore: lyricsStore)
                    } label: {
                        Label(L10n.tr("Delete"), systemImage: "trash")
                    }
                    .tint(.red)
                }
            }
            #endif
        }
    }
}

struct ReorderableTrackRow: View {
    let track: Track
    let index: Int
    let scopeID: String
    var subtitle: String? = nil
    var trackNumber: Int? = nil
    var isActive: Bool = false
    var isAvailable: Bool = true
    let onTap: () -> Void
    let onMove: (Int, Int) -> Void
    var onRemove: (() -> Void)? = nil
    var removeHelp: String? = nil
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var onToggleSelect: (() -> Void)? = nil

    @Environment(\.themeManager) private var themeManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if !targetEnvironment(macCatalyst)
    @Environment(\.editMode) private var editMode
    #endif
    @State private var isDropTargeted = false
    @State private var isRowHovered = false
    @State private var isRemoveHovered = false
    @State private var isPressed = false
    @State private var isTapFlashing = false
    @State private var tapFlashToken = 0
    @State private var dropFeedbackTrigger = 0

    var body: some View {
        #if !targetEnvironment(macCatalyst)
        let isEditing = editMode?.wrappedValue.isEditing == true
        #else
        let isEditing = false
        #endif

        HStack(spacing: 8) {
            Button {
                triggerTapFlash()
                if isSelecting {
                    onToggleSelect?()
                } else {
                    onTap()
                }
            } label: {
                HStack(spacing: 10) {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? themeManager.accentColor : Color.secondary)
                    }
                    if let trackNumber {
                        Text("\(trackNumber)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(isActive ? themeManager.accentColor : .secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 26, alignment: .trailing)
                            .layoutPriority(1)
                    }
                    TrackRow(track: track, subtitle: subtitle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(TrackRowPressButtonStyle(reduceMotion: reduceMotion) { isPressed = $0 })
            .disabled(!isSelecting && !isAvailable)

            if let onRemove, !isEditing, !isSelecting {
                let helpLabel = removeHelp ?? L10n.tr("Remove")
                Button {
                    onRemove()
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.subheadline)
                        .foregroundStyle(isRemoveHovered ? Color.red : Color.secondary)
                        .frame(width: 26, height: 26)
                        .background(
                            isRemoveHovered ? Color.red.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .onHover { isRemoveHovered = $0 }
                .help(helpLabel)
                .accessibilityLabel(helpLabel)
                #if targetEnvironment(macCatalyst)
                .opacity(isRowHovered ? 1 : 0)
                .allowsHitTesting(isRowHovered)
                #endif
            }

            if !isSelecting {
                #if targetEnvironment(macCatalyst)
                Image(systemName: "line.3.horizontal")
                    .font(.body)
                    .foregroundStyle(.tertiary)
                    .frame(width: 28, height: 36)
                    .contentShape(Rectangle())
                    .accessibilityLabel(L10n.tr("Reorder %@", track.title))
                    .draggable("\(scopeID):\(index)") {
                        Text(track.title)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                #else
                if !isEditing {
                    Image(systemName: "line.3.horizontal")
                        .font(.body)
                        .foregroundStyle(.tertiary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                        .overlay {
                            IOSListReorderHandleOverlay()
                        }
                        .accessibilityLabel(L10n.tr("Reorder %@", track.title))
                }
                #endif
            }
        }
        .onHover { isRowHovered = $0 }
        .listRowBackground(
            TrackRowSurface.rowBackgroundView(
                accentColor: themeManager.accentColor,
                isDropTargeted: isDropTargeted,
                isPressedOrFlashing: isPressed || isTapFlashing,
                isActive: isActive,
                isHovered: isRowHovered
            )
        )
        #if targetEnvironment(macCatalyst)
        .dropDestination(for: String.self) { items, _ in
            guard let payload = items.first,
                  let sourceIndex = Self.parseSourceIndex(payload, scopeID: scopeID),
                  sourceIndex != index else {
                return false
            }
            let destination = sourceIndex < index ? index + 1 : index
            dropFeedbackTrigger += 1
            onMove(sourceIndex, destination)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        #endif
    }

    private func triggerTapFlash() {
        let nextToken = tapFlashToken + 1
        tapFlashToken = nextToken
        isTapFlashing = true
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .nanoseconds(Int(TrackRowSurface.tapFlashHoldNanoseconds))
        ) {
            guard tapFlashToken == nextToken else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isTapFlashing = false
            }
        }
    }

    static func parseSourceIndex(_ payload: String, scopeID: String) -> Int? {
        let prefix = "\(scopeID):"
        guard payload.hasPrefix(prefix) else { return nil }
        return Int(payload.dropFirst(prefix.count))
    }
}

/// Toolbar menu icon label that explicitly tracks the resolved global text color
/// so macOS Catalyst / iOS 26 Liquid Glass toolbar menus match sibling toolbar buttons.
struct ToolbarMenuIcon: View {
    let title: String
    let systemImage: String

    @Environment(\.themeManager) private var themeManager

    var body: some View {
        Image(systemName: systemImage)
            .foregroundStyle(themeManager.toolbarForegroundColor)
            .accessibilityLabel(title)
    }
}

struct TrackSortMenu: View {
    let selection: TrackSortOrder
    let onSelect: (TrackSortOrder) -> Void

    @Environment(\.themeManager) private var themeManager

    var body: some View {
        Menu {
            ForEach(TrackSortOrder.allCases) { order in
                Button {
                    onSelect(order)
                } label: {
                    if selection == order {
                        Label(order.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(order.localizedTitle)
                    }
                }
            }
        } label: {
            ToolbarMenuIcon(title: L10n.tr("Sort"), systemImage: "arrow.up.arrow.down")
        }
        .tint(themeManager.toolbarForegroundColor)
        .help(L10n.tr("Sort"))
    }
}

/// A request to name a new playlist. A menu closes as soon as an item is chosen, so the name
/// prompt is shown by `NewPlaylistAlert` instead of by the menu; the menu item leaves here what
/// to do with the name.
@MainActor @Observable
final class NewPlaylistPrompt {
    var create: ((String) -> Void)?
    var songCount: Int?
}

/// Hosts the "New Playlist" name prompt for the menus inside it. Applied once per presentation
/// (the tabs, and each sheet), because a prompt cannot appear from underneath a sheet.
///
/// It must not read stores from the environment: on the Mac, a view that presents from the
/// root of a sheet over another sheet is first evaluated with an empty environment, and reading
/// a store there stops the app.
struct NewPlaylistAlert: ViewModifier {
    @Environment(\.themeManager) private var themeManager
    @State private var prompt = NewPlaylistPrompt()

    func body(content: Content) -> some View {
        content
            .environment(prompt)
            .sheet(
                isPresented: Binding(
                    get: { prompt.create != nil },
                    set: {
                        if !$0 {
                            prompt.create = nil
                            prompt.songCount = nil
                        }
                    }
                )
            ) {
                NamePromptSheet(
                    title: L10n.tr("New Playlist"),
                    subtitle: L10n.tr("Give your playlist a name."),
                    placeholder: L10n.tr("Playlist name"),
                    confirmLabel: L10n.tr("Create"),
                    systemImage: "music.note.list",
                    badgeText: prompt.songCount.flatMap { $0 > 0 ? L10n.tr("Includes %@", L10n.songCount($0)) : nil }
                ) { trimmed in
                    let create = prompt.create
                    prompt.create = nil
                    prompt.songCount = nil
                    create?(trimmed)
                }
                .environment(\.locale, LanguageManager.shared.effectiveLocale)
                .applyTheme(themeManager)
            }
    }
}

/// Compact modal sheet for creating or renaming a playlist or queue, styled to match Musico's
/// native card & material language without depending on environment stores.
struct NamePromptSheet: View {
    let title: String
    let subtitle: String
    let placeholder: String
    let confirmLabel: String
    let systemImage: String
    var badgeText: String? = nil
    let onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @State private var text: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        subtitle: String,
        placeholder: String,
        confirmLabel: String,
        systemImage: String,
        badgeText: String? = nil,
        initialName: String = "",
        onConfirm: @escaping (String) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.placeholder = placeholder
        self.confirmLabel = confirmLabel
        self.systemImage = systemImage
        self.badgeText = badgeText
        self.onConfirm = onConfirm
        _text = State(initialValue: initialName)
    }

    private var trimmed: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 14) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [themeManager.accentColor.opacity(0.22), themeManager.accentColor.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 48, height: 48)
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(themeManager.accentColor.opacity(0.20), lineWidth: 0.75)
                    }
                    .overlay {
                        Image(systemName: systemImage)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(themeManager.accentColor)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title3.weight(.semibold))
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let badgeText, !badgeText.isEmpty {
                        Text(badgeText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(themeManager.accentColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(themeManager.accentColor.opacity(0.12), in: Capsule())
                            .padding(.top, 2)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($isFocused)
                    .submitLabel(.done)
                    .onSubmit { submit() }

                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(L10n.tr("Clear Filter"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isFocused ? themeManager.accentColor : Color.primary.opacity(0.12),
                        lineWidth: isFocused ? 1.5 : 0.75
                    )
            }
            .task {
                try? await Task.sleep(for: .milliseconds(120))
                isFocused = true
            }

            HStack(spacing: 10) {
                Spacer()
                Button(role: .cancel) {
                    dismiss()
                } label: {
                    Text(L10n.tr("Cancel"))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button {
                    submit()
                } label: {
                    Text(confirmLabel)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(themeManager.prominentAccentForegroundColor)
                }
                .buttonStyle(.borderedProminent)
                .tint(themeManager.accentColor)
                .foregroundStyle(themeManager.prominentAccentForegroundColor)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        #if targetEnvironment(macCatalyst)
        .frame(minWidth: 380, idealWidth: 420, maxWidth: 460)
        .presentationDragIndicator(.hidden)
        #endif
        .presentationCornerRadius(18)
        .environment(\.locale, languageManager.effectiveLocale)

        if #available(iOS 18.0, macCatalyst 18.0, *) {
            content.presentationSizing(.fitted)
        } else {
            content.presentationDetents([.height(230)])
        }
    }

    private func submit() {
        let value = trimmed
        guard !value.isEmpty else { return }
        onConfirm(value)
        dismiss()
    }
}

/// Shared actions for a song or a group of songs (album, artist, folder, playlist).
struct TrackMenuItems: View {
    let ids: [String]
    var favouriteID: String?

    @Environment(LibraryStore.self) private var library
    @Environment(QueueStore.self) private var queues
    @Environment(PlayerController.self) private var player
    @Environment(PlayHistoryStore.self) private var history: PlayHistoryStore?
    @Environment(NewPlaylistPrompt.self) private var newPlaylist
    @Environment(CloudExportPrompt.self) private var cloudExport
    @Environment(SongInfoPrompt.self) private var songInfo
    @Environment(DeleteItemPrompt.self) private var deletePrompt: DeleteItemPrompt?
    @Environment(\.appNavigation) private var navigation
    @Environment(\.extensionStore) private var extensionStore
    @Environment(\.lyricsStore) private var lyricsStore
    @Environment(\.toastManager) private var toastManager
    @State private var favouriteFeedbackTrigger = 0

    private var hasEphemeralTrack: Bool {
        ids.contains { library.track($0)?.isEphemeral == true || $0.hasPrefix(Track.ephemeralIDPrefix) }
    }

    private func canSaveCloudTrack(_ track: Track) -> Bool {
        guard track.isCloud else { return false }
        if track.isEphemeral, let extID = track.ephemeralExtensionID {
            return extensionStore.extension(forID: extID)?.manifest.capabilities.contains(.stream) ?? false
        }
        return true
    }

    var body: some View {
        Button(L10n.tr("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") {
            player.playNext(ids)
            toastManager.show(L10n.tr("Playing next"), systemImage: "text.line.first.and.arrowtriangle.forward")
        }
        Button(L10n.tr("Add to Queue"), systemImage: "text.append") {
            player.addToQueue(ids, queue: nil)
            toastManager.show(L10n.tr("Added to queue"), systemImage: "text.append")
        }
        if queues.queues.count > 1 {
            Menu(L10n.tr("Add to Another Queue"), systemImage: "rectangle.stack.badge.plus") {
                ForEach(queues.queues.filter { $0.id != queues.viewedQueueID }) { queue in
                    Button(L10n.displayQueueName(queue.name)) {
                        player.addToQueue(ids, queue: queue.id)
                        toastManager.show(L10n.tr("Added to queue"), systemImage: "text.append")
                    }
                }
            }
        }
        Button(L10n.tr("Play in New Queue"), systemImage: "plus.rectangle.on.rectangle") { player.playInNewQueue(ids) }
        if !hasEphemeralTrack {
            if ids.count == 1, let trackID = ids.first, library.track(trackID) != nil {
                Button(L10n.tr("Song Info"), systemImage: "info.circle") {
                    songInfo.show(trackID, library: library, history: history, navigation: navigation)
                }
            }
            Divider()
            Menu(L10n.tr("Add to Playlist"), systemImage: "music.note.list") {
                ForEach(library.playlists) { playlist in
                    Button(playlist.name) {
                        library.add(ids, toPlaylist: playlist.id)
                        toastManager.show(L10n.tr("Added to playlist"), systemImage: "music.note.list")
                    }
                }
                Button(L10n.tr("New Playlist…"), systemImage: "plus") {
                    newPlaylist.songCount = ids.count
                    newPlaylist.create = { [library, ids, toastManager] name in
                        library.add(ids, toPlaylist: library.createPlaylist(name: name))
                        toastManager.show(L10n.tr("Added to playlist"), systemImage: "music.note.list")
                    }
                }
            }
            if let favouriteID {
                let isFavourite = library.isFavourite(favouriteID)
                Button(isFavourite ? L10n.tr("Remove from Favourites") : L10n.tr("Add to Favourites"), systemImage: isFavourite ? "heart.slash" : "heart") {
                    library.toggleFavourite(favouriteID)
                    favouriteFeedbackTrigger += 1
                }
                #if !targetEnvironment(macCatalyst)
                .sensoryFeedback(.impact(weight: .light), trigger: favouriteFeedbackTrigger)
                #endif
            }
        }
        if ids.count == 1, let trackID = ids.first, let track = library.track(trackID), canSaveCloudTrack(track) {
            Divider()
            Button(L10n.tr("Save to Local Folder…"), systemImage: "square.and.arrow.down") {
                let root = library.root(track.rootID)
                cloudExport.request = CloudExportPrompt.Request(
                    track: track,
                    root: root,
                    metadataOverride: library.metadataOverrides[track.id],
                    artworkCache: library.artwork
                ) { [library] savedURL in
                    if library.containsLocalURL(savedURL) {
                        await library.rescan()
                    }
                }
            }
        }
        if ids.count == 1, let trackID = ids.first, let track = library.track(trackID), !track.isEphemeral {
            Divider()
            Button(
                track.isCloud ? L10n.tr("Remove from Library…") : L10n.tr("Delete…"),
                systemImage: "trash",
                role: .destructive
            ) {
                deletePrompt?.confirmTrack(track, library: library, lyricsStore: lyricsStore)
            }
        }
    }
}

/// "Play" and "Shuffle" buttons shown at the top of a collection.
struct PlayShuffleButtons: View {
    static let desktopButtonWidth: CGFloat = 140

    static func usesCompactWidth(compactWidth: Bool, isMacCatalyst: Bool) -> Bool {
        isMacCatalyst || !compactWidth
    }

    let ids: [String]
    var queueName: String? = nil
    @Environment(PlayerController.self) private var player
    @Environment(QueueStore.self) private var queues
    @Environment(\.themeManager) private var themeManager
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var usesCompactWidth: Bool {
        #if targetEnvironment(macCatalyst)
        return Self.usesCompactWidth(compactWidth: sizeClass == .compact, isMacCatalyst: true)
        #else
        return Self.usesCompactWidth(compactWidth: sizeClass == .compact, isMacCatalyst: false)
        #endif
    }

    var body: some View {
        Group {
            if #available(iOS 26.0, macCatalyst 26.0, *) {
                HStack(spacing: 12) {
                    playButton
                        .buttonStyle(.glassProminent)
                        .tint(themeManager.accentColor)
                        .foregroundStyle(themeManager.prominentAccentForegroundColor)
                    shuffleButton
                        .buttonStyle(.glass)
                    if usesCompactWidth {
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    playButton
                        .buttonStyle(.borderedProminent)
                        .tint(themeManager.accentColor)
                        .foregroundStyle(themeManager.prominentAccentForegroundColor)
                    shuffleButton
                        .buttonStyle(.bordered)
                    if usesCompactWidth {
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .disabled(ids.isEmpty)
        .listRowSeparator(.hidden)
        .listRowBackground(TrackRowSurface.transparentRowBackground)
    }

    private var playButton: some View {
        Button {
            if let queueName {
                player.playInNamedQueue(ids, name: queueName, startAt: 0, shuffle: false)
            } else {
                if queues.active.shuffle { player.toggleShuffle() }
                player.play(ids, startAt: 0)
            }
        } label: {
            buttonLabel(
                title: L10n.tr("Play"),
                systemImage: "play.fill",
                foregroundColor: themeManager.prominentAccentForegroundColor
            )
        }
    }

    private var shuffleButton: some View {
        Button {
            let startIndex = Int.random(in: 0..<max(ids.count, 1))
            if let queueName {
                player.playInNamedQueue(ids, name: queueName, startAt: startIndex, shuffle: true)
            } else {
                if !queues.active.shuffle { player.toggleShuffle() }
                player.play(ids, startAt: startIndex)
            }
        } label: {
            buttonLabel(title: L10n.tr("Shuffle"), systemImage: "shuffle")
        }
    }

    @ViewBuilder
    private func buttonLabel(title: String, systemImage: String, foregroundColor: Color? = nil) -> some View {
        let base = HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)

        let content = Group {
            if let foregroundColor {
                base.foregroundStyle(foregroundColor)
            } else {
                base
            }
        }

        if usesCompactWidth {
            content.frame(minWidth: 0, maxWidth: Self.desktopButtonWidth)
        } else {
            content.frame(maxWidth: .infinity)
        }
    }
}
