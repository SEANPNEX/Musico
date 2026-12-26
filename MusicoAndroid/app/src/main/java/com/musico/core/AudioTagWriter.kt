package com.musico.core

import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.channels.FileChannel

data class AudioTagPayload(
    val title: String = "",
    val artist: String = "",
    val album: String = "",
    val albumArtist: String = "",
    val genre: String = "",
    val trackNumber: Int? = null,
    val artworkBytes: ByteArray? = null,
    val artworkMimeType: String? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is AudioTagPayload) return false
        return title == other.title &&
            artist == other.artist &&
            album == other.album &&
            albumArtist == other.albumArtist &&
            genre == other.genre &&
            trackNumber == other.trackNumber &&
            artworkMimeType == other.artworkMimeType &&
            ((artworkBytes == null && other.artworkBytes == null) ||
                (artworkBytes != null && other.artworkBytes != null && artworkBytes.contentEquals(other.artworkBytes)))
    }

    override fun hashCode(): Int {
        var result = title.hashCode()
        result = 31 * result + artist.hashCode()
        result = 31 * result + album.hashCode()
        result = 31 * result + albumArtist.hashCode()
        result = 31 * result + genre.hashCode()
        result = 31 * result + (trackNumber ?: 0)
        result = 31 * result + (artworkBytes?.contentHashCode() ?: 0)
        result = 31 * result + (artworkMimeType?.hashCode() ?: 0)
        return result
    }
}

data class EmbeddedTagSummary(
    val title: String? = null,
    val artist: String? = null,
    val album: String? = null,
    val albumArtist: String? = null,
    val genre: String? = null,
    val trackNumber: Int? = null,
    val hasArtwork: Boolean = false,
) {
    val hasAnyTagOrArtwork: Boolean
        get() = !title.isNullOrBlank() ||
            !artist.isNullOrBlank() ||
            !album.isNullOrBlank() ||
            !albumArtist.isNullOrBlank() ||
            !genre.isNullOrBlank() ||
            (trackNumber != null && trackNumber > 0) ||
            hasArtwork
}

data class DetectedImageInfo(
    val bytes: ByteArray,
    val mimeType: String,
    val extension: String,
    val mp4DataType: Int,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is DetectedImageInfo) return false
        return mimeType == other.mimeType &&
            extension == other.extension &&
            mp4DataType == other.mp4DataType &&
            bytes.contentEquals(other.bytes)
    }

    override fun hashCode(): Int {
        var result = bytes.contentHashCode()
        result = 31 * result + mimeType.hashCode()
        result = 31 * result + extension.hashCode()
        result = 31 * result + mp4DataType
        return result
    }
}

/**
 * Pure-Kotlin best-effort metadata & cover art writer for FLAC, M4A/MP4, and MP3 files,
 * plus magic-byte image detection for embedded tags and sibling cover sidecars.
 *
 * Audio payloads are streamed directly via [FileChannel.transferTo] without loading whole files
 * into heap memory.
 */
object AudioTagWriter {
    private val EMBEDDABLE_EXTENSIONS = setOf("flac", "m4a", "mp4", "mp3")
    private val SIDE_CAR_EXTENSIONS = listOf("jpg", "jpeg", "png", "webp")
    private const val MAX_HEADER_BUFFER_BYTES = 64 * 1024 * 1024

    fun isEmbeddableExtension(extension: String): Boolean =
        extension.trim().trimStart('.').lowercase() in EMBEDDABLE_EXTENSIONS

    fun sidecarImageExtensions(): List<String> = SIDE_CAR_EXTENSIONS

    fun detectImage(rawBytes: ByteArray?): DetectedImageInfo? {
        if (rawBytes == null || rawBytes.isEmpty()) return null
        val bytes = EmbeddedArtworkExtractor.normalizeImageBytes(rawBytes) ?: return null
        fun u(i: Int): Int = bytes[i].toInt() and 0xFF
        return when {
            bytes.size >= 8 &&
                u(0) == 0x89 && u(1) == 0x50 && u(2) == 0x4E && u(3) == 0x47 &&
                u(4) == 0x0D && u(5) == 0x0A && u(6) == 0x1A && u(7) == 0x0A -> {
                DetectedImageInfo(bytes = bytes, mimeType = "image/png", extension = "png", mp4DataType = 14)
            }
            bytes.size >= 3 && u(0) == 0xFF && u(1) == 0xD8 && u(2) == 0xFF -> {
                DetectedImageInfo(bytes = bytes, mimeType = "image/jpeg", extension = "jpg", mp4DataType = 13)
            }
            bytes.size >= 12 &&
                String(bytes, 0, 4, Charsets.US_ASCII) == "RIFF" &&
                String(bytes, 8, 4, Charsets.US_ASCII) == "WEBP" -> {
                DetectedImageInfo(bytes = bytes, mimeType = "image/webp", extension = "webp", mp4DataType = 0)
            }
            bytes.size >= 6 &&
                (String(bytes, 0, 6, Charsets.US_ASCII) == "GIF87a" ||
                    String(bytes, 0, 6, Charsets.US_ASCII) == "GIF89a") -> {
                DetectedImageInfo(bytes = bytes, mimeType = "image/gif", extension = "gif", mp4DataType = 12)
            }
            else -> null
        }
    }

    fun readEmbeddedSummary(
        file: File,
        formatExtension: String = file.extension,
    ): EmbeddedTagSummary {
        if (!file.exists() || !file.isFile) return EmbeddedTagSummary()
        val ext = formatExtension.trim().trimStart('.').lowercase()
        val extractedArtwork = runCatching {
            EmbeddedArtworkExtractor.extract(file, needArtwork = true, needLyrics = false).artwork != null
        }.getOrDefault(false)
        return when (ext) {
            "flac" -> {
                val flac = runCatching { FlacTags.read(file) }.getOrNull()
                fun commentValue(vararg keys: String): String? = keys.firstNotNullOfOrNull { k ->
                    flac?.comments?.entries?.firstOrNull { it.key.equals(k, ignoreCase = true) }?.value
                        ?.trim()?.takeIf { it.isNotEmpty() }
                }
                EmbeddedTagSummary(
                    title = commentValue("TITLE"),
                    artist = commentValue("ARTIST"),
                    album = commentValue("ALBUM"),
                    albumArtist = commentValue("ALBUMARTIST", "ALBUM ARTIST"),
                    genre = commentValue("GENRE"),
                    trackNumber = commentValue("TRACKNUMBER")?.substringBefore('/')?.trim()?.toIntOrNull()?.takeIf { it > 0 },
                    hasArtwork = extractedArtwork || flac?.picture != null,
                )
            }
            "mp3" -> readMp3Summary(file, extractedArtwork)
            "m4a", "mp4" -> readMp4Summary(file, extractedArtwork)
            else -> EmbeddedTagSummary(hasArtwork = extractedArtwork)
        }
    }

    fun write(
        file: File,
        payload: AudioTagPayload,
        formatExtension: String = file.extension,
    ): Boolean {
        if (!file.exists() || !file.isFile || !file.canWrite()) return false
        val ext = formatExtension.trim().trimStart('.').lowercase()
        return when (ext) {
            "flac" -> writeFlac(file, payload)
            "m4a", "mp4" -> writeMp4(file, payload)
            "mp3" -> writeMp3(file, payload)
            else -> false
        }
    }

    // region FLAC

    private data class FlacBlock(
        val type: Int,
        val body: ByteArray,
    )

