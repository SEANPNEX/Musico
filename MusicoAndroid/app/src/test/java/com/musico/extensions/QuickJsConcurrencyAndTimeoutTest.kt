package com.musico.extensions

import com.musico.cloud.CloudErrorCode
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.CloudHttpResponse
import com.musico.cloud.CloudSourceException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

class QuickJsConcurrencyAndTimeoutTest {

    private fun buildExtension(
        id: String,
        scriptSource: String,
        capabilities: List<ExtensionCapability> = listOf(ExtensionCapability.PLAYLIST, ExtensionCapability.STREAM),
        urlPatterns: List<String> = listOf("^https://conc\\.test/"),
        hosts: List<String> = listOf("conc.test"),
    ): InstalledExtension {
        val manifest = ExtensionManifest(
            apiVersion = 1,
            id = id,
            name = "Test $id",
            version = "1.0.0",
            capabilities = capabilities,
            urlPatterns = urlPatterns,
            permissions = ExtensionPermissions(hosts = hosts),
        )
        return InstalledExtension(
            manifest = manifest,
            state = ExtensionState(id = id, enabled = true, format = ExtensionPackageFormat.SINGLE_FILE),
            scriptSource = scriptSource,
        )
    }

    @Test
    fun fourConcurrentQuickJsCallsExecuteInParallel() = runBlocking {
        val singleWaitMs = 280L
        val activeCalls = AtomicInteger(0)
        val peakCalls = AtomicInteger(0)
        val allFourActive = CountDownLatch(4)

        val mockHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse {
                val cur = activeCalls.incrementAndGet()
                peakCalls.accumulateAndGet(cur, ::maxOf)
                allFourActive.countDown()
                try {
                    delay(singleWaitMs)
                } finally {
                    activeCalls.decrementAndGet()
                }
                val slug = url.substringAfterLast('/')
                return CloudHttpResponse(
                    statusCode = 200,
                    finalUrl = url,
                    headers = mapOf("Content-Type" to listOf("application/json")),
                    bodyBytes = """{"id":"$slug","title":"Title $slug"}""".toByteArray(),
                )
            }

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }

        val script = """
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'r' };
            }
            async function fetchCollection(ctx, req) {
              var res = await ctx.http.request({ method: 'GET', url: req.url });
              var data = JSON.parse(res.text);
              return { remoteId: data.id, title: data.title, tracks: [] };
            }
            module.exports = { canHandle: canHandle, fetchCollection: fetchCollection };
        """.trimIndent()
        val ext = buildExtension("com.musico.test.parallel", script)
        val runtime = QuickJsExtensionRuntime(httpClient = mockHttp, shortTimeoutMs = 5_000L, longTimeoutMs = 5_000L)

        // Warm up QuickJS native library once before timing parallel execution.
        runtime.canHandle(ext, "https://conc.test/warm", "https://conc.test/warm")

