package com.musico.store

import android.content.Context
import android.net.Uri
import com.musico.core.ArtworkCache
import com.musico.core.EmbeddedArtworkExtractor
import com.musico.core.FolderScanWithCloudResult
import com.musico.core.FolderScanner
import com.musico.core.LocalCloudDiscovery
import com.musico.core.MetadataReading
import com.musico.core.ScannedFile
import com.musico.core.TrackMetadata
import com.musico.model.CloudTrackingInfo
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.model.TrackMetadataOrigin
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

data class ScanProgress(
    val done: Int = 0,
    val total: Int = 0,
)

internal data class PendingLocalScan(
    val root: LibraryRoot,
    val file: ScannedFile,
    val old: Track?,
)

internal data class ExtractedLocalTrack(
    val track: Track,
    val uriString: String?,
)

/**
 * Deep module owning single-pass local/SAF directory scanning, manifest reconciliation,
 * bounded parallel metadata extraction (`Semaphore(4)`), and throttled scan progress reporting.
 */
internal class LocalLibraryScanner(
    private val appFolderDir: File,
    private val reader: MetadataReading,
    private val artwork: ArtworkCache,
    private val context: Context?,
    private val fileFromUriString: (String?) -> File?,
    private val applyMetadataOverride: (Track) -> Track,
) {
    /**
     * Performs a single-pass directory walk returning both audio files and cloud tracking discovery
     * (replacing separate `scan` + `discoverCloudInfo` walks).
     */
    fun scanRootWithCloudDiscovery(root: LibraryRoot): FolderScanWithCloudResult? {
        if (root.kind == RootKind.APP_FOLDER) {
            return FolderScanner.scanWithCloudDiscovery(appFolderDir)
        }
        val uriStr = root.treeUri ?: return null
        fileFromUriString(uriStr)?.let { dir ->
            return FolderScanner.scanWithCloudDiscovery(dir)
        }
        val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: return null
        val ctx = context ?: return null
        return FolderScanner.scanWithCloudDiscovery(ctx, uri)
    }

    fun migrateLegacySubfolderTracking(root: LibraryRoot): LibraryRoot {
        val sub = root.trackedSubfolderName?.let { LibraryRoot.normalizeFolderPath(it) }?.takeIf { it.isNotEmpty() }
            ?: return root
        val url = root.sourceUrl?.takeIf { it.isNotBlank() }
        val kind = root.effectiveCloudKind
        val pid = root.effectiveProviderId
        val nextSubs = if (url != null && kind != null && !root.trackedSubfolders.containsKey(sub)) {
            root.trackedSubfolders + (
                sub to CloudTrackingInfo(
                    sourceUrl = url,
                    remoteId = root.remoteId,
                    cloudKind = kind,
                    providerId = if (kind == RootKind.CLOUD_EXTENSION) pid else root.linkedProviderId,
                    cookie = root.cookie,
                    lastSyncedEpochMs = root.lastSyncedEpochMs,
                    streamQualityId = root.streamQualityId,
                    downloadQualityId = root.downloadQualityId,
                )
                )
        } else {
            root.trackedSubfolders
        }
        return root.copy(
            sourceUrl = null,
            remoteId = null,
            cookie = null,
            lastSyncedEpochMs = null,
            linkedCloudKind = null,
            linkedProviderId = null,
            streamQualityId = null,
            downloadQualityId = null,
            trackedSubfolderName = null,
            trackedSubfolders = nextSubs,
        )
    }

    fun reconcileLocalCloudTracking(
        root: LibraryRoot,
        scanned: List<ScannedFile>,
        discovery: LocalCloudDiscovery,
    ): LibraryRoot {
        var nextRoot = migrateLegacySubfolderTracking(root)
        val existingDirs = HashSet<String>(discovery.existingSubfolders)
        for (file in scanned) {
            var dir = LibraryRoot.normalizeFolderPath(file.relativePath.substringBeforeLast('/', ""))
            while (dir.isNotEmpty()) {
                existingDirs.add(dir)
                dir = dir.substringBeforeLast('/', "")
            }
        }

        val nextSubs = LinkedHashMap<String, CloudTrackingInfo>()
        for ((subKey, info) in nextRoot.trackedSubfolders) {
            val normKey = LibraryRoot.normalizeFolderPath(subKey)
            if (normKey.isNotEmpty() && normKey in existingDirs) {
                nextSubs[normKey] = info
            }
        }

        for ((rawPath, manifest) in discovery.manifests) {
            val normPath = LibraryRoot.normalizeFolderPath(rawPath)
            val parsedKind = runCatching { RootKind.valueOf(manifest.cloudKind) }.getOrNull() ?: continue
            val url = manifest.sourceURL.trim().takeIf { it.isNotEmpty() } ?: continue
            val pid = manifest.providerId?.trim()?.takeIf { it.isNotEmpty() } ?: parsedKind.builtinProviderId
            if (normPath.isEmpty()) {
                if (nextRoot.sourceUrl.isNullOrBlank() && nextSubs.isEmpty()) {
                    nextRoot = nextRoot.copy(
                        sourceUrl = url,
                        remoteId = manifest.remoteID ?: nextRoot.remoteId,
                        linkedCloudKind = parsedKind,
                        linkedProviderId = pid,
                        lastSyncedEpochMs = manifest.lastSyncedEpochMs.takeIf { it > 0L } ?: nextRoot.lastSyncedEpochMs,
                        streamQualityId = nextRoot.streamQualityId ?: manifest.streamQualityId,
                        downloadQualityId = nextRoot.downloadQualityId ?: manifest.downloadQualityId,
                    )
                }
            } else if (!nextRoot.isExcluded(normPath) && !nextSubs.containsKey(normPath)) {
                nextSubs[normPath] = CloudTrackingInfo(
                    sourceUrl = url,
                    remoteId = manifest.remoteID,
                    cloudKind = parsedKind,
                    providerId = if (parsedKind == RootKind.CLOUD_EXTENSION) pid else manifest.providerId,
                    lastSyncedEpochMs = manifest.lastSyncedEpochMs.takeIf { it > 0L },
                    streamQualityId = manifest.streamQualityId,
                    downloadQualityId = manifest.downloadQualityId,
                )
            }
        }

        return if (nextSubs != nextRoot.trackedSubfolders) {
            nextRoot.copy(trackedSubfolders = nextSubs)
        } else {
            nextRoot
        }
    }

    /**
     * Extracts metadata for [pending] files using bounded [MAX_METADATA_WORKERS] (`Semaphore(4)`)
     * parallel `async` workers. Progress emissions are throttled to ~250ms, and intermediate
     * batch callbacks publish in-memory UI updates without writing JSON to disk.
     */
    suspend fun extractPendingTracks(
        pending: List<PendingLocalScan>,
        nowMs: Long,
        batchSize: Int,
        onProgress: (done: Int, total: Int) -> Unit,
        onBatchExtracted: (batch: List<ExtractedLocalTrack>, remainingOld: List<Track>) -> Unit,
    ): List<ExtractedLocalTrack> {
        val total = pending.size
        onProgress(0, total)
        if (total == 0) return emptyList()

        val effectiveBatch = batchSize.coerceAtLeast(1)
        val semaphore = Semaphore(MAX_METADATA_WORKERS)
        val completedCount = AtomicInteger(0)
        val lastProgressEmitNs = AtomicLong(0L)
        val allExtracted = ArrayList<ExtractedLocalTrack>(total)

        var start = 0
        while (start < total) {
            val end = (start + effectiveBatch).coerceAtMost(total)
            val slice = pending.subList(start, end)
            val chunkResults = coroutineScope {
                slice.map { item ->
                    async(Dispatchers.IO) {
                        semaphore.withPermit {
                            val extracted = extractSingle(item, nowMs)
                            val done = completedCount.incrementAndGet()
                            val nowNs = System.nanoTime()
                            val prevNs = lastProgressEmitNs.get()
                            if (done == total || nowNs - prevNs >= PROGRESS_THROTTLE_NS) {
                                if (lastProgressEmitNs.compareAndSet(prevNs, nowNs) || done == total) {
                                    onProgress(done, total)
                                }
                            }
                            extracted
                        }
                    }
                }.awaitAll()
            }
            allExtracted.addAll(chunkResults)

            if (end < total) {
                val remainingOld = pending.subList(end, total).mapNotNull { it.old }
                onBatchExtracted(chunkResults, remainingOld)
            }
            start = end
        }

        onProgress(total, total)
        return allExtracted
    }

    private suspend fun extractSingle(item: PendingLocalScan, nowMs: Long): ExtractedLocalTrack {
        val fileUri = item.file.uriString?.let { runCatching { Uri.parse(it) }.getOrNull() }
            ?: resolveFileUri(item.root, item.file.relativePath)
        val localFile = resolveLocalFile(item.root, item.file.relativePath)

        val meta = when {
            fileUri != null -> reader.read(fileUri, item.file.relativePath.substringAfterLast('/'))
            localFile != null -> reader.read(localFile)
            else -> TrackMetadata()
        }
        val resolvedArtBytes = meta.artwork ?: item.file.siblingArtworkUriString?.let { artUriStr ->
            readImageBytesFromUriString(artUriStr)
        }
        val artKey = resolvedArtBytes?.let { artwork.store(it) }
        val track = applyMetadataOverride(
            makeTrack(
                root = item.root,
                file = item.file,
                metadata = meta,
                artworkKey = artKey,
                dateAddedEpochMs = item.old?.dateAddedEpochMs ?: nowMs,
            )
        )
        return ExtractedLocalTrack(track = track, uriString = item.file.uriString)
    }

    private fun readImageBytesFromUriString(uriStr: String): ByteArray? {
        fileFromUriString(uriStr)?.let { file ->
            val raw = runCatching { if (file.isFile && file.canRead()) file.readBytes() else null }.getOrNull()
            return raw?.let { EmbeddedArtworkExtractor.normalizeImageBytes(it) }
        }
        val ctx = context ?: return null
        val uri = runCatching { Uri.parse(uriStr) }.getOrNull() ?: return null
        val raw = runCatching {
            ctx.contentResolver.openInputStream(uri)?.use { it.readBytes() }
        }.getOrNull() ?: return null
        return EmbeddedArtworkExtractor.normalizeImageBytes(raw)
    }

    private fun resolveFileUri(root: LibraryRoot, relativePath: String): Uri? {
        val local = resolveLocalFile(root, relativePath) ?: return null
        return runCatching { Uri.fromFile(local) }.getOrNull()
    }

    fun resolveLocalFile(root: LibraryRoot, relativePath: String): File? {
        if (root.kind == RootKind.APP_FOLDER) {
            return FolderScanner.fileFor(appFolderDir, relativePath)
        }
        val baseDir = fileFromUriString(root.treeUri) ?: return null
        return FolderScanner.fileFor(baseDir, relativePath)
    }

    fun makeTrack(
        root: LibraryRoot,
        file: ScannedFile,
        metadata: TrackMetadata,
        artworkKey: String?,
        dateAddedEpochMs: Long,
    ): Track {
        val fileName = file.relativePath.substringAfterLast('/')
        val stem = fileName.substringBeforeLast('.', fileName)
        val parentFolder = file.relativePath.substringBeforeLast('/', "")
            .substringAfterLast('/')
        val artist = metadata.artist ?: "Unknown Artist"
        val album = metadata.album ?: if (parentFolder.isEmpty()) "Unknown Album" else parentFolder

        return Track(
            id = Track.makeId(root.id, file.relativePath),
            rootId = root.id,
            relativePath = file.relativePath,
            title = metadata.title ?: stem,
            artist = artist,
            album = album,
            albumArtist = metadata.albumArtist ?: artist,
            genre = metadata.genre.orEmpty(),
            trackNumber = metadata.trackNumber,
            discNumber = metadata.discNumber,
            durationSec = metadata.durationSec,
            fileSize = file.fileSize,
            modifiedEpochMs = file.modifiedEpochMs,
            hasEmbeddedLyrics = metadata.lyrics != null,
            dateAddedEpochMs = dateAddedEpochMs,
            artworkKey = artworkKey,
            metadataOrigin = TrackMetadataOrigin.EMBEDDED_TAGS,
        )
    }

    companion object {
        const val MAX_METADATA_WORKERS = 4
        private const val PROGRESS_THROTTLE_NS = 250_000_000L
    }
}