    private fun writeFlac(file: File, payload: AudioTagPayload): Boolean {
        val fileLen = file.length()
        if (fileLen < 8L) return false

        val flacStart: Long
        val audioDataStart: Long
        val blocks = mutableListOf<FlacBlock>()
        var vendor = "Musico"
        var existingComments = emptyList<Pair<String, String>>()
        val artwork = detectImage(payload.artworkBytes)

        val parsedHeader = runCatching {
            RandomAccessFile(file, "r").use { raf ->
                val lead = ByteArray(10.coerceAtMost(fileLen.toInt()))
                raf.readFully(lead)
                var offset = 0L
                if (lead.size >= 10 &&
                    lead[0] == 'I'.code.toByte() &&
                    lead[1] == 'D'.code.toByte() &&
                    lead[2] == '3'.code.toByte()
                ) {
                    val flags = lead[5].toInt() and 0xFF
                    val hasFooter = (flags and 0x10) != 0
                    val size = synchsafeInt(lead, 6)
                    offset = 10L + size.toLong() + if (hasFooter) 10L else 0L
                }
                if (offset + 4L > fileLen) return@use null
                raf.seek(offset)
                val magic = ByteArray(4)
                raf.readFully(magic)
                if (magic[0] != 'f'.code.toByte() ||
                    magic[1] != 'L'.code.toByte() ||
                    magic[2] != 'a'.code.toByte() ||
                    magic[3] != 'C'.code.toByte()
                ) {
                    return@use null
                }
                val startOffset = offset
                var cursor = offset + 4L
                var hasLast = false
                val blockHeader = ByteArray(4)
                while (cursor + 4L <= fileLen) {
                    raf.readFully(blockHeader)
                    val h0 = blockHeader[0].toInt() and 0xFF
                    val isLast = (h0 and 0x80) != 0
                    val type = h0 and 0x7F
                    val length = ((blockHeader[1].toInt() and 0xFF) shl 16) or
                        ((blockHeader[2].toInt() and 0xFF) shl 8) or
                        (blockHeader[3].toInt() and 0xFF)
                    cursor += 4L
                    if (cursor + length.toLong() > fileLen) return@use null
                    val body = ByteArray(length)
                    if (length > 0) raf.readFully(body)
                    cursor += length.toLong()

                    when {
                        type == 4 -> {
                            val parsed = parseVorbisComments(body)
                            if (!parsed.first.isNullOrBlank()) vendor = parsed.first!!
                            existingComments = parsed.second
                        }
                        type == 6 && artwork != null -> {
                            // Replaced below with updated front cover.
                        }
                        type != 1 -> {
                            blocks.add(FlacBlock(type, body))
                        }
                    }

                    if (isLast) {
                        hasLast = true
                        break
                    }
                }
                if (!hasLast) return@use null
                startOffset to cursor
            }
        }.getOrNull() ?: return false

        flacStart = parsedHeader.first
        audioDataStart = parsedHeader.second

        val managedKeys = mutableSetOf<String>()
        if (payload.title.isNotBlank()) managedKeys.add("TITLE")
        if (payload.artist.isNotBlank()) managedKeys.add("ARTIST")
        if (payload.album.isNotBlank()) managedKeys.add("ALBUM")
        if (payload.albumArtist.isNotBlank()) {
            managedKeys.add("ALBUMARTIST")
            managedKeys.add("ALBUM ARTIST")
        }
        if (payload.genre.isNotBlank()) managedKeys.add("GENRE")
        if (payload.trackNumber != null && payload.trackNumber > 0) managedKeys.add("TRACKNUMBER")

        val mergedComments = existingComments.filterTo(mutableListOf()) { (k, _) ->
            k.uppercase() !in managedKeys
        }
        if (payload.title.isNotBlank()) mergedComments.add("TITLE" to payload.title)
        if (payload.artist.isNotBlank()) mergedComments.add("ARTIST" to payload.artist)
        if (payload.album.isNotBlank()) mergedComments.add("ALBUM" to payload.album)
        if (payload.albumArtist.isNotBlank()) mergedComments.add("ALBUMARTIST" to payload.albumArtist)
        if (payload.genre.isNotBlank()) mergedComments.add("GENRE" to payload.genre)
        if (payload.trackNumber != null && payload.trackNumber > 0) {
            mergedComments.add("TRACKNUMBER" to payload.trackNumber.toString())
        }

        blocks.add(FlacBlock(4, encodeVorbisComments(vendor, mergedComments)))
        if (artwork != null) {
            val mime = payload.artworkMimeType?.takeIf { it.isNotBlank() } ?: artwork.mimeType
            blocks.add(FlacBlock(6, encodeFlacPicture(artwork.bytes, mime)))
        }

        val metadataSection = ByteArrayOutputStream(1024 + (artwork?.bytes?.size ?: 0))
        metadataSection.write(byteArrayOf('f'.code.toByte(), 'L'.code.toByte(), 'a'.code.toByte(), 'C'.code.toByte()))
        for ((idx, block) in blocks.withIndex()) {
            val len = block.body.size
            if (len > 0xFFFFFF) return false
            val headerByte = (if (idx == blocks.lastIndex) 0x80 else 0x00) or (block.type and 0x7F)
            metadataSection.write(headerByte)
            metadataSection.write((len ushr 16) and 0xFF)
            metadataSection.write((len ushr 8) and 0xFF)
            metadataSection.write(len and 0xFF)
            metadataSection.write(block.body)
        }
        val metadataBytes = metadataSection.toByteArray()

        return atomicReplaceStreaming(
            target = file,
            writeToTemp = { tempFile ->
                RandomAccessFile(file, "r").use { srcRaf ->
                    val srcChannel = srcRaf.channel
                    FileOutputStream(tempFile).use { fos ->
                        val dstChannel = fos.channel
                        if (flacStart > 0L) {
                            transferAll(srcChannel, 0L, flacStart, dstChannel)
                        }
                        writeAllBytes(dstChannel, metadataBytes)
                        transferAll(srcChannel, audioDataStart, fileLen - audioDataStart, dstChannel)
                        fos.fd.sync()
                    }
                }
                true
            },
            validator = { tempFile ->
                FlacTags.read(tempFile) != null
            },
        )
    }

    private fun parseVorbisComments(body: ByteArray): Pair<String?, List<Pair<String, String>>> {
        var cursor = 0
        fun readIntLE(): Int? {
            if (cursor + 4 > body.size) return null
            val v = (body[cursor].toInt() and 0xFF) or
                ((body[cursor + 1].toInt() and 0xFF) shl 8) or
                ((body[cursor + 2].toInt() and 0xFF) shl 16) or
                ((body[cursor + 3].toInt() and 0xFF) shl 24)
            cursor += 4
            return v
        }

        val vendorLen = readIntLE() ?: return null to emptyList()
        if (vendorLen < 0 || cursor + vendorLen > body.size) return null to emptyList()
        val vendor = String(body, cursor, vendorLen, Charsets.UTF_8)
        cursor += vendorLen

        val count = readIntLE() ?: return vendor to emptyList()
        if (count < 0) return vendor to emptyList()
        val result = ArrayList<Pair<String, String>>(count.coerceAtMost(256))
        for (i in 0 until count) {
            val len = readIntLE() ?: break
            if (len < 0 || cursor + len > body.size) break
            val entry = String(body, cursor, len, Charsets.UTF_8)
            cursor += len
            val eq = entry.indexOf('=')
            if (eq > 0) {
                result.add(entry.substring(0, eq) to entry.substring(eq + 1))
            }
        }
        return vendor to result
    }

