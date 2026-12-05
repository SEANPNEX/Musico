package com.musico.extensions

import android.net.Uri
import com.musico.cloud.CloudErrorCode
import com.musico.cloud.CloudExporter
import com.musico.cloud.CloudFolderManifest
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudHttpRequest
import com.musico.cloud.CloudHttpResponse
import com.musico.cloud.CloudPlaylistResult
import com.musico.cloud.CloudSource
import com.musico.cloud.CloudSourceException
import com.musico.cloud.CloudStreamDownloader
import com.musico.cloud.CloudStreamPurpose
import com.musico.cloud.CloudStreamResolver
import com.musico.cloud.CloudTrackMetadata
import com.musico.cloud.ResolvedStream
import com.musico.cloud.UrlConnectionCloudHttpClient
import com.musico.core.ArtworkCache
import com.musico.core.MetadataReading
import com.musico.core.Persistence
import com.musico.core.TrackMetadata
import com.musico.model.CloudTrackingInfo
import com.musico.model.LibraryRoot
import com.musico.model.RootKind
import com.musico.model.Track
import com.musico.store.LibraryException
import com.musico.store.LibraryStore
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.Executors

class CloudProviderRegistryTest {

    @get:Rule
    val tempFolder = TemporaryFolder()

    private class FakeProvider(
        override val providerId: String,
        override val displayName: String,
        override val badgeLabel: String,
        private val urlPrefix: String,
        override val supportsTree: Boolean = false,
        override val supportsCookie: Boolean = true,
        private val tracksToReturn: List<CloudTrackMetadata> = listOf(
            CloudTrackMetadata(
                remoteTrackId = "tr_1",
                title = "Fake Track",
                artist = "Fake Artist",
                album = "Fake Mix",
                durationSec = 123.0,
            )
        ),
        private val remoteIdToReturn: String = "shared-mix",
    ) : CloudSourceProvider {
        override val rootKind: RootKind = RootKind.CLOUD_EXTENSION
        override val cloudSourceSlug: String = providerId
        override val isBuiltin: Boolean = false
        override val usesFlatCloudListing: Boolean = !supportsTree

        override fun canHandle(rawInput: String): CloudUrlMatch? {
            val clean = rawInput.trim()
            if (!clean.startsWith(urlPrefix)) return null
            return CloudUrlMatch(normalizedUrl = clean, remoteId = remoteIdToReturn, kind = "playlist")
        }

        override suspend fun fetchCollection(sourceUrl: String, cookie: String?): CloudPlaylistResult =
            CloudPlaylistResult(
                source = providerId,
                remoteId = remoteIdToReturn,
                title = "$displayName Mix",
                tracks = tracksToReturn,
            )

        override suspend fun resolveStream(
            remoteTrackId: String,
            relativePath: String?,
            cookie: String?,
            forceRefresh: Boolean,
            quality: String?,
            purpose: CloudStreamPurpose,
        ): ResolvedStream = ResolvedStream(
            url = "https://cdn.example.com/$remoteTrackId.flac",
            headers = mapOf("X-Provider" to providerId),
            fileExtension = "flac",
            expiresAtEpochMs = System.currentTimeMillis() + 60_000L,
        )
    }

    private fun stubReader() = object : MetadataReading {
        override suspend fun read(uri: Uri, fileNameHint: String?): TrackMetadata = TrackMetadata()
        override suspend fun read(file: File): TrackMetadata = TrackMetadata()
    }

    private fun noopHttp() = object : CloudHttpClient {
        override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse =
            CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

        override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>): CloudHttpResponse =
            CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

