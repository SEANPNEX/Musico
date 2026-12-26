package com.musico.cloud

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.net.URI
import java.nio.charset.StandardCharsets
import java.util.Collections
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.KeyGenerator

class CloudHttpAndOAuthHardeningTest {

    private data class CapturedHttpRequest(
        val path: String,
        val headers: Map<String, String>,
    )

    private class LocalHttpServer(
        private val handler: (CapturedHttpRequest) -> ByteArray,
    ) : AutoCloseable {
        val server = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val port: Int get() = server.localPort
        val requests = CopyOnWriteArrayList<CapturedHttpRequest>()
        @Volatile
        private var closed = false

        private val thread = Thread({
            while (!closed) {
                val socket = try {
                    server.accept()
                } catch (_: SocketException) {
                    break
                } catch (_: Exception) {
                    break
                }
                Thread({
                    socket.use { sock ->
                        sock.soTimeout = 5_000
                        val reader = BufferedReader(InputStreamReader(sock.getInputStream(), StandardCharsets.UTF_8))
                        val requestLine = reader.readLine() ?: return@use
                        val path = requestLine.split(' ').getOrNull(1) ?: "/"
                        val headers = LinkedHashMap<String, String>()
                        while (true) {
                            val line = reader.readLine() ?: break
                            if (line.isEmpty()) break
                            val colon = line.indexOf(':')
                            if (colon > 0) {
                                headers[line.substring(0, colon).trim().lowercase()] =
                                    line.substring(colon + 1).trim()
                            }
                        }
                        val captured = CapturedHttpRequest(path, headers)
                        requests.add(captured)
                        val responseBytes = handler(captured)
                        runCatching {
                            sock.getOutputStream().write(responseBytes)
                            sock.getOutputStream().flush()
                        }
                    }
                }, "test-http-conn").apply {
                    isDaemon = true
                    start()
                }
            }
        }, "test-http-server").apply {
            isDaemon = true
            start()
        }

        override fun close() {
            closed = true
            runCatching { server.close() }
            runCatching { thread.join(1_000) }
        }
    }

    private fun httpResponse(
        status: String,
        headers: Map<String, String> = emptyMap(),
        body: ByteArray = ByteArray(0),
    ): ByteArray {
        val sb = StringBuilder()
        sb.append("HTTP/1.1 ").append(status).append("\r\n")
        for ((k, v) in headers) {
            sb.append(k).append(": ").append(v).append("\r\n")
        }
        if (headers.keys.none { it.equals("Content-Length", ignoreCase = true) }) {
            sb.append("Content-Length: ").append(body.size).append("\r\n")
        }
        sb.append("Connection: close\r\n\r\n")
        val headerBytes = sb.toString().toByteArray(StandardCharsets.UTF_8)
        return headerBytes + body
    }

    @Test
    fun urlConnectionGetAndGetRangeEnforceBodyCaps() = runBlocking {
        val oversizedSize = CLOUD_HTTP_MAX_BODY_BYTES + 65_536
        val oversizedPayload = ByteArray(oversizedSize) { 'A'.code.toByte() }
        val mediumPayload = ByteArray(1024 * 1024) { 'B'.code.toByte() }

        LocalHttpServer { req ->
            when (req.path) {
                "/oversized" -> httpResponse("200 OK", mapOf("Content-Type" to "application/octet-stream"), oversizedPayload)
                "/range-ignore" -> httpResponse("200 OK", mapOf("Content-Type" to "audio/flac"), mediumPayload)
                else -> httpResponse("404 Not Found")
            }
        }.use { srv ->
            val client = UrlConnectionCloudHttpClient(connectTimeoutMs = 5_000, readTimeoutMs = 10_000)

            // Default get() caps at CLOUD_HTTP_MAX_BODY_BYTES + 1 so CloudThumbnailCache (> 8 MiB) rejects cleanly.
            val getResp = client.get("http://127.0.0.1:${srv.port}/oversized")
            assertEquals(200, getResp.statusCode)
            assertEquals(CLOUD_HTTP_MAX_BODY_BYTES + 1, getResp.bodyBytes.size)

            // getRange() strictly honors maxBytes even when server ignores Range and replies 200 with 1 MiB.
            val rangeResp = client.getRange(
                url = "http://127.0.0.1:${srv.port}/range-ignore",
                headers = mapOf("Range" to "bytes=0-0"),
                maxBytes = GoogleDriveClient.RANGE_PROBE_MAX_BYTES,
            )
            assertEquals(200, rangeResp.statusCode)
            assertEquals(GoogleDriveClient.RANGE_PROBE_MAX_BYTES, rangeResp.bodyBytes.size)
        }
    }