    private fun encodeVorbisComments(vendor: String, comments: List<Pair<String, String>>): ByteArray {
        val out = ByteArrayOutputStream()
        fun writeIntLE(v: Int) {
            out.write(v and 0xFF)
            out.write((v ushr 8) and 0xFF)
            out.write((v ushr 16) and 0xFF)
            out.write((v ushr 24) and 0xFF)
        }
        val vendorBytes = vendor.toByteArray(Charsets.UTF_8)
        writeIntLE(vendorBytes.size)
        out.write(vendorBytes)
        writeIntLE(comments.size)
        for ((k, v) in comments) {
            val entry = "$k=$v".toByteArray(Charsets.UTF_8)
            writeIntLE(entry.size)
            out.write(entry)
        }
        return out.toByteArray()
    }

    private fun encodeFlacPicture(imageBytes: ByteArray, mimeType: String): ByteArray {
        val mimeBytes = mimeType.toByteArray(Charsets.ISO_8859_1)
        val out = ByteArrayOutputStream(32 + mimeBytes.size + imageBytes.size)
        fun writeIntBE(v: Int) {
            out.write((v ushr 24) and 0xFF)
            out.write((v ushr 16) and 0xFF)
            out.write((v ushr 8) and 0xFF)
            out.write(v and 0xFF)
        }
        writeIntBE(3) // Picture type: Front Cover
        writeIntBE(mimeBytes.size)
        out.write(mimeBytes)
        writeIntBE(0) // Description length
        writeIntBE(0) // Width
        writeIntBE(0) // Height
        writeIntBE(0) // Color depth
        writeIntBE(0) // Indexed colors
        writeIntBE(imageBytes.size)
        out.write(imageBytes)
        return out.toByteArray()
    }

    // endregion

    // region MP3 (ID3v2.3)

    private data class PreparedId3TagBody(
        val body: ByteArray,
        val perFrameUnsync: Boolean,
    )

    private data class ReadId3HeaderResult(
        val major: Int,
        val flags: Int,
        val audioOffset: Long,
        val rawTagBody: ByteArray,
    )

    private fun readId3HeaderOnly(file: File): ReadId3HeaderResult? {
        val fileLen = file.length()
        if (fileLen < 10L) return null
        return runCatching {
            RandomAccessFile(file, "r").use { raf ->
                val header = ByteArray(10)
                raf.readFully(header)
                if (header[0] != 'I'.code.toByte() ||
                    header[1] != 'D'.code.toByte() ||
                    header[2] != '3'.code.toByte()
                ) {
                    return@use null
                }
                val major = header[3].toInt() and 0xFF
                val flags = header[5].toInt() and 0xFF
                val tagSize = synchsafeInt(header, 6)
                val footerSize = if (major == 4 && (flags and 0x10) != 0) 10L else 0L
                val audioOffset = (10L + tagSize.toLong() + footerSize).coerceAtMost(fileLen)
                val tagBodyEnd = (10L + tagSize.toLong()).coerceAtMost(fileLen)
                val bodyLen = (tagBodyEnd - 10L).coerceAtLeast(0L)
                if (bodyLen > MAX_HEADER_BUFFER_BYTES.toLong()) return@use null
                val rawBody = ByteArray(bodyLen.toInt())
                if (rawBody.isNotEmpty()) {
                    raf.readFully(rawBody)
                }
                ReadId3HeaderResult(
                    major = major,
                    flags = flags,
                    audioOffset = audioOffset,
                    rawTagBody = rawBody,
                )
            }
        }.getOrNull()
    }

    private fun stripId3ExtendedHeader(major: Int, flags: Int, body: ByteArray): ByteArray {
        if ((flags and 0x40) == 0 || body.size < 4) return body
        val extHeaderSize = if (major == 4) {
            synchsafeInt(body, 0).coerceAtLeast(4)
        } else {
            4 + bigEndianInt(body, 0).coerceAtLeast(0)
        }
        val start = extHeaderSize.coerceAtMost(body.size)
        return if (start <= 0) body else body.copyOfRange(start, body.size)
    }

    private fun validateId3v24FrameWalk(body: ByteArray, knownIds: Set<String>): Pair<Int, Boolean> {
        var cursor = 0
        var count = 0
        while (cursor + 10 <= body.size) {
            if (body[cursor] == 0.toByte()) {
                return count to true
            }
            val id = String(body, cursor, 4, Charsets.ISO_8859_1)
            if (!id.all { it in 'A'..'Z' || it in '0'..'9' }) {
                return count to false
            }
            val size = resolveId3v2FrameSize(4, body, cursor, knownIds) ?: return count to false
            count++
            cursor += 10 + size
        }
        val cleanEnd = cursor == body.size || (cursor < body.size && body[cursor] == 0.toByte())
        return count to cleanEnd
    }

    private fun prepareId3v2TagBody(
        major: Int,
        flags: Int,
        rawTagBody: ByteArray,
        knownIds: Set<String>,
    ): PreparedId3TagBody {
        val hasUnsyncFlag = (flags and 0x80) != 0
        if (!hasUnsyncFlag) {
            return PreparedId3TagBody(
                body = stripId3ExtendedHeader(major, flags, rawTagBody),
                perFrameUnsync = false,
            )
        }
        if (major == 2 || major == 3) {
            val decoded = deUnsync(rawTagBody)
            return PreparedId3TagBody(
                body = if (major == 3) stripId3ExtendedHeader(3, flags, decoded) else decoded,
                perFrameUnsync = false,
            )
        }
        // ID3v2.4: detect per-frame unsync (spec) vs whole-body unsync (legacy encoders).
        val rawStripped = stripId3ExtendedHeader(4, flags, rawTagBody)
        val (countRaw, cleanRaw) = validateId3v24FrameWalk(rawStripped, knownIds)

        val wholeDeUnsynced = stripId3ExtendedHeader(4, flags, deUnsync(rawTagBody))
        val (countWhole, cleanWhole) = validateId3v24FrameWalk(wholeDeUnsynced, knownIds)

        return when {
            cleanRaw && countRaw > 0 -> PreparedId3TagBody(rawStripped, perFrameUnsync = true)
            cleanWhole && countWhole > 0 -> PreparedId3TagBody(wholeDeUnsynced, perFrameUnsync = false)
            countWhole > countRaw -> PreparedId3TagBody(wholeDeUnsynced, perFrameUnsync = false)
            else -> PreparedId3TagBody(rawStripped, perFrameUnsync = true)
        }
    }

