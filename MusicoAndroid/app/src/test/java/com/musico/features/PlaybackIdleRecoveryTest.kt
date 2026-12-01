package com.musico.features

import android.net.Uri
import androidx.media3.common.MediaMetadata
import com.musico.audio.AudioPlaybackEngine
import com.musico.audio.PlayerController
import com.musico.cloud.CloudAudioCache
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudQualityOption
import com.musico.cloud.CloudSource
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
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.store.LibraryStore
import com.musico.store.PlayHistoryStore
import com.musico.store.QueueStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

@OptIn(ExperimentalCoroutinesApi::class)
class PlaybackIdleRecoveryTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val testDispatcher = UnconfinedTestDispatcher()

    private class FakeRecoveryEngine : AudioPlaybackEngine {
        override var onTrackEnded: (() -> Unit)? = null
        override var onPlaybackError: ((String) -> Unit)? = null
        override var onDurationChanged: ((Double) -> Unit)? = null
        override var onIsPlayingChanged: ((Boolean) -> Unit)? = null

        override var currentTimeSec: Double = 0.0
        override var durationSec: Double = 240.0
        override var needsReloadToPlay: Boolean = false

        var playCalls = 0
        var unloadCalls = 0
        val loadedFiles = mutableListOf<String>()
        val loadedStreams = mutableListOf<String>()
        var isPlayingState = false

        override fun load(uri: Uri, metadata: MediaMetadata?) {
            needsReloadToPlay = false
            currentTimeSec = 0.0
            loadedFiles.add(uri.toString())
        }

        override fun loadFile(file: File, metadata: MediaMetadata?) {
            needsReloadToPlay = false
            currentTimeSec = 0.0
            loadedFiles.add(file.absolutePath)
        }

        override fun loadStream(url: String, headers: Map<String, String>, metadata: MediaMetadata?) {
            needsReloadToPlay = false
            currentTimeSec = 0.0
            loadedStreams.add(url)
        }

        override fun play() {
            playCalls += 1
            if (!needsReloadToPlay) {
                isPlayingState = true
                onIsPlayingChanged?.invoke(true)
            }
        }

        override fun pause() {
            isPlayingState = false
            onIsPlayingChanged?.invoke(false)
        }

        override fun seekTo(sec: Double) {
            currentTimeSec = sec
        }

        override fun unload() {
            unloadCalls += 1
            isPlayingState = false
        }

        override fun applyEq(settings: EqSettings) = Unit
    }

    private class FakeCloudProvider(
        private val streamHandler: suspend (String, Boolean) -> ResolvedStream,
    ) : CloudSourceProvider {
        override val providerId: String = "ext.idle-test"
        override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
        override val cloudSourceSlug: String = "ext.idle-test"
        override val displayName: String = "IdleTest"
        override val badgeLabel: String = "Idle"
        override val isBuiltin: Boolean = false
        override val supportsTree: Boolean = false
        override val supportsCookie: Boolean = false
        override val usesFlatCloudListing: Boolean = true
        override val supportsCollections: Boolean = true
        override val supportsStream: Boolean = true
        override val availableQualities: List<CloudQualityOption> = emptyList()

        override fun canHandle(rawInput: String): CloudUrlMatch? =
            CloudUrlMatch(normalizedUrl = rawInput, remoteId = "pl_idle", kind = "playlist")

        override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult =
            CloudPlaylistResult(
                source = cloudSourceSlug,
                remoteId = "pl_idle",
                title = "Idle Playlist",
                tracks = listOf(
                    CloudTrackMetadata(
                        remoteTrackId = "t_idle_1",
                        title = "Idle Cloud Song",
                        artist = "Artist",
                        album = "Album",
                        durationSec = 240.0,
                        trackNumber = 1,
                        relativePath = "Idle Cloud Song.m4a",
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
        ): ResolvedStream = streamHandler(remoteTrackId, forceRefresh)
    }

    private fun stubReader() = object : MetadataReading {
        override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata = TrackMetadata(durationSec = 240.0)
        override suspend fun read(file: File): TrackMetadata = TrackMetadata(durationSec = 240.0)
    }

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
    }

    private suspend fun awaitCloudSettled(controller: PlayerController) {
        val deadline = System.currentTimeMillis() + 5_000L
        while (controller.state.value.isLoadingCloud && System.currentTimeMillis() < deadline) {
            kotlinx.coroutines.delay(10)
        }
        assertFalse(controller.state.value.isLoadingCloud)
    }

    @Test
    fun resumeProactivelyRefreshesExpiredAndLongIdleCloudStreamAtSavedPosition() = runBlocking {
        val stateDir = tempFolder.newFolder("state_expired")
        val musicDir = tempFolder.newFolder("music_expired")
        var nowMs = 1_700_000_000_000L
        val resolveCalls = mutableListOf<Boolean>()

        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(
            FakeCloudProvider { id, forceRefresh ->
                resolveCalls.add(forceRefresh)
                ResolvedStream(
                    url = "https://cdn.test/$id/v${resolveCalls.size}.m4a",
                    expiresAtEpochMs = nowMs + 600_000L,
                )
            }
        )
        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
            providerRegistry = registry,
        )
        library.addCloudRoot("https://idle.test/pl_idle")
        val track = library.state.value.tracks.first()

        val resolver = CloudStreamResolver(registry, CloudAudioCache(File(stateDir, "cloud_cache")))
        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = FakeRecoveryEngine()
        val controller = PlayerController(
            context = null,
            library = library,
            queues = queues,
            history = history,
            engine = engine,
            settingsFile = File(stateDir, "settings.json"),
            cloudResolver = resolver,
        )
        controller.clockMs = { nowMs }

        try {
            controller.play(listOf(track.id), startAt = 0)
            awaitCloudSettled(controller)
            assertTrue(controller.state.value.isPlaying)
            assertEquals(listOf(false), resolveCalls)

            controller.seek(45.0)
            controller.pause()
            assertFalse(controller.state.value.isPlaying)

            // Advance past stream expiry (11 minutes > 10-minute TTL).
            nowMs += 11 * 60_000L
            controller.resume()
            awaitCloudSettled(controller)

            assertEquals(listOf(false, true), resolveCalls)
            assertTrue(controller.state.value.isPlaying)
            assertEquals(45.0, engine.currentTimeSec, 0.5)
            assertEquals("https://cdn.test/t_idle_1/v2.m4a", engine.loadedStreams.last())
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun resumeRecoversAfterPlaybackErrorExhaustionInsteadOfWedging() = runBlocking {
        val stateDir = tempFolder.newFolder("state_exhaust")
        val musicDir = tempFolder.newFolder("music_exhaust")
        var nowMs = 1_700_000_000_000L
        var shouldFailResolve = false
        var resolveCount = 0

        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(
            FakeCloudProvider { id, _ ->
                resolveCount += 1
                if (shouldFailResolve) {
                    throw IllegalStateException("Network offline")
                }
                ResolvedStream(
                    url = "https://cdn.test/$id/v$resolveCount.m4a",
                    expiresAtEpochMs = nowMs + 600_000L,
                )
            }
        )
        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
            providerRegistry = registry,
        )
        library.addCloudRoot("https://idle.test/pl_idle")
        val track = library.state.value.tracks.first()

        val resolver = CloudStreamResolver(registry, CloudAudioCache(File(stateDir, "cloud_cache")))
        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = FakeRecoveryEngine()
        val controller = PlayerController(
            context = null,
            library = library,
            queues = queues,
            history = history,
            engine = engine,
            settingsFile = File(stateDir, "settings.json"),
            cloudResolver = resolver,
        )
        controller.clockMs = { nowMs }

        try {
            controller.play(listOf(track.id), startAt = 0)
            awaitCloudSettled(controller)
            controller.seek(33.0)

            shouldFailResolve = true
            engine.onPlaybackError?.invoke("HTTP 403")
            awaitCloudSettled(controller)

            assertFalse(controller.state.value.isPlaying)
            assertNotNull(controller.state.value.errorMessage)

            // Network comes back; resume() must reload and recover at 33s instead of staying wedged.
            shouldFailResolve = false
            val beforeResume = resolveCount
            controller.resume()
            awaitCloudSettled(controller)

            assertTrue(resolveCount > beforeResume)
            assertTrue(controller.state.value.isPlaying)
            assertNull(controller.state.value.errorMessage)
            assertEquals(33.0, engine.currentTimeSec, 0.5)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun playbackErrorWhilePausedDoesNotAutoPlayOrBurnRetryBudget() = runBlocking {
        val stateDir = tempFolder.newFolder("state_paused_err")
        val musicDir = tempFolder.newFolder("music_paused_err")
        val nowMs = 1_700_000_000_000L
        var resolveCount = 0

        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(
            FakeCloudProvider { id, _ ->
                resolveCount += 1
                ResolvedStream(
                    url = "https://cdn.test/$id/v$resolveCount.m4a",
                    expiresAtEpochMs = nowMs + 600_000L,
                )
            }
        )
        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
            providerRegistry = registry,
        )
        library.addCloudRoot("https://idle.test/pl_idle")
        val track = library.state.value.tracks.first()

        val resolver = CloudStreamResolver(registry, CloudAudioCache(File(stateDir, "cloud_cache")))
        val controller = PlayerController(
            context = null,
            library = library,
            queues = QueueStore(stateDir),
            history = PlayHistoryStore(stateDir),
            engine = FakeRecoveryEngine().also { engine ->
                // Trigger error while paused below.
            },
            settingsFile = File(stateDir, "settings.json"),
            cloudResolver = resolver,
        )
        val engineField = PlayerController::class.java.getDeclaredField("engine").apply { isAccessible = true }
        val engine = engineField.get(controller) as FakeRecoveryEngine

        try {
            controller.play(listOf(track.id), startAt = 0)
            awaitCloudSettled(controller)
            controller.seek(18.0)
            controller.pause()
            val countAfterPause = resolveCount

            engine.onPlaybackError?.invoke("Idle connection reset")
            awaitCloudSettled(controller)
            assertFalse(controller.state.value.isPlaying)
            assertEquals(countAfterPause, resolveCount)

            controller.resume()
            awaitCloudSettled(controller)
            assertTrue(controller.state.value.isPlaying)
            assertTrue(resolveCount > countAfterPause)
            assertEquals(18.0, engine.currentTimeSec, 0.5)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun resumeRecoversWhenEngineNeedsReloadToPlayAndPreservesPauseSeek() = runBlocking {
        val stateDir = tempFolder.newFolder("state_local_idle")
        val musicDir = tempFolder.newFolder("music_local_idle")
        File(musicDir, "song.mp3").writeBytes(byteArrayOf(1, 2, 3, 4))

        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )
        library.rescan()
        val track = library.state.value.tracks.first()
        val engine = FakeRecoveryEngine()
        val controller = PlayerController(
            context = null,
            library = library,
            queues = QueueStore(stateDir),
            history = PlayHistoryStore(stateDir),
            engine = engine,
            settingsFile = File(stateDir, "settings.json"),
        )

        try {
            controller.play(listOf(track.id), startAt = 0)
            controller.pause()
            controller.seek(52.0)

            // Simulate ExoPlayer dropping to STATE_IDLE during long background sleep.
            engine.needsReloadToPlay = true
            val loadsBefore = engine.loadedFiles.size

            controller.resume()
            assertEquals(loadsBefore + 1, engine.loadedFiles.size)
            assertTrue(controller.state.value.isPlaying)
            assertEquals(52.0, engine.currentTimeSec, 0.5)
        } finally {
            controller.shutdown()
        }
    }

    @Test
    fun cloudStreamResolverRespectsExpirySafetyMargin() = runBlocking {
        var calls = 0
        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(
            FakeCloudProvider { id, _ ->
                calls += 1
                ResolvedStream(
                    url = "https://cdn.test/$id/v$calls.m4a",
                    // First call expires in 15s (inside the 30s safety margin); second expires in 10m.
                    expiresAtEpochMs = System.currentTimeMillis() + if (calls == 1) 15_000L else 600_000L,
                )
            }
        )
        val resolver = CloudStreamResolver(registry)
        val root = LibraryRoot(
            id = "r1",
            name = "Idle",
            kind = RootKind.CLOUD_EXTENSION,
            sourceUrl = "https://idle.test/pl_idle",
            providerId = "ext.idle-test",
        )
        val track = Track(
            id = "t1",
            rootId = "r1",
            relativePath = "t1.m4a",
            title = "Song",
            artist = "Artist",
            album = "Album",
            albumArtist = "Artist",
            durationSec = 100.0,
            fileSize = 0L,
            modifiedEpochMs = 0L,
            dateAddedEpochMs = 1L,
            cloudSource = "ext.idle-test",
            remoteTrackId = "t_idle_1",
        )

        val first = resolver.resolve(track, root)
        val second = resolver.resolve(track, root)
        val third = resolver.resolve(track, root)

        assertEquals(2, calls)
        assertEquals("https://cdn.test/t_idle_1/v1.m4a", first.url)
        assertEquals("https://cdn.test/t_idle_1/v2.m4a", second.url)
        assertEquals("https://cdn.test/t_idle_1/v2.m4a", third.url)
    }
}
