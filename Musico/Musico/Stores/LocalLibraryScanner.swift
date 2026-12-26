import Foundation

/// Runs local filesystem scans and bounded-concurrency metadata/artwork extraction off `@MainActor`.
enum LocalLibraryScanner {
    static let maxWorkers = 4
    static let progressThrottleNanoseconds: UInt64 = 80_000_000

    struct PendingItem: Sendable {
        let root: LibraryRoot
        let rootURL: URL
        let file: ScannedFile
        let old: Track?
    }

    struct ReadOutput: Sendable {
        let index: Int
        let root: LibraryRoot
        let file: ScannedFile
        let metadata: TrackMetadata
        let artworkKey: String?
        let oldDateAdded: Date?
    }

    static func scanRoot(_ rootURL: URL) async -> ScannedRoot? {
        await Task.detached(priority: .userInitiated) {
            FolderScanner.scanRoot(root: rootURL)
        }.value
    }

    /// Reads metadata and stores embedded/sibling artwork for `pending` items using at most
    /// `maxWorkers` concurrent tasks and a scan-scoped `SiblingArtworkCache`.
    /// Throttles `onProgress` callbacks to `progressThrottleNanoseconds` (always reporting completion),
    /// and invokes `onBatch` every `batchSize` completed items for incremental UI publishing.
    static func readPending(
        _ pending: [PendingItem],
        reader: any MetadataReading,
        artwork: ArtworkCache,
        batchSize: Int,
        onProgress: @escaping @MainActor (Int, Int) -> Void,
        onBatch: @escaping @MainActor ([ReadOutput], Set<Int>) -> Void
    ) async -> [ReadOutput] {
        let total = pending.count
        guard total > 0 else { return [] }

        let effectiveBatchSize = max(batchSize, 1)
        let siblingCache = SiblingArtworkCache()
        var completed: [ReadOutput] = []
        completed.reserveCapacity(total)
        var completedIndices = Set<Int>()
        completedIndices.reserveCapacity(total)

        var lastProgressReportNanos: UInt64 = 0
        var nextIndexToSubmit = 0

        await withTaskGroup(of: ReadOutput.self) { group in
            let initialWorkers = min(maxWorkers, total)
            for _ in 0..<initialWorkers {
                let idx = nextIndexToSubmit
                nextIndexToSubmit += 1
                let item = pending[idx]
                group.addTask(priority: .userInitiated) {
                    let url = FolderScanner.url(root: item.rootURL, relativePath: item.file.relativePath)
                    let metadata = await reader.read(url, siblingCache: siblingCache)
                    let artworkKey = metadata.artwork.flatMap { artwork.store($0) }
                    return ReadOutput(
                        index: idx,
                        root: item.root,
                        file: item.file,
                        metadata: metadata,
                        artworkKey: artworkKey,
                        oldDateAdded: item.old?.dateAdded
                    )
                }
            }

            while let result = await group.next() {
                completed.append(result)
                completedIndices.insert(result.index)
                let doneCount = completed.count

                let nowNanos = DispatchTime.now().uptimeNanoseconds
                if doneCount == total
                    || lastProgressReportNanos == 0
                    || (nowNanos - lastProgressReportNanos) >= progressThrottleNanoseconds {
                    lastProgressReportNanos = nowNanos
                    await onProgress(doneCount, total)
                }

                if doneCount % effectiveBatchSize == 0, doneCount < total {
                    await onBatch(completed, completedIndices)
                }

                if nextIndexToSubmit < total {
                    let idx = nextIndexToSubmit
                    nextIndexToSubmit += 1
                    let item = pending[idx]
                    group.addTask(priority: .userInitiated) {
                        let url = FolderScanner.url(root: item.rootURL, relativePath: item.file.relativePath)
                        let metadata = await reader.read(url, siblingCache: siblingCache)
                        let artworkKey = metadata.artwork.flatMap { artwork.store($0) }
                        return ReadOutput(
                            index: idx,
                            root: item.root,
                            file: item.file,
                            metadata: metadata,
                            artworkKey: artworkKey,
                            oldDateAdded: item.old?.dateAdded
                        )
                    }
                }
            }
        }

        return completed
    }
}
