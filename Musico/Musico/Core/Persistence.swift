import Foundation
import os

enum Persistence {
    static let logger = Logger(subsystem: "com.musico.app", category: "Persistence")
    static let writerQueue = DispatchQueue(label: "com.musico.persistence.writer", qos: .utility)
    static let defaultDebounceDelay: TimeInterval = 0.5
    static let maxCorruptBackupsPerFile = 5

    static var supportDirectory: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            logger.error("Failed to create support directory at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        return url
    }

    /// Returns nil when the file is missing. An undecodable file is rotated to a timestamped
    /// `<name>.<yyyyMMdd-HHmmss-SSS>.corrupt` backup (keeping at most `maxCorruptBackupsPerFile`).
    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let nsError = error as NSError
            let isMissing = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == ENOENT)
            if !isMissing {
                logger.error("Failed to read \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            return nil
        }

        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            logger.error("Failed to decode \(String(describing: type), privacy: .public) from \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            rotateCorruptFile(at: url)
            return nil
        }
    }

    static func save<T: Encodable>(_ value: T, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
        } catch {
            logger.error("Failed to save \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    @discardableResult
    static func saveLoggingErrors<T: Encodable>(_ value: T, to url: URL) -> Bool {
        do {
            try save(value, to: url)
            return true
        } catch {
            return false
        }
    }

    private static func rotateCorruptFile(at url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let baseName = url.lastPathComponent
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())

        var backupURL = dir.appendingPathComponent("\(baseName).\(stamp).corrupt")
        var collisionIndex = 1
        while fm.fileExists(atPath: backupURL.path) {
            backupURL = dir.appendingPathComponent("\(baseName).\(stamp)-\(collisionIndex).corrupt")
            collisionIndex += 1
        }

        do {
            try fm.moveItem(at: url, to: backupURL)
            logger.warning("Rotated corrupt file \(baseName, privacy: .public) to \(backupURL.lastPathComponent, privacy: .public)")
        } catch {
            logger.error("Failed to rotate corrupt file \(baseName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        pruneCorruptBackups(in: dir, baseName: baseName)
    }

    private static func pruneCorruptBackups(in directory: URL, baseName: String) {
        let fm = FileManager.default
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            logger.error("Failed to list directory while pruning corrupt backups for \(baseName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        let prefix = "\(baseName)."
        let suffix = ".corrupt"
        let backups = entries.filter { entry in
            let name = entry.lastPathComponent
            return name.hasPrefix(prefix) && name.hasSuffix(suffix)
        }
        guard backups.count > maxCorruptBackupsPerFile else { return }

        let sorted = backups.sorted { lhs, rhs in
            corruptBackupSortKey(lhs.lastPathComponent, prefix: prefix, suffix: suffix)
                < corruptBackupSortKey(rhs.lastPathComponent, prefix: prefix, suffix: suffix)
        }
        let excess = sorted.prefix(backups.count - maxCorruptBackupsPerFile)
        for oldBackup in excess {
            do {
                try fm.removeItem(at: oldBackup)
            } catch {
                logger.error("Failed to prune old corrupt backup \(oldBackup.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func corruptBackupSortKey(_ fileName: String, prefix: String, suffix: String) -> (String, Int, String) {
        let start = fileName.index(fileName.startIndex, offsetBy: prefix.count)
        let end = fileName.index(fileName.endIndex, offsetBy: -suffix.count)
        guard start <= end else { return ("", 0, fileName) }
        let middle = String(fileName[start..<end])
        // Expected formats: "yyyyMMdd-HHmmss-SSS" or "yyyyMMdd-HHmmss-SSS-<n>"
        let parts = middle.split(separator: "-")
        if parts.count >= 4, let seq = Int(parts[3]) {
            let stamp = parts[0...2].joined(separator: "-")
            return (stamp, seq, fileName)
        }
        return (middle, 0, fileName)
    }
}

/// Thread-safe generation tracker shared between scheduling sites and `Persistence.writerQueue`
/// so older queued snapshots are skipped once a newer snapshot has been captured.
private final class PersistenceGenerationState: @unchecked Sendable {
    private let lock = NSLock()
    private var latestGeneration: UInt64 = 0

    func next() -> UInt64 {
        lock.withLock {
            latestGeneration &+= 1
            return latestGeneration
        }
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.withLock {
            latestGeneration == generation
        }
    }
}

/// Coalescing persistence writer for `@MainActor` stores.
/// Debounces rapid mutations on `@MainActor`, captures an immutable CoW `Payload` once when
/// the debounce window elapses, and writes atomically on `Persistence.writerQueue`.
@MainActor
final class MainActorDebouncedWriter<Payload: Encodable & Sendable> {
    let url: URL
    let delay: TimeInterval
    private let snapshot: () -> Payload
    private let onDidWrite: (@Sendable (URL) -> Void)?
    private let generationState = PersistenceGenerationState()
    private var isDirty = false
    private nonisolated(unsafe) var scheduledWorkItem: DispatchWorkItem?

    init(
        url: URL,
        delay: TimeInterval = Persistence.defaultDebounceDelay,
        onDidWrite: (@Sendable (URL) -> Void)? = nil,
        snapshot: @escaping () -> Payload
    ) {
        self.url = url
        self.delay = max(0, delay)
        self.onDidWrite = onDidWrite
        self.snapshot = snapshot
    }

    deinit {
        scheduledWorkItem?.cancel()
    }

    var hasPendingChanges: Bool { isDirty }

    func schedule() {
        isDirty = true
        scheduledWorkItem?.cancel()
        scheduledWorkItem = nil

        if delay <= 0 {
            dispatchCurrentSnapshotAsync()
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.fireScheduledWrite()
            }
        }
        scheduledWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// Cancels any pending timer, captures the latest snapshot if dirty (or when `force` is true),
    /// and synchronously drains `Persistence.writerQueue` so disk state is committed before return.
    func flush(force: Bool = false) {
        scheduledWorkItem?.cancel()
        scheduledWorkItem = nil

        let shouldWrite = isDirty || force
        isDirty = false

        guard shouldWrite else {
            // Drain any previously dispatched async write still in flight on writerQueue.
            Persistence.writerQueue.sync {}
            return
        }

        let payload = snapshot()
        let generation = generationState.next()
        let targetURL = url
        let genState = generationState
        let writeHook = onDidWrite

        Persistence.writerQueue.sync {
            guard genState.isCurrent(generation) else { return }
            if Persistence.saveLoggingErrors(payload, to: targetURL) {
                writeHook?(targetURL)
            }
        }
    }

    private func fireScheduledWrite() {
        scheduledWorkItem = nil
        guard isDirty else { return }
        dispatchCurrentSnapshotAsync()
    }

    private func dispatchCurrentSnapshotAsync() {
        isDirty = false
        let payload = snapshot()
        let generation = generationState.next()
        let targetURL = url
        let genState = generationState
        let writeHook = onDidWrite

        Persistence.writerQueue.async {
            guard genState.isCurrent(generation) else { return }
            if Persistence.saveLoggingErrors(payload, to: targetURL) {
                writeHook?(targetURL)
            }
        }
    }
}

/// Non-isolated coalescing persistence writer for thread-safe background stores
/// (such as `ExtensionHostStorage`). Invokes `snapshot()` on `Persistence.writerQueue` right
/// before atomic write; `flush()` drains synchronously via `Persistence.writerQueue.sync`.
final class SerialDebouncedWriter<Payload: Encodable & Sendable>: @unchecked Sendable {
    let url: URL
    let delay: TimeInterval
    private let snapshot: @Sendable () -> Payload
    private let onDidWrite: (@Sendable (URL) -> Void)?
    private let lock = NSLock()
    private var isDirty = false
    private var generation: UInt64 = 0
    private var scheduledWorkItem: DispatchWorkItem?

    init(
        url: URL,
        delay: TimeInterval = Persistence.defaultDebounceDelay,
        onDidWrite: (@Sendable (URL) -> Void)? = nil,
        snapshot: @escaping @Sendable () -> Payload
    ) {
        self.url = url
        self.delay = max(0, delay)
        self.onDidWrite = onDidWrite
        self.snapshot = snapshot
    }

    deinit {
        lock.withLock {
            scheduledWorkItem?.cancel()
            scheduledWorkItem = nil
        }
    }

    func schedule() {
        let (workItem, delayToUse): (DispatchWorkItem, TimeInterval) = lock.withLock {
            isDirty = true
            generation &+= 1
            let expectedGen = generation
            scheduledWorkItem?.cancel()

            let item = DispatchWorkItem { [weak self] in
                self?.executeScheduledWrite(expectedGeneration: expectedGen)
            }
            scheduledWorkItem = item
            return (item, delay)
        }

        if delayToUse <= 0 {
            Persistence.writerQueue.async(execute: workItem)
        } else {
            Persistence.writerQueue.asyncAfter(deadline: .now() + delayToUse, execute: workItem)
        }
    }

    func flush(force: Bool = false) {
        let shouldWrite: Bool = lock.withLock {
            scheduledWorkItem?.cancel()
            scheduledWorkItem = nil
            generation &+= 1
            let dirty = isDirty || force
            isDirty = false
            return dirty
        }

        Persistence.writerQueue.sync {
            guard shouldWrite else { return }
            let payload = snapshot()
            if Persistence.saveLoggingErrors(payload, to: url) {
                onDidWrite?(url)
            }
        }
    }

    private func executeScheduledWrite(expectedGeneration: UInt64) {
        let shouldWrite: Bool = lock.withLock {
            guard isDirty, generation == expectedGeneration else { return false }
            isDirty = false
            scheduledWorkItem = nil
            return true
        }
        guard shouldWrite else { return }
        let payload = snapshot()
        if Persistence.saveLoggingErrors(payload, to: url) {
            onDidWrite?(url)
        }
    }
}
