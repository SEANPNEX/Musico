package com.musico.core

import android.content.Context
import android.media.MediaMetadataRetriever
import android.net.Uri
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.BufferedInputStream
import java.io.File
import java.io.FileInputStream
import java.io.InputStream

data class TrackMetadata(
    val title: String? = null,
    val artist: String? = null,
    val album: String? = null,
    val albumArtist: String? = null,
    val genre: String? = null,
    val trackNumber: Int? = null,
    val discNumber: Int? = null,
    val durationSec: Double = 0.0,
    val artwork: ByteArray? = null,
    val lyrics: String? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is TrackMetadata) return false
        return title == other.title &&
            artist == other.artist &&
            album == other.album &&
            albumArtist == other.albumArtist &&
            genre == other.genre &&
            trackNumber == other.trackNumber &&
            discNumber == other.discNumber &&
            durationSec == other.durationSec &&
            (artwork contentEqualsSafe other.artwork) &&
            lyrics == other.lyrics
    }

    override fun hashCode(): Int {
        var result = title?.hashCode() ?: 0
        result = 31 * result + (artist?.hashCode() ?: 0)
        result = 31 * result + (album?.hashCode() ?: 0)
        result = 31 * result + (albumArtist?.hashCode() ?: 0)
        result = 31 * result + (genre?.hashCode() ?: 0)
        result = 31 * result + (trackNumber ?: 0)
        result = 31 * result + (discNumber ?: 0)
        result = 31 * result + durationSec.hashCode()
        result = 31 * result + (artwork?.contentHashCode() ?: 0)
        result = 31 * result + (lyrics?.hashCode() ?: 0)
        return result
    }
}

private infix fun ByteArray?.contentEqualsSafe(other: ByteArray?): Boolean {
    if (this === other) return true
    if (this == null || other == null) return false
    return this.contentEquals(other)
}

interface MetadataReading {
    suspend fun read(uri: Uri, fileNameHint: String? = null): TrackMetadata
    suspend fun read(file: File): TrackMetadata {
        val uri = Uri.fromFile(file) ?: Uri.parse(file.toURI().toString())
        return read(uri, file.name)
    }
}

