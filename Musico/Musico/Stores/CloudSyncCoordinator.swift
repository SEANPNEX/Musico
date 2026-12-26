import Foundation

/// Coordinates structured rescan re-entrancy (no polling loops), off-main artwork storage + batched
/// cloud metadata probe application, and coalesced progressive cloud tree crawls for `LibraryStore`.
@MainActor
final class CloudSyncCoordinator {
    struct PendingProbeUpdate: Sendable {
        let trackID: String
        let metadata: TrackMetadata
        let preStoredArtworkKey: String?
        let fileSize: Int64?
        let remoteFileSize: Int64?
        let markAsEmbeddedWhenEmpty: Bool
    }

    private struct PendingDriveBatch {
        var items: [CloudTrackInfo] = []
        var folderCount: Int = 0
        var workItem: DispatchWorkItem?
    }

    static let probeBatchMaxCount = 25
    static let probeBatchWindowSeconds: TimeInterval = 0.15
    static let driveBatchMaxFolders = 4
    static let driveBatchWindowSeconds: TimeInterval = 0.20

    // MARK: - Rescan Re-entrancy State

    private var activeScanTask: Task<Void, Never>?
    private var pendingRescan = false
    private var pendingSkippedCloudRootIDs: Set<UUID> = []
    private var pendingFullRescanAfterSkip = false

    // MARK: - Probe Coalescing State

    private var pendingProbes: [String: PendingProbeUpdate] = [:]
    private var probeFlushWorkItem: DispatchWorkItem?
    private var onFlushProbes: (([PendingProbeUpdate]) -> Void)?

    // MARK: - Drive Crawl & Batch Coalescing State

    private var driveCrawlTasks: [UUID: Task<Void, Never>] = [:]
    private var driveCrawlPriorities: [UUID: DriveCrawlPriorityState] = [:]
    private var onDemandDriveFolderTasks: [String: Task<Void, Never>] = [:]
    private var pendingDriveBatches: [UUID: PendingDriveBatch] = [:]

    func setOnFlushProbes(_ handler: @escaping ([PendingProbeUpdate]) -> Void) {
        self.onFlushProbes = handler
    }

    // MARK: - Structured Rescan Re-entrancy (Zero Polling)

