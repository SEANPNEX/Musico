package com.musico.core

import android.content.Context
import android.net.Uri
import com.musico.cloud.CloudHttpClient
import com.musico.core.EmbeddedArtworkExtractor.ByteSource
import com.musico.core.EmbeddedArtworkExtractor.ByteSourceInputStream
import com.musico.core.EmbeddedArtworkExtractor.FileChannelByteSource
import com.musico.core.EmbeddedArtworkExtractor.MAX_TAG_BYTES
import com.musico.core.EmbeddedArtworkExtractor.ReplayPrefixByteSource
import com.musico.core.EmbeddedArtworkExtractor.StreamByteSource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.InputStream
import java.nio.charset.Charset
import java.util.Base64
import java.util.TreeMap
import kotlin.math.pow

enum class AudioContainerFormat(
    val extension: String,
    val mimeType: String,
) {
    FLAC("flac", "audio/flac"),
    MP3("mp3", "audio/mpeg"),
    M4A("m4a", "audio/mp4"),
    OGG("ogg", "audio/ogg"),
    OPUS("opus", "audio/opus"),
    WAV("wav", "audio/wav"),
    AIFF("aiff", "audio/aiff"),
    CAF("caf", "audio/x-caf"),
    WEBM("webm", "audio/webm"),
    ;
}

data class ParsedAudioHeaderResult(
    val format: AudioContainerFormat? = null,
    val metadata: TrackMetadata = TrackMetadata(),
    val discoveredSize: Long? = null,
)

/**
 * Seekable HTTP Range-backed [ByteSource] with an initial 256 KB prefetch window,
 * on-demand 256 KB range reads, and a strict 4 MB per-track byte budget.
 */
internal class HttpRangeByteSource(
    private val url: String,
    private val headers: Map<String, String> = emptyMap(),
    initialTotalSize: Long? = null,
    val maxBudgetBytes: Long = DEFAULT_MAX_BUDGET_BYTES,
    private val initialWindowBytes: Int = DEFAULT_INITIAL_WINDOW_BYTES,
    private val chunkSizeBytes: Int = DEFAULT_CHUNK_BYTES,
    private val rangeFetcher: (start: Long, endInclusive: Long) -> RangeFetchResult,
) : ByteSource {

    internal data class RangeFetchResult(
        val statusCode: Int,
        val bytes: ByteArray,
        val contentRangeStart: Long? = null,
        val contentRangeTotal: Long? = null,
    )

    private val chunks = TreeMap<Long, ByteArray>()
    private var pos: Long = 0L
    private var knownSize: Long? = initialTotalSize?.takeIf { it > 0L }
    private var initialized: Boolean = false
    private var serverSupportsRanges: Boolean = true
    var bytesFetched: Long = 0L
        private set
    var requestCount: Int = 0
        private set

    private fun ensureInitialized() {
        if (initialized) return
        initialized = true
        val initialLen = knownSize?.let { minOf(it, initialWindowBytes.toLong()).toInt() } ?: initialWindowBytes
        if (initialLen > 0) {
            fetchAndCache(0L, initialLen)
        }
    }

    private fun fetchAndCache(start: Long, desiredBytes: Int): Boolean {
        if (start < 0L || desiredBytes <= 0) return false
        knownSize?.let { total ->
            if (start >= total) return false
        }
        if (!serverSupportsRanges && chunks.isNotEmpty()) return false

        val remainingBudget = maxBudgetBytes - bytesFetched
        if (remainingBudget <= 0L) return false

        val cappedLen = minOf(desiredBytes.toLong(), remainingBudget)
        val endInclusive = knownSize?.let { total ->
            minOf(start + cappedLen - 1L, total - 1L)
        } ?: (start + cappedLen - 1L)
        if (endInclusive < start) return false

        requestCount += 1
        val result = runCatching { rangeFetcher(start, endInclusive) }.getOrNull() ?: return false
        if (result.statusCode !in 200..299) {
            return false
        }
        result.contentRangeTotal?.takeIf { it > 0L }?.let { total ->
            knownSize = total
        }

        if (result.statusCode == 200) {
            serverSupportsRanges = false
            val body = if (result.bytes.size.toLong() > maxBudgetBytes) {
                result.bytes.copyOf(maxBudgetBytes.toInt())
            } else {
                result.bytes
            }
            bytesFetched += body.size.toLong()
            if (knownSize == null && result.bytes.isNotEmpty()) {
                knownSize = result.bytes.size.toLong()
            }
            if (body.isNotEmpty()) {
                chunks[0L] = body
                return true
            }
            return false
        }

        if (result.bytes.isEmpty()) return false
        val actualStart = result.contentRangeStart ?: start
        bytesFetched += result.bytes.size.toLong()
        chunks[actualStart] = result.bytes
        return true
    }

    private fun findChunkContaining(offset: Long): Pair<Long, ByteArray>? {
        val floor = chunks.floorEntry(offset)
        if (floor != null) {
            val start = floor.key
            val data = floor.value
            if (offset < start + data.size.toLong()) {
                return start to data
            }
        }
        return null
    }

    override fun readExact(count: Int): ByteArray? {
        if (count == 0) return ByteArray(0)
        if (count < 0) return null
        ensureInitialized()
        val out = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val chunk = findChunkContaining(pos) ?: run {
                val needed = count - offset
                val fetchLen = maxOf(needed, chunkSizeBytes)
                if (!fetchAndCache(pos, fetchLen)) {
                    return null
                }
                findChunkContaining(pos) ?: return null
            }
            val inChunkOffset = (pos - chunk.first).toInt()
            val avail = (chunk.second.size - inChunkOffset).coerceAtMost(count - offset)
            if (avail <= 0) return null
            System.arraycopy(chunk.second, inChunkOffset, out, offset, avail)
            offset += avail
            pos += avail.toLong()
        }
        return out
    }

    override fun readAvailable(maxCount: Int): ByteArray {
        if (maxCount <= 0) return ByteArray(0)
        ensureInitialized()
        val out = ByteArray(maxCount)
        var offset = 0
        while (offset < maxCount) {
            var chunk = findChunkContaining(pos)
            if (chunk == null) {
                val needed = maxCount - offset
                val fetchLen = maxOf(needed, chunkSizeBytes)
                if (!fetchAndCache(pos, fetchLen)) {
                    break
                }
                chunk = findChunkContaining(pos) ?: break
            }
            val inChunkOffset = (pos - chunk.first).toInt()
            val avail = (chunk.second.size - inChunkOffset).coerceAtMost(maxCount - offset)
            if (avail <= 0) break
            System.arraycopy(chunk.second, inChunkOffset, out, offset, avail)
            offset += avail
            pos += avail.toLong()
        }
        return if (offset == out.size) out else out.copyOf(offset)
    }

    override fun skipExact(count: Long): Boolean {
        if (count == 0L) return true
        if (count < 0L) return false
        val target = pos + count
        if (target < pos) return false
        return seek(target)
    }

    override fun position(): Long = pos

    override fun seek(pos: Long): Boolean {
        if (pos < 0L) return false
        ensureInitialized()
        val total = knownSize
        if (total != null && pos > total) return false
        this.pos = pos
        return true
    }

    override fun size(): Long? {
        ensureInitialized()
        return knownSize
    }

    override fun close() {
        chunks.clear()
    }

    companion object {
        const val DEFAULT_INITIAL_WINDOW_BYTES = 256 * 1024
        const val DEFAULT_CHUNK_BYTES = 256 * 1024
        const val DEFAULT_MAX_BUDGET_BYTES = 4L * 1024L * 1024L

        fun fromHttpClient(
            httpClient: CloudHttpClient,
            url: String,
            headers: Map<String, String> = emptyMap(),
            totalSize: Long? = null,
            maxBudgetBytes: Long = DEFAULT_MAX_BUDGET_BYTES,
        ): HttpRangeByteSource {
            val cleanHeaders = headers.filterKeys { !it.equals("Range", ignoreCase = true) }
            return HttpRangeByteSource(
                url = url,
                headers = cleanHeaders,
                initialTotalSize = totalSize,
                maxBudgetBytes = maxBudgetBytes,
            ) { start, endInclusive ->
                val reqHeaders = cleanHeaders + ("Range" to "bytes=$start-$endInclusive")
                val resp = runBlocking {
                    httpClient.getRange(
                        url = url,
                        headers = reqHeaders,
                        maxBytes = maxBudgetBytes.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                    )
                }
                val contentRange = resp.headers.entries
                    .firstOrNull { it.key.equals("Content-Range", ignoreCase = true) }
                    ?.value
                    ?.firstOrNull()
                val parsedRange = parseContentRange(contentRange)
                val fallbackTotal = if (parsedRange?.second == null && resp.statusCode == 200) {
                    resp.headers.entries
                        .firstOrNull { it.key.equals("Content-Length", ignoreCase = true) }
                        ?.value
                        ?.firstOrNull()
                        ?.trim()
                        ?.toLongOrNull()
                        ?.takeIf { it > 0L }
                } else {
                    null
                }
                RangeFetchResult(
                    statusCode = resp.statusCode,
                    bytes = resp.bodyBytes,
                    contentRangeStart = parsedRange?.first,
                    contentRangeTotal = parsedRange?.second ?: fallbackTotal,
                )
            }
        }

        internal fun parseContentRange(header: String?): Pair<Long?, Long?>? {
            if (header.isNullOrBlank()) return null
            val trimmed = header.trim()
            val spaceIdx = trimmed.indexOf(' ')
            val spec = if (spaceIdx >= 0) trimmed.substring(spaceIdx + 1).trim() else trimmed
            val slashIdx = spec.lastIndexOf('/')
            if (slashIdx < 0) return null
            val rangePart = spec.substring(0, slashIdx).trim()
            val totalPart = spec.substring(slashIdx + 1).trim()
            val start = rangePart.substringBefore('-').trim().toLongOrNull()?.takeIf { it >= 0L }
            val total = if (totalPart == "*") null else totalPart.toLongOrNull()?.takeIf { it > 0L }
            return start to total
        }
    }
}

/**
 * Magic-byte container format sniffer and seekable audio header metadata parser.
 * Never trusts filename extensions.
 */
object AudioHeaderParser {
    private const val PICTURE_TYPE_FRONT_COVER = 3

