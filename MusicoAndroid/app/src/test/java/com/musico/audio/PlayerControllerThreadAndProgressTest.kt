package com.musico.audio

import android.net.Uri
import androidx.media3.common.MediaMetadata
import com.musico.core.ArtworkCache
import com.musico.core.MetadataReading
import com.musico.core.Persistence
import com.musico.core.TrackMetadata
import com.musico.model.EqSettings
import com.musico.store.LibraryStore
import com.musico.store.PlayHistoryStore
import com.musico.store.QueueStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.setMain
import kotlinx.coroutines.withContext
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicReference

@OptIn(ExperimentalCoroutinesApi::class)
class PlayerControllerThreadAndProgressTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private lateinit var mainExecutor: ExecutorService
    private val mainThreadRef = AtomicReference<Thread?>(null)

    private class ThreadCheckingEngine(
        private val expectedThreadRef: AtomicReference<Thread?>,
    ) : AudioPlaybackEngine {
        override var onTrackEnded: (() -> Unit)? = null
        override var onPlaybackError: ((String) -> Unit)? = null
        override var onDurationChanged: ((Double) -> Unit)? = null
        override var onIsPlayingChanged: ((Boolean) -> Unit)? = null

        override var currentTimeSec: Double = 0.0
        override var durationSec: Double = 200.0

        val violations = CopyOnWriteArrayList<String>()
        val callLog = CopyOnWriteArrayList<String>()
        var isPlayingState: Boolean = false

        private fun checkThread(method: String) {
            val actual = Thread.currentThread()
            val expected = expectedThreadRef.get()
            callLog.add("$method@${actual.name}")
            if (expected == null || actual !== expected) {
                violations.add("$method called on ${actual.name} (expected ${expected?.name})")
            }
        }

        override fun load(uri: Uri, metadata: MediaMetadata?) {
            checkThread("load")
            currentTimeSec = 0.0
        }

        override fun loadFile(file: File, metadata: MediaMetadata?) {
            checkThread("loadFile")
            currentTimeSec = 0.0
        }

        override fun loadStream(url: String, headers: Map<String, String>, metadata: MediaMetadata?) {
            checkThread("loadStream")
            currentTimeSec = 0.0
        }

        override fun play() {
            checkThread("play")
            isPlayingState = true
            onIsPlayingChanged?.invoke(true)
        }

        override fun pause() {
            checkThread("pause")
            isPlayingState = false
            onIsPlayingChanged?.invoke(false)
        }

        override fun seekTo(sec: Double) {
            checkThread("seekTo")
            currentTimeSec = sec
        }

        override fun unload() {
            checkThread("unload")
            isPlayingState = false
        }

        override fun applyEq(settings: EqSettings) {
            checkThread("applyEq")
        }
    }

    private fun stubReader() = object : MetadataReading {
        override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata =
            TrackMetadata(durationSec = 200.0)

        override suspend fun read(file: File): TrackMetadata =
            TrackMetadata(durationSec = 200.0)
    }

    @Before
    fun setUp() {
        mainThreadRef.set(null)
        mainExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "test-main-thread").apply {
                isDaemon = true
                mainThreadRef.set(this)
            }
        }
        Dispatchers.setMain(mainExecutor.asCoroutineDispatcher())
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        mainExecutor.shutdownNow()
    }

    private suspend fun awaitCondition(timeoutMs: Long = 3_000L, predicate: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!predicate() && System.currentTimeMillis() < deadline) {
            delay(10)
        }
    }

    @Test
    fun offMainCallbacksMarshalOntoMainBeforeInvokingAudioEngine() = runBlocking {
        val stateDir = tempFolder.newFolder("marshal_state")
        val musicDir = tempFolder.newFolder("marshal_music")
        File(musicDir, "01 - One.mp3").writeBytes(byteArrayOf(1, 2, 3, 4))
        File(musicDir, "02 - Two.mp3").writeBytes(byteArrayOf(5, 6, 7, 8))
        File(musicDir, "03 - Three.mp3").writeBytes(byteArrayOf(9, 10, 11, 12))

        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )
        library.rescan()
        val tracks = library.state.value.tracks.sortedBy { it.fileName }
        assertEquals(3, tracks.size)

        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = ThreadCheckingEngine(mainThreadRef)

        val controller = withContext(Dispatchers.Main) {
            PlayerController(
                context = null,
                library = library,
                queues = queues,
                history = history,
                engine = engine,
                settingsFile = File(stateDir, "settings.json"),
            )
        }

        try {
            withContext(Dispatchers.Main) {
                controller.playInNamedQueue(
                    name = "AlbumQueue",
                    ids = tracks.map { it.id },
                    startAt = 0,
                )
            }
            assertEquals(tracks[0].id, controller.state.value.currentTrack?.id)
            assertTrue(controller.state.value.isPlaying)
            engine.violations.clear()

            // 1. onTrackUpdated from Dispatchers.IO
            val renamed = tracks[0].copy(title = "One (Remastered)")
            withContext(Dispatchers.IO) {
                assertTrue(Thread.currentThread() !== mainThreadRef.get())
                controller.onTrackUpdated(renamed)
            }
            awaitCondition { controller.state.value.currentTrack?.title == "One (Remastered)" }
            assertEquals("One (Remastered)", controller.state.value.currentTrack?.title)

            // 2. tracksRemapped from Dispatchers.IO (map current track id -> tracks[1].id)
            withContext(Dispatchers.IO) {
                assertTrue(Thread.currentThread() !== mainThreadRef.get())
                controller.tracksRemapped(mapOf(tracks[0].id to tracks[1].id))
            }
            awaitCondition { controller.state.value.currentTrack?.id == tracks[1].id }
            assertEquals(tracks[1].id, controller.state.value.currentTrack?.id)

            // 3. onFolderAdded from Dispatchers.IO replacing active named queue with different track
            withContext(Dispatchers.IO) {
                assertTrue(Thread.currentThread() !== mainThreadRef.get())
                controller.onFolderAdded("AlbumQueue", listOf(tracks[2].id))
            }
            awaitCondition { controller.state.value.currentTrack?.id == tracks[2].id }
            assertEquals(tracks[2].id, controller.state.value.currentTrack?.id)

            // 4. tracksRemoved from Dispatchers.IO removing active track -> engine.unload() on Main
            withContext(Dispatchers.IO) {
                assertTrue(Thread.currentThread() !== mainThreadRef.get())
                controller.tracksRemoved(setOf(tracks[2].id))
            }
            awaitCondition { controller.state.value.currentTrack == null }
            assertEquals(null, controller.state.value.currentTrack)

            assertTrue(
                "Expected all AudioPlaybackEngine calls on test-main-thread, violations=${engine.violations}",
                engine.violations.isEmpty(),
            )
            assertTrue(
                "Expected engine loadFile and unload calls, log=${engine.callLog}",
                engine.callLog.any { it.startsWith("loadFile@") } &&
                    engine.callLog.any { it.startsWith("unload@") },
            )
        } finally {
            withContext(Dispatchers.Main) {
                controller.shutdown()
            }
        }
    }

    @Test
    fun progressTicksUpdateProgressFlowWithoutEmittingPlayerUiState() = runBlocking {
        val stateDir = tempFolder.newFolder("progress_state")
        val musicDir = tempFolder.newFolder("progress_music")
        File(musicDir, "01 - Tick.mp3").writeBytes(byteArrayOf(1, 2, 3, 4))

        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )
        library.rescan()
        val track = library.state.value.tracks.first()

        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = ThreadCheckingEngine(mainThreadRef)

        val controller = withContext(Dispatchers.Main) {
            PlayerController(
                context = null,
                library = library,
                queues = queues,
                history = history,
                engine = engine,
                settingsFile = File(stateDir, "settings.json"),
            )
        }

        try {
            withContext(Dispatchers.Main) {
                controller.play(listOf(track.id), startAt = 0)
            }
            assertTrue(controller.state.value.isPlaying)

            val stateEmissions = CopyOnWriteArrayList<PlayerUiState>()
            val progressEmissions = CopyOnWriteArrayList<PlaybackProgress>()

            val stateJob = launch(Dispatchers.Default) {
                controller.state.drop(1).collect { stateEmissions.add(it) }
            }
            val progressJob = launch(Dispatchers.Default) {
                controller.progress.drop(1).collect { progressEmissions.add(it) }
            }

            // Advance engine time across several 250ms ticks
            for (step in 1..3) {
                engine.currentTimeSec = step * 1.25
                delay(300)
            }

            stateJob.cancel()
            progressJob.cancel()

            assertTrue(
                "Expected progress flow to emit multiple times, got ${progressEmissions.size}",
                progressEmissions.size >= 2,
            )
            assertEquals(3.75, controller.progress.value.currentTimeSec, 0.01)
            assertEquals(200.0, controller.progress.value.durationSec, 0.01)
            assertEquals(
                "Expected zero PlayerUiState emissions during progress ticks, got $stateEmissions",
                0,
                stateEmissions.size,
            )
            assertTrue(engine.violations.isEmpty())
        } finally {
            withContext(Dispatchers.Main) {
                controller.shutdown()
            }
        }
    }

    @Test
    fun playHistoryAddListeningSuppressesSubMinuteEmissionsAndFlushesExactTotal() = runBlocking {
        val stateDir = tempFolder.newFolder("history_state")
        val history = PlayHistoryStore(stateDir)

        val emissions = CopyOnWriteArrayList<Double>()
        val collectJob = launch(Dispatchers.Unconfined) {
            history.state.drop(1).collect { emissions.add(it.totalSeconds) }
        }

        try {
            repeat(5) { history.addListening(10.0) } // 50s total (< 60s)
            assertEquals(0, emissions.size)
            assertEquals(0.0, history.state.value.totalSeconds, 0.0001)

            // Cross whole-minute boundary -> emits exact accumulated 65.0s
            history.addListening(15.0)
            assertEquals(1, emissions.size)
            assertEquals(65.0, emissions[0], 0.0001)
            assertEquals(65.0, history.state.value.totalSeconds, 0.0001)

            // Sub-minute increment within minute 1 -> suppressed
            history.addListening(12.5)
            assertEquals(1, emissions.size)
            assertEquals(65.0, history.state.value.totalSeconds, 0.0001)

            // flushListening() publishes exact total without waiting for next minute
            history.flushListening()
            assertEquals(2, emissions.size)
            assertEquals(77.5, history.state.value.totalSeconds, 0.0001)

            // Additional listening + save() publishes and persists exact total
            history.addListening(5.25)
            assertEquals(77.5, history.state.value.totalSeconds, 0.0001)
            history.save()
            assertEquals(82.75, history.state.value.totalSeconds, 0.0001)

            val reloaded = PlayHistoryStore(stateDir)
            assertEquals(82.75, reloaded.state.value.totalSeconds, 0.0001)
        } finally {
            collectJob.cancel()
            history.close()
        }
    }

    @Test
    fun updateEqCoalescesWritesAndFlushSettingsPersistsImmediately() = runBlocking {
        val stateDir = tempFolder.newFolder("eq_state")
        val musicDir = tempFolder.newFolder("eq_music")
        val settingsFile = File(stateDir, "settings.json")

        val library = LibraryStore(
            directory = stateDir,
            appFolderDir = musicDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )
        val queues = QueueStore(stateDir)
        val history = PlayHistoryStore(stateDir)
        val engine = ThreadCheckingEngine(mainThreadRef)

        val controller = withContext(Dispatchers.Main) {
            PlayerController(
                context = null,
                library = library,
                queues = queues,
                history = history,
                engine = engine,
                settingsFile = settingsFile,
                settingsPersistenceDebounceMs = 400L,
            )
        }

        try {
            assertFalse(settingsFile.exists())

            var latestEq = EqSettings(enabled = true)
            withContext(Dispatchers.Main) {
                for (step in 1..10) {
                    latestEq = EqSettings(
                        enabled = true,
                        gains = List(10) { idx -> if (idx == 0) step.toFloat() else 0f },
                        preampDb = step * 0.5f,
                        presetName = null,
                    )
                    controller.updateEq(latestEq)
                }
            }

            // Debounced writer has not hit disk synchronously yet
            assertFalse("Expected debounced updateEq to defer disk write", settingsFile.exists())
            assertEquals(latestEq, controller.state.value.eq)

            // flushSettings() synchronously persists latest EQ immediately
            controller.flushSettings()
            assertTrue("Expected flushSettings() to write settingsFile", settingsFile.exists())
            val persisted = Persistence.load<EqSettings>(settingsFile)
            assertNotNull(persisted)
            assertEquals(latestEq, persisted)

            // Subsequent burst coalesces onto disk after debounce window without manual flush
            val finalEq = latestEq.copy(preampDb = -2.5f, presetName = "Custom")
            withContext(Dispatchers.Main) {
                controller.updateEq(latestEq.copy(preampDb = -1.0f))
                controller.updateEq(finalEq)
            }
            awaitCondition(timeoutMs = 2_000L) {
                Persistence.load<EqSettings>(settingsFile) == finalEq
            }
            assertEquals(finalEq, Persistence.load<EqSettings>(settingsFile))
        } finally {
            withContext(Dispatchers.Main) {
                controller.shutdown()
            }
        }
    }
}
