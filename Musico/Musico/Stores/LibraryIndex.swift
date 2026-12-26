import Foundation

/// Pure immutable snapshot of all derived library lookup indexes, built once per committed track batch.
struct LibraryIndex: Sendable {
    struct FolderBucketKey: Hashable, Sendable {
        let rootID: UUID
        let folderPath: String
    }

    let byID: [String: Track]
    let albums: [LibraryStore.Album]
    let artists: [String]
    let tracksByArtist: [String: [Track]]
    let albumsByArtist: [String: [LibraryStore.Album]]
    let tracksByRoot: [UUID: [Track]]
    let tracksByRootAndFolder: [FolderBucketKey: [Track]]
    let childFoldersByRootAndFolder: [FolderBucketKey: [String]]

    static let empty = LibraryIndex.build(tracks: [])

    static func build(tracks: [Track]) -> LibraryIndex {
        var byID: [String: Track] = Dictionary(minimumCapacity: tracks.count)
        var tracksByArtist: [String: [Track]] = [:]
        var albumGroups: [String: [Track]] = [:]
        var tracksByRoot: [UUID: [Track]] = [:]
        var rawTracksByFolder: [FolderBucketKey: [Track]] = [:]
        var childFolderSets: [FolderBucketKey: Set<String>] = [:]

        for track in tracks {
            if byID[track.id] == nil {
                byID[track.id] = track
            }
            tracksByArtist[track.artist, default: []].append(track)
            albumGroups["\(track.albumArtist)\u{1F}\(track.album)", default: []].append(track)
            tracksByRoot[track.rootID, default: []].append(track)

            let normFolder = LibraryRoot.normalizeFolderPath(track.folderPath)
            let bucketKey = FolderBucketKey(rootID: track.rootID, folderPath: normFolder)
            rawTracksByFolder[bucketKey, default: []].append(track)

            // Register this folder and all intermediate ancestor folders up to root ("").
            // Stop early as soon as a link is already present in the ancestor chain.
            var cursor = normFolder
            while !cursor.isEmpty {
                let parent: String
                let childName: String
                if let slash = cursor.lastIndex(of: "/") {
                    parent = String(cursor[..<slash])
                    childName = String(cursor[cursor.index(after: slash)...])
                } else {
                    parent = ""
                    childName = cursor
                }
                let parentKey = FolderBucketKey(rootID: track.rootID, folderPath: parent)
                let inserted = childFolderSets[parentKey, default: []].insert(childName).inserted
                if !inserted { break }
                cursor = parent
            }
        }

        let albums: [LibraryStore.Album] = albumGroups.map { key, members in
            let sorted = members.sorted {
                ($0.discNumber ?? 1, $0.trackNumber ?? Int.max, $0.title)
                    < ($1.discNumber ?? 1, $1.trackNumber ?? Int.max, $1.title)
            }
            return LibraryStore.Album(
                id: key,
                title: sorted[0].album,
                artist: sorted[0].albumArtist,
                trackIDs: sorted.map(\.id),
                artworkKey: sorted.lazy.compactMap(\.artworkKey).first
            )
        }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.artist < $1.artist : order == .orderedAscending
        }

        var albumsByArtist: [String: [LibraryStore.Album]] = [:]
        for album in albums {
            var contributingArtists = Set<String>([album.artist])
            for trackID in album.trackIDs {
                if let trackArtist = byID[trackID]?.artist {
                    contributingArtists.insert(trackArtist)
                }
            }
            for artist in contributingArtists {
                albumsByArtist[artist, default: []].append(album)
            }
        }

