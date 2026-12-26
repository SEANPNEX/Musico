import Foundation
import Observation

/// Owns playlists, favourites, and their debounced persistence (`playlists.json`).
@MainActor @Observable
final class PlaylistStore {
    private struct PlaylistFile: Codable, Sendable {
        var playlists: [Playlist]
        var favourites: Set<String>
        var favouritesSortOrder: TrackSortOrder?
        var favouritesOrder: [String]?
    }

    private(set) var playlists: [Playlist]
    private(set) var favourites: Set<String>
    private(set) var favouritesSortOrder: TrackSortOrder
    private(set) var favouritesOrder: [String]

    @ObservationIgnored private var writer: MainActorDebouncedWriter<PlaylistFile>!

    init(
        directory: URL,
        persistenceDelay: TimeInterval = Persistence.defaultDebounceDelay,
        onDidWrite: (@Sendable (URL) -> Void)? = nil
    ) {
        let url = directory.appendingPathComponent("playlists.json")
        let lists = Persistence.load(PlaylistFile.self, from: url)
        self.playlists = lists?.playlists ?? []
        self.favourites = lists?.favourites ?? []
        self.favouritesSortOrder = lists?.favouritesSortOrder ?? .custom
        self.favouritesOrder = lists?.favouritesOrder ?? []

        self.writer = MainActorDebouncedWriter(
            url: url,
            delay: persistenceDelay,
            onDidWrite: onDidWrite
        ) { [unowned self] in
            PlaylistFile(
                playlists: self.playlists,
                favourites: self.favourites,
                favouritesSortOrder: self.favouritesSortOrder == .custom ? nil : self.favouritesSortOrder,
                favouritesOrder: self.favouritesOrder.isEmpty ? nil : self.favouritesOrder
            )
        }
    }

    func flushPersistence() {
        writer.flush()
    }

    private func scheduleSave() {
        writer.schedule()
    }

    // MARK: - Favourites

    func isFavourite(_ id: String) -> Bool {
        favourites.contains(id)
    }

    func toggleFavourite(_ id: String) {
        if favourites.contains(id) {
            favourites.remove(id)
            favouritesOrder.removeAll { $0 == id }
        } else {
            favourites.insert(id)
            if !favouritesOrder.contains(id) {
                favouritesOrder.append(id)
            }
        }
        scheduleSave()
    }

    /// Resolves favourite tracks in O(F) via `tracksByID` instead of scanning all N library tracks.
    func orderedFavourites(tracksByID: [String: Track], history: PlayHistoryStore? = nil) -> [Track] {
        guard !favourites.isEmpty else { return [] }
        switch favouritesSortOrder {
        case .custom:
            if favouritesOrder.isEmpty {
                return favourites.compactMap { tracksByID[$0] }
                    .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            }
            var ordered: [Track] = []
            ordered.reserveCapacity(favourites.count)
            var seen = Set<String>()
            for id in favouritesOrder where favourites.contains(id) {
                if let track = tracksByID[id], seen.insert(id).inserted {
                    ordered.append(track)
                }
            }
            if seen.count < favourites.count {
                let remaining = favourites.compactMap { id -> Track? in
                    guard !seen.contains(id) else { return nil }
                    return tracksByID[id]
                }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                ordered.append(contentsOf: remaining)
            }
            return ordered
        default:
            let favTracks = favourites.compactMap { tracksByID[$0] }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return TrackSorter.sort(
                favTracks,
                by: favouritesSortOrder,
                playCount: { history?.count(for: $0) ?? 0 },
                lastPlayed: { history?.lastPlayed(for: $0) }
            )
        }
    }

    func sortFavourites(by order: TrackSortOrder, tracksByID: [String: Track], history: PlayHistoryStore? = nil) {
        favouritesSortOrder = order
        if order != .custom {
            let favTracks = favourites.compactMap { tracksByID[$0] }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            favouritesOrder = TrackSorter.sort(
                favTracks,
                by: order,
                playCount: { history?.count(for: $0) ?? 0 },
                lastPlayed: { history?.lastPlayed(for: $0) }
            ).map(\.id)
        }
        scheduleSave()
    }

