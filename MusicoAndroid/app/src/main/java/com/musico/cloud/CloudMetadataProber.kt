package com.musico.cloud

import android.content.Context
import android.content.SharedPreferences
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import com.musico.core.AudioHeaderParser
import com.musico.core.ParsedAudioHeaderResult
import com.musico.core.TrackMetadata
import com.musico.extensions.CloudMetadataMode
import com.musico.extensions.CloudProviderRegistry
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.model.TrackMetadataOrigin
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File
import java.net.URI

data class CloudMetadataProbeSettings(
    val enabled: Boolean = true,
    val wifiOnly: Boolean = true,
)

class CloudMetadataProbePrefs(context: Context?) {
    private val prefs: SharedPreferences? = context?.let {
        runCatching { it.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE) }.getOrNull()
    }

    private val _settings = MutableStateFlow(
        CloudMetadataProbeSettings(
            enabled = prefs?.getBoolean(KEY_ENABLED, true) ?: true,
            wifiOnly = prefs?.getBoolean(KEY_WIFI_ONLY, true) ?: true,
        )
    )
    val settings: StateFlow<CloudMetadataProbeSettings> = _settings.asStateFlow()

    val isEnabled: Boolean
        get() = _settings.value.enabled

    val isWifiOnly: Boolean
        get() = _settings.value.wifiOnly

    fun setEnabled(enabled: Boolean) {
        prefs?.edit()?.putBoolean(KEY_ENABLED, enabled)?.apply()
        _settings.value = _settings.value.copy(enabled = enabled)
    }

    fun setWifiOnly(wifiOnly: Boolean) {
        prefs?.edit()?.putBoolean(KEY_WIFI_ONLY, wifiOnly)?.apply()
        _settings.value = _settings.value.copy(wifiOnly = wifiOnly)
    }

    companion object {
        const val PREFS_NAME = "CloudMetadataProbePrefs"
        const val KEY_ENABLED = "cloudMetadataProbeEnabled"
        const val KEY_WIFI_ONLY = "cloudMetadataProbeWifiOnly"
    }
}

interface CloudProbeNetworkMonitor : AutoCloseable {
    val isUnmeteredFlow: StateFlow<Boolean>
    fun isUnmeteredAvailable(): Boolean
    override fun close() {}
}

class AndroidCloudProbeNetworkMonitor(context: Context) : CloudProbeNetworkMonitor {
    private val connectivityManager: ConnectivityManager? = runCatching {
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    }.getOrNull()

    private val _isUnmeteredFlow = MutableStateFlow(checkCurrentUnmetered())
    override val isUnmeteredFlow: StateFlow<Boolean> = _isUnmeteredFlow.asStateFlow()

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            refresh()
        }

        override fun onCapabilitiesChanged(network: Network, networkCapabilities: NetworkCapabilities) {
            _isUnmeteredFlow.value = isCapabilitiesUnmetered(networkCapabilities)
        }

        override fun onLost(network: Network) {
            refresh()
        }

        override fun onUnavailable() {
            _isUnmeteredFlow.value = false
        }
    }

    private var callbackRegistered = false

    init {
        connectivityManager?.let { cm ->
            runCatching {
                cm.registerDefaultNetworkCallback(callback)
                callbackRegistered = true
            }
        }
    }

    override fun isUnmeteredAvailable(): Boolean {
        val value = checkCurrentUnmetered()
        _isUnmeteredFlow.value = value
        return value
    }

    private fun refresh() {
        _isUnmeteredFlow.value = checkCurrentUnmetered()
    }

    private fun checkCurrentUnmetered(): Boolean {
        val cm = connectivityManager ?: return true
        return runCatching {
            val active = cm.activeNetwork ?: return@runCatching false
            val caps = cm.getNetworkCapabilities(active) ?: return@runCatching false
            isCapabilitiesUnmetered(caps)
        }.getOrDefault(false)
    }

    override fun close() {
        if (callbackRegistered) {
            runCatching { connectivityManager?.unregisterNetworkCallback(callback) }
            callbackRegistered = false
        }
    }

    companion object {
        internal fun isCapabilitiesUnmetered(caps: NetworkCapabilities): Boolean {
            val hasPreferredTransport = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            val notMetered = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
            return hasPreferredTransport && notMetered
        }
    }
}

