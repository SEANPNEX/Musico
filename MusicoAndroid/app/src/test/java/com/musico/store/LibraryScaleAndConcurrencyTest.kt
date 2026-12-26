package com.musico.store

import android.net.Uri
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.ResolvedStream
import com.musico.core.ArtworkCache
import com.musico.core.MetadataReading
import com.musico.core.TrackMetadata
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.extensions.CloudUrlMatch
import com.musico.model.RootKind
import com.musico.model.SearchField
import com.musico.model.Track
import com.musico.model.TrackSortOrder
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

class LibraryScaleAndConcurrencyTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun tenThousandTrackLibraryIndexQueriesAreAccurateAndFast() {
        val rootA = "root_a"
        val rootB = "root_b"
        val tracks = ArrayList<Track>(10_000)

        for (i in 0 until 10_000) {
            val rootId = if (i < 8_000) rootA else rootB
            val genreBucket = "Genre${i % 10}"
            val artistBucket = "Artist ${i % 100}"
            val albumBucket = "Album ${i % 500}"
            val subFolder = "$genreBucket/Sub${(i / 10) % 20}"
            val fileName = "Track_%05d.flac".format(i)
            val relPath = "$subFolder/$fileName"
            val title = if (i == 4_321) "Café Lumière Nocturne" else "Song Title %05d".format(i)
            tracks.add(
                Track(
                    id = "id_$i",
                    rootId = rootId,
                    relativePath = relPath,
                    title = title,
                    artist = artistBucket,
                    album = albumBucket,
                    albumArtist = artistBucket,
                    genre = genreBucket,
                    trackNumber = (i % 20) + 1,
                    discNumber = 1,
                    durationSec = 180.0,
                    fileSize = 1024L,
                    modifiedEpochMs = i.toLong(),
                    dateAddedEpochMs = i.toLong(),
                )
            )
        }

        val buildStartNs = System.nanoTime()
        val index = LibraryIndex.build(tracks)
        val buildMs = (System.nanoTime() - buildStartNs) / 1_000_000L

        assertEquals(10_000, index.byId.size)
        assertEquals(100, index.artists.size)
        assertEquals(8_000, index.tracksForRoot(rootA).size)
        assertEquals(2_000, index.tracksForRoot(rootB).size)

        // Top-level child folders of rootA should be Genre0..Genre9
        val topFolders = index.childFolders(rootA, "")
        assertEquals(10, topFolders.size)
        assertEquals("Genre0", topFolders.first())

        // Subtree query under rootA/Genre3 should only touch Genre3 tracks (800 of 10_000)
        val queryStartNs = System.nanoTime()
        val genre3Subtree = index.subtreeTracks(rootA, "Genre3")
        val genre3Children = index.childFolders(rootA, "Genre3")
        val directTracks = index.directTracks(rootA, "Genre3/Sub0")
        val artist42Tracks = index.tracksForArtist("Artist 42")
        val artist42Albums = index.albumsForArtist("Artist 42")
        val diacriticHits = index.search("cafe lumiere", SearchField.KEYWORD)
        val artistHits = index.search("artist 42", SearchField.ARTIST)
        val queryMs = (System.nanoTime() - queryStartNs) / 1_000_000L

        assertEquals(800, genre3Subtree.size)
        assertTrue(genre3Subtree.all { it.rootId == rootA && it.relativePath.startsWith("Genre3/") })
        assertEquals(20, genre3Children.size)
        assertEquals(40, directTracks.size)
        assertEquals(100, artist42Tracks.size)
        assertEquals(5, artist42Albums.size)
        assertEquals(listOf("id_4321"), diacriticHits.map { it.id })
        assertEquals(100, artistHits.size)