    private fun writeMp3(file: File, payload: AudioTagPayload): Boolean {
        val fileLen = file.length()
        if (fileLen < 4L) return false

        val artwork = detectImage(payload.artworkBytes)
        var audioOffset = 0L
        val preserved = ByteArrayOutputStream()
        var preservedV22Artwork = false

        val id3 = readId3HeaderOnly(file)
        if (id3 != null) {
            audioOffset = id3.audioOffset
            val excludedForHint = buildExcludedId3FrameIds(
                droppingTitle = payload.title.isNotBlank(),
                droppingArtist = payload.artist.isNotBlank(),
                droppingAlbum = payload.album.isNotBlank(),
                droppingAlbumArtist = payload.albumArtist.isNotBlank(),
                droppingTrackNumber = payload.trackNumber != null && payload.trackNumber > 0,
                droppingGenre = payload.genre.isNotBlank(),
                droppingArtwork = artwork != null,
            )
            if (id3.rawTagBody.isNotEmpty() && (id3.major == 3 || id3.major == 4)) {
                val prepared = prepareId3v2TagBody(
                    major = id3.major,
                    flags = id3.flags,
                    rawTagBody = id3.rawTagBody,
                    knownIds = excludedForHint,
                )
                if (prepared.body.isNotEmpty()) {
                    extractPreservedId3v2Frames(
                        major = id3.major,
                        tagBody = prepared.body,
                        tagLevelPerFrameUnsync = prepared.perFrameUnsync,
                        excluded = excludedForHint,
                        out = preserved,
                    )
                }
            } else if (id3.major == 2 && id3.rawTagBody.isNotEmpty()) {
                val existingSummary = readMp3Summary(file, hasArtworkHint = false)
                if (payload.title.isBlank() && !existingSummary.title.isNullOrBlank()) {
                    preserved.write(makeId3TextFrame("TIT2", existingSummary.title))
                }
                if (payload.artist.isBlank() && !existingSummary.artist.isNullOrBlank()) {
                    preserved.write(makeId3TextFrame("TPE1", existingSummary.artist))
                }
                if (payload.album.isBlank() && !existingSummary.album.isNullOrBlank()) {
                    preserved.write(makeId3TextFrame("TALB", existingSummary.album))
                }
                if (payload.albumArtist.isBlank() && !existingSummary.albumArtist.isNullOrBlank()) {
                    preserved.write(makeId3TextFrame("TPE2", existingSummary.albumArtist))
                }
                if (payload.genre.isBlank() && !existingSummary.genre.isNullOrBlank()) {
                    preserved.write(makeId3TextFrame("TCON", existingSummary.genre))
                }
                if ((payload.trackNumber == null || payload.trackNumber <= 0) && existingSummary.trackNumber != null) {
                    preserved.write(makeId3TextFrame("TRCK", existingSummary.trackNumber.toString()))
                }
                if (artwork == null) {
                    val existingArt = EmbeddedArtworkExtractor.extract(file, needArtwork = true, needLyrics = false).artwork
                    val detectedExisting = detectImage(existingArt)
                    if (detectedExisting != null) {
                        preserved.write(makeId3ApicFrame(detectedExisting.bytes, detectedExisting.mimeType))
                        preservedV22Artwork = true
                    }
                }
            }
        }

        val frames = ByteArrayOutputStream()
        frames.write(preserved.toByteArray())
        if (payload.title.isNotBlank()) frames.write(makeId3TextFrame("TIT2", payload.title))
        if (payload.artist.isNotBlank()) frames.write(makeId3TextFrame("TPE1", payload.artist))
        if (payload.album.isNotBlank()) frames.write(makeId3TextFrame("TALB", payload.album))
        if (payload.albumArtist.isNotBlank()) frames.write(makeId3TextFrame("TPE2", payload.albumArtist))
        if (payload.genre.isNotBlank()) frames.write(makeId3TextFrame("TCON", payload.genre))
        if (payload.trackNumber != null && payload.trackNumber > 0) {
            frames.write(makeId3TextFrame("TRCK", payload.trackNumber.toString()))
        }
        if (artwork != null) {
            val mime = payload.artworkMimeType?.takeIf { it.isNotBlank() } ?: artwork.mimeType
            frames.write(makeId3ApicFrame(artwork.bytes, mime))
        }

        val frameBytes = frames.toByteArray()
        val headerBytes = ByteArrayOutputStream(10 + frameBytes.size).apply {
            write(byteArrayOf('I'.code.toByte(), 'D'.code.toByte(), '3'.code.toByte(), 0x03, 0x00, 0x00))
            write(encodeSynchsafe(frameBytes.size))
            write(frameBytes)
        }.toByteArray()

        val shouldValidateArtwork = artwork != null || preservedV22Artwork
        return atomicReplaceStreaming(
            target = file,
            writeToTemp = { tempFile ->
                RandomAccessFile(file, "r").use { srcRaf ->
                    val srcChannel = srcRaf.channel
                    FileOutputStream(tempFile).use { fos ->
                        val dstChannel = fos.channel
                        writeAllBytes(dstChannel, headerBytes)
                        transferAll(srcChannel, audioOffset, fileLen - audioOffset, dstChannel)
                        fos.fd.sync()
                    }
                }
                true
            },
            validator = { tempFile ->
                if (!shouldValidateArtwork) {
                    true
                } else {
                    EmbeddedArtworkExtractor.extract(tempFile, needArtwork = true, needLyrics = false).artwork != null
                }
            },
        )
    }

    private fun buildExcludedId3FrameIds(
        droppingTitle: Boolean,
        droppingArtist: Boolean,
        droppingAlbum: Boolean,
        droppingAlbumArtist: Boolean,
        droppingTrackNumber: Boolean,
        droppingGenre: Boolean,
        droppingArtwork: Boolean,
    ): HashSet<String> {
        val excluded = hashSetOf<String>()
        if (droppingTitle) excluded.add("TIT2")
        if (droppingArtist) excluded.add("TPE1")
        if (droppingAlbum) excluded.add("TALB")
        if (droppingAlbumArtist) excluded.add("TPE2")
        if (droppingGenre) excluded.add("TCON")
        if (droppingTrackNumber) excluded.add("TRCK")
        if (droppingArtwork) excluded.add("APIC")
        return excluded
    }

    private fun extractPreservedId3v2Frames(
        major: Int,
        tagBody: ByteArray,
        tagLevelPerFrameUnsync: Boolean,
        excluded: Set<String>,
        out: ByteArrayOutputStream,
    ) {
        var cursor = 0
        while (cursor + 10 <= tagBody.size) {
            if (tagBody[cursor] == 0.toByte()) break
            val id = String(tagBody, cursor, 4, Charsets.ISO_8859_1)
            if (!id.all { it in 'A'..'Z' || it in '0'..'9' }) break
            val rawSize = resolveId3v2FrameSize(major, tagBody, cursor, excluded) ?: break
            val frameFlags = tagBody[cursor + 9].toInt() and 0xFF
            if (id !in excluded) {
                val framePayloadStart = cursor + 10
                val framePayloadEnd = cursor + 10 + rawSize
                var normalizedPayload = tagBody.copyOfRange(framePayloadStart, framePayloadEnd)
                var skipFrame = false
                if (major == 4) {
                    if ((frameFlags and 0x0C) != 0) {
                        // Compressed/encrypted ID3v2.4 frames cannot be safely rewritten without v2.4 header flags
                        skipFrame = true
                    } else {
                        val hasDataLengthIndicator = (frameFlags and 0x01) != 0
                        val needsFrameDeUnsync = tagLevelPerFrameUnsync || (frameFlags and 0x02) != 0
                        if (hasDataLengthIndicator && normalizedPayload.size >= 4) {
                            normalizedPayload = normalizedPayload.copyOfRange(4, normalizedPayload.size)
                        }
                        if (needsFrameDeUnsync) {
                            normalizedPayload = deUnsync(normalizedPayload)
                        }
                    }
                }
                if (!skipFrame) {
                    if (id.startsWith("T") && id != "TXXX" && normalizedPayload.isNotEmpty() && normalizedPayload[0] == 0x03.toByte()) {
                        val decoded = decodeId3TextPayload(normalizedPayload)
                        if (decoded != null) {
                            out.write(makeId3TextFrame(id, decoded))
                        }
                    } else {
                        out.write(id.toByteArray(Charsets.ISO_8859_1), 0, 4)
                        out.write(bigEndianIntBytes(normalizedPayload.size))
                        out.write(byteArrayOf(0x00, 0x00))
                        out.write(normalizedPayload)
                    }
                }
            }
            cursor += 10 + rawSize
        }
    }