class CloudMetadataProber(
    private val httpClient: CloudHttpClient,
    private val providerRegistry: CloudProviderRegistry,
    private val audioCache: CloudAudioCache?,
    private val prefs: CloudMetadataProbePrefs,
    private val networkMonitor: CloudProbeNetworkMonitor?,
    private val resolveStream: suspend (Track, LibraryRoot?) -> ResolvedStream,
    private val lookupTrackAndRoot: suspend (String) -> Pair<Track, LibraryRoot?>?,
    private val listCandidateTrackIds: suspend () -> List<CloudProbeCandidate>,
    private val onProbeSucceeded: suspend (trackId: String, result: ParsedAudioHeaderResult) -> Unit,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val maxWorkers: Int = DEFAULT_MAX_WORKERS,
) : AutoCloseable {

    data class CloudProbeCandidate(
        val trackId: String,
        val rootId: String?,
        val folderPath: String?,
    )

    private val scope = CoroutineScope(SupervisorJob() + dispatcher)
    private val stateMutex = Mutex()
    private val pendingOrder = LinkedHashMap<String, CloudProbeCandidate>()
    private val inFlightIds = HashSet<String>()
    private val failedSessionIds = HashSet<String>()
    private val workerJobs = ArrayList<Job>()

    private var priorityRootId: String? = null
    private var priorityFolderPath: String? = null
    private var closed = false

    init {
        scope.launch {
            prefs.settings.collect { settings ->
                if (settings.enabled) {
                    scheduleCandidatesFromStore()
                }
            }
        }
        networkMonitor?.let { monitor ->
            scope.launch {
                monitor.isUnmeteredFlow.collect { unmetered ->
                    if (unmetered && prefs.isEnabled) {
                        scheduleCandidatesFromStore()
                    }
                }
            }
        }
    }

    fun prioritizeFolder(rootId: String?, folderPath: String?) {
        scope.launch {
            stateMutex.withLock {
                priorityRootId = rootId?.trim()?.takeIf { it.isNotEmpty() }
                priorityFolderPath = normalizePath(folderPath)
            }
            if (prefs.isEnabled) {
                ensureWorkersRunningLocked()
            }
        }
    }

    fun enqueueCandidates(candidates: Collection<CloudProbeCandidate>) {
        if (candidates.isEmpty()) return
        scope.launch {
            if (closed) return@launch
            stateMutex.withLock {
                for (candidate in candidates) {
                    if (candidate.trackId !in failedSessionIds && candidate.trackId !in inFlightIds) {
                        pendingOrder[candidate.trackId] = candidate
                    }
                }
            }
            if (prefs.isEnabled) {
                ensureWorkersRunningLocked()
            }
        }
    }

    fun scheduleCandidatesFromStore() {
        scope.launch {
            if (closed || !prefs.isEnabled) return@launch
            val candidates = runCatching { listCandidateTrackIds() }.getOrDefault(emptyList())
            if (candidates.isEmpty()) return@launch
            stateMutex.withLock {
                for (candidate in candidates) {
                    if (candidate.trackId !in failedSessionIds && candidate.trackId !in inFlightIds) {
                        pendingOrder[candidate.trackId] = candidate
                    }
                }
            }
            ensureWorkersRunningLocked()
        }
    }

    fun clearFailures() {
        scope.launch {
            stateMutex.withLock {
                failedSessionIds.clear()
            }
        }
    }

    suspend fun clearFailuresAndReschedule() {
        stateMutex.withLock {
            failedSessionIds.clear()
        }
        if (prefs.isEnabled) {
            val candidates = runCatching { listCandidateTrackIds() }.getOrDefault(emptyList())
            stateMutex.withLock {
                for (candidate in candidates) {
                    if (candidate.trackId !in inFlightIds) {
                        pendingOrder[candidate.trackId] = candidate
                    }
                }
            }
            ensureWorkersRunningLocked()
        }
    }

    /**
     * Probes a single track immediately (for example on user playback start).
     * When [ignoreWifiGate] is true, bypasses the Wi-Fi-only check and session failure cache.
     */
    suspend fun probeTrackNow(
        trackId: String,
        ignoreWifiGate: Boolean = true,
    ): Boolean {
        val (track, root) = lookupTrackAndRoot(trackId) ?: return false
        if (!isFileEmbeddedTrack(track, root)) return false
        if (!ignoreWifiGate && !canRunNetworkProbe()) {
            return probeCachedOnly(track)
        }
        val alreadyRunning = stateMutex.withLock {
            if (trackId in inFlightIds) return@withLock true
            inFlightIds.add(trackId)
            pendingOrder.remove(trackId)
            false
        }
        if (alreadyRunning) return false

        return try {
            val result = executeProbe(track, root, allowHttp = true)
            if (result != null && hasUsefulMetadata(result.metadata)) {
                onProbeSucceeded(track.id, result)
                stateMutex.withLock { failedSessionIds.remove(track.id) }
                true
            } else {
                stateMutex.withLock { failedSessionIds.add(track.id) }
                false
            }
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            stateMutex.withLock { failedSessionIds.add(track.id) }
            false
        } finally {
            stateMutex.withLock { inFlightIds.remove(track.id) }
        }
    }

    private suspend fun probeCachedOnly(track: Track): Boolean {
        val cached = audioCache?.latestCachedFile(track.id) ?: return false
        val parsed = runCatching { AudioHeaderParser.parse(cached) }.getOrNull() ?: return false
        if (!hasUsefulMetadata(parsed.metadata)) return false
        onProbeSucceeded(track.id, parsed)
        return true
    }

    private fun canRunNetworkProbe(): Boolean {
        if (!prefs.isEnabled) return false
        if (!prefs.isWifiOnly) return true
        val monitor = networkMonitor ?: return true
        return monitor.isUnmeteredAvailable()
    }

    private suspend fun ensureWorkersRunningLocked() {
        stateMutex.withLock {
            if (closed || !prefs.isEnabled) return
            workerJobs.removeAll { !it.isActive }
            if (pendingOrder.isEmpty()) return
            val targetWorkers = minOf(maxWorkers.coerceAtLeast(1), pendingOrder.size)
            while (workerJobs.size < targetWorkers) {
                workerJobs.add(
                    scope.launch {
                        runWorkerLoop()
                    }
                )
            }
        }
    }

    private suspend fun runWorkerLoop() {
        while (!closed) {
            if (!prefs.isEnabled) return
            val next = stateMutex.withLock {
                pickNextCandidateLocked() ?: return
            }
            try {
                val pair = lookupTrackAndRoot(next.trackId)
                if (pair == null) {
                    continue
                }
                val (track, root) = pair
                if (!isFileEmbeddedTrack(track, root)) {
                    continue
                }
                if (track.effectiveMetadataOrigin() != TrackMetadataOrigin.FILENAME_FALLBACK) {
                    continue
                }
                val allowHttp = canRunNetworkProbe()
                val cachedFile = audioCache?.latestCachedFile(track.id)
                if (cachedFile == null && !allowHttp) {
                    // Put back in queue and wait for network change or preference toggle
                    stateMutex.withLock {
                        pendingOrder[next.trackId] = next
                    }
                    return
                }
                val result = executeProbe(track, root, allowHttp = allowHttp)
                if (result != null && hasUsefulMetadata(result.metadata)) {
                    onProbeSucceeded(track.id, result)
                    stateMutex.withLock { failedSessionIds.remove(track.id) }
                } else {
                    stateMutex.withLock { failedSessionIds.add(track.id) }
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                stateMutex.withLock { failedSessionIds.add(next.trackId) }
            } finally {
                stateMutex.withLock { inFlightIds.remove(next.trackId) }
            }
        }
    }

    private fun pickNextCandidateLocked(): CloudProbeCandidate? {
        if (pendingOrder.isEmpty()) return null
        val pRoot = priorityRootId
        val pFolder = priorityFolderPath
        var chosen: CloudProbeCandidate? = null
        if (pRoot != null) {
            var bestScore = Int.MIN_VALUE
            for (candidate in pendingOrder.values) {
                val score = scoreCandidate(candidate, pRoot, pFolder)
                if (score > bestScore) {
                    bestScore = score
                    chosen = candidate
                    if (bestScore >= 3) break
                }
            }
        } else {
            chosen = pendingOrder.values.firstOrNull()
        }
        val picked = chosen ?: return null
        pendingOrder.remove(picked.trackId)
        inFlightIds.add(picked.trackId)
        return picked
    }

    private suspend fun executeProbe(
        track: Track,
        root: LibraryRoot?,
        allowHttp: Boolean,
    ): ParsedAudioHeaderResult? {
        audioCache?.latestCachedFile(track.id)?.let { cachedFile ->
            val parsed = runCatching { AudioHeaderParser.parse(cachedFile) }.getOrNull()
            if (parsed != null && hasUsefulMetadata(parsed.metadata)) {
                return parsed.copy(discoveredSize = parsed.discoveredSize ?: cachedFile.length().takeIf { it > 0L })
            }
        }

        if (!allowHttp) return null

        val stream = resolveStream(track, root)
        if (stream.url.startsWith("file://")) {
            val localFile = runCatching { File(URI(stream.url)) }.getOrNull()
            if (localFile != null && localFile.isFile) {
                val parsed = AudioHeaderParser.parse(localFile)
                return parsed.copy(discoveredSize = parsed.discoveredSize ?: localFile.length().takeIf { it > 0L })
            }
            return null
        }

        return AudioHeaderParser.parseRemote(
            httpClient = httpClient,
            url = stream.url,
            headers = stream.headers,
            knownSize = track.remoteFileSize ?: stream.contentLength,
        )
    }

    private fun isFileEmbeddedTrack(track: Track, root: LibraryRoot?): Boolean {
        val provider = providerRegistry.providerForTrack(track, root)
        if (provider != null) {
            return provider.metadataMode == CloudMetadataMode.FILE_EMBEDDED
        }
        return track.cloudSource == CloudSource.GOOGLE_DRIVE ||
            root?.kind == RootKind.CLOUD_GOOGLE_DRIVE
    }

    override fun close() {
        closed = true
        scope.cancel()
        runCatching { networkMonitor?.close() }
    }

    companion object {
        const val DEFAULT_MAX_WORKERS = 3

        internal fun hasUsefulMetadata(metadata: TrackMetadata): Boolean {
            return !metadata.title.isNullOrBlank() ||
                !metadata.artist.isNullOrBlank() ||
                !metadata.album.isNullOrBlank() ||
                (metadata.durationSec ?: 0.0) > 0.0 ||
                metadata.artwork != null ||
                !metadata.lyrics.isNullOrBlank()
        }

        private fun normalizePath(raw: String?): String? =
            raw?.trim()
                ?.trim('/')
                ?.takeIf { it.isNotEmpty() }

        private fun scoreCandidate(
            candidate: CloudProbeCandidate,
            priorityRootId: String,
            priorityFolderPath: String?,
        ): Int {
            if (candidate.rootId != priorityRootId) return 0
            if (priorityFolderPath == null) return 2
            val path = normalizePath(candidate.folderPath)
            return when {
                path == priorityFolderPath -> 3
                path != null && path.startsWith("$priorityFolderPath/") -> 2
                else -> 1
            }
        }
    }
}
