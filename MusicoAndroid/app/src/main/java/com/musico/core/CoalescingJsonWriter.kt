package com.musico.core

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Thread-safe coalescing JSON file writer with strict lock ordering:
 *
 * `writeLock` -> `snapshotProvider()` (briefly acquires caller's stateLock to copy an immutable DTO)
 * -> release stateLock -> atomic temp+move disk write outside stateLock.
 *
 * When [debounceMs] <= 0L (default for unit tests), [scheduleSave] flushes synchronously on the
 * caller thread so immediate-reload tests observe persisted state without waiting.
 * When [debounceMs] > 0L (production), [scheduleSave] is O(1) non-blocking and coalesces bursts
 * of mutations onto a single background write on [dispatcher].
 */
class CoalescingJsonWriter<T>(
    private val file: File,
    private val debounceMs: Long = 0L,
    private val snapshotProvider: () -> T,
    private val writeFn: (T, File) -> Unit,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
) : AutoCloseable {
    private val writeLock = Any()
    private val dirtyVersion = AtomicLong(0L)
    private val writtenVersion = AtomicLong(0L)
    private val closed = AtomicBoolean(false)

    private val triggerChannel: Channel<Unit>? = if (debounceMs > 0L) {
        Channel(Channel.CONFLATED)
    } else {
        null
    }

    private val scope: CoroutineScope? = if (debounceMs > 0L) {
        CoroutineScope(SupervisorJob() + dispatcher).also { s ->
            val ch = triggerChannel!!
            s.launch {
                for (signal in ch) {
                    delay(debounceMs)
                    if (closed.get()) break
                    runCatching { flush() }
                }
            }
        }
    } else {
        null
    }

    /**
     * Marks state as dirty and schedules a coalesced write (or flushes synchronously when
     * [debounceMs] <= 0L).
     */
    fun scheduleSave() {
        dirtyVersion.incrementAndGet()
        if (debounceMs <= 0L || closed.get()) {
            runCatching { flush() }
        } else {
            triggerChannel?.trySend(Unit)
        }
    }

    /**
     * Synchronously writes the latest snapshot if dirty (or unconditionally when [force] is true).
     * Never throws; caller-side persistence remains best-effort while still surfacing errors if
     * desired via [flushOrThrow].
     */
    fun flush(force: Boolean = false) {
        runCatching { flushOrThrow(force) }
    }

    fun flushOrThrow(force: Boolean = false) {
        synchronized(writeLock) {
            var mustWrite = force
            while (true) {
                val targetVersion = dirtyVersion.get()
                if (!mustWrite && targetVersion <= writtenVersion.get()) {
                    return
                }
                val snapshot = snapshotProvider()
                writeFn(snapshot, file)
                val prevWritten = writtenVersion.get()
                if (targetVersion > prevWritten) {
                    writtenVersion.set(targetVersion)
                }
                mustWrite = false
                if (dirtyVersion.get() <= writtenVersion.get()) {
                    return
                }
            }
        }
    }

    val isDirty: Boolean
        get() = dirtyVersion.get() > writtenVersion.get()

    override fun close() {
        if (!closed.compareAndSet(false, true)) return
        triggerChannel?.close()
        scope?.cancel()
        flush(force = false)
    }
}