    func moveFavourites(currentTrackIDs: [String], from source: IndexSet, to destination: Int) {
        var reordered = currentTrackIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        favouritesOrder = reordered
        favouritesSortOrder = .custom
        scheduleSave()
    }

    // MARK: - Playlists

    @discardableResult
    func createPlaylist(name: String) -> UUID {
        let playlist = Playlist(id: UUID(), name: name, trackIDs: [])
        playlists.append(playlist)
        scheduleSave()
        return playlist.id
    }

    private func updatePlaylist(_ id: UUID, _ body: (inout Playlist) -> Void) {
        guard let index = playlists.firstIndex(where: { $0.id == id }) else { return }
        body(&playlists[index])
        scheduleSave()
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        updatePlaylist(id) { $0.name = name }
    }

    func deletePlaylist(_ id: UUID) {
        playlists.removeAll { $0.id == id }
        scheduleSave()
    }

    func add(_ ids: [String], toPlaylist id: UUID) {
        updatePlaylist(id) { $0.trackIDs.append(contentsOf: ids) }
    }

    func removeFromPlaylist(_ id: UUID, at offsets: IndexSet) {
        updatePlaylist(id) { playlist in
            for index in offsets.reversed() where playlist.trackIDs.indices.contains(index) {
                playlist.trackIDs.remove(at: index)
            }
        }
    }

    func restorePlaylistTracks(_ id: UUID, trackIDs: [String]) {
        updatePlaylist(id) { playlist in
            playlist.trackIDs = trackIDs
        }
    }

    func sortPlaylist(_ id: UUID, by order: TrackSortOrder, tracksByID: [String: Track], history: PlayHistoryStore? = nil) {
        updatePlaylist(id) { playlist in
            if order != .custom {
                let orderIndices = TrackSorter.sortedIndexOrder(
                    for: playlist.trackIDs,
                    tracksByID: tracksByID,
                    by: order,
                    playCount: { history?.count(for: $0) ?? 0 },
                    lastPlayed: { history?.lastPlayed(for: $0) }
                )
                playlist.trackIDs = orderIndices.map { playlist.trackIDs[$0] }
            }
            playlist.sortOrder = order
        }
    }

    func movePlaylistTracks(_ id: UUID, from source: IndexSet, to destination: Int) {
        updatePlaylist(id) { playlist in
            let moved = source.filter { playlist.trackIDs.indices.contains($0) }.map { playlist.trackIDs[$0] }
            var remaining = playlist.trackIDs.enumerated().filter { !source.contains($0.offset) }.map(\.element)
            let insertAt = destination - source.filter { $0 < destination }.count
            remaining.insert(contentsOf: moved, at: min(max(insertAt, 0), remaining.count))
            playlist.trackIDs = remaining
            playlist.sortOrder = .custom
        }
    }

    // MARK: - Maintenance

    func forgetTracks(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for index in playlists.indices {
            playlists[index].trackIDs.removeAll { ids.contains($0) }
        }
        favourites.subtract(ids)
        favouritesOrder.removeAll { ids.contains($0) }
        scheduleSave()
    }

    func remapTracks(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        var changed = false
        for idx in playlists.indices {
            let updated = playlists[idx].trackIDs.map { map[$0] ?? $0 }
            if updated != playlists[idx].trackIDs {
                playlists[idx].trackIDs = updated
                changed = true
            }
        }
        var newFavs = Set<String>()
        for id in favourites {
            newFavs.insert(map[id] ?? id)
        }
        if newFavs != favourites {
            favourites = newFavs
            changed = true
        }
        let newFavOrder = favouritesOrder.map { map[$0] ?? $0 }
        if newFavOrder != favouritesOrder {
            favouritesOrder = newFavOrder
            changed = true
        }
        if changed {
            scheduleSave()
        }
    }
}
