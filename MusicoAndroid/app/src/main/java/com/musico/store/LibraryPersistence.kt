package com.musico.store

import com.musico.core.CoalescingJsonWriter
import com.musico.core.Persistence
import com.musico.model.LibraryRoot
import com.musico.model.Playlist
import com.musico.model.Track
import com.musico.model.TrackMetadataOverride
import com.musico.model.TrackSortOrder
import kotlinx.serialization.Serializable
import java.io.File

@Serializable
internal data class LibraryFile(
    val roots: List<LibraryRoot> = emptyList(),
    val tracks: List<Track> = emptyList(),
    val readerVersion: Int? = null,
    val trackUris: Map<String, String> = emptyMap(),
    val metadataOverrides: Map<String, TrackMetadataOverride> = emptyMap(),
    val folderSortOrders: Map<String, TrackSortOrder> = emptyMap(),
    val folderTrackOrders: Map<String, List<String>> = emptyMap(),
    val ephemeralTracks: Map<String, Track> = emptyMap(),
)

@Serializable
internal data class PlaylistFile(
    val playlists: List<Playlist> = emptyList(),
    val favourites: Set<String> = emptySet(),
    val favouritesSortOrder: TrackSortOrder = TrackSortOrder.NAME_ASC,
)

/**
 * Owns atomic JSON loading and coalesced debounced persistence for `library.json` and
 * `playlists.json`. Lock ordering: `CoalescingJsonWriter.writeLock` -> `snapshotProvider()`
 * (briefly acquires store's `stateLock`) -> atomic temp+move disk write outside `stateLock`.
 */
internal class LibraryPersistence(
    directory: File,
    debounceMs: Long = 0L,
    snapshotLibrary: () -> LibraryFile,
    snapshotPlaylists: () -> PlaylistFile,
) : AutoCloseable {
    val libraryFile: File = File(directory, "library.json")
    val playlistsFile: File = File(directory, "playlists.json")

    private val libraryWriter = CoalescingJsonWriter(
        file = libraryFile,
        debounceMs = debounceMs,
        snapshotProvider = snapshotLibrary,
        writeFn = { value, target -> Persistence.save(value, target) },
    )

    private val playlistsWriter = CoalescingJsonWriter(
        file = playlistsFile,
        debounceMs = debounceMs,
        snapshotProvider = snapshotPlaylists,
        writeFn = { value, target -> Persistence.save(value, target) },
    )

    fun loadLibrary(): LibraryFile? = Persistence.load<LibraryFile>(libraryFile)

    fun loadPlaylists(): PlaylistFile? = Persistence.load<PlaylistFile>(playlistsFile)

    fun scheduleLibrarySave() {
        libraryWriter.scheduleSave()
    }

    fun schedulePlaylistsSave() {
        playlistsWriter.scheduleSave()
    }

    fun flushLibrary(force: Boolean = false) {
        libraryWriter.flush(force)
    }

    fun flushPlaylists(force: Boolean = false) {
        playlistsWriter.flush(force)
    }

    fun flushAll(force: Boolean = false) {
        libraryWriter.flush(force)
        playlistsWriter.flush(force)
    }

    override fun close() {
        libraryWriter.close()
        playlistsWriter.close()
    }
}
