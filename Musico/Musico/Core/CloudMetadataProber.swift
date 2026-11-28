import Foundation
import Network

enum CloudMetadataProbePreferences {
    static let enabledKey = "cloudMetadataProbeEnabled"
    static let wifiOnlyKey = "cloudMetadataProbeWifiOnly"
    static let didChangeNotification = Notification.Name("CloudMetadataProbePreferencesDidChange")

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: enabledKey) == nil { return true }
        return defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: enabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func isWifiOnly(defaults: UserDefaults = .standard) -> Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #else
        if defaults.object(forKey: wifiOnlyKey) == nil { return true }
        return defaults.bool(forKey: wifiOnlyKey)
        #endif
    }

    static func setWifiOnly(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: wifiOnlyKey)
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }
}

protocol CloudProbeNetworkGate: Sendable {
    func isAllowed(wifiOnly: Bool) async -> Bool
    func setOnBecameAllowed(_ handler: (@Sendable () -> Void)?) async
}

actor SystemCloudProbeNetworkGate: CloudProbeNetworkGate {
    private var onBecameAllowed: (@Sendable () -> Void)?

    #if !targetEnvironment(macCatalyst)
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.musico.cloud-probe-network")
    private var latestPath: NWPath?
    private var isStarted = false
    private var wasAllowedForWifiOnly = false
    #endif

    init() {}

    deinit {
        #if !targetEnvironment(macCatalyst)
        monitor.cancel()
        #endif
    }

    func setOnBecameAllowed(_ handler: (@Sendable () -> Void)?) async {
        self.onBecameAllowed = handler
        #if !targetEnvironment(macCatalyst)
        ensureStarted()
        #endif
    }

    func isAllowed(wifiOnly: Bool) async -> Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        ensureStarted()
        let path = latestPath ?? monitor.currentPath
        return Self.evaluate(path: path, wifiOnly: wifiOnly)
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func ensureStarted() {
        guard !isStarted else { return }
        isStarted = true
        monitor.pathUpdateHandler = { [weak self] path in
            Task { await self?.handlePathUpdate(path) }
        }
        monitor.start(queue: queue)
    }

    private func handlePathUpdate(_ path: NWPath) {
        latestPath = path
        let allowedNow = Self.evaluate(path: path, wifiOnly: true)
        let shouldNotify = allowedNow && !wasAllowedForWifiOnly
        wasAllowedForWifiOnly = allowedNow
        if shouldNotify {
            onBecameAllowed?()
        }
    }

    static func evaluate(path: NWPath, wifiOnly: Bool) -> Bool {
        guard path.status == .satisfied else { return false }
        guard wifiOnly else { return true }
        let isUnmeteredWireOrWifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
        return isUnmeteredWireOrWifi && !path.isExpensive && !path.isConstrained
    }
    #endif
}