    @Test
    fun crossHostRedirectsStripAuthorizationAndCookieAcrossGetRequestAndProbeRange() = runBlocking {
        LocalHttpServer { req ->
            when (req.path) {
                "/final" -> httpResponse(
                    status = "206 Partial Content",
                    headers = mapOf("Content-Type" to "audio/mpeg"),
                    body = "ok".toByteArray(),
                )
                else -> httpResponse("404 Not Found")
            }
        }.use { targetSrv ->
            LocalHttpServer { req ->
                when (req.path) {
                    "/cross" -> httpResponse(
                        status = "302 Found",
                        headers = mapOf("Location" to "http://localhost:${targetSrv.port}/final"),
                    )
                    "/same-hop" -> httpResponse(
                        status = "302 Found",
                        headers = mapOf("Location" to "/same-dest"),
                    )
                    "/same-dest" -> httpResponse("200 OK", body = "same-ok".toByteArray())
                    else -> httpResponse("404 Not Found")
                }
            }.use { originSrv ->
                val client = UrlConnectionCloudHttpClient(connectTimeoutMs = 5_000, readTimeoutMs = 5_000)
                val sensitiveHeaders = mapOf(
                    "Authorization" to "Bearer secret-token",
                    "Cookie" to "sid=supersecret",
                    "X-Custom" to "keep-me",
                )

                // 1. get() across hosts strips Authorization & Cookie
                val getResp = client.get("http://127.0.0.1:${originSrv.port}/cross", headers = sensitiveHeaders)
                assertEquals(206, getResp.statusCode)
                val getTargetReq = targetSrv.requests.last()
                assertNull("get() leaked Authorization across host", getTargetReq.headers["authorization"])
                assertNull("get() leaked Cookie across host", getTargetReq.headers["cookie"])
                assertEquals("keep-me", getTargetReq.headers["x-custom"])

                // 2. request() across hosts strips Authorization & Cookie
                val reqResp = client.request(
                    CloudHttpRequest(
                        method = "GET",
                        url = "http://127.0.0.1:${originSrv.port}/cross",
                        headers = sensitiveHeaders,
                        followRedirects = true,
                    )
                )
                assertEquals(206, reqResp.status)
                val genericTargetReq = targetSrv.requests.last()
                assertNull("request() leaked Authorization across host", genericTargetReq.headers["authorization"])
                assertNull("request() leaked Cookie across host", genericTargetReq.headers["cookie"])

                // 3. probeRange() across hosts strips Authorization & Cookie
                val probeCode = client.probeRange("http://127.0.0.1:${originSrv.port}/cross", headers = sensitiveHeaders)
                assertEquals(206, probeCode)
                val probeTargetReq = targetSrv.requests.last()
                assertNull("probeRange() leaked Authorization across host", probeTargetReq.headers["authorization"])
                assertNull("probeRange() leaked Cookie across host", probeTargetReq.headers["cookie"])

                // 4. Same-host redirect preserves Authorization & Cookie
                val sameResp = client.get("http://127.0.0.1:${originSrv.port}/same-hop", headers = sensitiveHeaders)
                assertEquals(200, sameResp.statusCode)
                val sameDestReq = originSrv.requests.last { it.path == "/same-dest" }
                assertEquals("Bearer secret-token", sameDestReq.headers["authorization"])
                assertEquals("sid=supersecret", sameDestReq.headers["cookie"])
            }
        }
    }