    private val MPEG_V1_L1_BITRATES = intArrayOf(0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0)
    private val MPEG_V1_L2_BITRATES = intArrayOf(0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0)
    private val MPEG_V1_L3_BITRATES = intArrayOf(0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0)
    private val MPEG_V2_L1_BITRATES = intArrayOf(0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0)
    private val MPEG_V2_L23_BITRATES = intArrayOf(0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0)

    private val MPEG_V1_RATES = intArrayOf(44100, 48000, 32000, 0)
    private val MPEG_V2_RATES = intArrayOf(22050, 24000, 16000, 0)
    private val MPEG_V25_RATES = intArrayOf(11025, 12000, 8000, 0)

    private val ID3V1_GENRES = listOf(
        "Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop",
        "Jazz", "Metal", "New Age", "Oldies", "Other", "Pop", "R&B", "Rap", "Reggae", "Rock",
        "Techno", "Industrial", "Alternative", "Ska", "Death Metal", "Pranks", "Soundtrack",
        "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance",
        "Classical", "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise",
        "Alternative Rock", "Bass", "Soul", "Punk", "Space", "Meditative", "Instrumental Pop",
        "Instrumental Rock", "Ethnic", "Gothic", "Darkwave", "Techno-Industrial", "Electronic",
        "Pop-Folk", "Eurodance", "Dream", "Southern Rock", "Comedy", "Cult", "Gangsta",
        "Top 40", "Christian Rap", "Pop/Funk", "Jungle", "Native US", "Cabaret", "New Wave",
        "Psychedelic", "Rave", "Showtunes", "Trailer", "Lo-Fi", "Tribal", "Acid Punk",
        "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll", "Hard Rock",
        "Folk", "Folk-Rock", "National Folk", "Swing", "Fast Fusion", "Bebop", "Latin",
        "Revival", "Celtic", "Bluegrass", "Avantgarde", "Gothic Rock", "Progressive Rock",
        "Psychedelic Rock", "Symphonic Rock", "Slow Rock", "Big Band", "Chorus",
        "Easy Listening", "Acoustic", "Humour", "Speech", "Chanson", "Opera", "Chamber Music",
        "Sonata", "Symphony", "Booty Bass", "Primus", "Porn Groove", "Satire", "Slow Jam",
        "Club", "Tango", "Samba", "Folklore", "Ballad", "Power Ballad", "Rhythmic Soul",
        "Freestyle", "Duet", "Punk Rock", "Drum Solo", "A Cappella", "Euro-House", "Dance Hall",
        "Goa", "Drum & Bass", "Club-House", "Hardcore Techno", "Terror", "Indie", "BritPop",
        "Negerpunk", "Polsk Punk", "Beat", "Christian Gangsta Rap", "Heavy Metal", "Black Metal",
        "Crossover", "Contemporary Christian", "Christian Rock", "Merengue", "Salsa",
        "Thrash Metal", "Anime", "Jpop", "Synthpop", "Abstract", "Art Rock", "Baroque",
        "Bhangra", "Big Beat", "Breakbeat", "Chillout", "Downtempo", "Dub", "EBM", "Eclectic",
        "Electro", "Electroclash", "Emo", "Experimental", "Garage", "Global", "IDM", "Illbient",
        "Industro-Goth", "Jam Band", "Krautrock", "Leftfield", "Lounge", "Math Rock",
        "New Romantic", "Nu-Breakz", "Post-Punk", "Post-Rock", "Psytrance", "Shoegaze",
        "Space Rock", "Trop Rock", "World Music", "Neoclassical", "Audiobook", "Audio Theatre",
        "Neue Deutsche Welle", "Podcast", "Indie-Rock", "G-Funk", "Dubstep", "Garage Rock",
        "Psybient",
    )

    fun sniffFormat(bytes: ByteArray): AudioContainerFormat? {
        if (bytes.size < 4) return null
        return ByteArrayByteSource(bytes).use {
            sniffFormat(it)
        }
    }

    fun sniffFormat(file: File): AudioContainerFormat? {
        if (!file.exists() || !file.isFile || file.length() < 4L) return null
        val fis = runCatching { FileInputStream(file) }.getOrNull() ?: return null
        return FileChannelByteSource(fis.channel) { runCatching { fis.close() } }.use {
            sniffFormat(it)
        }
    }

    internal fun sniffFormat(rawSource: ByteSource): AudioContainerFormat? {
        val header = rawSource.readAvailable(128)
        if (header.size < 4) return null

        val format = sniffFromPrefixBytes(header)
        if (format == AudioContainerFormat.MP3 && header.size >= 10 &&
            header[0] == 0x49.toByte() && header[1] == 0x44.toByte() && header[2] == 0x33.toByte()
        ) {
            val major = header[3].toInt() and 0xFF
            val flags = header[5].toInt() and 0xFF
            val tagSize = synchsafeInt(header, 6)
            val footer = if (major == 4 && (flags and 0x10) != 0) 10L else 0L
            val afterId3 = 10L + tagSize.toLong() + footer
            if (tagSize >= 0 && rawSource.seek(afterId3)) {
                val postId3 = rawSource.readAvailable(4)
                if (postId3.size == 4 && ascii(postId3, 0, 4) == "fLaC") {
                    rawSource.seek(0L)
                    return AudioContainerFormat.FLAC
                }
            }
        }
        rawSource.seek(0L)
        return format
    }

    private fun sniffFromPrefixBytes(bytes: ByteArray): AudioContainerFormat? {
        if (bytes.size < 4) return null
        if (ascii(bytes, 0, 4) == "fLaC") return AudioContainerFormat.FLAC
        if (bytes[0] == 0x49.toByte() && bytes[1] == 0x44.toByte() && bytes[2] == 0x33.toByte()) {
            // Check inline in case whole ID3+fLaC fits in prefix buffer
            if (bytes.size >= 10) {
                val major = bytes[3].toInt() and 0xFF
                val flags = bytes[5].toInt() and 0xFF
                val tagSize = synchsafeInt(bytes, 6)
                val footer = if (major == 4 && (flags and 0x10) != 0) 10 else 0
                val after = 10 + tagSize + footer
                if (tagSize >= 0 && after + 4 <= bytes.size && ascii(bytes, after, 4) == "fLaC") {
                    return AudioContainerFormat.FLAC
                }
            }
            return AudioContainerFormat.MP3
        }
        if (bytes.size >= 8 && ascii(bytes, 4, 4) in EmbeddedArtworkExtractor.MP4_TOP_CONTAINERS) {
            if (ascii(bytes, 4, 4) == "ftyp" && bytes.size >= 12 &&
                ascii(bytes, 8, 4) in EmbeddedArtworkExtractor.HEIF_BRANDS
            ) {
                return null
            }
            return AudioContainerFormat.M4A
        }
        if (ascii(bytes, 0, 4) == "OggS") {
            return detectOggOrOpus(bytes)
        }
        if (bytes.size >= 12 && ascii(bytes, 0, 4) == "RIFF" && ascii(bytes, 8, 4) == "WAVE") {
            return AudioContainerFormat.WAV
        }
        if (bytes.size >= 12 && ascii(bytes, 0, 4) == "FORM" &&
            (ascii(bytes, 8, 4) == "AIFF" || ascii(bytes, 8, 4) == "AIFC")
        ) {
            return AudioContainerFormat.AIFF
        }
        if (ascii(bytes, 0, 4) == "caff") {
            return AudioContainerFormat.CAF
        }
        if (bytes[0] == 0x1A.toByte() && bytes[1] == 0x45.toByte() &&
            bytes[2] == 0xDF.toByte() && bytes[3] == 0xA3.toByte()
        ) {
            return AudioContainerFormat.WEBM
        }
        if (parseMpegFrameHeader(bytes, 0) != null) {
            return AudioContainerFormat.MP3
        }
        return null
    }

    private fun detectOggOrOpus(bytes: ByteArray): AudioContainerFormat {
        if (bytes.size >= 27) {
            val numSegs = bytes[26].toInt() and 0xFF
            val payloadOffset = 27 + numSegs
            if (payloadOffset + 8 <= bytes.size && ascii(bytes, payloadOffset, 8) == "OpusHead") {
                return AudioContainerFormat.OPUS
            }
        }
        if (asciiIndexOf(bytes, "OpusHead") >= 0) {
            return AudioContainerFormat.OPUS
        }
        return AudioContainerFormat.OGG
    }

    suspend fun parseRemote(
        httpClient: CloudHttpClient,
        url: String,
        headers: Map<String, String> = emptyMap(),
        knownSize: Long? = null,
    ): ParsedAudioHeaderResult = withContext(Dispatchers.IO) {
        HttpRangeByteSource.fromHttpClient(
            httpClient = httpClient,
            url = url,
            headers = headers,
            totalSize = knownSize,
        ).use { source ->
            val result = parse(source)
            result.copy(discoveredSize = source.size() ?: knownSize)
        }
    }

    fun parse(file: File): ParsedAudioHeaderResult {
        if (!file.exists() || !file.isFile || file.length() < 4L) return ParsedAudioHeaderResult()
        val fis = runCatching { FileInputStream(file) }.getOrNull() ?: return ParsedAudioHeaderResult()
        return FileChannelByteSource(fis.channel) { runCatching { fis.close() } }.use { source ->
            parse(source)
        }
    }

    fun parse(context: Context, uri: Uri): ParsedAudioHeaderResult {
        val source = EmbeddedArtworkExtractor.openByteSource(context, uri) ?: return ParsedAudioHeaderResult()
        return source.use { parse(it) }
    }

    fun parse(bytes: ByteArray): ParsedAudioHeaderResult {
        if (bytes.size < 4) return ParsedAudioHeaderResult()
        return ByteArrayByteSource(bytes).use { source ->
            parse(source)
        }
    }

