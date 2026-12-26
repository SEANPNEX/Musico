package com.musico.store

import com.musico.model.Playlist
import com.musico.model.Track
import com.musico.model.TrackSortOrder
import com.musico.model.sortTracks
import kotlinx.coroutines.flow.MutableStateFlow
import java.util.UUID

/**
 * Deep repository owning playlist and favourites state mutations under [stateLock] and scheduling
 * debounced persistence via [scheduleSave].
 */
internal class PlaylistRepository(
    private val stateLock: Any,
    private val stateFlow: MutableStateFlow<LibraryUiState>,
    private val trackLookup: (String) -> Track?,
    private val tracksLookup: (List<String>) -> List<Track>,
    private val scheduleSave: () -> Unit,
) {
    fun isFavourite(id: String): Boolean = id in stateFlow.value.favourites

    fun toggleFavourite(id: String) {
        if (Track.isEphemeralId(id) || trackLookup(id)?.isEphemeral == true) return
        synchronized(stateLock) {
            val current = stateFlow.value
            val nextFavs = if (id in current.favourites) {
                current.favourites - id
            } else {
                current.favourites + id
            }
            stateFlow.value = current.copy(favourites = nextFavs)
        }
        scheduleSave()
    }

    fun createPlaylist(name: String): String {
        val playlist = Playlist(id = UUID.randomUUID().toString(), name = name, trackIds = emptyList())
        synchronized(stateLock) {
            val current = stateFlow.value
            stateFlow.value = current.copy(playlists = current.playlists + playlist)
        }
        scheduleSave()
        return playlist.id
    }

    private inline fun updatePlaylist(id: String, crossinline block: (Playlist) -> Playlist) {
        var updated = false
        synchronized(stateLock) {
            val current = stateFlow.value
            val index = current.playlists.indexOfFirst { it.id == id }
            if (index < 0) return
            val next = current.playlists.toMutableList()
            next[index] = block(next[index])
            stateFlow.value = current.copy(playlists = next)
            updated = true
        }
        if (updated) {
            scheduleSave()
        }
    }

    fun renamePlaylist(id: String, name: String) {
        updatePlaylist(id) { it.copy(name = name) }
    }

    fun deletePlaylist(id: String) {
        synchronized(stateLock) {
            val current = stateFlow.value
            stateFlow.value = current.copy(playlists = current.playlists.filter { it.id != id })
        }
        scheduleSave()
    }

    fun addToPlaylist(trackIds: List<String>, playlistId: String) {
        val eligible = trackIds.filterNot { Track.isEphemeralId(it) || trackLookup(it)?.isEphemeral == true }
        if (eligible.isEmpty()) return
        updatePlaylist(playlistId) { it.copy(trackIds = it.trackIds + eligible) }
    }

    fun removeFromPlaylist(playlistId: String, index: Int) {
        updatePlaylist(playlistId) { pl ->
            if (index !in pl.trackIds.indices) pl
            else pl.copy(trackIds = pl.trackIds.toMutableList().apply { removeAt(index) })
        }
    }

    fun restoreToPlaylist(playlistId: String, trackId: String, index: Int) {
        if (Track.isEphemeralId(trackId) || trackLookup(trackId)?.isEphemeral == true) return
        updatePlaylist(playlistId) { pl ->
            val mutable = pl.trackIds.toMutableList()
            val clampedIndex = index.coerceIn(0, mutable.size)
            mutable.add(clampedIndex, trackId)
            pl.copy(trackIds = mutable)
        }
    }

    fun setFavouritesSortOrder(sortOrder: TrackSortOrder) {
        synchronized(stateLock) {
            stateFlow.value = stateFlow.value.copy(favouritesSortOrder = sortOrder)
        }
        scheduleSave()
    }

    fun setPlaylistSortOrder(
        playlistId: String,
        sortOrder: TrackSortOrder,
        playCounts: (String) -> Int = { 0 },
    ) {
        updatePlaylist(playlistId) { pl ->
            if (sortOrder == TrackSortOrder.CUSTOM) {
                pl.copy(sortOrder = TrackSortOrder.CUSTOM)
            } else {
                val sortedIds = sortTracks(tracksLookup(pl.trackIds), sortOrder, playCounts).map { it.id }
                pl.copy(trackIds = sortedIds, sortOrder = sortOrder)
            }
        }
    }

    fun reorderPlaylistTracks(playlistId: String, orderedTrackIds: List<String>) {
        updatePlaylist(playlistId) { pl ->
            pl.copy(trackIds = orderedTrackIds, sortOrder = TrackSortOrder.CUSTOM)
        }
    }

    fun movePlaylistTrack(playlistId: String, fromIndex: Int, toIndex: Int) {
        updatePlaylist(playlistId) { pl ->
            if (fromIndex !in pl.trackIds.indices || toIndex !in pl.trackIds.indices || fromIndex == toIndex) {
                pl
            } else {
                val updated = pl.trackIds.toMutableList()
                val item = updated.removeAt(fromIndex)
                updated.add(toIndex, item)
                pl.copy(trackIds = updated, sortOrder = TrackSortOrder.CUSTOM)
            }
        }
    }

    fun snapshotLocked(): PlaylistFile {
        val current = stateFlow.value
        return PlaylistFile(
            playlists = current.playlists,
            favourites = current.favourites,
            favouritesSortOrder = current.favouritesSortOrder,
        )
    }

    /**
     * Remaps track IDs across playlists and favourites inside an active [stateLock] section.
     * Returns true if any playlist or favourite entry changed.
     */
    fun remapLocked(
        playlists: List<Playlist>,
        favourites: Set<String>,
        idMap: Map<String, String>,
    ): Triple<List<Playlist>, Set<String>, Boolean> {
        if (idMap.isEmpty()) return Triple(playlists, favourites, false)
        var changed = false
        val nextPlaylists = playlists.map { pl ->
            val mapped = pl.trackIds.map { idMap[it] ?: it }
            if (mapped != pl.trackIds) {
                changed = true
                pl.copy(trackIds = mapped)
            } else {
                pl
            }
        }
        val mappedFavs = favourites.mapTo(mutableSetOf()) { idMap[it] ?: it }
        if (mappedFavs != favourites) {
            changed = true
        }
        return Triple(nextPlaylists, mappedFavs, changed)
    }
}