    private fun resolveId3v2FrameSize(
        major: Int,
        tagBody: ByteArray,
        cursor: Int,
        knownIds: Set<String>,
    ): Int? {
        val rawBe = bigEndianInt(tagBody, cursor + 4)
        if (major != 4) {
            return if (rawBe > 0 && cursor + 10 + rawBe <= tagBody.size) rawBe else null
        }
        val synch = synchsafeInt(tagBody, cursor + 4)
        fun looksValidAt(size: Int): Boolean {
            if (size <= 0 || cursor + 10 + size > tagBody.size) return false
            val next = cursor + 10 + size
            if (next == tagBody.size) return true
            if (tagBody[next] == 0.toByte()) return true
            if (next + 4 <= tagBody.size) {
                val nextId = String(tagBody, next, 4, Charsets.ISO_8859_1)
                return nextId in knownIds || nextId.all { it in 'A'..'Z' || it in '0'..'9' }
            }
            return false
        }
        return when {
            looksValidAt(synch) -> synch
            looksValidAt(rawBe) -> rawBe
            synch > 0 && cursor + 10 + synch <= tagBody.size -> synch
            rawBe > 0 && cursor + 10 + rawBe <= tagBody.size -> rawBe
            else -> null
        }
    }

    private fun deUnsync(bytes: ByteArray): ByteArray {
        val out = ByteArrayOutputStream(bytes.size)
        var i = 0
        while (i < bytes.size) {
            val b = bytes[i]
            out.write(b.toInt() and 0xFF)
            if (b == 0xFF.toByte() && i + 1 < bytes.size && bytes[i + 1] == 0x00.toByte()) {
                i += 2
            } else {
                i++
            }
        }
        return out.toByteArray()
    }

    private fun decodeId3TextPayload(payload: ByteArray): String? {
        if (payload.isEmpty()) return null
        val encoding = payload[0].toInt() and 0xFF
        val textBytes = payload.copyOfRange(1, payload.size)
        val raw = when (encoding) {
            0 -> String(textBytes, Charsets.ISO_8859_1)
            1 -> String(textBytes, Charsets.UTF_16)
            2 -> String(textBytes, Charsets.UTF_16BE)
            3 -> String(textBytes, Charsets.UTF_8)
            else -> return null
        }
        return raw.substringBefore('\u0000').trim().takeIf { it.isNotEmpty() }
    }

    private fun readMp3Summary(file: File, hasArtworkHint: Boolean): EmbeddedTagSummary {
        val id3 = readId3HeaderOnly(file) ?: return EmbeddedTagSummary(hasArtwork = hasArtworkHint)
        if (id3.rawTagBody.isEmpty()) {
            return EmbeddedTagSummary(hasArtwork = hasArtworkHint)
        }

        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var albumArtist: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var hasArtwork = hasArtworkHint

        if (id3.major == 2) {
            val tagBody = prepareId3v2TagBody(2, id3.flags, id3.rawTagBody, emptySet()).body
            var cursor = 0
            while (cursor + 6 <= tagBody.size) {
                if (tagBody[cursor] == 0.toByte()) break
                val id = String(tagBody, cursor, 3, Charsets.ISO_8859_1)
                val size = ((tagBody[cursor + 3].toInt() and 0xFF) shl 16) or
                    ((tagBody[cursor + 4].toInt() and 0xFF) shl 8) or
                    (tagBody[cursor + 5].toInt() and 0xFF)
                if (size <= 0 || cursor + 6 + size > tagBody.size) break
                val payload = tagBody.copyOfRange(cursor + 6, cursor + 6 + size)
                when (id) {
                    "TT2" -> if (title == null) title = decodeId3TextPayload(payload)
                    "TP1" -> if (artist == null) artist = decodeId3TextPayload(payload)
                    "TAL" -> if (album == null) album = decodeId3TextPayload(payload)
                    "TP2" -> if (albumArtist == null) albumArtist = decodeId3TextPayload(payload)
                    "TCO" -> if (genre == null) genre = decodeId3TextPayload(payload)
                    "TRK" -> if (trackNumber == null) {
                        trackNumber = decodeId3TextPayload(payload)?.substringBefore('/')?.trim()?.toIntOrNull()?.takeIf { it > 0 }
                    }
                    "PIC" -> hasArtwork = true
                }
                cursor += 6 + size
            }
        } else if (id3.major == 3 || id3.major == 4) {
            val prepared = prepareId3v2TagBody(id3.major, id3.flags, id3.rawTagBody, emptySet())
            val tagBody = prepared.body
            var cursor = 0
            while (cursor + 10 <= tagBody.size) {
                if (tagBody[cursor] == 0.toByte()) break
                val id = String(tagBody, cursor, 4, Charsets.ISO_8859_1)
                if (!id.all { it in 'A'..'Z' || it in '0'..'9' }) break
                val size = resolveId3v2FrameSize(id3.major, tagBody, cursor, emptySet()) ?: break
                var payload = tagBody.copyOfRange(cursor + 10, cursor + 10 + size)
                val frameFlags = tagBody[cursor + 9].toInt() and 0xFF
                if (id3.major == 4 && (frameFlags and 0x0C) == 0) {
                    if ((frameFlags and 0x01) != 0 && payload.size >= 4) {
                        payload = payload.copyOfRange(4, payload.size)
                    }
                    if (prepared.perFrameUnsync || (frameFlags and 0x02) != 0) {
                        payload = deUnsync(payload)
                    }
                }
                when (id) {
                    "TIT2" -> if (title == null) title = decodeId3TextPayload(payload)
                    "TPE1" -> if (artist == null) artist = decodeId3TextPayload(payload)
                    "TALB" -> if (album == null) album = decodeId3TextPayload(payload)
                    "TPE2" -> if (albumArtist == null) albumArtist = decodeId3TextPayload(payload)
                    "TCON" -> if (genre == null) genre = decodeId3TextPayload(payload)
                    "TRCK" -> if (trackNumber == null) {
                        trackNumber = decodeId3TextPayload(payload)?.substringBefore('/')?.trim()?.toIntOrNull()?.takeIf { it > 0 }
                    }
                    "APIC" -> hasArtwork = true
                }
                cursor += 10 + size
            }
        }

        return EmbeddedTagSummary(
            title = title,
            artist = artist,
            album = album,
            albumArtist = albumArtist,
            genre = genre,
            trackNumber = trackNumber,
            hasArtwork = hasArtwork,
        )
    }

    private fun makeId3TextFrame(frameId: String, text: String): ByteArray {
        val utf16Le = text.toByteArray(Charsets.UTF_16LE)
        val payloadSize = 1 + 2 + utf16Le.size // encoding (0x01) + BOM (FF FE) + text
        val out = ByteArrayOutputStream(10 + payloadSize)
        out.write(frameId.toByteArray(Charsets.ISO_8859_1), 0, 4)
        out.write(bigEndianIntBytes(payloadSize))
        out.write(byteArrayOf(0x00, 0x00))
        out.write(0x01)
        out.write(0xFF)
        out.write(0xFE)
        out.write(utf16Le)
        return out.toByteArray()
    }

    private fun makeId3ApicFrame(imageBytes: ByteArray, mimeType: String): ByteArray {
        val mimeBytes = mimeType.toByteArray(Charsets.ISO_8859_1)
        val payloadSize = 1 + mimeBytes.size + 1 + 1 + 1 + imageBytes.size
        val out = ByteArrayOutputStream(10 + payloadSize)
        out.write("APIC".toByteArray(Charsets.ISO_8859_1), 0, 4)
        out.write(bigEndianIntBytes(payloadSize))
        out.write(byteArrayOf(0x00, 0x00))
        out.write(0x00) // ISO-8859-1
        out.write(mimeBytes)
        out.write(0x00) // NUL-terminated MIME
        out.write(0x03) // Front cover
        out.write(0x00) // Empty description
        out.write(imageBytes)
        return out.toByteArray()
    }

    // endregion

    // region MP4 / M4A

    private data class Mp4Box(
        val type: String,
        val start: Long,
        val end: Long,
        val headerSize: Int,
    ) {
        val totalSize: Long get() = end - start
        val payloadStart: Long get() = start + headerSize
    }

