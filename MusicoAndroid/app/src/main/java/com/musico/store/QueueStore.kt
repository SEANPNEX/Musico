package com.musico.store

import com.musico.core.CoalescingJsonWriter
import com.musico.core.Persistence
import com.musico.model.PlayQueue
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.Serializable
import java.io.File
import kotlin.math.min

data class QueueUiState(
    val queues: List<PlayQueue>,
    val activeId: String,
    val viewedId: String = activeId,
) {
    val active: PlayQueue
        get() = queues.firstOrNull { it.id == activeId } ?: queues.first()

    val viewed: PlayQueue
        get() = queues.firstOrNull { it.id == viewedId } ?: active
}

class QueueStore(
    directory: File,
    persistenceDebounceMs: Long = 0L,
) {
    @Serializable
    private data class QueueFile(
        val queues: List<PlayQueue>,
        val activeId: String,
    )

    private val stateLock = Any()
    private val file = File(directory, "queues.json")
    private val _state: MutableStateFlow<QueueUiState>
    val state: StateFlow<QueueUiState>

    @Volatile
    var onReferencedTrackIdsChanged: ((Set<String>) -> Unit)? = null

    private val writer: CoalescingJsonWriter<QueueFile>

    init {
        val loaded = Persistence.load<QueueFile>(file)
        val initialState = if (loaded != null && loaded.queues.isNotEmpty()) {
            val activeId = if (loaded.queues.any { it.id == loaded.activeId }) {
                loaded.activeId
            } else {
                loaded.queues[0].id
            }
            QueueUiState(queues = loaded.queues, activeId = activeId, viewedId = activeId)
        } else {
            val first = PlayQueue(name = "Queue 1")
            QueueUiState(queues = listOf(first), activeId = first.id, viewedId = first.id)
        }
        _state = MutableStateFlow(initialState)
        state = _state.asStateFlow()
        writer = CoalescingJsonWriter(
            file = file,
            debounceMs = persistenceDebounceMs,
            snapshotProvider = {
                synchronized(stateLock) {
                    val current = _state.value
                    QueueFile(queues = current.queues, activeId = current.activeId)
                }
            },
            writeFn = { value, target -> Persistence.save(value, target) },
        )
    }

    val active: PlayQueue
        get() = _state.value.active

    fun allReferencedTrackIds(): Set<String> =
        _state.value.queues.flatMapTo(HashSet()) { it.trackIds }

    /**
     * Synchronous flush to disk (used by lifecycle stop / explicit position flush / tests).
     */
    fun save() {
        writer.flush(force = true)
    }

    fun flushPersistence() {
        writer.flush(force = false)
    }

    fun close() {
        writer.close()
    }

    private fun scheduleSave() {
        writer.scheduleSave()
    }

    private fun scheduleSaveAndNotify() {
        scheduleSave()
        onReferencedTrackIdsChanged?.invoke(allReferencedTrackIds())
    }

    fun update(id: String, block: (PlayQueue) -> PlayQueue) {
        var changed = false
        synchronized(stateLock) {
            val current = _state.value
            val index = current.queues.indexOfFirst { it.id == id }
            if (index < 0) return
            val updatedList = current.queues.toMutableList()
            updatedList[index] = block(updatedList[index])
            _state.value = current.copy(queues = updatedList)
            changed = true
        }
        if (changed) {
            scheduleSaveAndNotify()
        }
    }

    fun updateActive(block: (PlayQueue) -> PlayQueue) {
        update(_state.value.activeId, block)
    }

    /**
     * Records playback position in memory without writing to disk; callers flush with [save].
     */
    fun setActivePosition(timeSec: Double) {
        synchronized(stateLock) {
            val current = _state.value
            val index = current.queues.indexOfFirst { it.id == current.activeId }
            if (index < 0) return
            val updatedList = current.queues.toMutableList()
            updatedList[index] = updatedList[index].copy(positionSec = timeSec)
            _state.value = current.copy(queues = updatedList)
        }
    }

    fun addQueue(
        name: String? = null,
        selectAsViewed: Boolean = true,
        trackIds: List<String> = emptyList(),
        startAt: Int = 0,
        activate: Boolean = false,
    ): String {
        val queueId = synchronized(stateLock) {
            val current = _state.value
            val title = resolveQueueTitle(name, current.queues)
            val base = PlayQueue(name = title)
            val queue = if (trackIds.isNotEmpty()) base.replace(trackIds, startAt = startAt) else base
            _state.value = current.copy(
                queues = current.queues + queue,
                activeId = if (activate) queue.id else current.activeId,
                viewedId = if (selectAsViewed || activate) queue.id else current.viewedId,
            )
            queue.id
        }
        if (trackIds.isNotEmpty()) {
            scheduleSaveAndNotify()
        } else {
            scheduleSave()
        }
        return queueId
    }

    /**
     * Creates a new queue named [name] containing [trackIds] starting at [startAt],
     * replacing any existing queue with the exact same name.
     * Returns `(queueId, wasActiveReplaced)`.
     */
    fun createOrReplaceQueue(
        name: String,
        trackIds: List<String> = emptyList(),
        startAt: Int = 0,
    ): Pair<String, Boolean> {
        val result = synchronized(stateLock) {
            val current = _state.value
            val title = resolveQueueTitle(name, current.queues)
            val existingIndex = current.queues.indexOfFirst { it.name == title }
            val created = PlayQueue(name = title).replace(trackIds, startAt = startAt)

            if (existingIndex >= 0) {
                val existing = current.queues[existingIndex]
                val wasActive = existing.id == current.activeId
                val wasViewed = existing.id == current.viewedId
                val nextQueues = current.queues.toMutableList().apply {
                    this[existingIndex] = created
                }
                val nextActiveId = if (wasActive) created.id else current.activeId
                val nextViewedId = if (wasViewed) created.id else current.viewedId
                _state.value = QueueUiState(queues = nextQueues, activeId = nextActiveId, viewedId = nextViewedId)
                created.id to wasActive
            } else {
                _state.value = current.copy(queues = current.queues + created)
                created.id to false
            }
        }
        scheduleSaveAndNotify()
        return result
    }

    private fun resolveQueueTitle(name: String?, queues: List<PlayQueue>): String {
        val trimmed = name?.trim().orEmpty()
        if (trimmed.isNotEmpty()) return trimmed
        val used = queues.map { it.name }.toSet()
        return generateSequence(1) { it + 1 }
            .map { "Queue $it" }
            .first { it !in used }
    }

    fun rename(id: String, name: String) {
        val title = name.trim()
        if (title.isEmpty()) return
        update(id) { it.copy(name = title) }
    }

    /** Deletes a queue. The last remaining queue cannot be deleted. */
    fun delete(id: String) {
        var deleted = false
        synchronized(stateLock) {
            val current = _state.value
            if (current.queues.size <= 1) return
            val index = current.queues.indexOfFirst { it.id == id }
            if (index < 0) return
            val nextQueues = current.queues.toMutableList().apply { removeAt(index) }
            val fallbackId = nextQueues[min(index, nextQueues.lastIndex)].id
            val nextActiveId = if (current.activeId == id) fallbackId else current.activeId
            val nextViewedId = if (current.viewedId == id) fallbackId else current.viewedId
            _state.value = QueueUiState(queues = nextQueues, activeId = nextActiveId, viewedId = nextViewedId)
            deleted = true
        }
        if (deleted) {
            scheduleSaveAndNotify()
        }
    }

    fun selectViewedQueue(id: String) {
        synchronized(stateLock) {
            val current = _state.value
            if (current.viewedId == id) return
            if (current.queues.none { it.id == id }) return
            _state.value = current.copy(viewedId = id)
        }
    }

    fun setActive(id: String, syncViewed: Boolean = true) {
        var changed = false
        synchronized(stateLock) {
            val current = _state.value
            if (current.queues.none { it.id == id }) return
            _state.value = current.copy(
                activeId = id,
                viewedId = if (syncViewed) id else current.viewedId,
            )
            changed = true
        }
        if (changed) {
            scheduleSave()
        }
    }

    fun removeTracks(ids: Set<String>) {
        if (ids.isEmpty()) return
        synchronized(stateLock) {
            val current = _state.value
            val nextQueues = current.queues.map { queue ->
                val valid = queue.trackIds.toSet() - ids
                queue.removeTracksNotIn(valid)
            }
            _state.value = current.copy(queues = nextQueues)
        }
        scheduleSaveAndNotify()
    }

    fun remapTracks(idMap: Map<String, String>) {
        if (idMap.isEmpty()) return
        var changed = false
        synchronized(stateLock) {
            val current = _state.value
            val nextQueues = current.queues.map { queue ->
                var qChanged = false
                val mappedIds = queue.trackIds.map { tid ->
                    val next = idMap[tid]
                    if (next != null && next != tid) {
                        qChanged = true
                        next
                    } else {
                        tid
                    }
                }
                if (qChanged) {
                    changed = true
                    queue.copy(trackIds = mappedIds)
                } else {
                    queue
                }
            }
            if (changed) {
                _state.value = current.copy(queues = nextQueues)
            }
        }
        if (changed) {
            scheduleSaveAndNotify()
        }
    }
}
