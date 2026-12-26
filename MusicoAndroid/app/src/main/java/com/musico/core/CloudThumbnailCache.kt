package com.musico.core

import android.content.ComponentCallbacks2
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.os.Build
import android.util.LruCache
import androidx.annotation.RequiresApi
import com.musico.cloud.CloudHttpClient
import com.musico.cloud.UrlConnectionCloudHttpClient
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.net.URL
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.coroutineContext
import kotlin.math.max
import kotlin.math.roundToInt

data class ResolvedCoverImage(
    val bytes: ByteArray,
    val mimeType: String,
    val fileExtension: String,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ResolvedCoverImage) return false
        return mimeType == other.mimeType &&
            fileExtension == other.fileExtension &&
            bytes.contentEquals(other.bytes)
    }

    override fun hashCode(): Int {
        var result = bytes.contentHashCode()
        result = 31 * result + mimeType.hashCode()
        result = 31 * result + fileExtension.hashCode()
        return result
    }
}

/**
 * Byte-bounded in-memory LRU thumbnail loader (8–16 MB, `https://` URLs only) for cloud search
 * and preview rows. Never writes browsed thumbnails to disk [ArtworkCache].
 */
class CloudThumbnailCache(
    private val httpClient: CloudHttpClient = UrlConnectionCloudHttpClient(),
    maxMemoryKb: Int = defaultCacheSizeKb(),
    private val bitmapDecoder: ((ByteArray) -> Bitmap?)? = null,
) {
    private val memory = object : LruCache<String, Bitmap>(maxMemoryKb.coerceAtLeast(1)) {
        override fun sizeOf(key: String, value: Bitmap): Int =
            max(1, value.allocationByteCount / 1024)
    }
    private val inFlight = ConcurrentHashMap<String, CompletableDeferred<Bitmap?>>()

    fun peek(url: String?, targetPx: Int = 0): Bitmap? {
        val clean = normalizeHttpsUrlOrNull(url) ?: return null
        val bucket = bucketFor(targetPx)
        memory.get(cacheKey(clean, bucket))?.let { return it }
        if (bucket < MAX_DIMENSION) {
            memory.get(cacheKey(clean, MAX_DIMENSION))?.let { return it }
        }
        return null
    }

    fun clear() {
        memory.evictAll()
    }

    @Suppress("DEPRECATION")
    fun onTrimMemory(level: Int) {
        when {
            level >= ComponentCallbacks2.TRIM_MEMORY_MODERATE ||
                level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL -> {
                memory.evictAll()
            }
            level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND ||
                level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW -> {
                memory.trimToSize(memory.maxSize() / 4)
            }
            level >= ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN ||
                level == ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE -> {
                memory.trimToSize(memory.maxSize() / 2)
            }
        }
    }

    suspend fun load(
        url: String?,
        headers: Map<String, String> = emptyMap(),
        targetPx: Int = 0,
    ): Bitmap? {
        val cleanUrl = normalizeHttpsUrlOrNull(url) ?: return null
        peek(cleanUrl, targetPx)?.let { return it }

        val bucket = bucketFor(targetPx)
        val compositeKey = cacheKey(cleanUrl, bucket)
        while (true) {
            val existing = inFlight[compositeKey]
            if (existing != null) {
                try {
                    return existing.await()
                } catch (_: CancellationException) {
                    coroutineContext.ensureActive()
                    peek(cleanUrl, targetPx)?.let { return it }
                    continue
                }
            }

            val deferred = CompletableDeferred<Bitmap?>()
            val raced = inFlight.putIfAbsent(compositeKey, deferred)
            if (raced != null) {
                try {
                    return raced.await()
                } catch (_: CancellationException) {
                    coroutineContext.ensureActive()
                    peek(cleanUrl, targetPx)?.let { return it }
                    continue
                }
            }

            return try {
                val loaded = withContext(Dispatchers.IO) {
                    val rawBytes = fetchRawBytesWithClient(httpClient, cleanUrl, headers) ?: return@withContext null
                    bitmapDecoder?.invoke(rawBytes) ?: decodeThumbnailBitmap(rawBytes, bucket)
                }
                if (loaded != null) {
                    memory.put(compositeKey, loaded)
                }
                deferred.complete(loaded)
                loaded
            } catch (cancel: CancellationException) {
                deferred.cancel(cancel)
                throw cancel
            } catch (_: Exception) {
                deferred.complete(null)
                null
            } finally {
                inFlight.remove(compositeKey, deferred)
            }
        }
    }

    suspend fun fetchImageBytes(
        url: String?,
        headers: Map<String, String> = emptyMap(),
    ): ResolvedCoverImage? = fetchImageBytesWithClient(httpClient, url, headers)

    companion object {
        const val MAX_DIMENSION = 320
        private const val SMALL_BUCKET_PX = 160
        private const val MIN_CACHE_KB = 8 * 1024
        private const val MAX_CACHE_KB = 16 * 1024
        const val DEFAULT_USER_AGENT =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        private const val MAX_REDIRECTS = 5
        private const val MAX_IMAGE_BYTES = 8 * 1024 * 1024
        private val REDIRECT_CODES = setOf(301, 302, 303, 307, 308)

        internal fun defaultCacheSizeKb(): Int {
            val maxMemKb = (Runtime.getRuntime().maxMemory() / 1024L).coerceAtLeast(1L)
            return (maxMemKb / 24L).toInt().coerceIn(MIN_CACHE_KB, MAX_CACHE_KB)
        }

        internal fun bucketFor(targetPx: Int): Int = when {
            targetPx <= 0 || targetPx > SMALL_BUCKET_PX -> MAX_DIMENSION
            else -> SMALL_BUCKET_PX
        }

        private fun cacheKey(url: String, bucketPx: Int): String = "$url@$bucketPx"

        fun defaultArtworkHeadersForUrl(url: String): Map<String, String> =
            linkedMapOf("User-Agent" to DEFAULT_USER_AGENT)

        fun mergeArtworkHeaders(url: String, callerHeaders: Map<String, String>): Map<String, String> {
            val defaults = defaultArtworkHeadersForUrl(url)
            if (callerHeaders.isEmpty()) return defaults
            val merged = LinkedHashMap<String, String>(defaults.size + callerHeaders.size)
            for ((k, v) in defaults) {
                merged[k] = v
            }
            for ((k, v) in callerHeaders) {
                val existingKey = merged.keys.firstOrNull { it.equals(k, ignoreCase = true) }
                if (existingKey != null && existingKey != k) {
                    merged.remove(existingKey)
                }
                merged[k] = v
            }
            return merged
        }

        private suspend fun fetchRawBytesWithClient(
            client: CloudHttpClient,
            url: String?,
            headers: Map<String, String> = emptyMap(),
        ): ByteArray? {
            val initialUrl = normalizeHttpsUrlOrNull(url) ?: return null
            var currentUrl = initialUrl
            for (hop in 0..MAX_REDIRECTS) {
                if (!isAllowedUrl(currentUrl)) return null
                val requestHeaders = mergeArtworkHeaders(currentUrl, headers)
                val resp = client.get(
                    url = currentUrl,
                    headers = requestHeaders,
                    followRedirects = false,
                )
                if (resp.statusCode in REDIRECT_CODES) {
                    val location = resp.headers.entries
                        .firstOrNull { it.key.equals("Location", ignoreCase = true) }
                        ?.value
                        ?.firstOrNull()
                        ?.takeIf { it.isNotBlank() }
                        ?: return null
                    val nextUrl = runCatching { URL(URL(currentUrl), location).toString() }.getOrNull()
                        ?: return null
                    if (!isAllowedUrl(nextUrl)) return null
                    currentUrl = nextUrl
                    continue
                }
                if (resp.statusCode !in 200..299 || resp.bodyBytes.isEmpty() || resp.bodyBytes.size > MAX_IMAGE_BYTES) {
                    return null
                }
                return resp.bodyBytes
            }
            return null
        }

        suspend fun fetchImageBytesWithClient(
            client: CloudHttpClient,
            url: String?,
            headers: Map<String, String> = emptyMap(),
        ): ResolvedCoverImage? {
            val rawBytes = fetchRawBytesWithClient(client, url, headers) ?: return null
            val detected = AudioTagWriter.detectImage(rawBytes) ?: return null
            return ResolvedCoverImage(
                bytes = detected.bytes,
                mimeType = detected.mimeType,
                fileExtension = detected.extension,
            )
        }

        fun isAllowedUrl(rawUrl: String?): Boolean = normalizeHttpsUrlOrNull(rawUrl) != null

        fun normalizeHttpsUrlOrNull(rawUrl: String?): String? {
            val trimmed = rawUrl?.trim()?.takeIf { it.isNotEmpty() } ?: return null
            val parsed = runCatching { URL(trimmed) }.getOrNull() ?: return null
            if (!parsed.protocol.equals("https", ignoreCase = true)) return null
            if (parsed.host.isNullOrBlank()) return null
            return trimmed
        }

        internal fun decodeThumbnailBitmap(
            bytes: ByteArray,
            targetMaxDim: Int = MAX_DIMENSION,
        ): Bitmap? {
            if (bytes.isEmpty()) return null
            val limit = targetMaxDim.coerceIn(64, MAX_DIMENSION)
            val imageBytes = EmbeddedArtworkExtractor.normalizeImageBytes(bytes) ?: bytes
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, bounds)
            val rawW = bounds.outWidth
            val rawH = bounds.outHeight

            var decoded: Bitmap? = null
            if (rawW > 0 && rawH > 0) {
                var sampleSize = 1
                while (max(rawW / sampleSize, rawH / sampleSize) > limit * 2) {
                    sampleSize *= 2
                }
                val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
                decoded = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, decodeOpts)
            }
            if (decoded == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                decoded = decodeWithImageDecoder(imageBytes, limit)
            }
            val bitmap = decoded ?: return null
            val longest = max(bitmap.width, bitmap.height)
            return if (longest > limit) {
                val scale = limit.toFloat() / longest.toFloat()
                val targetW = max(1, (bitmap.width * scale).roundToInt())
                val targetH = max(1, (bitmap.height * scale).roundToInt())
                Bitmap.createScaledBitmap(bitmap, targetW, targetH, true).also {
                    if (it !== bitmap) bitmap.recycle()
                }
            } else {
                bitmap
            }
        }

        @RequiresApi(Build.VERSION_CODES.P)
        private fun decodeWithImageDecoder(bytes: ByteArray, limit: Int): Bitmap? {
            return runCatching {
                val source = ImageDecoder.createSource(ByteBuffer.wrap(bytes))
                ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                    decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                    val w = info.size.width
                    val h = info.size.height
                    val longest = max(w, h)
                    if (longest > limit) {
                        val scale = limit.toFloat() / longest.toFloat()
                        decoder.setTargetSize(
                            max(1, (w * scale).roundToInt()),
                            max(1, (h * scale).roundToInt()),
                        )
                    }
                }
            }.getOrNull()
        }
    }
}
