package com.musico.store

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import androidx.documentfile.provider.DocumentFile
import com.musico.core.LrcParser
import com.musico.core.LyricsNameMatcher
import com.musico.core.MetadataReading
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.abs

/**
 * Deep repository owning local filesystem and SAF lyrics lookup (embedded, exact sibling,
 * fuzzy folder match) and atomic sidecar `.lrc` persistence.
 */
internal class LibraryLyricsRepository(
    private val appFolderDir: File,
    private val reader: MetadataReading,
    private val context: Context?,
    private val stateProvider: () -> LibraryUiState,
    private val uriForTrack: (Track) -> Uri?,
) {
    suspend fun embeddedLyrics(track: Track): String? {
        if (!track.hasEmbeddedLyrics) return null
        val uri = uriForTrack(track) ?: return null
        return reader.read(uri, track.fileName).lyrics
    }

    suspend fun readSiblingLyrics(track: Track): ByteArray? = withContext(Dispatchers.IO) {
        if (track.isCloud) return@withContext null
        val current = stateProvider()
        if (track.rootId !in current.availableRootIds) return@withContext null
        val root = current.roots.firstOrNull { it.id == track.rootId } ?: return@withContext null
        if (root.kind.isCloud) return@withContext null

        val stem = track.fileName.substringBeforeLast('.', track.fileName)
        val folderPath = track.folderPath

        if (root.kind == RootKind.APP_FOLDER) {
            val dir = if (folderPath.isEmpty()) appFolderDir else File(appFolderDir, folderPath)
            return@withContext readLocalSibling(dir, stem)
        }

        val treeUriStr = root.treeUri ?: return@withContext null
        val treeUri = runCatching { Uri.parse(treeUriStr) }.getOrNull() ?: return@withContext null
        if (treeUri.scheme == "file" && treeUri.path != null) {
            val base = File(treeUri.path!!)
            val dir = if (folderPath.isEmpty()) base else File(base, folderPath)
            return@withContext readLocalSibling(dir, stem)
        }

        val ctx = context ?: return@withContext null
        readSafSibling(ctx, treeUri, folderPath, stem)
    }

    suspend fun readFolderMatchedLyrics(track: Track): ByteArray? = withContext(Dispatchers.IO) {
        if (track.isCloud) return@withContext null
        val current = stateProvider()
        if (track.rootId !in current.availableRootIds) return@withContext null
        val root = current.roots.firstOrNull { it.id == track.rootId } ?: return@withContext null
        if (root.kind.isCloud) return@withContext null

        val stem = track.fileName.substringBeforeLast('.', track.fileName)
        val folderPath = track.folderPath

        if (root.kind == RootKind.APP_FOLDER) {
            val dir = if (folderPath.isEmpty()) appFolderDir else File(appFolderDir, folderPath)
            return@withContext readLocalFolderMatch(dir, stem, track.title, track.artist)
        }

        val treeUriStr = root.treeUri ?: return@withContext null
        val treeUri = runCatching { Uri.parse(treeUriStr) }.getOrNull() ?: return@withContext null
        if (treeUri.scheme == "file" && treeUri.path != null) {
            val base = File(treeUri.path!!)
            val dir = if (folderPath.isEmpty()) base else File(base, folderPath)
            return@withContext readLocalFolderMatch(dir, stem, track.title, track.artist)
        }

        val ctx = context ?: return@withContext null
        readSafFolderMatch(ctx, treeUri, folderPath, stem, track.title, track.artist)
    }

    fun canWriteSidecarLyrics(track: Track): Boolean {
        if (track.isCloud) return false
        val current = stateProvider()
        if (track.rootId !in current.availableRootIds) return false
        val root = current.roots.firstOrNull { it.id == track.rootId } ?: return false
        if (root.kind.isCloud) return false

        val folderPath = track.folderPath
        if (root.kind == RootKind.APP_FOLDER) {
            val dir = if (folderPath.isEmpty()) appFolderDir else File(appFolderDir, folderPath)
            return dir.exists() && dir.isDirectory && dir.canWrite()
        }

        val treeUriStr = root.treeUri ?: return false
        val treeUri = runCatching { Uri.parse(treeUriStr) }.getOrNull() ?: return false
        if (treeUri.scheme == "file" && treeUri.path != null) {
            val base = File(treeUri.path!!)
            val dir = if (folderPath.isEmpty()) base else File(base, folderPath)
            return dir.exists() && dir.isDirectory && dir.canWrite()
        }

        val ctx = context ?: return false
        val dirDoc = resolveSafFolderDoc(ctx, treeUri, folderPath) ?: return false
        return dirDoc.canWrite()
    }

    suspend fun writeSidecarLyrics(track: Track, text: String): Result<Unit> = withContext(Dispatchers.IO) {
        runCatching {
            if (LrcParser.parse(text).lines.isEmpty()) {
                throw IllegalArgumentException("Lyrics text is empty or unreadable.")
            }
            if (track.isCloud) throw IllegalStateException("Cloud tracks do not have a local song folder.")
            val current = stateProvider()
            if (track.rootId !in current.availableRootIds) {
                throw IllegalStateException("Song folder is currently unavailable.")
            }
            val root = current.roots.firstOrNull { it.id == track.rootId }
                ?: throw IllegalStateException("Song folder could not be found.")
            if (root.kind.isCloud) throw IllegalStateException("Cloud tracks do not have a local song folder.")

            val stem = track.fileName.substringBeforeLast('.', track.fileName)
            val targetName = "$stem.lrc"
            val folderPath = track.folderPath

            if (root.kind == RootKind.APP_FOLDER) {
                val dir = if (folderPath.isEmpty()) appFolderDir else File(appFolderDir, folderPath)
                writeLocalSidecar(dir, targetName, text)
                return@runCatching
            }

            val treeUriStr = root.treeUri ?: throw IllegalStateException("Folder URI is missing.")
            val treeUri = Uri.parse(treeUriStr)
            if (treeUri.scheme == "file" && treeUri.path != null) {
                val base = File(treeUri.path!!)
                val dir = if (folderPath.isEmpty()) base else File(base, folderPath)
                writeLocalSidecar(dir, targetName, text)
                return@runCatching
            }

            val ctx = context ?: throw IllegalStateException("Android context unavailable.")
            val dirDoc = resolveSafFolderDoc(ctx, treeUri, folderPath)
                ?: throw IllegalStateException("Could not open song folder.")
            if (!dirDoc.canWrite()) {
                throw IllegalStateException("Song folder is read-only.")
            }
            dirDoc.listFiles()
                .firstOrNull { !it.isDirectory && it.name.equals(targetName, ignoreCase = true) }
                ?.delete()
            val created = dirDoc.createFile("application/octet-stream", targetName)
                ?: throw IllegalStateException("Could not create .lrc file in song folder.")
            ctx.contentResolver.openOutputStream(created.uri, "wt")?.use { out ->
                out.write(text.toByteArray(Charsets.UTF_8))
                out.flush()
            } ?: throw IllegalStateException("Could not open output stream for .lrc file.")
        }
    }

    fun resolveSafFolderDoc(ctx: Context, treeUri: Uri, folderPath: String): DocumentFile? {
        var current = DocumentFile.fromTreeUri(ctx, treeUri) ?: return null
        if (folderPath.isNotEmpty()) {
            for (segment in folderPath.split('/')) {
                if (segment.isEmpty()) continue
                current = current.findFile(segment)?.takeIf { it.isDirectory }
                    ?: current.listFiles().firstOrNull { it.isDirectory && it.name.equals(segment, ignoreCase = true) }
                    ?: return null
            }
        }
        return current
    }

    private fun writeLocalSidecar(dir: File, targetName: String, text: String) {
        if (!dir.exists()) dir.mkdirs()
        val dest = File(dir, targetName)
        val temp = File(dir, "$targetName.tmp.${System.nanoTime()}")
        try {
            temp.writeText(text, Charsets.UTF_8)
            if (!temp.renameTo(dest)) {
                temp.copyTo(dest, overwrite = true)
                temp.delete()
            }
        } catch (t: Throwable) {
            runCatching { temp.delete() }
            throw t
        }
    }

    private fun readLocalFolderMatch(
        dir: File,
        audioStem: String,
        trackTitle: String,
        trackArtist: String,
    ): ByteArray? {
        val children = dir.listFiles() ?: return null
        val exactNames = setOf(
            "$audioStem.lrc".lowercase(),
            "$audioStem.txt".lowercase(),
        )
        data class Candidate(
            val fileName: String,
            val isLrc: Boolean,
            val isTimed: Boolean,
            val score: Double,
            val bytes: ByteArray,
        )

        val candidates = ArrayList<Candidate>()
        for (child in children) {
            if (!child.isFile || child.isHidden) continue
            val name = child.name
            if (name.lowercase() in exactNames) continue
            val ext = child.extension.lowercase()
            if (ext != "lrc" && ext != "txt") continue
            val score = LyricsNameMatcher.matchScore(child.nameWithoutExtension, audioStem, trackTitle, trackArtist)
            if (score < LyricsNameMatcher.MINIMUM_MATCH_SCORE) continue
            val bytes = runCatching { child.readBytes() }.getOrNull() ?: continue
            val decoded = LrcParser.decode(bytes) ?: continue
            val parsed = LrcParser.parse(decoded)
            if (parsed.lines.isEmpty()) continue
            candidates.add(Candidate(name, ext == "lrc", parsed.isTimed, score, bytes))
        }
        return candidates.sortedWith { a, b ->
            if (abs(a.score - b.score) > 0.001) b.score.compareTo(a.score)
            else if (a.isTimed != b.isTimed) if (b.isTimed) 1 else -1
            else if (a.isLrc != b.isLrc) if (b.isLrc) 1 else -1
            else a.fileName.lowercase().compareTo(b.fileName.lowercase())
        }.firstOrNull()?.bytes
    }

    private fun readSafFolderMatch(
        ctx: Context,
        treeUri: Uri,
        folderPath: String,
        audioStem: String,
        trackTitle: String,
        trackArtist: String,
    ): ByteArray? {
        val rootDocId = runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull() ?: return null
        var currentDocId = rootDocId
        if (folderPath.isNotEmpty()) {
            for (segment in folderPath.split('/')) {
                if (segment.isEmpty()) continue
                currentDocId = findChildDocId(ctx, treeUri, currentDocId, segment, wantDir = true) ?: return null
            }
        }
        val exactNames = setOf(
            "$audioStem.lrc".lowercase(),
            "$audioStem.txt".lowercase(),
        )
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, currentDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )

        data class RawSafChild(val docId: String, val name: String, val isLrc: Boolean, val score: Double)

        val matched = ArrayList<RawSafChild>()
        val cursor = runCatching {
            ctx.contentResolver.query(childrenUri, projection, null, null, null)
        }.getOrNull() ?: return null

        cursor.use { c ->
            val idIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            while (c.moveToNext()) {
                val id = if (idIdx >= 0) c.getString(idIdx) else null
                val name = if (nameIdx >= 0) c.getString(nameIdx) else null
                val mime = if (mimeIdx >= 0) c.getString(mimeIdx) else null
                if (id == null || name == null) continue
                if (mime == DocumentsContract.Document.MIME_TYPE_DIR) continue
                if (name.lowercase() in exactNames) continue
                val dot = name.lastIndexOf('.')
                if (dot <= 0 || dot >= name.length - 1) continue
                val stem = name.substring(0, dot)
                val ext = name.substring(dot + 1).lowercase()
                if (ext != "lrc" && ext != "txt") continue
                val score = LyricsNameMatcher.matchScore(stem, audioStem, trackTitle, trackArtist)
                if (score >= LyricsNameMatcher.MINIMUM_MATCH_SCORE) {
                    matched.add(RawSafChild(id, name, ext == "lrc", score))
                }
            }
        }

        if (matched.isEmpty()) return null
        data class ParsedSafChild(
            val name: String,
            val isLrc: Boolean,
            val isTimed: Boolean,
            val score: Double,
            val bytes: ByteArray,
        )

        val parsedCandidates = ArrayList<ParsedSafChild>(matched.size)
        for (item in matched) {
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, item.docId)
            val bytes = runCatching {
                ctx.contentResolver.openInputStream(docUri)?.use { it.readBytes() }
            }.getOrNull() ?: continue
            val decoded = LrcParser.decode(bytes) ?: continue
            val parsed = LrcParser.parse(decoded)
            if (parsed.lines.isEmpty()) continue
            parsedCandidates.add(ParsedSafChild(item.name, item.isLrc, parsed.isTimed, item.score, bytes))
        }

        return parsedCandidates.sortedWith { a, b ->
            if (abs(a.score - b.score) > 0.001) b.score.compareTo(a.score)
            else if (a.isTimed != b.isTimed) if (b.isTimed) 1 else -1
            else if (a.isLrc != b.isLrc) if (b.isLrc) 1 else -1
            else a.name.lowercase().compareTo(b.name.lowercase())
        }.firstOrNull()?.bytes
    }

    private fun readLocalSibling(dir: File, stem: String): ByteArray? {
        for (ext in listOf("lrc", "txt")) {
            val candidate = File(dir, "$stem.$ext")
            if (candidate.exists() && candidate.isFile) {
                return runCatching { candidate.readBytes() }.getOrNull()
            }
        }
        return null
    }

    private fun readSafSibling(
        ctx: Context,
        treeUri: Uri,
        folderPath: String,
        stem: String,
    ): ByteArray? {
        val rootDocId = runCatching { DocumentsContract.getTreeDocumentId(treeUri) }.getOrNull() ?: return null
        var currentDocId = rootDocId

        if (folderPath.isNotEmpty()) {
            for (segment in folderPath.split('/')) {
                if (segment.isEmpty()) continue
                currentDocId = findChildDocId(ctx, treeUri, currentDocId, segment, wantDir = true) ?: return null
            }
        }

        for (ext in listOf("lrc", "txt")) {
            val targetName = "$stem.$ext"
            val docId = findChildDocId(ctx, treeUri, currentDocId, targetName, wantDir = false)
            if (docId != null) {
                val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                val bytes = runCatching {
                    ctx.contentResolver.openInputStream(docUri)?.use { it.readBytes() }
                }.getOrNull()
                if (bytes != null) return bytes
            }
        }
        return null
    }

    private fun findChildDocId(
        ctx: Context,
        treeUri: Uri,
        parentDocId: String,
        targetName: String,
        wantDir: Boolean,
    ): String? {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
        )
        val cursor = runCatching {
            ctx.contentResolver.query(childrenUri, projection, null, null, null)
        }.getOrNull() ?: return null

        cursor.use { c ->
            val idIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
            while (c.moveToNext()) {
                val id = if (idIdx >= 0) c.getString(idIdx) else null
                val name = if (nameIdx >= 0) c.getString(nameIdx) else null
                val mime = if (mimeIdx >= 0) c.getString(mimeIdx) else null
                if (id == null || name == null) continue
                val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
                if (isDir == wantDir && name.equals(targetName, ignoreCase = true)) {
                    return id
                }
            }
        }
        return null
    }
}