    internal fun parse(rawSource: ByteSource): ParsedAudioHeaderResult {
        val header = rawSource.readAvailable(128)
        if (header.size < 4) return ParsedAudioHeaderResult()

        val isSeekable = rawSource.seek(0L)
        val source: ByteSource = if (isSeekable) {
            rawSource
        } else {
            ReplayPrefixByteSource(header, rawSource)
        }

        val format = if (isSeekable) {
            val detected = sniffFormat(source)
            source.seek(0L)
            detected
        } else {
            sniffFromPrefixBytes(header)
        } ?: return ParsedAudioHeaderResult(
            format = null,
            metadata = TrackMetadata(),
            discoveredSize = source.size(),
        )

        val metadata = when (format) {
            AudioContainerFormat.FLAC -> parseFlac(source)
            AudioContainerFormat.MP3 -> parseMp3(source)
            AudioContainerFormat.M4A -> parseMp4(source)
            AudioContainerFormat.OGG, AudioContainerFormat.OPUS -> parseOggOrOpus(source)
            AudioContainerFormat.WAV -> parseWav(source)
            AudioContainerFormat.AIFF -> parseAiff(source)
            AudioContainerFormat.CAF -> parseCaf(source)
            AudioContainerFormat.WEBM -> TrackMetadata()
        }

        return ParsedAudioHeaderResult(
            format = format,
            metadata = metadata,
            discoveredSize = source.size(),
        )
    }

    // region FLAC

    private fun parseFlac(source: ByteSource): TrackMetadata {
        val peek = source.readAvailable(4)
        var id3Meta: TrackMetadata? = null
        if (peek.size >= 3 && peek[0] == 0x49.toByte() && peek[1] == 0x44.toByte() && peek[2] == 0x33.toByte()) {
            source.seek(0L)
            id3Meta = parseId3v2Stream(ByteSourceInputStream(source))?.first
            val flacMagic = source.readExact(4) ?: return id3Meta ?: TrackMetadata()
            if (ascii(flacMagic, 0, 4) != "fLaC") return id3Meta ?: TrackMetadata()
        } else if (ascii(peek, 0, 4) != "fLaC") {
            return TrackMetadata()
        }

        var durationSec = 0.0
        val comments = LinkedHashMap<String, String>()
        val commentPictures = mutableListOf<Pair<Int, ByteArray>>()
        var picture: ByteArray? = null
        var hasFrontCover = false

        while (true) {
            val blockHeader = source.readExact(4) ?: break
            val b0 = blockHeader[0].toInt() and 0xFF
            val isLast = (b0 and 0x80) != 0
            val type = b0 and 0x7F
            val length = ((blockHeader[1].toInt() and 0xFF) shl 16) or
                ((blockHeader[2].toInt() and 0xFF) shl 8) or
                (blockHeader[3].toInt() and 0xFF)
            if (length < 0 || length > MAX_TAG_BYTES) break

            when (type) {
                0 -> { // STREAMINFO
                    if (length >= 18) {
                        val si = source.readExact(length) ?: break
                        val sampleRate = ((si[10].toInt() and 0xFF) shl 12) or
                            ((si[11].toInt() and 0xFF) shl 4) or
                            ((si[12].toInt() and 0xFF) ushr 4)
                        val totalSamples = ((si[13].toLong() and 0x0FL) shl 32) or
                            ((si[14].toLong() and 0xFFL) shl 24) or
                            ((si[15].toLong() and 0xFFL) shl 16) or
                            ((si[16].toLong() and 0xFFL) shl 8) or
                            (si[17].toLong() and 0xFFL)
                        if (sampleRate > 0 && totalSamples > 0L) {
                            durationSec = totalSamples.toDouble() / sampleRate.toDouble()
                        }
                    } else if (!source.skipExact(length.toLong())) {
                        break
                    }
                }

                4 -> { // VORBIS_COMMENT
                    val body = source.readExact(length) ?: break
                    parseVorbisCommentsPayload(body, comments, commentPictures)
                }

                6 -> { // PICTURE
                    if (!hasFrontCover) {
                        val body = source.readExact(length) ?: break
                        val pic = FlacTags.parsePicture(body)
                        if (pic != null) {
                            val valid = EmbeddedArtworkExtractor.normalizeImageBytes(pic.second)
                            if (valid != null && (picture == null || pic.first == PICTURE_TYPE_FRONT_COVER)) {
                                picture = valid
                                if (pic.first == PICTURE_TYPE_FRONT_COVER) {
                                    hasFrontCover = true
                                }
                            }
                        }
                    } else if (!source.skipExact(length.toLong())) {
                        break
                    }
                }

                else -> {
                    if (!source.skipExact(length.toLong())) break
                }
            }
            if (isLast) break
        }

        if (picture == null && commentPictures.isNotEmpty()) {
            picture = commentPictures.firstOrNull { it.first == PICTURE_TYPE_FRONT_COVER }?.second
                ?: commentPictures.firstOrNull()?.second
        }

        fun c(vararg keys: String): String? = keys.firstNotNullOfOrNull { cleanText(comments[it]) }

        return TrackMetadata(
            title = c("TITLE") ?: id3Meta?.title,
            artist = c("ARTIST") ?: id3Meta?.artist,
            album = c("ALBUM") ?: id3Meta?.album,
            albumArtist = c("ALBUMARTIST", "ALBUM ARTIST") ?: id3Meta?.albumArtist,
            genre = c("GENRE") ?: id3Meta?.genre,
            trackNumber = parseTrackOrDiscNumber(c("TRACKNUMBER")) ?: id3Meta?.trackNumber,
            discNumber = parseTrackOrDiscNumber(c("DISCNUMBER")) ?: id3Meta?.discNumber,
            durationSec = if (durationSec > 0.0) durationSec else (id3Meta?.durationSec ?: 0.0),
            artwork = picture ?: id3Meta?.artwork,
            lyrics = c("LYRICS", "UNSYNCEDLYRICS") ?: id3Meta?.lyrics,
        )
    }

    // endregion

    // region MP3 & ID3v2 / ID3v1

    private data class MpegFrameInfo(
        val bitrateKbps: Int,
        val sampleRate: Int,
        val samplesPerFrame: Int,
        val frameSize: Int,
        val isMono: Boolean,
        val isMpeg1: Boolean,
    )

    private fun parseMp3(source: ByteSource): TrackMetadata {
        var meta = TrackMetadata()
        val head3 = source.readAvailable(3)
        source.seek(0L)

        var audioStartOffset = 0L
        if (head3.size == 3 && ascii(head3, 0, 3) == "ID3") {
            val id3Result = parseId3v2Stream(ByteSourceInputStream(source))
            if (id3Result != null) {
                meta = id3Result.first
                audioStartOffset = source.position()
            }
        }

        val mpegDuration = parseMpegDuration(source, audioStartOffset)
        val resolvedDuration = when {
            mpegDuration > 0.0 -> mpegDuration
            meta.durationSec > 0.0 -> meta.durationSec
            else -> 0.0
        }
        meta = meta.copy(durationSec = resolvedDuration)

        val totalSize = source.size()
        if (totalSize != null && totalSize >= 128L &&
            (meta.title == null || meta.artist == null || meta.album == null || meta.genre == null) &&
            source.seek(totalSize - 128L)
        ) {
            val v1 = source.readExact(128)
            if (v1 != null && ascii(v1, 0, 3) == "TAG") {
                val tTitle = cleanText(String(v1, 3, 30, Charsets.ISO_8859_1).substringBefore('\u0000'))
                val tArtist = cleanText(String(v1, 33, 30, Charsets.ISO_8859_1).substringBefore('\u0000'))
                val tAlbum = cleanText(String(v1, 63, 30, Charsets.ISO_8859_1).substringBefore('\u0000'))
                val genreIdx = v1[127].toInt() and 0xFF
                val tGenre = ID3V1_GENRES.getOrNull(genreIdx)
                val tTrack = if (v1[125] == 0.toByte() && v1[126] != 0.toByte()) {
                    (v1[126].toInt() and 0xFF).takeIf { it > 0 }
                } else {
                    null
                }
                meta = meta.copy(
                    title = meta.title ?: tTitle,
                    artist = meta.artist ?: tArtist,
                    album = meta.album ?: tAlbum,
                    genre = meta.genre ?: tGenre,
                    trackNumber = meta.trackNumber ?: tTrack,
                )
            }
        }
        return meta
    }

    private fun parseMpegDuration(source: ByteSource, audioStartOffset: Long): Double {
        if (!source.seek(audioStartOffset)) return 0.0
        val scanBuf = source.readAvailable(32 * 1024)
        if (scanBuf.size < 4) return 0.0

        var frameOffset = -1
        var frameInfo: MpegFrameInfo? = null
        var i = 0
        while (i + 4 <= scanBuf.size) {
            val candidate = parseMpegFrameHeader(scanBuf, i)
            if (candidate != null) {
                val nextIdx = i + candidate.frameSize
                if (nextIdx + 4 <= scanBuf.size) {
                    if (parseMpegFrameHeader(scanBuf, nextIdx) != null) {
                        frameOffset = i
                        frameInfo = candidate
                        break
                    }
                } else {
                    frameOffset = i
                    frameInfo = candidate
                    break
                }
            }
            i++
        }
        if (frameOffset < 0 || frameInfo == null) return 0.0

        // Check Xing / Info VBR header
        val xingRelOffset = when {
            frameInfo.isMpeg1 && !frameInfo.isMono -> 36
            frameInfo.isMpeg1 && frameInfo.isMono -> 21
            !frameInfo.isMpeg1 && !frameInfo.isMono -> 21
            else -> 13
        }
        val xingAbs = frameOffset + xingRelOffset
        if (xingAbs + 12 <= scanBuf.size) {
            val tag = ascii(scanBuf, xingAbs, 4)
            if (tag == "Xing" || tag == "Info") {
                val flags = bigEndianInt(scanBuf, xingAbs + 4)
                if ((flags and 0x01) != 0) {
                    val frameCount = bigEndianUInt32(scanBuf, xingAbs + 8)
                    if (frameCount > 0L && frameInfo.sampleRate > 0) {
                        return (frameCount.toDouble() * frameInfo.samplesPerFrame.toDouble()) / frameInfo.sampleRate.toDouble()
                    }
                }
            }
        }

        // Check VBRI VBR header
        val vbriAbs = frameOffset + 36
        if (vbriAbs + 18 <= scanBuf.size && ascii(scanBuf, vbriAbs, 4) == "VBRI") {
            val frameCount = bigEndianUInt32(scanBuf, vbriAbs + 14)
            if (frameCount > 0L && frameInfo.sampleRate > 0) {
                return (frameCount.toDouble() * frameInfo.samplesPerFrame.toDouble()) / frameInfo.sampleRate.toDouble()
            }
        }

        // CBR fallback using total file size
        val totalSize = source.size() ?: return 0.0
        val audioBytes = (totalSize - (audioStartOffset + frameOffset)).coerceAtLeast(0L)
        if (audioBytes <= 0L || frameInfo.bitrateKbps <= 0) return 0.0
        return (audioBytes.toDouble() * 8.0) / (frameInfo.bitrateKbps.toDouble() * 1000.0)
    }

