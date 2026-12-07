import SwiftUI

/// The queue page as a sheet over the player.
struct QueueSheet: View {
    @Environment(PlayerController.self) private var player: PlayerController?
    @Environment(LibraryStore.self) private var library: LibraryStore?
    @Environment(QueueStore.self) private var queues: QueueStore?
    @Environment(\.themeManager) private var themeManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let player, let library, let queues {
                QueuesContentView(
                    player: player,
                    library: library,
                    queues: queues,
                    embeddedInInspector: false,
                    onDone: { dismiss() }
                )
                .background { ThemeBackdropView() }
                .navigationBarTitleDisplayMode(.inline)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background { ThemeBackdropView() }
                    .navigationTitle(L10n.tr("Queues"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) { Button(L10n.tr("Done")) { dismiss() } }
                    }
            }
        }
        .applyTheme(themeManager)
        .modifier(NewPlaylistAlert())
        .modifier(CloudExportHostModifier())
        .modifier(SongInfoHostModifier())
        .modifier(DeleteConfirmHostModifier())
        .overlay(alignment: .bottom) {
            ToastOverlayView()
        }
    }
}

/// Pinned queue switcher header above an independently scrolling track list.
/// Shared across the Queues tab, `QueueSheet`, and the right-side inspector on iOS, iPadOS, and macOS Catalyst.
struct QueuesView: View {
    var embeddedInInspector: Bool = false
    var onDone: (() -> Void)? = nil

    @Environment(PlayerController.self) private var player: PlayerController?
    @Environment(LibraryStore.self) private var library: LibraryStore?
    @Environment(QueueStore.self) private var queues: QueueStore?

