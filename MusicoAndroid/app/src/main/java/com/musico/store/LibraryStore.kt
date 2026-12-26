package com.musico.store

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import androidx.documentfile.provider.DocumentFile
import com.musico.cloud.CloudErrorCode
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudFolderManifest
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudMetadataProbePrefs
import com.musico.cloud.CloudMetadataProbeSettings
import com.musico.cloud.CloudMetadataProber
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudProbeNetworkMonitor
import com.musico.cloud.CloudSource
import com.musico.cloud.CloudSourceException
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.GoogleDriveClient
import com.musico.cloud.UrlConnectionCloudHttpClient
import com.musico.cloud.extractCloudSourceInput
import com.musico.core.ArtworkCache
import com.musico.core.AudioTagPayload
import com.musico.core.AudioTagWriter
import com.musico.core.CloudThumbnailCache
import com.musico.core.EmbeddedArtworkExtractor
import com.musico.core.FolderScanner
import com.musico.core.MetadataReading
import com.musico.core.ParsedAudioHeaderResult
import com.musico.extensions.CloudMetadataMode
import com.musico.extensions.CloudProviderAvailability
import com.musico.extensions.CloudProviderIds
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.model.Album
import com.musico.model.CloudTrackingInfo
import com.musico.model.LibraryRoot
import com.musico.model.Playlist
import com.musico.model.RootKind
import com.musico.model.SearchField
import com.musico.model.Track
import com.musico.model.TrackMetadataOrigin
import com.musico.model.TrackMetadataOverride
import com.musico.model.TrackSortOrder
import com.musico.model.sortTracks
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID
import kotlin.math.abs

sealed class LibraryException(message: String) : Exception(message) {
    data object DuplicateRoot : LibraryException("That folder is already in your library.")
    data object NotAFolder : LibraryException("That location could not be opened as a folder.")
    data object UnsupportedCloudUrl : LibraryException("Enter a valid Google Drive or enabled extension URL.")
    data class ExtensionUnavailable(val providerId: String) : LibraryException("Extension unavailable: $providerId")
}

data class CloudSyncProgress(
    val rootId: String,
    val completedFolders: Int,
    val totalFolders: Int,
    val tracksFound: Int,
)

data class CloudRootMergeEvent(
    val cloudRootId: String,
    val targetRootId: String,
    val targetRelPath: String,
    val timestampMs: Long = System.currentTimeMillis(),
)

data class LibraryUiState(
    val roots: List<LibraryRoot> = emptyList(),
    val availableRootIds: Set<String> = emptySet(),
    val tracks: List<Track> = emptyList(),
    val albums: List<Album> = emptyList(),
    val artists: List<String> = emptyList(),
    val playlists: List<Playlist> = emptyList(),
    val favourites: Set<String> = emptySet(),
    val favouritesSortOrder: TrackSortOrder = TrackSortOrder.NAME_ASC,
    val folderSortOrders: Map<String, TrackSortOrder> = emptyMap(),
    val folderTrackOrders: Map<String, List<String>> = emptyMap(),
    val isScanning: Boolean = false,
    // Retained as default-zero until Wave 2A migrates FoldersScreen to LibraryStore.scanProgress.
    val scanDone: Int = 0,
    val scanTotal: Int = 0,
    val cloudSyncProgress: Map<String, CloudSyncProgress> = emptyMap(),
)

