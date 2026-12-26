package com.musico.store

import com.musico.model.Album
import com.musico.model.SearchField
import com.musico.model.Track
import java.text.Normalizer

/**
 * Immutable derived index built in one O(N) pass over library tracks.
 * Published atomically via a single `@Volatile` reference alongside `LibraryUiState` so
 * UI queries (`folderContents`, `tracksUnder`, `tracksByArtist`, `albumsByArtist`, `search`)
 * avoid repeated O(N) scans and per-call Unicode NFD allocations.
 */
class LibraryIndex private constructor(
    val byId: Map<String, Track>,
    val albums: List<Album>,
    val artists: List<String>,
    val tracksByArtist: Map<String, List<Track>>,
    val albumsByArtist: Map<String, List<Album>>,
    val tracksByRoot: Map<String, List<Track>>,
    val directTracksByFolder: Map<String, List<Track>>,
    val childFoldersByFolder: Map<String, List<String>>,
    private val searchEntries: List<SearchEntry>,
) {
    private class SearchEntry(
        val track: Track,
        val titleFolded: String,
        val artistFolded: String,
        val albumFolded: String,
        val genreFolded: String,
    )

    fun tracksForArtist(artist: String): List<Track> = tracksByArtist[artist].orEmpty()

    fun albumsForArtist(artist: String): List<Album> = albumsByArtist[artist].orEmpty()

    fun tracksForRoot(rootId: String): List<Track> = tracksByRoot[rootId].orEmpty()

    fun directTracks(rootId: String, normPath: String): List<Track> =
        directTracksByFolder[folderKey(rootId, normPath)].orEmpty()

    fun childFolders(rootId: String, normPath: String): List<String> =
        childFoldersByFolder[folderKey(rootId, normPath)].orEmpty()

    /**
     * Collects all tracks inside `(rootId, normPath)` and its descendant folders in O(subtree)
     * without scanning tracks belonging to other roots or sibling subtrees.
     */
    fun subtreeTracks(rootId: String, normPath: String): List<Track> {
        if (normPath.isEmpty()) {
            return tracksByRoot[rootId].orEmpty()
        }
        val out = ArrayList<Track>()
        val queue = ArrayDeque<String>()
        queue.add(normPath)
        while (queue.isNotEmpty()) {
            val curPath = queue.removeFirst()
            val key = folderKey(rootId, curPath)
            directTracksByFolder[key]?.let { out.addAll(it) }
            val children = childFoldersByFolder[key]
            if (children != null) {
                for (child in children) {
                    queue.add(if (curPath.isEmpty()) child else "$curPath/$child")
                }
            }
        }
        return out
    }

    fun search(query: String, field: SearchField = SearchField.KEYWORD): List<Track> {
        val needle = foldForSearch(query.trim())
        if (needle.isEmpty()) return emptyList()
        val results = ArrayList<Track>()
        for (entry in searchEntries) {
            val matched = when (field) {
                SearchField.KEYWORD ->
                    entry.titleFolded.contains(needle) ||
                        entry.artistFolded.contains(needle) ||
                        entry.albumFolded.contains(needle) ||
                        entry.genreFolded.contains(needle)
                SearchField.ARTIST -> entry.artistFolded.contains(needle)
                SearchField.ALBUM -> entry.albumFolded.contains(needle)
                SearchField.GENRE -> entry.genreFolded.contains(needle)
            }
            if (matched) {
                results.add(entry.track)
            }
        }
        return results
    }

    companion object {
        private val combiningMarks = "\\p{InCombiningDiacriticalMarks}+".toRegex()

        val EMPTY: LibraryIndex = LibraryIndex(
            byId = emptyMap(),
            albums = emptyList(),
            artists = emptyList(),
            tracksByArtist = emptyMap(),
            albumsByArtist = emptyMap(),
            tracksByRoot = emptyMap(),
            directTracksByFolder = emptyMap(),
            childFoldersByFolder = emptyMap(),
            searchEntries = emptyList(),
        )

        fun folderKey(rootId: String, normPath: String): String = "$rootId\u001F$normPath"

        fun foldForSearch(input: String): String {
            if (input.isEmpty()) return ""
            var isSimpleAscii = true
            for (i in 0 until input.length) {
                if (input[i].code >= 0x80) {
                    isSimpleAscii = false
                    break
                }
            }
            if (isSimpleAscii) {
                return input.lowercase()
            }
            val nfd = Normalizer.normalize(input, Normalizer.Form.NFD)
            return combiningMarks.replace(nfd, "").lowercase()
        }

        fun build(tracks: List<Track>): LibraryIndex {
            if (tracks.isEmpty()) return EMPTY

            val idMap = LinkedHashMap<String, Track>(tracks.size * 4 / 3 + 1)
            val albumGroups = LinkedHashMap<String, MutableList<Track>>()
            val artistSet = LinkedHashSet<String>()
            val tracksByArtistMut = HashMap<String, MutableList<Track>>()
            val tracksByRootMut = HashMap<String, MutableList<Track>>()
            val directTracksMut = HashMap<String, MutableList<Track>>()
            val childFolderSets = HashMap<String, LinkedHashSet<String>>()
            val searchEntries = ArrayList<SearchEntry>(tracks.size)

            for (t in tracks) {
                idMap.putIfAbsent(t.id, t)
                val albumKey = "${t.albumArtist}\u001F${t.album}"
                albumGroups.getOrPut(albumKey) { ArrayList() }.add(t)
                artistSet.add(t.artist)
                tracksByArtistMut.getOrPut(t.artist) { ArrayList() }.add(t)
                tracksByRootMut.getOrPut(t.rootId) { ArrayList() }.add(t)

                val folderPath = t.folderPath
                val dirKey = folderKey(t.rootId, folderPath)
                directTracksMut.getOrPut(dirKey) { ArrayList() }.add(t)

                var cur = folderPath
                while (cur.isNotEmpty()) {
                    val slash = cur.lastIndexOf('/')
                    val parent = if (slash < 0) "" else cur.substring(0, slash)
                    val childName = if (slash < 0) cur else cur.substring(slash + 1)
                    val parentKey = folderKey(t.rootId, parent)
                    val children = childFolderSets.getOrPut(parentKey) { LinkedHashSet() }
                    if (!children.add(childName)) {
                        break
                    }
                    cur = parent
                }

                searchEntries.add(
                    SearchEntry(
                        track = t,
                        titleFolded = foldForSearch(t.title),
                        artistFolded = foldForSearch(t.artist),
                        albumFolded = foldForSearch(t.album),
                        genreFolded = foldForSearch(t.genre),
                    )
                )
            }

            val albums = albumGroups.map { (key, members) ->
                val sorted = members.sortedWith(
                    compareBy<Track> { it.discNumber ?: 1 }
                        .thenBy { it.trackNumber ?: Int.MAX_VALUE }
                        .thenBy(String.CASE_INSENSITIVE_ORDER) { it.title }
                )
                Album(
                    id = key,
                    title = sorted[0].album,
                    artist = sorted[0].albumArtist,
                    trackIds = sorted.map { it.id },
                    artworkKey = sorted.firstNotNullOfOrNull { it.artworkKey },
                )
            }.sortedWith(
                compareBy<Album, String>(String.CASE_INSENSITIVE_ORDER) { it.title }
                    .thenBy(String.CASE_INSENSITIVE_ORDER) { it.artist }
            )

            val albumsByArtistMut = HashMap<String, MutableList<Album>>()
            val seenArtistsForAlbum = HashSet<String>()
            for (album in albums) {
                seenArtistsForAlbum.clear()
                if (seenArtistsForAlbum.add(album.artist)) {
                    albumsByArtistMut.getOrPut(album.artist) { ArrayList() }.add(album)
                }
                for (tid in album.trackIds) {
                    val memberArtist = idMap[tid]?.artist ?: continue
                    if (seenArtistsForAlbum.add(memberArtist)) {
                        albumsByArtistMut.getOrPut(memberArtist) { ArrayList() }.add(album)
                    }
                }
            }

            val childFoldersSorted = HashMap<String, List<String>>(childFolderSets.size * 4 / 3 + 1)
            for ((k, set) in childFolderSets) {
                childFoldersSorted[k] = set.sortedWith(String.CASE_INSENSITIVE_ORDER)
            }

            val artists = artistSet.sortedWith(String.CASE_INSENSITIVE_ORDER)

            return LibraryIndex(
                byId = idMap,
                albums = albums,
                artists = artists,
                tracksByArtist = tracksByArtistMut,
                albumsByArtist = albumsByArtistMut,
                tracksByRoot = tracksByRootMut,
                directTracksByFolder = directTracksMut,
                childFoldersByFolder = childFoldersSorted,
                searchEntries = searchEntries,
            )
        }
    }
}
