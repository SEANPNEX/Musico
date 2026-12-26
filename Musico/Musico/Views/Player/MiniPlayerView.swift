import SwiftUI

struct MiniPlayerView: View {
    /// Approximate height, used to keep list content clear of it.
    static let height: CGFloat = 60
    /// Minimum mini-player width to show Shuffle & Repeat alongside Previous/Play/Next and action buttons on macOS.
    static let extendedTransportMinWidth: CGFloat = 520

    static func showsExtendedTransport(forWidth width: CGFloat) -> Bool {
        width >= extendedTransportMinWidth
    }

    var isGlassAccessory: Bool = false
    var isLyricsActive: Bool = false
    var onLyrics: (() -> Void)? = nil
    var isQueueActive: Bool = false
    var onQueue: (() -> Void)? = nil
    let onOpen: () -> Void

    @Environment(PlayerController.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if targetEnvironment(macCatalyst)
    @Environment(QueueStore.self) private var queues
    @Environment(\.themeManager) private var themeManager
    @Environment(\.openWindow) private var openWindow
    @State private var barWidth: CGFloat = 0
    @State private var isTrackHovered = false
    @State private var isMoreHovered = false
    #endif

    var body: some View {
        if let track = player.currentTrack {
            let buttonSize: CGFloat = isGlassAccessory ? 36 : 44
            Group {
                if isGlassAccessory {
                    platformRow(track: track, buttonSize: buttonSize)
                } else {
                    VStack(spacing: 0) {
                        MiniPlayerProgressBar()
                        platformRow(track: track, buttonSize: buttonSize)
                    }
                    .background {
                        #if targetEnvironment(macCatalyst)
                        if !themeManager.isWindowTranslucent && themeManager.activeBackgroundColor == nil {
                            Rectangle().fill(.bar)
                        }
                        #else
                        Rectangle().fill(.bar)
                        #endif
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func platformRow(track: Track, buttonSize: CGFloat) -> some View {
        #if targetEnvironment(macCatalyst)
        macRow(track: track)
        #else
        iosRow(track: track, buttonSize: buttonSize)
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private func macRow(track: Track) -> some View {
        let queue = queues.active
        let extended = Self.showsExtendedTransport(forWidth: barWidth)
        return HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 10) {
                    ArtworkView(
                        artworkKey: track.artworkKey,
                        remoteArtworkURL: track.remoteArtworkURL,
                        size: isGlassAccessory ? 34 : 40
                    )
                    .id(track.id)
                    .transition(.opacity)
                    .animation(MusicoMotion.contentChange(reduceMotion: reduceMotion), value: track.id)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .contentTransition(.opacity)
                        Text(L10n.displayArtist(track.artist))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                    }
                    .animation(MusicoMotion.contentChange(reduceMotion: reduceMotion), value: track.id)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(isTrackHovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isTrackHovered = $0 }
            .animation(MusicoMotion.microInteraction(reduceMotion: reduceMotion), value: isTrackHovered)
            .accessibilityLabel(L10n.tr("Open Now Playing"))
            .contextMenu {
                TrackMenuItems(ids: [track.id], favouriteID: track.isEphemeral ? nil : track.id)
            }

            HStack(spacing: 2) {
                if extended {
                    DockIconButton(
                        title: L10n.tr("Shuffle"),
                        systemImage: "shuffle",
                        font: .footnote,
                        foreground: queue.shuffle ? themeManager.accentColor : .secondary,
                        width: 26,
                        height: 28
                    ) {
                        withAnimation(MusicoMotion.symbolToggle(reduceMotion: reduceMotion)) { player.toggleShuffle() }
                    }
                }

                DockIconButton(
                    title: L10n.tr("Previous"),
                    systemImage: "backward.fill",
                    font: .subheadline,
                    foreground: .primary,
                    width: 28,
                    height: 28
                ) {
                    player.previous()
                }

                if player.isBuffering {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 32, height: 28)
                } else {
                    DockIconButton(
                        title: L10n.tr("Play or Pause"),
                        systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                        font: .body,
                        foreground: .primary,
                        width: 32,
                        height: 28
                    ) {
                        player.togglePlayPause()
                    }
                    .contentTransition(.symbolEffect(.replace))
                    .animation(MusicoMotion.symbolToggle(reduceMotion: reduceMotion), value: player.isPlaying)
                }

                DockIconButton(
                    title: L10n.tr("Next"),
                    systemImage: "forward.fill",
                    font: .subheadline,
                    foreground: .primary,
                    width: 28,
                    height: 28
                ) {
                    player.next()
                }

                if extended {
                    DockIconButton(
                        title: L10n.tr("Repeat"),
                        systemImage: queue.repeatMode == .one ? "repeat.1" : "repeat",
                        font: .footnote,
                        foreground: queue.repeatMode == .off ? .secondary : themeManager.accentColor,
                        width: 26,
                        height: 28
                    ) {
                        withAnimation(MusicoMotion.symbolToggle(reduceMotion: reduceMotion)) { player.cycleRepeat() }
                    }
                    .contentTransition(.symbolEffect(.replace))
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: 18)
                .padding(.horizontal, 2)
                .accessibilityHidden(true)

            let showSecondaryActions = barWidth <= 0 || barWidth >= 430
            HStack(spacing: 2) {
                if showSecondaryActions {
                    Menu {
                        TrackMenuItems(ids: [track.id], favouriteID: track.isEphemeral ? nil : track.id)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(
                                isMoreHovered ? Color.primary.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.borderless)
                    .onHover { isMoreHovered = $0 }
                    .animation(MusicoMotion.microInteraction(reduceMotion: reduceMotion), value: isMoreHovered)
                    .help(L10n.tr("Song options"))
                    .accessibilityLabel(L10n.tr("Song options"))
                }

                DockIconButton(
                    title: L10n.tr("Lyrics"),
                    systemImage: "quote.bubble",
                    font: .subheadline,
                    foreground: isLyricsActive ? themeManager.accentColor : .primary,
                    isSelected: isLyricsActive,
                    width: 28,
                    height: 28
                ) {
                    onLyrics?()
                }

                DockIconButton(
                    title: L10n.tr("Queue"),
                    systemImage: "list.bullet",
                    font: .subheadline,
                    foreground: isQueueActive ? themeManager.accentColor : .primary,
                    isSelected: isQueueActive,
                    width: 28,
                    height: 28
                ) {
                    onQueue?()
                }

                if showSecondaryActions {
                    DockIconButton(
                        title: L10n.tr("Mini Player"),
                        systemImage: "pip.enter",
                        font: .subheadline,
                        foreground: .secondary,
                        width: 28,
                        height: 28
                    ) {
                        openWindow(id: "mini-player")
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, isGlassAccessory ? 12 : 14)
        .padding(.vertical, isGlassAccessory ? 4 : 6)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
    }
    #endif

    private func iosRow(track: Track, buttonSize: CGFloat) -> some View {
        HStack(spacing: 12) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    ArtworkView(artworkKey: track.artworkKey, remoteArtworkURL: track.remoteArtworkURL, size: isGlassAccessory ? 34 : 40)
                        .id(track.id)
                        .transition(.opacity)
                        .animation(MusicoMotion.contentChange(reduceMotion: reduceMotion), value: track.id)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title).font(.subheadline.weight(.medium)).lineLimit(1)
                        Text(L10n.displayArtist(track.artist)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("Open Now Playing"))
            .contextMenu {
                TrackMenuItems(ids: [track.id], favouriteID: track.isEphemeral ? nil : track.id)
            }

            if player.isBuffering {
                ProgressView()
                    .frame(width: buttonSize, height: buttonSize)
            } else {
                Button(L10n.tr("Play or Pause"), systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    player.togglePlayPause()
                }
                .font(.title3)
                .buttonStyle(.plain)
                .contentTransition(.symbolEffect(.replace))
                .animation(MusicoMotion.symbolToggle(reduceMotion: reduceMotion), value: player.isPlaying)
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Rectangle())
            }
            Button(L10n.tr("Next"), systemImage: "forward.fill") { player.next() }
                .font(.title3)
                .buttonStyle(.plain)
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Rectangle())
        }
        .labelStyle(.iconOnly)
        .tint(.primary)
        .padding(.horizontal, isGlassAccessory ? 12 : 14)
        .padding(.vertical, isGlassAccessory ? 4 : 6)
    }
}

/// Isolated 4 Hz progress-bar leaf so `MiniPlayerView` does not re-evaluate on playback ticks.
private struct MiniPlayerProgressBar: View {
    @Environment(PlayerController.self) private var player

    var body: some View {
        let total = max(player.duration, 0.01)
        let current = min(max(player.currentTime, 0), total)
        ProgressView(value: current, total: total)
            .progressViewStyle(.linear)
            .scaleEffect(x: 1, y: 0.5, anchor: .top)
    }
}