class LibraryStore(
    private val directory: File,
    private val appFolderDir: File,
    private val reader: MetadataReading,
    val artwork: ArtworkCache,
    private val context: Context? = null,
    private val scanBatchSize: Int = 100,
    private val cloudHttpClient: CloudHttpClient = UrlConnectionCloudHttpClient(),
    private val googleDriveClient: GoogleDriveClient = GoogleDriveClient(cloudHttpClient),
    val providerRegistry: CloudProviderRegistry = CloudProviderRegistry(
        googleDriveClient = googleDriveClient,
    ),
    private val cloudStreamResolver: CloudStreamResolver? = null,
    private val cloudMetadataProbePrefs: CloudMetadataProbePrefs = CloudMetadataProbePrefs(context),
    private val cloudProbeNetworkMonitor: CloudProbeNetworkMonitor? = null,
    private val enableCloudMetadataProbing: Boolean = context != null,
    private val persistenceDebounceMs: Long = 0L,
    private val deferInitialLoad: Boolean = false,
    onInitialLoadComplete: (() -> Unit)? = null,
) : AutoCloseable {
    var onBeforeDeletingTracks: ((Set<String>) -> Unit)? = null
    var onTracksRemoved: ((Set<String>) -> Unit)? = null
    var onTracksRemapped: ((Map<String, String>) -> Unit)? = null
    var onFolderAdded: ((folderName: String, trackIds: List<String>) -> Unit)? = null
    var onTrackUpdated: ((Track) -> Unit)? = null
    var referencedQueueTrackIdsProvider: (() -> Set<String>)? = null

    private val batchSize = scanBatchSize.coerceAtLeast(1)
    private val stateLock = Any()
    private val loadCallbackLock = Any()
    private val onLoadedCallbacks = ArrayList<() -> Unit>()
    private val initScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile
    private var initialLoadCompleted: Boolean = !deferInitialLoad
    private var initialLoadJob: Job? = null

    // All mutable library structures below are strictly guarded by [stateLock].
    private var rereadAll = false
    private val ephemeralTracks = LinkedHashMap<String, Track>()
    private val persistedEphemeralIds = HashSet<String>()
    private val trackUris = mutableMapOf<String, String>()
    private val metadataOverrides = mutableMapOf<String, TrackMetadataOverride>()
    private val folderSortOrders = mutableMapOf<String, TrackSortOrder>()
    private val folderTrackOrders = mutableMapOf<String, List<String>>()

    @Volatile
    var index: LibraryIndex = LibraryIndex.EMPTY
        private set

    private var rescanRequested = false
    private var scanningJob: Job? = null

    private val _state = MutableStateFlow(LibraryUiState())
    val state: StateFlow<LibraryUiState> = _state.asStateFlow()

    private val _scanProgress = MutableStateFlow(ScanProgress())
    val scanProgress: StateFlow<ScanProgress> = _scanProgress.asStateFlow()

    private val _lastCloudMerge = MutableStateFlow<CloudRootMergeEvent?>(null)
    val lastCloudMerge: StateFlow<CloudRootMergeEvent?> = _lastCloudMerge.asStateFlow()

    val cloudMetadataProbeSettings: StateFlow<CloudMetadataProbeSettings> = cloudMetadataProbePrefs.settings

    private val persistence: LibraryPersistence = LibraryPersistence(
        directory = directory,
        debounceMs = persistenceDebounceMs,
        snapshotLibrary = { snapshotLibraryForPersistence() },
        snapshotPlaylists = { synchronized(stateLock) { playlistRepository.snapshotLocked() } },
    )

    private val playlistRepository: PlaylistRepository = PlaylistRepository(
        stateLock = stateLock,
        stateFlow = _state,
        trackLookup = { id -> track(id) },
        tracksLookup = { ids -> tracks(ids) },
        scheduleSave = { schedulePlaylistsSave() },
    )

    private val lyricsRepository: LibraryLyricsRepository = LibraryLyricsRepository(
        appFolderDir = appFolderDir,
        reader = reader,
        context = context,
        stateProvider = { _state.value },
        uriForTrack = { track -> uriFor(track) },
    )

    private val localScanner: LocalLibraryScanner = LocalLibraryScanner(
        appFolderDir = appFolderDir,
        reader = reader,
        artwork = artwork,
        context = context,
        fileFromUriString = ::fileFromUriString,
        applyMetadataOverride = { track -> synchronized(stateLock) { applyMetadataOverrideLocked(track) } },
    )

    private val cloudSyncCoordinator: CloudLibrarySyncCoordinator = CloudLibrarySyncCoordinator(
        stateLock = stateLock,
        providerRegistry = providerRegistry,
        artwork = artwork,
        readState = { _state.value },
        updateStateLocked = { next -> _state.value = next },
        buildAndInstallIndexLocked = { tracks -> buildAndInstallIndexLocked(tracks) },
        buildCloudTracks = { root, provider, items, existingByRel, nowMs, existingByRemoteId ->
            buildCloudTracks(root, provider, items, existingByRel, nowMs, existingByRemoteId)
        },
        applySingleProbeLocked = { existing, root, update ->
            applySingleProbeLocked(existing, root, update)
        },
        scheduleLibrarySave = { scheduleLibrarySave() },
        enqueueCloudProbeCandidates = { tracks -> enqueueCloudProbeCandidates(tracks) },
        onTracksRemovedOnComplete = { removedIds ->
            synchronized(stateLock) {
                for (id in removedIds) {
                    trackUris.remove(id)
                    metadataOverrides.remove(id)
                }
            }
            forget(removedIds)
        },
        onFolderAdded = { folderName, trackIds -> onFolderAdded?.invoke(folderName, trackIds) },
        onTrackUpdated = { track -> onTrackUpdated?.invoke(track) },
    )

    private val effectiveStreamResolver: CloudStreamResolver by lazy {
        cloudStreamResolver ?: CloudStreamResolver(providerRegistry)
    }

    internal val cloudMetadataProber: CloudMetadataProber? = if (enableCloudMetadataProbing) {
        CloudMetadataProber(
            httpClient = cloudHttpClient,
            providerRegistry = providerRegistry,
            prefs = cloudMetadataProbePrefs,
            networkMonitor = cloudProbeNetworkMonitor,
            resolveStream = { track, root -> effectiveStreamResolver.resolve(track, root) },
            lookupTrackAndRoot = { trackId -> lookupTrackAndRootForProber(trackId) },
            listCandidateTrackIds = { listCloudProbeCandidates() },
            onProbeSucceeded = { trackId, parsed ->
                cloudSyncCoordinator.submitProbedMetadata(trackId, parsed, immediate = false)
            },
        )
    } else {
        null
    }

    init {
        if (onInitialLoadComplete != null) {
            synchronized(loadCallbackLock) {
                onLoadedCallbacks.add(onInitialLoadComplete)
            }
        }
        if (deferInitialLoad) {
            initialLoadJob = initScope.launch {
                loadInitialFromDisk(runAvailabilityOnCaller = true)
            }
        } else {
            loadInitialFromDisk(runAvailabilityOnCaller = true)
        }
    }

    /**
     * Registers [callback] to be invoked once the initial library load completes (or immediately
     * if already loaded).
     */
    fun invokeOnLoaded(callback: () -> Unit) {
        val invokeNow = synchronized(loadCallbackLock) {
            if (initialLoadCompleted) {
                true
            } else {
                onLoadedCallbacks.add(callback)
                false
            }
        }
        if (invokeNow) {
            callback()
        }
    }

    /**
     * Suspends until deferred initial library loading finishes. No-op when already loaded.
     */
    suspend fun ensureLoaded() {
        initialLoadJob?.join()
    }

    /**
     * Flushes any coalesced metadata probe updates and pending debounced JSON writes to disk.
     */
    fun flushPersistence() {
        cloudSyncCoordinator.flushPendingProbes()
        if (initialLoadCompleted) {
            persistence.flushAll(force = false)
        }
    }

    override fun close() {
        cloudSyncCoordinator.close()
        cloudMetadataProber?.close()
        if (initialLoadCompleted) {
            persistence.close()
        }
        initScope.cancel()
    }

    private fun loadInitialFromDisk(runAvailabilityOnCaller: Boolean) {
        val loadedLib = persistence.loadLibrary()
        val loadedPlaylists = persistence.loadPlaylists()
        val savedAppRoot = loadedLib?.roots?.firstOrNull { it.kind == RootKind.APP_FOLDER }
        val userRoots = loadedLib?.roots
            ?.filter { it.kind != RootKind.APP_FOLDER }
            .orEmpty()
            .map { localScanner.migrateLegacySubfolderTracking(it) }
        val appRoot = localScanner.migrateLegacySubfolderTracking(
            LibraryRoot(
                id = LibraryRoot.APP_FOLDER_ID,
                name = APP_FOLDER_NAME,
                kind = RootKind.APP_FOLDER,
                treeUri = null,
                sourceUrl = savedAppRoot?.sourceUrl,
                remoteId = savedAppRoot?.remoteId,
                cookie = savedAppRoot?.cookie,
                lastSyncedEpochMs = savedAppRoot?.lastSyncedEpochMs,
                excludedPaths = savedAppRoot?.excludedPaths.orEmpty(),
                linkedCloudKind = savedAppRoot?.linkedCloudKind,
                linkedProviderId = savedAppRoot?.linkedProviderId,
                streamQualityId = savedAppRoot?.streamQualityId,
                downloadQualityId = savedAppRoot?.downloadQualityId,
                trackedSubfolderName = savedAppRoot?.trackedSubfolderName,
                trackedSubfolders = savedAppRoot?.trackedSubfolders.orEmpty(),
            )
        )
        val initialRoots = listOf(appRoot) + userRoots
        makeAppFolderVisible(appFolderDir)

        val initialSortOrders = LinkedHashMap<String, TrackSortOrder>()
        val initialTrackOrders = LinkedHashMap<String, List<String>>()
        val initialOverrides = LinkedHashMap<String, TrackMetadataOverride>()
        val initialUris = LinkedHashMap<String, String>()
        val initialEphemerals = LinkedHashMap<String, Track>()

        if (loadedLib != null) {
            initialUris.putAll(loadedLib.trackUris)
            initialOverrides.putAll(loadedLib.metadataOverrides)
            initialSortOrders.putAll(loadedLib.folderSortOrders)
            initialTrackOrders.putAll(loadedLib.folderTrackOrders)
            for ((eid, etrack) in loadedLib.ephemeralTracks) {
                initialEphemerals[eid] = etrack.copy(isEphemeral = true)
            }
            migrateCloudFolderKeysMap(initialRoots, initialSortOrders, initialTrackOrders)
        }

        val initialTracks = loadedLib?.tracks.orEmpty().map { track ->
            applyMetadataOverrideWithMap(track, initialOverrides)
        }
        val initialIndex = LibraryIndex.build(initialTracks)

        synchronized(stateLock) {
            rereadAll = loadedLib != null && loadedLib.readerVersion != READER_VERSION
            trackUris.putAll(initialUris)
            metadataOverrides.putAll(initialOverrides)
            folderSortOrders.putAll(initialSortOrders)
            folderTrackOrders.putAll(initialTrackOrders)
            for ((eid, etrack) in initialEphemerals) {
                ephemeralTracks.putIfAbsent(eid, etrack)
                persistedEphemeralIds.add(eid)
            }
            index = initialIndex
            _state.value = LibraryUiState(
                roots = initialRoots,
                availableRootIds = if (runAvailabilityOnCaller && !deferInitialLoad) {
                    computeAvailableRootIds(initialRoots)
                } else {
                    emptySet()
                },
                tracks = initialTracks,
                albums = initialIndex.albums,
                artists = initialIndex.artists,
                playlists = loadedPlaylists?.playlists.orEmpty(),
                favourites = loadedPlaylists?.favourites.orEmpty(),
                favouritesSortOrder = loadedPlaylists?.favouritesSortOrder ?: TrackSortOrder.NAME_ASC,
                folderSortOrders = folderSortOrders.toMap(),
                folderTrackOrders = folderTrackOrders.toMap(),
            )
        }

        if (deferInitialLoad && runAvailabilityOnCaller) {
            // Run SAF availability IPC off-lock on IO thread, then publish.
            val available = computeAvailableRootIds(initialRoots)
            synchronized(stateLock) {
                val cur = _state.value
                _state.value = cur.copy(availableRootIds = available)
            }
        }

        val callbacksToRun = synchronized(loadCallbackLock) {
            initialLoadCompleted = true
            val copy = onLoadedCallbacks.toList()
            onLoadedCallbacks.clear()
            copy
        }
        cloudMetadataProber?.scheduleCandidatesFromStore()
        for (cb in callbacksToRun) {
            runCatching { cb() }
        }
    }

    private fun buildAndInstallIndexLocked(tracks: List<Track>): LibraryIndex {
        val next = LibraryIndex.build(tracks)
        index = next
        return next
    }

    private fun computeAvailableRootIds(roots: List<LibraryRoot>): Set<String> {
        val available = mutableSetOf<String>()
        for (root in roots) {
            if (checkRootAvailable(root)) {
                available.add(root.id)
            }
        }
        return available
    }

    private fun checkRootAvailable(root: LibraryRoot): Boolean {
        if (root.kind.isCloud) {
            return providerRegistry.providerForRoot(root) != null
        }
        if (root.kind == RootKind.APP_FOLDER) {
            return appFolderDir.exists() && appFolderDir.isDirectory && appFolderDir.canRead()
        }
        val uriStr = root.treeUri ?: return false
        fileFromUriString(uriStr)?.let { file ->
            return file.exists() && file.isDirectory && file.canRead()
        }
        val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: return false
        val ctx = context ?: return false
        val doc = runCatching { DocumentFile.fromTreeUri(ctx, uri) }.getOrNull() ?: return false
        return doc.exists() && doc.isDirectory && doc.canRead()
    }

    fun refreshAvailability() {
        if (context == null) {
            refreshAvailabilitySync()
            return
        }
        initScope.launch {
            initialLoadJob?.join()
            refreshAvailabilitySync()
        }
    }

    private fun refreshAvailabilitySync() {
        val rootsSnapshot = synchronized(stateLock) { _state.value.roots }
        val checkedIds = rootsSnapshot.mapTo(HashSet()) { it.id }
        val available = computeAvailableRootIds(rootsSnapshot)
        synchronized(stateLock) {
            val cur = _state.value
            val currentRootIds = cur.roots.mapTo(HashSet()) { it.id }
            val preservedNew = cur.availableRootIds.filterTo(HashSet()) { it !in checkedIds && it in currentRootIds }
            val nextAvailable = available.filterTo(HashSet()) { it in currentRootIds } + preservedNew
            _state.value = cur.copy(availableRootIds = nextAvailable)
        }
    }

    fun cloudProviderAvailability(root: LibraryRoot): CloudProviderAvailability {
        if (!root.kind.isCloud) return CloudProviderAvailability.AVAILABLE
        if (providerRegistry.providerForRoot(root) != null) return CloudProviderAvailability.AVAILABLE
        return providerRegistry.availabilityFor(root.resolvedProviderId)
    }

    fun compatibleProvidersForRoot(root: LibraryRoot): List<CloudSourceProvider> {
        val url = root.sourceUrl?.trim()?.takeIf { it.isNotEmpty() }
            ?: root.remoteId?.trim()?.takeIf { it.isNotEmpty() }
            ?: return emptyList()
        return providerRegistry.compatibleProvidersForUrl(
            rawInput = url,
            excludingProviderId = root.resolvedProviderId,
        )
    }

    fun bestCompatibleProviderForRoot(root: LibraryRoot): CloudSourceProvider? =
        compatibleProvidersForRoot(root).firstOrNull()

    fun supportsTreeCrawling(root: LibraryRoot): Boolean {
        if (!root.kind.isCloud) return false
        return providerRegistry.providerForRoot(root)?.supportsTree == true
    }

    private fun snapshotLibraryForPersistence(): LibraryFile = synchronized(stateLock) {
        val current = _state.value
        val referenced = referencedQueueTrackIdsProvider?.invoke()
        val persistedEphemeral = if (referenced != null) {
            ephemeralTracks.filterKeys { it in referenced }
        } else {
            ephemeralTracks.toMap()
        }
        persistedEphemeralIds.clear()
        persistedEphemeralIds.addAll(persistedEphemeral.keys)
        LibraryFile(
            roots = current.roots,
            tracks = current.tracks,
            readerVersion = if (rereadAll) null else READER_VERSION,
            trackUris = trackUris.toMap(),
            metadataOverrides = metadataOverrides.toMap(),
            folderSortOrders = folderSortOrders.toMap(),
            folderTrackOrders = folderTrackOrders.toMap(),
            ephemeralTracks = persistedEphemeral,
        )
    }

    private fun scheduleLibrarySave() {
        if (!initialLoadCompleted) return
        persistence.scheduleLibrarySave()
    }

    private fun schedulePlaylistsSave() {
        if (!initialLoadCompleted) return
        persistence.schedulePlaylistsSave()
    }

    private fun fileFromUriString(uriStr: String?): File? {
        if (uriStr.isNullOrBlank()) return null
        if (uriStr.startsWith("file:")) {
            return runCatching { File(java.net.URI(uriStr)) }.getOrNull()
        }
        val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: return null
        if (uri.scheme == "file" && uri.path != null) {
            return File(uri.path!!)
        }
        return null
    }

    private fun canonicalUriKey(uri: Uri): String {
        if (uri.scheme == "file" && uri.path != null) {
            return runCatching { File(uri.path!!).canonicalPath }.getOrElse { uri.toString() }
        }
        return uri.toString()
    }

    private fun canonicalUriKey(uriStr: String): String {
        fileFromUriString(uriStr)?.let { file ->
            return runCatching { file.canonicalPath }.getOrElse { uriStr }
        }
        return uriStr
    }

    private fun resolvePickedRootName(uri: Uri): String? {
        if (uri.scheme == "file") {
            val dir = uri.path?.let { File(it) } ?: return null
            if (!dir.exists() || !dir.isDirectory || !dir.canRead()) return null
            return dir.name
        }
        val ctx = context ?: return null
        val doc = runCatching { DocumentFile.fromTreeUri(ctx, uri) }.getOrNull() ?: return null
        if (!doc.exists() || !doc.isDirectory || !doc.canRead()) return null
        return doc.name ?: uri.lastPathSegment ?: "Music Folder"
    }

    private fun takePersistableReadPermission(uri: Uri) {
        if (uri.scheme != "content") return
        val ctx = context ?: return
        runCatching {
            ctx.contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
        }.onFailure {
            runCatching {
                ctx.contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
        }
    }

    private fun releasePersistableReadPermission(uriStr: String?) {
        if (uriStr == null) return
        val ctx = context ?: return
        val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: return
        if (uri.scheme != "content") return
        runCatching {
            ctx.contentResolver.releasePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        }
    }

    suspend fun addLocalFolder(
        dir: File,
        cloudSourceRoot: LibraryRoot? = null,
        trackedSubfolderName: String? = null,
        mergeCloudRoot: Boolean = true,
    ): Result<Unit> {
        ensureLoaded()
        if (!dir.exists() || !dir.isDirectory || !dir.canRead()) {
            return Result.failure(LibraryException.NotAFolder)
        }
        val uriString = dir.toURI().toString()
        val candidateKey = runCatching { dir.canonicalPath }.getOrElse { dir.absolutePath }
        return addPickedRootInternal(
            name = dir.name,
            treeUriString = uriString,
            candidateKey = candidateKey,
            treeUri = runCatching { Uri.fromFile(dir) }.getOrNull(),
            cloudSourceRoot = cloudSourceRoot,
            trackedSubfolderName = trackedSubfolderName,
            mergeCloudRoot = mergeCloudRoot,
        )
    }

    suspend fun addPickedRoot(
        treeUri: Uri,
        cloudSourceRoot: LibraryRoot? = null,
        trackedSubfolderName: String? = null,
        mergeCloudRoot: Boolean = true,
    ): Result<Unit> {
        ensureLoaded()
        val name = resolvePickedRootName(treeUri)
            ?: return Result.failure(LibraryException.NotAFolder)
        return addPickedRootInternal(
            name = name,
            treeUriString = treeUri.toString(),
            candidateKey = canonicalUriKey(treeUri),
            treeUri = treeUri,
            cloudSourceRoot = cloudSourceRoot,
            trackedSubfolderName = trackedSubfolderName,
            mergeCloudRoot = mergeCloudRoot,
        )
    }

    private fun joinFolderPaths(parent: String, child: String): String {
        val p = LibraryRoot.normalizeFolderPath(parent)
        val c = LibraryRoot.normalizeFolderPath(child)
        return when {
            p.isEmpty() -> c
            c.isEmpty() -> p
            else -> "$p/$c"
        }
    }

    private fun unexcludePath(excludedPaths: List<String>, relPath: String): List<String> {
        val norm = LibraryRoot.normalizeFolderPath(relPath)
        if (norm.isEmpty() || excludedPaths.isEmpty()) return excludedPaths
        return excludedPaths.filterNot { raw ->
            val ex = LibraryRoot.normalizeFolderPath(raw)
            ex == norm || norm.startsWith("$ex/") || ex.startsWith("$norm/")
        }
    }

    private fun fileCanonicalForRoot(root: LibraryRoot): String? {
        if (root.kind == RootKind.APP_FOLDER) {
            return runCatching { appFolderDir.canonicalPath }.getOrElse { appFolderDir.absolutePath }
        }
        if (root.kind != RootKind.PICKED) return null
        val file = fileFromUriString(root.treeUri) ?: return null
        return runCatching { file.canonicalPath }.getOrElse { file.absolutePath }
    }

    private fun safRelativePath(parentDocId: String, childDocId: String): String? {
        if (parentDocId == childDocId) return ""
        if (parentDocId.endsWith(":") && childDocId.startsWith(parentDocId)) {
            return LibraryRoot.normalizeFolderPath(childDocId.substring(parentDocId.length))
        }
        if (childDocId.startsWith("$parentDocId/")) {
            return LibraryRoot.normalizeFolderPath(childDocId.substring(parentDocId.length + 1))
        }
        return null
    }

    private fun findContainingRoot(
        candidateKey: String,
        treeUriString: String,
        treeUri: Uri?,
        subNorm: String?,
    ): Pair<Int, String>? {
        val baseFile = fileFromUriString(treeUriString) ?: treeUri?.let {
            if (it.scheme == "file" && it.path != null) File(it.path!!) else null
        }
        val targetFile = baseFile?.let { base ->
            if (subNorm != null) File(base, subNorm) else base
        }
        val targetCanonical = targetFile?.let { f ->
            runCatching { f.canonicalPath }.getOrElse { f.absolutePath }
        }
        val candidateDocId = if (treeUri != null && treeUri.scheme == "content") {
            runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull()
        } else {
            null
        }

        val roots = _state.value.roots
        for ((index, root) in roots.withIndex()) {
            if (root.kind.isCloud) continue

            if (targetCanonical != null) {
                val rootCanonical = fileCanonicalForRoot(root)
                if (rootCanonical != null) {
                    if (targetCanonical == rootCanonical) {
                        return index to ""
                    }
                    val prefix = if (rootCanonical.endsWith(File.separator)) rootCanonical else "$rootCanonical${File.separator}"
                    if (targetCanonical.startsWith(prefix)) {
                        val rel = targetCanonical.substring(prefix.length).replace(File.separatorChar, '/')
                        return index to LibraryRoot.normalizeFolderPath(rel)
                    }
                }
            }

            if (root.kind == RootKind.PICKED && treeUri != null && treeUri.scheme == "content" && candidateDocId != null) {
                val rootUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
                if (rootUri != null && rootUri.scheme == "content" && rootUri.authority == treeUri.authority) {
                    val rootDocId = runCatching { DocumentsContract.getTreeDocumentId(rootUri) }.getOrNull()
                    if (rootDocId != null) {
                        val baseRel = safRelativePath(rootDocId, candidateDocId)
                        if (baseRel != null) {
                            return index to joinFolderPaths(baseRel, subNorm.orEmpty())
                        }
                    }
                }
            }

            if (root.kind == RootKind.PICKED && root.treeUri != null && canonicalUriKey(root.treeUri) == candidateKey) {
                return index to subNorm.orEmpty()
            }
        }
        return null
    }

    private fun findContainedChildRoots(
        treeUriString: String,
        treeUri: Uri?,
    ): List<Pair<LibraryRoot, String>> {
        val result = mutableListOf<Pair<LibraryRoot, String>>()
        val parentDir = fileFromUriString(treeUriString) ?: treeUri?.let {
            if (it.scheme == "file" && it.path != null) File(it.path!!) else null
        }

        if (parentDir != null) {
            val parentCanonical = runCatching { parentDir.canonicalPath }.getOrElse { parentDir.absolutePath }
            val prefix = if (parentCanonical.endsWith(File.separator)) parentCanonical else "$parentCanonical${File.separator}"
            for (root in _state.value.roots) {
                if (root.kind != RootKind.PICKED) continue
                val childCanonical = fileCanonicalForRoot(root) ?: continue
                if (childCanonical.startsWith(prefix)) {
                    val rel = LibraryRoot.normalizeFolderPath(
                        childCanonical.substring(prefix.length).replace(File.separatorChar, '/')
                    )
                    if (rel.isNotEmpty()) {
                        result.add(root to rel)
                    }
                }
            }
            return result
        }

        if (treeUri != null && treeUri.scheme == "content") {
            val parentDocId = runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull() ?: return emptyList()
            for (root in _state.value.roots) {
                if (root.kind != RootKind.PICKED) continue
                val childUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() } ?: continue
                if (childUri.scheme != "content" || childUri.authority != treeUri.authority) continue
                val childDocId = runCatching { DocumentsContract.getTreeDocumentId(childUri) }.getOrNull() ?: continue
                val rel = safRelativePath(parentDocId, childDocId)
                if (!rel.isNullOrEmpty()) {
                    result.add(root to rel)
                }
            }
        }
        return result
    }

    private fun migrateContainedChildRoots(
        newRootId: String,
        contained: List<Pair<LibraryRoot, String>>,
        migratedSubfolders: MutableMap<String, CloudTrackingInfo>,
        migratedExcluded: MutableList<String>,
    ) {
        if (contained.isEmpty()) return
        val containedIds = contained.map { it.first.id }.toSet()
        val idMap = HashMap<String, String>()

        synchronized(stateLock) {
            val currentState = _state.value
            for ((childRoot, childRel) in contained) {
                childRoot.trackingFor("")?.let { rootTracking ->
                    migratedSubfolders.putIfAbsent(childRel, rootTracking)
                }
                for ((subKey, info) in childRoot.trackedSubfolders) {
                    val mergedKey = joinFolderPaths(childRel, subKey)
                    if (mergedKey.isNotEmpty()) {
                        migratedSubfolders.putIfAbsent(mergedKey, info)
                    }
                }
                for (ex in childRoot.excludedPaths) {
                    val mergedEx = joinFolderPaths(childRel, ex)
                    if (mergedEx.isNotEmpty()) {
                        migratedExcluded.add(mergedEx)
                    }
                }

                val childTracks = currentState.tracks.filter { it.rootId == childRoot.id }
                for (t in childTracks) {
                    val newRel = joinFolderPaths(childRel, t.relativePath)
                    val newId = Track.makeId(newRootId, newRel)
                    idMap[t.id] = newId
                    metadataOverrides.remove(t.id)?.let { ov -> metadataOverrides[newId] = ov }
                    trackUris.remove(t.id)
                }

                val oldPrefix = "${childRoot.id}\u001F"
                for (key in folderSortOrders.keys.filter { it.startsWith(oldPrefix) }.toList()) {
                    val order = folderSortOrders.remove(key) ?: continue
                    val oldSub = key.substring(oldPrefix.length)
                    val newKey = "$newRootId\u001F${joinFolderPaths(childRel, oldSub)}"
                    folderSortOrders.putIfAbsent(newKey, order)
                }
                for (key in folderTrackOrders.keys.filter { it.startsWith(oldPrefix) }.toList()) {
                    val ids = folderTrackOrders.remove(key) ?: continue
                    val oldSub = key.substring(oldPrefix.length)
                    val newKey = "$newRootId\u001F${joinFolderPaths(childRel, oldSub)}"
                    folderTrackOrders.putIfAbsent(newKey, ids.map { idMap[it] ?: it })
                }

                releasePersistableReadPermission(childRoot.treeUri)
            }

            val nextRoots = currentState.roots.filterNot { it.id in containedIds }
            val nextTracks = currentState.tracks.filterNot { it.rootId in containedIds }
            val (nextPlaylists, nextFavourites, _) = playlistRepository.remapLocked(
                currentState.playlists,
                currentState.favourites,
                idMap,
            )
            val idx = buildAndInstallIndexLocked(nextTracks)
            _state.value = currentState.copy(
                roots = nextRoots,
                availableRootIds = currentState.availableRootIds - containedIds,
                tracks = nextTracks,
                albums = idx.albums,
                artists = idx.artists,
                playlists = nextPlaylists,
                favourites = nextFavourites,
                folderSortOrders = folderSortOrders.toMap(),
                folderTrackOrders = folderTrackOrders.toMap(),
            )
        }
        if (idMap.isNotEmpty()) {
            schedulePlaylistsSave()
        }
    }

    private suspend fun addPickedRootInternal(
        name: String,
        treeUriString: String,
        candidateKey: String,
        treeUri: Uri?,
        cloudSourceRoot: LibraryRoot? = null,
        trackedSubfolderName: String? = null,
        mergeCloudRoot: Boolean = true,
    ): Result<Unit> {
        val subNorm = trackedSubfolderName?.let { LibraryRoot.normalizeFolderPath(it) }?.takeIf { it.isNotEmpty() }
        val shouldMergeCloudRoot = mergeCloudRoot &&
            cloudSourceRoot != null &&
            cloudSourceRoot.kind.isCloud &&
            _state.value.roots.any { it.id == cloudSourceRoot.id && it.kind.isCloud }
        if (shouldMergeCloudRoot) {
            cloudSyncCoordinator.mergingCloudRootIds.add(cloudSourceRoot!!.id)
        }
        try {
            val containing = findContainingRoot(candidateKey, treeUriString, treeUri, subNorm)

            if (containing != null) {
                val (existingIndex, relPath) = containing
                val existing = _state.value.roots[existingIndex]

                if (cloudSourceRoot == null) {
                    if (relPath.isNotEmpty() && existing.isExcluded(relPath)) {
                        var applied = false
                        synchronized(stateLock) {
                            val cur = _state.value
                            val liveIndex = cur.roots.indexOfFirst { it.id == existing.id }
                            if (liveIndex >= 0) {
                                val liveExisting = cur.roots[liveIndex]
                                val updatedRoots = cur.roots.toMutableList()
                                updatedRoots[liveIndex] = liveExisting.copy(
                                    excludedPaths = unexcludePath(liveExisting.excludedPaths, relPath),
                                )
                                _state.value = cur.copy(roots = updatedRoots)
                                applied = true
                            }
                        }
                        if (!applied) return Result.failure(LibraryException.NotAFolder)
                        scheduleLibrarySave()
                        rescan()
                        return Result.success(Unit)
                    }
                    return Result.failure(LibraryException.DuplicateRoot)
                }

                val cloudKind = cloudSourceRoot.effectiveCloudKind
                val cloudProviderId = cloudSourceRoot.effectiveProviderId ?: cloudKind?.builtinProviderId
                val explicitTrackingProviderId = cloudSourceRoot.providerId?.trim()?.takeIf { it.isNotEmpty() }
                    ?: cloudSourceRoot.linkedProviderId?.trim()?.takeIf { it.isNotEmpty() }
                    ?: if (cloudKind == RootKind.CLOUD_EXTENSION) cloudProviderId else null
                val trackingInfo = cloudSourceRoot.sourceUrl?.takeIf { it.isNotBlank() }?.let { url ->
                    if (cloudKind != null) {
                        CloudTrackingInfo(
                            sourceUrl = url,
                            remoteId = cloudSourceRoot.remoteId,
                            cloudKind = cloudKind,
                            providerId = explicitTrackingProviderId,
                            cookie = cloudSourceRoot.cookie,
                            lastSyncedEpochMs = System.currentTimeMillis(),
                            streamQualityId = cloudSourceRoot.streamQualityId,
                            downloadQualityId = cloudSourceRoot.downloadQualityId,
                        )
                    } else null
                }

                var updatedRoot: LibraryRoot? = null
                synchronized(stateLock) {
                    val cur = _state.value
                    val liveIndex = cur.roots.indexOfFirst { it.id == existing.id }
                    if (liveIndex >= 0) {
                        val liveExisting = cur.roots[liveIndex]
                        val nextRoot = if (relPath.isEmpty()) {
                            liveExisting.copy(
                                sourceUrl = cloudSourceRoot.sourceUrl ?: liveExisting.sourceUrl,
                                remoteId = cloudSourceRoot.remoteId ?: liveExisting.remoteId,
                                linkedCloudKind = cloudKind ?: liveExisting.linkedCloudKind,
                                linkedProviderId = cloudProviderId ?: liveExisting.linkedProviderId,
                                cookie = cloudSourceRoot.cookie ?: liveExisting.cookie,
                                lastSyncedEpochMs = System.currentTimeMillis(),
                                streamQualityId = cloudSourceRoot.streamQualityId ?: liveExisting.streamQualityId,
                                downloadQualityId = cloudSourceRoot.downloadQualityId ?: liveExisting.downloadQualityId,
                                trackedSubfolderName = null,
                            )
                        } else {
                            val nextSubs = if (trackingInfo != null) {
                                liveExisting.trackedSubfolders + (relPath to trackingInfo)
                            } else {
                                liveExisting.trackedSubfolders
                            }
                            liveExisting.copy(
                                excludedPaths = unexcludePath(liveExisting.excludedPaths, relPath),
                                trackedSubfolders = nextSubs,
                            )
                        }
                        val updatedRoots = cur.roots.toMutableList()
                        updatedRoots[liveIndex] = nextRoot
                        _state.value = cur.copy(roots = updatedRoots)
                        updatedRoot = nextRoot
                    }
                }
                val committedRoot = updatedRoot ?: return Result.failure(LibraryException.NotAFolder)
                scheduleLibrarySave()
                rescan()
                val merged = if (shouldMergeCloudRoot) {
                    finalizeCloudRootMergeAfterExport(
                        cloudRootId = cloudSourceRoot!!.id,
                        targetRootId = committedRoot.id,
                        targetRelPath = relPath,
                        placeTargetRootAtCloudIndex = false,
                    )
                } else {
                    false
                }
                if (!merged) {
                    notifyFolderAddedForPath(committedRoot, relPath)
                }
                return Result.success(Unit)
            }

            if (treeUri != null) {
                takePersistableReadPermission(treeUri)
            }

            val newRootId = UUID.randomUUID().toString()
            val contained = if (subNorm == null) findContainedChildRoots(treeUriString, treeUri) else emptyList()
            val migratedSubfolders = linkedMapOf<String, CloudTrackingInfo>()
            val migratedExcluded = mutableListOf<String>()
            migrateContainedChildRoots(
                newRootId = newRootId,
                contained = contained,
                migratedSubfolders = migratedSubfolders,
                migratedExcluded = migratedExcluded,
            )

            val localBaseDir = fileFromUriString(treeUriString) ?: treeUri?.let {
                if (it.scheme == "file" && it.path != null) File(it.path!!) else null
            }
            val manifest = if (cloudSourceRoot == null) {
                when {
                    localBaseDir != null -> {
                        val target = if (subNorm != null) File(localBaseDir, subNorm) else localBaseDir
                        CloudExporter.loadManifest(target)
                    }
                    treeUri != null -> resolveManifestForPickedUri(treeUri, subNorm)
                    else -> null
                }
            } else {
                null
            }
            val manifestKind = manifest?.cloudKind?.let { raw ->
                runCatching { RootKind.valueOf(raw) }.getOrNull()
            }

            val cloudKind = cloudSourceRoot?.effectiveCloudKind ?: manifestKind
            val cloudProviderId = cloudSourceRoot?.effectiveProviderId
                ?: manifest?.providerId?.trim()?.takeIf { it.isNotEmpty() }
                ?: cloudKind?.builtinProviderId
            val trackingUrl = cloudSourceRoot?.sourceUrl ?: manifest?.sourceURL
            val trackingRemoteId = cloudSourceRoot?.remoteId ?: manifest?.remoteID
            val trackingSyncedMs = if (cloudSourceRoot != null) {
                System.currentTimeMillis()
            } else {
                manifest?.lastSyncedEpochMs?.takeIf { it > 0L }
            }

            val root = if (subNorm != null) {
                if (!trackingUrl.isNullOrBlank() && cloudKind != null) {
                    val explicitChildPid = cloudSourceRoot?.providerId?.trim()?.takeIf { it.isNotEmpty() }
                        ?: cloudSourceRoot?.linkedProviderId?.trim()?.takeIf { it.isNotEmpty() }
                        ?: manifest?.providerId?.trim()?.takeIf { it.isNotEmpty() }
                        ?: if (cloudKind == RootKind.CLOUD_EXTENSION) cloudProviderId else null
                    migratedSubfolders[subNorm] = CloudTrackingInfo(
                        sourceUrl = trackingUrl,
                        remoteId = trackingRemoteId,
                        cloudKind = cloudKind,
                        providerId = explicitChildPid,
                        cookie = cloudSourceRoot?.cookie,
                        lastSyncedEpochMs = trackingSyncedMs,
                        streamQualityId = cloudSourceRoot?.streamQualityId ?: manifest?.streamQualityId,
                        downloadQualityId = cloudSourceRoot?.downloadQualityId ?: manifest?.downloadQualityId,
                    )
                }
                LibraryRoot(
                    id = newRootId,
                    name = name,
                    kind = RootKind.PICKED,
                    treeUri = treeUriString,
                    excludedPaths = migratedExcluded.distinct(),
                    trackedSubfolders = migratedSubfolders,
                )
            } else {
                LibraryRoot(
                    id = newRootId,
                    name = name,
                    kind = RootKind.PICKED,
                    treeUri = treeUriString,
                    sourceUrl = trackingUrl,
                    remoteId = trackingRemoteId,
                    cookie = cloudSourceRoot?.cookie,
                    lastSyncedEpochMs = trackingSyncedMs,
                    excludedPaths = migratedExcluded.distinct(),
                    linkedCloudKind = cloudKind,
                    linkedProviderId = cloudProviderId,
                    streamQualityId = cloudSourceRoot?.streamQualityId ?: manifest?.streamQualityId,
                    downloadQualityId = cloudSourceRoot?.downloadQualityId ?: manifest?.downloadQualityId,
                    trackedSubfolders = migratedSubfolders,
                )
            }

            synchronized(stateLock) {
                val current = _state.value
                _state.value = current.copy(
                    roots = current.roots + root,
                    availableRootIds = current.availableRootIds + root.id,
                )
            }
            scheduleLibrarySave()
            rescan()
            val merged = if (shouldMergeCloudRoot) {
                finalizeCloudRootMergeAfterExport(
                    cloudRootId = cloudSourceRoot!!.id,
                    targetRootId = root.id,
                    targetRelPath = subNorm.orEmpty(),
                    placeTargetRootAtCloudIndex = true,
                )
            } else {
                false
            }
            if (!merged) {
                notifyFolderAddedForPath(root, subNorm.orEmpty())
            }
            return Result.success(Unit)
        } finally {
            if (shouldMergeCloudRoot) {
                cloudSyncCoordinator.mergingCloudRootIds.remove(cloudSourceRoot!!.id)
            }
        }
    }

    suspend fun finalizeCloudRootMergeAfterExport(
        cloudRootId: String,
        targetRootId: String,
        targetRelPath: String,
        placeTargetRootAtCloudIndex: Boolean = false,
        targetDir: File? = null,
        targetTreeUri: Uri? = null,
    ): Boolean {
        ensureLoaded()
        val normTargetPath = LibraryRoot.normalizeFolderPath(targetRelPath)
        val snapshot = synchronized(stateLock) {
            val current = _state.value
            val cloudRoot = current.roots.firstOrNull { it.id == cloudRootId && it.kind.isCloud }
                ?: return false
            val targetRoot = current.roots.firstOrNull { it.id == targetRootId && !it.kind.isCloud }
                ?: return false
            val oldCloudTracks = index.tracksForRoot(cloudRootId)
            val localTracks = if (normTargetPath.isEmpty()) {
                index.tracksForRoot(targetRootId)
            } else {
                index.subtreeTracks(targetRootId, normTargetPath)
            }
            Triple(cloudRoot, targetRoot, oldCloudTracks to localTracks)
        }
        val (_, targetRoot, trackPair) = snapshot
        val (oldCloudTracks, localTracks) = trackPair

        val manifest = withContext(Dispatchers.IO) {
            targetDir?.let { CloudExporter.loadManifest(it) }
                ?: targetTreeUri?.let { resolveManifestForPickedUri(it, null) }
                ?: resolveManifestForTargetRoot(targetRoot, normTargetPath)
        }

        val trackIdMap = buildCloudToLocalTrackIdMap(
            oldCloudTracks = oldCloudTracks,
            localTracks = localTracks,
            normTargetPath = normTargetPath,
            manifest = manifest,
        )
        val oldCloudTrackIds = oldCloudTracks.mapTo(HashSet()) { it.id }
        val preMergeUnmapped = oldCloudTrackIds - trackIdMap.keys
        if (oldCloudTracks.isEmpty() || preMergeUnmapped.isNotEmpty()) {
            return false
        }

        var playlistsUpdated = false
        synchronized(stateLock) {
            val current = _state.value
            if (current.roots.none { it.id == cloudRootId } || current.roots.none { it.id == targetRootId }) {
                return false
            }
            val liveCloudIds = current.tracks.filter { it.rootId == cloudRootId }.mapTo(HashSet()) { it.id }
            if (liveCloudIds.isEmpty() || liveCloudIds.any { it !in trackIdMap }) {
                return false
            }

            cloudSyncCoordinator.cancelAndClearRoot(cloudRootId)

            val oldCloudById = oldCloudTracks.associateBy { it.id }
            for ((oldId, newId) in trackIdMap) {
                metadataOverrides.remove(oldId)?.let { ov ->
                    val oldTrack = oldCloudById[oldId]
                    val wasFileEmbedded = oldTrack != null && isFileEmbeddedTrack(oldTrack, null)
                    val sanitized = if (wasFileEmbedded || isPlaceholderGoogleDriveArtist(ov.artist)) {
                        ov.copy(
                            artist = ov.artist?.takeUnless { isPlaceholderGoogleDriveArtist(it) },
                            albumArtist = ov.albumArtist?.takeUnless { isPlaceholderGoogleDriveArtist(it) },
                        )
                    } else {
                        ov
                    }
                    if (!sanitized.isEmpty()) {
                        metadataOverrides.putIfAbsent(newId, sanitized)
                    }
                }
            }

            val oldRootKey = folderKey(cloudRootId, "")
            val targetKey = "$targetRootId\u001F$normTargetPath"
            val oldSort = folderSortOrders[oldRootKey]
            if (oldSort != null && !folderSortOrders.containsKey(targetKey)) {
                folderSortOrders[targetKey] = oldSort
            }
            val oldOrder = folderTrackOrders[oldRootKey]
            if (oldOrder != null && !folderTrackOrders.containsKey(targetKey)) {
                val mappedOrder = oldOrder.mapNotNull { id ->
                    trackIdMap[id] ?: id.takeIf { it !in oldCloudTrackIds }
                }
                if (mappedOrder.isNotEmpty()) {
                    folderTrackOrders[targetKey] = mappedOrder
                    if (!folderSortOrders.containsKey(targetKey)) {
                        folderSortOrders[targetKey] = oldSort ?: TrackSortOrder.CUSTOM
                    }
                }
            }
            val cloudPrefix = "$cloudRootId\u001F"
            folderSortOrders.keys.removeAll { it.startsWith(cloudPrefix) }
            folderTrackOrders.keys.removeAll { it.startsWith(cloudPrefix) }

            val (nextPlaylists, nextFavs, plChanged) = playlistRepository.remapLocked(
                current.playlists,
                current.favourites,
                trackIdMap,
            )
            playlistsUpdated = plChanged

            val refreshedTracks = if (trackIdMap.isEmpty()) {
                current.tracks
            } else {
                val remappedTargets = trackIdMap.values.toHashSet()
                current.tracks.map { t ->
                    if (t.id in remappedTargets) applyMetadataOverrideLocked(t) else t
                }
            }
            val idxPre = buildAndInstallIndexLocked(refreshedTracks)
            _state.value = current.copy(
                tracks = refreshedTracks,
                albums = idxPre.albums,
                artists = idxPre.artists,
                playlists = nextPlaylists,
                favourites = nextFavs,
                folderSortOrders = folderSortOrders.toMap(),
                folderTrackOrders = folderTrackOrders.toMap(),
            )
        }

        if (playlistsUpdated) {
            schedulePlaylistsSave()
        }
        if (trackIdMap.isNotEmpty()) {
            onTracksRemapped?.invoke(trackIdMap)
        }

        var unmappedCloudIds: Set<String> = emptySet()
        synchronized(stateLock) {
            val latest = _state.value
            val cloudIdx = latest.roots.indexOfFirst { it.id == cloudRootId }
            val nextRoots = if (placeTargetRootAtCloudIndex && cloudIdx >= 0) {
                val targetObj = latest.roots.firstOrNull { it.id == targetRootId }
                val remaining = latest.roots.filterNot { it.id == cloudRootId || it.id == targetRootId }.toMutableList()
                if (targetObj != null) {
                    remaining.add(cloudIdx.coerceIn(0, remaining.size), targetObj)
                }
                remaining.toList()
            } else {
                latest.roots.filterNot { it.id == cloudRootId }
            }

            val allCloudIds = latest.tracks.filter { it.rootId == cloudRootId }.mapTo(HashSet()) { it.id }
            unmappedCloudIds = allCloudIds - trackIdMap.keys
            for (id in allCloudIds) {
                trackUris.remove(id)
                if (id in unmappedCloudIds) {
                    metadataOverrides.remove(id)
                }
            }

            val keptTracks = latest.tracks.filter { it.rootId != cloudRootId }
            val idx = buildAndInstallIndexLocked(keptTracks)
            _state.value = latest.copy(
                roots = nextRoots,
                availableRootIds = latest.availableRootIds - cloudRootId,
                tracks = keptTracks,
                albums = idx.albums,
                artists = idx.artists,
                cloudSyncProgress = latest.cloudSyncProgress - cloudRootId,
            )
        }

        if (unmappedCloudIds.isNotEmpty()) {
            forget(unmappedCloudIds)
        }
        scheduleLibrarySave()
        _lastCloudMerge.value = CloudRootMergeEvent(
            cloudRootId = cloudRootId,
            targetRootId = targetRootId,
            targetRelPath = normTargetPath,
        )
        return true
    }

    private fun resolveManifestForTargetRoot(root: LibraryRoot, normTargetPath: String): CloudFolderManifest? {
        if (root.kind == RootKind.APP_FOLDER) {
            val dir = if (normTargetPath.isEmpty()) appFolderDir else FolderScanner.fileFor(appFolderDir, normTargetPath)
            return CloudExporter.loadManifest(dir)
        }
        fileFromUriString(root.treeUri)?.let { base ->
            val dir = if (normTargetPath.isEmpty()) base else FolderScanner.fileFor(base, normTargetPath)
            return CloudExporter.loadManifest(dir)
        }
        val treeUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() } ?: return null
        return resolveManifestForPickedUri(treeUri, normTargetPath.ifEmpty { null })
    }

    private fun buildCloudToLocalTrackIdMap(
        oldCloudTracks: List<Track>,
        localTracks: List<Track>,
        normTargetPath: String,
        manifest: CloudFolderManifest?,
    ): LinkedHashMap<String, String> {
        val result = LinkedHashMap<String, String>()
        if (oldCloudTracks.isEmpty() || localTracks.isEmpty()) return result

        fun relInsideTarget(local: Track): String {
            val normRel = LibraryRoot.normalizeFolderPath(local.relativePath)
            if (normTargetPath.isEmpty()) return normRel
            val prefix = "$normTargetPath/"
            return if (normRel.startsWith(prefix)) normRel.substring(prefix.length) else normRel
        }

        val byRelExact = LinkedHashMap<String, Track>(localTracks.size)
        val byRelLower = LinkedHashMap<String, Track>(localTracks.size)
        val byFileNameLower = LinkedHashMap<String, MutableList<Track>>()
        val byStemFolded = LinkedHashMap<String, MutableList<Track>>()
        val byTitleArtist = LinkedHashMap<Pair<String, String>, MutableList<Track>>()
        val byTitle = LinkedHashMap<String, MutableList<Track>>()

        for (local in localTracks) {
            val rel = relInsideTarget(local)
            byRelExact.putIfAbsent(rel, local)
            byRelLower.putIfAbsent(rel.lowercase(), local)
            byFileNameLower.getOrPut(local.fileName.lowercase()) { mutableListOf() }.add(local)
            val stem = LibraryIndex.foldForSearch(local.fileName.substringBeforeLast('.', local.fileName))
            byStemFolded.getOrPut(stem) { mutableListOf() }.add(local)
            val titleKey = LibraryIndex.foldForSearch(local.title)
            val artistKey = LibraryIndex.foldForSearch(local.artist)
            byTitleArtist.getOrPut(titleKey to artistKey) { mutableListOf() }.add(local)
            byTitle.getOrPut(titleKey) { mutableListOf() }.add(local)
        }

        val usedLocalIds = HashSet<String>()

        if (manifest != null && manifest.tracks.isNotEmpty()) {
            for (cloud in oldCloudTracks) {
                val manifestKeys = listOfNotNull(
                    cloud.remoteTrackId?.takeIf { it.isNotBlank() },
                    cloud.relativePath.takeIf { it.isNotBlank() },
                )
                val savedName = manifestKeys.firstNotNullOfOrNull { manifest.tracks[it] }
                    ?.let { LibraryRoot.normalizeFolderPath(it) }
                    ?.takeIf { it.isNotEmpty() }
                    ?: continue
                val matched = (byRelExact[savedName] ?: byRelLower[savedName.lowercase()])
                    ?.takeIf { it.id !in usedLocalIds }
                    ?: byFileNameLower[savedName.substringAfterLast('/').lowercase()]
                        ?.firstOrNull { it.id !in usedLocalIds }
                if (matched != null) {
                    result[cloud.id] = matched.id
                    usedLocalIds.add(matched.id)
                }
            }
        }

        for (cloud in oldCloudTracks) {
            if (cloud.id in result) continue
            val sanitizedStem = LibraryIndex.foldForSearch(CloudExporter.sanitizeFileName(cloud.title, cloud.remoteTrackId ?: "track"))
            val cloudTitleKey = LibraryIndex.foldForSearch(cloud.title)
            val cloudArtistKey = LibraryIndex.foldForSearch(cloud.artist)

            val matched = byFileNameLower[cloud.fileName.lowercase()]?.firstOrNull { it.id !in usedLocalIds }
                ?: byStemFolded[sanitizedStem]?.firstOrNull { it.id !in usedLocalIds }
                ?: byTitleArtist[cloudTitleKey to cloudArtistKey]?.firstOrNull { it.id !in usedLocalIds }
                ?: byTitle[cloudTitleKey]?.firstOrNull { it.id !in usedLocalIds }
            if (matched != null) {
                result[cloud.id] = matched.id
                usedLocalIds.add(matched.id)
            }
        }

        return result
    }

    private fun notifyFolderAddedForPath(root: LibraryRoot, relPath: String) {
        val norm = LibraryRoot.normalizeFolderPath(relPath)
        val folderName = if (norm.isEmpty()) root.name else norm.substringAfterLast('/')
        val trackIds = tracksUnder(root.id, norm).map { it.id }
        onFolderAdded?.invoke(folderName, trackIds)
    }

    private fun resolveManifestForPickedUri(treeUri: Uri, subfolderName: String?): CloudFolderManifest? {
        if (treeUri.scheme == "file" && treeUri.path != null) {
            val base = File(treeUri.path!!)
            val target = subfolderName?.takeIf { it.isNotBlank() }?.let { File(base, it) } ?: base
            return CloudExporter.loadManifest(target)
        }
        val ctx = context ?: return null
        val rootDoc = runCatching { DocumentFile.fromTreeUri(ctx, treeUri) }.getOrNull() ?: return null
        var targetDoc = rootDoc
        if (!subfolderName.isNullOrBlank()) {
            for (seg in subfolderName.split('/')) {
                if (seg.isEmpty()) continue
                targetDoc = targetDoc.findFile(seg) ?: return null
            }
        }
        return CloudExporter.loadManifest(ctx, targetDoc)
    }

    fun classifyCloudUrl(rawInput: String): Pair<String, RootKind>? {
        val classified = runCatching { providerRegistry.classifyUrl(rawInput) }.getOrNull() ?: return null
        return classified.normalizedUrl to classified.provider.rootKind
    }

    fun cloudTracking(rootId: String, path: String = ""): CloudTrackingInfo? {
        val root = _state.value.roots.firstOrNull { it.id == rootId } ?: return null
        return root.trackingFor(path)
    }

    suspend fun updateCloudTrackingAddress(
        rootId: String,
        path: String = "",
        newSourceUrl: String,
        cookie: String? = null,
        providerIdHint: String? = null,
        streamQualityId: String? = null,
        downloadQualityId: String? = null,
    ): Result<CloudTrackingInfo> {
        ensureLoaded()
        val classified = try {
            withContext(Dispatchers.IO) {
                providerRegistry.classifyUrl(newSourceUrl, providerIdHint)
            } ?: return Result.failure(LibraryException.UnsupportedCloudUrl)
        } catch (err: Exception) {
            return Result.failure(err)
        }
        val cleanedUrl = classified.normalizedUrl
        val newProvider = classified.provider
        val newCloudKind = newProvider.rootKind
        val newProviderId = newProvider.providerId
        val cleanCookie = if (newProvider.supportsCookie) {
            cookie?.trim()?.takeIf { it.isNotEmpty() }
        } else {
            null
        }
        val validQualityIds = newProvider.availableQualities.mapTo(HashSet()) { it.id }
        val cleanStreamQuality = streamQualityId?.trim()?.takeIf { it.isNotEmpty() && it in validQualityIds }
        val cleanDownloadQuality = downloadQualityId?.trim()?.takeIf { it.isNotEmpty() && it in validQualityIds }
        val normPath = LibraryRoot.normalizeFolderPath(path)

        var updatedRoot: LibraryRoot? = null
        var updatedInfo: CloudTrackingInfo? = null
        var needsCloudResync = false

        synchronized(stateLock) {
            val current = _state.value
            val index = current.roots.indexOfFirst { it.id == rootId }
            if (index < 0) return Result.failure(LibraryException.NotAFolder)
            val root = current.roots[index]
            val prevTracking = root.trackingFor(normPath)
            val preservedRemoteId = if (prevTracking?.sourceUrl == cleanedUrl && prevTracking.resolvedProviderId == newProviderId) {
                prevTracking.remoteId
            } else {
                classified.remoteId
            }
            val info = CloudTrackingInfo(
                sourceUrl = cleanedUrl,
                remoteId = preservedRemoteId,
                cloudKind = newCloudKind,
                providerId = newProviderId,
                cookie = cleanCookie,
                lastSyncedEpochMs = prevTracking?.lastSyncedEpochMs,
                streamQualityId = cleanStreamQuality,
                downloadQualityId = cleanDownloadQuality,
            )

            val nextRoot = when {
                root.kind.isCloud -> {
                    needsCloudResync = root.kind != newCloudKind ||
                        root.resolvedProviderId != newProviderId ||
                        root.sourceUrl != cleanedUrl ||
                        root.cookie != cleanCookie ||
                        root.id !in current.availableRootIds
                    root.copy(
                        kind = newCloudKind,
                        sourceUrl = cleanedUrl,
                        remoteId = preservedRemoteId,
                        providerId = newProviderId,
                        cookie = cleanCookie,
                        streamQualityId = cleanStreamQuality,
                        downloadQualityId = cleanDownloadQuality,
                    )
                }
                normPath.isEmpty() -> root.copy(
                    sourceUrl = cleanedUrl,
                    remoteId = preservedRemoteId,
                    linkedCloudKind = newCloudKind,
                    linkedProviderId = newProviderId,
                    cookie = cleanCookie,
                    streamQualityId = cleanStreamQuality,
                    downloadQualityId = cleanDownloadQuality,
                    trackedSubfolderName = null,
                )
                else -> {
                    val clearLegacy = root.trackedSubfolderName?.let {
                        LibraryRoot.normalizeFolderPath(it) == normPath
                    } == true
                    val nextSubs = root.trackedSubfolders + (normPath to info)
                    if (clearLegacy) {
                        root.copy(
                            sourceUrl = null,
                            remoteId = null,
                            linkedCloudKind = null,
                            linkedProviderId = null,
                            cookie = null,
                            lastSyncedEpochMs = null,
                            streamQualityId = null,
                            downloadQualityId = null,
                            trackedSubfolderName = null,
                            trackedSubfolders = nextSubs,
                        )
                    } else {
                        root.copy(trackedSubfolders = nextSubs)
                    }
                }
            }

            val nextRoots = current.roots.toMutableList()
            nextRoots[index] = nextRoot
            val nextAvailable = if (nextRoot.kind.isCloud) {
                current.availableRootIds + nextRoot.id
            } else {
                current.availableRootIds
            }
            _state.value = current.copy(
                roots = nextRoots,
                availableRootIds = nextAvailable,
            )
            updatedRoot = nextRoot
            updatedInfo = info
        }

        scheduleLibrarySave()
        val finalRoot = updatedRoot!!
        val finalInfo = updatedInfo!!
        if (!finalRoot.kind.isCloud) {
            withContext(Dispatchers.IO) {
                rewriteManifestOnDisk(finalRoot, normPath, finalInfo)
            }
        } else if (needsCloudResync) {
            resyncReboundCloudRoot(finalRoot, newProvider)
        }
        return Result.success(finalInfo)
    }

    private suspend fun resyncReboundCloudRoot(
        root: LibraryRoot,
        provider: CloudSourceProvider,
    ) {
        if (provider.supportsTree) {
            val signal = CompletableDeferred<Result<Unit>>()
            cloudSyncCoordinator.launchCloudTreeSync(
                provider = provider,
                root = root,
                isNewRoot = false,
                firstBatchSignal = signal,
            )
            runCatching { signal.await() }
            return
        }

        val url = root.sourceUrl ?: root.remoteId ?: return
        val effectiveCookie = if (provider.supportsCookie) {
            root.cookie?.trim()?.takeIf { it.isNotEmpty() }
                ?: providerRegistry.extensionCookieFor(provider.providerId)
        } else {
            null
        }
        val playlist = try {
            withContext(Dispatchers.IO) {
                provider.fetchCollection(url, effectiveCookie)
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            return
        }

        val existingTracks = synchronized(stateLock) {
            index.tracksForRoot(root.id)
        }
        val existingByRel = LinkedHashMap<String, Track>(existingTracks.size)
        val existingByRemoteId = LinkedHashMap<String, Track>(existingTracks.size)
        for (t in existingTracks) {
            existingByRel.putIfAbsent(t.relativePath, t)
            t.remoteTrackId?.takeIf { it.isNotBlank() }?.let { rid ->
                existingByRemoteId.putIfAbsent(rid, t)
            }
        }

        val syncNow = System.currentTimeMillis()
        val syncedTracks = withContext(Dispatchers.IO) {
            buildCloudTracks(
                root = root,
                provider = provider,
                items = playlist.tracks,
                existingByRel = existingByRel,
                nowMs = syncNow,
                existingByRemoteId = existingByRemoteId,
            )
        }

        val idRemap = LinkedHashMap<String, String>()
        val matchedOldIds = HashSet<String>()
        for (newTrack in syncedTracks) {
            val matchedOld = existingByRel[newTrack.relativePath]
                ?: newTrack.remoteTrackId?.let { existingByRemoteId[it] }
            if (matchedOld != null) {
                matchedOldIds.add(matchedOld.id)
                if (matchedOld.id != newTrack.id) {
                    idRemap[matchedOld.id] = newTrack.id
                }
            }
        }
        val syncedIds = syncedTracks.mapTo(HashSet()) { it.id }
        val removedIds = existingTracks
            .filter { it.id !in matchedOldIds && it.id !in syncedIds }
            .mapTo(HashSet()) { it.id }

        var playlistsUpdated = false
        synchronized(stateLock) {
            val current = _state.value
            for ((oldId, newId) in idRemap) {
                metadataOverrides.remove(oldId)?.let { ov ->
                    metadataOverrides.putIfAbsent(newId, ov)
                }
            }
            for (rid in removedIds) {
                trackUris.remove(rid)
                metadataOverrides.remove(rid)
            }

            val finalSyncedTracks = syncedTracks.map { applyMetadataOverrideLocked(it) }
            val nextRoots = current.roots.map { r ->
                if (r.id == root.id) {
                    r.copy(
                        name = r.name.ifBlank { playlist.title },
                        remoteId = playlist.remoteId,
                        lastSyncedEpochMs = syncNow,
                    )
                } else {
                    r
                }
            }
            val activeRoots = nextRoots.associateBy { it.id }
            val combined = (current.tracks.filter { it.rootId != root.id } + finalSyncedTracks)
                .filter { track ->
                    val r = activeRoots[track.rootId] ?: return@filter false
                    !r.isExcluded(track.relativePath)
                }
                .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.title })

            val (nextPlaylists, nextFavs, plChanged) = playlistRepository.remapLocked(
                current.playlists,
                current.favourites,
                idRemap,
            )
            playlistsUpdated = plChanged
            if (idRemap.isNotEmpty()) {
                val rootPrefix = "${root.id}\u001F"
                for (key in folderTrackOrders.keys.filter { it.startsWith(rootPrefix) }.toList()) {
                    val order = folderTrackOrders[key] ?: continue
                    val mappedOrder = order.map { idRemap[it] ?: it }
                    if (mappedOrder != order) {
                        folderTrackOrders[key] = mappedOrder
                    }
                }
            }

            val idx = buildAndInstallIndexLocked(combined)
            _state.value = current.copy(
                roots = nextRoots,
                availableRootIds = current.availableRootIds + root.id,
                tracks = combined,
                albums = idx.albums,
                artists = idx.artists,
                playlists = nextPlaylists,
                favourites = nextFavs,
                folderTrackOrders = folderTrackOrders.toMap(),
            )
        }

        if (playlistsUpdated) {
            schedulePlaylistsSave()
        }
        if (idRemap.isNotEmpty()) {
            onTracksRemapped?.invoke(idRemap)
        }
        if (removedIds.isNotEmpty()) {
            forget(removedIds)
        }
        scheduleLibrarySave()
        enqueueCloudProbeCandidates(syncedTracks)
    }

    private fun rewriteManifestOnDisk(
        root: LibraryRoot,
        normPath: String,
        info: CloudTrackingInfo,
    ) {
        val baseFile: File? = when {
            root.kind == RootKind.APP_FOLDER -> appFolderDir
            else -> fileFromUriString(root.treeUri)
        }
        if (baseFile != null) {
            var targetDir: File = baseFile
            if (normPath.isNotEmpty()) {
                for (seg in normPath.split('/')) {
                    if (seg.isNotEmpty()) targetDir = File(targetDir, seg)
                }
            }
            if (!targetDir.exists() || !targetDir.isDirectory) return
            val existing = CloudExporter.loadManifest(targetDir)
            runCatching {
                CloudExporter.saveManifest(
                    targetDir,
                    CloudFolderManifest(
                        sourceURL = info.sourceUrl,
                        remoteID = info.remoteId,
                        cloudKind = info.cloudKind.name,
                        providerId = info.resolvedProviderId,
                        lastSyncedEpochMs = info.lastSyncedEpochMs ?: existing?.lastSyncedEpochMs ?: 0L,
                        streamQualityId = info.streamQualityId,
                        downloadQualityId = info.downloadQualityId,
                        tracks = existing?.tracks ?: emptyMap(),
                    ),
                )
            }
            return
        }

        val ctx = context ?: return
        val treeUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() } ?: return
        val targetDoc = lyricsRepository.resolveSafFolderDoc(ctx, treeUri, normPath) ?: return
        if (!targetDoc.exists() || !targetDoc.isDirectory || !targetDoc.canWrite()) return
        val existing = CloudExporter.loadManifest(ctx, targetDoc)
        runCatching {
            CloudExporter.saveManifest(
                ctx,
                targetDoc,
                CloudFolderManifest(
                    sourceURL = info.sourceUrl,
                    remoteID = info.remoteId,
                    cloudKind = info.cloudKind.name,
                    providerId = info.resolvedProviderId,
                    lastSyncedEpochMs = info.lastSyncedEpochMs ?: existing?.lastSyncedEpochMs ?: 0L,
                    streamQualityId = info.streamQualityId,
                    downloadQualityId = info.downloadQualityId,
                    tracks = existing?.tracks ?: emptyMap(),
                ),
            )
        }
    }

    suspend fun fetchCloudPlaylist(
        sourceUrl: String,
        cookie: String? = null,
        kindHint: RootKind? = null,
        providerIdHint: String? = null,
    ): CloudPlaylistResult = withContext(Dispatchers.IO) {
        val classified = runCatching { providerRegistry.classifyUrl(sourceUrl, providerIdHint) }.getOrNull()
        val provider = classified?.provider
            ?: providerRegistry.providerForKind(kindHint, providerIdHint)
            ?: throw CloudSourceException(
                CloudErrorCode.EXTENSION_UNAVAILABLE,
                "Cloud provider unavailable for $sourceUrl",
            )
        val cleanUrl = classified?.normalizedUrl ?: extractCloudSourceInput(sourceUrl)
        val effectiveCookie = if (provider.supportsCookie) {
            cookie?.trim()?.takeIf { it.isNotEmpty() }
                ?: providerRegistry.extensionCookieFor(provider.providerId)
        } else {
            null
        }
        provider.fetchCollection(cleanUrl, effectiveCookie)
    }

    fun markRootCloudSynced(
        rootId: String,
        syncedEpochMs: Long = System.currentTimeMillis(),
        subfolderPath: String? = null,
    ) {
        val normSub = subfolderPath?.let { LibraryRoot.normalizeFolderPath(it) }?.takeIf { it.isNotEmpty() }
        synchronized(stateLock) {
            val current = _state.value
            val index = current.roots.indexOfFirst { it.id == rootId }
            if (index < 0) return
            val root = current.roots[index]
            val updatedRoot = if (normSub == null) {
                root.copy(lastSyncedEpochMs = syncedEpochMs)
            } else {
                val existingSub = root.trackedSubfolders[normSub]
                if (existingSub != null) {
                    root.copy(
                        trackedSubfolders = root.trackedSubfolders + (normSub to existingSub.copy(lastSyncedEpochMs = syncedEpochMs)),
                    )
                } else if (root.trackedSubfolderName?.let { LibraryRoot.normalizeFolderPath(it) } == normSub) {
                    root.copy(lastSyncedEpochMs = syncedEpochMs)
                } else {
                    root
                }
            }
            val updated = current.roots.toMutableList()
            updated[index] = updatedRoot
            _state.value = current.copy(roots = updated)
        }
        scheduleLibrarySave()
    }

    suspend fun relocateRoot(rootId: String, treeUri: Uri): Result<Unit> {
        ensureLoaded()
        val current = _state.value
        val index = current.roots.indexOfFirst { it.id == rootId && it.kind == RootKind.PICKED }
        if (index < 0) return Result.success(Unit)

        val name = resolvePickedRootName(treeUri)
            ?: return Result.failure(LibraryException.NotAFolder)

        val oldUri = current.roots[index].treeUri
        if (oldUri != treeUri.toString()) {
            releasePersistableReadPermission(oldUri)
        }
        takePersistableReadPermission(treeUri)

        synchronized(stateLock) {
            val latest = _state.value
            val idx = latest.roots.indexOfFirst { it.id == rootId }
            if (idx >= 0) {
                val updatedRoots = latest.roots.toMutableList()
                updatedRoots[idx] = updatedRoots[idx].copy(
                    name = name,
                    treeUri = treeUri.toString(),
                )
                _state.value = latest.copy(
                    roots = updatedRoots,
                    availableRootIds = latest.availableRootIds + rootId,
                )
            }
        }
        scheduleLibrarySave()
        rescan()
        return Result.success(Unit)
    }

    fun prioritizeCloudFolder(rootId: String, path: String) {
        val norm = LibraryRoot.normalizeFolderPath(path)
        cloudSyncCoordinator.prioritizeFolder(rootId, norm)
        cloudMetadataProber?.prioritizeFolder(
            rootId = rootId.takeIf { it.isNotBlank() },
            folderPath = norm.takeIf { it.isNotEmpty() },
        )
    }

    suspend fun awaitCloudSync(rootId: String? = null) {
        cloudSyncCoordinator.awaitCloudSync(rootId)
    }

    suspend fun addCloudRoot(
        sourceUrl: String,
        cookie: String? = null,
        providerIdHint: String? = null,
    ): Result<Unit> {
        ensureLoaded()
        val classified = try {
            withContext(Dispatchers.IO) {
                providerRegistry.classifyUrl(sourceUrl, providerIdHint)
            } ?: return Result.failure(LibraryException.UnsupportedCloudUrl)
        } catch (err: Exception) {
            return Result.failure(err)
        }
        val provider = classified.provider
        val trimmedUrl = classified.normalizedUrl
        val cleanCookie = if (provider.supportsCookie) {
            cookie?.trim()?.takeIf { it.isNotEmpty() }
        } else {
            null
        }

        if (provider.supportsTree) {
            val draftRoot = LibraryRoot(
                id = UUID.randomUUID().toString(),
                name = provider.displayName,
                kind = provider.rootKind,
                sourceUrl = trimmedUrl,
                remoteId = classified.remoteId,
                cookie = cleanCookie,
                providerId = provider.providerId,
            )
            val firstBatchSignal = CompletableDeferred<Result<Unit>>()
            cloudSyncCoordinator.launchCloudTreeSync(
                provider = provider,
                root = draftRoot,
                isNewRoot = true,
                firstBatchSignal = firstBatchSignal,
            )
            return firstBatchSignal.await()
        }

        val playlist = try {
            val effectiveCookie = if (provider.supportsCookie) {
                cleanCookie ?: providerRegistry.extensionCookieFor(provider.providerId)
            } else {
                null
            }
            withContext(Dispatchers.IO) {
                provider.fetchCollection(trimmedUrl, effectiveCookie)
            }
        } catch (err: Exception) {
            return Result.failure(err)
        }

        val duplicate = synchronized(stateLock) {
            _state.value.roots.any {
                it.kind == provider.rootKind &&
                    it.resolvedProviderId == provider.providerId &&
                    it.remoteId == playlist.remoteId
            }
        }
        if (duplicate) {
            return Result.failure(LibraryException.DuplicateRoot)
        }

        val nowMs = System.currentTimeMillis()
        val root = LibraryRoot(
            id = UUID.randomUUID().toString(),
            name = playlist.title,
            kind = provider.rootKind,
            sourceUrl = trimmedUrl,
            remoteId = playlist.remoteId,
            cookie = cleanCookie,
            lastSyncedEpochMs = nowMs,
            providerId = provider.providerId,
        )

        val newTracks = withContext(Dispatchers.IO) {
            buildCloudTracks(
                root = root,
                provider = provider,
                items = playlist.tracks,
                existingByRel = emptyMap(),
                nowMs = nowMs,
            )
        }

        synchronized(stateLock) {
            val current = _state.value
            val nextRoots = current.roots + root
            val activeRoots = nextRoots.associateBy { it.id }
            val filtered = (current.tracks + newTracks).filter { track ->
                val r = activeRoots[track.rootId] ?: return@filter false
                !r.isExcluded(track.relativePath)
            }.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.title })
            val idx = buildAndInstallIndexLocked(filtered)
            _state.value = current.copy(
                roots = nextRoots,
                availableRootIds = current.availableRootIds + root.id,
                tracks = filtered,
                albums = idx.albums,
                artists = idx.artists,
            )
        }
        scheduleLibrarySave()
        enqueueCloudProbeCandidates(newTracks)
        onFolderAdded?.invoke(root.name, newTracks.map { it.id })
        return Result.success(Unit)
    }

    fun removeRoot(rootId: String) {
        cloudSyncCoordinator.cancelAndClearRoot(rootId)

        var removedIds: Set<String> = emptySet()
        synchronized(stateLock) {
            val current = _state.value
            val index = current.roots.indexOfFirst { it.id == rootId }
            if (index < 0) return
            val root = current.roots[index]
            if (root.kind == RootKind.APP_FOLDER) return

            if (root.kind == RootKind.PICKED) {
                releasePersistableReadPermission(root.treeUri)
            }

            val updatedRoots = current.roots.toMutableList().apply { removeAt(index) }
            removedIds = current.tracks.filter { it.rootId == rootId }.map { it.id }.toSet()
            val keptTracks = current.tracks.filter { it.rootId != rootId }
            for (id in removedIds) {
                trackUris.remove(id)
                metadataOverrides.remove(id)
            }
            val rootPrefix = "$rootId\u001F"
            folderSortOrders.keys.removeAll { it.startsWith(rootPrefix) }
            folderTrackOrders.keys.removeAll { it.startsWith(rootPrefix) }

            val idx = buildAndInstallIndexLocked(keptTracks)
            _state.value = current.copy(
                roots = updatedRoots,
                availableRootIds = current.availableRootIds - rootId,
                tracks = keptTracks,
                albums = idx.albums,
                artists = idx.artists,
                folderSortOrders = folderSortOrders.toMap(),
                folderTrackOrders = folderTrackOrders.toMap(),
                cloudSyncProgress = current.cloudSyncProgress - rootId,
            )
        }
        forget(removedIds)
        scheduleLibrarySave()
    }

    /** Excludes a subfolder from the library without deleting files on disk. */
    fun removeSubfolder(rootId: String, path: String) {
        val norm = LibraryRoot.normalizeFolderPath(path)
        if (norm.isEmpty()) return

        var removedIds: Set<String> = emptySet()
        var keysToKeep: Set<String>? = null
        synchronized(stateLock) {
            val current = _state.value
            val index = current.roots.indexOfFirst { it.id == rootId }
            if (index < 0) return

            val existingExcluded = current.roots[index].excludedPaths
                .map { LibraryRoot.normalizeFolderPath(it) }
                .filter { it.isNotEmpty() }
            val alreadyCovered = existingExcluded.any { ex -> norm == ex || norm.startsWith("$ex/") }
            val nextExcluded = if (alreadyCovered) {
                existingExcluded
            } else {
                (existingExcluded.filterNot { ex -> ex.startsWith("$norm/") } + norm).sorted()
            }

            val updatedRoots = current.roots.toMutableList()
            updatedRoots[index] = updatedRoots[index].copy(excludedPaths = nextExcluded)

            removedIds = current.tracks
                .filter { it.rootId == rootId && LibraryRoot.folderContains(norm, it.relativePath) }
                .mapTo(HashSet()) { it.id }

            if (removedIds.isEmpty()) {
                _state.value = current.copy(roots = updatedRoots)
            } else {
                val keptTracks = current.tracks.filter { it.id !in removedIds }
                for (id in removedIds) {
                    trackUris.remove(id)
                    metadataOverrides.remove(id)
                }
                val idx = buildAndInstallIndexLocked(keptTracks)
                _state.value = current.copy(
                    roots = updatedRoots,
                    tracks = keptTracks,
                    albums = idx.albums,
                    artists = idx.artists,
                )
                keysToKeep = keptTracks.mapNotNull { it.artworkKey }.toSet() +
                    metadataOverrides.values.mapNotNull { it.artworkKey }
            }
        }

        if (removedIds.isNotEmpty()) {
            forget(removedIds)
        }
        scheduleLibrarySave()
        keysToKeep?.let { artwork.prune(it) }
    }

    /** Clears excluded subfolders on [rootId] and rescans so its songs return. */
    suspend fun restoreExcludedFolders(rootId: String) {
        ensureLoaded()
        var changed = false
        synchronized(stateLock) {
            val current = _state.value
            val index = current.roots.indexOfFirst { it.id == rootId }
            if (index >= 0 && current.roots[index].excludedPaths.isNotEmpty()) {
                val updatedRoots = current.roots.toMutableList()
                updatedRoots[index] = updatedRoots[index].copy(excludedPaths = emptyList())
                _state.value = current.copy(roots = updatedRoots)
                changed = true
            }
        }
        if (!changed) return
        scheduleLibrarySave()
        rescan()
    }

    fun displayLocation(track: Track): String {
        if (track.isEphemeral) {
            return track.relativePath
        }
        val root = _state.value.roots.firstOrNull { it.id == track.rootId }
            ?: return track.relativePath
        val normRel = LibraryRoot.normalizeFolderPath(track.relativePath)
        return when {
            root.kind.isCloud -> {
                if (normRel.isEmpty()) root.name else "${root.name}/$normRel"
            }
            root.kind == RootKind.APP_FOLDER -> {
                if (normRel.isEmpty()) appFolderDir.absolutePath
                else FolderScanner.fileFor(appFolderDir, normRel).absolutePath
            }
            else -> {
                val baseDir = fileFromUriString(root.treeUri)
                if (baseDir != null) {
                    if (normRel.isEmpty()) baseDir.absolutePath
                    else FolderScanner.fileFor(baseDir, normRel).absolutePath
                } else {
                    formatSafDisplayPath(root, normRel)
                }
            }
        }
    }

    fun displayFolderLocation(rootId: String, path: String): String {
        val normPath = LibraryRoot.normalizeFolderPath(path)
        val root = _state.value.roots.firstOrNull { it.id == rootId }
            ?: return normPath
        return when {
            root.kind.isCloud -> {
                root.trackingFor(normPath)?.sourceUrl
                    ?: root.sourceUrl
                    ?: if (normPath.isEmpty()) root.name else "${root.name}/$normPath"
            }
            root.kind == RootKind.APP_FOLDER -> {
                if (normPath.isEmpty()) appFolderDir.absolutePath
                else FolderScanner.fileFor(appFolderDir, normPath).absolutePath
            }
            else -> {
                val baseDir = fileFromUriString(root.treeUri)
                if (baseDir != null) {
                    if (normPath.isEmpty()) baseDir.absolutePath
                    else FolderScanner.fileFor(baseDir, normPath).absolutePath
                } else {
                    formatSafDisplayPath(root, normPath)
                }
            }
        }
    }

    private fun formatSafDisplayPath(root: LibraryRoot, normRel: String): String {
        val treeUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
        val docId = if (treeUri != null) {
            runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull()
        } else {
            null
        }
        val decodedBase = if (!docId.isNullOrBlank()) {
            when {
                docId.startsWith("raw:") -> docId.removePrefix("raw:").trimEnd('/')
                ':' in docId -> {
                    val volume = docId.substringBefore(':')
                    val sub = docId.substringAfter(':').trim('/')
                    when {
                        volume.equals("primary", ignoreCase = true) && sub.isNotEmpty() -> "/storage/emulated/0/$sub"
                        volume.equals("primary", ignoreCase = true) -> "/storage/emulated/0"
                        sub.isNotEmpty() -> "$volume/$sub"
                        else -> root.name
                    }
                }
                else -> root.name
            }
        } else {
            root.name
        }
        return if (normRel.isEmpty()) decodedBase else "$decodedBase/$normRel"
    }

    /** Excludes an individual track from the library without deleting its file on disk. */
    fun removeTrackFromLibrary(trackId: String) {
        val removedSet = setOf(trackId)
        synchronized(stateLock) {
            val current = _state.value
            val track = index.byId[trackId] ?: current.tracks.firstOrNull { it.id == trackId } ?: return
            val rootIndex = current.roots.indexOfFirst { it.id == track.rootId }
            val normRel = LibraryRoot.normalizeFolderPath(track.relativePath)

            val updatedRoots = if (rootIndex >= 0 && normRel.isNotEmpty()) {
                val root = current.roots[rootIndex]
                val existingExcluded = root.excludedPaths
                    .map { LibraryRoot.normalizeFolderPath(it) }
                    .filter { it.isNotEmpty() }
                val alreadyCovered = existingExcluded.any { ex -> normRel == ex || normRel.startsWith("$ex/") }
                if (alreadyCovered) {
                    current.roots
                } else {
                    val nextExcluded = (existingExcluded + normRel).distinct().sorted()
                    current.roots.toMutableList().apply {
                        this[rootIndex] = root.copy(excludedPaths = nextExcluded)
                    }
                }
            } else {
                current.roots
            }

            val keptTracks = current.tracks.filter { it.id != trackId }
            trackUris.remove(trackId)
            metadataOverrides.remove(trackId)
            val idx = buildAndInstallIndexLocked(keptTracks)

            _state.value = current.copy(
                roots = updatedRoots,
                tracks = keptTracks,
                albums = idx.albums,
                artists = idx.artists,
            )
        }
        forget(removedSet)
        scheduleLibrarySave()
    }

    /** Permanently deletes a local track file from disk and removes it from the library. */
    fun deleteTrackFile(trackId: String): Result<Unit> {
        val current = _state.value
        val track = index.byId[trackId] ?: current.tracks.firstOrNull { it.id == trackId }
            ?: return Result.failure(IllegalArgumentException("Track not found."))
        if (track.isCloud || track.isEphemeral) {
            return Result.failure(IllegalStateException("Cloud tracks cannot be deleted from device."))
        }
        val root = current.roots.firstOrNull { it.id == track.rootId }
            ?: return Result.failure(IllegalStateException("Folder could not be found."))
        if (root.kind.isCloud) {
            return Result.failure(IllegalStateException("Cloud tracks cannot be deleted from device."))
        }

        val normRel = LibraryRoot.normalizeFolderPath(track.relativePath)
        if (normRel.isEmpty()) {
            return Result.failure(IllegalArgumentException("Track path is empty."))
        }

        onBeforeDeletingTracks?.invoke(setOf(trackId))

        val deleteResult = deleteTrackOnDisk(root, normRel, track.fileName)
        if (deleteResult.isFailure) {
            return deleteResult
        }

        val keysToKeep: Set<String>
        synchronized(stateLock) {
            val latest = _state.value
            val keptTracks = latest.tracks.filter { it.id != trackId }
            trackUris.remove(trackId)
            metadataOverrides.remove(trackId)
            val idx = buildAndInstallIndexLocked(keptTracks)
            _state.value = latest.copy(
                tracks = keptTracks,
                albums = idx.albums,
                artists = idx.artists,
            )
            keysToKeep = keptTracks.mapNotNull { it.artworkKey }.toSet() +
                metadataOverrides.values.mapNotNull { it.artworkKey }
        }
        forget(setOf(trackId))
        scheduleLibrarySave()
        artwork.prune(keysToKeep)
        return Result.success(Unit)
    }

    private fun deleteTrackOnDisk(root: LibraryRoot, normRel: String, fileName: String): Result<Unit> {
        val baseDir: File? = when (root.kind) {
            RootKind.APP_FOLDER -> appFolderDir
            RootKind.PICKED -> fileFromUriString(root.treeUri)
            else -> null
        }
        if (baseDir != null) {
            return runCatching {
                val baseCanonical = baseDir.canonicalFile
                val targetFile = FolderScanner.fileFor(baseDir, normRel)
                val targetCanonical = targetFile.canonicalFile
                val prefix = baseCanonical.path.let { if (it.endsWith(File.separator)) it else "$it${File.separator}" }
                if (!targetCanonical.path.startsWith(prefix)) {
                    throw SecurityException("Refusing to delete file outside folder root.")
                }
                if (!targetFile.exists()) {
                    throw IllegalStateException("File does not exist on device: $fileName")
                }
                if (!targetFile.delete()) {
                    throw IllegalStateException("Could not delete file: $fileName")
                }
            }
        }

        val ctx = context ?: return Result.failure(IllegalStateException("Android context unavailable."))
        val treeUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
            ?: return Result.failure(IllegalStateException("Folder URI is missing."))
        return runCatching {
            val folderPath = normRel.substringBeforeLast('/', "")
            val dirDoc = lyricsRepository.resolveSafFolderDoc(ctx, treeUri, folderPath)
                ?: throw IllegalStateException("Could not open folder on device.")
            val targetDoc = dirDoc.findFile(fileName)?.takeIf { !it.isDirectory }
                ?: dirDoc.listFiles().firstOrNull { !it.isDirectory && it.name.equals(fileName, ignoreCase = true) }
                ?: throw IllegalStateException("File does not exist on device: $fileName")
            if (!targetDoc.canWrite() || !dirDoc.canWrite()) {
                throw IllegalStateException("Folder or file is read-only.")
            }
            if (!targetDoc.delete()) {
                throw IllegalStateException("Could not delete file: $fileName")
            }
        }
    }

    /** Permanently deletes a local subfolder or picked root on disk and removes affected tracks from library. */
    fun deleteFolderFiles(rootId: String, path: String): Result<Unit> {
        val normPath = LibraryRoot.normalizeFolderPath(path)
        val current = _state.value
        val root = current.roots.firstOrNull { it.id == rootId }
            ?: return Result.failure(IllegalStateException("Folder could not be found."))

        if (root.kind == RootKind.APP_FOLDER && normPath.isEmpty()) {
            return Result.failure(IllegalStateException("The Musico app folder cannot be deleted."))
        }
        if (root.kind.isCloud) {
            return Result.failure(IllegalStateException("Cloud folders cannot be deleted from device."))
        }

        val affectedIds = if (normPath.isEmpty()) {
            current.tracks.filter { it.rootId == rootId }.map { it.id }.toSet()
        } else {
            current.tracks.filter { it.rootId == rootId && LibraryRoot.folderContains(normPath, it.relativePath) }
                .map { it.id }
                .toSet()
        }

        if (affectedIds.isNotEmpty()) {
            onBeforeDeletingTracks?.invoke(affectedIds)
        }

        val deleteResult = deleteFolderOnDisk(root, normPath)
        if (deleteResult.isFailure) {
            return deleteResult
        }

        val keysToKeep: Set<String>
        if (normPath.isEmpty()) {
            cloudSyncCoordinator.cancelAndClearRoot(rootId)
            synchronized(stateLock) {
                val latest = _state.value
                if (root.kind == RootKind.PICKED) {
                    releasePersistableReadPermission(root.treeUri)
                }
                val updatedRoots = latest.roots.filterNot { it.id == rootId }
                val allRootTrackIds = latest.tracks.filter { it.rootId == rootId }.map { it.id }.toSet()
                val keptTracks = latest.tracks.filter { it.rootId != rootId }
                for (id in allRootTrackIds) {
                    trackUris.remove(id)
                    metadataOverrides.remove(id)
                }
                val rootPrefix = "$rootId\u001F"
                folderSortOrders.keys.removeAll { it.startsWith(rootPrefix) }
                folderTrackOrders.keys.removeAll { it.startsWith(rootPrefix) }
                val idx = buildAndInstallIndexLocked(keptTracks)
                _state.value = latest.copy(
                    roots = updatedRoots,
                    availableRootIds = latest.availableRootIds - rootId,
                    tracks = keptTracks,
                    albums = idx.albums,
                    artists = idx.artists,
                    folderSortOrders = folderSortOrders.toMap(),
                    folderTrackOrders = folderTrackOrders.toMap(),
                    cloudSyncProgress = latest.cloudSyncProgress - rootId,
                )
                keysToKeep = keptTracks.mapNotNull { it.artworkKey }.toSet() +
                    metadataOverrides.values.mapNotNull { it.artworkKey }
            }
            forget(affectedIds)
            scheduleLibrarySave()
        } else {
            synchronized(stateLock) {
                val latest = _state.value
                val rootIndex = latest.roots.indexOfFirst { it.id == rootId }
                val updatedRoots = if (rootIndex >= 0) {
                    val r = latest.roots[rootIndex]
                    val nextExcluded = r.excludedPaths.filterNot { ex ->
                        val normEx = LibraryRoot.normalizeFolderPath(ex)
                        normEx == normPath || normEx.startsWith("$normPath/")
                    }
                    val nextTracked = r.trackedSubfolders.filterKeys { k ->
                        val normK = LibraryRoot.normalizeFolderPath(k)
                        normK != normPath && !normK.startsWith("$normPath/")
                    }
                    latest.roots.toMutableList().apply {
                        this[rootIndex] = r.copy(
                            excludedPaths = nextExcluded,
                            trackedSubfolders = nextTracked,
                        )
                    }
                } else {
                    latest.roots
                }
                val keptTracks = latest.tracks.filter { it.id !in affectedIds }
                for (id in affectedIds) {
                    trackUris.remove(id)
                    metadataOverrides.remove(id)
                }
                val exactFolderKey = "$rootId\u001F$normPath"
                val subFolderPrefix = "$rootId\u001F$normPath/"
                folderSortOrders.keys.removeAll { it == exactFolderKey || it.startsWith(subFolderPrefix) }
                folderTrackOrders.keys.removeAll { it == exactFolderKey || it.startsWith(subFolderPrefix) }

                val idx = buildAndInstallIndexLocked(keptTracks)
                _state.value = latest.copy(
                    roots = updatedRoots,
                    tracks = keptTracks,
                    albums = idx.albums,
                    artists = idx.artists,
                    folderSortOrders = folderSortOrders.toMap(),
                    folderTrackOrders = folderTrackOrders.toMap(),
                )
                keysToKeep = keptTracks.mapNotNull { it.artworkKey }.toSet() +
                    metadataOverrides.values.mapNotNull { it.artworkKey }
            }
            forget(affectedIds)
            scheduleLibrarySave()
        }

        artwork.prune(keysToKeep)
        return Result.success(Unit)
    }

    private fun deleteFolderOnDisk(root: LibraryRoot, normPath: String): Result<Unit> {
        val baseDir: File? = when (root.kind) {
            RootKind.APP_FOLDER -> appFolderDir
            RootKind.PICKED -> fileFromUriString(root.treeUri)
            else -> null
        }
        if (baseDir != null) {
            return runCatching {
                val baseCanonical = baseDir.canonicalFile
                val targetDir = if (normPath.isEmpty()) baseDir else FolderScanner.fileFor(baseDir, normPath)
                val targetCanonical = targetDir.canonicalFile
                if (normPath.isNotEmpty()) {
                    val prefix = baseCanonical.path.let { if (it.endsWith(File.separator)) it else "$it${File.separator}" }
                    if (!targetCanonical.path.startsWith(prefix)) {
                        throw SecurityException("Refusing to delete folder outside root.")
                    }
                }
                if (!targetDir.exists()) {
                    throw IllegalStateException("Folder does not exist on device.")
                }
                if (!targetDir.deleteRecursively()) {
                    throw IllegalStateException("Could not delete folder: ${targetDir.name}")
                }
            }
        }

        val ctx = context ?: return Result.failure(IllegalStateException("Android context unavailable."))
        val treeUri = root.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
            ?: return Result.failure(IllegalStateException("Folder URI is missing."))
        return runCatching {
            val targetDoc = lyricsRepository.resolveSafFolderDoc(ctx, treeUri, normPath)
                ?: throw IllegalStateException("Folder does not exist on device.")
            if (!targetDoc.canWrite()) {
                throw IllegalStateException("Folder is read-only.")
            }
            if (!targetDoc.delete()) {
                throw IllegalStateException("Could not delete folder.")
            }
        }
    }

    suspend fun rescan() {
        ensureLoaded()
        val alreadyScanning = synchronized(stateLock) {
            if (_state.value.isScanning) {
                rescanRequested = true
                true
            } else {
                _state.value = _state.value.copy(isScanning = true)
                false
            }
        }
        if (alreadyScanning) {
            while (_state.value.isScanning) {
                delay(50)
            }
            return
        }

        cloudMetadataProber?.clearFailures()
        try {
            coroutineScope {
                scanningJob = launch {
                    do {
                        synchronized(stateLock) { rescanRequested = false }
                        scanOnce()
                    } while (synchronized(stateLock) { rescanRequested })
                }
                scanningJob?.join()
                scanningJob = null
            }
        } finally {
            synchronized(stateLock) {
                _state.value = _state.value.copy(isScanning = false)
            }
            _scanProgress.value = ScanProgress()
            cloudMetadataProber?.scheduleCandidatesFromStore()
        }
    }

    private suspend fun scanOnce() {
        _scanProgress.value = ScanProgress(0, 0)

        val (currentRoots, currentTracks, reread) = synchronized(stateLock) {
            val cur = _state.value
            Triple(cur.roots, cur.tracks, rereadAll)
        }
        val checkedRootIds = currentRoots.mapTo(HashSet()) { it.id }
        val availableNow = withContext(Dispatchers.IO) { computeAvailableRootIds(currentRoots) }
        synchronized(stateLock) {
            val cur = _state.value
            val liveRootIds = cur.roots.mapTo(HashSet()) { it.id }
            val preservedNewAvailable = cur.availableRootIds.filterTo(HashSet()) {
                it !in checkedRootIds && it in liveRootIds
            }
            val nextAvailable = availableNow.filterTo(HashSet()) { it in liveRootIds } + preservedNewAvailable
            _state.value = cur.copy(availableRootIds = nextAvailable)
        }

        // Only tracks/roots belonging to [replacedRootIds] are replaced by this scan pass;
        // skipped/unreadable/progressive/concurrently-added roots stay untouched on live state.
        val replacedRootIds = HashSet<String>()
        val replacementTracks = ArrayList<Track>()
        val updatedRootsById = HashMap<String, LibraryRoot>()
        val pending = mutableListOf<PendingLocalScan>()
        val removed = mutableSetOf<String>()
        val scannedUriUpdates = HashMap<String, String>()
        var rootsChanged = false
        var cloudTracksChanged = false

        for (root in currentRoots) {
            if (root.id !in availableNow) continue
            val existingTracks = currentTracks.filter { it.rootId == root.id }

            if (root.kind.isCloud) {
                if (root.id in cloudSyncCoordinator.mergingCloudRootIds) {
                    continue
                }
                val url = root.sourceUrl ?: root.remoteId
                val provider = providerRegistry.providerForRoot(root)
                if (url.isNullOrBlank() || provider == null) {
                    continue
                }
                if (provider.supportsTree) {
                    val signal = CompletableDeferred<Result<Unit>>()
                    cloudSyncCoordinator.launchCloudTreeSync(
                        provider = provider,
                        root = root,
                        isNewRoot = false,
                        firstBatchSignal = signal,
                    )
                    signal.await()
                    continue
                }
                val syncResult = withContext(Dispatchers.IO) {
                    val effectiveCookie = if (provider.supportsCookie) {
                        root.cookie?.trim()?.takeIf { it.isNotEmpty() }
                            ?: providerRegistry.extensionCookieFor(provider.providerId)
                    } else {
                        null
                    }
                    runCatching {
                        provider.fetchCollection(url, effectiveCookie)
                    }
                }
                val playlist = syncResult.getOrNull()
                if (playlist == null || (playlist.tracks.isEmpty() && existingTracks.isNotEmpty())) {
                    // Retain existing cloud tracks on transient network errors.
                    continue
                }

                val existingByRel = LinkedHashMap<String, Track>()
                for (t in existingTracks) {
                    existingByRel.putIfAbsent(t.relativePath, t)
                }
                val syncNow = System.currentTimeMillis()
                val syncedTracks = withContext(Dispatchers.IO) {
                    buildCloudTracks(
                        root = root,
                        provider = provider,
                        items = playlist.tracks,
                        existingByRel = existingByRel,
                        nowMs = syncNow,
                    )
                }
                val seenRels = syncedTracks.map { it.relativePath }.toSet()
                for ((rel, oldTrack) in existingByRel) {
                    if (rel !in seenRels) {
                        removed.add(oldTrack.id)
                    }
                }
                if (syncedTracks != existingTracks) {
                    cloudTracksChanged = true
                }
                replacedRootIds.add(root.id)
                replacementTracks.addAll(syncedTracks)
                enqueueCloudProbeCandidates(syncedTracks)
                updatedRootsById[root.id] = root.copy(
                    name = playlist.title.ifBlank { root.name },
                    providerId = provider.providerId,
                    lastSyncedEpochMs = syncNow,
                )
                rootsChanged = true
                continue
            }

            // Single-pass scan returning both audio files and cloud manifest discovery.
            val scanResult = withContext(Dispatchers.IO) {
                localScanner.scanRootWithCloudDiscovery(root)
            }
            val scanned = scanResult?.files
            val discovery = scanResult?.cloudDiscovery

            // Treat unreachable/suddenly empty picked root as temporarily unreadable to avoid purging playlists.
            if (scanned == null || (scanned.isEmpty() && existingTracks.isNotEmpty() && root.kind == RootKind.PICKED)) {
                continue
            }

            var effectiveRoot = root
            if (discovery != null) {
                val syncedRoot = localScanner.reconcileLocalCloudTracking(root, scanned, discovery)
                if (syncedRoot != root) {
                    updatedRootsById[root.id] = syncedRoot
                    effectiveRoot = syncedRoot
                    rootsChanged = true
                }
            }
            replacedRootIds.add(root.id)

            val existingByRel = LinkedHashMap<String, Track>()
            for (t in existingTracks) {
                existingByRel.putIfAbsent(t.relativePath, t)
            }

            val seen = mutableSetOf<String>()
            for (file in scanned) {
                if (effectiveRoot.isExcluded(file.relativePath)) continue
                if (!seen.add(file.relativePath)) continue
                val old = existingByRel[file.relativePath]
                if (old != null && file.uriString != null) {
                    scannedUriUpdates[old.id] = file.uriString
                }
                if (!reread &&
                    old != null &&
                    old.fileSize == file.fileSize &&
                    abs(old.modifiedEpochMs - file.modifiedEpochMs) < 1L
                ) {
                    val refreshedOld = synchronized(stateLock) { applyMetadataOverrideLocked(old) }
                    replacementTracks.add(refreshedOld)
                } else {
                    pending.add(PendingLocalScan(root = effectiveRoot, file = file, old = old))
                }
            }

            for ((rel, track) in existingByRel) {
                if (rel !in seen) {
                    removed.add(track.id)
                }
            }
        }

        if (scannedUriUpdates.isNotEmpty()) {
            synchronized(stateLock) {
                trackUris.putAll(scannedUriUpdates)
            }
        }

        val nowMs = System.currentTimeMillis()
        val extracted = localScanner.extractPendingTracks(
            pending = pending,
            nowMs = nowMs,
            batchSize = batchSize,
            onProgress = { done, total ->
                _scanProgress.value = ScanProgress(done, total)
            },
            onBatchExtracted = { batch, remainingOld ->
                synchronized(stateLock) {
                    for (item in batch) {
                        if (item.uriString != null) {
                            trackUris[item.track.id] = item.uriString
                        }
                    }
                }
                replacementTracks.addAll(batch.map { it.track })
                // Intermediate UI batch publish skips saveLibrary() and preserves any concurrently added roots.
                publishInMemoryForReplacedRoots(replacementTracks + remainingOld, replacedRootIds)
            },
        )

        // Add any final-chunk extracted tracks not yet added by intermediate callbacks.
        val addedIds = replacementTracks.mapTo(HashSet()) { it.id }
        val finalChunkUris = HashMap<String, String>()
        for (item in extracted) {
            if (item.uriString != null) {
                finalChunkUris[item.track.id] = item.uriString
            }
            if (item.track.id !in addedIds) {
                replacementTracks.add(item.track)
                addedIds.add(item.track.id)
            }
        }
        if (finalChunkUris.isNotEmpty()) {
            synchronized(stateLock) {
                trackUris.putAll(finalChunkUris)
            }
        }

        var hadStateChange = false
        var finalRemoved: Set<String> = emptySet()
        var keysToKeep: Set<String>? = null
        synchronized(stateLock) {
            val latest = _state.value
            val finalRoots = if (rootsChanged) {
                latest.roots.map { existing ->
                    if (existing.id in replacedRootIds) {
                        updatedRootsById[existing.id] ?: existing
                    } else {
                        existing
                    }
                }
            } else {
                latest.roots
            }
            val activeRoots = finalRoots.associateBy { it.id }
            val preservedTracks = latest.tracks.filter { it.rootId !in replacedRootIds }
            // Re-apply any metadataOverrides written concurrently during the scan.
            val finalTracks = (preservedTracks + replacementTracks.filter { it.rootId in replacedRootIds })
                .filter { track ->
                    val r = activeRoots[track.rootId] ?: return@filter false
                    !r.isExcluded(track.relativePath)
                }
                .map { applyMetadataOverrideLocked(it) }
                .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.title })

            val finalIds = finalTracks.mapTo(HashSet()) { it.id }
            finalRemoved = removed.filterTo(HashSet()) { it !in finalIds }
            if (reread) rereadAll = false

            if (pending.isEmpty() && finalRemoved.isEmpty() && !cloudTracksChanged && finalTracks.size == latest.tracks.size) {
                if (rootsChanged) {
                    _state.value = latest.copy(roots = finalRoots)
                }
            } else {
                hadStateChange = true
                for (id in finalRemoved) {
                    trackUris.remove(id)
                    metadataOverrides.remove(id)
                }
                val idx = buildAndInstallIndexLocked(finalTracks)
                _state.value = latest.copy(
                    roots = finalRoots,
                    tracks = finalTracks,
                    albums = idx.albums,
                    artists = idx.artists,
                )
                keysToKeep = finalTracks.mapNotNull { it.artworkKey }.toSet() +
                    metadataOverrides.values.mapNotNull { it.artworkKey }
            }
        }

        if (!hadStateChange && finalRemoved.isEmpty()) {
            if (reread || rootsChanged) scheduleLibrarySave()
            return
        }

        scheduleLibrarySave()
        if (finalRemoved.isNotEmpty()) {
            forget(finalRemoved)
        }
        keysToKeep?.let { keep ->
            withContext(Dispatchers.IO) {
                artwork.prune(keep)
            }
        }
    }

    private fun publishInMemoryForReplacedRoots(
        replacementTracks: List<Track>,
        replacedRootIds: Set<String>,
    ) {
        synchronized(stateLock) {
            val current = _state.value
            val preservedTracks = current.tracks.filter { it.rootId !in replacedRootIds }
            val merged = preservedTracks + replacementTracks.filter { it.rootId in replacedRootIds }
            val activeRoots = current.roots.associateBy { it.id }
            val filtered = merged.filter { track ->
                val r = activeRoots[track.rootId] ?: return@filter false
                !r.isExcluded(track.relativePath)
            }.map { applyMetadataOverrideLocked(it) }
                .sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.title })
            val idx = buildAndInstallIndexLocked(filtered)
            _state.value = current.copy(
                tracks = filtered,
                albums = idx.albums,
                artists = idx.artists,
            )
        }
    }

    private suspend fun buildCloudTracks(
        root: LibraryRoot,
        provider: CloudSourceProvider?,
        items: List<CloudTrackMetadata>,
        existingByRel: Map<String, Track>,
        nowMs: Long,
        existingByRemoteId: Map<String, Track> = emptyMap(),
    ): List<Track> {
        val artKeysByUrl = HashMap<String, String?>()
        val seenRel = HashSet<String>()
        val result = ArrayList<Track>(items.size)
        val sourceSlug = provider?.cloudSourceSlug ?: when (root.kind) {
            RootKind.CLOUD_GOOGLE_DRIVE -> CloudSource.GOOGLE_DRIVE
            RootKind.CLOUD_EXTENSION -> root.resolvedProviderId ?: root.kind.name.lowercase()
            else -> root.kind.name.lowercase()
        }
        val cloudSource = provider?.cloudSourceSlug
            ?: root.resolvedProviderId
            ?: when (root.kind) {
                RootKind.CLOUD_GOOGLE_DRIVE -> CloudSource.GOOGLE_DRIVE
                else -> root.kind.name.lowercase()
            }
        val artHeaders = provider?.artworkHeaders().orEmpty()

        for ((index, meta) in items.withIndex()) {
            val relPath = meta.relativePath
                ?.let { LibraryRoot.normalizeFolderPath(it) }
                ?.takeIf { it.isNotEmpty() }
                ?: "$sourceSlug/${meta.remoteTrackId}"
            if (root.isExcluded(relPath)) continue
            if (!seenRel.add(relPath)) continue
            val old = existingByRel[relPath] ?: existingByRemoteId[meta.remoteTrackId]
            val artUrl = meta.artworkUrl

            val artworkKey = when {
                old != null &&
                    old.remoteArtworkUrl == artUrl &&
                    old.artworkKey != null &&
                    artwork.file(old.artworkKey) != null -> old.artworkKey
                !artUrl.isNullOrBlank() -> artKeysByUrl.getOrPut(artUrl) {
                    runCatching {
                        val resp = cloudHttpClient.get(artUrl, headers = artHeaders)
                        if (resp.statusCode in 200..299 && resp.bodyBytes.isNotEmpty()) {
                            artwork.store(resp.bodyBytes)
                        } else {
                            null
                        }
                    }.getOrNull()
                }
                else -> old?.artworkKey
            }

            val trackId = Track.makeId(root.id, relPath)
            val isFileEmbedded = provider?.metadataMode == CloudMetadataMode.FILE_EMBEDDED ||
                cloudSource == CloudSource.GOOGLE_DRIVE ||
                root.kind == RootKind.CLOUD_GOOGLE_DRIVE
            val incomingOrigin = if (isFileEmbedded) {
                TrackMetadataOrigin.FILENAME_FALLBACK
            } else {
                TrackMetadataOrigin.PROVIDER_LISTING
            }
            val sizeChanged = old != null &&
                meta.remoteFileSize != null &&
                old.remoteFileSize != null &&
                meta.remoteFileSize != old.remoteFileSize
            val rawOldOrigin = old?.effectiveMetadataOrigin()
            val effectiveOldOrigin = when {
                old == null -> null
                sizeChanged && rawOldOrigin != TrackMetadataOrigin.USER_OVERRIDE -> TrackMetadataOrigin.FILENAME_FALLBACK
                else -> rawOldOrigin
            }
            val retainOldEmbedded = old != null &&
                !sizeChanged &&
                effectiveOldOrigin != null &&
                effectiveOldOrigin >= TrackMetadataOrigin.EMBEDDED_TAGS

            val metaArtistIsPlaceholder = isFileEmbedded && isPlaceholderGoogleDriveArtist(meta.artist)
            val fallbackArtist = if (isFileEmbedded) GoogleDriveClient.FALLBACK_ARTIST else root.name
            val resolvedArtist = when {
                retainOldEmbedded && old!!.artist.isNotBlank() && !isPlaceholderGoogleDriveArtist(old.artist) -> old.artist
                !metaArtistIsPlaceholder && meta.artist.isNotBlank() -> meta.artist
                old != null && !sizeChanged && old.artist.isNotBlank() && !isPlaceholderGoogleDriveArtist(old.artist) && old.artist != root.name -> old.artist
                else -> fallbackArtist
            }
            val resolvedAlbumArtist = when {
                retainOldEmbedded && old!!.albumArtist.isNotBlank() && !isPlaceholderGoogleDriveArtist(old.albumArtist) -> old.albumArtist
                !metaArtistIsPlaceholder && meta.artist.isNotBlank() -> meta.artist
                old != null && !sizeChanged && old.albumArtist.isNotBlank() && !isPlaceholderGoogleDriveArtist(old.albumArtist) && old.albumArtist != root.name -> old.albumArtist
                else -> resolvedArtist
            }
            val resolvedAlbum = when {
                retainOldEmbedded && old!!.album.isNotBlank() && old.album != root.name -> old.album
                meta.album.isNotBlank() -> meta.album
                isFileEmbedded && old != null && !sizeChanged && old.album.isNotBlank() && old.album != root.name -> old.album
                else -> root.name
            }
            val resolvedGenre = if (!sizeChanged) {
                old?.genre?.takeIf { it.isNotBlank() }.orEmpty()
            } else {
                ""
            }
            val resolvedDuration = when {
                retainOldEmbedded && old!!.durationSec > 0.0 -> old.durationSec
                meta.durationSec > 0.0 -> meta.durationSec
                !sizeChanged && old != null && old.durationSec > 0.0 -> old.durationSec
                else -> 0.0
            }
            val resolvedTitle = meta.title.ifBlank { meta.remoteTrackId }.let { fallbackTitle ->
                if (retainOldEmbedded && old!!.title.isNotBlank() && !isPlaceholderGoogleDriveArtist(old.title)) {
                    old.title
                } else {
                    fallbackTitle
                }
            }
            val resolvedTrackNumber = when {
                retainOldEmbedded && old!!.trackNumber != null -> old.trackNumber
                meta.trackNumber != null -> meta.trackNumber
                !sizeChanged && old?.trackNumber != null -> old.trackNumber
                else -> index + 1
            }
            val resolvedDiscNumber = if (!sizeChanged) old?.discNumber else null
            val resolvedHasLyrics = if (!sizeChanged) (old?.hasEmbeddedLyrics ?: false) else false
            val resolvedOrigin = when {
                effectiveOldOrigin != null && effectiveOldOrigin >= incomingOrigin -> effectiveOldOrigin
                else -> incomingOrigin
            }
            val resolvedRemoteFileSize = meta.remoteFileSize ?: old?.remoteFileSize

            val baseTrack = Track(
                id = trackId,
                rootId = root.id,
                relativePath = relPath,
                title = resolvedTitle,
                artist = resolvedArtist,
                album = resolvedAlbum,
                albumArtist = resolvedAlbumArtist,
                genre = resolvedGenre,
                trackNumber = resolvedTrackNumber,
                discNumber = resolvedDiscNumber,
                durationSec = resolvedDuration,
                fileSize = 0L,
                modifiedEpochMs = 0L,
                hasEmbeddedLyrics = resolvedHasLyrics,
                dateAddedEpochMs = old?.dateAddedEpochMs ?: nowMs,
                artworkKey = artworkKey,
                cloudSource = cloudSource,
                remoteTrackId = meta.remoteTrackId,
                remoteArtworkUrl = artUrl,
                metadataOrigin = resolvedOrigin,
                remoteFileSize = resolvedRemoteFileSize,
            )

            result.add(synchronized(stateLock) { applyMetadataOverrideLocked(baseTrack) })
        }
        return result
    }

    fun localFileFor(track: Track): File? {
        if (track.isCloud) return null
        val current = _state.value
        if (track.rootId !in current.availableRootIds) return null
        val root = current.roots.firstOrNull { it.id == track.rootId } ?: return null
        if (root.kind.isCloud) return null
        return localScanner.resolveLocalFile(root, track.relativePath)
    }

    fun metadataOverrideFor(trackId: String): TrackMetadataOverride? = synchronized(stateLock) {
        metadataOverrides[trackId]
    }

    private fun isPlaceholderGoogleDriveArtist(value: String?): Boolean {
        val trimmed = value?.trim().orEmpty()
        return trimmed.equals("Google Drive", ignoreCase = true)
    }

    private fun TrackMetadataOverride.isEmpty(): Boolean =
        title == null &&
            artist == null &&
            album == null &&
            albumArtist == null &&
            genre == null &&
            artworkKey == null

    private fun applyMetadataOverrideLocked(track: Track): Track =
        applyMetadataOverrideWithMap(track, metadataOverrides)

    private fun applyMetadataOverrideWithMap(
        track: Track,
        overrides: Map<String, TrackMetadataOverride>,
    ): Track {
        val ov = overrides[track.id] ?: return track
        if (ov.isEmpty()) return track
        val nextArtist = ov.artist ?: track.artist
        val nextAlbumArtist = when {
            ov.albumArtist != null -> ov.albumArtist
            ov.artist != null && track.albumArtist == track.artist -> ov.artist
            ov.artist != null && isPlaceholderGoogleDriveArtist(track.albumArtist) -> ov.artist
            else -> track.albumArtist
        }
        return track.copy(
            title = ov.title ?: track.title,
            artist = nextArtist,
            album = ov.album ?: track.album,
            albumArtist = nextAlbumArtist,
            genre = ov.genre ?: track.genre,
            artworkKey = ov.artworkKey ?: track.artworkKey,
            metadataOrigin = TrackMetadataOrigin.USER_OVERRIDE,
        )
    }

    private data class CloudFileEnrichmentData(
        val title: String?,
        val artist: String?,
        val albumArtist: String?,
        val album: String?,
        val genre: String?,
        val trackNumber: Int?,
        val durationSec: Double,
        val storedArtKey: String?,
    )

    private suspend fun readCloudFileEnrichmentData(
        file: File,
        needArtwork: Boolean,
    ): CloudFileEnrichmentData {
        val embedded = AudioTagWriter.readEmbeddedSummary(file)
        val readerMeta = runCatching { reader.read(file) }.getOrNull()
        val extractedArtBytes = if (needArtwork) {
            readerMeta?.artwork?.takeIf { it.isNotEmpty() }
                ?: runCatching {
                    EmbeddedArtworkExtractor.extract(file, needArtwork = true, needLyrics = false).artwork
                }.getOrNull()
        } else {
            null
        }
        val storedArtKey = extractedArtBytes?.takeIf { it.isNotEmpty() }?.let { bytes ->
            runCatching { artwork.store(bytes) }.getOrNull()
        }
        val title = readerMeta?.title?.trim()?.takeIf { it.isNotEmpty() }
            ?: embedded.title?.trim()?.takeIf { it.isNotEmpty() }
        val artist = readerMeta?.artist?.trim()?.takeIf { it.isNotEmpty() }
            ?: embedded.artist?.trim()?.takeIf { it.isNotEmpty() }
        val albumArtist = readerMeta?.albumArtist?.trim()?.takeIf { it.isNotEmpty() }
            ?: embedded.albumArtist?.trim()?.takeIf { it.isNotEmpty() }
            ?: artist
        val album = readerMeta?.album?.trim()?.takeIf { it.isNotEmpty() }
            ?: embedded.album?.trim()?.takeIf { it.isNotEmpty() }
        val genre = readerMeta?.genre?.trim()?.takeIf { it.isNotEmpty() }
            ?: embedded.genre?.trim()?.takeIf { it.isNotEmpty() }
        val trackNumber = readerMeta?.trackNumber ?: embedded.trackNumber
        val durationSec = readerMeta?.durationSec?.takeIf { it > 0.0 } ?: 0.0
        return CloudFileEnrichmentData(
            title = title,
            artist = artist,
            albumArtist = albumArtist,
            album = album,
            genre = genre,
            trackNumber = trackNumber,
            durationSec = durationSec,
            storedArtKey = storedArtKey,
        )
    }

    private fun needsCloudFileEnrichment(track: Track, root: LibraryRoot?): Boolean {
        if (!track.isCloud) return false
        if (track.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK && isFileEmbeddedTrack(track, root)) {
            return true
        }
        val rootDisplayName = root?.name
        val needArtist = track.artist.isBlank() ||
            isPlaceholderGoogleDriveArtist(track.artist) ||
            track.artist.equals("Unknown Artist", ignoreCase = true) ||
            (rootDisplayName != null && track.artist == rootDisplayName)
        val needAlbumArtist = track.albumArtist.isBlank() ||
            isPlaceholderGoogleDriveArtist(track.albumArtist) ||
            track.albumArtist.equals("Unknown Artist", ignoreCase = true) ||
            (rootDisplayName != null && track.albumArtist == rootDisplayName)
        val needAlbum = track.album.isBlank() ||
            track.album.equals("Unknown Album", ignoreCase = true) ||
            (rootDisplayName != null && track.album == rootDisplayName)
        val needGenre = track.genre.isBlank()
        val needTrackNumber = track.trackNumber == null
        val needDuration = track.durationSec <= 0.0
        val needArtwork = track.artworkKey == null || artwork.file(track.artworkKey) == null
        return needArtist || needAlbumArtist || needAlbum || needGenre || needTrackNumber || needDuration || needArtwork
    }

    private fun applyCloudFileEnrichmentLocked(
        track: Track,
        root: LibraryRoot?,
        data: CloudFileEnrichmentData,
    ): Track? {
        if (!track.isCloud) return null
        val canUpgradeFallback = track.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK
        val rootDisplayName = root?.name
        val needArtist = canUpgradeFallback ||
            track.artist.isBlank() ||
            isPlaceholderGoogleDriveArtist(track.artist) ||
            track.artist.equals("Unknown Artist", ignoreCase = true) ||
            (rootDisplayName != null && track.artist == rootDisplayName)
        val needAlbumArtist = canUpgradeFallback ||
            track.albumArtist.isBlank() ||
            isPlaceholderGoogleDriveArtist(track.albumArtist) ||
            track.albumArtist.equals("Unknown Artist", ignoreCase = true) ||
            (rootDisplayName != null && track.albumArtist == rootDisplayName)
        val needAlbum = canUpgradeFallback ||
            track.album.isBlank() ||
            track.album.equals("Unknown Album", ignoreCase = true) ||
            (rootDisplayName != null && track.album == rootDisplayName)
        val needGenre = canUpgradeFallback || track.genre.isBlank()
        val needTrackNumber = canUpgradeFallback || track.trackNumber == null
        val needDuration = track.durationSec <= 0.0
        val needArtwork = track.artworkKey == null || artwork.file(track.artworkKey) == null

        val ov = metadataOverrides[track.id]
        val nextTitle = if (ov?.title == null && data.title != null) data.title else track.title
        val nextArtist = if (ov?.artist == null && needArtist && data.artist != null) data.artist else track.artist
        val nextAlbumArtist = if (ov?.albumArtist == null && needAlbumArtist && data.albumArtist != null) {
            data.albumArtist
        } else {
            track.albumArtist
        }
        val nextAlbum = if (ov?.album == null && needAlbum && data.album != null) data.album else track.album
        val nextGenre = if (ov?.genre == null && needGenre && data.genre != null) data.genre else track.genre
        val nextTrackNumber = if (needTrackNumber && data.trackNumber != null) data.trackNumber else track.trackNumber
        val nextDuration = if (needDuration && data.durationSec > 0.0) data.durationSec else track.durationSec
        val nextArtworkKey = ov?.artworkKey ?: if (needArtwork && data.storedArtKey != null) data.storedArtKey else track.artworkKey
        val nextOrigin = when {
            ov != null && !ov.isEmpty() -> TrackMetadataOrigin.USER_OVERRIDE
            track.effectiveMetadataOrigin() <= TrackMetadataOrigin.EMBEDDED_TAGS &&
                (data.title != null || data.artist != null || data.album != null || data.durationSec > 0.0 || data.storedArtKey != null) ->
                TrackMetadataOrigin.EMBEDDED_TAGS
            else -> track.effectiveMetadataOrigin()
        }

        val enriched = track.copy(
            title = nextTitle,
            artist = nextArtist,
            albumArtist = nextAlbumArtist,
            album = nextAlbum,
            genre = nextGenre,
            trackNumber = nextTrackNumber,
            durationSec = nextDuration,
            artworkKey = nextArtworkKey,
            metadataOrigin = nextOrigin,
        )
        return if (enriched != track) enriched else null
    }

    fun isFileEmbeddedRoot(root: LibraryRoot?): Boolean {
        if (root == null || !root.kind.isCloud) return false
        val provider = providerRegistry.providerForRoot(root)
        if (provider != null) {
            return provider.metadataMode == CloudMetadataMode.FILE_EMBEDDED
        }
        return root.kind == RootKind.CLOUD_GOOGLE_DRIVE
    }

    fun isFileEmbeddedTrack(track: Track, root: LibraryRoot? = rootFor(track)): Boolean {
        if (!track.isCloud) return false
        val provider = providerRegistry.providerForTrack(track, root)
        if (provider != null) {
            return provider.metadataMode == CloudMetadataMode.FILE_EMBEDDED
        }
        return track.cloudSource == CloudSource.GOOGLE_DRIVE ||
            root?.kind == RootKind.CLOUD_GOOGLE_DRIVE
    }

    fun setCloudMetadataProbeEnabled(enabled: Boolean) {
        cloudMetadataProbePrefs.setEnabled(enabled)
        if (enabled) {
            cloudMetadataProber?.scheduleCandidatesFromStore()
        }
    }

    fun setCloudMetadataProbeWifiOnly(wifiOnly: Boolean) {
        cloudMetadataProbePrefs.setWifiOnly(wifiOnly)
        if (!wifiOnly && cloudMetadataProbePrefs.isEnabled) {
            cloudMetadataProber?.scheduleCandidatesFromStore()
        }
    }

    suspend fun probeCloudTrackImmediately(
        trackId: String,
        ignoreWifiGate: Boolean = true,
    ): Boolean {
        val ok = cloudMetadataProber?.probeTrackNow(trackId, ignoreWifiGate = ignoreWifiGate) ?: false
        if (ok) {
            cloudSyncCoordinator.flushPendingProbes()
        }
        return ok
    }

    private fun lookupTrackAndRootForProber(trackId: String): Pair<Track, LibraryRoot?>? =
        synchronized(stateLock) {
            val cur = _state.value
            val tr = index.byId[trackId] ?: cur.tracks.firstOrNull { it.id == trackId } ?: return@synchronized null
            val rt = cur.roots.firstOrNull { it.id == tr.rootId }
            tr to rt
        }

    private fun listCloudProbeCandidates(): List<CloudMetadataProber.CloudProbeCandidate> =
        synchronized(stateLock) {
            val cur = _state.value
            val rootsById = cur.roots.associateBy { it.id }
            cur.tracks.mapNotNull { track ->
                val root = rootsById[track.rootId]
                if (isFileEmbeddedTrack(track, root) &&
                    track.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK
                ) {
                    CloudMetadataProber.CloudProbeCandidate(
                        trackId = track.id,
                        rootId = track.rootId,
                        folderPath = track.folderPath.takeIf { it.isNotEmpty() },
                    )
                } else {
                    null
                }
            }
        }

    private fun enqueueCloudProbeCandidates(tracks: List<Track>) {
        val prober = cloudMetadataProber ?: return
        if (tracks.isEmpty()) return
        val rootsById = synchronized(stateLock) { _state.value.roots.associateBy { it.id } }
        val candidates = tracks.mapNotNull { track ->
            val root = rootsById[track.rootId]
            if (isFileEmbeddedTrack(track, root) &&
                track.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK
            ) {
                CloudMetadataProber.CloudProbeCandidate(
                    trackId = track.id,
                    rootId = track.rootId,
                    folderPath = track.folderPath.takeIf { it.isNotEmpty() },
                )
            } else {
                null
            }
        }
        if (candidates.isNotEmpty()) {
            prober.enqueueCandidates(candidates)
        }
    }

    private fun applySingleProbeLocked(
        existing: Track,
        root: LibraryRoot?,
        update: PendingProbeUpdate,
    ): Track {
        val meta = update.result.metadata
        val storedArtKey = update.storedArtKey
        val ov = metadataOverrides[existing.id]
        val canUpgradeFallback = existing.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK
        val parsedTitle = meta.title?.trim()?.takeIf { it.isNotEmpty() }
        val parsedArtist = meta.artist?.trim()?.takeIf { it.isNotEmpty() }
        val parsedAlbumArtist = meta.albumArtist?.trim()?.takeIf { it.isNotEmpty() } ?: parsedArtist
        val parsedAlbum = meta.album?.trim()?.takeIf { it.isNotEmpty() }
        val parsedGenre = meta.genre?.trim()?.takeIf { it.isNotEmpty() }
        val parsedDuration = meta.durationSec.takeIf { it > 0.0 }
        val needArt = existing.artworkKey == null || artwork.file(existing.artworkKey) == null

        val rootName = root?.name
        val nextTitle = if (ov?.title == null && parsedTitle != null) parsedTitle else existing.title
        val nextArtist = if (ov?.artist == null && parsedArtist != null &&
            (canUpgradeFallback || existing.artist.isBlank() || isPlaceholderGoogleDriveArtist(existing.artist) ||
                existing.artist.equals("Unknown Artist", ignoreCase = true) || existing.artist == rootName)
        ) {
            parsedArtist
        } else {
            existing.artist
        }
        val nextAlbumArtist = if (ov?.albumArtist == null && parsedAlbumArtist != null &&
            (canUpgradeFallback || existing.albumArtist.isBlank() || isPlaceholderGoogleDriveArtist(existing.albumArtist) ||
                existing.albumArtist.equals("Unknown Artist", ignoreCase = true) || existing.albumArtist == rootName)
        ) {
            parsedAlbumArtist
        } else {
            existing.albumArtist
        }
        val nextAlbum = if (ov?.album == null && parsedAlbum != null &&
            (canUpgradeFallback || existing.album.isBlank() ||
                existing.album.equals("Unknown Album", ignoreCase = true) || existing.album == rootName)
        ) {
            parsedAlbum
        } else {
            existing.album
        }
        val nextGenre = if (ov?.genre == null && parsedGenre != null && (canUpgradeFallback || existing.genre.isBlank())) {
            parsedGenre
        } else {
            existing.genre
        }
        val nextTrackNum = if ((canUpgradeFallback || existing.trackNumber == null) && meta.trackNumber != null) {
            meta.trackNumber
        } else {
            existing.trackNumber
        }
        val nextDiscNum = if ((canUpgradeFallback || existing.discNumber == null) && meta.discNumber != null) {
            meta.discNumber
        } else {
            existing.discNumber
        }
        val nextDuration = if (parsedDuration != null && (canUpgradeFallback || existing.durationSec <= 0.0)) {
            parsedDuration
        } else {
            existing.durationSec
        }
        val nextArtKey = ov?.artworkKey ?: if (needArt && storedArtKey != null) storedArtKey else existing.artworkKey
        val nextOrigin = when {
            ov != null && !ov.isEmpty() -> TrackMetadataOrigin.USER_OVERRIDE
            else -> TrackMetadataOrigin.EMBEDDED_TAGS
        }
        return applyMetadataOverrideLocked(
            existing.copy(
                title = nextTitle,
                artist = nextArtist,
                albumArtist = nextAlbumArtist,
                album = nextAlbum,
                genre = nextGenre,
                trackNumber = nextTrackNum,
                discNumber = nextDiscNum,
                durationSec = nextDuration,
                hasEmbeddedLyrics = existing.hasEmbeddedLyrics || meta.lyrics != null,
                artworkKey = nextArtKey,
                metadataOrigin = nextOrigin,
                remoteFileSize = update.result.discoveredSize ?: existing.remoteFileSize,
            )
        )
    }

    suspend fun enrichCloudTrackFromFile(trackId: String, file: File): Track? =
        withContext(Dispatchers.IO) {
            if (!file.exists() || !file.isFile) return@withContext null
            val snapshot = synchronized(stateLock) {
                val existing = index.byId[trackId] ?: _state.value.tracks.firstOrNull { it.id == trackId } ?: return@synchronized null
                val root = _state.value.roots.firstOrNull { it.id == existing.rootId }
                if (!needsCloudFileEnrichment(existing, root)) return@synchronized null
                existing to root
            } ?: return@withContext null
            val needArt = snapshot.first.artworkKey == null || artwork.file(snapshot.first.artworkKey) == null
            val data = readCloudFileEnrichmentData(file, needArtwork = needArt)
            var updated: Track? = null
            synchronized(stateLock) {
                val current = _state.value
                val existing = index.byId[trackId] ?: current.tracks.firstOrNull { it.id == trackId } ?: return@synchronized
                val root = current.roots.firstOrNull { it.id == existing.rootId }
                val enriched = applyCloudFileEnrichmentLocked(existing, root, data) ?: return@synchronized
                val finalTrack = applyMetadataOverrideLocked(enriched)
                if (finalTrack == existing) return@synchronized
                val nextTracks = current.tracks.map { if (it.id == trackId) finalTrack else it }
                val idx = buildAndInstallIndexLocked(nextTracks)
                _state.value = current.copy(
                    tracks = nextTracks,
                    albums = idx.albums,
                    artists = idx.artists,
                )
                updated = finalTrack
            }
            updated?.let { tr ->
                scheduleLibrarySave()
                onTrackUpdated?.invoke(tr)
            }
            updated
        }

    fun updateTrackMetadata(
        trackId: String,
        title: String? = null,
        artist: String? = null,
        album: String? = null,
        genre: String? = null,
        artworkKey: String? = null,
    ): Track? {
        val updatedTrack: Track = synchronized(stateLock) {
            val current = _state.value
            val existing = index.byId[trackId] ?: current.tracks.firstOrNull { it.id == trackId } ?: return null
            val cleanArtist = artist?.trim()?.takeIf { it.isNotEmpty() }
            val prevOverride = metadataOverrides[trackId]
            val nextOverride = TrackMetadataOverride(
                title = title?.trim()?.takeIf { it.isNotEmpty() } ?: prevOverride?.title,
                artist = cleanArtist ?: prevOverride?.artist,
                album = album?.trim()?.takeIf { it.isNotEmpty() } ?: prevOverride?.album,
                albumArtist = cleanArtist ?: prevOverride?.albumArtist,
                genre = genre?.trim() ?: prevOverride?.genre,
                artworkKey = artworkKey ?: prevOverride?.artworkKey,
            )
            metadataOverrides[trackId] = nextOverride
            val nextTrack = applyMetadataOverrideLocked(existing)
            val nextTracks = current.tracks.map { if (it.id == trackId) nextTrack else it }
            val idx = buildAndInstallIndexLocked(nextTracks)
            _state.value = current.copy(
                tracks = nextTracks,
                albums = idx.albums,
                artists = idx.artists,
            )
            nextTrack
        }
        scheduleLibrarySave()
        onTrackUpdated?.invoke(updatedTrack)
        return updatedTrack
    }

    suspend fun batchUpdateTrackMetadata(
        trackIds: Collection<String>,
        artist: String?,
        album: String?,
    ): Int {
        ensureLoaded()
        val cleanArtist = artist?.trim()?.takeIf { it.isNotEmpty() }
        val cleanAlbum = album?.trim()?.takeIf { it.isNotEmpty() }
        if (cleanArtist == null && cleanAlbum == null) return 0
        val targetIds = trackIds.toSet()
        if (targetIds.isEmpty()) return 0

        val updatedTracks = ArrayList<Track>()
        synchronized(stateLock) {
            val current = _state.value
            val matching = current.tracks.filter { it.id in targetIds }
            if (matching.isEmpty()) return 0

            val updatedById = HashMap<String, Track>(matching.size)
            for (existing in matching) {
                val prevOverride = metadataOverrides[existing.id]
                val nextOverride = TrackMetadataOverride(
                    title = prevOverride?.title,
                    artist = cleanArtist ?: prevOverride?.artist,
                    album = cleanAlbum ?: prevOverride?.album,
                    albumArtist = cleanArtist ?: prevOverride?.albumArtist,
                    genre = prevOverride?.genre,
                    artworkKey = prevOverride?.artworkKey,
                )
                metadataOverrides[existing.id] = nextOverride
                val updatedTrack = applyMetadataOverrideLocked(existing)
                updatedById[existing.id] = updatedTrack
                updatedTracks.add(updatedTrack)
            }
            val nextTracks = current.tracks.map { updatedById[it.id] ?: it }
            val idx = buildAndInstallIndexLocked(nextTracks)
            _state.value = current.copy(
                tracks = nextTracks,
                albums = idx.albums,
                artists = idx.artists,
            )
        }

        scheduleLibrarySave()
        for (updatedTrack in updatedTracks) {
            onTrackUpdated?.invoke(updatedTrack)
        }

        val tagPayload = AudioTagPayload(
            artist = cleanArtist.orEmpty(),
            album = cleanAlbum.orEmpty(),
            albumArtist = cleanArtist.orEmpty(),
        )
        withContext(Dispatchers.IO) {
            for (track in updatedTracks) {
                if (track.isCloud) continue
                val ext = track.fileName.substringAfterLast('.', "").lowercase()
                if (!AudioTagWriter.isEmbeddableExtension(ext)) continue
                val localFile = localFileFor(track)
                if (localFile != null && localFile.exists() && localFile.canWrite()) {
                    runCatching {
                        AudioTagWriter.write(
                            file = localFile,
                            payload = tagPayload,
                            formatExtension = ext,
                        )
                    }
                    continue
                }
                val ctx = context ?: continue
                val uriStr = synchronized(stateLock) { trackUris[track.id] } ?: continue
                val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: continue
                writeSafTagSafely(ctx, uri, ext, tagPayload)
            }
        }

        return updatedTracks.size
    }

    private suspend fun writeSafTagSafely(
        ctx: Context,
        uri: Uri,
        ext: String,
        tagPayload: AudioTagPayload,
    ) {
        runCatching {
            val cacheDir = (ctx.cacheDir ?: ctx.filesDir).apply { mkdirs() }
            val backupFile = File.createTempFile("musico_batch_tag_bak_", ".$ext", cacheDir)
            val tempFile = File.createTempFile("musico_batch_tag_", ".$ext", cacheDir)
            try {
                ctx.contentResolver.openInputStream(uri)?.use { input ->
                    backupFile.outputStream().use { out ->
                        input.copyTo(out)
                    }
                } ?: return@runCatching
                if (!backupFile.exists() || backupFile.length() <= 0L) {
                    return@runCatching
                }
                backupFile.copyTo(tempFile, overwrite = true)
                if (!AudioTagWriter.write(tempFile, tagPayload, formatExtension = ext)) {
                    return@runCatching
                }
                if (!tempFile.exists() || tempFile.length() <= 0L) {
                    return@runCatching
                }

                withContext(NonCancellable) {
                    fun writeBufferedToRw(sourceFile: File, onByteWritten: () -> Unit): Boolean {
                        val pfd = ctx.contentResolver.openFileDescriptor(uri, "rw") ?: return false
                        pfd.use { descriptor ->
                            val total = sourceFile.length()
                            val buf = ByteArray(64 * 1024)
                            FileInputStream(sourceFile).use { fis ->
                                FileOutputStream(descriptor.fileDescriptor).use { fos ->
                                    fos.channel.position(0L)
                                    var written = 0L
                                    while (true) {
                                        val read = fis.read(buf)
                                        if (read <= 0) break
                                        onByteWritten()
                                        fos.write(buf, 0, read)
                                        written += read.toLong()
                                    }
                                    if (written != total) {
                                        throw IOException("Incomplete SAF rw write ($written/$total)")
                                    }
                                    fos.flush()
                                    fos.channel.truncate(written)
                                    descriptor.fileDescriptor.sync()
                                }
                            }
                        }
                        return true
                    }

                    fun writeViaStreamFallback(sourceFile: File) {
                        val outStream = runCatching {
                            ctx.contentResolver.openOutputStream(uri, "wt")
                        }.getOrNull() ?: ctx.contentResolver.openOutputStream(uri, "w")
                        outStream?.use { out ->
                            sourceFile.inputStream().use { input ->
                                input.copyTo(out)
                            }
                            out.flush()
                        }
                    }

                    var wroteAnyRwByte = false
                    val rwResult = runCatching {
                        writeBufferedToRw(tempFile) { wroteAnyRwByte = true }
                    }
                    val wroteViaRw = rwResult.getOrDefault(false)

                    if (!wroteViaRw) {
                        if (wroteAnyRwByte) {
                            // Mid-write failure after touching target bytes: roll back original backup immediately.
                            val rolledBackViaRw = runCatching {
                                writeBufferedToRw(backupFile) {}
                            }.getOrDefault(false)
                            if (!rolledBackViaRw) {
                                runCatching { writeViaStreamFallback(backupFile) }
                            }
                        } else {
                            // Opening "rw" failed before writing any bytes; fall back to "wt" with backup rollback.
                            try {
                                writeViaStreamFallback(tempFile)
                            } catch (writeErr: Throwable) {
                                runCatching { writeViaStreamFallback(backupFile) }
                                throw writeErr
                            }
                        }
                    }
                }
            } finally {
                runCatching { tempFile.delete() }
                runCatching { backupFile.delete() }
            }
        }
    }

    suspend fun applyFallbackMetadataForSavedFile(
        savedFileName: String,
        sourceTrack: Track,
        targetDir: File? = null,
        targetUri: Uri? = null,
    ) {
        val targetCanonical = targetDir?.let { dir ->
            runCatching { File(dir, savedFileName).canonicalPath }.getOrNull()
        }
        val candidate = _state.value.tracks
            .filter { !it.isCloud && it.fileName.equals(savedFileName, ignoreCase = true) }
            .firstOrNull { local ->
                when {
                    targetCanonical != null ->
                        runCatching { localFileFor(local)?.canonicalPath }.getOrNull() == targetCanonical
                    targetUri != null -> {
                        val root = rootFor(local)
                        val rootUri = root?.treeUri?.let { runCatching { Uri.parse(it) }.getOrNull() }
                        rootUri != null && (canonicalUriKey(rootUri) == canonicalUriKey(targetUri) || isUriInsideIndexedRoot(targetUri))
                    }
                    else -> true
                }
            } ?: return

        val sourceCloudRootName = sourceTrack.takeIf { it.isCloud }?.let { rootFor(it)?.name }
        val sourceFileEmbedded = isFileEmbeddedTrack(sourceTrack, sourceTrack.takeIf { it.isCloud }?.let { rootFor(it) })
        val cleanSourceArtist = sourceTrack.artist.trim().takeUnless {
            it.isEmpty() ||
                it == "Unknown Artist" ||
                isPlaceholderGoogleDriveArtist(it) ||
                (sourceFileEmbedded && sourceCloudRootName != null && it == sourceCloudRootName)
        }
        val cleanSourceAlbum = sourceTrack.album.trim().takeUnless {
            it.isEmpty() ||
                it == "Unknown Album" ||
                (sourceFileEmbedded && sourceCloudRootName != null && it == sourceCloudRootName)
        }

        val needTitle = sourceTrack.title.isNotBlank() &&
            candidate.title.equals(candidate.fileName.substringBeforeLast('.', candidate.fileName), ignoreCase = true)
        val needArtist = candidate.artist == "Unknown Artist" && cleanSourceArtist != null
        val needAlbum = candidate.album == "Unknown Album" && cleanSourceAlbum != null
        val needGenre = candidate.genre.isBlank() && sourceTrack.genre.isNotBlank()
        val artUrl = sourceTrack.remoteArtworkUrl
            ?.takeIf { CloudThumbnailCache.isAllowedUrl(it) }
        val resolvedArtKey = if (candidate.artworkKey == null) {
            sourceTrack.artworkKey ?: artUrl?.let { url ->
                withContext(Dispatchers.IO) {
                    runCatching {
                        val providerHeaders = providerRegistry.providerForTrack(sourceTrack, null)
                            ?.artworkHeaders()
                            .orEmpty()
                        val resolved = CloudThumbnailCache.fetchImageBytesWithClient(
                            client = cloudHttpClient,
                            url = url,
                            headers = providerHeaders,
                        )
                        resolved?.bytes?.let { artwork.store(it) }
                    }.getOrNull()
                }
            }
        } else {
            null
        }

        if (needTitle || needArtist || needAlbum || needGenre || resolvedArtKey != null) {
            updateTrackMetadata(
                trackId = candidate.id,
                title = if (needTitle) sourceTrack.title else null,
                artist = if (needArtist) cleanSourceArtist else null,
                album = if (needAlbum) cleanSourceAlbum else null,
                genre = if (needGenre) sourceTrack.genre else null,
                artworkKey = resolvedArtKey,
            )
        }
    }

    private fun forget(ids: Set<String>) {
        if (ids.isEmpty()) return
        var ordersChanged = false
        synchronized(stateLock) {
            val current = _state.value
            val nextPlaylists = current.playlists.map { pl ->
                pl.copy(trackIds = pl.trackIds.filter { it !in ids })
            }
            val nextFavourites = current.favourites - ids
            for (key in folderTrackOrders.keys.toList()) {
                val oldOrder = folderTrackOrders[key] ?: continue
                val pruned = oldOrder.filter { it !in ids }
                if (pruned.size != oldOrder.size) {
                    folderTrackOrders[key] = pruned
                    ordersChanged = true
                }
            }
            _state.value = current.copy(
                playlists = nextPlaylists,
                favourites = nextFavourites,
                folderTrackOrders = if (ordersChanged) folderTrackOrders.toMap() else current.folderTrackOrders,
            )
        }
        schedulePlaylistsSave()
        if (ordersChanged) {
            scheduleLibrarySave()
        }
        onTracksRemoved?.invoke(ids)
    }

    fun registerEphemeralTrack(track: Track) {
        registerEphemeralTracks(listOf(track))
    }

    fun registerEphemeralTracks(tracks: List<Track>) {
        if (tracks.isEmpty()) return
        synchronized(stateLock) {
            for (t in tracks) {
                val normalized = t.copy(isEphemeral = true)
                ephemeralTracks[normalized.id] = normalized
            }
        }
        if (referencedQueueTrackIdsProvider == null) {
            scheduleLibrarySave()
        }
    }

    fun pruneEphemeralTracks(referencedIds: Set<String>) {
        if (!initialLoadCompleted) return
        var changed = false
        synchronized(stateLock) {
            val iter = ephemeralTracks.entries.iterator()
            while (iter.hasNext()) {
                val entry = iter.next()
                if (entry.key !in referencedIds) {
                    iter.remove()
                    changed = true
                }
            }
            val nextPersisted = ephemeralTracks.keys.filterTo(HashSet()) { it in referencedIds }
            if (nextPersisted != persistedEphemeralIds) {
                changed = true
            }
        }
        if (changed) {
            scheduleLibrarySave()
        }
    }

    fun ephemeralTrackIds(): Set<String> = synchronized(stateLock) { ephemeralTracks.keys.toSet() }

    fun track(id: String): Track? = index.byId[id] ?: synchronized(stateLock) { ephemeralTracks[id] }

    fun tracks(ids: List<String>): List<Track> = ids.mapNotNull { track(it) }

    fun rootFor(track: Track): LibraryRoot? =
        if (track.isEphemeral || Track.isEphemeralId(track.id)) null
        else _state.value.roots.firstOrNull { it.id == track.rootId }

    fun appFolderDirectory(): File = appFolderDir

    fun uriFor(track: Track): Uri? {
        if (track.isCloud) return null
        val current = _state.value
        if (track.rootId !in current.availableRootIds) return null
        val root = current.roots.firstOrNull { it.id == track.rootId } ?: return null
        if (root.kind.isCloud) return null
        if (root.kind == RootKind.APP_FOLDER) {
            return Uri.fromFile(FolderScanner.fileFor(appFolderDir, track.relativePath))
        }
        val treeUriStr = root.treeUri ?: return null
        val treeUri = runCatching { Uri.parse(treeUriStr) }.getOrNull() ?: return null
        if (treeUri.scheme == "file" && treeUri.path != null) {
            return Uri.fromFile(FolderScanner.fileFor(File(treeUri.path!!), track.relativePath))
        }
        val cached = synchronized(stateLock) { trackUris[track.id] } ?: return null
        return runCatching { Uri.parse(cached) }.getOrNull()
    }

    fun isAvailable(root: LibraryRoot): Boolean = root.id in _state.value.availableRootIds

    fun isAvailable(track: Track): Boolean {
        if (track.isEphemeral || Track.isEphemeralId(track.id)) {
            val pid = CloudProviderIds.fromLegacySlug(track.cloudSource)
                ?: Track.extensionIdFromEphemeralId(track.id)?.let { CloudProviderIds.extensionProviderId(it) }
                ?: return false
            return providerRegistry.availabilityFor(pid) == CloudProviderAvailability.AVAILABLE
        }
        return track.rootId in _state.value.availableRootIds
    }

    /** Returns true if [dir] matches or resides inside an already-indexed local root. */
    fun isDirectoryInsideIndexedRoot(dir: File): Boolean {
        val candidate = runCatching { dir.canonicalPath }.getOrNull() ?: return false
        return isPathInsideIndexedRoot(candidate)
    }

    private fun isPathInsideIndexedRoot(candidateCanonicalPath: String): Boolean =
        _state.value.roots.any { root ->
            val rootPath = fileCanonicalForRoot(root) ?: return@any false
            candidateCanonicalPath == rootPath || candidateCanonicalPath.startsWith("$rootPath${File.separator}")
        }

    fun isUriInsideIndexedRoot(uri: Uri): Boolean {
        if (uri.scheme == "file") {
            val candidate = uri.path?.let { runCatching { File(it).canonicalPath }.getOrNull() }
                ?: return false
            return isPathInsideIndexedRoot(candidate)
        }
        val candidateKey = canonicalUriKey(uri)
        val candidateDocId = runCatching { DocumentsContract.getTreeDocumentId(uri) }.getOrNull()
        return _state.value.roots.any { root ->
            if (root.kind != RootKind.PICKED) return@any false
            val rStr = root.treeUri ?: return@any false
            val rUri = runCatching { Uri.parse(rStr) }.getOrNull() ?: return@any false
            if (canonicalUriKey(rUri) == candidateKey) return@any true
            if (candidateDocId != null && rUri.scheme == "content" && rUri.authority == uri.authority) {
                val rootDocId = runCatching { DocumentsContract.getTreeDocumentId(rUri) }.getOrNull()
                if (rootDocId != null && (candidateDocId == rootDocId || candidateDocId.startsWith("$rootDocId/"))) {
                    return@any true
                }
            }
            false
        }
    }

    suspend fun embeddedLyrics(track: Track): String? = lyricsRepository.embeddedLyrics(track)

    suspend fun readSiblingLyrics(track: Track): ByteArray? = lyricsRepository.readSiblingLyrics(track)

    suspend fun readFolderMatchedLyrics(track: Track): ByteArray? = lyricsRepository.readFolderMatchedLyrics(track)

    fun canWriteSidecarLyrics(track: Track): Boolean = lyricsRepository.canWriteSidecarLyrics(track)

    suspend fun writeSidecarLyrics(track: Track, text: String): Result<Unit> =
        lyricsRepository.writeSidecarLyrics(track, text)

    fun albumsByArtist(artist: String): List<Album> = index.albumsForArtist(artist)

    fun tracksByArtist(artist: String): List<Track> = index.tracksForArtist(artist)

    private fun migrateCloudFolderKeysMap(
        roots: List<LibraryRoot>,
        sortMap: MutableMap<String, TrackSortOrder>,
        trackOrderMap: MutableMap<String, List<String>>,
    ) {
        val cloudRoots = roots.filter { it.kind.isCloud }
        if (cloudRoots.isEmpty()) return
        val knownSubfolders = setOf(
            "cloud_google_drive",
            "gdrive",
            "google_drive",
        )
        for (root in cloudRoots) {
            val rootKey = "${root.id}\u001F"
            val matchingOrderKeys = trackOrderMap.keys.filter { key ->
                if (!key.startsWith(rootKey)) return@filter false
                val sub = key.substring(rootKey.length).lowercase()
                sub in knownSubfolders || (sub.startsWith("cloud_") && !sub.contains('/'))
            }
            for (legacyKey in matchingOrderKeys) {
                trackOrderMap.remove(legacyKey)?.let { legacyOrder ->
                    if (!trackOrderMap.containsKey(rootKey)) {
                        trackOrderMap[rootKey] = legacyOrder
                    }
                }
            }
            val matchingSortKeys = sortMap.keys.filter { key ->
                if (!key.startsWith(rootKey)) return@filter false
                val sub = key.substring(rootKey.length).lowercase()
                sub in knownSubfolders || (sub.startsWith("cloud_") && !sub.contains('/'))
            }
            for (legacyKey in matchingSortKeys) {
                sortMap.remove(legacyKey)?.let { legacySort ->
                    if (!sortMap.containsKey(rootKey)) {
                        sortMap[rootKey] = legacySort
                    }
                }
            }
        }
    }

    private fun isFlatCloudRoot(root: LibraryRoot?, idx: LibraryIndex = index): Boolean {
        if (root == null || !root.kind.isCloud) return false
        val provider = providerRegistry.providerForRoot(root)
        if (provider != null) {
            if (provider.usesFlatCloudListing) return true
            if (root.kind == RootKind.CLOUD_GOOGLE_DRIVE) {
                if (cloudSyncCoordinator.hasKnownSubfolders(root.id)) return false
                val driveTracks = idx.tracksForRoot(root.id)
                if (driveTracks.isEmpty()) return false
                return driveTracks.all { it.relativePath.startsWith("gdrive/", ignoreCase = true) }
            }
            return false
        }
        if (root.kind == RootKind.CLOUD_GOOGLE_DRIVE) {
            if (cloudSyncCoordinator.hasKnownSubfolders(root.id)) return false
            val driveTracks = idx.tracksForRoot(root.id)
            if (driveTracks.isEmpty()) return false
            return driveTracks.all { it.relativePath.startsWith("gdrive/", ignoreCase = true) }
        }
        if (root.kind == RootKind.CLOUD_EXTENSION) {
            if (cloudSyncCoordinator.hasKnownSubfolders(root.id)) return false
            val extTracks = idx.tracksForRoot(root.id)
            if (extTracks.isEmpty()) return false
            val slug = root.resolvedProviderId.orEmpty()
            return extTracks.all { t ->
                val prefix = "$slug/"
                t.relativePath.startsWith(prefix) && !t.relativePath.substring(prefix.length).contains('/')
            }
        }
        return true
    }

    private fun canonicalFolderPath(
        rootId: String,
        path: String,
        current: LibraryUiState = _state.value,
        idx: LibraryIndex = index,
    ): String {
        val norm = LibraryRoot.normalizeFolderPath(path)
        val root = current.roots.firstOrNull { it.id == rootId }
        if (isFlatCloudRoot(root, idx)) {
            if (norm.isEmpty() ||
                norm.equals(root!!.kind.name, ignoreCase = true) ||
                (norm.startsWith("cloud_", ignoreCase = true) && !norm.contains('/')) ||
                norm.equals("gdrive", ignoreCase = true) ||
                norm.equals("google_drive", ignoreCase = true)
            ) {
                return ""
            }
        }
        return norm
    }

    fun folderKey(rootId: String, path: String): String =
        "$rootId\u001F${canonicalFolderPath(rootId, path)}"

    fun folderSortOrder(rootId: String, path: String): TrackSortOrder {
        val current = _state.value
        val key = "$rootId\u001F${canonicalFolderPath(rootId, path, current)}"
        return current.folderSortOrders[key]
            ?: if (current.folderTrackOrders.containsKey(key)) TrackSortOrder.CUSTOM else TrackSortOrder.NAME_ASC
    }

    fun setFolderSortOrder(rootId: String, path: String, sortOrder: TrackSortOrder) {
        synchronized(stateLock) {
            val current = _state.value
            val key = "$rootId\u001F${canonicalFolderPath(rootId, path, current)}"
            folderSortOrders[key] = sortOrder
            _state.value = current.copy(folderSortOrders = folderSortOrders.toMap())
        }
        scheduleLibrarySave()
    }

    fun setFolderTrackOrder(rootId: String, path: String, orderedTrackIds: List<String>) {
        synchronized(stateLock) {
            val current = _state.value
            val key = "$rootId\u001F${canonicalFolderPath(rootId, path, current)}"
            folderTrackOrders[key] = orderedTrackIds
            folderSortOrders[key] = TrackSortOrder.CUSTOM
            _state.value = current.copy(
                folderSortOrders = folderSortOrders.toMap(),
                folderTrackOrders = folderTrackOrders.toMap(),
            )
        }
        scheduleLibrarySave()
    }

    fun moveFolderTrack(
        rootId: String,
        path: String,
        fromIndex: Int,
        toIndex: Int,
        currentOrderedIds: List<String>? = null,
    ) {
        val baseIds = currentOrderedIds ?: folderContents(rootId, path).second.map { it.id }
        if (fromIndex !in baseIds.indices || toIndex !in baseIds.indices || fromIndex == toIndex) return
        val updated = baseIds.toMutableList()
        val item = updated.removeAt(fromIndex)
        updated.add(toIndex, item)
        setFolderTrackOrder(rootId, path, updated)
    }

    private fun defaultDirectTrackOrder(tracks: List<Track>): List<Track> {
        if (tracks.isEmpty()) return tracks
        return if (tracks.all { it.isCloud }) {
            tracks.sortedWith(
                compareBy<Track> { it.trackNumber ?: Int.MAX_VALUE }
                    .thenBy(String.CASE_INSENSITIVE_ORDER) { it.title }
            )
        } else {
            tracks.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.fileName })
        }
    }

    private fun orderDirectTracks(
        rootId: String,
        normPath: String,
        direct: List<Track>,
        playCounts: (String) -> Int,
        current: LibraryUiState,
    ): List<Track> {
        val key = "$rootId\u001F$normPath"
        val explicitSort = current.folderSortOrders[key]
        val customIds = current.folderTrackOrders[key]
        return when {
            explicitSort == TrackSortOrder.CUSTOM || (explicitSort == null && customIds != null) -> {
                if (customIds.isNullOrEmpty()) {
                    defaultDirectTrackOrder(direct)
                } else {
                    val rank = HashMap<String, Int>(customIds.size)
                    customIds.forEachIndexed { idx, id -> rank.putIfAbsent(id, idx) }
                    val inCustom = direct.filter { it.id in rank }.sortedBy { rank[it.id] }
                    val remaining = defaultDirectTrackOrder(direct.filter { it.id !in rank })
                    inCustom + remaining
                }
            }
            explicitSort != null -> sortTracks(direct, explicitSort, playCounts)
            else -> defaultDirectTrackOrder(direct)
        }
    }

    /**
     * Direct children of a folder: sorted subfolder names, then ordered direct tracks.
     * Uses [LibraryIndex] for O(direct children) lookup.
     */
    fun folderContents(
        rootId: String,
        path: String,
        playCounts: (String) -> Int = { 0 },
    ): Pair<List<String>, List<Track>> {
        val current = _state.value
        val idx = index
        val root = current.roots.firstOrNull { it.id == rootId }
        val normPath = canonicalFolderPath(rootId, path, current, idx)
        if (isFlatCloudRoot(root, idx)) {
            if (normPath.isNotEmpty()) {
                return emptyList<String>() to emptyList()
            }
            val direct = idx.tracksForRoot(rootId)
            return emptyList<String>() to orderDirectTracks(rootId, "", direct, playCounts, current)
        }

        val indexedFolders = idx.childFolders(rootId, normPath)
        val direct = idx.directTracks(rootId, normPath)

        val folders = if (root != null && root.kind.isCloud && !isFlatCloudRoot(root, idx)) {
            val known = cloudSyncCoordinator.knownSubfoldersFor(rootId)
            if (known.isEmpty()) {
                indexedFolders
            } else {
                val prefix = if (normPath.isEmpty()) "" else "$normPath/"
                val merged = LinkedHashSet<String>(indexedFolders)
                for (knownPath in known) {
                    if (root.isExcluded(knownPath)) continue
                    if (!knownPath.startsWith(prefix)) continue
                    val rest = knownPath.substring(prefix.length)
                    if (rest.isNotEmpty()) {
                        merged.add(rest.substringBefore('/'))
                    }
                }
                if (merged.size == indexedFolders.size) {
                    indexedFolders
                } else {
                    merged.sortedWith(String.CASE_INSENSITIVE_ORDER)
                }
            }
        } else {
            indexedFolders
        }

        return folders to orderDirectTracks(rootId, normPath, direct, playCounts, current)
    }

    private fun hasDescendantOrder(rootId: String, normPath: String, current: LibraryUiState): Boolean {
        val exactKey = "$rootId\u001F$normPath"
        val prefixKey = if (normPath.isEmpty()) "$rootId\u001F" else "$rootId\u001F$normPath/"
        return current.folderSortOrders.keys.any { it.startsWith(prefixKey) && it != exactKey } ||
            current.folderTrackOrders.keys.any { it.startsWith(prefixKey) && it != exactKey }
    }

    /** Every song in a folder and its subfolders, respecting persisted sort/custom order when set. */
    fun tracksUnder(
        rootId: String,
        path: String,
        playCounts: (String) -> Int = { 0 },
    ): List<Track> {
        val current = _state.value
        val idx = index
        val root = current.roots.firstOrNull { it.id == rootId }
        val normPath = canonicalFolderPath(rootId, path, current, idx)
        if (isFlatCloudRoot(root, idx)) {
            if (normPath.isNotEmpty()) return emptyList()
            return folderContents(rootId, "", playCounts).second
        }

        val key = "$rootId\u001F$normPath"
        val explicitSort = current.folderSortOrders[key]
        val hasCustom = explicitSort == TrackSortOrder.CUSTOM ||
            (explicitSort == null && current.folderTrackOrders.containsKey(key))

        if (hasCustom || (explicitSort == null && hasDescendantOrder(rootId, normPath, current))) {
            val (subfolders, direct) = folderContents(rootId, normPath, playCounts)
            val subTracks = subfolders.flatMap { sub ->
                val subPath = if (normPath.isEmpty()) sub else "$normPath/$sub"
                tracksUnder(rootId, subPath, playCounts)
            }
            return direct + subTracks
        }

        val matching = idx.subtreeTracks(rootId, normPath)
        if (explicitSort != null) {
            return sortTracks(matching, explicitSort, playCounts)
        }
        return matching.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.relativePath })
    }

    fun search(query: String, field: SearchField = SearchField.KEYWORD): List<Track> =
        index.search(query, field)

    fun isFavourite(id: String): Boolean = playlistRepository.isFavourite(id)

    fun toggleFavourite(id: String) = playlistRepository.toggleFavourite(id)

    fun createPlaylist(name: String): String = playlistRepository.createPlaylist(name)

    fun renamePlaylist(id: String, name: String) = playlistRepository.renamePlaylist(id, name)

    fun deletePlaylist(id: String) = playlistRepository.deletePlaylist(id)

    fun addToPlaylist(trackIds: List<String>, playlistId: String) =
        playlistRepository.addToPlaylist(trackIds, playlistId)

    fun removeFromPlaylist(playlistId: String, index: Int) =
        playlistRepository.removeFromPlaylist(playlistId, index)

    fun restoreToPlaylist(playlistId: String, trackId: String, index: Int) =
        playlistRepository.restoreToPlaylist(playlistId, trackId, index)

    fun setFavouritesSortOrder(sortOrder: TrackSortOrder) =
        playlistRepository.setFavouritesSortOrder(sortOrder)

    fun setPlaylistSortOrder(
        playlistId: String,
        sortOrder: TrackSortOrder,
        playCounts: (String) -> Int = { 0 },
    ) = playlistRepository.setPlaylistSortOrder(playlistId, sortOrder, playCounts)

    fun reorderPlaylistTracks(playlistId: String, orderedTrackIds: List<String>) =
        playlistRepository.reorderPlaylistTracks(playlistId, orderedTrackIds)

    fun movePlaylistTrack(playlistId: String, fromIndex: Int, toIndex: Int) =
        playlistRepository.movePlaylistTrack(playlistId, fromIndex, toIndex)

    companion object {
        private const val READER_VERSION = 5
        const val APP_FOLDER_NAME = "Musico Folder"

        private fun makeAppFolderVisible(folder: File) {
            runCatching {
                if (!folder.exists()) folder.mkdirs()
                val entries = folder.list() ?: return
                if (entries.isEmpty()) {
                    val note = File(folder, "Put your music in this folder.txt")
                    note.writeText(
                        "Copy music files or folders here, then open Musico and pull down to rescan on the Folders tab.\n",
                        Charsets.UTF_8,
                    )
                }
            }
        }
    }
}
