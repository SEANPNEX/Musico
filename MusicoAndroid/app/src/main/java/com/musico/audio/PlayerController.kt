package com.musico.audio

import android.content.ComponentName
import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import androidx.media3.common.MediaMetadata
import androidx.media3.session.MediaController
import androidx.media3.session.SessionToken
import com.google.common.util.concurrent.ListenableFuture
import com.musico.cloud.CloudErrorCode
import com.musico.cloud.CloudQualityOption
import com.musico.cloud.CloudSource
import com.musico.cloud.CloudSourceException
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.ResolvedStream
import com.musico.core.CoalescingJsonWriter
import com.musico.core.Persistence
import com.musico.model.EqSettings
import com.musico.model.PlayQueue
import com.musico.model.RepeatMode
import com.musico.model.SleepMode
import com.musico.model.Track
import com.musico.model.TrackSortOrder
import com.musico.model.compareTracks
import com.musico.store.LibraryStore
import com.musico.store.PlayHistoryStore
import com.musico.store.QueueStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.max

sealed interface PlaybackError {
    data class ConsecutiveFailures(val count: Int) : PlaybackError
    data class TrackFailed(val title: String?) : PlaybackError
    data class EngineError(val message: String?) : PlaybackError
    data object ExtensionUnavailable : PlaybackError
}

data class RemovedQueueEntry(
    val queueId: String,
    val trackId: String,
    val index: Int,
    val wasCurrent: Boolean,
    val positionSec: Double,
    val wasPlaying: Boolean,
)

data class PlaybackProgress(
    val currentTimeSec: Double = 0.0,
    val durationSec: Double = 0.0,
)

data class PlayerUiState(
    val currentTrack: Track? = null,
    val isPlaying: Boolean = false,
    val errorMessage: String? = null,
    val playbackError: PlaybackError? = null,
    val sleepMode: SleepMode = SleepMode.Off,
    val eq: EqSettings = EqSettings(),
    val isLoadingCloud: Boolean = false,
    val isCloudAutoplayPending: Boolean = false,
    val currentStreamQualityLabel: String? = null,
    val currentStreamQualityId: String? = null,
    val availableStreamQualities: List<CloudQualityOption> = emptyList(),
)

/**
 * Drives playback from [QueueStore], tracks listening history, enforces sleep timer,
 * persists EQ settings, and connects with [MusicoPlaybackService].
 */