    /// Executes `scanOnce(skippingCloudRootIDs:)` with structured re-entrancy.
    /// Concurrent overlapping calls coalesce cleanly without `Task.sleep` loops:
    /// - Overlapping skip callers accumulate into `pendingSkippedCloudRootIDs` so none are
    ///   accidentally synced during a skip pass.
    /// - When both skipped root IDs and a full rescan (`nil`) are queued, the skip pass runs
    ///   first and a full follow-up pass (`[]`) runs immediately after before waiters resume.
    func runRescan(
        skippingCloudRootID: UUID?,
        onScanningChanged: @escaping (Bool) -> Void,
        scanOnce: @escaping (Set<UUID>) async -> Void
    ) async {
        if let existing = activeScanTask {
            pendingRescan = true
            if let skipID = skippingCloudRootID {
                pendingSkippedCloudRootIDs.insert(skipID)
            } else {
                pendingFullRescanAfterSkip = true
            }
            while let task = activeScanTask {
                await task.value
                if task == existing { break }
            }
            return
        }

        onScanningChanged(true)
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            var nextSkipIDs: Set<UUID> = skippingCloudRootID.map { [$0] } ?? []
            while true {
                self.pendingRescan = false
                await scanOnce(nextSkipIDs)

                guard self.pendingRescan || self.pendingFullRescanAfterSkip else { break }
                if !self.pendingSkippedCloudRootIDs.isEmpty {
                    nextSkipIDs = self.pendingSkippedCloudRootIDs
                    self.pendingSkippedCloudRootIDs.removeAll()
                } else {
                    self.pendingFullRescanAfterSkip = false
                    nextSkipIDs = []
                }
            }
            self.activeScanTask = nil
            onScanningChanged(false)
        }
        activeScanTask = task
        await task.value
    }

    // MARK: - Off-Main Artwork Storage & Batched Probe Coalescing

    /// Stores embedded artwork bytes off `@MainActor` before hopping back to mutate track state.
    nonisolated static func storeArtworkOffMain(_ artData: Data?, artwork: ArtworkCache) async -> String? {
        guard let artData, !artData.isEmpty else { return nil }
        return await Task.detached(priority: .utility) {
            artwork.store(artData)
        }.value
    }

    func enqueueProbedUpdate(_ update: PendingProbeUpdate) {
        pendingProbes[update.trackID] = update
        if pendingProbes.count >= Self.probeBatchMaxCount {
            flushPendingProbes()
            return
        }
        guard probeFlushWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushPendingProbes()
            }
        }
        probeFlushWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.probeBatchWindowSeconds, execute: workItem)
    }

    func flushPendingProbes() {
        probeFlushWorkItem?.cancel()
        probeFlushWorkItem = nil
        guard !pendingProbes.isEmpty else { return }
        let batch = Array(pendingProbes.values)
        pendingProbes.removeAll()
        onFlushProbes?(batch)
    }

    // MARK: - Drive Crawl Management & Subfolder Batch Coalescing

    func priorityState(for rootID: UUID) -> DriveCrawlPriorityState? {
        driveCrawlPriorities[rootID]
    }

    func setPriorityState(_ state: DriveCrawlPriorityState?, for rootID: UUID) {
        driveCrawlPriorities[rootID] = state
    }

    func hasActiveDriveCrawl(for rootID: UUID) -> Bool {
        driveCrawlTasks[rootID] != nil
    }

    func setDriveCrawlTask(_ task: Task<Void, Never>?, for rootID: UUID) {
        driveCrawlTasks[rootID] = task
    }

    func hasOnDemandTask(forKey key: String) -> Bool {
        onDemandDriveFolderTasks[key] != nil
    }

    func setOnDemandTask(_ task: Task<Void, Never>?, forKey key: String) {
        onDemandDriveFolderTasks[key] = task
    }

    func cancelDriveTasks(for rootID: UUID) {
        driveCrawlTasks[rootID]?.cancel()
        driveCrawlTasks[rootID] = nil
        driveCrawlPriorities[rootID] = nil
        clearPendingDriveBatch(for: rootID)
        let keyPrefix = "\(rootID.uuidString)::"
        for key in onDemandDriveFolderTasks.keys where key.hasPrefix(keyPrefix) {
            onDemandDriveFolderTasks[key]?.cancel()
            onDemandDriveFolderTasks[key] = nil
        }
    }

    func enqueueDriveBatch(
        rootID: UUID,
        folderPath: String,
        items: [CloudTrackInfo],
        priorityState: DriveCrawlPriorityState,
        onFlush: @escaping ([CloudTrackInfo]) -> Void
    ) {
        let normPath = LibraryRoot.normalizeFolderPath(folderPath)
        var pending = pendingDriveBatches[rootID] ?? PendingDriveBatch()
        if !items.isEmpty {
            pending.items.append(contentsOf: items)
        }
        pending.folderCount += 1
        pendingDriveBatches[rootID] = pending

        let isPrioritized = !normPath.isEmpty && priorityState.prioritizedPaths().contains(normPath)
        if isPrioritized || pending.folderCount >= Self.driveBatchMaxFolders {
            flushDriveBatch(for: rootID, onFlush: onFlush)
            return
        }

        if pendingDriveBatches[rootID]?.workItem == nil {
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushDriveBatch(for: rootID, onFlush: onFlush)
                }
            }
            pendingDriveBatches[rootID]?.workItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.driveBatchWindowSeconds, execute: workItem)
        }
    }

    func flushDriveBatch(for rootID: UUID, onFlush: ([CloudTrackInfo]) -> Void) {
        guard var pending = pendingDriveBatches.removeValue(forKey: rootID) else { return }
        pending.workItem?.cancel()
        pending.workItem = nil
        guard !pending.items.isEmpty else { return }
        onFlush(pending.items)
    }

    func clearPendingDriveBatch(for rootID: UUID) {
        if let pending = pendingDriveBatches.removeValue(forKey: rootID) {
            pending.workItem?.cancel()
        }
    }
}