    private fun parseTopLevelMp4Boxes(raf: RandomAccessFile, fileLen: Long): List<Mp4Box>? {
        val boxes = mutableListOf<Mp4Box>()
        var cursor = 0L
        val header8 = ByteArray(8)
        val extSize8 = ByteArray(8)
        while (cursor + 8L <= fileLen) {
            raf.seek(cursor)
            raf.readFully(header8)
            val size32 = bigEndianUInt32(header8, 0)
            val type = latin1(header8, 4, 4)
            val headerSize: Int
            val totalSize: Long
            when (size32) {
                1L -> {
                    if (cursor + 16L > fileLen) return null
                    raf.readFully(extSize8)
                    totalSize = bigEndianLong(extSize8, 0)
                    headerSize = 16
                }
                0L -> {
                    totalSize = fileLen - cursor
                    headerSize = 8
                }
                else -> {
                    totalSize = size32
                    headerSize = 8
                }
            }
            if (totalSize < headerSize.toLong() || cursor + totalSize > fileLen) return null
            val boxEnd = cursor + totalSize
            boxes.add(Mp4Box(type = type, start = cursor, end = boxEnd, headerSize = headerSize))
            cursor = boxEnd
        }
        return boxes
    }

    private fun readMp4MoovBytes(file: File): Pair<Mp4Box, ByteArray>? {
        val fileLen = file.length()
        if (fileLen < 16L) return null
        return runCatching {
            RandomAccessFile(file, "r").use { raf ->
                val topBoxes = parseTopLevelMp4Boxes(raf, fileLen) ?: return@use null
                if (topBoxes.none { it.type == "ftyp" }) return@use null
                val moovBox = topBoxes.firstOrNull { it.type == "moov" } ?: return@use null
                if (moovBox.totalSize > MAX_HEADER_BUFFER_BYTES.toLong()) return@use null
                val moovBytes = ByteArray(moovBox.totalSize.toInt())
                raf.seek(moovBox.start)
                raf.readFully(moovBytes)
                moovBox to moovBytes
            }
        }.getOrNull()
    }

    private fun writeMp4(file: File, payload: AudioTagPayload): Boolean {
        val fileLen = file.length()
        if (fileLen < 16L) return false

        val (moovBox, moovBytes) = readMp4MoovBytes(file) ?: return false
        val moovChildren = parseMp4Boxes(moovBytes, moovBox.headerSize, moovBytes.size) ?: return false
        val existingUdta = moovChildren.firstOrNull { it.type == "udta" }
        val existingDirectMeta = moovChildren.firstOrNull { it.type == "meta" }

        val udtaChildren = if (existingUdta != null) {
            parseMp4Boxes(moovBytes, existingUdta.payloadStart.toInt(), existingUdta.end.toInt()) ?: return false
        } else {
            emptyList()
        }
        val existingUdtaMeta = udtaChildren.firstOrNull { it.type == "meta" }
        val sourceMeta = existingUdtaMeta ?: existingDirectMeta
        val existingIlstItems = extractExistingMp4IlstItems(moovBytes, sourceMeta)

        val artwork = detectImage(payload.artworkBytes)
        val replacedKeys = hashSetOf<String>()
        if (payload.title.isNotBlank()) replacedKeys.add(mp4Key("\u00A9nam"))
        if (payload.artist.isNotBlank()) replacedKeys.add(mp4Key("\u00A9ART"))
        if (payload.album.isNotBlank()) replacedKeys.add(mp4Key("\u00A9alb"))
        if (payload.albumArtist.isNotBlank()) replacedKeys.add("aART")
        if (payload.genre.isNotBlank()) replacedKeys.add(mp4Key("\u00A9gen"))
        if (payload.trackNumber != null && payload.trackNumber > 0) replacedKeys.add("trkn")
        if (artwork != null) replacedKeys.add("covr")

        val ilstBody = ByteArrayOutputStream()
        for ((itemKey, rawBox) in existingIlstItems) {
            if (itemKey !in replacedKeys) {
                ilstBody.write(rawBox)
            }
        }
        if (payload.title.isNotBlank()) {
            ilstBody.write(makeMp4TextItem("\u00A9nam", payload.title))
        }
        if (payload.artist.isNotBlank()) {
            ilstBody.write(makeMp4TextItem("\u00A9ART", payload.artist))
        }
        if (payload.album.isNotBlank()) {
            ilstBody.write(makeMp4TextItem("\u00A9alb", payload.album))
        }
        if (payload.albumArtist.isNotBlank()) {
            ilstBody.write(makeMp4TextItem("aART", payload.albumArtist))
        }
        if (payload.genre.isNotBlank()) {
            ilstBody.write(makeMp4TextItem("\u00A9gen", payload.genre))
        }
        if (payload.trackNumber != null && payload.trackNumber > 0) {
            val trackPayload = byteArrayOf(
                0, 0,
                ((payload.trackNumber ushr 8) and 0xFF).toByte(),
                (payload.trackNumber and 0xFF).toByte(),
                0, 0, 0, 0,
            )
            ilstBody.write(makeMp4Box("trkn", makeMp4DataBox(0, trackPayload)))
        }
        if (artwork != null) {
            ilstBody.write(makeMp4Box("covr", makeMp4DataBox(artwork.mp4DataType, artwork.bytes)))
        }

        val hdlrPayload = byteArrayOf(
            0, 0, 0, 0, // version + flags
            0, 0, 0, 0, // pre_defined
            'm'.code.toByte(), 'd'.code.toByte(), 'i'.code.toByte(), 'r'.code.toByte(),
            'a'.code.toByte(), 'p'.code.toByte(), 'p'.code.toByte(), 'l'.code.toByte(),
            0, 0, 0, 0,
            0, 0, 0, 0,
            0, // empty name
        )
        val metaInner = ByteArrayOutputStream()
        metaInner.write(byteArrayOf(0, 0, 0, 0)) // ISO BMFF FullBox version/flags
        metaInner.write(makeMp4Box("hdlr", hdlrPayload))
        metaInner.write(makeMp4Box("ilst", ilstBody.toByteArray()))
        val newMetaBox = makeMp4Box("meta", metaInner.toByteArray())

        val udtaInner = ByteArrayOutputStream()
        for (child in udtaChildren) {
            if (child.type != "meta") {
                udtaInner.write(moovBytes, child.start.toInt(), child.totalSize.toInt())
            }
        }
        udtaInner.write(newMetaBox)
        val newUdtaBox = makeMp4Box("udta", udtaInner.toByteArray())

        val moovInner = ByteArrayOutputStream()
        for (child in moovChildren) {
            if (child.type != "udta" && child.type != "meta") {
                moovInner.write(moovBytes, child.start.toInt(), child.totalSize.toInt())
            }
        }
        moovInner.write(newUdtaBox)
        val newMoovBox = makeMp4Box("moov", moovInner.toByteArray())

        val delta = newMoovBox.size.toLong() - moovBox.totalSize
        if (delta != 0L) {
            val shiftedOk = adjustMp4ChunkOffsets(
                moovBytes = newMoovBox,
                start = 8,
                end = newMoovBox.size,
                minOffsetToShift = moovBox.end,
                delta = delta,
            )
            if (!shiftedOk) return false
        }

        return atomicReplaceStreaming(
            target = file,
            writeToTemp = { tempFile ->
                RandomAccessFile(file, "r").use { srcRaf ->
                    val srcChannel = srcRaf.channel
                    FileOutputStream(tempFile).use { fos ->
                        val dstChannel = fos.channel
                        if (moovBox.start > 0L) {
                            transferAll(srcChannel, 0L, moovBox.start, dstChannel)
                        }
                        writeAllBytes(dstChannel, newMoovBox)
                        transferAll(srcChannel, moovBox.end, fileLen - moovBox.end, dstChannel)
                        fos.fd.sync()
                    }
                }
                true
            },
            validator = { tempFile ->
                if (artwork == null) {
                    true
                } else {
                    EmbeddedArtworkExtractor.extract(tempFile, needArtwork = true, needLyrics = false).artwork != null
                }
            },
        )
    }