class AndroidMetadataReader(
    private val context: Context,
) : MetadataReading {

    override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata = withContext(Dispatchers.IO) {
        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var albumArtist: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var discNumber: Int? = null
        var durationSec = 0.0
        var artwork: ByteArray? = null
        var mimeType: String? = null

        val retriever = MediaMetadataRetriever()
        try {
            if (uri.scheme == "file" && uri.path != null) {
                retriever.setDataSource(uri.path)
            } else {
                try {
                    retriever.setDataSource(context, uri)
                } catch (_: Exception) {
                    context.contentResolver.openFileDescriptor(uri, "r")?.use { pfd ->
                        retriever.setDataSource(pfd.fileDescriptor)
                    }
                }
            }
            title = clean(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE))
            artist = clean(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST))
            album = clean(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUM))
            albumArtist = clean(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST))
            genre = clean(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_GENRE))
            trackNumber = parseLeadingInt(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_CD_TRACK_NUMBER))
            discNumber = parseLeadingInt(retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DISC_NUMBER))
            mimeType = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_MIMETYPE)
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            if (durationMs != null && durationMs > 0) {
                durationSec = durationMs / 1000.0
            }
            artwork = retriever.embeddedPicture?.let { EmbeddedArtworkExtractor.normalizeImageBytes(it) }
        } catch (_: Exception) {
            // Best-effort metadata reading; fall through to container-specific readers.
        } finally {
            runCatching { retriever.release() }
        }

        var lyrics: String? = null
        val needsFallback = title == null ||
            artist == null ||
            album == null ||
            albumArtist == null ||
            genre == null ||
            trackNumber == null ||
            discNumber == null ||
            durationSec <= 0.0 ||
            artwork == null ||
            lyrics == null

        if (needsFallback) {
            val headerParsed = runCatching { AudioHeaderParser.parse(context, uri).metadata }.getOrNull()
            if (headerParsed != null) {
                title = title ?: clean(headerParsed.title)
                artist = artist ?: clean(headerParsed.artist)
                album = album ?: clean(headerParsed.album)
                albumArtist = albumArtist ?: clean(headerParsed.albumArtist)
                genre = genre ?: clean(headerParsed.genre)
                trackNumber = trackNumber ?: headerParsed.trackNumber
                discNumber = discNumber ?: headerParsed.discNumber
                if (durationSec <= 0.0 && headerParsed.durationSec > 0.0) {
                    durationSec = headerParsed.durationSec
                }
                artwork = artwork ?: headerParsed.artwork
                lyrics = lyrics ?: clean(headerParsed.lyrics)
            }
        }

        if (artwork == null || lyrics == null) {
            val extracted = EmbeddedArtworkExtractor.extract(
                context = context,
                uri = uri,
                needArtwork = artwork == null,
                needLyrics = lyrics == null,
            )
            artwork = artwork ?: extracted.artwork
            lyrics = lyrics ?: extracted.lyrics
        }

        if (artwork == null && uri.scheme == "file" && uri.path != null) {
            artwork = readSiblingArtwork(File(uri.path!!))
        }

        TrackMetadata(
            title = title,
            artist = artist,
            album = album,
            albumArtist = albumArtist,
            genre = genre,
            trackNumber = trackNumber,
            discNumber = discNumber,
            durationSec = durationSec,
            artwork = artwork,
            lyrics = lyrics,
        )
    }

    private fun openStream(uri: Uri): InputStream? {
        return runCatching {
            if (uri.scheme == "file" && uri.path != null) {
                FileInputStream(uri.path)
            } else {
                context.contentResolver.openInputStream(uri)
            }
        }.getOrNull()
    }

    companion object {
        internal fun clean(value: String?): String? {
            val trimmed = value?.trim() ?: return null
            return trimmed.ifEmpty { null }
        }

        internal fun parseLeadingInt(value: String?): Int? {
            val trimmed = value?.trim() ?: return null
            val digits = trimmed.takeWhile { it.isDigit() }
            val parsed = digits.toIntOrNull() ?: return null
            return parsed.takeIf { it > 0 }
        }

        /**
         * Extracts the first USLT (unsynchronized lyrics) frame from an ID3v2.3 or ID3v2.4 header.
         */
        internal fun extractId3Uslt(input: InputStream): String? {
            return EmbeddedArtworkExtractor.extractId3v2(
                input = input,
                needArtwork = false,
                needLyrics = true,
            ).lyrics
        }

        fun findSiblingArtworkFile(audioFile: File): File? {
            val parent = audioFile.parentFile ?: return null
            if (!parent.isDirectory) return null
            val stem = audioFile.name.substringBeforeLast('.', audioFile.name)
            if (stem.isEmpty()) return null
            val allowedExts = AudioTagWriter.sidecarImageExtensions()
            for (ext in allowedExts) {
                val exact = File(parent, "$stem.$ext")
                if (exact.isFile && exact.canRead()) return exact
            }
            val children = parent.listFiles() ?: return null
            for (ext in allowedExts) {
                val match = children.firstOrNull { child ->
                    child.isFile &&
                        child.canRead() &&
                        child.name.substringBeforeLast('.', child.name).equals(stem, ignoreCase = true) &&
                        child.extension.equals(ext, ignoreCase = true)
                }
                if (match != null) return match
            }
            return null
        }

        internal fun readSiblingArtwork(audioFile: File): ByteArray? {
            val sibling = findSiblingArtworkFile(audioFile) ?: return null
            val bytes = runCatching { sibling.readBytes() }.getOrNull() ?: return null
            return EmbeddedArtworkExtractor.normalizeImageBytes(bytes)
        }
    }
}