    var body: some View {
        if let player, let library, let queues {
            QueuesContentView(
                player: player,
                library: library,
                queues: queues,
                embeddedInInspector: embeddedInInspector,
                onDone: onDone
            )
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle(L10n.tr("Queues"))
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

private struct QueueTransparencyRefreshKey: Hashable {
    let embeddedInInspector: Bool
    let usesTransparentSurface: Bool
    let viewedQueueID: UUID
    let playingQueueID: UUID
    let isEmpty: Bool
    let currentTrackID: String?
}

private struct QueuesContentView: View {
    let player: PlayerController
    let library: LibraryStore
    let queues: QueueStore
    var embeddedInInspector: Bool = false
    var onDone: (() -> Void)? = nil

    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.toastManager) private var toastManager
    @Environment(\.isInSplitViewDetail) private var isInSplitViewDetail
    @State private var renaming: PlayQueue?
    @State private var clearingQueue: PlayQueue?
    @State private var showQueueSwitcher = false
    @State private var reorderFeedbackTrigger = 0
    @State private var deleteFeedbackTrigger = 0

    var body: some View {
        let canDeleteQueues = queues.queues.count > 1
        let viewed = queues.viewed
        VStack(spacing: 0) {
            pinnedQueueHeader(canDeleteQueues: canDeleteQueues, viewed: viewed)
            Divider()
            queueTrackList(viewed: viewed)
        }
        .background {
            containerBackground
            TransparentNavigationContainerApplier(
                isEnabled: usesTransparentSurface,
                refreshTrigger: QueueTransparencyRefreshKey(
                    embeddedInInspector: embeddedInInspector,
                    usesTransparentSurface: usesTransparentSurface,
                    viewedQueueID: queues.viewedQueueID,
                    playingQueueID: queues.playingQueueID,
                    isEmpty: viewed.trackIDs.isEmpty,
                    currentTrackID: player.currentTrack?.id
                )
            )
            .allowsHitTesting(false)
        }
        .navigationTitle(L10n.tr("Queues"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            #if !targetEnvironment(macCatalyst)
            ToolbarItem(placement: .topBarLeading) {
                EditButton()
                    .disabled(viewed.trackIDs.isEmpty)
            }
            #endif
            ToolbarItemGroup(placement: .topBarTrailing) {
                TrackSortMenu(selection: viewed.sortOrder ?? .custom) { order in
                    player.sortQueue(viewed.id, by: order)
                }
                .disabled(viewed.trackIDs.count < 2)

                Button(L10n.tr("Clear This Queue"), systemImage: "eraser") {
                    clearingQueue = viewed
                }
                .foregroundStyle(themeManager.toolbarForegroundColor)
                .disabled(viewed.trackIDs.isEmpty)
                .help(L10n.tr("Clear This Queue"))

                #if targetEnvironment(macCatalyst)
                if !embeddedInInspector {
                    Button(L10n.tr("Delete Queue"), systemImage: "trash", role: .destructive) {
                        deleteQueue(viewed)
                    }
                    .disabled(!canDeleteQueues)
                    .help(canDeleteQueues ? L10n.tr("Delete Queue") : L10n.tr("At least one queue is required"))
                }
                #endif

                if let onDone {
                    Button {
                        onDone()
                    } label: {
                        Text(L10n.tr("Done"))
                            .foregroundStyle(themeManager.toolbarForegroundColor)
                    }
                }
            }
        }
        .confirmationDialog(
            L10n.tr("Remove every song from “%@”?", clearingQueue.map { L10n.displayQueueName($0.name) } ?? ""),
            isPresented: Binding(get: { clearingQueue != nil }, set: { if !$0 { clearingQueue = nil } }),
            titleVisibility: .visible,
            presenting: clearingQueue
        ) { target in
            Button(L10n.tr("Clear Queue"), role: .destructive) {
                clearQueueWithUndo(target)
            }
            Button(L10n.tr("Cancel"), role: .cancel) {}
        }
        #if !targetEnvironment(macCatalyst)
        .sensoryFeedback(.impact(weight: .light), trigger: reorderFeedbackTrigger)
        .sensoryFeedback(.warning, trigger: deleteFeedbackTrigger)
        #endif
        .sheet(isPresented: $showQueueSwitcher) {
            QueueSwitcherSheet(
                player: player,
                library: library,
                queues: queues,
                onDeleteFeedback: { deleteFeedbackTrigger += 1 }
            )
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .environment(\.toastManager, toastManager)
            .applyTheme(themeManager)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $renaming) { queue in
            NamePromptSheet(
                title: L10n.tr("Rename Queue"),
                subtitle: L10n.tr("Choose a new name for this queue."),
                placeholder: L10n.tr("Queue name"),
                confirmLabel: L10n.tr("Rename"),
                systemImage: "list.bullet",
                initialName: queue.name
            ) { trimmed in
                queues.rename(queue.id, to: trimmed)
            }
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
        }
    }

    private var usesTransparentSurface: Bool {
        themeManager.hasCustomBackdrop || embeddedInInspector
    }

    private var containerBackground: Color {
        usesTransparentSurface ? .clear : Color(.systemBackground)
    }

    private var headerCardBackground: Color {
        if usesTransparentSurface {
            return Color(.secondarySystemGroupedBackground).opacity(0.62)
        }
        return Color(.secondarySystemGroupedBackground)
    }

    // MARK: - Pinned Header

    @ViewBuilder
    private func pinnedQueueHeader(canDeleteQueues: Bool, viewed: PlayQueue) -> some View {
        let isViewingPlayingQueue = viewed.id == queues.playingQueueID
        let isAudioPlaying = player.isPlaying || player.isBuffering

        VStack(spacing: 8) {
            // 1. Horizontal scrollable queue chip strip + pinned '+' button.
            HStack(spacing: 8) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(queues.queues) { queue in
                                let isViewedChip = queue.id == viewed.id
                                let isPlayingChip = queue.id == queues.playingQueueID
                                QueueChipView(
                                    queue: queue,
                                    isViewed: isViewedChip,
                                    isPlayingQueue: isPlayingChip,
                                    isAudioPlaying: isAudioPlaying,
                                    usesTransparentSurface: usesTransparentSurface,
                                    canDelete: canDeleteQueues,
                                    onSelect: { queues.selectViewedQueue(queue.id) },
                                    onRename: { renaming = queue },
                                    onClear: { clearingQueue = queue },
                                    onDelete: { deleteQueue(queue) }
                                )
                                .id(queue.id)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 4)
                        .padding(.vertical, 2)
                    }
                    .onChange(of: queues.viewedQueueID) { _, newID in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }

                Button {
                    createAndSelectQueue()
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(themeManager.accentColor)
                        .frame(width: 30, height: 30)
                        .background(themeManager.accentColor.opacity(0.14), in: Circle())
                        .overlay {
                            Circle()
                                .strokeBorder(themeManager.accentColor.opacity(0.28), lineWidth: 0.75)
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 14)
                .help(L10n.tr("New Queue"))
                .accessibilityLabel(L10n.tr("New Queue"))
                .accessibilityIdentifier("queues.newQueueButton")
            }

            // 2. Compact current-queue control card.
            HStack(spacing: 8) {
                Button {
                    showQueueSwitcher = true
                } label: {
                    HStack(spacing: 8) {
                        if isViewingPlayingQueue {
                            Image(systemName: isAudioPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(themeManager.accentColor)
                                .accessibilityLabel(L10n.tr("Playing"))
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            MarqueeText(
                                text: L10n.displayQueueName(viewed.name),
                                font: .subheadline.weight(.semibold),
                                alignment: .leading
                            )
                            QueueSummary(queue: viewed, isPlayingQueue: isViewingPlayingQueue, player: player, library: library)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Text("\(queues.queues.count)")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(themeManager.accentColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(themeManager.accentColor.opacity(0.14), in: Capsule())
                            .layoutPriority(1)

                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queues.switcherButton")
                .accessibilityLabel(L10n.tr("Switch Queue"))
                .help(L10n.tr("Switch Queue"))

                Rectangle()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: 0.5, height: 22)

                Menu {
                    Button(L10n.tr("Manage Queues"), systemImage: "list.bullet.rectangle") {
                        showQueueSwitcher = true
                    }
                    Button(L10n.tr("New Queue"), systemImage: "plus") {
                        createAndSelectQueue()
                    }
                    Divider()
                    Button(L10n.tr("Rename…"), systemImage: "pencil") {
                        renaming = viewed
                    }
                    if !viewed.trackIDs.isEmpty {
                        Button(L10n.tr("Clear Queue"), systemImage: "eraser", role: .destructive) {
                            clearingQueue = viewed
                        }
                    }
                    if canDeleteQueues {
                        Button(L10n.tr("Delete Queue"), systemImage: "trash", role: .destructive) {
                            deleteQueue(viewed)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .padding(.trailing, 6)
                .accessibilityLabel(L10n.tr("Queue Actions"))
                .accessibilityIdentifier("queues.actionsMenu")
                .help(L10n.tr("Queue Actions"))
            }
            .background(headerCardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 14)
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(usesTransparentSurface ? Color.clear : Color(.systemBackground))
    }

    // MARK: - Independently Scrolling Track List

    private static let splitViewTrackRowInsets = EdgeInsets(top: 15, leading: 20, bottom: 15, trailing: 20)

    @ViewBuilder
    private func queueTrackList(viewed: PlayQueue) -> some View {
        let isViewingPlayingQueue = viewed.id == queues.playingQueueID

        if viewed.trackIDs.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 32, weight: .light))
                    .foregroundStyle(.secondary)
                Text(L10n.tr("This queue is empty. Tap a song in your library to fill it."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(containerBackground)
        } else {
            List {
                // A song can be queued more than once, so rows are identified by position.
                ForEach(Array(viewed.trackIDs.enumerated()), id: \.offset) { index, id in
                    let isRowActive = isViewingPlayingQueue && index == viewed.currentIndex
                    Group {
                        if let track = library.track(id) {
                            ReorderableTrackRow(
                                track: track,
                                index: index,
                                scopeID: "queue-\(viewed.id.uuidString)",
                                isActive: isRowActive,
                                onTap: { player.playTrack(inQueue: viewed.id, at: index) },
                                onMove: { from, to in
                                    reorderFeedbackTrigger += 1
                                    player.moveInQueue(from: IndexSet(integer: from), to: to, inQueue: viewed.id)
                                },
                                onRemove: { removeQueueTrack(at: index, inQueue: viewed.id) },
                                removeHelp: L10n.tr("Remove from Queue")
                            )
                        } else {
                            InteractiveTrackListRow(isActive: isRowActive) {
                                player.playTrack(inQueue: viewed.id, at: index)
                            } content: {
                                Text(L10n.tr("Missing song"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowInsets(isInSplitViewDetail && !embeddedInInspector ? Self.splitViewTrackRowInsets : nil)
                    .contextMenu {
                        let isEphemeral = library.track(id)?.isEphemeral == true || id.hasPrefix(Track.ephemeralIDPrefix)
                        TrackMenuItems(ids: [id], favouriteID: isEphemeral ? nil : id)
                        Divider()
                        Button(L10n.tr("Remove from Queue"), systemImage: "minus.circle", role: .destructive) {
                            removeQueueTrack(at: index, inQueue: viewed.id)
                        }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: true) {
                        if let track = library.track(id), library.isAvailable(track) {
                            Button {
                                player.playNext([track.id])
                                toastManager.show(L10n.tr("Playing next"), systemImage: "text.line.first.and.arrowtriangle.forward")
                            } label: {
                                Label(L10n.tr("Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward")
                            }
                            .tint(themeManager.accentColor)
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            removeQueueTrack(at: index, inQueue: viewed.id)
                        } label: {
                            Label(L10n.tr("Remove"), systemImage: "trash.fill")
                        }
                        .tint(.red)
                    }
                }
                .onDelete { offsets in
                    if offsets.count == 1, let index = offsets.first {
                        removeQueueTrack(at: index, inQueue: viewed.id)
                    } else {
                        for index in offsets.sorted(by: >) {
                            player.removeFromQueue(at: index, inQueue: viewed.id)
                        }
                    }
                }
                .onMove { source, destination in
                    reorderFeedbackTrigger += 1
                    player.moveInQueue(from: source, to: destination, inQueue: viewed.id)
                }
            }
            .listStyle(.plain)
            .preventSplitViewLeadingSwipeGap()
            .scrollContentBackground(usesTransparentSurface ? .hidden : .automatic)
            .background(containerBackground)
        }
    }

    // MARK: - Actions

    private func createAndSelectQueue() {
        let newID = queues.addQueue(name: nil)
        queues.selectViewedQueue(newID)
    }

    private func removeQueueTrack(at index: Int, inQueue queueID: UUID) {
        guard let entry = player.removeFromQueueWithUndo(at: index, inQueue: queueID) else { return }
        toastManager.show(
            L10n.tr("Removed from queue"),
            systemImage: "minus.circle",
            undoTitle: L10n.tr("Undo")
        ) {
            player.restoreToQueue(entry)
        }
    }

    private func clearQueueWithUndo(_ target: PlayQueue) {
        let snapshot = target
        let ephemeralSnapshots = snapshot.trackIDs.compactMap { library.track($0) }.filter(\.isEphemeral)
        let wasPlaying = snapshot.id == queues.activeID && (player.isPlaying || player.isBuffering)
        player.clearQueue(target.id)
        toastManager.show(
            L10n.tr("Cleared queue"),
            systemImage: "eraser",
            undoTitle: L10n.tr("Undo")
        ) {
            player.restoreQueue(snapshot, ephemeralTracks: ephemeralSnapshots, autoplay: wasPlaying)
        }
    }

    private func deleteQueue(_ queue: PlayQueue) {
        guard let entry = player.deleteQueueWithUndo(queue.id) else { return }
        deleteFeedbackTrigger += 1
        toastManager.show(
            L10n.tr("Deleted “%@”", L10n.displayQueueName(entry.queue.name)),
            systemImage: "trash",
            undoTitle: L10n.tr("Undo")
        ) {
            player.restoreDeletedQueue(entry)
        }
    }
}

// MARK: - Queue Chip

private struct QueueChipView: View {
    let queue: PlayQueue
    let isViewed: Bool
    let isPlayingQueue: Bool
    let isAudioPlaying: Bool
    let usesTransparentSurface: Bool
    let canDelete: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onClear: () -> Void
    let onDelete: () -> Void

    @Environment(\.themeManager) private var themeManager
    @State private var isHovered = false

    private var fillColor: Color {
        if isViewed {
            return themeManager.accentColor.opacity(0.16)
        }
        if isHovered {
            return Color.primary.opacity(0.08)
        }
        return usesTransparentSurface
            ? Color(.secondarySystemGroupedBackground).opacity(0.55)
            : Color(.secondarySystemGroupedBackground)
    }

    private var strokeColor: Color {
        isViewed ? themeManager.accentColor.opacity(0.45) : Color.primary.opacity(0.10)
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                if isPlayingQueue {
                    Image(systemName: isAudioPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(themeManager.accentColor)
                }
                Text(L10n.displayQueueName(queue.name))
                    .font(.footnote.weight(isViewed || isPlayingQueue ? .semibold : .medium))
                    .foregroundStyle(isViewed ? themeManager.accentColor : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 200)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(fillColor, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(strokeColor, lineWidth: isViewed ? 1 : 0.5)
                    .allowsHitTesting(false)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityIdentifier("queues.chip.\(queue.id.uuidString)")
        .accessibilityAddTraits(isViewed ? [.isSelected] : [])
        .contextMenu {
            if !isViewed {
                Button(L10n.tr("View Queue"), systemImage: "eye", action: onSelect)
            }
            Button(L10n.tr("Rename…"), systemImage: "pencil", action: onRename)
            if !queue.trackIDs.isEmpty {
                Button(L10n.tr("Clear Queue"), systemImage: "eraser", role: .destructive, action: onClear)
            }
            if canDelete {
                Divider()
                Button(L10n.tr("Delete Queue"), systemImage: "trash", role: .destructive, action: onDelete)
            }
        }
    }
}

// MARK: - Dedicated Queue Switcher / Manager Sheet

private struct QueueSwitcherSheet: View {
    let player: PlayerController
    let library: LibraryStore
    let queues: QueueStore
    var onDeleteFeedback: () -> Void = {}

    @Environment(\.languageManager) private var languageManager
    @Environment(\.themeManager) private var themeManager
    @Environment(\.toastManager) private var toastManager
    @Environment(\.dismiss) private var dismiss

    @State private var renamingQueue: PlayQueue?
    @State private var clearingQueue: PlayQueue?

    var body: some View {
        let canDeleteQueues = queues.queues.count > 1
        let viewedID = queues.viewed.id
        let isAudioPlaying = player.isPlaying || player.isBuffering

        NavigationStack {
            List {
                Section {
                    ForEach(queues.queues) { queue in
                        let isPlayingQueue = queue.id == queues.playingQueueID
                        let isViewed = queue.id == viewedID
                        QueueSwitcherRowView(
                            queue: queue,
                            player: player,
                            library: library,
                            isPlayingQueue: isPlayingQueue,
                            isViewed: isViewed,
                            isAudioPlaying: isAudioPlaying,
                            canDelete: canDeleteQueues,
                            onSelect: {
                                queues.selectViewedQueue(queue.id)
                                dismiss()
                            },
                            onRename: { renamingQueue = queue },
                            onClear: { clearingQueue = queue },
                            onDelete: { deleteQueue(queue) }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: canDeleteQueues) {
                            if canDeleteQueues {
                                Button(role: .destructive) {
                                    deleteQueue(queue)
                                } label: {
                                    Label(L10n.tr("Delete"), systemImage: "trash.fill")
                                }
                                .tint(.red)
                            }
                            Button {
                                renamingQueue = queue
                            } label: {
                                Label(L10n.tr("Rename"), systemImage: "pencil")
                            }
                            .tint(.indigo)
                        }
                        .deleteDisabled(!canDeleteQueues)
                    }
                } header: {
                    Text(L10n.queueCount(queues.queues.count))
                        .textCase(nil)
                } footer: {
                    Text(canDeleteQueues ? L10n.tr("Swipe left on a queue to delete") : L10n.tr("At least one queue is required"))
                }
            }
            .listStyle(.insetGrouped)
            .hiddenScrollBackgroundIfThemed(themeManager)
            .background { ThemeBackdropView() }
            .navigationTitle(L10n.tr("Switch Queue"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        let newID = queues.addQueue(name: nil)
                        queues.selectViewedQueue(newID)
                    } label: {
                        Label(L10n.tr("New Queue"), systemImage: "plus")
                    }
                    .accessibilityIdentifier("queues.switcher.newQueueButton")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("Done")) { dismiss() }
                        .accessibilityIdentifier("queues.switcher.doneButton")
                }
            }
        }
        #if targetEnvironment(macCatalyst)
        .frame(minWidth: 420, minHeight: 380)
        #endif
        .confirmationDialog(
            L10n.tr("Remove every song from “%@”?", clearingQueue.map { L10n.displayQueueName($0.name) } ?? ""),
            isPresented: Binding(get: { clearingQueue != nil }, set: { if !$0 { clearingQueue = nil } }),
            titleVisibility: .visible,
            presenting: clearingQueue
        ) { target in
            Button(L10n.tr("Clear Queue"), role: .destructive) {
                clearQueueWithUndo(target)
            }
            Button(L10n.tr("Cancel"), role: .cancel) {}
        }
        .sheet(item: $renamingQueue) { queue in
            NamePromptSheet(
                title: L10n.tr("Rename Queue"),
                subtitle: L10n.tr("Choose a new name for this queue."),
                placeholder: L10n.tr("Queue name"),
                confirmLabel: L10n.tr("Rename"),
                systemImage: "list.bullet",
                initialName: queue.name
            ) { trimmed in
                queues.rename(queue.id, to: trimmed)
            }
            .environment(\.languageManager, languageManager)
            .environment(\.locale, languageManager.effectiveLocale)
            .applyTheme(themeManager)
        }
        .overlay(alignment: .bottom) {
            ToastOverlayView()
        }
    }

    private func deleteQueue(_ queue: PlayQueue) {
        guard let entry = player.deleteQueueWithUndo(queue.id) else { return }
        onDeleteFeedback()
        toastManager.show(
            L10n.tr("Deleted “%@”", L10n.displayQueueName(entry.queue.name)),
            systemImage: "trash",
            undoTitle: L10n.tr("Undo")
        ) {
            player.restoreDeletedQueue(entry)
        }
    }

    private func clearQueueWithUndo(_ target: PlayQueue) {
        let snapshot = target
        let ephemeralSnapshots = snapshot.trackIDs.compactMap { library.track($0) }.filter(\.isEphemeral)
        let wasPlaying = snapshot.id == queues.activeID && (player.isPlaying || player.isBuffering)
        player.clearQueue(target.id)
        toastManager.show(
            L10n.tr("Cleared queue"),
            systemImage: "eraser",
            undoTitle: L10n.tr("Undo")
        ) {
            player.restoreQueue(snapshot, ephemeralTracks: ephemeralSnapshots, autoplay: wasPlaying)
        }
    }
}

private struct QueueSwitcherRowView: View {
    let queue: PlayQueue
    let player: PlayerController
    let library: LibraryStore
    let isPlayingQueue: Bool
    let isViewed: Bool
    let isAudioPlaying: Bool
    let canDelete: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onClear: () -> Void
    let onDelete: () -> Void

    @Environment(\.themeManager) private var themeManager
    @State private var isHovered = false
    @State private var isRenameHovered = false
    @State private var isClearHovered = false
    @State private var isDeleteHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onSelect) {
                HStack(spacing: 10) {
                    Group {
                        if isPlayingQueue {
                            Image(systemName: isAudioPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(themeManager.accentColor)
                        } else if isViewed {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(themeManager.accentColor)
                        } else {
                            Image(systemName: "list.bullet")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 18)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(L10n.displayQueueName(queue.name))
                                .fontWeight(isViewed || isPlayingQueue ? .semibold : .regular)
                                .foregroundStyle(isViewed ? themeManager.accentColor : .primary)
                                .lineLimit(2)
                            if isPlayingQueue {
                                Text(L10n.tr("Playing"))
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(themeManager.accentColor)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(themeManager.accentColor.opacity(0.14), in: Capsule())
                                    .layoutPriority(1)
                            }
                        }
                        QueueSummary(queue: queue, isPlayingQueue: isPlayingQueue, player: player, library: library)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.borderless)

            #if targetEnvironment(macCatalyst)
            HStack(spacing: 2) {
                Button(action: onRename) {
                    Image(systemName: "pencil")
                        .font(.subheadline)
                        .foregroundStyle(isRenameHovered ? Color.primary : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(
                            isRenameHovered ? Color.primary.opacity(0.08) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .onHover { isRenameHovered = $0 }
                .help(L10n.tr("Rename…"))
                .accessibilityLabel(L10n.tr("Rename…"))

                if !queue.trackIDs.isEmpty {
                    Button(action: onClear) {
                        Image(systemName: "eraser")
                            .font(.subheadline)
                            .foregroundStyle(isClearHovered ? Color.primary : Color.secondary)
                            .frame(width: 28, height: 28)
                            .background(
                                isClearHovered ? Color.primary.opacity(0.08) : .clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .onHover { isClearHovered = $0 }
                    .help(L10n.tr("Clear Queue"))
                    .accessibilityLabel(L10n.tr("Clear Queue"))
                }

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.subheadline)
                        .foregroundStyle(canDelete ? (isDeleteHovered ? Color.red : Color.secondary) : Color.secondary.opacity(0.35))
                        .frame(width: 28, height: 28)
                        .background(
                            canDelete && isDeleteHovered ? Color.red.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!canDelete)
                .onHover { isDeleteHovered = $0 }
                .help(canDelete ? L10n.tr("Delete Queue") : L10n.tr("At least one queue is required"))
                .accessibilityLabel(L10n.tr("Delete Queue"))
            }
            #else
            Menu {
                queueMenuItems
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.tr("More"))
            #endif
        }
        .accessibilityIdentifier("queues.switcher.row.\(queue.id.uuidString)")
        .onHover { isHovered = $0 }
        .listRowBackground(
            isViewed
                ? themeManager.accentColor.opacity(0.10)
                : (isHovered ? Color.primary.opacity(0.04) : nil)
        )
        .contextMenu { queueMenuItems }
    }

    @ViewBuilder
    private var queueMenuItems: some View {
        if !isViewed {
            Button(L10n.tr("View Queue"), systemImage: "eye", action: onSelect)
        }
        Button(L10n.tr("Rename…"), systemImage: "pencil", action: onRename)
        if !queue.trackIDs.isEmpty {
            Button(L10n.tr("Clear Queue"), systemImage: "eraser", role: .destructive, action: onClear)
        }
        if canDelete {
            Divider()
            Button(L10n.tr("Delete Queue"), systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

/// Its own view so the playback clock only redraws this line, not the whole queue list.
private struct QueueSummary: View {
    let queue: PlayQueue
    let isPlayingQueue: Bool
    let player: PlayerController
    let library: LibraryStore

    var body: some View {
        Text(text).font(.footnote.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
    }

    private var text: String {
        guard let id = queue.currentTrackID, let track = library.track(id) else {
            return queue.trackIDs.isEmpty ? L10n.tr("Empty") : L10n.songCount(queue.trackIDs.count)
        }
        return L10n.tr("%@ · %@ at %@", L10n.songCount(queue.trackIDs.count), track.title, formatTime(isPlayingQueue ? player.currentTime : queue.position))
    }
}