actor CloudMetadataProber {
    enum ProbeOutcome: Sendable {
        case success(TrackMetadata, discoveredTotalLength: Int64?)
        case failed
        case skip
        case cancelled
    }

    static let maxWorkers = 3

    private struct ProbeJob: Sendable {
        var track: Track
        var root: LibraryRoot?
        var folderKey: String
        var sequence: UInt64
    }

    private let defaults: UserDefaults
    private let networkGate: any CloudProbeNetworkGate
    private let probeExecutor: @Sendable (Track, LibraryRoot?) async -> ProbeOutcome
    private var onTrackProbed: (@Sendable (String, TrackMetadata, Int64?) async -> Void)?

    private var pendingByTrackID: [String: ProbeJob] = [:]
    private var inFlightTrackIDs: Set<String> = []
    private var failedTrackIDs: Set<String> = []
    private var prioritizedFolders: [String] = []
    private var activeWorkerIDs: Set<UUID> = []
    private var workerTasks: [UUID: Task<Void, Never>] = [:]
    private var sequenceCounter: UInt64 = 0
    private var notificationObserver: NSObjectProtocol?

    init(
        streamResolver: any CloudStreamResolving,
        defaults: UserDefaults = .standard,
        networkGate: (any CloudProbeNetworkGate)? = nil,
        rangeFetcher: HTTPRangeByteSource.RangeFetcher? = nil,
        cachedFileLookup: (@Sendable (String) -> URL?)? = nil
    ) {
        self.defaults = defaults
        self.networkGate = networkGate ?? SystemCloudProbeNetworkGate()
        self.probeExecutor = { track, root in
            await Self.defaultProbe(
                track: track,
                root: root,
                streamResolver: streamResolver,
                rangeFetcher: rangeFetcher,
                cachedFileLookup: cachedFileLookup
            )
        }
        Task { await self.setupObservers() }
    }

    init(
        defaults: UserDefaults = .standard,
        networkGate: (any CloudProbeNetworkGate)? = nil,
        probeExecutor: @escaping @Sendable (Track, LibraryRoot?) async -> ProbeOutcome
    ) {
        self.defaults = defaults
        self.networkGate = networkGate ?? SystemCloudProbeNetworkGate()
        self.probeExecutor = probeExecutor
        Task { await self.setupObservers() }
    }

    deinit {
        if let notificationObserver {
            NotificationCenter.default.removeObserver(notificationObserver)
        }
        for task in workerTasks.values {
            task.cancel()
        }
    }

    private func setupObservers() async {
        await networkGate.setOnBecameAllowed { [weak self] in
            Task { await self?.resumeIfAllowed() }
        }
        notificationObserver = NotificationCenter.default.addObserver(
            forName: CloudMetadataProbePreferences.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.handlePreferencesChanged() }
        }
    }

    func setOnTrackProbed(_ handler: (@Sendable (String, TrackMetadata, Int64?) async -> Void)?) {
        self.onTrackProbed = handler
    }

    func enqueue(_ items: [(track: Track, root: LibraryRoot?)]) async {
        var added = false
        for item in items {
            let track = item.track
            guard track.isCloud,
                  track.effectiveMetadataOrigin == .filenameFallback,
                  !failedTrackIDs.contains(track.id),
                  !inFlightTrackIDs.contains(track.id) else {
                continue
            }
            let folderKey = Self.folderKey(for: track)
            if pendingByTrackID[track.id] == nil {
                sequenceCounter += 1
                pendingByTrackID[track.id] = ProbeJob(
                    track: track,
                    root: item.root,
                    folderKey: folderKey,
                    sequence: sequenceCounter
                )
                added = true
            } else {
                pendingByTrackID[track.id]?.track = track
                pendingByTrackID[track.id]?.root = item.root
            }
        }
        if added {
            await scheduleWorkersIfNeeded()
        }
    }

    func prioritizeFolder(rootID: UUID, path: String) async {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        let key = "\(rootID.uuidString)::\(normPath)"
        prioritizedFolders.removeAll { $0 == key }
        prioritizedFolders.insert(key, at: 0)
        if prioritizedFolders.count > 20 {
            prioritizedFolders.removeLast(prioritizedFolders.count - 20)
        }
        await scheduleWorkersIfNeeded()
    }

    func clearSessionFailures() {
        failedTrackIDs.removeAll()
    }

    func cancelAll() {
        pendingByTrackID.removeAll()
        for task in workerTasks.values {
            task.cancel()
        }
        workerTasks.removeAll()
        activeWorkerIDs.removeAll()
        inFlightTrackIDs.removeAll()
    }

    func resumeIfAllowed() async {
        await scheduleWorkersIfNeeded()
    }

    func handlePreferencesChanged() async {
        if !CloudMetadataProbePreferences.isEnabled(defaults: defaults) {
            for task in workerTasks.values {
                task.cancel()
            }
            workerTasks.removeAll()
            activeWorkerIDs.removeAll()
            return
        }
        await scheduleWorkersIfNeeded()
    }

    func pendingCount() -> Int { pendingByTrackID.count }
    func failedCount() -> Int { failedTrackIDs.count }
    func isTrackFailed(_ trackID: String) -> Bool { failedTrackIDs.contains(trackID) }

    private func scheduleWorkersIfNeeded() async {
        guard CloudMetadataProbePreferences.isEnabled(defaults: defaults) else { return }
        guard !pendingByTrackID.isEmpty else { return }
        let wifiOnly = CloudMetadataProbePreferences.isWifiOnly(defaults: defaults)
        guard await networkGate.isAllowed(wifiOnly: wifiOnly) else { return }

        while activeWorkerIDs.count < Self.maxWorkers && activeWorkerIDs.count < pendingByTrackID.count {
            let workerID = UUID()
            activeWorkerIDs.insert(workerID)
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.runWorker(id: workerID)
            }
            workerTasks[workerID] = task
        }
    }

    private func runWorker(id: UUID) async {
        defer {
            activeWorkerIDs.remove(id)
            workerTasks[id] = nil
        }

        while !Task.isCancelled {
            guard CloudMetadataProbePreferences.isEnabled(defaults: defaults) else { break }
            let wifiOnly = CloudMetadataProbePreferences.isWifiOnly(defaults: defaults)
            guard await networkGate.isAllowed(wifiOnly: wifiOnly) else { break }
            guard let job = popNextJob() else { break }

            inFlightTrackIDs.insert(job.track.id)
            let outcome = await probeExecutor(job.track, job.root)
            inFlightTrackIDs.remove(job.track.id)

            switch outcome {
            case .success(let metadata, let discoveredLength):
                if Self.hasUsefulMetadata(metadata) {
                    await onTrackProbed?(job.track.id, metadata, discoveredLength)
                } else {
                    failedTrackIDs.insert(job.track.id)
                }
            case .failed:
                failedTrackIDs.insert(job.track.id)
            case .skip, .cancelled:
                break
            }
        }
    }

    private func popNextJob() -> ProbeJob? {
        guard !pendingByTrackID.isEmpty else { return nil }
        for targetFolder in prioritizedFolders {
            let matching = pendingByTrackID.values
                .filter { $0.folderKey == targetFolder }
                .min { $0.sequence < $1.sequence }
            if let hit = matching {
                pendingByTrackID.removeValue(forKey: hit.track.id)
                return hit
            }
        }
        guard let oldest = pendingByTrackID.values.min(by: { $0.sequence < $1.sequence }) else {
            return nil
        }
        pendingByTrackID.removeValue(forKey: oldest.track.id)
        return oldest
    }

    private static func folderKey(for track: Track) -> String {
        "\(track.rootID.uuidString)::\(LibraryRoot.normalizeFolderPath(track.folderPath))"
    }

    static func hasUsefulMetadata(_ metadata: TrackMetadata) -> Bool {
        metadata.title != nil
            || metadata.artist != nil
            || metadata.album != nil
            || metadata.albumArtist != nil
            || metadata.genre != nil
            || metadata.trackNumber != nil
            || metadata.discNumber != nil
            || metadata.duration > 0
            || metadata.artwork != nil
            || metadata.lyrics != nil
    }

    private static func defaultProbe(
        track: Track,
        root: LibraryRoot?,
        streamResolver: any CloudStreamResolving,
        rangeFetcher: HTTPRangeByteSource.RangeFetcher?,
        cachedFileLookup: (@Sendable (String) -> URL?)?
    ) async -> ProbeOutcome {
        if Task.isCancelled { return .cancelled }

        if let localURL = cachedFileLookup?(track.id),
           FileManager.default.fileExists(atPath: localURL.path) {
            let meta = await AudioHeaderParser.parse(url: localURL)
            let size = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? NSNumber)?.int64Value
            return .success(meta, discoveredTotalLength: size)
        }

        do {
            let stream = try await streamResolver.resolveStream(
                track: track,
                root: root,
                purpose: .stream,
                qualityID: nil,
                forceRefresh: false
            )
            if Task.isCancelled { return .cancelled }

            let source = HTTPRangeByteSource(
                url: stream.url,
                headers: stream.headers,
                knownTotalLength: stream.contentLength ?? track.remoteFileSize,
                fetcher: rangeFetcher
            )
            let metadata = await AudioHeaderParser.parse(from: source)
            if Task.isCancelled { return .cancelled }
            let discoveredLength = await source.totalLength ?? stream.contentLength
            return .success(metadata, discoveredTotalLength: discoveredLength)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
    }
}