class PlayerController(
    private val context: Context?,
    private val library: LibraryStore,
    private val queues: QueueStore,
    private val history: PlayHistoryStore,
    private val engine: AudioPlaybackEngine,
    private val settingsFile: File,
    private val cloudResolver: CloudStreamResolver = CloudStreamResolver(),
    settingsPersistenceDebounceMs: Long = 0L,
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val _state: MutableStateFlow<PlayerUiState>
    val state: StateFlow<PlayerUiState>

    private val _progress = MutableStateFlow(PlaybackProgress())
    val progress: StateFlow<PlaybackProgress> = _progress.asStateFlow()

    private val settingsWriter: CoalescingJsonWriter<EqSettings>

    private var listenedSec = 0.0
    private var playCounted = false
    private var markedRecent = false
    private var isLoaded = false

    private var tickerJob: Job? = null
    private var tickCount = 0
    private var sleepJob: Job? = null
    private var cloudLoadJob: Job? = null
    private var prefetchJob: Job? = null
    private var loadGeneration: Long = 0L
    private var cloudRetryTrackId: String? = null
    private var cloudRetryCount: Int = 0
    private var cloudAutoplayRequested: Boolean = false
    private var currentStreamTrackId: String? = null
    private var currentStreamCandidates: List<String> = emptyList()
    private var currentStreamCandidateIndex: Int = 0
    private var currentStreamHeaders: Map<String, String> = emptyMap()
    private var currentStreamMetadata: MediaMetadata? = null
    private var currentStreamExpiresAtEpochMs: Long = 0L
    private var pausedAtEpochMs: Long = 0L
    private var streamNeedsReloadOnResume: Boolean = false
    private var localRetryCount: Int = 0
    private var isRecoveringResume: Boolean = false
    private var suppressTransientNotPlaying: Boolean = false
    private var mediaControllerFuture: ListenableFuture<MediaController>? = null
    private var mediaController: MediaController? = null
    private val trackQualityOverrides = ConcurrentHashMap<String, String>()
    internal var clockMs: () -> Long = { System.currentTimeMillis() }

    init {
        val loadedEq = Persistence.load<EqSettings>(settingsFile) ?: EqSettings()
        engine.applyEq(loadedEq)
        _state = MutableStateFlow(PlayerUiState(eq = loadedEq))
        state = _state.asStateFlow()
        settingsWriter = CoalescingJsonWriter(
            file = settingsFile,
            debounceMs = settingsPersistenceDebounceMs,
            snapshotProvider = { _state.value.eq },
            writeFn = { value, target -> Persistence.save(value, target) },
        )

        engine.onTrackEnded = { trackDidEnd() }
        engine.onDurationChanged = { dur ->
            if (dur > 0.0) {
                _progress.update { it.copy(durationSec = dur) }
            }
        }
        engine.onIsPlayingChanged = { playing ->
            if (!playing && suppressTransientNotPlaying) {
                // Ignore transient pause callbacks emitted while swapping media items for autoplay.
            } else {
                if (playing) {
                    cloudRetryCount = 0
                    localRetryCount = 0
                    pausedAtEpochMs = 0L
                    streamNeedsReloadOnResume = false
                }
                if (_state.value.isPlaying != playing) {
                    _state.update { it.copy(isPlaying = playing) }
                }
            }
        }
        engine.onPlaybackError = { message ->
            val current = _state.value.currentTrack
            val resumePos = bestCurrentPosition()
            queues.setActivePosition(resumePos)
            val shouldPlay = _state.value.isPlaying || (_state.value.isLoadingCloud && cloudAutoplayRequested)
            if (!shouldPlay) {
                resetCloudStreamCandidates()
                engine.unload()
                isLoaded = false
                if (current?.isCloud == true) {
                    streamNeedsReloadOnResume = true
                }
                _progress.update { it.copy(currentTimeSec = resumePos) }
                _state.update {
                    it.copy(
                        isPlaying = false,
                        isLoadingCloud = false,
                        isCloudAutoplayPending = false,
                    )
                }
                stopTicker()
            } else if (current != null && current.isCloud) {
                var loadedFallback = false
                if (currentStreamTrackId == current.id) {
                    while (currentStreamCandidateIndex + 1 < currentStreamCandidates.size) {
                        val nextIdx = currentStreamCandidateIndex + 1
                        currentStreamCandidateIndex = nextIdx
                        val nextUrl = currentStreamCandidates[nextIdx]
                        val metadata = currentStreamMetadata ?: buildMediaMetadata(current)
                        val attemptOk = runCatching {
                            engine.unload()
                            engine.loadStream(nextUrl, currentStreamHeaders, metadata)
                            val dur = _progress.value.durationSec
                            if (resumePos > 0.0 && (dur <= 0.0 || resumePos < dur - 1.0)) {
                                engine.seekTo(resumePos)
                            }
                            if (shouldPlay) {
                                ensureMediaServiceConnected()
                                engine.play()
                                startTicker()
                            } else {
                                stopTicker()
                            }
                            isLoaded = true
                            _state.update {
                                it.copy(
                                    isPlaying = shouldPlay,
                                    isLoadingCloud = false,
                                    isCloudAutoplayPending = false,
                                    errorMessage = null,
                                    playbackError = null,
                                )
                            }
                        }.isSuccess
                        if (attemptOk) {
                            loadedFallback = true
                            break
                        }
                    }
                }
                if (!loadedFallback && cloudRetryCount < MAX_CLOUD_RECOVERY_ATTEMPTS) {
                    cloudRetryCount += 1
                    resetCloudStreamCandidates()
                    cloudResolver.invalidate(current, library.rootFor(current))
                    startCloudTrack(
                        track = current,
                        autoplay = true,
                        positionSec = resumePos,
                        forceRefresh = true,
                        consecutiveFailures = 0,
                    )
                } else if (!loadedFallback) {
                    resetCloudStreamCandidates()
                    engine.unload()
                    isLoaded = false
                    streamNeedsReloadOnResume = true
                    _progress.update { it.copy(currentTimeSec = resumePos) }
                    _state.update {
                        it.copy(
                            isPlaying = false,
                            isLoadingCloud = false,
                            isCloudAutoplayPending = false,
                            errorMessage = message,
                            playbackError = PlaybackError.EngineError(message),
                        )
                    }
                    stopTicker()
                }
            } else {
                val recoveredLocal = current != null && localRetryCount < 1 && run {
                    localRetryCount += 1
                    loadCurrent(autoplay = true, positionSec = resumePos)
                }
                if (!recoveredLocal) {
                    engine.unload()
                    isLoaded = false
                    _progress.update { it.copy(currentTimeSec = resumePos) }
                    _state.update {
                        it.copy(
                            isPlaying = false,
                            isLoadingCloud = false,
                            isCloudAutoplayPending = false,
                            errorMessage = message,
                            playbackError = PlaybackError.EngineError(message),
                        )
                    }
                    stopTicker()
                }
            }
        }
        library.onBeforeDeletingTracks = { ids -> prepareForDeletingTracks(ids) }
        library.onTracksRemoved = { ids -> tracksRemoved(ids) }
        library.onTracksRemapped = { idMap -> tracksRemapped(idMap) }
        library.onFolderAdded = { name, trackIds -> onFolderAdded(name, trackIds) }
        library.onTrackUpdated = { track -> onTrackUpdated(track) }
        if (library.referencedQueueTrackIdsProvider == null) {
            library.referencedQueueTrackIdsProvider = { queues.allReferencedTrackIds() }
        }
        if (queues.onReferencedTrackIdsChanged == null) {
            queues.onReferencedTrackIdsChanged = { ids -> library.pruneEphemeralTracks(ids) }
        }
        library.pruneEphemeralTracks(queues.allReferencedTrackIds())
    }

    private fun resetCloudStreamCandidates() {
        currentStreamTrackId = null
        currentStreamCandidates = emptyList()
        currentStreamCandidateIndex = 0
        currentStreamHeaders = emptyMap()
        currentStreamMetadata = null
        currentStreamExpiresAtEpochMs = 0L
    }

    fun shutdown() {
        loadGeneration += 1
        cloudLoadJob?.cancel()
        cloudLoadJob = null
        prefetchJob?.cancel()
        prefetchJob = null
        resetCloudStreamCandidates()
        stopTicker()
        sleepJob?.cancel()
        sleepJob = null
        settingsWriter.close()
        mediaControllerFuture?.let { future ->
            runCatching { MediaController.releaseFuture(future) }
        }
        mediaControllerFuture = null
        mediaController = null
        engine.onTrackEnded = null
        engine.onDurationChanged = null
        engine.onIsPlayingChanged = null
        engine.onPlaybackError = null
        engine.unload()
        _state.update { it.copy(isPlaying = false, isCloudAutoplayPending = false) }
        scope.cancel()
    }

    private fun startTicker() {
        if (tickerJob?.isActive == true) return
        tickerJob = scope.launch {
            while (isActive) {
                delay(TICK_INTERVAL_MS)
                tick()
            }
        }
    }

    private fun stopTicker() {
        tickerJob?.cancel()
        tickerJob = null
    }

    private fun ensureMediaServiceConnected() {
        val ctx = context ?: return
        if (mediaController?.isConnected == true) return
        val existingFuture = mediaControllerFuture
        if (existingFuture != null && !existingFuture.isDone) return
        runCatching {
            val token = SessionToken(
                ctx,
                ComponentName(ctx, MusicoPlaybackService::class.java),
            )
            val future = MediaController.Builder(ctx, token)
                .setListener(object : MediaController.Listener {
                    override fun onDisconnected(controller: MediaController) {
                        if (mediaController === controller) {
                            mediaController = null
                            mediaControllerFuture = null
                        }
                    }
                })
                .buildAsync()
            mediaControllerFuture = future
            future.addListener(
                {
                    runCatching {
                        mediaController = future.get()
                    }.onFailure {
                        if (mediaControllerFuture === future) {
                            mediaControllerFuture = null
                        }
                    }
                },
                ContextCompat.getMainExecutor(ctx),
            )
        }
    }

    private fun bestCurrentPosition(): Double {
        val progressVal = _progress.value
        val candidate = if (isLoaded && !engine.needsReloadToPlay) {
            val engTime = engine.currentTimeSec
            if (engTime > 0.0 || progressVal.currentTimeSec == 0.0) engTime else progressVal.currentTimeSec
        } else if (progressVal.currentTimeSec > 0.0) {
            progressVal.currentTimeSec
        } else {
            queues.active.positionSec
        }
        if (!candidate.isFinite()) return 0.0
        val clamped = candidate.coerceAtLeast(0.0)
        return if (progressVal.durationSec > 0.0) clamped.coerceAtMost(progressVal.durationSec) else clamped
    }

    private fun shouldRefreshCloudStreamOnResume(): Boolean {
        if (streamNeedsReloadOnResume || engine.needsReloadToPlay) return true
        val now = clockMs()
        if (currentStreamExpiresAtEpochMs > 0L &&
            (now + STREAM_EXPIRY_SAFETY_MARGIN_MS) >= currentStreamExpiresAtEpochMs
        ) {
            return true
        }
        if (pausedAtEpochMs > 0L &&
            (now - pausedAtEpochMs) >= IDLE_STREAM_REFRESH_THRESHOLD_MS
        ) {
            return true
        }
        return false
    }

    private fun buildMediaMetadata(track: Track): MediaMetadata {
        val builder = MediaMetadata.Builder()
            .setTitle(track.title)
            .setArtist(track.artist)
            .setAlbumTitle(track.album)
            .setAlbumArtist(track.albumArtist)
        val artFile = library.artwork.file(track.artworkKey)
        if (artFile != null) {
            builder.setArtworkUri(Uri.fromFile(artFile))
        }
        return builder.build()
    }

    private fun loadCurrent(autoplay: Boolean, positionSec: Double): Boolean {
        isLoaded = false
        resetCloudStreamCandidates()
        val id = queues.active.currentTrackId ?: return false
        val track = library.track(id) ?: return false

        _progress.value = PlaybackProgress(
            currentTimeSec = 0.0,
            durationSec = track.durationSec,
        )
        _state.update {
            it.copy(
                currentTrack = track,
                currentStreamQualityLabel = null,
                currentStreamQualityId = null,
                availableStreamQualities = emptyList(),
            )
        }

        val uri = library.uriFor(track)
        val localFile = if (uri == null) library.localFileFor(track) else null
        if (uri == null && localFile == null) return false

        val prevSuppress = suppressTransientNotPlaying
        if (autoplay) suppressTransientNotPlaying = true
        try {
            try {
                if (uri != null) {
                    engine.load(uri, buildMediaMetadata(track))
                } else {
                    engine.loadFile(localFile!!, buildMediaMetadata(track))
                }
            } catch (_: Exception) {
                return false
            }

            isLoaded = true
            streamNeedsReloadOnResume = false
            localRetryCount = 0
            if (autoplay) pausedAtEpochMs = 0L
            listenedSec = 0.0
            playCounted = false
            markedRecent = false

            val resolvedDur = if (engine.durationSec > 0.0) engine.durationSec else track.durationSec
            if (positionSec > 0.0 && (resolvedDur <= 0.0 || positionSec < resolvedDur - 1.0)) {
                engine.seekTo(positionSec)
            }
            val currentPos = if (positionSec > 0.0) positionSec else engine.currentTimeSec

            if (autoplay) {
                ensureMediaServiceConnected()
                engine.play()
                startTicker()
            } else {
                stopTicker()
            }

            _progress.value = PlaybackProgress(
                currentTimeSec = currentPos,
                durationSec = resolvedDur,
            )
            _state.update {
                it.copy(
                    currentTrack = track,
                    isPlaying = autoplay,
                    isLoadingCloud = false,
                    isCloudAutoplayPending = false,
                )
            }
        } finally {
            suppressTransientNotPlaying = prevSuppress
        }
        prefetchNextCloudTrack()
        return true
    }

    private fun startCurrent(
        autoplay: Boolean,
        positionSec: Double = 0.0,
        initialFailures: Int = 0,
    ) {
        loadGeneration += 1
        cloudLoadJob?.cancel()
        cloudLoadJob = null

        var failures = initialFailures
        var pos = positionSec
        while (true) {
            val id = queues.active.currentTrackId
            if (id == null) {
                clearPlayback()
                return
            }
            val track = library.track(id)
            if (track != null && track.isCloud) {
                if (cloudRetryTrackId != track.id) {
                    cloudRetryTrackId = track.id
                    cloudRetryCount = 0
                }
                startCloudTrack(
                    track = track,
                    autoplay = autoplay,
                    positionSec = pos,
                    forceRefresh = false,
                    consecutiveFailures = failures,
                )
                return
            }
            if (loadCurrent(autoplay = autoplay, positionSec = pos)) {
                return
            }
            pos = 0.0
            failures += 1
            var advanced: String? = null
            if (failures < MAX_CONSECUTIVE_FAILURES) {
                queues.updateActive { queue ->
                    val (updated, nextId) = queue.next(auto = false)
                    advanced = nextId
                    updated
                }
            }
            if (advanced == null) {
                stopOnConsecutiveFailures(failures)
                return
            }
        }
    }

    private fun startCloudTrack(
        track: Track,
        autoplay: Boolean,
        positionSec: Double,
        forceRefresh: Boolean,
        consecutiveFailures: Int,
        explicitQualityId: String? = null,
    ) {
        val gen = ++loadGeneration
        cloudLoadJob?.cancel()
        cloudAutoplayRequested = autoplay
        isLoaded = false
        resetCloudStreamCandidates()
        engine.unload()
        stopTicker()

        val initialRoot = library.rootFor(track)
        val initialProvider = cloudResolver.providerFor(track, initialRoot)
        val initialQualities = initialProvider?.availableQualities.orEmpty()
        val requestedQuality = if (initialQualities.isNotEmpty()) {
            val candidate = explicitQualityId ?: trackQualityOverrides[track.id]
            candidate?.takeIf { qId -> initialQualities.any { it.id == qId } }
        } else {
            null
        }
        val initialTargetQualityId = requestedQuality
            ?: cloudResolver.effectiveQualityId(track, initialRoot, CloudStreamPurpose.STREAM, null)
        val initialTargetLabel = if (initialQualities.isEmpty()) {
            null
        } else {
            initialTargetQualityId?.let { qId ->
                initialQualities.firstOrNull { it.id == qId }?.compactLabel ?: qId
            }
        }

        _progress.value = PlaybackProgress(
            currentTimeSec = positionSec.coerceAtLeast(0.0),
            durationSec = track.durationSec,
        )
        _state.update {
            it.copy(
                currentTrack = track,
                isPlaying = false,
                isLoadingCloud = true,
                isCloudAutoplayPending = autoplay,
                currentStreamQualityLabel = initialTargetLabel,
                currentStreamQualityId = initialTargetQualityId,
                availableStreamQualities = initialQualities,
            )
        }

        cloudLoadJob = scope.launch {
            val root = library.rootFor(track)
            val provider = cloudResolver.providerFor(track, root)
            val availableQualities = provider?.availableQualities.orEmpty()
            val resolved = try {
                Result.success(
                    withContext(Dispatchers.IO) {
                        cloudResolver.resolve(
                            track = track,
                            root = root,
                            forceRefresh = forceRefresh,
                            purpose = CloudStreamPurpose.STREAM,
                            requestedQualityId = requestedQuality,
                        )
                    }
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Exception) {
                Result.failure(err)
            }
            if (gen != loadGeneration || !isActive) return@launch

            val stream: ResolvedStream? = resolved.getOrNull()
            if (stream != null) {
                val isFileEmbedded = library.isFileEmbeddedTrack(track, root)
                val cachedAudioFile = if (isFileEmbedded) {
                    runCatching {
                        val fileUri = stream.url.takeIf { it.startsWith("file://") }?.let { java.io.File(java.net.URI(it)) }
                        fileUri?.takeIf { it.isFile }
                    }.getOrNull()
                } else {
                    null
                }
                val effectiveTrack = if (cachedAudioFile != null) {
                    library.enrichCloudTrackFromFile(track.id, cachedAudioFile) ?: track
                } else {
                    track
                }
                if (cachedAudioFile == null &&
                    isFileEmbedded &&
                    stream.url.startsWith("http", ignoreCase = true) &&
                    effectiveTrack.effectiveMetadataOrigin() == com.musico.model.TrackMetadataOrigin.FILENAME_FALLBACK
                ) {
                    scope.launch(Dispatchers.IO) {
                        library.probeCloudTrackImmediately(track.id, ignoreWifiGate = true)
                    }
                }
                val candidates = buildList {
                    if (stream.url.isNotBlank()) add(stream.url)
                    stream.fallbackUrls.forEach { fb ->
                        if (fb.isNotBlank() && fb !in this) add(fb)
                    }
                }
                val streamMeta = buildMediaMetadata(effectiveTrack)
                currentStreamTrackId = effectiveTrack.id
                currentStreamCandidates = candidates
                currentStreamCandidateIndex = 0
                currentStreamHeaders = stream.headers
                currentStreamMetadata = streamMeta
                try {
                    if (candidates.isEmpty()) {
                        throw IllegalStateException("No playable stream URL.")
                    }
                    val prevSuppress = suppressTransientNotPlaying
                    if (autoplay) suppressTransientNotPlaying = true
                    try {
                        var loadErr: Exception? = null
                        var loadedIndex = -1
                        for (idx in candidates.indices) {
                            currentStreamCandidateIndex = idx
                            try {
                                if (idx > 0) engine.unload()
                                engine.loadStream(candidates[idx], stream.headers, streamMeta)
                                loadedIndex = idx
                                loadErr = null
                                break
                            } catch (err: Exception) {
                                loadErr = err
                            }
                        }
                        if (loadedIndex < 0) {
                            throw loadErr ?: IllegalStateException("No playable stream URL.")
                        }
                        isLoaded = true
                        currentStreamExpiresAtEpochMs = stream.expiresAtEpochMs
                        streamNeedsReloadOnResume = false
                        if (autoplay) pausedAtEpochMs = 0L
                        listenedSec = 0.0
                        playCounted = false
                        markedRecent = false

                        val resolvedDur = if (engine.durationSec > 0.0) engine.durationSec else track.durationSec
                        if (positionSec > 0.0 && (resolvedDur <= 0.0 || positionSec < resolvedDur - 1.0)) {
                            engine.seekTo(positionSec)
                        }
                        val currentPos = if (positionSec > 0.0) positionSec else engine.currentTimeSec

                        if (autoplay) {
                            ensureMediaServiceConnected()
                            engine.play()
                            startTicker()
                        } else {
                            stopTicker()
                        }

                        val actualQualityId = stream.actualQuality?.takeIf { it.isNotBlank() }
                            ?: requestedQuality
                            ?: cloudResolver.effectiveQualityId(track, root, CloudStreamPurpose.STREAM, null)
                        val qualityLabel = if (availableQualities.isEmpty()) {
                            null
                        } else {
                            stream.qualityLabel?.trim()?.takeIf { it.isNotEmpty() }
                                ?: actualQualityId?.let { qId ->
                                    availableQualities.firstOrNull { it.id == qId }?.compactLabel ?: qId
                                }
                        }

                        _progress.value = PlaybackProgress(
                            currentTimeSec = currentPos,
                            durationSec = resolvedDur,
                        )
                        _state.update {
                            it.copy(
                                currentTrack = effectiveTrack,
                                isPlaying = autoplay,
                                isLoadingCloud = false,
                                isCloudAutoplayPending = false,
                                currentStreamQualityLabel = qualityLabel,
                                currentStreamQualityId = actualQualityId,
                                availableStreamQualities = availableQualities,
                            )
                        }
                    } finally {
                        suppressTransientNotPlaying = prevSuppress
                    }
                    prefetchNextCloudTrack()
                    return@launch
                } catch (_: Exception) {
                    cloudResolver.invalidate(track, root)
                }
            }

            if (gen != loadGeneration || !isActive) return@launch
            val cloudErr = resolved.exceptionOrNull() as? CloudSourceException
            if (cloudErr?.code == CloudErrorCode.EXTENSION_UNAVAILABLE) {
                stopOnExtensionUnavailable(cloudErr)
                return@launch
            }
            val nextFailures = consecutiveFailures + 1
            var advanced: String? = null
            if (nextFailures < MAX_CONSECUTIVE_FAILURES) {
                queues.updateActive { queue ->
                    val (updated, nextId) = queue.next(auto = false)
                    advanced = nextId
                    updated
                }
            }
            if (advanced == null) {
                stopOnConsecutiveFailures(nextFailures)
            } else {
                startCurrent(autoplay = autoplay, positionSec = 0.0, initialFailures = nextFailures)
            }
        }
    }

    private fun stopOnExtensionUnavailable(err: CloudSourceException) {
        engine.unload()
        stopTicker()
        isLoaded = false
        _state.value = _state.value.copy(
            isPlaying = false,
            isLoadingCloud = false,
            isCloudAutoplayPending = false,
            errorMessage = err.message,
            playbackError = PlaybackError.ExtensionUnavailable,
        )
    }

    private fun stopOnConsecutiveFailures(failures: Int) {
        engine.unload()
        stopTicker()
        isLoaded = false
        val title = _state.value.currentTrack?.title ?: "This song"
        val message = if (failures > 1) {
            "Playback stopped: $failures songs in a row could not be played."
        } else {
            "“$title” could not be played."
        }
        val structuredError = if (failures > 1) {
            PlaybackError.ConsecutiveFailures(failures)
        } else {
            PlaybackError.TrackFailed(_state.value.currentTrack?.title)
        }
        _state.value = _state.value.copy(
            isPlaying = false,
            isLoadingCloud = false,
            isCloudAutoplayPending = false,
            errorMessage = message,
            playbackError = structuredError,
        )
    }

    private fun prefetchNextCloudTrack() {
        val nextIndex = queues.active.upcomingIndices.firstOrNull() ?: return
        val nextId = queues.active.trackIds.getOrNull(nextIndex) ?: return
        val nextTrack = library.track(nextId) ?: return
        if (!nextTrack.isCloud) return
        val root = library.rootFor(nextTrack)
        val overrideQuality = trackQualityOverrides[nextTrack.id]
        prefetchJob?.cancel()
        prefetchJob = scope.launch(Dispatchers.IO) {
            cloudResolver.prefetch(nextTrack, root, requestedQualityId = overrideQuality)
        }
    }

    /**
     * Switches audio quality strictly for the currently playing cloud track,
     * preserving playback position and play/pause state without changing folder or extension defaults.
     */
    fun switchCurrentTrackQuality(qualityId: String) {
        val current = _state.value.currentTrack ?: return
        if (!current.isCloud) return
        val root = library.rootFor(current)
        val available = _state.value.availableStreamQualities.ifEmpty {
            cloudResolver.providerFor(current, root)?.availableQualities.orEmpty()
        }
        val cleanId = qualityId.trim()
        if (available.none { it.id == cleanId }) return

        val resumePos = (if (isLoaded) engine.currentTimeSec else _progress.value.currentTimeSec).coerceAtLeast(0.0)
        val shouldPlay = isActiveOrLoadingToPlay
        trackQualityOverrides[current.id] = cleanId
        cloudRetryCount = 0
        startCloudTrack(
            track = current,
            autoplay = shouldPlay,
            positionSec = resumePos,
            forceRefresh = true,
            consecutiveFailures = 0,
            explicitQualityId = cleanId,
        )
    }

    fun trackQualityOverrideFor(trackId: String): String? = trackQualityOverrides[trackId]

    private fun clearPlayback() {
        loadGeneration += 1
        cloudLoadJob?.cancel()
        cloudLoadJob = null
        resetCloudStreamCandidates()
        engine.unload()
        stopTicker()
        isLoaded = false
        _progress.value = PlaybackProgress()
        _state.update {
            it.copy(
                currentTrack = null,
                isPlaying = false,
                isLoadingCloud = false,
                isCloudAutoplayPending = false,
                currentStreamQualityLabel = null,
                currentStreamQualityId = null,
                availableStreamQualities = emptyList(),
            )
        }
    }

    fun play(ids: List<String>, startAt: Int) {
        if (ids.isEmpty()) return
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        queues.updateActive { it.replace(ids, startAt) }
        startCurrent(autoplay = true)
    }

    fun playInNewQueue(ids: List<String>, startAt: Int = 0, name: String? = null) {
        if (ids.isEmpty()) return
        persistPosition()
        queues.addQueue(
            name = name,
            trackIds = ids,
            startAt = startAt,
            activate = true,
        )
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        startCurrent(autoplay = true)
    }

    fun playInNamedQueue(
        name: String,
        ids: List<String>,
        startAt: Int = 0,
        shuffle: Boolean = false,
    ) {
        if (ids.isEmpty()) return
        persistPosition()
        val (newId, _) = queues.createOrReplaceQueue(
            name = name,
            trackIds = ids,
            startAt = startAt,
        )
        queues.setActive(newId)
        if (shuffle) {
            queues.update(newId) { it.withShuffle(true) }
        }
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        startCurrent(autoplay = true)
    }

    fun syncNamedQueue(name: String, ids: List<String>) {
        if (ids.isEmpty()) return
        val active = queues.active
        if (active.name == name) {
            if (active.trackIds == ids) return
            val currentId = active.currentTrackId
            if (currentId != null && currentId in ids) {
                val nextIndex = ids.indexOf(currentId)
                queues.update(active.id) { queue ->
                    queue.copy(
                        trackIds = ids.toList(),
                        currentIndex = nextIndex,
                    ).withShuffle(queue.shuffle)
                }
                return
            }
        }
        queues.createOrReplaceQueue(
            name = name,
            trackIds = ids,
            startAt = 0,
        )
    }

    fun onFolderAdded(folderName: String, trackIds: List<String>) {
        scope.launch {
            val active = queues.active
            if (trackIds.isNotEmpty() && active.name == folderName) {
                val currentId = active.currentTrackId
                if (currentId != null && currentId in trackIds && (isLoaded || _state.value.isLoadingCloud || _state.value.isPlaying)) {
                    if (active.trackIds != trackIds) {
                        val nextIndex = trackIds.indexOf(currentId)
                        queues.update(active.id) { queue ->
                            queue.copy(
                                trackIds = trackIds.toList(),
                                currentIndex = nextIndex,
                            ).withShuffle(queue.shuffle)
                        }
                    }
                    return@launch
                }
            }
            val (_, wasActive) = queues.createOrReplaceQueue(
                name = folderName,
                trackIds = trackIds,
                startAt = 0,
            )
            if (wasActive) {
                if (trackIds.isEmpty()) {
                    clearPlayback()
                } else {
                    startCurrent(autoplay = isActiveOrLoadingToPlay)
                }
            }
        }
    }

    internal fun onTrackUpdated(updatedTrack: Track) {
        scope.launch {
            _state.update { current ->
                if (current.currentTrack?.id == updatedTrack.id) {
                    current.copy(currentTrack = updatedTrack)
                } else {
                    current
                }
            }
        }
    }

    fun playNext(ids: List<String>) {
        if (ids.isEmpty()) return
        val wasEmpty = queues.active.currentTrackId == null
        queues.updateActive { it.insertNext(ids) }
        if (wasEmpty) {
            startCurrent(autoplay = true)
        }
    }

    fun addToQueue(ids: List<String>, queueId: String? = null) {
        if (ids.isEmpty()) return
        val target = queueId ?: queues.state.value.activeId
        val startsPlayback = target == queues.state.value.activeId && queues.active.currentTrackId == null
        queues.update(target) { it.append(ids) }
        if (startsPlayback) {
            startCurrent(autoplay = true)
        }
    }

    private val isActiveOrLoadingToPlay: Boolean
        get() = _state.value.isPlaying || (_state.value.isLoadingCloud && cloudAutoplayRequested)

    fun togglePlayPause() {
        if (_state.value.isPlaying && engine.needsReloadToPlay) {
            _state.value = _state.value.copy(isPlaying = false)
            stopTicker()
        }
        if (isActiveOrLoadingToPlay) pause() else resume()
    }

    fun resume() {
        if (_state.value.isPlaying && engine.needsReloadToPlay) {
            _state.value = _state.value.copy(isPlaying = false)
            stopTicker()
        }
        if (_state.value.isPlaying) return
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        if (_state.value.isLoadingCloud) {
            cloudAutoplayRequested = true
            _state.value = _state.value.copy(isCloudAutoplayPending = true)
            return
        }
        val current = _state.value.currentTrack
        val resumePos = bestCurrentPosition()
        cloudRetryCount = 0
        localRetryCount = 0

        if (isLoaded && current != null && current.isCloud && shouldRefreshCloudStreamOnResume()) {
            pausedAtEpochMs = 0L
            streamNeedsReloadOnResume = false
            cloudResolver.invalidate(current, library.rootFor(current))
            startCloudTrack(
                track = current,
                autoplay = true,
                positionSec = resumePos,
                forceRefresh = true,
                consecutiveFailures = 0,
            )
            return
        }

        if (isLoaded && !streamNeedsReloadOnResume && !engine.needsReloadToPlay) {
            pausedAtEpochMs = 0L
            ensureMediaServiceConnected()
            val playOk = runCatching { engine.play() }.isSuccess && !engine.needsReloadToPlay
            if (playOk) {
                startTicker()
                _state.value = _state.value.copy(isPlaying = true)
                return
            }
            if (!isRecoveringResume) {
                isRecoveringResume = true
                try {
                    isLoaded = false
                    queues.setActivePosition(resumePos)
                    if (current != null && current.isCloud) {
                        cloudResolver.invalidate(current, library.rootFor(current))
                        startCloudTrack(
                            track = current,
                            autoplay = true,
                            positionSec = resumePos,
                            forceRefresh = true,
                            consecutiveFailures = 0,
                        )
                    } else {
                        startCurrent(autoplay = true, positionSec = resumePos)
                    }
                    return
                } finally {
                    isRecoveringResume = false
                }
            }
            return
        }

        val needsForceRefresh = streamNeedsReloadOnResume
        pausedAtEpochMs = 0L
        streamNeedsReloadOnResume = false
        if (needsForceRefresh && current != null && current.isCloud) {
            cloudResolver.invalidate(current, library.rootFor(current))
            startCloudTrack(
                track = current,
                autoplay = true,
                positionSec = resumePos,
                forceRefresh = true,
                consecutiveFailures = 0,
            )
        } else {
            startCurrent(autoplay = true, positionSec = resumePos)
        }
    }

    fun pause() {
        cloudAutoplayRequested = false
        pausedAtEpochMs = clockMs()
        if (!_state.value.isPlaying) {
            if (_state.value.isCloudAutoplayPending) {
                _state.value = _state.value.copy(isCloudAutoplayPending = false)
            }
            return
        }
        engine.pause()
        stopTicker()
        val nowPos = engine.currentTimeSec
        _progress.update { it.copy(currentTimeSec = nowPos) }
        _state.update {
            it.copy(
                isPlaying = false,
                isCloudAutoplayPending = false,
            )
        }
        persistPosition()
    }

    fun next() {
        val wasPlaying = isActiveOrLoadingToPlay
        var advanced: String? = null
        queues.updateActive { queue ->
            val (updated, nextId) = queue.next(auto = false)
            advanced = nextId
            updated
        }
        if (advanced != null) {
            startCurrent(autoplay = wasPlaying)
        }
    }

    fun previous() {
        if (isLoaded && engine.currentTimeSec > RESTART_THRESHOLD_SEC) {
            seek(0.0)
            return
        }
        val wasPlaying = isActiveOrLoadingToPlay
        queues.updateActive { it.previous().first }
        startCurrent(autoplay = wasPlaying)
    }

    fun seek(timeSec: Double) {
        if (!isLoaded) return
        engine.seekTo(timeSec)
        val clamped = timeSec.coerceAtLeast(0.0)
        queues.setActivePosition(clamped)
        _progress.update { it.copy(currentTimeSec = clamped) }
    }

    fun jump(index: Int) {
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        queues.updateActive { it.jump(index) }
        startCurrent(autoplay = true)
    }

    fun toggleShuffle() {
        queues.updateActive { it.withShuffle(!it.shuffle) }
    }

    fun cycleRepeat() {
        queues.updateActive { queue ->
            val nextMode = when (queue.repeatMode) {
                RepeatMode.OFF -> RepeatMode.ALL
                RepeatMode.ALL -> RepeatMode.ONE
                RepeatMode.ONE -> RepeatMode.OFF
            }
            queue.copy(repeatMode = nextMode)
        }
    }

    fun noteListening(seconds: Double) {
        val track = _state.value.currentTrack ?: return
        if (!isLoaded) return
        listenedSec += seconds
        if (track.isEphemeral || Track.isEphemeralId(track.id)) return
        history.addListening(seconds)
        if (!markedRecent && listenedSec >= RECENT_AFTER_SEC) {
            markedRecent = true
            history.markStarted(track.id)
        }
        val dur = _progress.value.durationSec
        if (!playCounted && dur > 0.0 && listenedSec >= dur / 2.0) {
            countPlay(track)
        }
    }

    private fun countPlay(track: Track) {
        if (track.isEphemeral || Track.isEphemeralId(track.id)) return
        playCounted = true
        markedRecent = true
        history.recordPlay(track.id)
    }

    fun trackDidEnd() {
        val track = _state.value.currentTrack
        if (isLoaded && !playCounted && track != null) {
            countPlay(track)
        }
        val stopAfter = _state.value.sleepMode == SleepMode.EndOfTrack
        if (stopAfter) {
            setSleep(SleepMode.Off)
        }
        var advanced: String? = null
        queues.updateActive { queue ->
            val (updated, nextId) = queue.next(auto = true)
            advanced = nextId
            updated
        }
        if (advanced != null) {
            startCurrent(autoplay = !stopAfter)
        } else {
            engine.pause()
            engine.seekTo(0.0)
            stopTicker()
            _progress.update { it.copy(currentTimeSec = 0.0) }
            _state.update { it.copy(isPlaying = false) }
            persistPosition()
        }
    }

    fun playTrack(inQueue: String, index: Int) {
        val targetQueue = queues.state.value.queues.firstOrNull { it.id == inQueue } ?: return
        if (index !in targetQueue.trackIds.indices) return
        if (queues.state.value.activeId != inQueue) {
            persistPosition()
            queues.setActive(inQueue)
        }
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        queues.update(inQueue) { it.jump(index) }
        startCurrent(autoplay = true)
    }

    fun switchQueue(id: String) {
        if (id == queues.state.value.activeId) return
        val wasPlaying = isActiveOrLoadingToPlay
        persistPosition()
        queues.setActive(id)
        _state.value = _state.value.copy(errorMessage = null, playbackError = null)
        startCurrent(autoplay = wasPlaying, positionSec = queues.active.positionSec)
    }

    fun deleteQueue(id: String) {
        val wasActive = id == queues.state.value.activeId
        queues.delete(id)
        if (wasActive && queues.state.value.activeId != id) {
            clearPlayback()
        }
    }

    fun removeFromQueue(index: Int, queueId: String = queues.state.value.activeId) {
        val targetQueue = queues.state.value.queues.firstOrNull { it.id == queueId } ?: return
        val isActiveQueue = queueId == queues.state.value.activeId
        val removingCurrent = isActiveQueue && index == targetQueue.currentIndex
        val wasPlaying = isActiveOrLoadingToPlay
        queues.update(queueId) { it.removeAt(index) }
        if (removingCurrent) {
            startCurrent(autoplay = wasPlaying)
        }
    }

    fun removeFromQueueWithUndo(index: Int, queueId: String = queues.state.value.activeId): RemovedQueueEntry? {
        val targetQueue = queues.state.value.queues.firstOrNull { it.id == queueId } ?: return null
        val trackId = targetQueue.trackIds.getOrNull(index) ?: return null
        val wasCurrent = queueId == queues.state.value.activeId && index == targetQueue.currentIndex
        val wasPlaying = isActiveOrLoadingToPlay
        val posSec = if (wasCurrent && isLoaded) engine.currentTimeSec else targetQueue.positionSec
        val entry = RemovedQueueEntry(
            queueId = queueId,
            trackId = trackId,
            index = index,
            wasCurrent = wasCurrent,
            positionSec = posSec,
            wasPlaying = wasPlaying,
        )
        removeFromQueue(index, queueId)
        return entry
    }

    fun restoreToQueue(entry: RemovedQueueEntry) {
        queues.state.value.queues.firstOrNull { it.id == entry.queueId } ?: return
        queues.update(entry.queueId) {
            it.restoreAt(
                index = entry.index,
                trackId = entry.trackId,
                makeCurrent = entry.wasCurrent,
                restoredPositionSec = entry.positionSec,
            )
        }
        if (entry.wasCurrent && entry.queueId == queues.state.value.activeId) {
            startCurrent(autoplay = entry.wasPlaying, positionSec = entry.positionSec)
        }
    }

    fun moveInQueue(fromIndex: Int, toIndex: Int, queueId: String = queues.state.value.activeId) {
        queues.update(queueId) { it.move(fromIndex, toIndex) }
    }

    fun reorderQueue(newOrderIndices: List<Int>, queueId: String = queues.state.value.activeId) {
        queues.update(queueId) { it.reorder(newOrderIndices, TrackSortOrder.CUSTOM) }
    }

    fun sortQueue(sortOrder: TrackSortOrder, queueId: String? = null) {
        val targetId = queueId ?: queues.state.value.activeId
        if (sortOrder == TrackSortOrder.CUSTOM) {
            queues.update(targetId) { it.copy(sortOrder = TrackSortOrder.CUSTOM) }
            return
        }
        val playCounts: (String) -> Int = { history.count(it) }
        queues.update(targetId) { queue ->
            val sortedIndices = queue.trackIds.indices.sortedWith { idxA, idxB ->
                val trackA = library.track(queue.trackIds[idxA])
                val trackB = library.track(queue.trackIds[idxB])
                when {
                    trackA == null && trackB == null -> 0
                    trackA == null -> 1
                    trackB == null -> -1
                    else -> compareTracks(trackA, trackB, sortOrder, playCounts)
                }
            }
            queue.reorder(sortedIndices, sortOrder)
        }
    }

    fun clearQueue(queueId: String = queues.state.value.activeId) {
        val isActiveQueue = queueId == queues.state.value.activeId
        queues.update(queueId) { it.replace(emptyList(), 0) }
        if (isActiveQueue) {
            clearPlayback()
        }
    }

    fun restoreQueueSnapshot(snapshot: PlayQueue) {
        val existing = queues.state.value.queues.firstOrNull { it.id == snapshot.id } ?: return
        if (existing.trackIds.isNotEmpty()) return
        queues.update(snapshot.id) { snapshot }
        if (snapshot.id == queues.state.value.activeId && snapshot.currentTrackId != null) {
            startCurrent(autoplay = false, positionSec = snapshot.positionSec)
        }
    }

    private fun prepareForDeletingTracks(ids: Set<String>) {
        if (ids.isEmpty()) return
        val currentId = _state.value.currentTrack?.id ?: queues.active.currentTrackId
        if (currentId == null || currentId !in ids) return

        val mainLooper = Looper.getMainLooper()
        if (context != null && mainLooper != null && Looper.myLooper() != mainLooper) {
            val latch = java.util.concurrent.CountDownLatch(1)
            Handler(mainLooper).post {
                try {
                    unloadForDeletion()
                } finally {
                    latch.countDown()
                }
            }
            runCatching { latch.await(2, java.util.concurrent.TimeUnit.SECONDS) }
        } else {
            unloadForDeletion()
        }
    }

    private fun unloadForDeletion() {
        loadGeneration += 1
        cloudLoadJob?.cancel()
        cloudLoadJob = null
        engine.unload()
        stopTicker()
        isLoaded = false
        _state.value = _state.value.copy(
            isPlaying = false,
            isLoadingCloud = false,
        )
    }

    internal fun tracksRemoved(ids: Set<String>) {
        if (ids.isEmpty()) return
        scope.launch {
            val currentRemoved = _state.value.currentTrack?.id?.let { it in ids } ?: false
            val wasPlaying = isActiveOrLoadingToPlay
            ids.forEach { trackQualityOverrides.remove(it) }
            queues.removeTracks(ids)
            history.removeTracks(ids)
            if (currentRemoved) {
                startCurrent(autoplay = wasPlaying)
            }
        }
    }

    fun tracksRemapped(idMap: Map<String, String>) {
        if (idMap.isEmpty()) return
        scope.launch {
            for ((oldId, newId) in idMap) {
                trackQualityOverrides.remove(oldId)?.let { q ->
                    trackQualityOverrides.putIfAbsent(newId, q)
                }
            }
            queues.remapTracks(idMap)
            history.remapTracks(idMap)
            val current = _state.value.currentTrack
            val mappedCurrentId = current?.id?.let { idMap[it] }
            if (mappedCurrentId != null) {
                library.track(mappedCurrentId)?.let { updated ->
                    _state.update { stateVal ->
                        if (stateVal.currentTrack?.id == current.id) {
                            stateVal.copy(currentTrack = updated)
                        } else {
                            stateVal
                        }
                    }
                }
            }
        }
    }

    fun setSleep(mode: SleepMode) {
        sleepJob?.cancel()
        sleepJob = null
        _state.update { it.copy(sleepMode = mode) }
        if (mode is SleepMode.Until) {
            sleepJob = scope.launch {
                val delayMs = max(0L, mode.targetEpochMs - System.currentTimeMillis())
                delay(delayMs)
                _state.update { it.copy(sleepMode = SleepMode.Off) }
                pause()
            }
        }
    }

    fun updateEq(eq: EqSettings) {
        engine.applyEq(eq)
        _state.update { it.copy(eq = eq) }
        settingsWriter.scheduleSave()
    }

    fun flushSettings() {
        settingsWriter.flush(force = false)
    }

    fun clearError() {
        _state.update { it.copy(errorMessage = null, playbackError = null) }
    }

    fun restore() {
        val id = queues.active.currentTrackId ?: return
        val track = library.track(id) ?: return
        if (track.isCloud) {
            isLoaded = false
            _progress.value = PlaybackProgress(
                currentTimeSec = queues.active.positionSec.coerceAtLeast(0.0),
                durationSec = track.durationSec,
            )
            _state.update {
                it.copy(
                    currentTrack = track,
                    isPlaying = false,
                )
            }
            return
        }
        loadCurrent(autoplay = false, positionSec = queues.active.positionSec)
    }

    fun persistPosition(flush: Boolean = true) {
        if (isLoaded) {
            queues.setActivePosition(engine.currentTimeSec)
        }
        if (flush) {
            if (isLoaded) {
                queues.save()
                history.save()
            }
            flushSettings()
        }
    }

    fun reconcileOnForeground() {
        if (isLoaded && engine.needsReloadToPlay) {
            val pos = bestCurrentPosition()
            queues.setActivePosition(pos)
            isLoaded = false
            if (_state.value.currentTrack?.isCloud == true) {
                streamNeedsReloadOnResume = true
            }
            if (_state.value.isPlaying) {
                stopTicker()
                _progress.update { it.copy(currentTimeSec = pos) }
                _state.update { it.copy(isPlaying = false) }
            }
        }
    }

    private fun tick() {
        if (isLoaded && engine.needsReloadToPlay) {
            val pos = bestCurrentPosition()
            queues.setActivePosition(pos)
            isLoaded = false
            if (_state.value.currentTrack?.isCloud == true) {
                streamNeedsReloadOnResume = true
            }
            stopTicker()
            _progress.update { it.copy(currentTimeSec = pos) }
            _state.update { it.copy(isPlaying = false) }
            return
        }
        if (!_state.value.isPlaying) return
        val pos = engine.currentTimeSec
        val dur = if (engine.durationSec > 0.0) engine.durationSec else _progress.value.durationSec
        _progress.value = PlaybackProgress(
            currentTimeSec = pos,
            durationSec = dur,
        )
        noteListening(TICK_INTERVAL_SEC)
        tickCount += 1
        if (tickCount % 20 == 0) {
            persistPosition(flush = tickCount % 120 == 0)
        }
    }

    companion object {
        const val MAX_CONSECUTIVE_FAILURES = 3
        const val RESTART_THRESHOLD_SEC = 3.0
        const val TICK_INTERVAL_SEC = 0.25
        const val TICK_INTERVAL_MS = 250L
        const val RECENT_AFTER_SEC = 5.0
        const val STREAM_EXPIRY_SAFETY_MARGIN_MS = 30_000L
        const val IDLE_STREAM_REFRESH_THRESHOLD_MS = 15L * 60L * 1000L
        const val MAX_CLOUD_RECOVERY_ATTEMPTS = 2
    }
}