    private fun parseMpegFrameHeader(buf: ByteArray, offset: Int): MpegFrameInfo? {
        if (offset < 0 || offset + 4 > buf.size) return null
        val b0 = buf[offset].toInt() and 0xFF
        val b1 = buf[offset + 1].toInt() and 0xFF
        val b2 = buf[offset + 2].toInt() and 0xFF
        val b3 = buf[offset + 3].toInt() and 0xFF

        if (b0 != 0xFF || (b1 and 0xE0) != 0xE0) return null
        val versionBits = (b1 ushr 3) and 0x03
        val layerBits = (b1 ushr 1) and 0x03
        val bitrateIdx = (b2 ushr 4) and 0x0F
        val sampleRateIdx = (b2 ushr 2) and 0x03
        val padding = (b2 ushr 1) and 0x01
        val channelMode = (b3 ushr 6) and 0x03

        if (versionBits == 1 || layerBits == 0 || bitrateIdx == 0 || bitrateIdx == 15 || sampleRateIdx == 3) {
            return null
        }

        val isMpeg1 = versionBits == 3
        val sampleRate = when (versionBits) {
            3 -> MPEG_V1_RATES[sampleRateIdx]
            2 -> MPEG_V2_RATES[sampleRateIdx]
            0 -> MPEG_V25_RATES[sampleRateIdx]
            else -> 0
        }
        if (sampleRate <= 0) return null

        val bitrateKbps = if (isMpeg1) {
            when (layerBits) {
                3 -> MPEG_V1_L1_BITRATES[bitrateIdx]
                2 -> MPEG_V1_L2_BITRATES[bitrateIdx]
                1 -> MPEG_V1_L3_BITRATES[bitrateIdx]
                else -> 0
            }
        } else {
            when (layerBits) {
                3 -> MPEG_V2_L1_BITRATES[bitrateIdx]
                2, 1 -> MPEG_V2_L23_BITRATES[bitrateIdx]
                else -> 0
            }
        }
        if (bitrateKbps <= 0) return null

        val samplesPerFrame = when {
            layerBits == 3 -> 384
            isMpeg1 -> 1152
            layerBits == 2 -> 1152
            else -> 576
        }
        val frameSize = if (layerBits == 3) {
            ((12 * bitrateKbps * 1000 / sampleRate) + padding) * 4
        } else {
            (samplesPerFrame / 8) * bitrateKbps * 1000 / sampleRate + padding
        }
        if (frameSize < 4) return null

        return MpegFrameInfo(
            bitrateKbps = bitrateKbps,
            sampleRate = sampleRate,
            samplesPerFrame = samplesPerFrame,
            frameSize = frameSize,
            isMono = channelMode == 3,
            isMpeg1 = isMpeg1,
        )
    }

    internal fun parseId3v2Stream(input: InputStream): Pair<TrackMetadata, Boolean>? {
        val header = readExactStream(input, 10) ?: return null
        if (header[0] != 0x49.toByte() || header[1] != 0x44.toByte() || header[2] != 0x33.toByte()) {
            return null
        }
        val majorVersion = header[3].toInt() and 0xFF
        if (majorVersion !in 2..4) return null
        val flags = header[5].toInt() and 0xFF
        val tagSize = synchsafeInt(header, 6)
        if (tagSize <= 0 || tagSize > MAX_TAG_BYTES) return TrackMetadata() to false

        var tagBytes = readExactStream(input, tagSize) ?: return TrackMetadata() to false
        if (majorVersion == 4 && (flags and 0x10) != 0) {
            readExactStream(input, 10)
        }
        val tagUnsync = (flags and 0x80) != 0
        if (majorVersion < 4 && tagUnsync) {
            tagBytes = removeUnsync(tagBytes)
        }

        var pos = 0
        val tagEnd = tagBytes.size
        if ((flags and 0x40) != 0 && majorVersion >= 3 && pos + 4 <= tagEnd) {
            val extSize = if (majorVersion == 4) synchsafeInt(tagBytes, pos) else bigEndianInt(tagBytes, pos)
            if (extSize > 0) {
                val advance = if (majorVersion == 4) extSize else extSize + 4
                if (pos + advance <= tagEnd) pos += advance
            }
        }

        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var albumArtist: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var discNumber: Int? = null
        var durationSec = 0.0
        var bestArtwork: ByteArray? = null
        var bestPicType = -1
        var lyrics: String? = null

        if (majorVersion == 2) {
            while (pos + 6 <= tagEnd) {
                if (tagBytes[pos] == 0.toByte()) break
                val frameId = ascii(tagBytes, pos, 3)
                val frameSize = bigEndian24(tagBytes, pos + 3)
                pos += 6
                if (frameSize <= 0 || pos + frameSize > tagEnd) break
                when (frameId) {
                    "TT2" -> if (title == null) title = decodeId3Text(tagBytes, pos, frameSize)
                    "TP1" -> if (artist == null) artist = decodeId3Text(tagBytes, pos, frameSize)
                    "TAL" -> if (album == null) album = decodeId3Text(tagBytes, pos, frameSize)
                    "TP2" -> if (albumArtist == null) albumArtist = decodeId3Text(tagBytes, pos, frameSize)
                    "TCO" -> if (genre == null) genre = normalizeId3Genre(decodeId3Text(tagBytes, pos, frameSize))
                    "TRK" -> if (trackNumber == null) trackNumber = parseTrackOrDiscNumber(decodeId3Text(tagBytes, pos, frameSize))
                    "TPA" -> if (discNumber == null) discNumber = parseTrackOrDiscNumber(decodeId3Text(tagBytes, pos, frameSize))
                    "TLE" -> if (durationSec <= 0.0) {
                        val ms = decodeId3Text(tagBytes, pos, frameSize)?.toLongOrNull()
                        if (ms != null && ms > 0L) durationSec = ms / 1000.0
                    }
                    "ULT" -> if (lyrics == null) lyrics = decodeUsltFrame(tagBytes, pos, frameSize)
                    "PIC" -> {
                        val pic = parsePicFrame(tagBytes, pos, frameSize)
                        if (pic != null) {
                            val (picType, data) = pic
                            if (bestArtwork == null || (bestPicType != PICTURE_TYPE_FRONT_COVER && picType == PICTURE_TYPE_FRONT_COVER)) {
                                bestArtwork = data
                                bestPicType = picType
                            }
                        }
                    }
                }
                pos += frameSize
            }
        } else {
            while (pos + 10 <= tagEnd) {
                if (tagBytes[pos] == 0.toByte()) break
                val frameId = ascii(tagBytes, pos, 4)
                val frameSize = resolveFrameSize(majorVersion, tagBytes, pos + 4, pos + 10, tagEnd)
                val frameFlags = ((tagBytes[pos + 8].toInt() and 0xFF) shl 8) or (tagBytes[pos + 9].toInt() and 0xFF)
                pos += 10
                if (frameSize <= 0 || pos + frameSize > tagEnd) break

                if (isSupportedFrameFlags(majorVersion, frameFlags)) {
                    var payloadOffset = pos
                    var payloadLen = frameSize
                    var workingBytes = tagBytes
                    if (majorVersion == 4) {
                        if ((frameFlags and 0x0040) != 0 && payloadLen > 1) {
                            payloadOffset += 1
                            payloadLen -= 1
                        }
                        val frameUnsync = tagUnsync || (frameFlags and 0x0002) != 0
                        if (frameUnsync) {
                            workingBytes = removeUnsync(workingBytes, payloadOffset, payloadLen)
                            payloadOffset = 0
                            payloadLen = workingBytes.size
                        }
                        if ((frameFlags and 0x0001) != 0 && payloadLen >= 4) {
                            payloadOffset += 4
                            payloadLen -= 4
                        }
                    }

                    when (frameId) {
                        "TIT2" -> if (title == null) title = decodeId3Text(workingBytes, payloadOffset, payloadLen)
                        "TPE1" -> if (artist == null) artist = decodeId3Text(workingBytes, payloadOffset, payloadLen)
                        "TALB" -> if (album == null) album = decodeId3Text(workingBytes, payloadOffset, payloadLen)
                        "TPE2" -> if (albumArtist == null) albumArtist = decodeId3Text(workingBytes, payloadOffset, payloadLen)
                        "TCON" -> if (genre == null) genre = normalizeId3Genre(decodeId3Text(workingBytes, payloadOffset, payloadLen))
                        "TRCK" -> if (trackNumber == null) trackNumber = parseTrackOrDiscNumber(decodeId3Text(workingBytes, payloadOffset, payloadLen))
                        "TPOS" -> if (discNumber == null) discNumber = parseTrackOrDiscNumber(decodeId3Text(workingBytes, payloadOffset, payloadLen))
                        "TLEN" -> if (durationSec <= 0.0) {
                            val ms = decodeId3Text(workingBytes, payloadOffset, payloadLen)?.toLongOrNull()
                            if (ms != null && ms > 0L) durationSec = ms / 1000.0
                        }
                        "USLT" -> if (lyrics == null) lyrics = decodeUsltFrame(workingBytes, payloadOffset, payloadLen)
                        "APIC" -> {
                            val apic = parseApicFrame(workingBytes, payloadOffset, payloadLen)
                            if (apic != null) {
                                val (picType, data) = apic
                                if (bestArtwork == null || (bestPicType != PICTURE_TYPE_FRONT_COVER && picType == PICTURE_TYPE_FRONT_COVER)) {
                                    bestArtwork = data
                                    bestPicType = picType
                                }
                            }
                        }
                    }
                }
                pos += frameSize
            }
        }

        return TrackMetadata(
            title = title,
            artist = artist,
            album = album,
            albumArtist = albumArtist,
            genre = genre,
            trackNumber = trackNumber,
            discNumber = discNumber,
            durationSec = durationSec,
            artwork = bestArtwork,
            lyrics = lyrics,
        ) to true
    }

    private fun decodeId3Text(data: ByteArray, offset: Int, length: Int): String? {
        if (length < 2) return null
        val encoding = data[offset].toInt() and 0xFF
        val charset = when (encoding) {
            0 -> Charsets.ISO_8859_1
            1 -> Charsets.UTF_16
            2 -> Charsets.UTF_16BE
            3 -> Charsets.UTF_8
            else -> return null
        }
        val raw = String(data, offset + 1, length - 1, charset)
            .replace("\uFEFF", "")
            .substringBefore('\u0000')
            .trim()
        return raw.ifEmpty { null }
    }