        assertTrue("10k index build took too long: ${buildMs}ms", buildMs < 5_000L)
        assertTrue("10k index queries took too long: ${queryMs}ms", queryMs < 1_000L)
    }

    @Test
    fun concurrentLibraryMutationsWithDebouncedCoalescingWriterSurviveReloadWithoutStaleOverwrite() = runBlocking {
        val stateDir = tempFolder.newFolder("conc_state")
        val appDir = tempFolder.newFolder("conc_app")
        val artDir = tempFolder.newFolder("conc_art")

        for (i in 0 until 24) {
            val f = File(appDir, "Album${i % 3}/track_%02d.mp3".format(i))
            f.parentFile?.mkdirs()
            f.writeText("audio-$i")
        }

        val stubReader = object : MetadataReading {
            override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata {
                val name = (fileNameHint ?: uri.lastPathSegment ?: "song").substringBeforeLast('.')
                return TrackMetadata(title = name, artist = "Artist", album = "Album", durationSec = 100.0)
            }

            override suspend fun read(file: File): TrackMetadata =
                TrackMetadata(title = file.nameWithoutExtension, artist = "Artist", album = "Album", durationSec = 100.0)
        }

        val store = LibraryStore(
            directory = stateDir,
            appFolderDir = appDir,
            reader = stubReader,
            artwork = ArtworkCache(artDir),
            context = null,
            persistenceDebounceMs = 50L,
        )

        try {
            store.rescan()
            val tracks = store.state.value.tracks
            assertEquals(24, tracks.size)
            val appRootId = store.state.value.roots.first().id

            // Fire concurrent mutations across favourites, playlists, metadata overrides, and folder sort/track orders.
            val playlistIds = (0 until 6).map { idx -> store.createPlaylist("Mix $idx") }
            val jobs = listOf(
                async(Dispatchers.Default) {
                    for (t in tracks.take(12)) {
                        store.toggleFavourite(t.id)
                    }
                },
                async(Dispatchers.Default) {
                    for ((idx, pid) in playlistIds.withIndex()) {
                        store.addToPlaylist(tracks.drop(idx * 2).take(4).map { it.id }, pid)
                    }
                },
                async(Dispatchers.Default) {
                    for ((idx, t) in tracks.withIndex()) {
                        store.updateTrackMetadata(t.id, artist = "Concurrent Artist $idx")
                    }
                },
                async(Dispatchers.Default) {
                    store.setFolderSortOrder(appRootId, "Album0", TrackSortOrder.NAME_DESC)
                    store.setFolderSortOrder(appRootId, "Album1", TrackSortOrder.DATE_MODIFIED)
                    val album2Tracks = store.folderContents(appRootId, "Album2").second.map { it.id }.reversed()
                    store.setFolderTrackOrder(appRootId, "Album2", album2Tracks)
                },
            )
            jobs.awaitAll()

            // Flush debounced writers synchronously and reload into a fresh store.
            store.flushPersistence()

            val expectedFavourites = tracks.take(12).map { it.id }.toSet()
            val expectedAlbum2Order = store.folderContents(appRootId, "Album2").second.map { it.id }

            val reloaded = LibraryStore(
                directory = stateDir,
                appFolderDir = appDir,
                reader = stubReader,
                artwork = ArtworkCache(artDir),
                context = null,
            )
            assertEquals(24, reloaded.state.value.tracks.size)
            assertEquals(expectedFavourites, reloaded.state.value.favourites)
            assertEquals(6, reloaded.state.value.playlists.size)
            for ((idx, pid) in playlistIds.withIndex()) {
                val pl = reloaded.state.value.playlists.first { it.id == pid }
                assertEquals(4, pl.trackIds.size)
                assertEquals("Mix $idx", pl.name)
            }
            for ((idx, t) in tracks.withIndex()) {
                assertEquals("Concurrent Artist $idx", reloaded.track(t.id)?.artist)
            }
            assertEquals(TrackSortOrder.NAME_DESC, reloaded.folderSortOrder(appRootId, "Album0"))
            assertEquals(TrackSortOrder.DATE_MODIFIED, reloaded.folderSortOrder(appRootId, "Album1"))
            assertEquals(TrackSortOrder.CUSTOM, reloaded.folderSortOrder(appRootId, "Album2"))
            assertEquals(expectedAlbum2Order, reloaded.folderContents(appRootId, "Album2").second.map { it.id })

            // Verify deferred initial load path + ensureLoaded() + invokeOnLoaded callback.
            val loadedCallbackFired = AtomicBoolean(false)
            val deferred = LibraryStore(
                directory = stateDir,
                appFolderDir = appDir,
                reader = stubReader,
                artwork = ArtworkCache(artDir),
                context = null,
                persistenceDebounceMs = 50L,
                deferInitialLoad = true,
            )
            deferred.invokeOnLoaded { loadedCallbackFired.set(true) }
            deferred.ensureLoaded()
            assertTrue(loadedCallbackFired.get())
            assertEquals(24, deferred.state.value.tracks.size)
            assertEquals(expectedFavourites, deferred.state.value.favourites)
            assertEquals(24, deferred.tracksUnder(appRootId, "").size)
            assertEquals(8, deferred.tracksUnder(appRootId, "Album0").size)
            deferred.close()
            reloaded.close()
        } finally {
            store.close()
        }
    }

    @Test
    fun playHistoryAddListeningSuppressesSubMinuteEmissionsAndFlushesExactTotal() {
        val histDir = tempFolder.newFolder("hist_throttle")
        val history = PlayHistoryStore(histDir, persistenceDebounceMs = 50L)
        try {
            // Sub-minute ticks accumulate without updating state.totalSeconds yet
            history.addListening(15.0)
            history.addListening(20.0)
            assertEquals(0.0, history.state.value.totalSeconds, 0.0001)

            // Crossing the 60s whole-minute boundary publishes the exact total (65s)
            history.addListening(30.0)
            assertEquals(65.0, history.state.value.totalSeconds, 0.0001)

            // Further sub-minute ticks stay buffered until flushListening() / save()
            history.addListening(12.5)
            assertEquals(65.0, history.state.value.totalSeconds, 0.0001)
            history.flushListening()
            assertEquals(77.5, history.state.value.totalSeconds, 0.0001)

            // Final sub-minute tick flushed and persisted synchronously on save()
            history.addListening(2.5)
            history.save()
            assertEquals(80.0, history.state.value.totalSeconds, 0.0001)

            val reloaded = PlayHistoryStore(histDir)
            assertEquals(80.0, reloaded.state.value.totalSeconds, 0.0001)
        } finally {
            history.close()
        }
    }

    @Test
    fun concurrentRootAddedDuringActiveRescanIsNotWipedOut() = runBlocking {
        val stateDir = tempFolder.newFolder("scan_race_state")
        val appDir = tempFolder.newFolder("scan_race_app")
        val artDir = tempFolder.newFolder("scan_race_art")

        for (i in 0 until 6) {
            File(appDir, "local_%02d.mp3".format(i)).writeText("local-$i")
        }

        val scanInMidFlight = CompletableDeferred<Unit>()
        val allowScanFinish = CompletableDeferred<Unit>()
        val gatedReader = object : MetadataReading {
            override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata {
                val name = fileNameHint ?: uri.lastPathSegment ?: "song"
                if (name == "local_03.mp3") {
                    scanInMidFlight.complete(Unit)
                    allowScanFinish.await()
                }
                return TrackMetadata(title = name.substringBeforeLast('.'), artist = "Local", album = "Local", durationSec = 60.0)
            }

            override suspend fun read(file: File): TrackMetadata {
                if (file.name == "local_03.mp3") {
                    scanInMidFlight.complete(Unit)
                    allowScanFinish.await()
                }
                return TrackMetadata(title = file.nameWithoutExtension, artist = "Local", album = "Local", durationSec = 60.0)
            }
        }

        val registry = CloudProviderRegistry().apply {
            registerExtensionProvider(object : CloudSourceProvider {
                override val providerId: String = "ext.concurrent_add"
                override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
                override val cloudSourceSlug: String = providerId
                override val displayName: String = "Concurrent Cloud"
                override val badgeLabel: String = "CC"
                override val isBuiltin: Boolean = false
                override val supportsTree: Boolean = false
                override val supportsCookie: Boolean = false
                override val usesFlatCloudListing: Boolean = true
                override fun canHandle(rawInput: String): CloudUrlMatch? =
                    if (rawInput.startsWith("https://conc.test/")) CloudUrlMatch(normalizedUrl = rawInput) else null
                override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult =
                    CloudPlaylistResult(
                        source = cloudSourceSlug,
                        remoteId = "pl_conc",
                        title = "Concurrent Playlist",
                        tracks = listOf(
                            CloudTrackMetadata("c1", "Cloud Song 1", "Cloud Artist", "Cloud Album", 120.0),
                            CloudTrackMetadata("c2", "Cloud Song 2", "Cloud Artist", "Cloud Album", 130.0),
                        ),
                    )
                override suspend fun resolveStream(
                    remoteTrackId: String,
                    relativePath: String?,
                    cookie: String?,
                    forceRefresh: Boolean,
                    quality: String?,
                    purpose: CloudStreamPurpose,
                ): ResolvedStream = ResolvedStream("https://conc.test/$remoteTrackId.mp3")
            })
        }

        val store = LibraryStore(
            directory = stateDir,
            appFolderDir = appDir,
            reader = gatedReader,
            artwork = ArtworkCache(artDir),
            context = null,
            scanBatchSize = 2,
            providerRegistry = registry,
            enableCloudMetadataProbing = false,
        )

        try {
            val scanJob = launch(Dispatchers.Default) { store.rescan() }
            scanInMidFlight.await()

            // Add a brand-new cloud root concurrently while rescan() is in the middle of local extraction + batch publishes.
            val addResult = store.addCloudRoot("https://conc.test/pl_conc")
            assertTrue(addResult.isSuccess)
            val cloudRoot = store.state.value.roots.first { it.kind == RootKind.CLOUD_EXTENSION }
            assertEquals(2, store.tracksUnder(cloudRoot.id, "").size)

            // Let the in-flight rescan finish (running remaining batch publishes + final merge).
            allowScanFinish.complete(Unit)
            scanJob.join()

            // Both the 6 local tracks AND the 2 concurrently-added cloud tracks must survive!
            assertTrue(store.state.value.roots.any { it.id == cloudRoot.id })
            assertEquals(2, store.tracksUnder(cloudRoot.id, "").size)
            assertEquals(8, store.state.value.tracks.size)
            assertTrue(store.isAvailable(cloudRoot))
        } finally {
            store.close()
        }
    }
}
