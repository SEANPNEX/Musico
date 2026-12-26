import Foundation
import Observation

/// Snapshot returned by `QueueStore.deleteQueueWithUndo(_:)` so a deleted queue can be restored
/// at its original position with its previous active and viewed flags.
struct DeletedQueueRecord: Sendable, Equatable {
    let queue: PlayQueue
    let index: Int
    let wasActive: Bool
    let wasViewed: Bool
}

/// The set of play queues and which one is active. There is always at least one.
@MainActor @Observable
final class QueueStore {
    private struct QueueFile: Codable, Sendable {
        var queues: [PlayQueue]
        var activeID: UUID
    }

    private(set) var queues: [PlayQueue]
    private(set) var activeID: UUID
    private(set) var viewedQueueID: UUID
    @ObservationIgnored private var liveActivePosition: (queueID: UUID, position: TimeInterval)?
    @ObservationIgnored private var writer: MainActorDebouncedWriter<QueueFile>!
    @ObservationIgnored var onQueuesChanged: ((Set<String>) -> Void)?

    init(
        directory: URL,
        persistenceDelay: TimeInterval = Persistence.defaultDebounceDelay,
        onDidWrite: (@Sendable (URL) -> Void)? = nil
    ) {
        let fileURL = directory.appendingPathComponent("queues.json")
        let initialActiveID: UUID
        if let file = Persistence.load(QueueFile.self, from: fileURL), !file.queues.isEmpty {
            queues = file.queues
            initialActiveID = file.queues.contains { $0.id == file.activeID } ? file.activeID : file.queues[0].id
        } else {
            let first = PlayQueue(name: "Queue 1")
            queues = [first]
            initialActiveID = first.id
        }
        activeID = initialActiveID
        viewedQueueID = initialActiveID

        self.writer = MainActorDebouncedWriter(
            url: fileURL,
            delay: persistenceDelay,
            onDidWrite: onDidWrite
        ) { [unowned self] in
            var snapshotQueues = self.queues
            if let live = self.liveActivePosition,
               let idx = snapshotQueues.firstIndex(where: { $0.id == live.queueID }) {
                snapshotQueues[idx].position = live.position
            }
            return QueueFile(queues: snapshotQueues, activeID: self.activeID)
        }
    }

    var playingQueueID: UUID { activeID }

    var active: PlayQueue {
        var current = queues.first { $0.id == activeID } ?? queues[0]
        if let live = liveActivePosition, live.queueID == current.id {
            current.position = live.position
        }
        return current
    }

    var viewed: PlayQueue {
        var current = queues.first { $0.id == viewedQueueID } ?? active
        if let live = liveActivePosition, live.queueID == current.id {
            current.position = live.position
        }
        return current
    }

    var allReferencedTrackIDs: Set<String> { Set(queues.flatMap(\.trackIDs)) }

    private func commitLiveActivePosition() {
        guard let live = liveActivePosition else { return }
        liveActivePosition = nil
        if let idx = queues.firstIndex(where: { $0.id == live.queueID }) {
            queues[idx].position = live.position
        }
    }

    /// Commits any in-memory live active position and synchronously flushes `queues.json` to disk.
    func save() {
        commitLiveActivePosition()
        writer.flush(force: true)
    }

    /// Commits any in-memory live active position and synchronously drains any pending debounced write.
    func flushPersistence() {
        let hadLivePosition = liveActivePosition != nil
        commitLiveActivePosition()
        writer.flush(force: hadLivePosition)
    }

    private func scheduleSave() {
        writer.schedule()
    }

    private func scheduleSaveAndNotify() {
        scheduleSave()
        onQueuesChanged?(allReferencedTrackIDs)
    }

    func update(_ id: UUID, _ body: (inout PlayQueue) -> Void) {
        if id == activeID {
            commitLiveActivePosition()
        }
        guard let index = queues.firstIndex(where: { $0.id == id }) else { return }
        body(&queues[index])
        scheduleSaveAndNotify()
    }

    /// Records the playback position without mutating `queues` (zero `@Observable` invalidation)
    /// and without writing the file; callers flush with `save()` or `flushPersistence()`.
    func setActivePosition(_ time: TimeInterval) {
        liveActivePosition = (activeID, time)
    }

    func updateActive(_ body: (inout PlayQueue) -> Void) { update(activeID, body) }

    @discardableResult
    func addQueue(
        name: String?,
        trackIDs: [String] = [],
        startAt: Int = 0,
        activate: Bool = false
    ) -> UUID {
        if activate {
            commitLiveActivePosition()
        }
        var title = name?.trimmingCharacters(in: .whitespaces) ?? ""
        if title.isEmpty {
            let used = Set(queues.map(\.name))
            title = (1...).lazy.map { "Queue \($0)" }.first { !used.contains($0) }!
        }
        var queue = PlayQueue(name: title)
        if !trackIDs.isEmpty {
            queue.replace(with: trackIDs, startAt: startAt)
        }
        queues.append(queue)
        if activate {
            activeID = queue.id
        }
        if trackIDs.isEmpty {
            scheduleSave()
        } else {
            scheduleSaveAndNotify()
        }
        return queue.id
    }