    private fun normalizeId3Genre(raw: String?): String? {
        val clean = cleanText(raw) ?: return null
        val parenMatch = Regex("""^\((\d+)\)(.*)$""").matchEntire(clean)
        if (parenMatch != null) {
            val rest = cleanText(parenMatch.groupValues[2])
            if (rest != null) return rest
            val idx = parenMatch.groupValues[1].toIntOrNull()
            if (idx != null) return ID3V1_GENRES.getOrNull(idx) ?: clean
        }
        val bareIdx = clean.toIntOrNull()
        if (bareIdx != null) {
            return ID3V1_GENRES.getOrNull(bareIdx) ?: clean
        }
        return clean
    }

    // endregion

    // region MP4 / M4A

    private data class AtomHeader(
        val type: String,
        val payloadSize: Long,
    )

    private fun parseMp4(source: ByteSource): TrackMetadata {
        val totalSize = source.size()
        while (true) {
            if (totalSize != null && source.position() >= totalSize) break
            val atom = readNextAtomHeader(source, containerEnd = totalSize) ?: break
            val payloadSize = atom.payloadSize
            if (atom.type == "moov") {
                val moovEnd = if (payloadSize == Long.MAX_VALUE) (totalSize ?: Long.MAX_VALUE) else (source.position() + payloadSize)
                return parseMp4Moov(source, moovEnd)
            } else {
                if (payloadSize < 0L || payloadSize == Long.MAX_VALUE || !source.skipExact(payloadSize)) break
            }
        }
        return TrackMetadata()
    }

    private fun readNextAtomHeader(source: ByteSource, containerEnd: Long?): AtomHeader? {
        val atomStart = source.position()
        if (containerEnd != null && atomStart + 8L > containerEnd) return null
        val header = source.readExact(8) ?: return null
        val size32 = bigEndianUInt32(header, 0)
        val type = ascii(header, 4, 4)

        val headerSize: Long
        val totalSize: Long
        when (size32) {
            1L -> {
                if (containerEnd != null && atomStart + 16L > containerEnd) return null
                val ext = source.readExact(8) ?: return null
                totalSize = bigEndianLong(ext, 0)
                headerSize = 16L
            }

            0L -> {
                headerSize = 8L
                val end = containerEnd ?: source.size()
                totalSize = if (end != null) end - atomStart else -1L
            }

            else -> {
                totalSize = size32
                headerSize = 8L
            }
        }
        if (size32 != 0L && totalSize < headerSize) return null
        val payloadSize = if (totalSize < 0L) Long.MAX_VALUE else totalSize - headerSize
        return AtomHeader(type = type, payloadSize = payloadSize)
    }

    private fun parseMp4Moov(source: ByteSource, moovEnd: Long): TrackMetadata {
        var result = TrackMetadata()
        var durationSec = 0.0

        while (source.position() + 8L <= moovEnd) {
            val atom = readNextAtomHeader(source, containerEnd = moovEnd) ?: break
            val nextPos = if (atom.payloadSize == Long.MAX_VALUE) moovEnd else (source.position() + atom.payloadSize).coerceAtMost(moovEnd)
            when (atom.type) {
                "mvhd" -> {
                    if (atom.payloadSize in 20L..4096L) {
                        val mvhd = source.readExact(atom.payloadSize.toInt())
                        if (mvhd != null) {
                            durationSec = parseMvhdDuration(mvhd)
                        }
                    }
                }

                "udta" -> {
                    val udtaMeta = parseMp4Udta(source, nextPos)
                    result = mergeMetadata(result, udtaMeta)
                }

                "meta" -> {
                    if (atom.payloadSize in 8..MAX_TAG_BYTES) {
                        val body = source.readExact(atom.payloadSize.toInt())
                        if (body != null) {
                            result = mergeMetadata(result, parseMp4Meta(body))
                        }
                    }
                }
            }
            if (!source.seek(nextPos)) break
        }
        return if (durationSec > 0.0 && result.durationSec <= 0.0) {
            result.copy(durationSec = durationSec)
        } else {
            result
        }
    }

    private fun parseMvhdDuration(mvhd: ByteArray): Double {
        if (mvhd.isEmpty()) return 0.0
        val version = mvhd[0].toInt() and 0xFF
        return when (version) {
            0 -> {
                if (mvhd.size < 20) return 0.0
                val timescale = bigEndianUInt32(mvhd, 12)
                val duration = bigEndianUInt32(mvhd, 16)
                if (timescale > 0L && duration > 0L && duration != 0xFFFF_FFFFL) {
                    duration.toDouble() / timescale.toDouble()
                } else 0.0
            }

            1 -> {
                if (mvhd.size < 32) return 0.0
                val timescale = bigEndianUInt32(mvhd, 20)
                val duration = bigEndianLong(mvhd, 24)
                if (timescale > 0L && duration > 0L) {
                    duration.toDouble() / timescale.toDouble()
                } else 0.0
            }

            else -> 0.0
        }
    }

    private fun parseMp4Udta(source: ByteSource, udtaEnd: Long): TrackMetadata {
        var result = TrackMetadata()
        while (source.position() + 8L <= udtaEnd) {
            val atom = readNextAtomHeader(source, containerEnd = udtaEnd) ?: break
            val nextPos = if (atom.payloadSize == Long.MAX_VALUE) udtaEnd else (source.position() + atom.payloadSize).coerceAtMost(udtaEnd)
            if (atom.type == "meta" && atom.payloadSize in 8..MAX_TAG_BYTES) {
                val body = source.readExact(atom.payloadSize.toInt())
                if (body != null) {
                    result = mergeMetadata(result, parseMp4Meta(body))
                }
            }
            if (!source.seek(nextPos)) break
        }
        return result
    }

    private fun parseMp4Meta(body: ByteArray): TrackMetadata {
        var offset = detectMetaStartOffset(body)
        var result = TrackMetadata()
        while (offset + 8 <= body.size) {
            val childSize = bigEndianUInt32(body, offset)
            if (childSize < 8L || offset + childSize > body.size) break
            val childType = ascii(body, offset + 4, 4)
            if (childType == "ilst") {
                result = mergeMetadata(result, parseMp4Ilst(body, offset + 8, offset + childSize.toInt()))
            }
            offset += childSize.toInt()
        }
        return result
    }

    private fun detectMetaStartOffset(body: ByteArray): Int {
        if (body.size >= 12) {
            val fullBoxChildSize = bigEndianUInt32(body, 4)
            val fullBoxChildType = ascii(body, 8, 4)
            if (fullBoxChildType in EmbeddedArtworkExtractor.META_CHILD_ATOMS &&
                fullBoxChildSize in 8L..(body.size - 4L)
            ) {
                return 4
            }
        }
        if (body.size >= 8) {
            val directChildSize = bigEndianUInt32(body, 0)
            val directChildType = ascii(body, 4, 4)
            if (directChildType in EmbeddedArtworkExtractor.META_CHILD_ATOMS &&
                directChildSize in 8L..body.size.toLong()
            ) {
                return 0
            }
        }
        if (body.size >= 4 && body[0] == 0.toByte() && body[1] == 0.toByte() &&
            body[2] == 0.toByte() && body[3] == 0.toByte()
        ) {
            return 4
        }
        return 0
    }

    private fun parseMp4Ilst(body: ByteArray, start: Int, end: Int): TrackMetadata {
        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var albumArtist: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var discNumber: Int? = null
        var artwork: ByteArray? = null
        var lyrics: String? = null

        var offset = start
        while (offset + 8 <= end) {
            val itemSize = bigEndianUInt32(body, offset)
            if (itemSize < 8L || offset + itemSize > end) break
            val itemEnd = offset + itemSize.toInt()
            val b0 = body[offset + 4].toInt() and 0xFF
            val typeRest = ascii(body, offset + 5, 3)
            val fullType = ascii(body, offset + 4, 4)

            val dataPayload = findMp4DataAtomPayload(body, offset + 8, itemEnd)
            if (dataPayload != null) {
                val (typeIndicator, payloadStart, payloadEnd) = dataPayload
                val payloadLen = payloadEnd - payloadStart
                when {
                    b0 == 0xA9 && typeRest == "nam" -> if (title == null) title = cleanUtf8(body, payloadStart, payloadLen)
                    b0 == 0xA9 && typeRest == "ART" -> if (artist == null) artist = cleanUtf8(body, payloadStart, payloadLen)
                    b0 == 0xA9 && typeRest == "alb" -> if (album == null) album = cleanUtf8(body, payloadStart, payloadLen)
                    fullType == "aART" -> if (albumArtist == null) albumArtist = cleanUtf8(body, payloadStart, payloadLen)
                    b0 == 0xA9 && typeRest == "gen" -> if (genre == null) genre = cleanUtf8(body, payloadStart, payloadLen)
                    fullType == "gnre" -> if (genre == null && payloadLen >= 2) {
                        val idx = (((body[payloadStart].toInt() and 0xFF) shl 8) or (body[payloadStart + 1].toInt() and 0xFF)) - 1
                        genre = ID3V1_GENRES.getOrNull(idx)
                    }
                    fullType == "trkn" -> if (trackNumber == null && payloadLen >= 4) {
                        val num = ((body[payloadStart + 2].toInt() and 0xFF) shl 8) or (body[payloadStart + 3].toInt() and 0xFF)
                        if (num > 0) trackNumber = num
                    }
                    fullType == "disk" -> if (discNumber == null && payloadLen >= 4) {
                        val num = ((body[payloadStart + 2].toInt() and 0xFF) shl 8) or (body[payloadStart + 3].toInt() and 0xFF)
                        if (num > 0) discNumber = num
                    }
                    b0 == 0xA9 && typeRest == "lyr" -> if (lyrics == null && (typeIndicator == 1 || typeIndicator == 0)) {
                        lyrics = cleanUtf8(body, payloadStart, payloadLen)
                    }
                    fullType == "covr" -> if (artwork == null && payloadLen > 0) {
                        artwork = EmbeddedArtworkExtractor.normalizeImageBytes(body.copyOfRange(payloadStart, payloadEnd))
                    }
                }
            }
            offset = itemEnd
        }

        return TrackMetadata(
            title = title,
            artist = artist,
            album = album,
            albumArtist = albumArtist,
            genre = genre,
            trackNumber = trackNumber,
            discNumber = discNumber,
            artwork = artwork,
            lyrics = lyrics,
        )
    }

