package com.musico.store

import com.musico.cloud.CloudTrackMetadata
import com.musico.core.ArtworkCache
import com.musico.core.ParsedAudioHeaderResult
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.model.LibraryRoot
import com.musico.model.Track
import com.musico.model.TrackMetadataOrigin
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

internal data class PendingProbeUpdate(
    val trackId: String,
    val result: ParsedAudioHeaderResult,
    val storedArtKey: String?,
)

/**
 * Coordinates progressive cloud tree crawls, known subfolder tracking (supporting both full-set
 * and O(F) incremental delta emissions), batch coalescing (~250ms cadence), and batched
 * probed-metadata application (flushing every 10 results or ~500ms, with immediate flush on
 * explicit playback probes).
 */
internal class CloudLibrarySyncCoordinator(
    private val stateLock: Any,
    private val providerRegistry: CloudProviderRegistry,
    private val artwork: ArtworkCache,
    private val readState: () -> LibraryUiState,
    private val updateStateLocked: (LibraryUiState) -> Unit,
    private val buildAndInstallIndexLocked: (List<Track>) -> LibraryIndex,
    private val buildCloudTracks: suspend (
        root: LibraryRoot,
        provider: CloudSourceProvider?,
        items: List<CloudTrackMetadata>,
        existingByRel: Map<String, Track>,
        nowMs: Long,
        existingByRemoteId: Map<String, Track>,
    ) -> List<Track>,
    private val applySingleProbeLocked: (
        existing: Track,
        root: LibraryRoot?,
        update: PendingProbeUpdate,
    ) -> Track,
    private val scheduleLibrarySave: () -> Unit,
    private val enqueueCloudProbeCandidates: (List<Track>) -> Unit,
    private val onTracksRemovedOnComplete: (Set<String>) -> Unit,
    private val onFolderAdded: (folderName: String, trackIds: List<String>) -> Unit,
    private val onTrackUpdated: (Track) -> Unit,
) : AutoCloseable {
    private val cloudSyncScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val activeCloudSyncJobs = ConcurrentHashMap<String, Job>()
    private val cloudPriorityPaths = ConcurrentHashMap<String, String>()
    private val knownCloudSubfolders = ConcurrentHashMap<String, MutableSet<String>>()
    val mergingCloudRootIds: MutableSet<String> = ConcurrentHashMap.newKeySet()

    private val probeBatchLock = Any()
    private val pendingProbeUpdates = LinkedHashMap<String, PendingProbeUpdate>()
    private var probeFlushJob: Job? = null

    fun prioritizeFolder(rootId: String, normPath: String) {
        if (rootId.isBlank() || normPath.isEmpty()) {
            if (rootId.isNotBlank()) {
                cloudPriorityPaths.remove(rootId)
            }
        } else {
            cloudPriorityPaths[rootId] = normPath
        }
    }

    fun knownSubfoldersFor(rootId: String): Set<String> =
        knownCloudSubfolders[rootId]?.toSet().orEmpty()

    fun hasKnownSubfolders(rootId: String): Boolean =
        knownCloudSubfolders[rootId]?.isNotEmpty() == true

    fun cancelAndClearRoot(rootId: String) {
        activeCloudSyncJobs.remove(rootId)?.cancel()
        cloudPriorityPaths.remove(rootId)
        knownCloudSubfolders.remove(rootId)
    }

    suspend fun awaitCloudSync(rootId: String? = null) {
        if (rootId != null) {
            activeCloudSyncJobs[rootId]?.join()
        } else {
            activeCloudSyncJobs.values.toList().forEach { it.join() }
        }
    }

    fun launchCloudTreeSync(
        provider: CloudSourceProvider,
        root: LibraryRoot,
        isNewRoot: Boolean,
        firstBatchSignal: CompletableDeferred<Result<Unit>>? = null,
    ) {
        activeCloudSyncJobs.remove(root.id)?.cancel()
        val sourceUrl = root.sourceUrl ?: root.remoteId
        if (sourceUrl.isNullOrBlank()) {
            firstBatchSignal?.complete(Result.failure(LibraryException.UnsupportedCloudUrl))
            return
        }

        val job = cloudSyncScope.launch {
            var resolvedRoot = root
            var hasInitialized = false
            val existingTracks = synchronized(stateLock) {
                readState().tracks.filter { it.rootId == root.id }
            }
            val existingByRel = LinkedHashMap<String, Track>(existingTracks.size).apply {
                for (t in existingTracks) putIfAbsent(t.relativePath, t)
            }
            val seenRel = HashSet<String>()
            val crawledAllTracks = ArrayList<Track>()
            val pendingPublishTracks = ArrayList<Track>()
            val syncNow = System.currentTimeMillis()
            var lastPublishNs = 0L

            try {
                val effectiveCookie = if (provider.supportsCookie) {
                    root.cookie?.trim()?.takeIf { it.isNotEmpty() }
                        ?: providerRegistry.extensionCookieFor(provider.providerId)
                } else {
                    null
                }
                provider.crawlProgressive(
                    sourceUrl = sourceUrl,
                    cookie = effectiveCookie,
                    priorityPathProvider = { cloudPriorityPaths[root.id] },
                ) { batch ->
                    if (!isActive) throw CancellationException()
                    val isFirstBatch = !hasInitialized
                    if (!hasInitialized) {
                        if (isNewRoot) {
                            val duplicate = synchronized(stateLock) {
                                readState().roots.any {
                                    it.kind == provider.rootKind &&
                                        it.resolvedProviderId == provider.providerId &&
                                        it.remoteId == batch.rootRemoteId
                                }
                            }
                            if (duplicate) {
                                firstBatchSignal?.complete(Result.failure(LibraryException.DuplicateRoot))
                                throw CancellationException("Duplicate root")
                            }
                        }
                        resolvedRoot = root.copy(
                            name = batch.rootTitle.ifBlank { root.name },
                            remoteId = batch.rootRemoteId,
                            providerId = provider.providerId,
                            lastSyncedEpochMs = if (batch.isComplete) System.currentTimeMillis() else root.lastSyncedEpochMs,
                        )
                        synchronized(stateLock) {
                            val cur = readState()
                            val updatedRoots = if (isNewRoot) {
                                cur.roots + resolvedRoot
                            } else {
                                if (cur.roots.none { it.id == resolvedRoot.id }) {
                                    throw CancellationException("Root removed")
                                }
                                cur.roots.map { if (it.id == resolvedRoot.id) resolvedRoot else it }
                            }
                            updateStateLocked(
                                cur.copy(
                                    roots = updatedRoots,
                                    availableRootIds = cur.availableRootIds + resolvedRoot.id,
                                )
                            )
                        }
                        knownCloudSubfolders.remove(resolvedRoot.id)
                        hasInitialized = true
                    } else {
                        val stillExists = synchronized(stateLock) {
                            readState().roots.any { it.id == resolvedRoot.id }
                        }
                        if (!stillExists) throw CancellationException("Root removed")
                    }

                    val batchTracks = buildCloudTracks(
                        resolvedRoot,
                        provider,
                        batch.batchTracks,
                        existingByRel,
                        syncNow,
                        emptyMap(),
                    )
                    for (t in batchTracks) {
                        if (seenRel.add(t.relativePath)) {
                            crawledAllTracks.add(t)
                        }
                    }
                    if (batchTracks.isNotEmpty()) {
                        pendingPublishTracks.addAll(batchTracks)
                    }

                    // Incrementally merge known folder paths (handles both full-set and O(F) delta emitters).
                    if (batch.isComplete) {
                        knownCloudSubfolders.remove(resolvedRoot.id)
                    } else if (batch.knownFolderPaths.isNotEmpty()) {
                        knownCloudSubfolders
                            .computeIfAbsent(resolvedRoot.id) { ConcurrentHashMap.newKeySet() }
                            .addAll(batch.knownFolderPaths)
                    }

                    val nowNs = System.nanoTime()
                    val shouldPublish = isFirstBatch ||
                        batch.isComplete ||
                        (nowNs - lastPublishNs >= CRAWL_COALESCE_NS)

                    if (!shouldPublish) {
                        return@crawlProgressive
                    }

                    val tracksToEnqueue = if (pendingPublishTracks.isNotEmpty()) {
                        ArrayList(pendingPublishTracks)
                    } else {
                        emptyList()
                    }
                    pendingPublishTracks.clear()
                    lastPublishNs = nowNs

                    var removedOnComplete: Set<String> = emptySet()
                    var completeTrackIds: List<String>? = null

                    synchronized(stateLock) {
                        val cur = readState()
                        if (cur.roots.none { it.id == resolvedRoot.id }) {
                            throw CancellationException("Root removed")
                        }

                        val nextProgress = if (batch.isComplete) {
                            cur.cloudSyncProgress - resolvedRoot.id
                        } else {
                            cur.cloudSyncProgress + (
                                resolvedRoot.id to CloudSyncProgress(
                                    rootId = resolvedRoot.id,
                                    completedFolders = batch.completedFolders,
                                    totalFolders = batch.totalDiscoveredFolders,
                                    tracksFound = crawledAllTracks.size,
                                )
                            )
                        }

                        val nextRoots = if (batch.isComplete) {
                            val doneAt = System.currentTimeMillis()
                            cur.roots.map {
                                if (it.id == resolvedRoot.id) {
                                    it.copy(
                                        name = batch.rootTitle.ifBlank { it.name },
                                        remoteId = batch.rootRemoteId,
                                        providerId = provider.providerId,
                                        lastSyncedEpochMs = doneAt,
                                    )
                                } else it
                            }
                        } else {
                            cur.roots
                        }

                        val otherTracks = cur.tracks.filter { it.rootId != resolvedRoot.id }
                        val rootTracksNext = if (!batch.isComplete) {
                            // Merge without deleting existing tracks until the full crawl finishes.
                            val mergedByRel = LinkedHashMap<String, Track>()
                            for (t in cur.tracks) {
                                if (t.rootId == resolvedRoot.id) mergedByRel[t.relativePath] = t
                            }
                            for (t in tracksToEnqueue) {
                                mergedByRel[t.relativePath] = t
                            }
                            mergedByRel.values.toList()
                        } else {
                            if (crawledAllTracks.isEmpty() && existingByRel.isNotEmpty()) {
                                existingByRel.values.toList()
                            } else {
                                removedOnComplete = existingByRel
                                    .filterKeys { it !in seenRel }
                                    .values
                                    .mapTo(mutableSetOf()) { it.id }
                                crawledAllTracks.toList()
                            }
                        }

                        val activeRootMap = nextRoots.associateBy { it.id }
                        val combined = (otherTracks + rootTracksNext).filter { t ->
                            val r = activeRootMap[t.rootId] ?: return@filter false
                            !r.isExcluded(t.relativePath)
                        }.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.title })

                        val idx = buildAndInstallIndexLocked(combined)
                        updateStateLocked(
                            cur.copy(
                                roots = nextRoots,
                                tracks = combined,
                                albums = idx.albums,
                                artists = idx.artists,
                                cloudSyncProgress = nextProgress,
                            )
                        )
                        if (batch.isComplete) {
                            completeTrackIds = idx.tracksForRoot(resolvedRoot.id).map { it.id }
                        }
                    }

                    if (isFirstBatch || tracksToEnqueue.isNotEmpty() || batch.isComplete) {
                        scheduleLibrarySave()
                    }
                    if (tracksToEnqueue.isNotEmpty()) {
                        enqueueCloudProbeCandidates(tracksToEnqueue)
                    }
                    if (removedOnComplete.isNotEmpty()) {
                        onTracksRemovedOnComplete(removedOnComplete)
                    }
                    if (firstBatchSignal != null && !firstBatchSignal.isCompleted) {
                        firstBatchSignal.complete(Result.success(Unit))
                    }
                    if (batch.isComplete && isNewRoot) {
                        onFolderAdded(resolvedRoot.name, completeTrackIds.orEmpty())
                    }
                }
            } catch (cancel: CancellationException) {
                knownCloudSubfolders.remove(resolvedRoot.id)
                synchronized(stateLock) {
                    val cur = readState()
                    updateStateLocked(cur.copy(cloudSyncProgress = cur.cloudSyncProgress - resolvedRoot.id))
                }
                if (firstBatchSignal != null && !firstBatchSignal.isCompleted) {
                    firstBatchSignal.complete(Result.failure(cancel))
                }
                throw cancel
            } catch (err: Exception) {
                knownCloudSubfolders.remove(resolvedRoot.id)
                synchronized(stateLock) {
                    val cur = readState()
                    updateStateLocked(cur.copy(cloudSyncProgress = cur.cloudSyncProgress - resolvedRoot.id))
                }
                if (firstBatchSignal != null && !firstBatchSignal.isCompleted) {
                    firstBatchSignal.complete(Result.failure(err))
                }
            }
        }
        activeCloudSyncJobs[root.id] = job
        job.invokeOnCompletion { activeCloudSyncJobs.remove(root.id, job) }
    }

    /**
     * Stores probed artwork off-lock and buffers the metadata update.
     * Flushes immediately when [immediate] is true or when the buffer reaches [PROBE_BATCH_LIMIT],
     * otherwise flushes after [PROBE_BATCH_DELAY_MS] (~500ms).
     */
    suspend fun submitProbedMetadata(
        trackId: String,
        result: ParsedAudioHeaderResult,
        immediate: Boolean = false,
    ) {
        val storedArtKey = result.metadata.artwork?.takeIf { it.isNotEmpty() }?.let { bytes ->
            withContext(Dispatchers.IO) {
                runCatching { artwork.store(bytes) }.getOrNull()
            }
        }
        val shouldFlushNow = synchronized(probeBatchLock) {
            pendingProbeUpdates[trackId] = PendingProbeUpdate(trackId, result, storedArtKey)
            if (immediate || pendingProbeUpdates.size >= PROBE_BATCH_LIMIT) {
                true
            } else {
                if (probeFlushJob?.isActive != true) {
                    probeFlushJob = cloudSyncScope.launch {
                        delay(PROBE_BATCH_DELAY_MS)
                        flushPendingProbesInternal(fromTimer = true)
                    }
                }
                false
            }
        }
        if (shouldFlushNow) {
            flushPendingProbesInternal(fromTimer = false)
        }
    }

    /**
     * Applies all buffered probed metadata updates in a single `stateLock` acquisition, a single
     * `LibraryIndex.build`, and a single debounced `scheduleLibrarySave()`.
     */
    fun flushPendingProbes() {
        flushPendingProbesInternal(fromTimer = false)
    }

    private fun flushPendingProbesInternal(fromTimer: Boolean) {
        val batch: Map<String, PendingProbeUpdate> = synchronized(probeBatchLock) {
            if (!fromTimer) {
                probeFlushJob?.cancel()
            }
            probeFlushJob = null
            if (pendingProbeUpdates.isEmpty()) return
            val copy = LinkedHashMap(pendingProbeUpdates)
            pendingProbeUpdates.clear()
            copy
        }
        val updatedTracks = ArrayList<Track>(batch.size)
        synchronized(stateLock) {
            val current = readState()
            val rootsById = current.roots.associateBy { it.id }
            var anyChanged = false
            val nextTracks = current.tracks.map { existing ->
                val update = batch[existing.id] ?: return@map existing
                val next = applySingleProbeLocked(existing, rootsById[existing.rootId], update)
                if (next != existing) {
                    anyChanged = true
                    updatedTracks.add(next)
                    next
                } else {
                    existing
                }
            }
            if (anyChanged) {
                val idx = buildAndInstallIndexLocked(nextTracks)
                updateStateLocked(
                    current.copy(
                        tracks = nextTracks,
                        albums = idx.albums,
                        artists = idx.artists,
                    )
                )
            }
        }
        if (updatedTracks.isNotEmpty()) {
            scheduleLibrarySave()
            for (tr in updatedTracks) {
                onTrackUpdated(tr)
            }
        }
    }

    override fun close() {
        flushPendingProbes()
        activeCloudSyncJobs.values.forEach { it.cancel() }
        activeCloudSyncJobs.clear()
        cloudSyncScope.cancel()
    }

    companion object {
        private const val CRAWL_COALESCE_NS = 250_000_000L
        private const val PROBE_BATCH_LIMIT = 10
        private const val PROBE_BATCH_DELAY_MS = 500L
    }
}