        let artists = tracksByArtist.keys.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }

        let tracksByRootAndFolder = rawTracksByFolder.mapValues { list in
            list.sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
        }

        let childFoldersByRootAndFolder = childFolderSets.mapValues { names in
            names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }

        return LibraryIndex(
            byID: byID,
            albums: albums,
            artists: artists,
            tracksByArtist: tracksByArtist,
            albumsByArtist: albumsByArtist,
            tracksByRoot: tracksByRoot,
            tracksByRootAndFolder: tracksByRootAndFolder,
            childFoldersByRootAndFolder: childFoldersByRootAndFolder
        )
    }

    func trackCount(forRoot rootID: UUID) -> Int {
        tracksByRoot[rootID]?.count ?? 0
    }

    func tracks(byArtist artist: String) -> [Track] {
        tracksByArtist[artist] ?? []
    }

    func albums(byArtist artist: String) -> [LibraryStore.Album] {
        albumsByArtist[artist] ?? []
    }

    func folderContents(
        rootID: UUID,
        path: String,
        knownSubfolders: [String: LibraryStore.KnownDriveSubfolder]?,
        root: LibraryRoot?,
        isFlatCloud: Bool
    ) -> (folders: [String], tracks: [Track]) {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        if normPath.isEmpty && isFlatCloud {
            let direct = (tracksByRoot[rootID] ?? [])
                .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
            return ([], direct)
        }

        let key = FolderBucketKey(rootID: rootID, folderPath: normPath)
        let directTracks = tracksByRootAndFolder[key] ?? []
        let indexedFolders = childFoldersByRootAndFolder[key] ?? []

        guard let knownSubfolders, !knownSubfolders.isEmpty else {
            return (indexedFolders, directTracks)
        }

        let prefix = normPath.isEmpty ? "" : normPath + "/"
        var folderSet = Set(indexedFolders)
        var addedExtra = false
        for sub in knownSubfolders.values where sub.relativePath.hasPrefix(prefix) {
            if let root, root.isExcluded(sub.relativePath) { continue }
            let rest = sub.relativePath.dropFirst(prefix.count)
            guard !rest.isEmpty else { continue }
            let childName: String
            if let slash = rest.firstIndex(of: "/") {
                childName = String(rest[..<slash])
            } else {
                childName = String(rest)
            }
            if folderSet.insert(childName).inserted {
                addedExtra = true
            }
        }

        let finalFolders = addedExtra
            ? folderSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            : indexedFolders
        return (finalFolders, directTracks)
    }

    /// Every song in a folder and its subfolders, in path order — O(subtree).
    func tracks(under rootID: UUID, path: String) -> [Track] {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        if normPath.isEmpty {
            return (tracksByRoot[rootID] ?? [])
                .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        }

        var collected: [Track] = []
        var stack: [String] = [normPath]
        while let currentFolder = stack.popLast() {
            let key = FolderBucketKey(rootID: rootID, folderPath: currentFolder)
            if let direct = tracksByRootAndFolder[key] {
                collected.append(contentsOf: direct)
            }
            if let children = childFoldersByRootAndFolder[key] {
                for child in children {
                    stack.append("\(currentFolder)/\(child)")
                }
            }
        }
        return collected.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    func orderedFolderTracks(
        rootID: UUID,
        path: String,
        folderOrders: [String: FolderOrderState],
        knownSubfolders: [String: LibraryStore.KnownDriveSubfolder]?,
        root: LibraryRoot?,
        isFlatCloud: Bool,
        playCount: (String) -> Int,
        lastPlayed: ((String) -> Date?)? = nil
    ) -> [Track] {
        let direct = folderContents(
            rootID: rootID,
            path: path,
            knownSubfolders: knownSubfolders,
            root: root,
            isFlatCloud: isFlatCloud
        ).tracks
        let key = LibraryStore.folderKey(rootID: rootID, path: path)
        let state = folderOrders[key] ?? FolderOrderState()
        switch state.sortOrder {
        case .custom:
            guard !state.customTrackIDs.isEmpty else { return direct }
            let byTrackID = Dictionary(direct.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var ordered: [Track] = []
            ordered.reserveCapacity(direct.count)
            var seen = Set<String>()
            for id in state.customTrackIDs {
                if let track = byTrackID[id], seen.insert(id).inserted {
                    ordered.append(track)
                }
            }
            for track in direct where !seen.contains(track.id) {
                ordered.append(track)
            }
            return ordered
        default:
            return TrackSorter.sort(
                direct,
                by: state.sortOrder,
                playCount: playCount,
                lastPlayed: lastPlayed
            )
        }
    }

    /// Recursively collects ordered tracks under `(rootID, path)` in O(subtree).
    func orderedTracks(
        under rootID: UUID,
        path: String,
        folderOrders: [String: FolderOrderState],
        knownSubfolders: [String: LibraryStore.KnownDriveSubfolder]?,
        root: LibraryRoot?,
        isFlatCloud: Bool,
        playCount: (String) -> Int,
        lastPlayed: ((String) -> Date?)? = nil
    ) -> [Track] {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        let contents = folderContents(
            rootID: rootID,
            path: normPath,
            knownSubfolders: knownSubfolders,
            root: root,
            isFlatCloud: isFlatCloud
        )

        let direct: [Track]
        let key = LibraryStore.folderKey(rootID: rootID, path: normPath)
        let state = folderOrders[key] ?? FolderOrderState()
        switch state.sortOrder {
        case .custom:
            if state.customTrackIDs.isEmpty {
                direct = contents.tracks
            } else {
                let byTrackID = Dictionary(contents.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                var ordered: [Track] = []
                ordered.reserveCapacity(contents.tracks.count)
                var seen = Set<String>()
                for id in state.customTrackIDs {
                    if let track = byTrackID[id], seen.insert(id).inserted {
                        ordered.append(track)
                    }
                }
                for track in contents.tracks where !seen.contains(track.id) {
                    ordered.append(track)
                }
                direct = ordered
            }
        default:
            direct = TrackSorter.sort(
                contents.tracks,
                by: state.sortOrder,
                playCount: playCount,
                lastPlayed: lastPlayed
            )
        }

        var result = direct
        for child in contents.folders {
            let childPath = normPath.isEmpty ? child : "\(normPath)/\(child)"
            result.append(contentsOf: orderedTracks(
                under: rootID,
                path: childPath,
                folderOrders: folderOrders,
                knownSubfolders: knownSubfolders,
                root: root,
                isFlatCloud: false,
                playCount: playCount,
                lastPlayed: lastPlayed
            ))
        }
        return result
    }

    func search(_ query: String, field: SearchField, in tracks: [Track]) -> [Track] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        switch field {
        case .keyword:
            return tracks.filter {
                $0.title.localizedStandardContains(needle)
                    || $0.artist.localizedStandardContains(needle)
                    || $0.album.localizedStandardContains(needle)
                    || $0.displayGenre.localizedStandardContains(needle)
            }
        case .artist:
            let matchedKeys = artists.filter {
                $0.compare(needle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
            if matchedKeys.isEmpty { return [] }
            if matchedKeys.count == 1, let single = matchedKeys.first {
                return tracksByArtist[single] ?? []
            }
            let keySet = Set(matchedKeys)
            return tracks.filter { keySet.contains($0.artist) }
        case .album:
            return tracks.filter {
                $0.album.compare(needle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
        case .genre:
            return tracks.filter {
                $0.displayGenre.compare(needle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }
        }
    }
}
