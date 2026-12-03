package com.musico.features

import android.net.Uri
import androidx.media3.common.MediaMetadata
import com.musico.audio.AudioPlaybackEngine
import com.musico.audio.PlayerController
import com.musico.cloud.CloudAudioCache
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudQualityOption
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.ResolvedStream
import com.musico.core.ArtworkCache
import com.musico.core.MetadataReading
import com.musico.core.TrackMetadata
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.extensions.CloudUrlMatch
import com.musico.model.EqSettings
import com.musico.model.RootKind
import com.musico.store.LibraryStore
import com.musico.store.PlayHistoryStore
import com.musico.store.QueueStore
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

@OptIn(ExperimentalCoroutinesApi::class)
class PlayerArtworkStabilityTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val testDispatcher = UnconfinedTestDispatcher()

    /**
     * Simulates ExoPlayer emitting onIsPlayingChanged(false) when a new media item is loaded.
     */
    private class TransientPauseEngine : AudioPlaybackEngine {
        override var onTrackEnded: (() -> Unit)? = null
        override var onPlaybackError: ((String) -> Unit)? = null
        override var onDurationChanged: ((Double) -> Unit)? = null
        override var onIsPlayingChanged: ((Boolean) -> Unit)? = null

        override var currentTimeSec: Double = 0.0
        override var durationSec: Double = 180.0
        var isPlayingState: Boolean = false

        override fun load(uri: Uri, metadata: MediaMetadata?) {
            if (isPlayingState) {
                isPlayingState = false
                onIsPlayingChanged?.invoke(false)
            }
            currentTimeSec = 0.0
        }

        override fun loadFile(file: File, metadata: MediaMetadata?) {
            if (isPlayingState) {
                isPlayingState = false
                onIsPlayingChanged?.invoke(false)
            }
            currentTimeSec = 0.0
        }

        override fun loadStream(url: String, headers: Map<String, String>, metadata: MediaMetadata?) {
            if (isPlayingState) {
                isPlayingState = false
                onIsPlayingChanged?.invoke(false)
            }
            currentTimeSec = 0.0
        }

        override fun play() {
            isPlayingState = true
            onIsPlayingChanged?.invoke(true)
        }

        override fun pause() {
            isPlayingState = false
            onIsPlayingChanged?.invoke(false)
        }

        override fun seekTo(sec: Double) {
            currentTimeSec = sec
        }

        override fun unload() {
            isPlayingState = false
        }

        override fun applyEq(settings: EqSettings) = Unit
    }

    private class GatedCloudProvider(
        private val gate: CompletableDeferred<ResolvedStream>,
    ) : CloudSourceProvider {
        override val providerId: String = "ext.stability-test"
        override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
        override val cloudSourceSlug: String = "ext.stability-test"
        override val displayName: String = "StabilityTest"
        override val badgeLabel: String = "Test"
        override val isBuiltin: Boolean = false
        override val supportsTree: Boolean = false
        override val supportsCookie: Boolean = false
        override val usesFlatCloudListing: Boolean = true
        override val supportsCollections: Boolean = true
        override val supportsStream: Boolean = true
        override val availableQualities: List<CloudQualityOption> = emptyList()

        override fun canHandle(rawInput: String): CloudUrlMatch =
            CloudUrlMatch(normalizedUrl = rawInput, remoteId = "pl_stab", kind = "playlist")

        override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult =
            CloudPlaylistResult(
                source = cloudSourceSlug,
                remoteId = "pl_stab",
                title = "Stability Playlist",
                tracks = listOf(
                    CloudTrackMetadata(
                        remoteTrackId = "c1",
                        title = "Cloud Track 1",
                        artist = "Artist",
                        album = "Album",
                        durationSec = 180.0,
                        trackNumber = 1,
                        relativePath = "Cloud Track 1.m4a",
                    )
                ),
            )

        override suspend fun resolveStream(
            remoteTrackId: String,
            relativePath: String?,
            cookie: String?,
            forceRefresh: Boolean,
            quality: String?,
            purpose: CloudStreamPurpose,
        ): ResolvedStream = gate.await()
    }

    private fun stubReader() = object : MetadataReading {
        override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata = TrackMetadata(durationSec = 180.0)
        override suspend fun read(file: File): TrackMetadata = TrackMetadata(durationSec = 180.0)
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    @Test
    fun artworkCachePeekMemoryHandlesBlankAndMissingKeys() {
        val cache = ArtworkCache(tempFolder.newFolder("art_peek"))
        assertNull(cache.peekMemory(null))
        assertNull(cache.peekMemory(""))
        assertNull(cache.peekMemory("   "))
        assertNull(cache.peekMemory("nonexistent_key"))
    }

    @Test
    fun localTrackSwitchWhilePlayingDoesNotEmitTransientPauseDip() = runBlocking {
        val stateDir = tempFolder.newFolder("state_local_switch")
        val musicDir = tempFolder.newFolder("music_local_switch")
        File(musicDir, "01 - Track One.mp3").writeBytes(byteArrayOf(1, 2, 3, 4))
        File(musicDir, "02 - Track Two.mp3").writeBytes(byteArrayOf(5, 6, 7, 8))

        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )
        library.rescan()
        val tracks = library.state.value.tracks
        assertEquals(2, tracks.size)

        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = TransientPauseEngine()
        val controller = PlayerController(
            context = null,
            library = library,
            queues = queues,
            history = history,
            engine = engine,
            settingsFile = File(stateDir, "settings.json"),
        )

        try {
            controller.play(tracks.map { it.id }, startAt = 0)
            assertTrue(controller.state.value.isPlaying)

            val observedIsPlayingDuringSwitch = mutableListOf<Boolean>()
            val collectorJob = launch(testDispatcher) {
                controller.state.collect { observedIsPlayingDuringSwitch.add(it.isPlaying) }
            }

            controller.next()
            collectorJob.cancel()

            assertEquals(tracks[1].id, controller.state.value.currentTrack?.id)
            assertTrue(controller.state.value.isPlaying)
            assertFalse(
                "Expected no transient isPlaying=false dip during next(), got $observedIsPlayingDuringSwitch",
                observedIsPlayingDuringSwitch.any { !it },
            )

            // Explicit user pause still transitions isPlaying to false immediately.
            controller.pause()
            assertFalse(controller.state.value.isPlaying)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun cloudAutoplayPendingTracksLoadingStateAndClearsOnSettleOrPause() = runBlocking {
        val stateDir = tempFolder.newFolder("state_cloud_pending")
        val musicDir = tempFolder.newFolder("music_cloud_pending")
        val gate = CompletableDeferred<ResolvedStream>()

        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(GatedCloudProvider(gate))
        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
            providerRegistry = registry,
        )
        library.addCloudRoot("https://stability.test/pl_stab")
        val track = library.state.value.tracks.first()

        val resolver = CloudStreamResolver(registry, CloudAudioCache(File(stateDir, "cloud_cache")))
        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = TransientPauseEngine()
        val controller = PlayerController(
            context = null,
            library = library,
            queues = queues,
            history = history,
            engine = engine,
            settingsFile = File(stateDir, "settings.json"),
            cloudResolver = resolver,
        )

        try {
            controller.play(listOf(track.id), startAt = 0)
            assertTrue(controller.state.value.isLoadingCloud)
            assertTrue(controller.state.value.isCloudAutoplayPending)

            // Pausing mid-load clears pending autoplay flag.
            controller.pause()
            assertFalse(controller.state.value.isCloudAutoplayPending)

            // Resuming mid-load restores pending autoplay flag.
            controller.resume()
            assertTrue(controller.state.value.isCloudAutoplayPending)

            gate.complete(ResolvedStream(url = "https://cdn.test/c1.m4a"))
            val deadline = System.currentTimeMillis() + 5_000L
            while (controller.state.value.isLoadingCloud && System.currentTimeMillis() < deadline) {
                kotlinx.coroutines.delay(10)
            }
            assertFalse(controller.state.value.isLoadingCloud)
            assertFalse(controller.state.value.isCloudAutoplayPending)
            assertTrue(controller.state.value.isPlaying)
        } finally {
            if (!gate.isCompleted) {
                gate.complete(ResolvedStream(url = "https://cdn.test/c1.m4a"))
            }
            controller.shutdown()
        }
    }
}