        override suspend fun probeRange(url: String, headers: Map<String, String>): Int = 206
    }

    @Test
    fun v1113LibraryJsonCompatibilityMapsLegacyCloudKindsGenerically() {
        val v1113Json = """
            {
              "roots": [
                {
                  "id": "alpha-root",
                  "name": "My Alpha Mix",
                  "kind": "CLOUD_LEGACY_ALPHA",
                  "sourceUrl": "https://alpha.example/playlist?list=PL123",
                  "remoteId": "PL123"
                },
                {
                  "id": "beta-root",
                  "name": "Beta Fav",
                  "kind": "CLOUD_LEGACY_BETA",
                  "sourceUrl": "https://beta.example/1/favlist?fid=42",
                  "remoteId": "fav:42"
                },
                {
                  "id": "drive-root",
                  "name": "Drive Music",
                  "kind": "CLOUD_GOOGLE_DRIVE",
                  "sourceUrl": "https://drive.google.com/drive/folders/1Drive",
                  "remoteId": "1Drive"
                },
                {
                  "id": "local-linked",
                  "name": "Saved Local",
                  "kind": "PICKED",
                  "treeUri": "file:///tmp/music",
                  "sourceUrl": "https://alpha.example/playlist?list=PL999",
                  "linkedCloudKind": "CLOUD_LEGACY_ALPHA",
                  "trackedSubfolders": {
                    "Sub": {
                      "sourceUrl": "https://beta.example/video/ITEM12345",
                      "remoteId": "ITEM12345",
                      "cloudKind": "CLOUD_LEGACY_BETA"
                    }
                  }
                }
              ],
              "tracks": [],
              "readerVersion": 3
            }
        """.trimIndent()

        val stateDir = tempFolder.newFolder("compat_state")
        val docsDir = tempFolder.newFolder("compat_docs")
        File(stateDir, "library.json").writeText(v1113Json, Charsets.UTF_8)

        val store = LibraryStore(
            directory = stateDir,
            appFolderDir = docsDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
        )

        val roots = store.state.value.roots.associateBy { it.id }
        val alpha = roots.getValue("alpha-root")
        val beta = roots.getValue("beta-root")
        val drive = roots.getValue("drive-root")
        val localLinked = roots.getValue("local-linked")

        assertTrue(alpha.isCloud)
        assertEquals(RootKind.CLOUD_EXTENSION, alpha.kind)
        assertNull(alpha.resolvedProviderId)
        assertNull(alpha.resolvedLinkedProviderId)
        assertTrue(alpha.hasCloudMetadata)

        assertEquals(RootKind.CLOUD_EXTENSION, beta.kind)
        assertNull(beta.resolvedProviderId)
        assertEquals(CloudProviderIds.GOOGLE_DRIVE, drive.resolvedProviderId)

        assertFalse(localLinked.isCloud)
        assertTrue(localLinked.isCloudLinked)
        assertTrue(localLinked.hasCloudMetadata)
        assertEquals(RootKind.CLOUD_EXTENSION, localLinked.linkedCloudKind)
        assertEquals(RootKind.CLOUD_EXTENSION, localLinked.trackingFor("Sub")?.cloudKind)

        val legacyManifestJson = """
            {
              "sourceURL": "https://alpha.example/playlist?list=PL123",
              "remoteID": "PL123",
              "cloudKind": "CLOUD_LEGACY_ALPHA",
              "lastSyncedEpochMs": 1000,
              "tracks": { "v1": "01.m4a" }
            }
        """.trimIndent()
        val decodedManifest = Persistence.json.decodeFromString<CloudFolderManifest>(legacyManifestJson)
        assertNull(decodedManifest.providerId)
        assertEquals("CLOUD_LEGACY_ALPHA", decodedManifest.cloudKind)
    }

    @Test
    fun registryClassifiesBuiltinsExtensionsAndManualHints() {
        val registry = CloudProviderRegistry()
        // Bare app rejects unregistered external URLs/IDs while Google Drive remains built-in
        assertNull(registry.classifyUrl("https://alpha.example/playlist?list=PL1234567890"))
        assertNull(registry.classifyUrl("https://beta.example/video/ITEM12345"))
        assertNull(registry.classifyUrl("PL1234567890"))
        assertNull(registry.classifyUrl("ITEM12345"))
        assertNull(registry.previewProvider("https://a.example/abc12345"))
        assertNull(registry.previewProvider("https://b.example/abc123"))
        assertEquals(CloudProviderIds.GOOGLE_DRIVE, registry.classifyUrl("https://drive.google.com/drive/folders/1DriveRoot")?.provider?.providerId)
        assertEquals(1, registry.builtinProviders().size)

        val extA = FakeProvider("ext.com.example.a", "Alpha Source", "Alpha", "https://alpha.test/")
        val extB = FakeProvider("ext.com.example.b", "Beta Source", "Beta", "https://beta.test/")
        val alphaExt = FakeProvider("ext.alpha-source", "Alpha Ext", "Alpha", "https://alpha.example/")
        val betaExt = FakeProvider("ext.beta-source", "Beta Ext", "Beta", "https://beta.example/")
        registry.setExtensionProviders(listOf(extA, extB, alphaExt, betaExt))

        assertEquals("ext.alpha-source", registry.classifyUrl("https://alpha.example/playlist?list=PL1234567890")?.provider?.providerId)
        assertEquals("ext.beta-source", registry.classifyUrl("https://beta.example/video/ITEM12345")?.provider?.providerId)
        assertEquals(CloudProviderIds.GOOGLE_DRIVE, registry.classifyUrl("https://drive.google.com/drive/folders/1DriveRoot")?.provider?.providerId)
        assertEquals("ext.com.example.a", registry.classifyUrl("https://alpha.test/list/1")?.provider?.providerId)
        assertEquals("ext.com.example.b", registry.classifyUrl("https://beta.test/list/2", providerIdHint = "ext.com.example.b")?.provider?.providerId)
        assertNull(registry.classifyUrl("https://beta.test/list/2", providerIdHint = "ext.com.example.a"))

        try {
            registry.classifyUrl("https://missing.test/list/1", providerIdHint = "ext.missing")
            fail("Expected EXTENSION_UNAVAILABLE")
        } catch (err: CloudSourceException) {
            assertEquals(CloudErrorCode.EXTENSION_UNAVAILABLE, err.code)
        }
    }

    @Test
    fun legacyCloudHandoffResolvesToMatchingExtensionsByUrlAndReturnsMissingWithoutPlugins() {
        val registry = CloudProviderRegistry()
        val legacyAlphaRoot = LibraryRoot(
            id = "legacy-alpha",
            name = "Legacy Alpha",
            kind = RootKind.CLOUD_EXTENSION,
            sourceUrl = "https://alpha.example/playlist?list=PL123",
            remoteId = "PL123",
            providerId = "builtin.legacy_alpha",
        )
        val legacyBetaRoot = LibraryRoot(
            id = "legacy-beta",
            name = "Legacy Beta",
            kind = RootKind.CLOUD_EXTENSION,
            sourceUrl = "https://beta.example/video/ITEM12345",
            remoteId = "ITEM12345",
            providerId = null,
        )
        val alphaTracking = CloudTrackingInfo(
            sourceUrl = "https://alpha.example/playlist?list=PL123",
            remoteId = "PL123",
            cloudKind = RootKind.CLOUD_EXTENSION,
            providerId = "builtin.legacy_alpha",
        )
        val betaTracking = CloudTrackingInfo(
            sourceUrl = "https://beta.example/video/ITEM12345",
            remoteId = "ITEM12345",
            cloudKind = RootKind.CLOUD_EXTENSION,
            providerId = null,
        )
        val alphaTrack = Track(
            id = "alpha_t1",
            rootId = legacyAlphaRoot.id,
            relativePath = "legacy_alpha/vid1",
            title = "Alpha Song",
            artist = "Artist",
            album = "Alpha",
            albumArtist = "Artist",
            durationSec = 100.0,
            fileSize = 0L,
            modifiedEpochMs = 0L,
            dateAddedEpochMs = 1L,
            cloudSource = "legacy_alpha",
            remoteTrackId = "vid1",
        )
        val betaTrack = Track(
            id = "beta_t1",
            rootId = legacyBetaRoot.id,
            relativePath = "legacy_beta/ITEM12345",
            title = "Beta Song",
            artist = "Creator",
            album = "Beta",
            albumArtist = "Creator",
            durationSec = 100.0,
            fileSize = 0L,
            modifiedEpochMs = 0L,
            dateAddedEpochMs = 1L,
            cloudSource = "legacy_beta",
            remoteTrackId = "ITEM12345",
        )

        // Without plugins installed, legacy cloud roots resolve to null / MISSING
        assertEquals(CloudProviderAvailability.MISSING, registry.availabilityFor("builtin.legacy_alpha"))
        assertEquals(CloudProviderAvailability.AVAILABLE, registry.availabilityFor(CloudProviderIds.GOOGLE_DRIVE))
        assertNull(registry.providerForRoot(legacyAlphaRoot))
        assertNull(registry.providerForRoot(legacyBetaRoot))
        assertNull(registry.providerForTracking(alphaTracking))
        assertNull(registry.providerForTracking(betaTracking))
        assertNull(registry.providerForTrack(alphaTrack, legacyAlphaRoot))
        assertNull(registry.providerForTrack(betaTrack, legacyBetaRoot))

        // Register URL-compatible extensions -> legacy roots/tracks/tracking resolve cleanly by sourceUrl
        val alphaExt = FakeProvider("ext.alpha-source", "Alpha Source", "Alpha", "https://alpha.example/")
        val betaExt = FakeProvider("ext.beta-source", "Beta Source", "Beta", "https://beta.example/")
        registry.setExtensionProviders(listOf(alphaExt, betaExt))

        assertEquals(CloudProviderAvailability.AVAILABLE, registry.availabilityFor("ext.alpha-source"))
        assertEquals(CloudProviderAvailability.AVAILABLE, registry.availabilityFor("ext.beta-source"))
        assertEquals(alphaExt, registry.providerForRoot(legacyAlphaRoot))
        assertEquals(betaExt, registry.providerForRoot(legacyBetaRoot))
        assertEquals(alphaExt, registry.providerForTracking(alphaTracking))
        assertEquals(betaExt, registry.providerForTracking(betaTracking))
        assertEquals(alphaExt, registry.providerForTrack(alphaTrack, legacyAlphaRoot))
        assertEquals(betaExt, registry.providerForTrack(betaTrack, legacyBetaRoot))

        // Alternate compatible extension matching sourceUrl also resolves providerForRoot / providerForTracking / providerForTrack
        val customBeta = FakeProvider("ext.custom-beta", "Custom Beta", "Beta", "https://beta.example/")
        registry.setExtensionProviders(listOf(customBeta))
        assertEquals(customBeta, registry.providerForRoot(legacyBetaRoot))
        assertEquals(customBeta, registry.providerForTracking(betaTracking))
        assertEquals(customBeta, registry.providerForTrack(betaTrack, legacyBetaRoot))
    }

    @Test
    fun jsExtensionCloudProviderMatchesUrlPatternsCaseInsensitivelyAndInMultiUrlShareText() = runBlocking {
        val stateDir = tempFolder.newFolder("js_case_state")
        val registry = CloudProviderRegistry()
        val extStore = ExtensionStore(
            stateDir = stateDir,
            httpClient = noopHttp(),
            providerRegistry = registry,
            appVersion = "1.0.0-test",
        )
        val script = """
            'use strict';
            var manifest = {
              apiVersion: 1,
              id: 'beta-case-test',
              name: 'Beta Case Test',
              version: '1.0.0',
              capabilities: ['playlist', 'stream'],
              urlPatterns: ['^https?://(www\\.|m\\.|space\\.)?beta\\.example/', '^ITEM[0-9A-Za-z]{8}$'],
              permissions: { hosts: ['www.beta.example'] }
            };
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'ITEM12345678' };
            }
            async function fetchCollection(ctx, req) {
              return { remoteId: 'ITEM12345678', title: 'Test', tracks: [] };
            }
            async function resolveStream(ctx, req) {
              return { url: 'https://www.beta.example/audio.m4a', expiresAtMs: Date.now() + 60000 };
            }
            module.exports = { manifest: manifest, canHandle: canHandle, fetchCollection: fetchCollection, resolveStream: resolveStream };
        """.trimIndent()
        val staged = extStore.stageFromBytes(script.toByteArray(Charsets.UTF_8), "beta-case.musico.js").getOrThrow()
        extStore.installStaged(staged, enableImmediately = true)

        // Lowercase "item..." matches "^ITEM[0-9A-Za-z]{8}$" case-insensitively
        val lowerItem = registry.classifyUrl("item12345678")
        assertNotNull(lowerItem)
        assertEquals("ext.beta-case-test", lowerItem!!.provider.providerId)

        // Uppercase domain matches case-insensitively
        val upperUrl = registry.classifyUrl("HTTPS://WWW.BETA.EXAMPLE/video/ITEM12345678")
        assertNotNull(upperUrl)
        assertEquals("ext.beta-case-test", upperUrl!!.provider.providerId)

        // Multi-URL share text where first URL is unrelated still resolves to extension
        val multiShare = "Promo https://example.com/post check https://www.beta.example/video/ITEM12345678。"
        assertEquals("ext.beta-case-test", registry.previewProvider(multiShare)?.providerId)
        assertEquals("https://www.beta.example/video/ITEM12345678", registry.classifyUrl(multiShare)?.normalizedUrl)
        assertEquals(listOf("ext.beta-case-test"), registry.compatibleProvidersForUrl(multiShare).map { it.providerId })
    }

    @Test
    fun libraryStoreDedupesByKindProviderIdAndRemoteIdAndPreservesDataWhenDisabledOrMissing() = runBlocking {
        val stateDir = tempFolder.newFolder("dedupe_state")
        val docsDir = tempFolder.newFolder("dedupe_docs")
        val registry = CloudProviderRegistry()
        var extAEnabled = true
        var extAInstalled = true
        registry.extensionStatusLookup = { pid ->
            if (pid == "ext.com.alpha") {
                when {
                    !extAInstalled -> CloudProviderAvailability.MISSING
                    !extAEnabled -> CloudProviderAvailability.DISABLED
                    else -> CloudProviderAvailability.AVAILABLE
                }
            } else {
                CloudProviderAvailability.MISSING
            }
        }

        val extA = FakeProvider("ext.com.alpha", "Alpha", "Alpha", "https://alpha.test/", remoteIdToReturn = "shared-id")
        val extB = FakeProvider("ext.com.beta", "Beta", "Beta", "https://beta.test/", remoteIdToReturn = "shared-id")
        registry.setExtensionProviders(listOf(extA, extB))

        val store = LibraryStore(
            directory = stateDir,
            appFolderDir = docsDir,
            reader = stubReader(),
            artwork = ArtworkCache(File(stateDir, "art")),
            cloudHttpClient = noopHttp(),
            providerRegistry = registry,
        )

        assertTrue(store.addCloudRoot("https://alpha.test/pl/1").isSuccess)
        // Same (kind=CLOUD_EXTENSION, remoteId="shared-id") under a DIFFERENT providerId succeeds!
        assertTrue(store.addCloudRoot("https://beta.test/pl/1").isSuccess)
        // Same (kind, providerId, remoteId) is rejected as DuplicateRoot.
        val dup = store.addCloudRoot("https://alpha.test/pl/other")
        assertEquals(LibraryException.DuplicateRoot, dup.exceptionOrNull())

        val alphaRoot = store.state.value.roots.first { it.resolvedProviderId == "ext.com.alpha" }
        val alphaTrack = store.state.value.tracks.first { it.rootId == alphaRoot.id }
        val pid = store.createPlaylist("Keep Me")
        store.addToPlaylist(listOf(alphaTrack.id), pid)
        store.toggleFavourite(alphaTrack.id)
        assertTrue(store.isAvailable(alphaRoot))

        // Disable extension -> root becomes unavailable, but tracks, playlists, and favourites remain intact.
        extAEnabled = false
        registry.unregisterExtensionProvider("ext.com.alpha")
        store.refreshAvailability()
        store.rescan()

        assertFalse(store.isAvailable(alphaRoot))
        assertEquals(CloudProviderAvailability.DISABLED, store.cloudProviderAvailability(alphaRoot))
        assertNotNull(store.track(alphaTrack.id))
        assertEquals(listOf(alphaTrack.id), store.state.value.playlists.first { it.id == pid }.trackIds)
        assertTrue(store.isFavourite(alphaTrack.id))

        // Resolving stream while disabled throws EXTENSION_UNAVAILABLE.
        val resolver = CloudStreamResolver(registry)
        try {
            resolver.resolve(alphaTrack, alphaRoot)
            fail("Expected EXTENSION_UNAVAILABLE")
        } catch (err: CloudSourceException) {
            assertEquals(CloudErrorCode.EXTENSION_UNAVAILABLE, err.code)
        }

        // Uninstall extension -> availability reports MISSING, still non-destructive.
        extAInstalled = false
        assertEquals(CloudProviderAvailability.MISSING, store.cloudProviderAvailability(alphaRoot))
        assertNotNull(store.track(alphaTrack.id))

        // Re-enable extension -> root and stream resolution recover.
        extAInstalled = true
        extAEnabled = true
        registry.registerExtensionProvider(extA)
        store.refreshAvailability()
        assertTrue(store.isAvailable(alphaRoot))
        val stream = resolver.resolve(alphaTrack, alphaRoot)
        assertEquals("https://cdn.example.com/tr_1.flac", stream.url)
        assertEquals("flac", stream.fileExtension)
    }

    @Test
    fun cloudExporterWritesExtensionProviderIdAndHonorsStreamFileExtension() = runBlocking {
        val registry = CloudProviderRegistry()
        val ext = FakeProvider("ext.com.export", "ExportExt", "ExportEx", "https://export.test/")
        registry.registerExtensionProvider(ext)
        val resolver = CloudStreamResolver(registry)
        val downloadedHeaders = mutableListOf<Map<String, String>>()
        val exporter = CloudExporter(
            context = null,
            cloudResolver = resolver,
            downloader = CloudStreamDownloader { _, headers, out ->
                downloadedHeaders.add(headers)
                out.write("flac-bytes".toByteArray())
            },
            providerRegistry = registry,
        )

        val root = LibraryRoot(
            id = "ext_root",
            name = "ExportExt Mix",
            kind = RootKind.CLOUD_EXTENSION,
            sourceUrl = "https://export.test/pl/1",
            remoteId = "pl_1",
            providerId = "ext.com.export",
        )
        val track = Track(
            id = "t1",
            rootId = root.id,
            relativePath = "ext.com.export/tr_1",
            title = "Lossless Tune",
            artist = "Artist",
            album = "Album",
            albumArtist = "Artist",
            durationSec = 100.0,
            fileSize = 0L,
            modifiedEpochMs = 0L,
            dateAddedEpochMs = 1L,
            cloudSource = "ext.com.export",
            remoteTrackId = "tr_1",
        )

        val parentDir = tempFolder.newFolder("export_parent")
        val summary = exporter.exportPlaylist(listOf(track), root, parentDir, "ExtExport")
        assertEquals(1, summary.savedCount)
        val exportedFile = File(summary.targetDir, "Lossless Tune.flac")
        assertTrue(exportedFile.exists())
        val manifest = CloudExporter.loadManifest(summary.targetDir!!)
        assertEquals("ext.com.export", manifest?.providerId)
        assertEquals(RootKind.CLOUD_EXTENSION.name, manifest?.cloudKind)
        assertEquals("ext.com.export", downloadedHeaders.single()["X-Provider"])
    }

    @Test
    fun urlConnectionGenericRequestEnforcesRedirectsHeaderStrippingSizeCapAndBase64() = runBlocking {
        val capturedAuthByPath = mutableMapOf<String, Map<String, String>>()
        val server = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val executor = Executors.newSingleThreadExecutor()
        val port = server.localPort

        executor.submit {
            while (!server.isClosed) {
                val socket = runCatching { server.accept() }.getOrNull() ?: break
                runCatching {
                    val reader = BufferedReader(InputStreamReader(socket.getInputStream()))
                    val requestLine = reader.readLine() ?: ""
                    val path = requestLine.split(" ").getOrElse(1) { "/" }
                    val hdrs = linkedMapOf<String, String>()
                    while (true) {
                        val line = reader.readLine() ?: break
                        if (line.isEmpty()) break
                        val colon = line.indexOf(':')
                        if (colon > 0) {
                            hdrs[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim()
                        }
                    }
                    capturedAuthByPath[path] = hdrs

                    val out = socket.getOutputStream()
                    when {
                        path == "/hop-cross-host" -> {
                            val resp = "HTTP/1.1 302 Found\r\nLocation: http://localhost:$port/final-cross\r\nContent-Length: 0\r\n\r\n"
                            out.write(resp.toByteArray())
                        }
                        path == "/final-cross" -> {
                            val body = "hello-redirect".toByteArray()
                            val resp = "HTTP/1.1 200 OK\r\nX-Custom-Hdr: Val\r\nContent-Length: ${body.size}\r\n\r\n"
                            out.write(resp.toByteArray())
                            out.write(body)
                        }
                        path.startsWith("/loop/") -> {
                            val n = path.removePrefix("/loop/").toInt()
                            val resp = "HTTP/1.1 302 Found\r\nLocation: /loop/${n + 1}\r\nContent-Length: 0\r\n\r\n"
                            out.write(resp.toByteArray())
                        }
                        path == "/large-2mb" -> {
                            val body = ByteArray(2 * 1024 * 1024) { 'A'.code.toByte() }
                            val resp = "HTTP/1.1 200 OK\r\nContent-Length: ${body.size}\r\n\r\n"
                            out.write(resp.toByteArray())
                            out.write(body)
                        }
                        else -> {
                            out.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".toByteArray())
                        }
                    }
                    out.flush()
                    socket.close()
                }
            }
        }

        try {
            val client = UrlConnectionCloudHttpClient()

            // 1. Cross-host redirect strips Cookie & Authorization, normalizes response headers to lowercase, includes bytesBase64 <= 1MB.
            val crossRes = client.request(
                CloudHttpRequest(
                    method = "GET",
                    url = "http://127.0.0.1:$port/hop-cross-host",
                    headers = mapOf("Cookie" to "secret=1", "Authorization" to "Bearer tok", "X-Keep" to "yes"),
                    followRedirects = true,
                )
            )
            assertEquals(200, crossRes.status)
            assertEquals("hello-redirect", crossRes.text)
            assertEquals("Val", crossRes.headers["x-custom-hdr"])
            assertNotNull(crossRes.bytesBase64)
            assertTrue(capturedAuthByPath["/hop-cross-host"]?.containsKey("cookie") == true)
            assertFalse(capturedAuthByPath["/final-cross"]?.containsKey("cookie") == true)
            assertFalse(capturedAuthByPath["/final-cross"]?.containsKey("authorization") == true)
            assertEquals("yes", capturedAuthByPath["/final-cross"]?.get("x-keep"))

            // 2. > 1 MB omits bytesBase64 unless returnBytes == true.
            val bigDefault = client.request(CloudHttpRequest(url = "http://127.0.0.1:$port/large-2mb", returnBytes = false))
            assertEquals(200, bigDefault.status)
            assertEquals(2 * 1024 * 1024, bigDefault.text.length)
            assertNull(bigDefault.bytesBase64)

            val bigWithBytes = client.request(CloudHttpRequest(url = "http://127.0.0.1:$port/large-2mb", returnBytes = true))
            assertNotNull(bigWithBytes.bytesBase64)

            // 3. > 10 redirect hops fails with NETWORK_ERROR.
            try {
                client.request(CloudHttpRequest(url = "http://127.0.0.1:$port/loop/0", followRedirects = true))
                fail("Expected too many redirects error")
            } catch (err: CloudSourceException) {
                assertEquals(CloudErrorCode.NETWORK_ERROR, err.code)
            }
        } finally {
            runCatching { server.close() }
            executor.shutdownNow()
        }
    }
}
