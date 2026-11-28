package com.musico.core

import android.net.Uri
import com.musico.cloud.CloudAudioCache
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudHttpResponse
import com.musico.cloud.CloudMetadataProbePrefs
import com.musico.cloud.CloudMetadataProber
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudProbeNetworkMonitor
import com.musico.cloud.CloudQualityOption
import com.musico.cloud.CloudSource
import com.musico.cloud.CloudStreamDownloader
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.GoogleDriveClient
import com.musico.cloud.ResolvedStream
import com.musico.cloud.UrlConnectionCloudHttpClient
import com.musico.extensions.CloudMetadataMode
import com.musico.extensions.CloudProviderRegistry
import com.musico.extensions.CloudSourceProvider
import com.musico.extensions.CloudUrlMatch
import com.musico.extensions.ExtTrack
import com.musico.extensions.ExtensionCapability
import com.musico.extensions.ExtensionManifest
import com.musico.extensions.ExtensionState
import com.musico.extensions.InstalledExtension
import com.musico.extensions.JsExtensionCloudProvider
import com.musico.extensions.QuickJsExtensionRuntime
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.model.TrackMetadataOrigin
import com.musico.store.LibraryStore
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CopyOnWriteArrayList

class CloudMetadataParsingTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    // =========================================================================
    // 1. Models & Extension Manifest Contract
    // =========================================================================

    @Test
    fun cloudMetadataModeDefaultsAndManifestDeserializationWork() {
        val defaultManifest = Persistence.json.decodeFromString<ExtensionManifest>(
            """
            {
              "apiVersion": 1,
              "id": "demo_api",
              "name": "Demo API",
              "version": "1.0.0",
              "entry": "main.js",
              "capabilities": ["playlist", "stream"]
            }
            """.trimIndent(),
        )
        assertNull(defaultManifest.metadataMode)
        assertEquals(CloudMetadataMode.API_PROVIDED, defaultManifest.effectiveMetadataMode)

        val fileEmbeddedManifest = Persistence.json.decodeFromString<ExtensionManifest>(
            """
            {
              "apiVersion": 1,
              "id": "demo_drive",
              "name": "Demo Drive",
              "version": "1.0.0",
              "entry": "main.js",
              "metadataMode": "file_embedded",
              "capabilities": ["playlist", "stream"]
            }
            """.trimIndent(),
        )
        assertEquals(CloudMetadataMode.FILE_EMBEDDED, fileEmbeddedManifest.metadataMode)
        assertEquals(CloudMetadataMode.FILE_EMBEDDED, fileEmbeddedManifest.effectiveMetadataMode)

        val unknownManifest = Persistence.json.decodeFromString<ExtensionManifest>(
            """
            {
              "apiVersion": 1,
              "id": "demo_unknown",
              "name": "Demo Unknown",
              "version": "1.0.0",
              "entry": "main.js",
              "metadataMode": "future_mode",
              "capabilities": ["playlist", "stream"]
            }
            """.trimIndent(),
        )
        assertEquals(CloudMetadataMode.API_PROVIDED, unknownManifest.effectiveMetadataMode)
    }

    @Test
    fun cloudSourceProvidersExposeExpectedMetadataModesAndUnknownArtistFallback() {
        val registry = CloudProviderRegistry()
        val driveProvider = registry.providerForRoot(
            LibraryRoot(id = "r_drive", name = "Drive", kind = RootKind.CLOUD_GOOGLE_DRIVE)
        )!!
        assertEquals(CloudMetadataMode.FILE_EMBEDDED, driveProvider.metadataMode)

        val manifest = ExtensionManifest(
            apiVersion = 1,
            id = "webdav_ext",
            name = "WebDAV",
            version = "1.0.0",
            entry = "main.js",
            metadataMode = CloudMetadataMode.FILE_EMBEDDED,
            capabilities = listOf(ExtensionCapability.PLAYLIST, ExtensionCapability.STREAM),
        )
        val installed = InstalledExtension(
            manifest = manifest,
            state = ExtensionState(id = manifest.id, enabled = true),
            scriptSource = "",
        )
        val extProvider = JsExtensionCloudProvider(
            extension = installed,
            runtime = QuickJsExtensionRuntime(UrlConnectionCloudHttpClient()),
        )
        assertEquals(CloudMetadataMode.FILE_EMBEDDED, extProvider.metadataMode)

        val mapped = extProvider.mapTrack(
            track = ExtTrack(
                remoteTrackId = "file_1",
                title = "01 - Track Title",
                artist = "",
                remoteFileSize = 123456L,
            ),
            defaultAlbum = "WebDAV Folder",
            defaultFolderPath = "",
            indexFallback = 0,
        )
        assertEquals("Unknown Artist", mapped.artist)
        assertEquals(123456L, mapped.remoteFileSize)
    }

    @Test
    fun trackMetadataOriginPrecedenceAndLegacyInferenceFollowSpec() {
        assertTrue(TrackMetadataOrigin.FILENAME_FALLBACK < TrackMetadataOrigin.PROVIDER_LISTING)
        assertTrue(TrackMetadataOrigin.PROVIDER_LISTING < TrackMetadataOrigin.EMBEDDED_TAGS)
        assertTrue(TrackMetadataOrigin.EMBEDDED_TAGS < TrackMetadataOrigin.USER_OVERRIDE)

        val track = Track(
            id = "t1",
            rootId = "r1",
            relativePath = "a.flac",
            title = "A",
            artist = "Unknown Artist",
            album = "Album",
            albumArtist = "Unknown Artist",
            durationSec = 10.0,
            fileSize = 100L,
            modifiedEpochMs = 0L,
            dateAddedEpochMs = 0L,
            metadataOrigin = TrackMetadataOrigin.FILENAME_FALLBACK,
            remoteFileSize = 9999L,
        )
        val encoded = Persistence.json.encodeToString(track)
        assertTrue(encoded.contains("\"filename_fallback\""))
        assertTrue(encoded.contains("9999"))
        val decoded = Persistence.json.decodeFromString<Track>(encoded)
        assertEquals(TrackMetadataOrigin.FILENAME_FALLBACK, decoded.metadataOrigin)
        assertEquals(9999L, decoded.remoteFileSize)

        // Legacy inference cases (metadataOrigin == null)
        val legacyGdrivePlaceholder = track.copy(
            metadataOrigin = null,
            cloudSource = CloudSource.GOOGLE_DRIVE,
            artist = "Google Drive",
            durationSec = 180.0,
            genre = "Rock",
        )
        assertEquals(TrackMetadataOrigin.FILENAME_FALLBACK, legacyGdrivePlaceholder.effectiveMetadataOrigin())

        val legacyGdriveUnprobed = track.copy(
            metadataOrigin = null,
            cloudSource = CloudSource.GOOGLE_DRIVE,
            artist = "Some Guessed Artist",
            durationSec = 0.0,
            artworkKey = null,
            genre = "",
            hasEmbeddedLyrics = false,
        )
        assertEquals(TrackMetadataOrigin.FILENAME_FALLBACK, legacyGdriveUnprobed.effectiveMetadataOrigin())

        val legacyGdriveEnriched = track.copy(
            metadataOrigin = null,
            cloudSource = CloudSource.GOOGLE_DRIVE,
            artist = "Real Artist",
            durationSec = 205.0,
            genre = "Jazz",
        )
        assertEquals(TrackMetadataOrigin.EMBEDDED_TAGS, legacyGdriveEnriched.effectiveMetadataOrigin())

        val legacyOtherCloud = track.copy(
            metadataOrigin = null,
            cloudSource = CloudSource.YOUTUBE,
        )
        assertEquals(TrackMetadataOrigin.PROVIDER_LISTING, legacyOtherCloud.effectiveMetadataOrigin())

        val legacyLocal = track.copy(
            metadataOrigin = null,
            cloudSource = null,
        )
        assertEquals(TrackMetadataOrigin.EMBEDDED_TAGS, legacyLocal.effectiveMetadataOrigin())
    }

    // =========================================================================
    // 2. FilenameMetadataParser & GoogleDriveClient
    // =========================================================================

    @Test
    fun filenameMetadataParserHandlesTrackNumbersAndDelimitersCorrectly() {
        val p1 = FilenameMetadataParser.parse("01 - Yoasobi - Idol.flac")
        assertEquals(1, p1.trackNumber)
        assertEquals("Yoasobi", p1.artist)
        assertEquals("Idol", p1.title)

        val p2 = FilenameMetadataParser.parse("02. Artist Name – Song Title.mp3")
        assertEquals(2, p2.trackNumber)
        assertEquals("Artist Name", p2.artist)
        assertEquals("Song Title", p2.title)

        val p3 = FilenameMetadataParser.parse("03_Artist — Full Width Dash.m4a")
        assertEquals(3, p3.trackNumber)
        assertEquals("Artist", p3.artist)
        assertEquals("Full Width Dash", p3.title)

        val p4 = FilenameMetadataParser.parse("1-04 A-Ha － Take On Me.opus")
        assertEquals(4, p4.trackNumber)
        assertEquals("A-Ha", p4.artist)
        assertEquals("Take On Me", p4.title)

        val p5 = FilenameMetadataParser.parse("(12) Composer - Nocturne in E-Flat.wav")
        assertEquals(12, p5.trackNumber)
        assertEquals("Composer", p5.artist)
        assertEquals("Nocturne in E-Flat", p5.title)

        // Unspaced hyphens MUST NOT be split
        val unspaced = FilenameMetadataParser.parse("Self-Control.mp3")
        assertNull(unspaced.trackNumber)
        assertNull(unspaced.artist)
        assertEquals("Self-Control", unspaced.title)

        val touhou = FilenameMetadataParser.parse("05. U.N.Owen Was Her?.flac")
        assertEquals(5, touhou.trackNumber)
        assertNull(touhou.artist)
        assertEquals("U.N.Owen Was Her?", touhou.title)
    }

    @Test
    fun googleDriveClientUsesUnknownArtistFallbackCapturesSizeAndContentRangeLength() = runBlocking {
        val ivd = """[["f1","02 - Studio Artist - Night Drive.flac","audio/flac"],["f2","Self-Control.mp3","audio/mpeg"]]"""
        val escapedIvd = ivd.replace("\"", "\\\"")
        val fakeClient = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse {
                return when {
                    url.contains("drive/folders/folder_abc") -> CloudHttpResponse(
                        statusCode = 200,
                        finalUrl = url,
                        headers = emptyMap(),
                        bodyBytes = """<html><head><title>OST - Google Drive</title></head><body><script>window['_DRIVE_ivd']='$escapedIvd';</script></body></html>""".toByteArray(),
                    )
                    url.contains("googleapis.com/drive/v3/files") -> CloudHttpResponse(
                        statusCode = 200,
                        finalUrl = url,
                        headers = emptyMap(),
                        bodyBytes = """{"files":[{"id":"f1","name":"02 - Studio Artist - Night Drive.flac","mimeType":"audio/flac","size":"5432109"},{"id":"f2","name":"Self-Control.mp3","mimeType":"audio/mpeg","size":"3141592"}]}""".toByteArray(),
                    )
                    url.contains("drive.usercontent.google.com/download") -> CloudHttpResponse(
                        statusCode = 206,
                        finalUrl = url,
                        headers = mapOf(
                            "Content-Type" to listOf("audio/flac"),
                            "Content-Range" to listOf("bytes 0-0/5432109"),
                        ),
                        bodyBytes = byteArrayOf(0x66),
                    )
                    else -> CloudHttpResponse(404, url, emptyMap(), ByteArray(0))
                }
            }

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>): CloudHttpResponse =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>): Int = 404
        }
        val driveClient = GoogleDriveClient(fakeClient)
        val playlist = driveClient.fetchPlaylist("https://drive.google.com/drive/folders/folder_abc")
        val f1 = playlist.tracks.first { it.remoteTrackId.startsWith("f1") }
        val f2 = playlist.tracks.first { it.remoteTrackId.startsWith("f2") }
        assertEquals("Studio Artist", f1.artist)
        assertEquals("Night Drive", f1.title)
        assertEquals(2, f1.trackNumber)
        assertEquals("Unknown Artist", f2.artist)
        assertEquals("Self-Control", f2.title)

        // Ensure Content-Range total length is captured in ResolvedStream
        val stream = driveClient.resolveStream(f1.remoteTrackId)
        assertEquals(5432109L, stream.contentLength)
    }

    // =========================================================================
    // 3. Magic-Byte Sniffing, HttpRangeByteSource, & AudioHeaderParser
    // =========================================================================

    @Test
    fun magicByteSnifferAndCloudAudioCacheIgnoreWrongExtensions() {
        val flacBytes = buildFlacFixture(
            title = "Real FLAC",
            artist = "FLAC Artist",
            album = "FLAC Album",
            albumArtist = "Album Artist",
            genre = "Ambient",
            trackNumber = 4,
            discNumber = 2,
            durationSec = 198.0,
            lyrics = "[00:01.00]Hello FLAC",
            coverBytes = createPngBytes(),
        )
        assertEquals(AudioContainerFormat.FLAC, AudioHeaderParser.sniffFormat(flacBytes))

        val id3Flac = "ID3".toByteArray(Charsets.US_ASCII) +
            byteArrayOf(3, 0, 0, 0, 0, 0, 0) +
            flacBytes
        assertEquals(AudioContainerFormat.FLAC, AudioHeaderParser.sniffFormat(id3Flac))

        val cacheDir = tempFolder.newFolder("cloud_cache_sniff")
        val cache = CloudAudioCache(cacheDir)
        val cached = cache.storeBytes("trk_wrong_ext", qualityId = null, fileExtension = "mp3", bytes = flacBytes)!!
        assertEquals("flac", cached.extension)
        assertTrue(cached.exists())
        assertTrue(FolderScanner.AUDIO_EXTENSIONS.containsAll(GoogleDriveClient.SUPPORTED_AUDIO_EXTENSIONS))
    }

    @Test
    fun audioHeaderParserExtractsFlacId3v2Mp4TailMoovOggOpusWavAndAiff() {
        val cover = createPngBytes()

        // 1. FLAC
        val flacBytes = buildFlacFixture(
            title = "Flac Song",
            artist = "Flac Artist",
            album = "Flac Album",
            albumArtist = "Flac AA",
            genre = "Electronic",
            trackNumber = 7,
            discNumber = 2,
            durationSec = 215.0,
            lyrics = "Line 1\nLine 2",
            coverBytes = cover,
        )
        val flacParsed = AudioHeaderParser.parse(flacBytes)
        assertEquals(AudioContainerFormat.FLAC, flacParsed.format)
        assertEquals("Flac Song", flacParsed.metadata.title)
        assertEquals("Flac Artist", flacParsed.metadata.artist)
        assertEquals("Flac Album", flacParsed.metadata.album)
        assertEquals("Flac AA", flacParsed.metadata.albumArtist)
        assertEquals("Electronic", flacParsed.metadata.genre)
        assertEquals(7, flacParsed.metadata.trackNumber)
        assertEquals(2, flacParsed.metadata.discNumber)
        assertEquals(215.0, flacParsed.metadata.durationSec, 0.2)
        assertEquals("Line 1\nLine 2", flacParsed.metadata.lyrics)
        assertArrayEquals(cover, flacParsed.metadata.artwork)

        // 2. ID3v2.3 + MP3 MPEG frame duration
        val mp3Bytes = buildId3v23Mp3Fixture(
            title = "MP3 Title",
            artist = "MP3 Artist",
            album = "MP3 Album",
            albumArtist = "MP3 AA",
            genre = "Synthwave",
            trackNumber = 3,
            discNumber = 1,
            lyrics = "[00:10.00]Synth",
            coverBytes = cover,
            frameCount = 500,
        )
        val mp3Parsed = AudioHeaderParser.parse(mp3Bytes)
        assertEquals(AudioContainerFormat.MP3, mp3Parsed.format)
        assertEquals("MP3 Title", mp3Parsed.metadata.title)
        assertEquals("MP3 Artist", mp3Parsed.metadata.artist)
        assertEquals("MP3 Album", mp3Parsed.metadata.album)
        assertEquals("MP3 AA", mp3Parsed.metadata.albumArtist)
        assertEquals("Synthwave", mp3Parsed.metadata.genre)
        assertEquals(3, mp3Parsed.metadata.trackNumber)
        assertEquals(1, mp3Parsed.metadata.discNumber)
        assertEquals("[00:10.00]Synth", mp3Parsed.metadata.lyrics)
        assertArrayEquals(cover, mp3Parsed.metadata.artwork)
        assertTrue(mp3Parsed.metadata.durationSec > 10.0)

        // 3. Non-faststart MP4/M4A with moov AFTER large mdat (> 300 KB) over HttpRangeByteSource
        val m4aBytes = buildTailMoovM4aFixture(
            mdatPaddingSize = 360 * 1024,
            title = "M4A Tail Title",
            artist = "M4A Artist",
            album = "M4A Album",
            albumArtist = "M4A AA",
            genre = "Indie",
            trackNumber = 9,
            discNumber = 3,
            durationSec = 142.5,
            lyrics = "M4A Lyrics",
            coverBytes = cover,
        )
        val rangeRequests = CopyOnWriteArrayList<String>()
        val rangeHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>): CloudHttpResponse =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>): Int = 206

            override suspend fun getRange(
                url: String,
                headers: Map<String, String>,
                maxBytes: Int,
            ): CloudHttpResponse {
                val range = headers["Range"] ?: "bytes=0-${m4aBytes.size - 1}"
                rangeRequests.add(range)
                val spec = range.removePrefix("bytes=")
                val start = spec.substringBefore('-').toInt()
                val reqEnd = spec.substringAfter('-').toIntOrNull() ?: (m4aBytes.size - 1)
                val endInclusive = reqEnd.coerceAtMost(m4aBytes.size - 1)
                val slice = if (start <= endInclusive) m4aBytes.copyOfRange(start, endInclusive + 1) else ByteArray(0)
                return CloudHttpResponse(
                    statusCode = 206,
                    finalUrl = url,
                    headers = mapOf("Content-Range" to listOf("bytes $start-$endInclusive/${m4aBytes.size}")),
                    bodyBytes = slice,
                )
            }
        }
        val m4aRemote = runBlocking {
            AudioHeaderParser.parseRemote(
                httpClient = rangeHttp,
                url = "https://cdn.example.com/audio.bin",
                knownSize = m4aBytes.size.toLong(),
            )
        }
        assertEquals(AudioContainerFormat.M4A, m4aRemote.format)
        assertEquals(m4aBytes.size.toLong(), m4aRemote.discoveredSize)
        assertEquals("M4A Tail Title", m4aRemote.metadata.title)
        assertEquals("M4A Artist", m4aRemote.metadata.artist)
        assertEquals("M4A Album", m4aRemote.metadata.album)
        assertEquals("M4A AA", m4aRemote.metadata.albumArtist)
        assertEquals("Indie", m4aRemote.metadata.genre)
        assertEquals(9, m4aRemote.metadata.trackNumber)
        assertEquals(3, m4aRemote.metadata.discNumber)
        assertEquals(142.5, m4aRemote.metadata.durationSec, 0.2)
        assertEquals("M4A Lyrics", m4aRemote.metadata.lyrics)
        assertArrayEquals(cover, m4aRemote.metadata.artwork)
        assertTrue("Expected tail range seek, requests=$rangeRequests", rangeRequests.size >= 2)

        // 4. Ogg Opus
        val opusBytes = buildOggOpusFixture(
            title = "Opus Title",
            artist = "Opus Artist",
            album = "Opus Album",
            durationSec = 45.0,
        )
        val opusParsed = AudioHeaderParser.parse(opusBytes)
        assertEquals(AudioContainerFormat.OPUS, opusParsed.format)
        assertEquals("Opus Title", opusParsed.metadata.title)
        assertEquals("Opus Artist", opusParsed.metadata.artist)
        assertEquals("Opus Album", opusParsed.metadata.album)
        assertEquals(45.0, opusParsed.metadata.durationSec, 0.5)

        // 5. WAV
        val wavBytes = buildWavFixture(
            title = "Wav Title",
            artist = "Wav Artist",
            album = "Wav Album",
            durationSec = 12.0,
        )
        val wavParsed = AudioHeaderParser.parse(wavBytes)
        assertEquals(AudioContainerFormat.WAV, wavParsed.format)
        assertEquals("Wav Title", wavParsed.metadata.title)
        assertEquals("Wav Artist", wavParsed.metadata.artist)
        assertEquals("Wav Album", wavParsed.metadata.album)
        assertEquals(12.0, wavParsed.metadata.durationSec, 0.1)

        // 6. AIFF
        val aiffBytes = buildAiffFixture(
            title = "Aiff Title",
            artist = "Aiff Artist",
            durationSec = 8.0,
        )
        val aiffParsed = AudioHeaderParser.parse(aiffBytes)
        assertEquals(AudioContainerFormat.AIFF, aiffParsed.format)
        assertEquals("Aiff Title", aiffParsed.metadata.title)
        assertEquals("Aiff Artist", aiffParsed.metadata.artist)
        assertEquals(8.0, aiffParsed.metadata.durationSec, 0.1)
    }

    @Test
    fun httpRangeByteSourceEnforces4MbBudgetLimit() {
        val source = HttpRangeByteSource(
            url = "https://example.com/huge.flac",
            initialTotalSize = 20L * 1024L * 1024L,
            maxBudgetBytes = 512 * 1024L,
            initialWindowBytes = 256 * 1024,
            chunkSizeBytes = 256 * 1024,
        ) { start, end ->
            val len = (end - start + 1).toInt()
            HttpRangeByteSource.RangeFetchResult(
                statusCode = 206,
                bytes = ByteArray(len) { 0x11 },
                contentRangeStart = start,
                contentRangeTotal = 20L * 1024L * 1024L,
            )
        }
        assertTrue(source.seek(0L))
        assertTrue(source.seek(300 * 1024L))
        assertEquals(256 * 1024, source.readAvailable(256 * 1024).size)
        // Next read beyond 512 KB budget stops fetching
        assertTrue(source.seek(600 * 1024L))
        assertEquals(0, source.readAvailable(1024).size)
        assertEquals(512 * 1024L, source.bytesFetched)
    }

    // =========================================================================
    // 4. CloudMetadataProber, Provenance Precedence, & Export Subfolders
    // =========================================================================

    @Test
    fun cloudMetadataProberRespectsWifiGatePrioritizesFolderAndIgnoresWifiGateOnPlayback() = runBlocking {
        val prefs = CloudMetadataProbePrefs(null)
        val unmeteredState = MutableStateFlow(false)
        val monitor = object : CloudProbeNetworkMonitor {
            override val isUnmeteredFlow: StateFlow<Boolean> = unmeteredState.asStateFlow()
            override fun isUnmeteredAvailable(): Boolean = unmeteredState.value
        }

        val flacA = buildFlacFixture("Song A", "Artist A", "Album A", "Artist A", "Pop", 1, 1, 100.0)
        val flacB = buildFlacFixture("Song B", "Artist B", "Album B", "Artist B", "Jazz", 2, 1, 120.0)
        val probedOrder = CopyOnWriteArrayList<String>()
        var failTrackC = true

        val httpClient = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>): CloudHttpResponse =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>): Int = 206

            override suspend fun getRange(url: String, headers: Map<String, String>, maxBytes: Int): CloudHttpResponse {
                if (url.endsWith("fail_c")) {
                    if (failTrackC) return CloudHttpResponse(500, url, emptyMap(), ByteArray(0))
                    return CloudHttpResponse(206, url, mapOf("Content-Range" to listOf("bytes 0-${flacA.size - 1}/${flacA.size}")), flacA)
                }
                val bytes = if (url.endsWith("track_b")) flacB else flacA
                return CloudHttpResponse(
                    statusCode = 206,
                    finalUrl = url,
                    headers = mapOf("Content-Range" to listOf("bytes 0-${bytes.size - 1}/${bytes.size}")),
                    bodyBytes = bytes,
                )
            }
        }

        val root = LibraryRoot(id = "r_drive", name = "Drive", kind = RootKind.CLOUD_GOOGLE_DRIVE)
        val tracks = mutableMapOf(
            "t_a" to Track("t_a", "r_drive", "Other/a.flac", "a", "Unknown Artist", "Drive", "Unknown Artist", durationSec = 0.0, fileSize = 0L, modifiedEpochMs = 0L, dateAddedEpochMs = 1L, cloudSource = CloudSource.GOOGLE_DRIVE, remoteTrackId = "track_a", metadataOrigin = TrackMetadataOrigin.FILENAME_FALLBACK),
            "t_b" to Track("t_b", "r_drive", "Viewed/b.flac", "b", "Unknown Artist", "Drive", "Unknown Artist", durationSec = 0.0, fileSize = 0L, modifiedEpochMs = 0L, dateAddedEpochMs = 1L, cloudSource = CloudSource.GOOGLE_DRIVE, remoteTrackId = "track_b", metadataOrigin = TrackMetadataOrigin.FILENAME_FALLBACK),
            "t_c" to Track("t_c", "r_drive", "Other/c.flac", "c", "Unknown Artist", "Drive", "Unknown Artist", durationSec = 0.0, fileSize = 0L, modifiedEpochMs = 0L, dateAddedEpochMs = 1L, cloudSource = CloudSource.GOOGLE_DRIVE, remoteTrackId = "fail_c", metadataOrigin = TrackMetadataOrigin.FILENAME_FALLBACK),
        )

        val prober = CloudMetadataProber(
            httpClient = httpClient,
            providerRegistry = CloudProviderRegistry(),
            audioCache = null,
            prefs = prefs,
            networkMonitor = monitor,
            resolveStream = { track, _ ->
                ResolvedStream(url = "https://cdn.test/${track.remoteTrackId}", expiresAtEpochMs = System.currentTimeMillis() + 60_000L)
            },
            lookupTrackAndRoot = { id -> tracks[id]?.let { it to root } },
            listCandidateTrackIds = {
                tracks.values
                    .filter { it.effectiveMetadataOrigin() == TrackMetadataOrigin.FILENAME_FALLBACK }
                    .map { CloudMetadataProber.CloudProbeCandidate(it.id, it.rootId, it.folderPath) }
            },
            onProbeSucceeded = { trackId, result ->
                probedOrder.add(trackId)
                tracks[trackId] = tracks[trackId]!!.copy(
                    title = result.metadata.title ?: tracks[trackId]!!.title,
                    artist = result.metadata.artist ?: tracks[trackId]!!.artist,
                    durationSec = result.metadata.durationSec,
                    metadataOrigin = TrackMetadataOrigin.EMBEDDED_TAGS,
                )
            },
            maxWorkers = 1,
        )

        try {
            prober.prioritizeFolder("r_drive", "Viewed")
            prober.scheduleCandidatesFromStore()
            delay(150)
            // Wi-Fi only is true by default and unmetered is false -> zero background probes yet
            assertTrue(probedOrder.isEmpty())

            // Immediate playback probe bypasses Wi-Fi gate!
            assertTrue(prober.probeTrackNow("t_a", ignoreWifiGate = true))
            assertEquals("Artist A", tracks["t_a"]?.artist)

            // Flip Wi-Fi on -> auto-resumes pending t_b (prioritized) and attempts t_c (which fails)
            unmeteredState.value = true
            val deadline = System.currentTimeMillis() + 3_000L
            while ("t_b" !in probedOrder && System.currentTimeMillis() < deadline) {
                delay(25)
            }
            assertTrue("t_b" in probedOrder)
            assertEquals("Artist B", tracks["t_b"]?.artist)
            delay(100)
            assertFalse("t_c" in probedOrder)

            // After fixing server & clearing failures, manual reschedule retries t_c
            failTrackC = false
            prober.clearFailuresAndReschedule()
            val deadline2 = System.currentTimeMillis() + 3_000L
            while ("t_c" !in probedOrder && System.currentTimeMillis() < deadline2) {
                delay(25)
            }
            assertTrue("t_c" in probedOrder)
        } finally {
            prober.close()
        }
    }

    @Test
    fun libraryStorePreservesProvenancePrecedenceAndReprobesOnRemoteSizeChange() = runBlocking {
        val stateDir = tempFolder.newFolder("prov_state")
        val appDir = tempFolder.newFolder("prov_app")
        val artCache = ArtworkCache(tempFolder.newFolder("prov_art"))
        val audioCache = CloudAudioCache(tempFolder.newFolder("prov_audio_cache"))

        var currentSize = 1000L
        val fakeProvider = object : CloudSourceProvider {
            override val providerId: String = "ext.custom_embed"
            override val displayName: String = "Custom Embed"
            override val badgeLabel: String = "CE"
            override val isBuiltin: Boolean = false
            override val supportsTree: Boolean = false
            override val supportsCookie: Boolean = false
            override val usesFlatCloudListing: Boolean = true
            override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
            override val cloudSourceSlug: String = "ext.custom_embed"
            override val metadataMode: CloudMetadataMode = CloudMetadataMode.FILE_EMBEDDED
            override val availableQualities: List<CloudQualityOption> = emptyList()
            override val defaultStreamQualityId: String? = null
            override val defaultDownloadQualityId: String? = null
            override fun canHandle(rawInput: String): CloudUrlMatch? =
                if (rawInput.startsWith("https://embed.test/")) CloudUrlMatch(normalizedUrl = rawInput) else null

            override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult {
                return CloudPlaylistResult(
                    source = cloudSourceSlug,
                    remoteId = "col1",
                    title = "Embed Collection",
                    tracks = listOf(
                        CloudTrackMetadata(
                            remoteTrackId = "e1",
                            title = "File Guess",
                            artist = "Unknown Artist",
                            album = "Embed Collection",
                            durationSec = 0.0,
                            relativePath = "sub/File Guess.flac",
                            remoteFileSize = currentSize,
                        ),
                    ),
                )
            }

            override suspend fun resolveStream(
                remoteTrackId: String,
                relativePath: String?,
                cookie: String?,
                forceRefresh: Boolean,
                quality: String?,
                purpose: CloudStreamPurpose,
            ): ResolvedStream = ResolvedStream(
                url = "https://embed.test/stream/$remoteTrackId",
                expiresAtEpochMs = System.currentTimeMillis() + 60_000L,
            )
        }

        val registry = CloudProviderRegistry().apply {
            registerExtensionProvider(fakeProvider)
        }
        val flacBytes = buildFlacFixture("Tagged Title", "Tagged Artist", "Tagged Album", "Tagged AA", "Rock", 5, 1, 200.0)
        val store = LibraryStore(
            directory = stateDir,
            appFolderDir = appDir,
            reader = StubMetadataReader,
            artwork = artCache,
            context = null,
            providerRegistry = registry,
            cloudAudioCache = audioCache,
            enableCloudMetadataProbing = false,
        )

        assertTrue(store.addCloudRoot("https://embed.test/col1").isSuccess)
        val initial = store.state.value.tracks.single()
        assertEquals(TrackMetadataOrigin.FILENAME_FALLBACK, initial.effectiveMetadataOrigin())
        assertEquals(1000L, initial.remoteFileSize)

        // Generalized FILE_EMBEDDED enrichment via cached audio file
        audioCache.storeBytes(initial.id, null, "flac", flacBytes)
        val enriched = store.enrichCloudTrackFromFile(initial.id, audioCache.latestCachedFile(initial.id)!!)!!
        assertEquals(TrackMetadataOrigin.EMBEDDED_TAGS, enriched.effectiveMetadataOrigin())
        assertEquals("Tagged Artist", enriched.artist)

        // Rescan with unchanged remoteFileSize retains EMBEDDED_TAGS
        store.rescan()
        val afterSameSize = store.state.value.tracks.single()
        assertEquals(TrackMetadataOrigin.EMBEDDED_TAGS, afterSameSize.effectiveMetadataOrigin())
        assertEquals("Tagged Artist", afterSameSize.artist)

        // Remove cached file & simulate remote file size change -> resets to FILENAME_FALLBACK for re-probing!
        audioCache.latestCachedFile(initial.id)?.delete()
        currentSize = 2000L
        store.rescan()
        val afterNewSize = store.state.value.tracks.single()
        assertEquals(2000L, afterNewSize.remoteFileSize)
        assertEquals(TrackMetadataOrigin.FILENAME_FALLBACK, afterNewSize.effectiveMetadataOrigin())
        assertEquals("Unknown Artist", afterNewSize.artist)

        // User override beats all subsequent rescans
        store.updateTrackMetadata(afterNewSize.id, artist = "Custom Override Artist")
        val overridden = store.state.value.tracks.single()
        assertEquals(TrackMetadataOrigin.USER_OVERRIDE, overridden.effectiveMetadataOrigin())
        currentSize = 3000L
        store.rescan()
        val afterOverrideRescan = store.state.value.tracks.single()
        assertEquals(TrackMetadataOrigin.USER_OVERRIDE, afterOverrideRescan.effectiveMetadataOrigin())
        assertEquals("Custom Override Artist", afterOverrideRescan.artist)
    }

    @Test
    fun cloudExporterPreservesNestedSubfoldersAndSniffsMagicBytes() = runBlocking {
        val root = LibraryRoot(id = "r_tree", name = "MultiDrive", kind = RootKind.CLOUD_GOOGLE_DRIVE, sourceUrl = "https://drive.google.com/drive/folders/abc")
        val flacBytes = buildFlacFixture("Track One", "Artist One", "Album", "Artist One", "Pop", 1, 1, 60.0)
        val wavBytes = buildWavFixture("Track Two", "Artist Two", "Album", 30.0)

        val t1 = Track("id1", root.id, "Disc 1/Track One.bin", "Track One", "Artist One", "Album", "Artist One", durationSec = 60.0, fileSize = 0L, modifiedEpochMs = 0L, dateAddedEpochMs = 1L, cloudSource = CloudSource.GOOGLE_DRIVE, remoteTrackId = "r1")
        val t2 = Track("id2", root.id, "Disc 2/Bonus:Side/Track Two.bin", "Track Two", "Artist Two", "Album", "Artist Two", durationSec = 30.0, fileSize = 0L, modifiedEpochMs = 0L, dateAddedEpochMs = 2L, cloudSource = CloudSource.GOOGLE_DRIVE, remoteTrackId = "r2")

        val resolver = object : CloudStreamResolver(CloudProviderRegistry()) {
            override suspend fun resolve(track: Track, root: LibraryRoot?, forceRefresh: Boolean, purpose: CloudStreamPurpose, requestedQualityId: String?): ResolvedStream =
                ResolvedStream(url = "https://drive.test/${track.remoteTrackId}", mimeType = "application/octet-stream", fileExtension = "mp3", expiresAtEpochMs = System.currentTimeMillis() + 60_000L)
        }
        val exporter = CloudExporter(
            context = null,
            cloudResolver = resolver,
            providerRegistry = CloudProviderRegistry(),
            downloader = object : CloudStreamDownloader {
                override suspend fun download(url: String, headers: Map<String, String>, output: OutputStream) {
                    output.write(if (url.endsWith("r1")) flacBytes else wavBytes)
                }
            },
        )

        val exportParent = tempFolder.newFolder("export_parent")
        val summary = exporter.exportPlaylist(
            tracks = listOf(t1, t2),
            root = root,
            parentDir = exportParent,
            folderName = "MultiDrive",
        )
        assertEquals(2, summary.savedCount)
        assertEquals(0, summary.failedCount)
        val outDir = summary.targetDir!!
        assertTrue(File(outDir, "Disc 1/Track One.flac").isFile)
        assertTrue(File(outDir, "Disc 2/Bonus_Side/Track Two.wav").isFile)
        val manifest = CloudExporter.loadManifest(outDir)!!
        assertEquals("Disc 1/Track One.flac", manifest.tracks["r1"])
        assertEquals("Disc 2/Bonus_Side/Track Two.wav", manifest.tracks["r2"])
    }

    // =========================================================================
    // Test Media Builders & Stubs
    // =========================================================================

    private object StubMetadataReader : MetadataReading {
        override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata = TrackMetadata()
        override suspend fun read(file: File): TrackMetadata = TrackMetadata()
    }

    private fun createPngBytes(): ByteArray = byteArrayOf(
        0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x02, 0x00, 0x00, 0x00,
    )

    private fun buildFlacFixture(
        title: String,
        artist: String,
        album: String,
        albumArtist: String,
        genre: String,
        trackNumber: Int,
        discNumber: Int,
        durationSec: Double,
        lyrics: String? = null,
        coverBytes: ByteArray? = null,
    ): ByteArray {
        val sampleRate = 44100
        val totalSamples = (durationSec * sampleRate).toLong()
        val streamInfo = ByteArray(34)
        streamInfo[10] = ((sampleRate ushr 12) and 0xFF).toByte()
        streamInfo[11] = ((sampleRate ushr 4) and 0xFF).toByte()
        streamInfo[12] = (((sampleRate and 0x0F) shl 4) or 0x02 or (15 shl 0)).toByte() // 2 ch, 16-bit
        streamInfo[13] = (((15 and 0x01) shl 7) or ((totalSamples ushr 32) and 0x0F).toInt()).toByte()
        streamInfo[14] = ((totalSamples ushr 24) and 0xFF).toByte()
        streamInfo[15] = ((totalSamples ushr 16) and 0xFF).toByte()
        streamInfo[16] = ((totalSamples ushr 8) and 0xFF).toByte()
        streamInfo[17] = (totalSamples and 0xFF).toByte()

        val comments = mutableListOf(
            "TITLE=$title",
            "ARTIST=$artist",
            "ALBUM=$album",
            "ALBUMARTIST=$albumArtist",
            "GENRE=$genre",
            "TRACKNUMBER=$trackNumber",
            "DISCNUMBER=$discNumber",
        )
        if (lyrics != null) comments.add("LYRICS=$lyrics")
        val vcOut = ByteArrayOutputStream()
        val vendor = "musico-test".toByteArray(Charsets.UTF_8)
        vcOut.writeLe32(vendor.size)
        vcOut.write(vendor)
        vcOut.writeLe32(comments.size)
        for (c in comments) {
            val cb = c.toByteArray(Charsets.UTF_8)
            vcOut.writeLe32(cb.size)
            vcOut.write(cb)
        }
        val vcBytes = vcOut.toByteArray()

        val picBytes = coverBytes?.let { img ->
            val p = ByteArrayOutputStream()
            p.writeBe32(3) // front cover
            val mime = "image/png".toByteArray(Charsets.US_ASCII)
            p.writeBe32(mime.size)
            p.write(mime)
            p.writeBe32(0)
            p.writeBe32(1)
            p.writeBe32(1)
            p.writeBe32(24)
            p.writeBe32(0)
            p.writeBe32(img.size)
            p.write(img)
            p.toByteArray()
        }

        val out = ByteArrayOutputStream()
        out.write("fLaC".toByteArray(Charsets.US_ASCII))
        fun writeBlock(type: Int, isLast: Boolean, payload: ByteArray) {
            val headerByte = ((if (isLast) 0x80 else 0) or (type and 0x7F)).toByte()
            out.write(byteArrayOf(
                headerByte,
                ((payload.size ushr 16) and 0xFF).toByte(),
                ((payload.size ushr 8) and 0xFF).toByte(),
                (payload.size and 0xFF).toByte(),
            ))
            out.write(payload)
        }
        writeBlock(0, false, streamInfo)
        writeBlock(4, picBytes == null, vcBytes)
        if (picBytes != null) {
            writeBlock(6, true, picBytes)
        }
        return out.toByteArray()
    }

    private fun buildId3v23Mp3Fixture(
        title: String,
        artist: String,
        album: String,
        albumArtist: String,
        genre: String,
        trackNumber: Int,
        discNumber: Int,
        lyrics: String,
        coverBytes: ByteArray,
        frameCount: Int,
    ): ByteArray {
        val frames = ByteArrayOutputStream()
        fun addTextFrame(id: String, value: String) {
            val payload = byteArrayOf(3) + value.toByteArray(Charsets.UTF_8)
            frames.write(id.toByteArray(Charsets.US_ASCII))
            frames.writeBe32(payload.size)
            frames.write(0)
            frames.write(0)
            frames.write(payload)
        }
        addTextFrame("TIT2", title)
        addTextFrame("TPE1", artist)
        addTextFrame("TALB", album)
        addTextFrame("TPE2", albumArtist)
        addTextFrame("TCON", genre)
        addTextFrame("TRCK", "$trackNumber/10")
        addTextFrame("TPOS", "$discNumber/2")

        // USLT
        val usltPayload = ByteArrayOutputStream().apply {
            write(3)
            write("eng".toByteArray(Charsets.US_ASCII))
            write(0)
            write(lyrics.toByteArray(Charsets.UTF_8))
        }.toByteArray()
        frames.write("USLT".toByteArray(Charsets.US_ASCII))
        frames.writeBe32(usltPayload.size)
        frames.write(0)
        frames.write(0)
        frames.write(usltPayload)

        // APIC
        val apicPayload = ByteArrayOutputStream().apply {
            write(0)
            write("image/png".toByteArray(Charsets.US_ASCII))
            write(0)
            write(3)
            write(0)
            write(coverBytes)
        }.toByteArray()
        frames.write("APIC".toByteArray(Charsets.US_ASCII))
        frames.writeBe32(apicPayload.size)
        frames.write(0)
        frames.write(0)
        frames.write(apicPayload)

        val tagBody = frames.toByteArray()
        val id3Out = ByteArrayOutputStream()
        id3Out.write("ID3".toByteArray(Charsets.US_ASCII))
        id3Out.write(byteArrayOf(3, 0, 0))
        id3Out.write(synchsafe(tagBody.size))
        id3Out.write(tagBody)

        // Append CBR 128kbps 44.1kHz MPEG1 Layer III frames (~417 bytes each)
        val frameSize = 417
        val singleFrame = ByteArray(frameSize)
        singleFrame[0] = 0xFF.toByte()
        singleFrame[1] = 0xFB.toByte()
        singleFrame[2] = 0x90.toByte() // 128 kbps, 44100 Hz
        singleFrame[3] = 0x00
        repeat(frameCount) {
            id3Out.write(singleFrame)
        }
        return id3Out.toByteArray()
    }

    private fun buildTailMoovM4aFixture(
        mdatPaddingSize: Int,
        title: String,
        artist: String,
        album: String,
        albumArtist: String,
        genre: String,
        trackNumber: Int,
        discNumber: Int,
        durationSec: Double,
        lyrics: String,
        coverBytes: ByteArray,
    ): ByteArray {
        fun atom(type: String, payload: ByteArray): ByteArray {
            val out = ByteArrayOutputStream()
            out.writeBe32(8 + payload.size)
            out.write(type.toByteArray(Charsets.ISO_8859_1))
            out.write(payload)
            return out.toByteArray()
        }
        fun dataAtom(typeFlag: Int, data: ByteArray): ByteArray {
            val payload = ByteArrayOutputStream()
            payload.writeBe32(typeFlag)
            payload.writeBe32(0)
            payload.write(data)
            return atom("data", payload.toByteArray())
        }
        fun textIlstItem(type: String, value: String): ByteArray =
            atom(type, dataAtom(1, value.toByteArray(Charsets.UTF_8)))
        fun pairIlstItem(type: String, index: Int, total: Int): ByteArray {
            val bytes = ByteArray(8)
            bytes[2] = ((index ushr 8) and 0xFF).toByte()
            bytes[3] = (index and 0xFF).toByte()
            bytes[4] = ((total ushr 8) and 0xFF).toByte()
            bytes[5] = (total and 0xFF).toByte()
            return atom(type, dataAtom(0, bytes))
        }

        val mvhdPayload = ByteArray(100)
        val timescale = 1000
        val durationUnits = (durationSec * timescale).toInt()
        ByteBuffer.wrap(mvhdPayload).order(ByteOrder.BIG_ENDIAN).apply {
            putInt(12, timescale)
            putInt(16, durationUnits)
        }
        val mvhd = atom("mvhd", mvhdPayload)

        val ilstBody = ByteArrayOutputStream().apply {
            write(textIlstItem("©nam", title))
            write(textIlstItem("©ART", artist))
            write(textIlstItem("©alb", album))
            write(textIlstItem("aART", albumArtist))
            write(textIlstItem("©gen", genre))
            write(textIlstItem("©lyr", lyrics))
            write(pairIlstItem("trkn", trackNumber, 12))
            write(pairIlstItem("disk", discNumber, 4))
            write(atom("covr", dataAtom(14, coverBytes)))
        }.toByteArray()
        val ilst = atom("ilst", ilstBody)
        val meta = atom("meta", ByteArray(4) + ilst)
        val udta = atom("udta", meta)
        val moov = atom("moov", mvhd + udta)

        val ftyp = atom("ftyp", "M4A ".toByteArray(Charsets.US_ASCII) + ByteArray(4) + "M4A isom".toByteArray(Charsets.US_ASCII))
        val mdat = atom("mdat", ByteArray(mdatPaddingSize))
        return ftyp + mdat + moov
    }

    private fun buildOggOpusFixture(
        title: String,
        artist: String,
        album: String,
        durationSec: Double,
    ): ByteArray {
        fun oggPage(payload: ByteArray, granule: Long, flags: Int, seq: Int): ByteArray {
            val out = ByteArrayOutputStream()
            out.write("OggS".toByteArray(Charsets.US_ASCII))
            out.write(0)
            out.write(flags)
            out.writeLe64(granule)
            out.writeLe32(1)
            out.writeLe32(seq)
            out.writeLe32(0)
            val segs = mutableListOf<Int>()
            var rem = payload.size
            while (rem >= 255) {
                segs.add(255)
                rem -= 255
            }
            segs.add(rem)
            out.write(segs.size)
            for (s in segs) out.write(s)
            out.write(payload)
            return out.toByteArray()
        }

        val opusHead = ByteArray(19)
        System.arraycopy("OpusHead".toByteArray(Charsets.US_ASCII), 0, opusHead, 0, 8)
        opusHead[8] = 1
        opusHead[9] = 2
        opusHead[10] = 0 // preskip = 0

        val tagsOut = ByteArrayOutputStream().apply {
            write("OpusTags".toByteArray(Charsets.US_ASCII))
            val vendor = "musico".toByteArray(Charsets.UTF_8)
            writeLe32(vendor.size)
            write(vendor)
            val entries = listOf("TITLE=$title", "ARTIST=$artist", "ALBUM=$album")
            writeLe32(entries.size)
            for (e in entries) {
                val b = e.toByteArray(Charsets.UTF_8)
                writeLe32(b.size)
                write(b)
            }
        }.toByteArray()

        val lastGranule = (durationSec * 48_000L).toLong()
        return oggPage(opusHead, 0L, 0x02, 0) +
            oggPage(tagsOut, 0L, 0x00, 1) +
            oggPage(byteArrayOf(0x01, 0x02, 0x03), lastGranule, 0x04, 2)
    }

    private fun buildWavFixture(
        title: String,
        artist: String,
        album: String,
        durationSec: Double,
    ): ByteArray {
        val byteRate = 176_400
        val dataSize = (durationSec * byteRate).toInt()
        val fmtPayload = ByteBuffer.allocate(16).order(ByteOrder.LITTLE_ENDIAN).apply {
            putShort(1)
            putShort(2)
            putInt(44_100)
            putInt(byteRate)
            putShort(4)
            putShort(16)
        }.array()

        fun infoSub(id: String, text: String): ByteArray {
            val raw = text.toByteArray(Charsets.UTF_8) + byteArrayOf(0)
            val padded = if (raw.size % 2 == 1) raw + byteArrayOf(0) else raw
            return ByteArrayOutputStream().apply {
                write(id.toByteArray(Charsets.US_ASCII))
                writeLe32(raw.size)
                write(padded)
            }.toByteArray()
        }

        val infoBody = ByteArrayOutputStream().apply {
            write("INFO".toByteArray(Charsets.US_ASCII))
            write(infoSub("INAM", title))
            write(infoSub("IART", artist))
            write(infoSub("IPRD", album))
        }.toByteArray()

        val riffBody = ByteArrayOutputStream().apply {
            write("WAVE".toByteArray(Charsets.US_ASCII))
            write("fmt ".toByteArray(Charsets.US_ASCII))
            writeLe32(fmtPayload.size)
            write(fmtPayload)
            write("LIST".toByteArray(Charsets.US_ASCII))
            writeLe32(infoBody.size)
            write(infoBody)
            write("data".toByteArray(Charsets.US_ASCII))
            writeLe32(dataSize)
            write(ByteArray(16))
        }.toByteArray()

        return ByteArrayOutputStream().apply {
            write("RIFF".toByteArray(Charsets.US_ASCII))
            writeLe32(riffBody.size)
            write(riffBody)
        }.toByteArray()
    }

    private fun buildAiffFixture(
        title: String,
        artist: String,
        durationSec: Double,
    ): ByteArray {
        val sampleRate = 44100
        val numFrames = (durationSec * sampleRate).toInt()
        val commPayload = ByteArray(18)
        ByteBuffer.wrap(commPayload).order(ByteOrder.BIG_ENDIAN).apply {
            putShort(0, 2)
            putInt(2, numFrames)
            putShort(6, 16)
            // 80-bit IEEE extended 44100.0 -> exp=0x400E, mantissa=0xAC44000000000000
            putShort(8, 0x400E.toShort())
            putLong(10, 0xAC44_0000_0000_0000UL.toLong())
        }

        fun aiffChunk(id: String, data: ByteArray): ByteArray {
            val padded = if (data.size % 2 == 1) data + byteArrayOf(0) else data
            return ByteArrayOutputStream().apply {
                write(id.toByteArray(Charsets.US_ASCII))
                writeBe32(data.size)
                write(padded)
            }.toByteArray()
        }

        val formBody = ByteArrayOutputStream().apply {
            write("AIFF".toByteArray(Charsets.US_ASCII))
            write(aiffChunk("COMM", commPayload))
            write(aiffChunk("NAME", title.toByteArray(Charsets.UTF_8)))
            write(aiffChunk("AUTH", artist.toByteArray(Charsets.UTF_8)))
        }.toByteArray()

        return ByteArrayOutputStream().apply {
            write("FORM".toByteArray(Charsets.US_ASCII))
            writeBe32(formBody.size)
            write(formBody)
        }.toByteArray()
    }

    private fun ByteArrayOutputStream.writeLe32(v: Int) {
        write(byteArrayOf(
            (v and 0xFF).toByte(),
            ((v ushr 8) and 0xFF).toByte(),
            ((v ushr 16) and 0xFF).toByte(),
            ((v ushr 24) and 0xFF).toByte(),
        ))
    }

    private fun ByteArrayOutputStream.writeLe64(v: Long) {
        for (shift in 0..56 step 8) {
            write(((v ushr shift) and 0xFF).toInt())
        }
    }

    private fun ByteArrayOutputStream.writeBe32(v: Int) {
        write(byteArrayOf(
            ((v ushr 24) and 0xFF).toByte(),
            ((v ushr 16) and 0xFF).toByte(),
            ((v ushr 8) and 0xFF).toByte(),
            (v and 0xFF).toByte(),
        ))
    }

    private fun synchsafe(v: Int): ByteArray = byteArrayOf(
        ((v ushr 21) and 0x7F).toByte(),
        ((v ushr 14) and 0x7F).toByte(),
        ((v ushr 7) and 0x7F).toByte(),
        (v and 0x7F).toByte(),
    )
}