    private fun findMp4DataAtomPayload(body: ByteArray, start: Int, end: Int): Triple<Int, Int, Int>? {
        var child = start
        while (child + 8 <= end) {
            val dataSize = bigEndianUInt32(body, child)
            if (dataSize < 8L || child + dataSize > end) break
            if (ascii(body, child + 4, 4) == "data" && dataSize > 16L) {
                val indicator = bigEndianInt(body, child + 8)
                return Triple(indicator, child + 16, child + dataSize.toInt())
            }
            child += dataSize.toInt()
        }
        return null
    }

    // endregion

    // region Ogg Vorbis / Opus

    private fun parseOggOrOpus(source: ByteSource): TrackMetadata {
        val input = ByteSourceInputStream(source)
        var targetSerial: Int? = null
        val packetBuf = ByteArrayOutputStream()
        var completedPackets = 0

        var isOpus = false
        var sampleRate = 0
        var preSkip = 0
        var commentsMeta = TrackMetadata()
        var gotComments = false

        while (true) {
            val header = readExactStream(input, 27) ?: break
            if (ascii(header, 0, 4) != "OggS") break
            val serial = littleEndianInt(header, 14)
            val numSegments = header[26].toInt() and 0xFF
            val lacing = readExactStream(input, numSegments) ?: break
            var payloadLen = 0
            for (b in lacing) payloadLen += b.toInt() and 0xFF
            if (payloadLen < 0 || payloadLen > MAX_TAG_BYTES) break

            if (targetSerial == null) targetSerial = serial
            if (serial != targetSerial) {
                if (!skipExactStream(input, payloadLen.toLong())) break
                continue
            }

            val pagePayload = readExactStream(input, payloadLen) ?: break
            var cursor = 0
            for (segByte in lacing) {
                val segLen = segByte.toInt() and 0xFF
                if (packetBuf.size() + segLen <= MAX_TAG_BYTES) {
                    packetBuf.write(pagePayload, cursor, segLen)
                }
                cursor += segLen
                if (segLen < 255) {
                    val packet = packetBuf.toByteArray()
                    packetBuf.reset()
                    completedPackets++

                    if (completedPackets == 1) {
                        if (packet.size >= 16 && packet[0] == 0x01.toByte() && ascii(packet, 1, 6) == "vorbis") {
                            sampleRate = littleEndianInt(packet, 12)
                        } else if (packet.size >= 12 && ascii(packet, 0, 8) == "OpusHead") {
                            isOpus = true
                            sampleRate = 48000
                            preSkip = (packet[10].toInt() and 0xFF) or ((packet[11].toInt() and 0xFF) shl 8)
                        }
                    } else {
                        val parsed = parseOggCommentMetadata(packet)
                        if (parsed != null) {
                            commentsMeta = parsed
                            gotComments = true
                            break
                        }
                    }
                    if (completedPackets >= 3) break
                }
            }
            if (gotComments || completedPackets >= 3) break
        }

        var durationSec = 0.0
        val totalSize = source.size()
        if (totalSize != null && targetSerial != null && sampleRate > 0) {
            val tailStart = (totalSize - 65536L).coerceAtLeast(0L)
            if (source.seek(tailStart)) {
                val tail = source.readAvailable(65536)
                val lastGranule = findLastOggGranulePosition(tail, targetSerial)
                if (lastGranule != null && lastGranule > 0L) {
                    val effectiveSamples = if (isOpus) (lastGranule - preSkip).coerceAtLeast(0L) else lastGranule
                    durationSec = effectiveSamples.toDouble() / sampleRate.toDouble()
                }
            }
        }

        return if (durationSec > 0.0) {
            commentsMeta.copy(durationSec = durationSec)
        } else {
            commentsMeta
        }
    }

    private fun parseOggCommentMetadata(packet: ByteArray): TrackMetadata? {
        val commentOffset = when {
            packet.size >= 7 && packet[0] == 0x03.toByte() && ascii(packet, 1, 6) == "vorbis" -> 7
            packet.size >= 8 && ascii(packet, 0, 8) == "OpusTags" -> 8
            else -> return null
        }
        val body = packet.copyOfRange(commentOffset, packet.size)
        val comments = LinkedHashMap<String, String>()
        val commentPictures = mutableListOf<Pair<Int, ByteArray>>()
        parseVorbisCommentsPayload(body, comments, commentPictures)
        val picture = commentPictures.firstOrNull { it.first == PICTURE_TYPE_FRONT_COVER }?.second
            ?: commentPictures.firstOrNull()?.second
        fun c(vararg keys: String): String? = keys.firstNotNullOfOrNull { cleanText(comments[it]) }
        return TrackMetadata(
            title = c("TITLE"),
            artist = c("ARTIST"),
            album = c("ALBUM"),
            albumArtist = c("ALBUMARTIST", "ALBUM ARTIST"),
            genre = c("GENRE"),
            trackNumber = parseTrackOrDiscNumber(c("TRACKNUMBER")),
            discNumber = parseTrackOrDiscNumber(c("DISCNUMBER")),
            artwork = picture,
            lyrics = c("LYRICS", "UNSYNCEDLYRICS"),
        )
    }

    private fun findLastOggGranulePosition(tail: ByteArray, targetSerial: Int): Long? {
        var lastGranule: Long? = null
        var i = 0
        while (i + 27 <= tail.size) {
            if (tail[i] == 'O'.code.toByte() && tail[i + 1] == 'g'.code.toByte() &&
                tail[i + 2] == 'g'.code.toByte() && tail[i + 3] == 'S'.code.toByte()
            ) {
                val serial = littleEndianInt(tail, i + 14)
                if (serial == targetSerial) {
                    val granule = littleEndianLong(tail, i + 6)
                    if (granule > 0L) {
                        lastGranule = granule
                    }
                }
            }
            i++
        }
        return lastGranule
    }

    // endregion

    // region WAV & AIFF & CAF

