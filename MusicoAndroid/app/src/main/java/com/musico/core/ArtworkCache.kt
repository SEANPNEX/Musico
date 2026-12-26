package com.musico.core

import android.content.ComponentCallbacks2
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.os.Build
import android.util.LruCache
import androidx.annotation.RequiresApi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.coroutineContext
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Cover art on disk (downscaled up to 600px JPEG per distinct image),
 * backed by a byte-bounded in-memory [LruCache] (16–32 MB) with bucketed target-size decoding
 * and in-flight deduplication.
 */
class ArtworkCache(
    private val directory: File,
    maxMemoryKb: Int = defaultCacheSizeKb(),
) {
    private val memory = object : LruCache<String, Bitmap>(maxMemoryKb.coerceAtLeast(1)) {
        override fun sizeOf(key: String, value: Bitmap): Int =
            max(1, value.allocationByteCount / 1024)
    }

    private val inFlight = ConcurrentHashMap<String, CompletableDeferred<Bitmap?>>()

    private fun targetFile(key: String): File = File(directory, "$key.jpg")

    /**
     * Stores [bytes] as a downscaled JPEG and returns its SHA-256 key,
     * or null if [bytes] cannot be decoded as an image.
     */
    fun store(bytes: ByteArray): String? {
        if (bytes.isEmpty()) return null
        val key = sha256Hex(bytes)
        val outFile = targetFile(key)
        if (outFile.exists()) return key

        val imageBytes = EmbeddedArtworkExtractor.normalizeImageBytes(bytes) ?: bytes
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, bounds)
        val rawW = bounds.outWidth
        val rawH = bounds.outHeight

        var decoded: Bitmap? = null
        if (rawW > 0 && rawH > 0) {
            var sampleSize = 1
            while (max(rawW / sampleSize, rawH / sampleSize) > MAX_DIMENSION * 2) {
                sampleSize *= 2
            }
            val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
            decoded = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, decodeOpts)
        }
        if (decoded == null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            decoded = decodeWithImageDecoder(imageBytes)
        }
        val bitmap = decoded ?: return null

        val longest = max(bitmap.width, bitmap.height)
        val finalBitmap = if (longest > MAX_DIMENSION) {
            val scale = MAX_DIMENSION.toFloat() / longest.toFloat()
            val targetW = max(1, (bitmap.width * scale).roundToInt())
            val targetH = max(1, (bitmap.height * scale).roundToInt())
            Bitmap.createScaledBitmap(bitmap, targetW, targetH, true).also {
                if (it !== bitmap) bitmap.recycle()
            }
        } else {
            bitmap
        }

        if (!directory.exists()) directory.mkdirs()
        val tempFile = File(directory, "$key.jpg.tmp.${System.nanoTime()}")
        return try {
            FileOutputStream(tempFile).use { out ->
                if (!finalBitmap.compress(Bitmap.CompressFormat.JPEG, 85, out)) {
                    tempFile.delete()
                    return null
                }
            }
            if (!tempFile.renameTo(outFile)) {
                tempFile.copyTo(outFile, overwrite = true)
                tempFile.delete()
            }
            memory.put(cacheKey(key, MAX_DIMENSION), finalBitmap)
            key
        } catch (_: Exception) {
            runCatching { tempFile.delete() }
            null
        }
    }

    @RequiresApi(Build.VERSION_CODES.P)
    private fun decodeWithImageDecoder(bytes: ByteArray): Bitmap? {
        return runCatching {
            val source = ImageDecoder.createSource(ByteBuffer.wrap(bytes))
            ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val w = info.size.width
                val h = info.size.height
                val longest = max(w, h)
                if (longest > MAX_DIMENSION) {
                    val scale = MAX_DIMENSION.toFloat() / longest.toFloat()
                    decoder.setTargetSize(
                        max(1, (w * scale).roundToInt()),
                        max(1, (h * scale).roundToInt()),
                    )
                }
            }
        }.getOrNull()
    }

    fun peekMemory(key: String?, targetPx: Int = 0): Bitmap? {
        if (key.isNullOrBlank()) return null
        val bucket = bucketFor(targetPx)
        memory.get(cacheKey(key, bucket))?.let { return it }
        if (bucket < MAX_DIMENSION) {
            memory.get(cacheKey(key, MAX_DIMENSION))?.let { return it }
        }
        return null
    }

    fun bitmap(key: String?, targetPx: Int = 0): Bitmap? {
        if (key.isNullOrBlank()) return null
        peekMemory(key, targetPx)?.let { return it }
        val bucket = bucketFor(targetPx)
        val bmp = decodeFromDisk(key, bucket) ?: return null
        memory.put(cacheKey(key, bucket), bmp)
        return bmp
    }

    suspend fun loadBitmap(key: String?, targetPx: Int = 0): Bitmap? {
        if (key.isNullOrBlank()) return null
        peekMemory(key, targetPx)?.let { return it }

        val bucket = bucketFor(targetPx)
        val compositeKey = cacheKey(key, bucket)
        while (true) {
            val existing = inFlight[compositeKey]
            if (existing != null) {
                try {
                    return existing.await()
                } catch (_: CancellationException) {
                    coroutineContext.ensureActive()
                    peekMemory(key, targetPx)?.let { return it }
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
                    peekMemory(key, targetPx)?.let { return it }
                    continue
                }
            }

            return try {
                val loaded = withContext(Dispatchers.IO) {
                    decodeFromDisk(key, bucket)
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

    private fun decodeFromDisk(key: String, bucketPx: Int): Bitmap? {
        val file = targetFile(key)
        if (!file.exists()) return null
        if (bucketPx >= MAX_DIMENSION) {
            return BitmapFactory.decodeFile(file.absolutePath)
        }
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(file.absolutePath, bounds)
        val rawW = bounds.outWidth
        val rawH = bounds.outHeight
        if (rawW <= 0 || rawH <= 0) {
            return BitmapFactory.decodeFile(file.absolutePath)
        }
        var sampleSize = 1
        while (max(rawW / (sampleSize * 2), rawH / (sampleSize * 2)) >= bucketPx) {
            sampleSize *= 2
        }
        val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
        return BitmapFactory.decodeFile(file.absolutePath, decodeOpts)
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

    fun file(key: String?): File? {
        if (key.isNullOrBlank()) return null
        return targetFile(key).takeIf { it.exists() }
    }

    /** Deletes stored images that no track refers to any more. */
    fun prune(keeping: Set<String>) {
        val files = directory.listFiles() ?: return
        val removedStems = HashSet<String>()
        for (file in files) {
            val stem = file.nameWithoutExtension
            if (stem !in keeping) {
                removedStems.add(stem)
                runCatching { file.delete() }
            }
        }
        if (removedStems.isNotEmpty()) {
            for (cacheEntryKey in memory.snapshot().keys) {
                if (cacheEntryKey.substringBefore('@') in removedStems) {
                    memory.remove(cacheEntryKey)
                }
            }
        }
    }

    companion object {
        const val MAX_DIMENSION = 600
        private const val SMALL_BUCKET_PX = 160
        private const val MEDIUM_BUCKET_PX = 320
        private const val MIN_CACHE_KB = 16 * 1024
        private const val MAX_CACHE_KB = 32 * 1024

        internal fun defaultCacheSizeKb(): Int {
            val maxMemKb = (Runtime.getRuntime().maxMemory() / 1024L).coerceAtLeast(1L)
            return (maxMemKb / 12L).toInt().coerceIn(MIN_CACHE_KB, MAX_CACHE_KB)
        }

        internal fun bucketFor(targetPx: Int): Int = when {
            targetPx <= 0 || targetPx > MEDIUM_BUCKET_PX -> MAX_DIMENSION
            targetPx <= SMALL_BUCKET_PX -> SMALL_BUCKET_PX
            else -> MEDIUM_BUCKET_PX
        }

        private fun cacheKey(key: String, bucketPx: Int): String = "$key@$bucketPx"

        private fun sha256Hex(bytes: ByteArray): String {
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