    private fun parseMp4Boxes(data: ByteArray, start: Int, end: Int): List<Mp4Box>? {
        val boxes = mutableListOf<Mp4Box>()
        var cursor = start.toLong()
        val endLong = end.toLong()
        while (cursor + 8L <= endLong) {
            val cInt = cursor.toInt()
            val size32 = bigEndianUInt32(data, cInt)
            val type = latin1(data, cInt + 4, 4)
            val headerSize: Int
            val totalSize: Long
            when (size32) {
                1L -> {
                    if (cursor + 16L > endLong) return null
                    totalSize = bigEndianLong(data, cInt + 8)
                    headerSize = 16
                }
                0L -> {
                    totalSize = endLong - cursor
                    headerSize = 8
                }
                else -> {
                    totalSize = size32
                    headerSize = 8
                }
            }
            if (totalSize < headerSize.toLong() || cursor + totalSize > endLong) return null
            val boxEnd = cursor + totalSize
            boxes.add(Mp4Box(type = type, start = cursor, end = boxEnd, headerSize = headerSize))
            cursor = boxEnd
        }
        return boxes
    }

    private fun extractExistingMp4IlstItems(data: ByteArray, metaBox: Mp4Box?): List<Pair<String, ByteArray>> {
        if (metaBox == null) return emptyList()
        val bodyStart = metaBox.payloadStart.toInt()
        val bodyEnd = metaBox.end.toInt()
        if (bodyEnd - bodyStart < 8) return emptyList()

        // Try FullBox (4-byte version/flags) then QuickTime direct meta.
        val childOffset = if (bodyEnd - bodyStart >= 12) {
            val fullSize = bigEndianUInt32(data, bodyStart + 4)
            val fullType = latin1(data, bodyStart + 8, 4)
            if (fullType in setOf("hdlr", "ilst", "keys", "free", "udta") &&
                (fullSize == 0L || fullSize == 1L || fullSize in 8L..(bodyEnd - bodyStart - 4L))
            ) {
                bodyStart + 4
            } else {
                bodyStart
            }
        } else {
            bodyStart
        }

        val metaChildren = parseMp4Boxes(data, childOffset, bodyEnd) ?: return emptyList()
        val ilst = metaChildren.firstOrNull { it.type == "ilst" } ?: return emptyList()
        val ilstItems = parseMp4Boxes(data, ilst.payloadStart.toInt(), ilst.end.toInt()) ?: return emptyList()
        return ilstItems.map { box -> box.type to data.copyOfRange(box.start.toInt(), box.end.toInt()) }
    }

    private fun readMp4Summary(file: File, hasArtworkHint: Boolean): EmbeddedTagSummary {
        val (moovBox, moovBytes) = readMp4MoovBytes(file) ?: return EmbeddedTagSummary(hasArtwork = hasArtworkHint)
        val moovChildren = parseMp4Boxes(moovBytes, moovBox.headerSize, moovBytes.size)
            ?: return EmbeddedTagSummary(hasArtwork = hasArtworkHint)
        val existingUdta = moovChildren.firstOrNull { it.type == "udta" }
        val existingDirectMeta = moovChildren.firstOrNull { it.type == "meta" }
        val udtaMeta = existingUdta?.let { udta ->
            parseMp4Boxes(moovBytes, udta.payloadStart.toInt(), udta.end.toInt())?.firstOrNull { it.type == "meta" }
        }
        val sourceMeta = udtaMeta ?: existingDirectMeta ?: return EmbeddedTagSummary(hasArtwork = hasArtworkHint)
        val items = extractExistingMp4IlstItems(moovBytes, sourceMeta)

        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var albumArtist: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var hasArtwork = hasArtworkHint

        val keyTitle = mp4Key("\u00A9nam")
        val keyArtist = mp4Key("\u00A9ART")
        val keyAlbum = mp4Key("\u00A9alb")
        val keyGenre = mp4Key("\u00A9gen")

        for ((itemKey, rawBox) in items) {
            val itemHeaderSize = if (rawBox.size >= 16 && bigEndianUInt32(rawBox, 0) == 1L) 16 else 8
            val childBoxes = parseMp4Boxes(rawBox, itemHeaderSize, rawBox.size) ?: continue
            val dataBox = childBoxes.firstOrNull { it.type == "data" } ?: continue
            val dataPayloadStart = dataBox.payloadStart.toInt() + 8
            val dataEnd = dataBox.end.toInt()
            if (dataPayloadStart > dataEnd) continue
            when (itemKey) {
                keyTitle -> if (title == null) title = String(rawBox, dataPayloadStart, dataEnd - dataPayloadStart, Charsets.UTF_8).trim().takeIf { it.isNotEmpty() }
                keyArtist -> if (artist == null) artist = String(rawBox, dataPayloadStart, dataEnd - dataPayloadStart, Charsets.UTF_8).trim().takeIf { it.isNotEmpty() }
                keyAlbum -> if (album == null) album = String(rawBox, dataPayloadStart, dataEnd - dataPayloadStart, Charsets.UTF_8).trim().takeIf { it.isNotEmpty() }
                "aART" -> if (albumArtist == null) albumArtist = String(rawBox, dataPayloadStart, dataEnd - dataPayloadStart, Charsets.UTF_8).trim().takeIf { it.isNotEmpty() }
                keyGenre -> if (genre == null) genre = String(rawBox, dataPayloadStart, dataEnd - dataPayloadStart, Charsets.UTF_8).trim().takeIf { it.isNotEmpty() }
                "trkn" -> if (trackNumber == null && dataEnd - dataPayloadStart >= 4) {
                    val num = ((rawBox[dataPayloadStart + 2].toInt() and 0xFF) shl 8) or
                        (rawBox[dataPayloadStart + 3].toInt() and 0xFF)
                    if (num > 0) trackNumber = num
                }
                "covr" -> hasArtwork = true
            }
        }

        return EmbeddedTagSummary(
            title = title,
            artist = artist,
            album = album,
            albumArtist = albumArtist,
            genre = genre,
            trackNumber = trackNumber,
            hasArtwork = hasArtwork,
        )
    }