    private fun parseWav(source: ByteSource): TrackMetadata {
        val header = source.readExact(12) ?: return TrackMetadata()
        if (ascii(header, 0, 4) != "RIFF" || ascii(header, 8, 4) != "WAVE") return TrackMetadata()

        var byteRate = 0L
        var dataSize = 0L
        var infoMeta = TrackMetadata()
        var id3Meta: TrackMetadata? = null
        val totalSize = source.size()

        while (true) {
            if (totalSize != null && source.position() + 8L > totalSize) break
            val chunkHeader = source.readExact(8) ?: break
            val id = ascii(chunkHeader, 0, 4)
            val chunkSize = littleEndianUInt32(chunkHeader, 4)
            val pad = chunkSize and 1L

            when {
                id == "fmt " && chunkSize in 16L..1024L -> {
                    val fmt = source.readExact(chunkSize.toInt()) ?: break
                    byteRate = littleEndianUInt32(fmt, 8)
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                id == "data" -> {
                    dataSize = chunkSize
                    if (chunkSize < 0L || !source.skipExact(chunkSize + pad)) break
                }

                id == "LIST" && chunkSize in 4L..MAX_TAG_BYTES.toLong() -> {
                    val listBytes = source.readExact(chunkSize.toInt()) ?: break
                    if (ascii(listBytes, 0, 4) == "INFO") {
                        infoMeta = parseRiffInfoList(listBytes, 4)
                    }
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                id.equals("id3 ", ignoreCase = true) && chunkSize in 10L..MAX_TAG_BYTES.toLong() -> {
                    val id3Bytes = source.readExact(chunkSize.toInt()) ?: break
                    id3Meta = parseId3v2Stream(ByteArrayInputStream(id3Bytes))?.first
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                else -> {
                    if (chunkSize < 0L || !source.skipExact(chunkSize + pad)) break
                }
            }
        }

        val durationSec = if (byteRate > 0L && dataSize > 0L) {
            dataSize.toDouble() / byteRate.toDouble()
        } else {
            0.0
        }
        val merged = mergeMetadata(id3Meta ?: TrackMetadata(), infoMeta)
        return if (durationSec > 0.0 && merged.durationSec <= 0.0) {
            merged.copy(durationSec = durationSec)
        } else {
            merged
        }
    }

    private fun parseRiffInfoList(bytes: ByteArray, startOffset: Int): TrackMetadata {
        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var pos = startOffset
        while (pos + 8 <= bytes.size) {
            val id = ascii(bytes, pos, 4)
            val size = littleEndianUInt32(bytes, pos + 4)
            pos += 8
            if (size < 0L || pos + size > bytes.size) break
            val text = cleanText(String(bytes, pos, size.toInt(), Charsets.UTF_8).substringBefore('\u0000'))
            when (id) {
                "INAM" -> if (title == null) title = text
                "IART" -> if (artist == null) artist = text
                "IPRD" -> if (album == null) album = text
                "IGNR" -> if (genre == null) genre = text
                "ITRK" -> if (trackNumber == null) trackNumber = parseTrackOrDiscNumber(text)
            }
            pos += size.toInt() + (size.toInt() and 1)
        }
        return TrackMetadata(
            title = title,
            artist = artist,
            album = album,
            genre = genre,
            trackNumber = trackNumber,
        )
    }

    private fun parseAiff(source: ByteSource): TrackMetadata {
        val header = source.readExact(12) ?: return TrackMetadata()
        val form = ascii(header, 8, 4)
        if (ascii(header, 0, 4) != "FORM" || (form != "AIFF" && form != "AIFC")) return TrackMetadata()

        var durationSec = 0.0
        var chunkTitle: String? = null
        var chunkArtist: String? = null
        var id3Meta: TrackMetadata? = null
        val totalSize = source.size()

        while (true) {
            if (totalSize != null && source.position() + 8L > totalSize) break
            val chunkHeader = source.readExact(8) ?: break
            val id = ascii(chunkHeader, 0, 4)
            val chunkSize = bigEndianUInt32(chunkHeader, 4)
            val pad = chunkSize and 1L

            when {
                id == "COMM" && chunkSize in 18L..4096L -> {
                    val comm = source.readExact(chunkSize.toInt()) ?: break
                    val numSampleFrames = bigEndianUInt32(comm, 2)
                    val sampleRate = parseIeee80BitFloat(comm, 8)
                    if (sampleRate > 0.0 && numSampleFrames > 0L) {
                        durationSec = numSampleFrames.toDouble() / sampleRate
                    }
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                id == "NAME" && chunkSize in 1L..MAX_TAG_BYTES.toLong() -> {
                    val b = source.readExact(chunkSize.toInt()) ?: break
                    chunkTitle = cleanText(String(b, Charsets.UTF_8).substringBefore('\u0000'))
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                id == "AUTH" && chunkSize in 1L..MAX_TAG_BYTES.toLong() -> {
                    val b = source.readExact(chunkSize.toInt()) ?: break
                    chunkArtist = cleanText(String(b, Charsets.UTF_8).substringBefore('\u0000'))
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                id.equals("id3 ", ignoreCase = true) && chunkSize in 10L..MAX_TAG_BYTES.toLong() -> {
                    val id3Bytes = source.readExact(chunkSize.toInt()) ?: break
                    id3Meta = parseId3v2Stream(ByteArrayInputStream(id3Bytes))?.first
                    if (pad == 1L && !source.skipExact(1L)) break
                }

                else -> {
                    if (chunkSize < 0L || !source.skipExact(chunkSize + pad)) break
                }
            }
        }

        val fallback = TrackMetadata(title = chunkTitle, artist = chunkArtist)
        val merged = mergeMetadata(id3Meta ?: TrackMetadata(), fallback)
        return if (durationSec > 0.0 && merged.durationSec <= 0.0) {
            merged.copy(durationSec = durationSec)
        } else {
            merged
        }
    }

    private fun parseCaf(source: ByteSource): TrackMetadata {
        val header = source.readExact(8) ?: return TrackMetadata()
        if (ascii(header, 0, 4) != "caff") return TrackMetadata()

        var title: String? = null
        var artist: String? = null
        var album: String? = null
        var genre: String? = null
        var trackNumber: Int? = null
        var sampleRate = 0.0
        var totalFrames = 0L
        val totalSize = source.size()

        while (true) {
            if (totalSize != null && source.position() + 12L > totalSize) break
            val chunkHeader = source.readExact(12) ?: break
            val type = ascii(chunkHeader, 0, 4)
            val chunkSize = bigEndianLong(chunkHeader, 4)
            if (chunkSize < 0L) break

            when {
                type == "desc" && chunkSize in 32L..1024L -> {
                    val desc = source.readExact(chunkSize.toInt()) ?: break
                    sampleRate = java.lang.Double.longBitsToDouble(bigEndianLong(desc, 0))
                }

                type == "pakt" && chunkSize in 24L..MAX_TAG_BYTES.toLong() -> {
                    val paktHead = source.readExact(24) ?: break
                    totalFrames = bigEndianLong(paktHead, 8)
                    val rem = chunkSize - 24L
                    if (rem > 0L && !source.skipExact(rem)) break
                }

                type == "info" && chunkSize in 4L..MAX_TAG_BYTES.toLong() -> {
                    val infoBytes = source.readExact(chunkSize.toInt()) ?: break
                    if (infoBytes.size >= 4) {
                        val numEntries = bigEndianInt(infoBytes, 0).coerceAtLeast(0)
                        var cursor = 4
                        for (entryIdx in 0 until numEntries) {
                            val kStart = cursor
                            while (cursor < infoBytes.size && infoBytes[cursor] != 0.toByte()) cursor++
                            if (cursor >= infoBytes.size) break
                            val k = String(infoBytes, kStart, cursor - kStart, Charsets.UTF_8).lowercase()
                            cursor++
                            val vStart = cursor
                            while (cursor < infoBytes.size && infoBytes[cursor] != 0.toByte()) cursor++
                            if (cursor > infoBytes.size) break
                            val v = cleanText(String(infoBytes, vStart, cursor - vStart, Charsets.UTF_8))
                            if (cursor < infoBytes.size) cursor++
                            when (k) {
                                "title" -> if (title == null) title = v
                                "artist" -> if (artist == null) artist = v
                                "album" -> if (album == null) album = v
                                "genre" -> if (genre == null) genre = v
                                "track number" -> if (trackNumber == null) trackNumber = parseTrackOrDiscNumber(v)
                            }
                        }
                    }
                }

                else -> {
                    if (!source.skipExact(chunkSize)) break
                }
            }
        }

        val durationSec = if (sampleRate > 0.0 && totalFrames > 0L) {
            totalFrames.toDouble() / sampleRate
        } else {
            0.0
        }
        return TrackMetadata(
            title = title,
            artist = artist,
            album = album,
            genre = genre,
            trackNumber = trackNumber,
            durationSec = durationSec,
        )
    }

    // endregion

    // region Shared Tag & Binary Helpers

    private fun parseVorbisCommentsPayload(
        body: ByteArray,
        out: MutableMap<String, String>,
        commentPictures: MutableList<Pair<Int, ByteArray>>,
    ) {
        var cursor = 0
        fun readIntLE(): Int? {
            if (cursor + 4 > body.size) return null
            val v = littleEndianInt(body, cursor)
            cursor += 4
            return v
        }

        val vendorLen = readIntLE() ?: return
        if (vendorLen < 0 || cursor + vendorLen > body.size) return
        cursor += vendorLen

        val count = readIntLE() ?: return
        if (count <= 0) return

        for (i in 0 until count) {
            val len = readIntLE() ?: break
            if (len < 0 || cursor + len > body.size) break
            val entry = String(body, cursor, len, Charsets.UTF_8)
            cursor += len
            val eq = entry.indexOf('=')
            if (eq <= 0) continue
            val key = entry.substring(0, eq).uppercase()
            val value = entry.substring(eq + 1)
            when (key) {
                "METADATA_BLOCK_PICTURE" -> {
                    val decoded = runCatching { Base64.getMimeDecoder().decode(value.trim()) }.getOrNull()
                    val parsed = decoded?.let { FlacTags.parsePicture(it) }
                    if (parsed != null) {
                        val validData = EmbeddedArtworkExtractor.normalizeImageBytes(parsed.second)
                        if (validData != null) {
                            commentPictures.add(parsed.first to validData)
                        }
                    }
                }

                "COVERART" -> {
                    val decoded = runCatching { Base64.getMimeDecoder().decode(value.trim()) }.getOrNull()
                    val validData = decoded?.let { EmbeddedArtworkExtractor.normalizeImageBytes(it) }
                    if (validData != null) {
                        commentPictures.add(0 to validData)
                    }
                }

                else -> {
                    if (!out.containsKey(key) && value.isNotEmpty()) {
                        out[key] = value
                    }
                }
            }
        }
    }

    private fun mergeMetadata(primary: TrackMetadata, fallback: TrackMetadata): TrackMetadata =
        TrackMetadata(
            title = primary.title ?: fallback.title,
            artist = primary.artist ?: fallback.artist,
            album = primary.album ?: fallback.album,
            albumArtist = primary.albumArtist ?: fallback.albumArtist,
            genre = primary.genre ?: fallback.genre,
            trackNumber = primary.trackNumber ?: fallback.trackNumber,
            discNumber = primary.discNumber ?: fallback.discNumber,
            durationSec = if (primary.durationSec > 0.0) primary.durationSec else fallback.durationSec,
            artwork = primary.artwork ?: fallback.artwork,
            lyrics = primary.lyrics ?: fallback.lyrics,
        )

    private fun isSupportedFrameFlags(majorVersion: Int, frameFlags: Int): Boolean {
        return if (majorVersion == 4) {
            (frameFlags and 0x000C) == 0
        } else {
            (frameFlags and 0x00C0) == 0
        }
    }

    private fun resolveFrameSize(
        majorVersion: Int,
        tagBytes: ByteArray,
        sizeOffset: Int,
        payloadStart: Int,
        tagEnd: Int,
    ): Int {
        val be = bigEndianInt(tagBytes, sizeOffset)
        if (majorVersion != 4) return be
        for (i in 0 until 4) {
            if ((tagBytes[sizeOffset + i].toInt() and 0x80) != 0) return be
        }
        val sync = synchsafeInt(tagBytes, sizeOffset)
        if (sync == be) return sync
        val syncValid = sync > 0 && payloadStart + sync <= tagEnd && isPlausibleFrameBoundary(tagBytes, payloadStart + sync, tagEnd)
        val beValid = be > 0 && payloadStart + be <= tagEnd && isPlausibleFrameBoundary(tagBytes, payloadStart + be, tagEnd)
        return when {
            beValid && !syncValid -> be
            syncValid && !beValid -> sync
            else -> sync
        }
    }

    private fun isPlausibleFrameBoundary(tagBytes: ByteArray, offset: Int, tagEnd: Int): Boolean {
        if (offset == tagEnd) return true
        if (offset < 0 || offset >= tagEnd) return false
        if (tagBytes[offset] == 0.toByte()) return true
        if (offset + 10 > tagEnd) return false
        val first = tagBytes[offset].toInt() and 0xFF
        if (first !in 'A'.code..'Z'.code) return false
        for (i in 1 until 4) {
            val c = tagBytes[offset + i].toInt() and 0xFF
            if (c !in 'A'.code..'Z'.code && c !in '0'.code..'9'.code) return false
        }
        val flagHi = tagBytes[offset + 8].toInt() and 0xFF
        val flagLo = tagBytes[offset + 9].toInt() and 0xFF
        if ((flagHi and 0x8F) != 0 || (flagLo and 0xB0) != 0) return false
        val remaining = tagEnd - (offset + 10)
        val nextSync = synchsafeInt(tagBytes, offset + 4)
        val nextBe = bigEndianInt(tagBytes, offset + 4)
        return nextSync in 1..remaining || nextBe in 1..remaining
    }

    private fun parseApicFrame(data: ByteArray, offset: Int, length: Int): Pair<Int, ByteArray>? {
        if (length < 4) return null
        val end = offset + length
        val encoding = data[offset].toInt() and 0xFF
        var cursor = offset + 1
        val mimeStart = cursor
        while (cursor < end && data[cursor] != 0.toByte()) cursor++
        if (cursor >= end) return null
        val mime = String(data, mimeStart, cursor - mimeStart, Charsets.ISO_8859_1).trim()
        cursor++
        if (mime == "-->" || cursor >= end) return null
        val pictureType = data[cursor].toInt() and 0xFF
        cursor++
        val img = extractImageAfterDescription(data, cursor, end, encoding) ?: return null
        return pictureType to img
    }

    private fun parsePicFrame(data: ByteArray, offset: Int, length: Int): Pair<Int, ByteArray>? {
        if (length < 6) return null
        val end = offset + length
        val encoding = data[offset].toInt() and 0xFF
        val format = String(data, offset + 1, 3, Charsets.ISO_8859_1).trim()
        if (format == "-->") return null
        val pictureType = data[offset + 4].toInt() and 0xFF
        val img = extractImageAfterDescription(data, offset + 5, end, encoding) ?: return null
        return pictureType to img
    }

    private fun extractImageAfterDescription(data: ByteArray, descStart: Int, end: Int, encoding: Int): ByteArray? {
        if (descStart >= end) return null
        var cursor = descStart
        val twoByteNull = encoding == 1 || encoding == 2
        if (twoByteNull) {
            while (cursor + 1 < end) {
                if (data[cursor] == 0.toByte() && data[cursor + 1] == 0.toByte()) {
                    cursor += 2
                    break
                }
                cursor += 2
            }
        } else {
            while (cursor < end) {
                if (data[cursor] == 0.toByte()) {
                    cursor += 1
                    break
                }
                cursor += 1
            }
        }
        if (cursor < end) {
            EmbeddedArtworkExtractor.normalizeImageBytes(data.copyOfRange(cursor, end))?.let { return it }
        }
        val scanLimit = minOf(end, descStart + 64)
        for (probe in descStart until scanLimit) {
            if (isJpegOrPngAt(data, probe, end)) {
                return data.copyOfRange(probe, end)
            }
        }
        return null
    }

    private fun isJpegOrPngAt(data: ByteArray, pos: Int, end: Int): Boolean {
        val rem = end - pos
        fun u(o: Int): Int = data[pos + o].toInt() and 0xFF
        if (rem >= 3 && u(0) == 0xFF && u(1) == 0xD8 && u(2) == 0xFF) return true
        if (rem >= 8 && u(0) == 0x89 && u(1) == 0x50 && u(2) == 0x4E && u(3) == 0x47 &&
            u(4) == 0x0D && u(5) == 0x0A && u(6) == 0x1A && u(7) == 0x0A
        ) {
            return true
        }
        return false
    }

    private fun decodeUsltFrame(data: ByteArray, offset: Int, length: Int): String? {
        if (length < 5) return null
        val encodingByte = data[offset].toInt() and 0xFF
        var cursor = offset + 4
        val end = offset + length
        val charset: Charset
        val twoByteNull: Boolean
        when (encodingByte) {
            0 -> { charset = Charsets.ISO_8859_1; twoByteNull = false }
            1 -> { charset = Charsets.UTF_16; twoByteNull = true }
            2 -> { charset = Charsets.UTF_16BE; twoByteNull = true }
            3 -> { charset = Charsets.UTF_8; twoByteNull = false }
            else -> return null
        }
        if (twoByteNull) {
            while (cursor + 1 < end) {
                if (data[cursor] == 0.toByte() && data[cursor + 1] == 0.toByte()) {
                    cursor += 2
                    break
                }
                cursor += 2
            }
        } else {
            while (cursor < end) {
                if (data[cursor] == 0.toByte()) {
                    cursor += 1
                    break
                }
                cursor += 1
            }
        }
        if (cursor >= end) return null
        val text = String(data, cursor, end - cursor, charset)
            .replace("\uFEFF", "")
            .trimEnd('\u0000')
            .trim()
        return text.ifEmpty { null }
    }

    private fun removeUnsync(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): ByteArray {
        val out = ByteArrayOutputStream(length)
        var i = offset
        val end = offset + length
        while (i < end) {
            val b = data[i]
            out.write(b.toInt() and 0xFF)
            if (b == 0xFF.toByte() && i + 1 < end && data[i + 1] == 0x00.toByte()) {
                i += 2
            } else {
                i += 1
            }
        }
        return out.toByteArray()
    }

    private fun parseIeee80BitFloat(b: ByteArray, offset: Int): Double {
        if (offset + 10 > b.size) return 0.0
        val expon = ((b[offset].toInt() and 0x7F) shl 8) or (b[offset + 1].toInt() and 0xFF)
        var hiMant = 0L
        for (i in 0 until 4) hiMant = (hiMant shl 8) or (b[offset + 2 + i].toLong() and 0xFFL)
        var loMant = 0L
        for (i in 0 until 4) loMant = (loMant shl 8) or (b[offset + 6 + i].toLong() and 0xFFL)
        if (expon == 0 && hiMant == 0L && loMant == 0L) return 0.0
        if (expon == 0x7FFF) return 0.0
        val exp = expon - 16383
        val mant = hiMant.toDouble() * 2.0.pow(exp - 31) + loMant.toDouble() * 2.0.pow(exp - 63)
        return if ((b[offset].toInt() and 0x80) != 0) -mant else mant
    }

    private fun parseTrackOrDiscNumber(value: String?): Int? {
        val trimmed = value?.trim() ?: return null
        val digits = trimmed.takeWhile { it.isDigit() }
        val parsed = digits.toIntOrNull() ?: return null
        return parsed.takeIf { it > 0 }
    }

    private fun cleanText(value: String?): String? =
        value?.trim()?.takeIf { it.isNotEmpty() }

    private fun cleanUtf8(data: ByteArray, offset: Int, length: Int): String? {
        if (length <= 0 || offset < 0 || offset + length > data.size) return null
        return String(data, offset, length, Charsets.UTF_8)
            .substringBefore('\u0000')
            .trim()
            .takeIf { it.isNotEmpty() }
    }

    private fun ascii(bytes: ByteArray, offset: Int, count: Int): String {
        if (offset < 0 || offset + count > bytes.size) return ""
        return String(bytes, offset, count, Charsets.ISO_8859_1)
    }

    private fun asciiIndexOf(haystack: ByteArray, needle: String): Int {
        if (needle.isEmpty() || haystack.size < needle.length) return -1
        val needleBytes = needle.toByteArray(Charsets.ISO_8859_1)
        outer@ for (i in 0..(haystack.size - needleBytes.size)) {
            for (j in needleBytes.indices) {
                if (haystack[i + j] != needleBytes[j]) continue@outer
            }
            return i
        }
        return -1
    }

    private fun synchsafeInt(b: ByteArray, offset: Int): Int =
        ((b[offset].toInt() and 0x7F) shl 21) or
            ((b[offset + 1].toInt() and 0x7F) shl 14) or
            ((b[offset + 2].toInt() and 0x7F) shl 7) or
            (b[offset + 3].toInt() and 0x7F)

    private fun bigEndianInt(b: ByteArray, offset: Int): Int =
        ((b[offset].toInt() and 0xFF) shl 24) or
            ((b[offset + 1].toInt() and 0xFF) shl 16) or
            ((b[offset + 2].toInt() and 0xFF) shl 8) or
            (b[offset + 3].toInt() and 0xFF)

    private fun bigEndianUInt32(b: ByteArray, offset: Int): Long =
        bigEndianInt(b, offset).toLong() and 0xFFFF_FFFFL

    private fun bigEndianLong(b: ByteArray, offset: Int): Long {
        var v = 0L
        for (i in 0 until 8) v = (v shl 8) or (b[offset + i].toLong() and 0xFFL)
        return v
    }

    private fun bigEndian24(b: ByteArray, offset: Int): Int =
        ((b[offset].toInt() and 0xFF) shl 16) or
            ((b[offset + 1].toInt() and 0xFF) shl 8) or
            (b[offset + 2].toInt() and 0xFF)

    private fun littleEndianInt(b: ByteArray, offset: Int): Int =
        (b[offset].toInt() and 0xFF) or
            ((b[offset + 1].toInt() and 0xFF) shl 8) or
            ((b[offset + 2].toInt() and 0xFF) shl 16) or
            ((b[offset + 3].toInt() and 0xFF) shl 24)

    private fun littleEndianUInt32(b: ByteArray, offset: Int): Long =
        littleEndianInt(b, offset).toLong() and 0xFFFF_FFFFL

    private fun littleEndianLong(b: ByteArray, offset: Int): Long {
        var v = 0L
        for (i in 7 downTo 0) v = (v shl 8) or (b[offset + i].toLong() and 0xFFL)
        return v
    }

    private fun readExactStream(input: InputStream, count: Int): ByteArray? {
        if (count == 0) return ByteArray(0)
        if (count < 0) return null
        val buf = ByteArray(count)
        var offset = 0
        while (offset < count) {
            val read = runCatching { input.read(buf, offset, count - offset) }.getOrElse { return null }
            if (read < 0) return null
            offset += read
        }
        return buf
    }

    private fun skipExactStream(input: InputStream, count: Long): Boolean {
        var remaining = count
        while (remaining > 0L) {
            val skipped = runCatching { input.skip(remaining) }.getOrElse { return false }
            if (skipped > 0L) {
                remaining -= skipped
            } else {
                val b = runCatching { input.read() }.getOrElse { return false }
                if (b < 0) return false
                remaining--
            }
        }
        return true
    }

    // endregion

    private class ByteArrayByteSource(
        private val data: ByteArray,
    ) : ByteSource {
        private var pos = 0

        override fun readExact(count: Int): ByteArray? {
            if (count == 0) return ByteArray(0)
            if (count < 0 || pos + count > data.size) return null
            val slice = data.copyOfRange(pos, pos + count)
            pos += count
            return slice
        }

        override fun readAvailable(maxCount: Int): ByteArray {
            if (maxCount <= 0 || pos >= data.size) return ByteArray(0)
            val end = (pos + maxCount).coerceAtMost(data.size)
            val slice = data.copyOfRange(pos, end)
            pos = end
            return slice
        }

        override fun skipExact(count: Long): Boolean {
            if (count == 0L) return true
            if (count < 0L) return false
            val target = pos.toLong() + count
            if (target > data.size.toLong()) return false
            pos = target.toInt()
            return true
        }

        override fun position(): Long = pos.toLong()

        override fun seek(pos: Long): Boolean {
            if (pos < 0L || pos > data.size.toLong()) return false
            this.pos = pos.toInt()
            return true
        }

        override fun size(): Long = data.size.toLong()

        override fun close() {}
    }
}
