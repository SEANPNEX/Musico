package com.musico.core

import android.net.Uri
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudHttpResponse
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudSource
import com.musico.cloud.CloudStreamDownloader
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.ResolvedStream
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.extensions.CloudUrlMatch
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.store.LibraryStore
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder

class AudioTagWriterAndSidecarTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private val samplePng = byteArrayOf(
        0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00, 0x90.toByte(), 0x77, 0x53,
    )

    private val sampleJpeg = byteArrayOf(
        0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(),
        0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01,
        0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
        0xFF.toByte(), 0xD9.toByte(),
    )

    private val sampleWebp = "RIFF\u0018\u0000\u0000\u0000WEBPVP8 \u000C\u0000\u0000\u0000000000000000"
        .toByteArray(Charsets.ISO_8859_1)

    private fun minimalFlacBytes(): ByteArray {
        val out = ByteArrayOutputStream()
        out.write("fLaC".toByteArray(Charsets.US_ASCII))
        // STREAMINFO (type 0, last=1, length=34)
        out.write(0x80)
        out.write(0x00)
        out.write(0x00)
        out.write(34)
        out.write(ByteArray(34))
        // Fake audio frame bytes
        out.write(byteArrayOf(0xFF.toByte(), 0xF8.toByte(), 0x01, 0x02))
        return out.toByteArray()
    }

    private fun minimalMp3Bytes(): ByteArray =
        byteArrayOf(0xFF.toByte(), 0xFB.toByte(), 0x90.toByte(), 0x00, 0x11, 0x22, 0x33, 0x44)

    private fun minimalMp4Bytes(): Pair<ByteArray, Int> {
        fun box(type: String, payload: ByteArray): ByteArray {
            val out = ByteArray(8 + payload.size)
            ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN).apply {
                putInt(out.size)
                put(type.toByteArray(Charsets.ISO_8859_1), 0, 4)
                put(payload)
            }
            return out
        }

        val ftyp = box("ftyp", "M4A \u0000\u0000\u0000\u0000M4A mp42".toByteArray(Charsets.ISO_8859_1))
        val mdatPayload = byteArrayOf(0xDE.toByte(), 0xAD.toByte(), 0xBE.toByte(), 0xEF.toByte())
        val mdat = box("mdat", mdatPayload)

        // Placeholder stco with 1 chunk offset pointing to mdat payload.
        val stcoPlaceholder = ByteArray(12).apply {
            // version/flags = 0, count = 1, offset = placeholder
            ByteBuffer.wrap(this).order(ByteOrder.BIG_ENDIAN).putInt(4, 1)
        }
        val stbl = box("stbl", box("stco", stcoPlaceholder))
        val minf = box("minf", stbl)
        val mdia = box("mdia", minf)
        val trak = box("trak", mdia)
        val moov = box("moov", trak)

        val mdatPayloadOffset = ftyp.size + moov.size + 8
        // Patch stco offset inside moov
        val stcoMarker = "stco".toByteArray(Charsets.ISO_8859_1)
        val idx = (0..(moov.size - 16)).first { i ->
            moov[i] == stcoMarker[0] && moov[i + 1] == stcoMarker[1] &&
                moov[i + 2] == stcoMarker[2] && moov[i + 3] == stcoMarker[3]
        }
        ByteBuffer.wrap(moov).order(ByteOrder.BIG_ENDIAN).putInt(idx + 12, mdatPayloadOffset)

        val combined = ftyp + moov + mdat
        return combined to mdatPayloadOffset
    }

    @Test
    fun detectImageIdentifiesPngJpegAndWebpMagicBytes() {
        val png = AudioTagWriter.detectImage(samplePng)!!
        assertEquals("image/png", png.mimeType)
        assertEquals("png", png.extension)

        val jpg = AudioTagWriter.detectImage(sampleJpeg)!!
        assertEquals("image/jpeg", jpg.mimeType)
        assertEquals("jpg", jpg.extension)

        val webp = AudioTagWriter.detectImage(sampleWebp)!!
        assertEquals("image/webp", webp.mimeType)
        assertEquals("webp", webp.extension)
    }

    @Test
    fun audioTagWriterEmbedsCoverAndTagsInFlacMp3AndM4aAndSkipsWebm() {
        val flacFile = tempFolder.newFile("song.flac").apply { writeBytes(minimalFlacBytes()) }
        assertTrue(
            AudioTagWriter.write(
                flacFile,
                AudioTagPayload(
                    title = "FLAC Song",
                    artist = "FLAC Artist",
                    album = "FLAC Album",
                    genre = "Electronic",
                    trackNumber = 3,
                    artworkBytes = samplePng,
                ),
            )
        )
        val flacRead = FlacTags.read(flacFile)!!
        assertEquals("FLAC Song", flacRead.comments["TITLE"])
        assertEquals("FLAC Artist", flacRead.comments["ARTIST"])
        assertEquals("FLAC Album", flacRead.comments["ALBUM"])
        assertEquals("Electronic", flacRead.comments["GENRE"])
        assertEquals("3", flacRead.comments["TRACKNUMBER"])
        assertArrayEquals(samplePng, flacRead.picture)

        val mp3File = tempFolder.newFile("song.mp3").apply { writeBytes(minimalMp3Bytes()) }
        assertTrue(
            AudioTagWriter.write(
                mp3File,
                AudioTagPayload(
                    title = "MP3 Song",
                    artist = "MP3 Artist",
                    album = "MP3 Album",
                    artworkBytes = sampleJpeg,
                ),
            )
        )
        val mp3Extracted = EmbeddedArtworkExtractor.extract(mp3File, needArtwork = true, needLyrics = false)
        assertArrayEquals(sampleJpeg, mp3Extracted.artwork)

        val (mp4Initial, _) = minimalMp4Bytes()
        val m4aFile = tempFolder.newFile("song.m4a").apply { writeBytes(mp4Initial) }
        assertTrue(
            AudioTagWriter.write(
                m4aFile,
                AudioTagPayload(
                    title = "M4A Song",
                    artist = "M4A Artist",
                    album = "M4A Album",
                    trackNumber = 2,
                    artworkBytes = samplePng,
                ),
            )
        )
        val m4aExtracted = EmbeddedArtworkExtractor.extract(m4aFile, needArtwork = true, needLyrics = false)
        assertArrayEquals(samplePng, m4aExtracted.artwork)
        // Verify mdat payload offset in stco was shifted to still point to 0xDEADBEEF.
        val rewritten = m4aFile.readBytes()
        val stcoIdx = (0..(rewritten.size - 16)).first { i ->
            rewritten[i] == 's'.code.toByte() &&
                rewritten[i + 1] == 't'.code.toByte() &&
                rewritten[i + 2] == 'c'.code.toByte() &&
                rewritten[i + 3] == 'o'.code.toByte()
        }
        val shiftedOffset = ByteBuffer.wrap(rewritten).order(ByteOrder.BIG_ENDIAN).getInt(stcoIdx + 12)
        assertEquals(0xDE.toByte(), rewritten[shiftedOffset])
        assertEquals(0xAD.toByte(), rewritten[shiftedOffset + 1])

        val webmFile = tempFolder.newFile("song.webm").apply { writeText("webm-bytes") }
        assertFalse(AudioTagWriter.isEmbeddableExtension("webm"))
        assertFalse(
            AudioTagWriter.write(
                webmFile,
                AudioTagPayload("WebM", "Artist", "Album", artworkBytes = samplePng),
            )
        )
        assertEquals("webm-bytes", webmFile.readText())
    }

    @Test
    fun cloudExporterTagsFlacWritesWebmSidecarWithCdnRefererAndScannerLoadsSiblingArtwork() = runBlocking {
        val stateDir = tempFolder.newFolder("lib_state")
        val exportParent = tempFolder.newFolder("exports")
        val artworkCache = ArtworkCache(File(stateDir, "art"))

        val recordedImageHeaders = mutableListOf<Map<String, String>>()
        val httpClient = object : CloudHttpClient {
            override suspend fun get(
                url: String,
                headers: Map<String, String>,
                followRedirects: Boolean,
            ): CloudHttpResponse {
                recordedImageHeaders.add(headers)
                val body = if (url.endsWith("cover.png")) samplePng else sampleJpeg
                return CloudHttpResponse(200, url, emptyMap(), body)
            }

            override suspend fun postJson(
                url: String,
                jsonBody: String,
                headers: Map<String, String>,
            ): CloudHttpResponse = CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>): Int = 206
        }

        val thumbnailCache = CloudThumbnailCache(httpClient = httpClient)
        val resolver = object : CloudStreamResolver() {
            override suspend fun resolve(
                track: Track,
                root: LibraryRoot?,
                forceRefresh: Boolean,
                purpose: CloudStreamPurpose,
                requestedQualityId: String?,
            ): ResolvedStream = resolve(track, root, forceRefresh)

            override suspend fun resolve(
                track: Track,
                root: LibraryRoot?,
                forceRefresh: Boolean,
            ): ResolvedStream {
                return if (track.id == "t_flac") {
                    ResolvedStream("https://cdn.example.com/a.flac", mimeType = "audio/flac")
                } else {
                    ResolvedStream("https://cdn.example.com/b.webm", mimeType = "audio/webm")
                }
            }
        }
        val downloader = CloudStreamDownloader { url, _, output ->
            if (url.endsWith(".flac")) {
                output.write(minimalFlacBytes())
            } else {
                output.write("webm-audio-data".toByteArray(Charsets.UTF_8))
            }
        }

        val registry = CloudProviderRegistry().apply {
            registerExtensionProvider(object : CloudSourceProvider {
                override val providerId: String = "ext.beta-source"
                override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
                override val cloudSourceSlug: String = "ext.beta-source"
                override val displayName: String = "Beta Source"
                override val badgeLabel: String = "Beta"
                override val isBuiltin: Boolean = false
                override val supportsTree: Boolean = false
                override val supportsCookie: Boolean = true
                override val usesFlatCloudListing: Boolean = true
                override fun canHandle(rawInput: String): CloudUrlMatch? =
                    if (rawInput.contains("beta.example")) CloudUrlMatch(normalizedUrl = rawInput) else null
                override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult =
                    CloudPlaylistResult("ext.beta-source", "ITEM12345", "Beta Export", emptyList())
                override suspend fun resolveStream(
                    remoteTrackId: String,
                    relativePath: String?,
                    cookie: String?,
                    forceRefresh: Boolean,
                    quality: String?,
                    purpose: CloudStreamPurpose,
                ): ResolvedStream = ResolvedStream("https://cdn.example/$remoteTrackId.flac")
                override fun artworkHeaders(): Map<String, String> = mapOf("Referer" to "https://beta.example/")
            })
        }

        val exporter = CloudExporter(
            context = null,
            cloudResolver = resolver,
            downloader = downloader,
            artworkCache = artworkCache,
            thumbnailCache = thumbnailCache,
            httpClient = httpClient,
            providerRegistry = registry,
        )

        val betaRoot = LibraryRoot(
            id = "beta_root",
            name = "Beta Mix",
            kind = RootKind.CLOUD_EXTENSION,
            sourceUrl = "https://beta.example/video/ITEM12345",
            providerId = "ext.beta-source",
        )
        val tracks = listOf(
            Track(
                id = "t_flac",
                rootId = betaRoot.id,
                relativePath = "beta/1",
                title = "Lossless Track",
                artist = "Beta Artist",
                album = "Beta Album",
                albumArtist = "Beta Artist",
                durationSec = 120.0,
                fileSize = 0L,
                modifiedEpochMs = 0L,
                dateAddedEpochMs = 1L,
                cloudSource = "ext.beta-source",
                remoteTrackId = "1",
                remoteArtworkUrl = "https://cdn.example/artwork/cover.png",
            ),
            Track(
                id = "t_webm",
                rootId = betaRoot.id,
                relativePath = "beta/2",
                title = "Opus WebM Track",
                artist = "Beta Artist",
                album = "Beta Album",
                albumArtist = "Beta Artist",
                durationSec = 150.0,
                fileSize = 0L,
                modifiedEpochMs = 0L,
                dateAddedEpochMs = 2L,
                cloudSource = "ext.beta-source",
                remoteTrackId = "2",
                remoteArtworkUrl = "https://cdn.example/artwork/cover.jpg",
            ),
        )

        val summary = exporter.exportPlaylist(tracks, betaRoot, exportParent, "Beta Export")
        assertEquals(2, summary.savedCount)
        assertEquals(0, summary.failedCount)

        val targetDir = summary.targetDir!!
        assertTrue(recordedImageHeaders.isNotEmpty())
        assertTrue(recordedImageHeaders.all { it["Referer"] == "https://beta.example/" })
        assertTrue(recordedImageHeaders.all { !it["User-Agent"].isNullOrBlank() })

        // Verify FLAC has embedded PNG picture.
        val exportedFlac = File(targetDir, "Lossless Track.flac")
        assertArrayEquals(samplePng, FlacTags.read(exportedFlac)!!.picture)

        // Verify .webm wrote sibling <stem>.jpg.
        val exportedWebm = File(targetDir, "Opus WebM Track.webm")
        val sidecarJpg = File(targetDir, "Opus WebM Track.jpg")
        assertTrue(exportedWebm.exists())
        assertTrue(sidecarJpg.exists())
        assertArrayEquals(sampleJpeg, sidecarJpg.readBytes())

        // Verify FolderScanner discovers sibling artwork for .webm and .webp tracks.
        val webpAudio = File(targetDir, "Third.webm").apply { writeText("webm2") }
        File(targetDir, "Third.webp").writeBytes(sampleWebp)
        val scanned = FolderScanner.scan(targetDir)!!
        val webmScanned = scanned.first { it.relativePath == "Opus WebM Track.webm" }
        assertNotNull(webmScanned.siblingArtworkUriString)
        assertTrue(webmScanned.siblingArtworkUriString!!.endsWith("Opus%20WebM%20Track.jpg") || webmScanned.siblingArtworkUriString!!.endsWith("Opus WebM Track.jpg"))
        val thirdScanned = scanned.first { it.relativePath == "Third.webm" }
        assertNotNull(thirdScanned.siblingArtworkUriString)
        assertNotNull(AndroidMetadataReader.findSiblingArtworkFile(webpAudio))

        // Verify updateLocalFolder also tags / writes sidecar for newly added tracks.
        val updateSummary = exporter.updateLocalFolder(
            root = betaRoot,
            targetDir = targetDir,
            fetchPlaylist = { _, _, _ ->
                CloudPlaylistResult(
                    source = "ext.beta-source",
                    remoteId = "ITEM12345",
                    title = "Beta Export",
                    tracks = listOf(
                        CloudTrackMetadata("1", "Lossless Track", "Beta Artist", "Beta Album", 120.0, artworkUrl = "https://cdn.example/artwork/cover.png"),
                        CloudTrackMetadata("2", "Opus WebM Track", "Beta Artist", "Beta Album", 150.0, artworkUrl = "https://cdn.example/artwork/cover.jpg"),
                        CloudTrackMetadata("3", "Updated WebM", "Beta Artist", "Beta Album", 180.0, artworkUrl = "https://cdn.example/artwork/cover.png"),
                    ),
                )
            },
        )
        assertEquals(1, updateSummary.addedCount)
        assertTrue(File(targetDir, "Updated WebM.webm").exists())
        assertTrue(File(targetDir, "Updated WebM.png").exists())

        // Verify LibraryStore scanner indexes .webm tracks alongside sibling artwork files.
        val stubReader = object : MetadataReading {
            override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata =
                TrackMetadata(title = fileNameHint?.substringBeforeLast('.'), durationSec = 10.0)

            override suspend fun read(file: File): TrackMetadata =
                TrackMetadata(title = file.nameWithoutExtension, durationSec = 10.0)
        }
        val trackingArtCache = ArtworkCache(File(stateDir, "art2"))
        val libStore = LibraryStore(
            directory = stateDir,
            appFolderDir = targetDir,
            reader = stubReader,
            artwork = trackingArtCache,
            context = null,
        )
        libStore.rescan()
        val libWebm = libStore.state.value.tracks.firstOrNull { it.relativePath == "Opus WebM Track.webm" }
        assertNotNull(libWebm)
    }

    @Test
    fun partialWritePreservesExistingTitleGenreAndArtworkAcrossFlacId3v24AndMp4() {
        fun buildId3v24Mp3WithUtf8AndCover(): ByteArray {
            fun synch(v: Int): ByteArray = byteArrayOf(
                ((v ushr 21) and 0x7F).toByte(),
                ((v ushr 14) and 0x7F).toByte(),
                ((v ushr 7) and 0x7F).toByte(),
                (v and 0x7F).toByte(),
            )
            fun textFrame(id: String, value: String): ByteArray {
                val utf8 = value.toByteArray(Charsets.UTF_8)
                val body = byteArrayOf(0x03) + utf8
                return id.toByteArray(Charsets.ISO_8859_1) + synch(body.size) + byteArrayOf(0x00, 0x00) + body
            }
            fun apicFrame(image: ByteArray): ByteArray {
                val mime = "image/jpeg".toByteArray(Charsets.ISO_8859_1)
                val body = byteArrayOf(0x00) + mime + byteArrayOf(0x00, 0x03, 0x00) + image
                return "APIC".toByteArray(Charsets.ISO_8859_1) + synch(body.size) + byteArrayOf(0x00, 0x00) + body
            }
            val body = ByteArrayOutputStream().apply {
                write(textFrame("TIT2", "Kept MP3 Title"))
                write(textFrame("TPE1", "Old Artist"))
                write(textFrame("TALB", "Old Album"))
                write(textFrame("TCON", "Dream Pop"))
                write(apicFrame(sampleJpeg))
            }.toByteArray()
            val header = byteArrayOf('I'.code.toByte(), 'D'.code.toByte(), '3'.code.toByte(), 0x04, 0x00, 0x00) + synch(body.size)
            return header + body + minimalMp3Bytes()
        }

        val mp3File = File(tempFolder.root, "v24_partial.mp3").apply { writeBytes(buildId3v24Mp3WithUtf8AndCover()) }
        val flacFile = File(tempFolder.root, "partial.flac").apply { writeBytes(minimalFlacBytes()) }
        val (mp4Bytes, _) = minimalMp4Bytes()
        val m4aFile = File(tempFolder.root, "partial.m4a").apply { writeBytes(mp4Bytes) }

        assertTrue(
            AudioTagWriter.write(
                flacFile,
                AudioTagPayload(
                    title = "Kept FLAC Title",
                    artist = "Orig FLAC Artist",
                    album = "Orig FLAC Album",
                    genre = "Shoegaze",
                    trackNumber = 4,
                    artworkBytes = samplePng,
                ),
            ),
        )
        assertTrue(
            AudioTagWriter.write(
                m4aFile,
                AudioTagPayload(
                    title = "Kept M4A Title",
                    artist = "Orig M4A Artist",
                    album = "Orig M4A Album",
                    genre = "Ambient",
                    trackNumber = 7,
                    artworkBytes = sampleJpeg,
                ),
            ),
        )

        val partialUpdate = AudioTagPayload(
            artist = "Batch Artist",
            album = "Batch Album",
            albumArtist = "Batch Artist",
            artworkBytes = null,
        )
        assertTrue(AudioTagWriter.write(mp3File, partialUpdate, "mp3"))
        assertTrue(AudioTagWriter.write(flacFile, partialUpdate, "flac"))
        assertTrue(AudioTagWriter.write(m4aFile, partialUpdate, "m4a"))

        val mp3Summary = AudioTagWriter.readEmbeddedSummary(mp3File)
        assertEquals("Kept MP3 Title", mp3Summary.title)
        assertEquals("Batch Artist", mp3Summary.artist)
        assertEquals("Batch Album", mp3Summary.album)
        assertEquals("Batch Artist", mp3Summary.albumArtist)
        assertEquals("Dream Pop", mp3Summary.genre)
        assertTrue(mp3Summary.hasArtwork)
        assertArrayEquals(sampleJpeg, EmbeddedArtworkExtractor.extract(mp3File).artwork!!)

        val flacSummary = AudioTagWriter.readEmbeddedSummary(flacFile)
        assertEquals("Kept FLAC Title", flacSummary.title)
        assertEquals("Batch Artist", flacSummary.artist)
        assertEquals("Batch Album", flacSummary.album)
        assertEquals("Batch Artist", flacSummary.albumArtist)
        assertEquals("Shoegaze", flacSummary.genre)
        assertEquals(4, flacSummary.trackNumber)
        assertArrayEquals(samplePng, FlacTags.read(flacFile)!!.picture)

        val m4aSummary = AudioTagWriter.readEmbeddedSummary(m4aFile)
        assertEquals("Kept M4A Title", m4aSummary.title)
        assertEquals("Batch Artist", m4aSummary.artist)
        assertEquals("Batch Album", m4aSummary.album)
        assertEquals("Batch Artist", m4aSummary.albumArtist)
        assertEquals("Ambient", m4aSummary.genre)
        assertEquals(7, m4aSummary.trackNumber)
        assertArrayEquals(sampleJpeg, EmbeddedArtworkExtractor.extract(m4aFile).artwork!!)
    }

    @Test
    fun id3v2UnsynchronizedTagPreservesUsltTxxxAndApicFrames() {
        fun synch(v: Int): ByteArray = byteArrayOf(
            ((v ushr 21) and 0x7F).toByte(),
            ((v ushr 14) and 0x7F).toByte(),
            ((v ushr 7) and 0x7F).toByte(),
            (v and 0x7F).toByte(),
        )

        fun applyUnsync(bytes: ByteArray): ByteArray {
            val out = ByteArrayOutputStream(bytes.size + 16)
            for (i in bytes.indices) {
                val b = bytes[i].toInt() and 0xFF
                out.write(b)
                if (b == 0xFF && (i + 1 == bytes.size || (bytes[i + 1].toInt() and 0xE0) == 0xE0 || bytes[i + 1] == 0x00.toByte())) {
                    out.write(0x00)
                }
            }
            return out.toByteArray()
        }

        fun v23Frame(id: String, payload: ByteArray): ByteArray {
            val sizeBytes = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN).putInt(payload.size).array()
            return id.toByteArray(Charsets.ISO_8859_1) + sizeBytes + byteArrayOf(0x00, 0x00) + payload
        }

        fun utf16Payload(text: String): ByteArray =
            byteArrayOf(0x01, 0xFF.toByte(), 0xFE.toByte()) + text.toByteArray(Charsets.UTF_16LE)

        // Build ID3v2.3 tag with whole-body unsynchronization (flags = 0x80) containing USLT, TXXX, APIC (with 0xFF 0xD8 JPEG)
        val usltPayload = byteArrayOf(0x00) + "eng".toByteArray(Charsets.ISO_8859_1) +
            byteArrayOf(0x00) + "[00:05.00]Kept unsynced lyrics".toByteArray(Charsets.ISO_8859_1)
        val txxxPayload = byteArrayOf(0x00) + "REPLAYGAIN_TRACK_GAIN".toByteArray(Charsets.ISO_8859_1) +
            byteArrayOf(0x00) + "-6.2 dB".toByteArray(Charsets.ISO_8859_1)
        val apicPayload = byteArrayOf(0x00) + "image/jpeg".toByteArray(Charsets.ISO_8859_1) +
            byteArrayOf(0x00, 0x03, 0x00) + sampleJpeg

        val rawV23Body = ByteArrayOutputStream().apply {
            write(v23Frame("TIT2", utf16Payload("Original Unsync Title")))
            write(v23Frame("TPE1", utf16Payload("Old Artist")))
            write(v23Frame("USLT", usltPayload))
            write(v23Frame("TXXX", txxxPayload))
            write(v23Frame("APIC", apicPayload))
        }.toByteArray()
        val unsyncedV23Body = applyUnsync(rawV23Body)
        val v23Header = byteArrayOf('I'.code.toByte(), 'D'.code.toByte(), '3'.code.toByte(), 0x03, 0x00, 0x80.toByte()) +
            synch(unsyncedV23Body.size)
        val v23File = tempFolder.newFile("unsync_v23.mp3").apply {
            writeBytes(v23Header + unsyncedV23Body + minimalMp3Bytes())
        }

        // Verify readMp3Summary reads unsynchronized tag before rewriting
        val beforeSummary = AudioTagWriter.readEmbeddedSummary(v23File)
        assertEquals("Original Unsync Title", beforeSummary.title)
        assertEquals("Old Artist", beforeSummary.artist)
        assertTrue(beforeSummary.hasArtwork)

        // Partial rewrite updating only artist must preserve TIT2, USLT, TXXX, and APIC!
        assertTrue(AudioTagWriter.write(v23File, AudioTagPayload(artist = "Updated Artist"), "mp3"))
        val afterSummary = AudioTagWriter.readEmbeddedSummary(v23File)
        assertEquals("Original Unsync Title", afterSummary.title)
        assertEquals("Updated Artist", afterSummary.artist)
        assertTrue(afterSummary.hasArtwork)

        val extracted = EmbeddedArtworkExtractor.extract(v23File, needArtwork = true, needLyrics = true)
        assertArrayEquals(sampleJpeg, extracted.artwork!!)
        assertEquals("[00:05.00]Kept unsynced lyrics", extracted.lyrics)

        val rawRewritten = v23File.readBytes()
        val rawAsLatin1 = String(rawRewritten, Charsets.ISO_8859_1)
        assertTrue("TXXX frame must be preserved", rawAsLatin1.contains("REPLAYGAIN_TRACK_GAIN"))
        assertTrue("TXXX value must be preserved", rawAsLatin1.contains("-6.2 dB"))

        // Also verify ID3v2.4 per-frame unsync (tag flag 0x80 + frame payloads unsynced)
        fun v24UnsyncFrame(id: String, payload: ByteArray): ByteArray {
            val unsyncedPayload = applyUnsync(payload)
            return id.toByteArray(Charsets.ISO_8859_1) + synch(unsyncedPayload.size) + byteArrayOf(0x00, 0x02) + unsyncedPayload
        }
        val v24Body = ByteArrayOutputStream().apply {
            write(v24UnsyncFrame("TIT2", byteArrayOf(0x03) + "V24 Unsync Title".toByteArray(Charsets.UTF_8)))
            write(v24UnsyncFrame("TPE1", byteArrayOf(0x03) + "Old V24 Artist".toByteArray(Charsets.UTF_8)))
            write(v24UnsyncFrame("USLT", usltPayload))
            write(v24UnsyncFrame("TXXX", txxxPayload))
            write(v24UnsyncFrame("APIC", apicPayload))
        }.toByteArray()
        val v24Header = byteArrayOf('I'.code.toByte(), 'D'.code.toByte(), '3'.code.toByte(), 0x04, 0x00, 0x80.toByte()) +
            synch(v24Body.size)
        val v24File = tempFolder.newFile("unsync_v24.mp3").apply {
            writeBytes(v24Header + v24Body + minimalMp3Bytes())
        }
        assertEquals("V24 Unsync Title", AudioTagWriter.readEmbeddedSummary(v24File).title)
        assertTrue(AudioTagWriter.write(v24File, AudioTagPayload(artist = "Updated V24 Artist"), "mp3"))
        assertEquals("V24 Unsync Title", AudioTagWriter.readEmbeddedSummary(v24File).title)
        assertEquals("Updated V24 Artist", AudioTagWriter.readEmbeddedSummary(v24File).artist)
        val v24Extracted = EmbeddedArtworkExtractor.extract(v24File, needArtwork = true, needLyrics = true)
        assertArrayEquals(sampleJpeg, v24Extracted.artwork!!)
        assertEquals("[00:05.00]Kept unsynced lyrics", v24Extracted.lyrics)
        assertTrue(String(v24File.readBytes(), Charsets.ISO_8859_1).contains("REPLAYGAIN_TRACK_GAIN"))
    }

    @Test
    fun mp4Extended64BitBoxesShiftStcoAndCo64OffsetsCleanly() {
        fun box32(type: String, payload: ByteArray): ByteArray {
            val out = ByteArray(8 + payload.size)
            ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN).apply {
                putInt(out.size)
                put(type.toByteArray(Charsets.ISO_8859_1), 0, 4)
                put(payload)
            }
            return out
        }

        fun box64(type: String, payload: ByteArray): ByteArray {
            val total = 16L + payload.size.toLong()
            val out = ByteArray(total.toInt())
            ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN).apply {
                putInt(1) // size32 == 1 -> 64-bit extended size follows
                put(type.toByteArray(Charsets.ISO_8859_1), 0, 4)
                putLong(total)
                put(payload)
            }
            return out
        }

        val ftyp = box32("ftyp", "M4A \u0000\u0000\u0000\u0000M4A mp42".toByteArray(Charsets.ISO_8859_1))
        val mdatPayload = byteArrayOf(0xCA.toByte(), 0xFE.toByte(), 0xBA.toByte(), 0xBE.toByte(), 0x11, 0x22, 0x33, 0x44)
        // Use 64-bit extended header for mdat AND stbl/trak!
        val mdat = box64("mdat", mdatPayload)

        val stcoPlaceholder = ByteArray(12).apply {
            ByteBuffer.wrap(this).order(ByteOrder.BIG_ENDIAN).putInt(4, 1)
        }
        val co64Placeholder = ByteArray(16).apply {
            ByteBuffer.wrap(this).order(ByteOrder.BIG_ENDIAN).putInt(4, 1)
        }
        val stbl = box64("stbl", box32("stco", stcoPlaceholder) + box64("co64", co64Placeholder))
        val minf = box32("minf", stbl)
        val mdia = box64("mdia", minf)
        val trak = box64("trak", mdia)
        val moov = box64("moov", trak)

        val mdatPayloadOffset = (ftyp.size + moov.size + 16).toLong() // +16 because mdat uses 64-bit header
        // Patch stco offset
        val stcoIdx = (0..(moov.size - 16)).first { i ->
            moov[i] == 's'.code.toByte() && moov[i + 1] == 't'.code.toByte() &&
                moov[i + 2] == 'c'.code.toByte() && moov[i + 3] == 'o'.code.toByte()
        }
        ByteBuffer.wrap(moov).order(ByteOrder.BIG_ENDIAN).putInt(stcoIdx + 12, mdatPayloadOffset.toInt())
        // Patch co64 offset (note co64 itself is a 64-bit box, so payload starts at +12 after type, +8 for version/flags+count = +20)
        val co64Idx = (0..(moov.size - 28)).first { i ->
            moov[i] == 'c'.code.toByte() && moov[i + 1] == 'o'.code.toByte() &&
                moov[i + 2] == '6'.code.toByte() && moov[i + 3] == '4'.code.toByte()
        }
        ByteBuffer.wrap(moov).order(ByteOrder.BIG_ENDIAN).putLong(co64Idx + 20, mdatPayloadOffset)

        val mp4File = tempFolder.newFile("extended64.m4a").apply {
            writeBytes(ftyp + moov + mdat)
        }

        assertTrue(
            AudioTagWriter.write(
                mp4File,
                AudioTagPayload(
                    title = "Extended Box Song",
                    artist = "Extended Artist",
                    album = "Extended Album",
                    artworkBytes = samplePng,
                ),
            )
        )

        val rewritten = mp4File.readBytes()
        val newStcoIdx = (0..(rewritten.size - 16)).first { i ->
            rewritten[i] == 's'.code.toByte() && rewritten[i + 1] == 't'.code.toByte() &&
                rewritten[i + 2] == 'c'.code.toByte() && rewritten[i + 3] == 'o'.code.toByte()
        }
        val shiftedStco = ByteBuffer.wrap(rewritten).order(ByteOrder.BIG_ENDIAN).getInt(newStcoIdx + 12)
        assertEquals(0xCA.toByte(), rewritten[shiftedStco])
        assertEquals(0xFE.toByte(), rewritten[shiftedStco + 1])
        assertEquals(0xBA.toByte(), rewritten[shiftedStco + 2])
        assertEquals(0xBE.toByte(), rewritten[shiftedStco + 3])

        val newCo64Idx = (0..(rewritten.size - 28)).first { i ->
            rewritten[i] == 'c'.code.toByte() && rewritten[i + 1] == 'o'.code.toByte() &&
                rewritten[i + 2] == '6'.code.toByte() && rewritten[i + 3] == '4'.code.toByte()
        }
        val shiftedCo64 = ByteBuffer.wrap(rewritten).order(ByteOrder.BIG_ENDIAN).getLong(newCo64Idx + 20)
        assertEquals(shiftedStco.toLong(), shiftedCo64)

        val summary = AudioTagWriter.readEmbeddedSummary(mp4File)
        assertEquals("Extended Box Song", summary.title)
        assertEquals("Extended Artist", summary.artist)
        assertTrue(summary.hasArtwork)

        // Verify 32-bit stco overflow aborts cleanly without mutating the file.
        val overflowStco = ByteArray(12).apply {
            ByteBuffer.wrap(this).order(ByteOrder.BIG_ENDIAN).apply {
                putInt(4, 1)
                putInt(8, 0xFFFF_FFFE.toInt()) // 4_294_967_294 -> adding positive delta overflows UInt32!
            }
        }
        val overflowMoov = box32("moov", box32("trak", box32("mdia", box32("minf", box32("stbl", box32("stco", overflowStco))))))
        val overflowBytes = ftyp + overflowMoov + box32("mdat", mdatPayload)
        val overflowFile = tempFolder.newFile("overflow_stco.m4a").apply { writeBytes(overflowBytes) }
        assertFalse(
            AudioTagWriter.write(
                overflowFile,
                AudioTagPayload(title = "Should Abort", artist = "Overflow", album = "Test"),
            )
        )
        assertArrayEquals(overflowBytes, overflowFile.readBytes())
    }

    @Test
    fun streamingTagWritesPreserveLargeFlacMp3AndMp4PayloadsByteForByte() {
        val largePayloadSize = 1_500_000
        val deterministicAudio = ByteArray(largePayloadSize) { i -> ((i * 31 + 17) and 0xFF).toByte() }
        // Make first 4 bytes valid MP3 sync / FLAC frame marker
        deterministicAudio[0] = 0xFF.toByte()
        deterministicAudio[1] = 0xFB.toByte()
        deterministicAudio[2] = 0x90.toByte()
        deterministicAudio[3] = 0x00

        // 1. Large FLAC
        val flacHeader = ByteArrayOutputStream().apply {
            write("fLaC".toByteArray(Charsets.US_ASCII))
            write(0x80); write(0x00); write(0x00); write(34)
            write(ByteArray(34))
        }.toByteArray()
        val largeFlac = tempFolder.newFile("large.flac").apply {
            outputStream().use { out ->
                out.write(flacHeader)
                out.write(deterministicAudio)
            }
        }
        assertTrue(
            AudioTagWriter.write(
                largeFlac,
                AudioTagPayload(title = "Big FLAC", artist = "Stream Artist", album = "Big Album", artworkBytes = samplePng),
            )
        )
        val flacBytes = largeFlac.readBytes()
        val flacTail = flacBytes.copyOfRange(flacBytes.size - largePayloadSize, flacBytes.size)
        assertArrayEquals(deterministicAudio, flacTail)
        assertEquals("Big FLAC", AudioTagWriter.readEmbeddedSummary(largeFlac).title)

        // 2. Large MP3
        val largeMp3 = tempFolder.newFile("large.mp3").apply {
            writeBytes(deterministicAudio)
        }
        assertTrue(
            AudioTagWriter.write(
                largeMp3,
                AudioTagPayload(title = "Big MP3", artist = "Stream Artist", album = "Big Album", artworkBytes = sampleJpeg),
            )
        )
        val mp3Bytes = largeMp3.readBytes()
        val mp3Tail = mp3Bytes.copyOfRange(mp3Bytes.size - largePayloadSize, mp3Bytes.size)
        assertArrayEquals(deterministicAudio, mp3Tail)
        assertEquals("Big MP3", AudioTagWriter.readEmbeddedSummary(largeMp3).title)

        // 3. Large MP4
        fun box(type: String, payload: ByteArray): ByteArray {
            val out = ByteArray(8 + payload.size)
            ByteBuffer.wrap(out).order(ByteOrder.BIG_ENDIAN).apply {
                putInt(out.size)
                put(type.toByteArray(Charsets.ISO_8859_1), 0, 4)
                put(payload)
            }
            return out
        }
        val ftyp = box("ftyp", "M4A \u0000\u0000\u0000\u0000M4A mp42".toByteArray(Charsets.ISO_8859_1))
        val stcoPlaceholder = ByteArray(12).apply {
            ByteBuffer.wrap(this).order(ByteOrder.BIG_ENDIAN).putInt(4, 1)
        }
        val moov = box("moov", box("trak", box("mdia", box("minf", box("stbl", box("stco", stcoPlaceholder))))))
        val origMdatPayloadOffset = ftyp.size + moov.size + 8
        val stcoIdx = (0..(moov.size - 16)).first { i ->
            moov[i] == 's'.code.toByte() && moov[i + 1] == 't'.code.toByte() &&
                moov[i + 2] == 'c'.code.toByte() && moov[i + 3] == 'o'.code.toByte()
        }
        ByteBuffer.wrap(moov).order(ByteOrder.BIG_ENDIAN).putInt(stcoIdx + 12, origMdatPayloadOffset)
        val mdat = box("mdat", deterministicAudio)

        val largeM4a = tempFolder.newFile("large.m4a").apply {
            outputStream().use { out ->
                out.write(ftyp)
                out.write(moov)
                out.write(mdat)
            }
        }
        assertTrue(
            AudioTagWriter.write(
                largeM4a,
                AudioTagPayload(title = "Big M4A", artist = "Stream Artist", album = "Big Album", artworkBytes = samplePng),
            )
        )
        val m4aBytes = largeM4a.readBytes()
        val m4aTail = m4aBytes.copyOfRange(m4aBytes.size - largePayloadSize, m4aBytes.size)
        assertArrayEquals(deterministicAudio, m4aTail)
        assertEquals("Big M4A", AudioTagWriter.readEmbeddedSummary(largeM4a).title)
    }
}