        val startNs = System.nanoTime()
        val results = (1..4).map { idx ->
            async(Dispatchers.Default) {
                runtime.fetchCollection(ext, "https://conc.test/item$idx")
            }
        }.awaitAll()
        val wallMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - startNs)

        assertEquals(listOf("Title item1", "Title item2", "Title item3", "Title item4"), results.map { it.title })
        assertTrue("Expected all 4 calls in flight concurrently, peak=${peakCalls.get()}", peakCalls.get() >= 4)
        assertTrue(
            "Expected 4 parallel calls to finish in < 2x single wait (${singleWaitMs * 2}ms), took ${wallMs}ms",
            wallMs < singleWaitMs * 2 + 180L,
        )
    }

    @Test
    fun asyncHangTimeoutReleasesPermitCleanly() = runBlocking {
        val script = """
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'ok' };
            }
            async function fetchCollection(ctx, req) {
              if (req.url.indexOf('hang') >= 0) {
                return await new Promise(function() {});
              }
              return { remoteId: 'ok', title: 'Healthy', tracks: [] };
            }
            module.exports = { canHandle: canHandle, fetchCollection: fetchCollection };
        """.trimIndent()
        val ext = buildExtension("com.musico.test.asynchang", script)
        val noopHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }
        val runtime = QuickJsExtensionRuntime(httpClient = noopHttp, shortTimeoutMs = 200L, longTimeoutMs = 200L)

        // Run 6 async hangs (> Semaphore capacity of 4) to prove permits are released cleanly every time.
        repeat(6) { idx ->
            try {
                runtime.fetchCollection(ext, "https://conc.test/hang-$idx")
                fail("Expected timeout on async hang #$idx")
            } catch (err: CloudSourceException) {
                assertEquals(CloudErrorCode.EXTENSION_RUNTIME_ERROR, err.code)
            }
        }

        // Subsequent healthy call succeeds promptly.
        val healthy = runtime.fetchCollection(ext, "https://conc.test/healthy")
        assertEquals("Healthy", healthy.title)
    }

    @Test
    fun syncLoopTimeoutAndBridgeDeadlineAbortWithoutWedgingSubsequentCalls() = runBlocking {
        val script = """
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl, remoteId: 'ok' };
            }
            async function fetchCollection(ctx, req) {
              if (req.url.indexOf('bridge-spin') >= 0) {
                while (true) {
                  ctx.crypto.md5('spin');
                }
              }
              if (req.url.indexOf('pure-spin') >= 0) {
                while (true) {}
              }
              return { remoteId: 'ok', title: 'Recovered', tracks: [] };
            }
            module.exports = { canHandle: canHandle, fetchCollection: fetchCollection };
        """.trimIndent()
        val ext = buildExtension("com.musico.test.syncloop", script)
        val noopHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }
        val runtime = QuickJsExtensionRuntime(httpClient = noopHttp, shortTimeoutMs = 200L, longTimeoutMs = 200L)

        // 1. Bridge-calling spin loop aborts via monotonic deadlineNanos inside __musicoBridge.
        val bridgeStart = System.nanoTime()
        try {
            runtime.fetchCollection(ext, "https://conc.test/bridge-spin")
            fail("Expected EXTENSION_RUNTIME_ERROR for bridge-spin")
        } catch (err: CloudSourceException) {
            assertEquals(CloudErrorCode.EXTENSION_RUNTIME_ERROR, err.code)
        }
        val bridgeElapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - bridgeStart)
        assertTrue("Bridge spin should abort promptly, took ${bridgeElapsedMs}ms", bridgeElapsedMs < 1_500L)

        // 2. Pure native while(true) loop times out promptly and quarantines its thread without wedging subsequent calls.
        val pureStart = System.nanoTime()
        try {
            runtime.fetchCollection(ext, "https://conc.test/pure-spin")
            fail("Expected EXTENSION_RUNTIME_ERROR for pure-spin")
        } catch (err: CloudSourceException) {
            assertEquals(CloudErrorCode.EXTENSION_RUNTIME_ERROR, err.code)
        }
        val pureElapsedMs = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - pureStart)
        assertTrue("Pure spin should return timeout promptly, took ${pureElapsedMs}ms", pureElapsedMs < 1_500L)

        // 3. Subsequent healthy calls (including 4 concurrent calls) still succeed without starvation.
        val recovered = (1..4).map { idx ->
            async(Dispatchers.Default) {
                runtime.fetchCollection(ext, "https://conc.test/healthy-$idx")
            }
        }.awaitAll()
        assertEquals(List(4) { "Recovered" }, recovered.map { it.title })
    }

    @Test
    fun classifyUrlAsyncAndMainThreadSyncGuardWorkCorrectly() = runBlocking {
        val script = """
            function canHandle(input) {
              return { matched: true, normalizedUrl: input.extractedUrl + '#norm', remoteId: 'id-42', kind: 'playlist' };
            }
            async function fetchCollection(ctx, req) {
              return { remoteId: 'id-42', title: 'List', tracks: [] };
            }
            module.exports = { canHandle: canHandle, fetchCollection: fetchCollection };
        """.trimIndent()
        val ext = buildExtension("com.musico.test.asyncclassify", script)
        val noopHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(200, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }
        val runtime = QuickJsExtensionRuntime(httpClient = noopHttp, shortTimeoutMs = 2_000L, longTimeoutMs = 2_000L)
        val simulateMainThread = AtomicBoolean(true)
        val provider = JsExtensionCloudProvider(
            extension = ext,
            runtime = runtime,
            isMainThread = { simulateMainThread.get() },
        )
        val registry = CloudProviderRegistry()
        registry.registerExtensionProvider(provider)

        // Sync canHandle / classifyUrl MUST NOT block when on Main Looper
        assertNull(provider.canHandle("https://conc.test/abc"))
        assertNull(registry.classifyUrl("https://conc.test/abc"))

        // Async canHandleAsync / classifyUrlAsync works non-blockingly even when simulateMainThread=true
        val asyncMatch = provider.canHandleAsync("https://conc.test/abc")
        assertNotNull(asyncMatch)
        assertEquals("https://conc.test/abc#norm", asyncMatch!!.normalizedUrl)
        assertEquals("id-42", asyncMatch.remoteId)

        val classified = registry.classifyUrlAsync("https://conc.test/abc")
        assertNotNull(classified)
        assertEquals(provider.providerId, classified!!.provider.providerId)
        assertEquals("https://conc.test/abc#norm", classified.normalizedUrl)
        assertEquals("id-42", classified.remoteId)

        // Off-main sync canHandle still works for legacy non-Main callers
        simulateMainThread.set(false)
        assertEquals("https://conc.test/abc#norm", provider.canHandle("https://conc.test/abc")?.normalizedUrl)
    }

    @Test
    fun jsExtensionTreeCrawlOneSubfolderRootSpawnsFourWorkersAndEmitsDeltaFolderPaths() = runBlocking {
        val activeLeaves = AtomicInteger(0)
        val peakLeaves = AtomicInteger(0)
        val fourInFlight = CountDownLatch(4)

        val mockHttp = object : CloudHttpClient {
            override suspend fun get(url: String, headers: Map<String, String>, followRedirects: Boolean): CloudHttpResponse =
                withContext(Dispatchers.IO) {
                    val json = when {
                        url.endsWith("/root") -> """{
                            "remoteId":"r1","title":"Tree Root","tracks":[],
                            "subfolders":[{"id":"wrap","name":"Wrap","pathSegments":["Wrap"]}]
                        }"""
                        url.endsWith("/folder/wrap") -> """{
                            "folderId":"wrap","tracks":[],
                            "subfolders":[
                                {"id":"l1","name":"L1","pathSegments":["Wrap","L1"]},
                                {"id":"l2","name":"L2","pathSegments":["Wrap","L2"]},
                                {"id":"l3","name":"L3","pathSegments":["Wrap","L3"]},
                                {"id":"l4","name":"L4","pathSegments":["Wrap","L4"]}
                            ]
                        }"""
                        url.contains("/folder/l") -> {
                            val id = url.substringAfterLast('/')
                            val cur = activeLeaves.incrementAndGet()
                            peakLeaves.accumulateAndGet(cur, ::maxOf)
                            fourInFlight.countDown()
                            try {
                                fourInFlight.await(3, TimeUnit.SECONDS)
                            } finally {
                                activeLeaves.decrementAndGet()
                            }
                            """{"folderId":"$id","tracks":[{"remoteTrackId":"t-$id","title":"Track $id","durationSec":60}],"subfolders":[]}"""
                        }
                        else -> "{}"
                    }
                    CloudHttpResponse(200, url, mapOf("Content-Type" to listOf("application/json")), json.toByteArray())
                }

            override suspend fun postJson(url: String, jsonBody: String, headers: Map<String, String>) =
                CloudHttpResponse(404, url, emptyMap(), ByteArray(0))

            override suspend fun probeRange(url: String, headers: Map<String, String>) = 206
        }

        val script = """
            function canHandle(i) { return { matched: true, normalizedUrl: i.extractedUrl, remoteId: 'r1' }; }
            async function fetchCollection(ctx, req) {
              var res = await ctx.http.request({ method: 'GET', url: req.url });
              return JSON.parse(res.text);
            }
            async function fetchFolder(ctx, req) {
              var res = await ctx.http.request({ method: 'GET', url: 'https://conc.test/folder/' + req.folderId });
              return JSON.parse(res.text);
            }
            module.exports = { canHandle: canHandle, fetchCollection: fetchCollection, fetchFolder: fetchFolder };
        """.trimIndent()
        val ext = buildExtension(
            id = "com.musico.test.treedelta",
            scriptSource = script,
            capabilities = listOf(ExtensionCapability.TREE, ExtensionCapability.STREAM),
        )
        val runtime = QuickJsExtensionRuntime(httpClient = mockHttp, shortTimeoutMs = 5_000L, longTimeoutMs = 5_000L)
        val provider = JsExtensionCloudProvider(ext, runtime)

        val batches = Collections.synchronizedList(mutableListOf<CloudTreeBatch>())
        val result = provider.crawlProgressive("https://conc.test/root") { batch ->
            batches.add(batch)
        }

        assertEquals(4, result.tracks.size)
        assertTrue("Expected 4 concurrent extension tree workers, peak=${peakLeaves.get()}", peakLeaves.get() >= 4)
        assertEquals(setOf("Wrap"), batches.first().knownFolderPaths)

        val emitted = batches.flatMap { it.knownFolderPaths }
        assertEquals("Expected O(F) delta folder emissions (5 total), got $emitted", 5, emitted.size)
        assertEquals(setOf("Wrap", "Wrap/L1", "Wrap/L2", "Wrap/L3", "Wrap/L4"), emitted.toSet())
    }
}