    private fun adjustMp4ChunkOffsets(
        moovBytes: ByteArray,
        start: Int,
        end: Int,
        minOffsetToShift: Long,
        delta: Long,
    ): Boolean {
        var cursor = start.toLong()
        val endLong = end.toLong()
        while (cursor + 8L <= endLong) {
            val cInt = cursor.toInt()
            val size32 = bigEndianUInt32(moovBytes, cInt)
            val headerSize: Int
            val totalSize: Long
            when (size32) {
                1L -> {
                    if (cursor + 16L > endLong) return false
                    totalSize = bigEndianLong(moovBytes, cInt + 8)
                    headerSize = 16
                }
                0L -> {
                    totalSize = endLong - cursor
                    headerSize = 8
                }
                else -> {
                    totalSize = size32
                    headerSize = 8
                }
            }
            if (totalSize < headerSize.toLong() || cursor + totalSize > endLong) return false
            val boxEnd = (cursor + totalSize).toInt()
            val payloadStart = cInt + headerSize
            val type = latin1(moovBytes, cInt + 4, 4)
            when (type) {
                "trak", "mdia", "minf", "stbl" -> {
                    if (!adjustMp4ChunkOffsets(moovBytes, payloadStart, boxEnd, minOffsetToShift, delta)) {
                        return false
                    }
                }
                "stco" -> {
                    if (payloadStart + 8 <= boxEnd) {
                        val count = bigEndianInt(moovBytes, payloadStart + 4)
                        if (count < 0) return false
                        var p = payloadStart + 8
                        for (i in 0 until count) {
                            if (p + 4 > boxEnd) break
                            val oldOff = bigEndianUInt32(moovBytes, p)
                            if (oldOff >= minOffsetToShift) {
                                val nextOff = oldOff + delta
                                if (nextOff < 0L || nextOff > 0xFFFF_FFFFL) {
                                    return false
                                }
                                writeUInt32BE(moovBytes, p, nextOff)
                            }
                            p += 4
                        }
                    }
                }
                "co64" -> {
                    if (payloadStart + 8 <= boxEnd) {
                        val count = bigEndianInt(moovBytes, payloadStart + 4)
                        if (count < 0) return false
                        var p = payloadStart + 8
                        for (i in 0 until count) {
                            if (p + 8 > boxEnd) break
                            val oldOff = bigEndianLong(moovBytes, p)
                            if (oldOff >= minOffsetToShift) {
                                val nextOff = oldOff + delta
                                if (nextOff < 0L) {
                                    return false
                                }
                                writeInt64BE(moovBytes, p, nextOff)
                            }
                            p += 8
                        }
                    }
                }
            }
            cursor += totalSize
        }
        return true
    }

    private fun mp4Key(s: String): String =
        String(s.map { (it.code and 0xFF).toByte() }.toByteArray(), Charsets.ISO_8859_1)

    private fun makeMp4TextItem(typeKey: String, value: String): ByteArray =
        makeMp4BoxBytes(
            byteArrayOf(
                (typeKey[0].code and 0xFF).toByte(),
                (typeKey[1].code and 0xFF).toByte(),
                (typeKey[2].code and 0xFF).toByte(),
                (typeKey[3].code and 0xFF).toByte(),
            ),
            makeMp4DataBox(1, value.toByteArray(Charsets.UTF_8)),
        )

    private fun makeMp4DataBox(typeIndicator: Int, payload: ByteArray): ByteArray {
        val inner = ByteArrayOutputStream(8 + payload.size)
        inner.write(bigEndianIntBytes(typeIndicator))
        inner.write(byteArrayOf(0, 0, 0, 0)) // locale
        inner.write(payload)
        return makeMp4Box("data", inner.toByteArray())
    }

    private fun makeMp4Box(type: String, payload: ByteArray): ByteArray =
        makeMp4BoxBytes(type.toByteArray(Charsets.ISO_8859_1), payload)

    private fun makeMp4BoxBytes(typeBytes: ByteArray, payload: ByteArray): ByteArray {
        val total = 8 + payload.size
        val out = ByteArray(total)
        val bb = ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN)
        bb.putInt(total)
        bb.put(typeBytes, 0, 4)
        bb.put(payload)
        return out
    }

    // endregion

    // region Helpers

    private fun writeAllBytes(dst: FileChannel, bytes: ByteArray) {
        val buf = ByteBuffer.wrap(bytes)
        while (buf.hasRemaining()) {
            dst.write(buf)
        }
    }

    private fun transferAll(src: FileChannel, startOffset: Long, byteCount: Long, dst: FileChannel) {
        var pos = startOffset
        var remaining = byteCount
        while (remaining > 0L) {
            val chunk = remaining.coerceAtMost(8L * 1024L * 1024L)
            val transferred = src.transferTo(pos, chunk, dst)
            if (transferred <= 0L) {
                val buf = ByteBuffer.allocate(minOf(remaining, 64L * 1024L).toInt())
                val read = src.read(buf, pos)
                if (read <= 0) throw EOFException("Unexpected EOF during FileChannel transfer")
                buf.flip()
                while (buf.hasRemaining()) {
                    dst.write(buf)
                }
                pos += read.toLong()
                remaining -= read.toLong()
            } else {
                pos += transferred
                remaining -= transferred
            }
        }
    }

    private fun atomicReplaceStreaming(
        target: File,
        writeToTemp: (File) -> Boolean,
        validator: (File) -> Boolean,
    ): Boolean {
        val parent = target.parentFile ?: return false
        val temp = File(parent, ".${target.name}.tagtmp.${System.nanoTime()}")
        return try {
            if (!writeToTemp(temp) || !temp.exists() || temp.length() <= 0L) {
                runCatching { temp.delete() }
                return false
            }
            if (!validator(temp)) {
                runCatching { temp.delete() }
                return false
            }
            if (!temp.renameTo(target)) {
                temp.copyTo(target, overwrite = true)
                temp.delete()
            }
            true
        } catch (_: Throwable) {
            runCatching { temp.delete() }
            false
        }
    }

    private fun synchsafeInt(bytes: ByteArray, offset: Int): Int =
        ((bytes[offset].toInt() and 0x7F) shl 21) or
            ((bytes[offset + 1].toInt() and 0x7F) shl 14) or
            ((bytes[offset + 2].toInt() and 0x7F) shl 7) or
            (bytes[offset + 3].toInt() and 0x7F)

    private fun encodeSynchsafe(value: Int): ByteArray = byteArrayOf(
        ((value ushr 21) and 0x7F).toByte(),
        ((value ushr 14) and 0x7F).toByte(),
        ((value ushr 7) and 0x7F).toByte(),
        (value and 0x7F).toByte(),
    )

    private fun bigEndianInt(bytes: ByteArray, offset: Int): Int =
        ((bytes[offset].toInt() and 0xFF) shl 24) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 16) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 8) or
            (bytes[offset + 3].toInt() and 0xFF)

    private fun bigEndianUInt32(bytes: ByteArray, offset: Int): Long =
        bigEndianInt(bytes, offset).toLong() and 0xFFFF_FFFFL

    private fun bigEndianLong(bytes: ByteArray, offset: Int): Long =
        ((bytes[offset].toLong() and 0xFFL) shl 56) or
            ((bytes[offset + 1].toLong() and 0xFFL) shl 48) or
            ((bytes[offset + 2].toLong() and 0xFFL) shl 40) or
            ((bytes[offset + 3].toLong() and 0xFFL) shl 32) or
            ((bytes[offset + 4].toLong() and 0xFFL) shl 24) or
            ((bytes[offset + 5].toLong() and 0xFFL) shl 16) or
            ((bytes[offset + 6].toLong() and 0xFFL) shl 8) or
            (bytes[offset + 7].toLong() and 0xFFL)

    private fun bigEndianIntBytes(v: Int): ByteArray = byteArrayOf(
        ((v ushr 24) and 0xFF).toByte(),
        ((v ushr 16) and 0xFF).toByte(),
        ((v ushr 8) and 0xFF).toByte(),
        (v and 0xFF).toByte(),
    )

    private fun writeUInt32BE(bytes: ByteArray, offset: Int, value: Long) {
        bytes[offset] = ((value ushr 24) and 0xFFL).toByte()
        bytes[offset + 1] = ((value ushr 16) and 0xFFL).toByte()
        bytes[offset + 2] = ((value ushr 8) and 0xFFL).toByte()
        bytes[offset + 3] = (value and 0xFFL).toByte()
    }

    private fun writeInt64BE(bytes: ByteArray, offset: Int, value: Long) {
        for (i in 0 until 8) {
            bytes[offset + i] = ((value ushr (56 - i * 8)) and 0xFFL).toByte()
        }
    }

    private fun latin1(bytes: ByteArray, offset: Int, len: Int): String =
        String(bytes, offset, len, Charsets.ISO_8859_1)

    // endregion
}