    @Test
    fun googleDriveOneSubfolderRootSpawnsFourWorkersAndEmitsDeltaFolderPaths() = runBlocking {
        val activeLeafWorkers = AtomicInteger(0)
        val peakLeafWorkers = AtomicInteger(0)
        val allFourInFlight = CountDownLatch(4)

        fun ivdHtml(title: String, rawJson: String): CloudHttpResponse {
            val escaped = rawJson
                .replace("\"", "\\x22")
                .replace("[", "\\x5b")
                .replace("]", "\\x5d")
            val html = """<html><head><title>$title - Google Drive</title></head><body><script>window['_DRIVE_ivd']='$escaped';</script></body></html>"""
            return CloudHttpResponse(
                statusCode = 200,
                finalUrl = "https://drive.google.com/drive/folders/mock",
                headers = mapOf("Content-Type" to listOf("text/html")),
                bodyBytes = html.toByteArray(StandardCharsets.UTF_8),
            )
        }

        val mockHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse =
                withContext(Dispatchers.IO) {
                    when {
                        url.contains("/folders/root_one") -> ivdHtml(
                            "Single Root",
                            """[[["wrap_1",["root_one"],"Wrapper","application/vnd.google-apps.folder"]]]""",
                        )
                        url.contains("/folders/wrap_1") -> ivdHtml(
                            "Wrapper",
                            """[[
                                ["leaf_1",["wrap_1"],"Leaf 1","application/vnd.google-apps.folder"],
                                ["leaf_2",["wrap_1"],"Leaf 2","application/vnd.google-apps.folder"],
                                ["leaf_3",["wrap_1"],"Leaf 3","application/vnd.google-apps.folder"],
                                ["leaf_4",["wrap_1"],"Leaf 4","application/vnd.google-apps.folder"]
                            ]]""",
                        )
                        url.contains("/folders/leaf_") -> {
                            val leafId = url.substringAfter("/folders/").substringBefore('?')
                            val now = activeLeafWorkers.incrementAndGet()
                            peakLeafWorkers.accumulateAndGet(now, ::maxOf)
                            allFourInFlight.countDown()
                            try {
                                allFourInFlight.await(3, TimeUnit.SECONDS)
                            } finally {
                                activeLeafWorkers.decrementAndGet()
                            }
                            ivdHtml(leafId, """[[["trk_$leafId",["$leafId"],"$leafId.mp3","audio/mpeg"]]]""")
                        }
                        else -> CloudHttpResponse(404, url, emptyMap(), ByteArray(0))
                    }
                }

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }

        val batches = Collections.synchronizedList(mutableListOf<DriveCrawlBatch>())
        val result = GoogleDriveClient(mockHttp).crawlProgressive(
            sourceUrl = "https://drive.google.com/drive/folders/root_one",
        ) { batch ->
            batches.add(batch)
        }

        assertEquals(4, result.tracks.size)
        assertTrue(
            "Expected all 4 workers to run concurrently after 1-subfolder root expanded, peak=${peakLeafWorkers.get()}",
            peakLeafWorkers.get() >= 4,
        )

        // First batch has root's direct subfolder only
        assertEquals(setOf("Wrapper"), batches.first().knownFolderPaths)