    /// Creates a queue with the exact given name, or replaces the existing same-name queue.
    /// When `startAt` is nil and the replaced queue is active, playback of the current song is preserved if possible.
    @discardableResult
    func createOrReplaceQueue(named name: String, trackIDs: [String], startAt: Int? = nil) -> UUID {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return addQueue(name: nil, trackIDs: trackIDs, startAt: startAt ?? 0, activate: false)
        }
        if let index = queues.firstIndex(where: { $0.name == title }) {
            if queues[index].id == activeID {
                commitLiveActivePosition()
            }
            if let startAt {
                queues[index].replace(with: trackIDs, startAt: startAt)
            } else if queues[index].id == activeID {
                queues[index].replacePreservingPlayback(with: trackIDs)
            } else {
                queues[index].replace(with: trackIDs, startAt: 0)
            }
            scheduleSaveAndNotify()
            return queues[index].id
        }
        var queue = PlayQueue(name: title)
        queue.replace(with: trackIDs, startAt: startAt ?? 0)
        queues.append(queue)
        scheduleSaveAndNotify()
        return queue.id
    }

    /// Coalesces create/replace + activate + optional shuffle into a single mutation and a single persistence write.
    @discardableResult
    func activateOrCreateNamedQueue(
        name: String,
        trackIDs: [String],
        startAt: Int = 0,
        shuffle: Bool? = nil
    ) -> UUID {
        commitLiveActivePosition()
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetIndex: Int
        if !title.isEmpty, let existingIdx = queues.firstIndex(where: { $0.name == title }) {
            queues[existingIdx].replace(with: trackIDs, startAt: startAt)
            targetIndex = existingIdx
        } else {
            let resolvedTitle: String
            if !title.isEmpty {
                resolvedTitle = title
            } else {
                let used = Set(queues.map(\.name))
                resolvedTitle = (1...).lazy.map { "Queue \($0)" }.first { !used.contains($0) }!
            }
            var queue = PlayQueue(name: resolvedTitle)
            queue.replace(with: trackIDs, startAt: startAt)
            queues.append(queue)
            targetIndex = queues.count - 1
        }
        if let shuffle {
            var rng = SystemRandomNumberGenerator()
            queues[targetIndex].setShuffle(shuffle, using: &rng)
        }
        let targetID = queues[targetIndex].id
        activeID = targetID
        scheduleSaveAndNotify()
        return targetID
    }

    func rename(_ id: UUID, to name: String) {
        let title = name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        update(id) { $0.name = title }
    }

    /// Deletes a queue. The last remaining queue cannot be deleted.
    func delete(_ id: UUID) {
        _ = deleteQueueWithUndo(id)
    }

    /// Deletes a queue and returns a snapshot so the deletion can be undone.
    /// Returns `nil` if the queue does not exist or if it is the last remaining queue.
    @discardableResult
    func deleteQueueWithUndo(_ id: UUID) -> DeletedQueueRecord? {
        guard queues.count > 1, let index = queues.firstIndex(where: { $0.id == id }) else { return nil }
        if id == activeID {
            commitLiveActivePosition()
        }
        let removed = queues.remove(at: index)
        let wasActive = activeID == id
        let wasViewed = viewedQueueID == id
        let fallbackID = queues[min(index, queues.count - 1)].id
        if wasActive { activeID = fallbackID }
        if wasViewed { viewedQueueID = fallbackID }
        scheduleSaveAndNotify()
        return DeletedQueueRecord(
            queue: removed,
            index: index,
            wasActive: wasActive,
            wasViewed: wasViewed
        )
    }

    /// Restores a previously deleted queue at its original index along with its active/viewed state.
    func restoreDeletedQueue(_ record: DeletedQueueRecord) {
        guard !queues.contains(where: { $0.id == record.queue.id }) else { return }
        if record.wasActive {
            commitLiveActivePosition()
        }
        let insertionIndex = min(max(record.index, 0), queues.count)
        queues.insert(record.queue, at: insertionIndex)
        if record.wasActive {
            activeID = record.queue.id
        }
        if record.wasViewed {
            viewedQueueID = record.queue.id
        }
        scheduleSaveAndNotify()
    }

    func selectViewedQueue(_ id: UUID) {
        guard queues.contains(where: { $0.id == id }) else { return }
        viewedQueueID = id
    }

    func setActive(_ id: UUID) {
        guard queues.contains(where: { $0.id == id }) else { return }
        commitLiveActivePosition()
        activeID = id
        scheduleSave()
    }

    /// Drops tracks that left the library from every queue.
    func removeTracks(_ ids: Set<String>) {
        commitLiveActivePosition()
        for index in queues.indices {
            let valid = Set(queues[index].trackIDs).subtracting(ids)
            queues[index].removeTracks(notIn: valid)
        }
        scheduleSaveAndNotify()
    }

    func remapTracks(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        var changed = false
        for index in queues.indices {
            if queues[index].remapTracks(map) {
                changed = true
            }
        }
        if changed {
            scheduleSaveAndNotify()
        }
    }
}