        // Subsequent batches emit ONLY delta paths (O(F) total across all batches)
        val allEmittedPaths = batches.flatMap { it.knownFolderPaths }
        assertEquals(
            "Expected each of the 5 folders to be emitted once (O(F) delta), got $allEmittedPaths",
            5,
            allEmittedPaths.size,
        )
        assertEquals(
            setOf("Wrapper", "Wrapper/Leaf 1", "Wrapper/Leaf 2", "Wrapper/Leaf 3", "Wrapper/Leaf 4"),
            allEmittedPaths.toSet(),
        )
    }

    @Test
    fun googleDriveRangeProbesUse256KiBCap() = runBlocking {
        val recordedGetRangeMaxBytes = CopyOnWriteArrayList<Pair<String, Int>>()
        val recordedUnboundedGets = CopyOnWriteArrayList<String>()

        val recordingHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse {
                recordedUnboundedGets.add(url)
                return when {
                    url.contains("drive.google.com/file/d/fileABC123/view") -> CloudHttpResponse(
                        statusCode = 200,
                        finalUrl = url,
                        headers = mapOf("Content-Type" to listOf("text/html")),
                        bodyBytes = "<html><head><title>Untitled - Google Drive</title></head><body></body></html>".toByteArray(),
                    )
                    else -> CloudHttpResponse(404, url, emptyMap(), ByteArray(0))
                }
            }

            override suspend fun getRange(url: String, headers: Map<String, String>, maxBytes: Int): CloudHttpResponse {
                recordedGetRangeMaxBytes.add(url to maxBytes)
                assertEquals("bytes=0-0", headers["Range"])
                return CloudHttpResponse(
                    statusCode = 206,
                    finalUrl = url,
                    headers = mapOf(
                        "Content-Type" to listOf("audio/flac"),
                        "Content-Disposition" to listOf("""attachment; filename="01 Demo.flac""""),
                        "Content-Range" to listOf("bytes 0-0/1048576"),
                    ),
                    bodyBytes = byteArrayOf(0x66),
                )
            }

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }

        // 1. fetchSingleFile + public resolveStream
        val publicClient = GoogleDriveClient(recordingHttp)
        val single = publicClient.fetchPlaylist("https://drive.google.com/file/d/fileABC123/view")
        assertEquals(1, single.tracks.size)
        publicClient.resolveStream(single.tracks.first().remoteTrackId)

        // 2. OAuth resolveAuthorizedStream
        val authedClient = GoogleDriveClient(
            httpClient = recordingHttp,
            oauthTokenProvider = { "oauth_tok_1" },
        )
        val authedStream = authedClient.resolveStream(single.tracks.first().remoteTrackId)
        assertTrue(authedStream.url.contains("alt=media"))

        assertEquals(3, recordedGetRangeMaxBytes.size)
        for ((url, cap) in recordedGetRangeMaxBytes) {
            assertEquals("Expected 256 KiB cap for $url", GoogleDriveClient.RANGE_PROBE_MAX_BYTES, cap)
        }
        assertFalse(
            "Range probes should not use unbounded get()",
            recordedUnboundedGets.any { it.contains("download") || it.contains("alt=media") },
        )
    }

    @Test
    fun oauthCipherEncryptDecryptTamperDetectionAndLegacyMigration() {
        val keyGen = KeyGenerator.getInstance("AES").apply { init(256) }
        val secretKey = keyGen.generateKey()
        val cipher = AndroidKeystoreOAuthCipher(keyProvider = { secretKey })

        val secret = "refresh_token_super_secret_value_123"
        val enc1 = cipher.encrypt(secret)
        val enc2 = cipher.encrypt(secret)
        assertTrue(enc1.startsWith(OAuthSecretCipher.PREFIX_V1))
        assertTrue(enc2.startsWith(OAuthSecretCipher.PREFIX_V1))
        assertNotEquals("GCM IV must be unique per encryption", enc1, enc2)
        assertFalse(enc1.contains(secret))
        assertEquals(secret, cipher.decrypt(enc1))
        assertEquals(secret, cipher.decrypt(enc2))

        // Legacy plaintext passes through decrypt transparently
        assertEquals("legacy_plain_token", cipher.decrypt("legacy_plain_token"))

        // Tampered ciphertext fails GCM authentication
        val tampered = enc1.dropLast(2) + (if (enc1.endsWith("AA")) "BB" else "AA")
        try {
            cipher.decrypt(tampered)
            fail("Expected tampered GCM ciphertext to fail decryption")
        } catch (_: Exception) {
            // Expected AEADBadTagException / GeneralSecurityException
        }

        // SharedPrefsGoogleDriveOAuthStorage transparent migration from legacy plaintext JSON
        val backing = AtomicReference<String?>(
            """{"clientId":"cid-legacy","clientSecret":"sec-legacy","accessToken":"acc-1","refreshToken":"ref-legacy","expiresAtEpochMs":999999,"accountEmail":"user@example.com"}"""
        )
        val storage = SharedPrefsGoogleDriveOAuthStorage(
            readRaw = { backing.get() },
            writeRaw = { backing.set(it) },
            cipher = cipher,
        )

        val migrated = storage.loadRecord()
        assertEquals("cid-legacy", migrated.clientId)
        assertEquals("sec-legacy", migrated.clientSecret)
        assertEquals("ref-legacy", migrated.refreshToken)
        assertEquals("user@example.com", migrated.accountEmail)

        val rawAfterMigration = backing.get()
        assertNotNull(rawAfterMigration)
        assertTrue("Expected migrated record to be encrypted", rawAfterMigration!!.startsWith(OAuthSecretCipher.PREFIX_V1))
        assertFalse("Encrypted storage must not contain plaintext refresh token", rawAfterMigration.contains("ref-legacy"))
        assertFalse("Encrypted storage must not contain plaintext client secret", rawAfterMigration.contains("sec-legacy"))

        // Subsequent load decrypts cleanly
        val reloaded = storage.loadRecord()
        assertEquals(migrated, reloaded)
    }

    @Test
    fun oauthConcurrentRefreshCredentialUpdateAndRevocationDoNotDeadlock() = runBlocking {
        val refreshStarted = CompletableDeferred<Unit>()
        val allowRefreshToFinish = CompletableDeferred<Unit>()
        val refreshCount = AtomicInteger(0)

        var storedRecord = GoogleDriveOAuthRecord(
            clientId = "cid-1",
            clientSecret = "sec-1",
            accessToken = "expired",
            refreshToken = "ref-1",
            expiresAtEpochMs = 1L,
        )
        val storage = object : GoogleDriveOAuthStorage {
            private val lock = Any()
            override fun loadRecord(): GoogleDriveOAuthRecord = synchronized(lock) { storedRecord }
            override fun saveRecord(record: GoogleDriveOAuthRecord) = synchronized(lock) { storedRecord = record }
        }

        // Case 1: invalid_grant revocation triggers signOutLocked() inside mutex without deadlocking
        val revokingHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(
                    statusCode = 400,
                    finalUrl = url,
                    headers = mapOf("Content-Type" to listOf("application/json")),
                    bodyBytes = """{"error":"invalid_grant","error_description":"Token revoked"}""".toByteArray(),
                )

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }
        val revokingManager = GoogleDriveOAuthManager(storage = storage, httpClient = revokingHttp)
        withTimeout(3_000L) {
            try {
                revokingManager.validAccessToken(forceRefresh = true)
                fail("Expected GoogleDriveOAuthException on invalid_grant")
            } catch (err: GoogleDriveOAuthException) {
                assertTrue(err.isRevokedOrInvalid)
            }
        }
        assertFalse(revokingManager.state.value.isSignedIn)
        assertEquals("", storage.loadRecord().refreshToken)

        // Case 2: concurrent callers + updateClientCredentials during in-flight refresh
        storedRecord = GoogleDriveOAuthRecord(
            clientId = "cid-2",
            clientSecret = "sec-2",
            accessToken = "old",
            refreshToken = "ref-2",
            expiresAtEpochMs = 1L,
        )
        val slowHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>): CloudHttpResponse {
                refreshCount.incrementAndGet()
                refreshStarted.complete(Unit)
                allowRefreshToFinish.await()
                return CloudHttpResponse(
                    statusCode = 200,
                    finalUrl = url,
                    headers = mapOf("Content-Type" to listOf("application/json")),
                    bodyBytes = """{"access_token":"fresh_concurrent_tok","expires_in":3600}""".toByteArray(),
                )
            }

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }
        val manager = GoogleDriveOAuthManager(storage = storage, httpClient = slowHttp)
        withTimeout(5_000L) {
            val d1 = async(Dispatchers.Default) { manager.validAccessToken() }
            val d2 = async(Dispatchers.Default) { manager.validAccessToken() }
            refreshStarted.await()
            // Concurrent credential update while refresh holds mutex (must not deadlock on recordLock)
            manager.updateClientCredentials("cid-2", "sec-2-updated")
            allowRefreshToFinish.complete(Unit)

            val tokens = awaitAll(d1, d2)
            assertEquals(listOf("fresh_concurrent_tok", "fresh_concurrent_tok"), tokens)
            assertEquals("Only one network refresh should execute", 1, refreshCount.get())
            assertEquals("sec-2-updated", manager.state.value.clientSecret)
            assertTrue(manager.state.value.isSignedIn)
        }
    }

    @Test
    fun oauthLoopbackServerSocketClosesImmediatelyOnCoroutineCancellation() = runBlocking {
        val listeningUri = CompletableDeferred<String>()
        val job = launch(Dispatchers.Default) {
            GoogleDriveOAuthManager.awaitLoopbackCallback(timeoutMs = 180_000) { redirectUri ->
                listeningUri.complete(redirectUri)
            }
        }

        val uri = withTimeout(3_000L) { listeningUri.await() }
        val port = URI(uri).port
        assertTrue(port > 0)

        val startMs = System.nanoTime()
        withTimeout(2_000L) {
            job.cancelAndJoin()
        }
        val elapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startMs)
        assertTrue("Expected cancellation to unblock ServerSocket.accept() promptly, took ${elapsedMs}ms", elapsedMs < 1_500L)

        // Verify the port was cleanly released by binding it again immediately.
        ServerSocket(port, 1, InetAddress.getByName("127.0.0.1")).use { rebound ->
            assertEquals(port, rebound.localPort)
        }
    }
}
