import AVFoundation
import MediaPlayer
import Observation
import UIKit

struct RemovedQueueEntry: Sendable, Equatable {
    let queueID: UUID
    let trackID: String
    let index: Int
    let wasCurrent: Bool
    let position: TimeInterval
    let wasPlaying: Bool
    let ephemeralTrack: Track?

    init(
        queueID: UUID,
        trackID: String,
        index: Int,
        wasCurrent: Bool,
        position: TimeInterval,
        wasPlaying: Bool,
        ephemeralTrack: Track? = nil
    ) {
        self.queueID = queueID
        self.trackID = trackID
        self.index = index
        self.wasCurrent = wasCurrent
        self.position = position
        self.wasPlaying = wasPlaying
        self.ephemeralTrack = ephemeralTrack
    }
}

struct DeletedQueueEntry: Sendable, Equatable {
    let record: DeletedQueueRecord
    let wasPlaying: Bool
    let ephemeralTracks: [Track]

    var queue: PlayQueue { record.queue }
    var index: Int { record.index }
    var wasActive: Bool { record.wasActive }
    var wasViewed: Bool { record.wasViewed }

    init(
        record: DeletedQueueRecord,
        wasPlaying: Bool,
        ephemeralTracks: [Track] = []
    ) {
        self.record = record
        self.wasPlaying = wasPlaying
        self.ephemeralTracks = ephemeralTracks
    }
}

/// Drives playback from the active queue and talks to the system: audio session,
/// lock-screen controls, Now Playing info, sleep timer.
@MainActor @Observable
final class PlayerController {
    private struct PlayerSettingsFile: Codable, Sendable {
        var enabled: Bool = false
        var preamp: Float = 0
        var gains: [Float] = Array(repeating: 0, count: EQSettings.frequencies.count)
        var presetName: String? = "Flat"
        var volume: Float? = nil
        var isMuted: Bool? = nil
    }

    enum SleepMode: Equatable {
        case off
        case until(Date)
        case endOfTrack
    }

    private(set) var currentTrack: Track?
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var bufferingProgress: CloudDownloadProgress?
    private(set) var currentStreamQualityID: String?
    private(set) var currentStreamQualityLabel: String?
    private(set) var duration: TimeInterval = 0
    private(set) var currentTime: TimeInterval = 0
    var errorMessage: String?
    private(set) var sleepMode: SleepMode = .off
    var eq: EQSettings {
        didSet {
            engine.apply(eq)
            persistSettings()
        }
    }
    var volume: Float {
        didSet {
            let clamped = Self.clampVolume(volume)
            if volume != clamped {
                volume = clamped
                return
            }
            if clamped > 0, isMuted {
                isMuted = false
                return
            }
            applyEffectiveVolume()
            persistSettings()
        }
    }
    var isMuted: Bool {
        didSet {
            applyEffectiveVolume()
            persistSettings()
        }
    }
    @ObservationIgnored private var preMuteVolume: Float = 1.0

    @ObservationIgnored let library: LibraryStore
    @ObservationIgnored let queues: QueueStore
    @ObservationIgnored private let history: PlayHistoryStore
    @ObservationIgnored private let cloudAudio: CloudAudioCache
    /// Time actually listened to the loaded track since it was loaded, and whether that
    /// listen has been counted as a play yet.
    @ObservationIgnored private var listened: TimeInterval = 0
    @ObservationIgnored private var playCounted = false
    @ObservationIgnored private var markedRecent = false
    @ObservationIgnored private let engine: AudioEngine
    @ObservationIgnored private let settingsURL: URL
    @ObservationIgnored private var settingsWriter: MainActorDebouncedWriter<PlayerSettingsFile>!
    @ObservationIgnored private var nowPlayingArtworkTask: Task<Void, Never>?
    /// Whether the engine currently holds `currentTrack`'s file.
    @ObservationIgnored private var isLoaded = false
    @ObservationIgnored private var cloudLoadTask: Task<Void, Never>?
    @ObservationIgnored private var cloudLoadGeneration = 0
    @ObservationIgnored private var currentTrackQualityOverride: (trackID: String, qualityID: String)?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var commandTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored var nowProvider: () -> Date = Date.init
    @ObservationIgnored private var currentStreamExpiresAt: Date?
    @ObservationIgnored private var currentStreamLoadedAt: Date?
    @ObservationIgnored private var pausedAt: Date?
    @ObservationIgnored private var streamRecoveryAttempts = 0
    @ObservationIgnored private var streamNeedsReloadOnResume = false
    @ObservationIgnored private var isRecoveringResume = false
    @ObservationIgnored private var wantsPlayback = false

    static let maxConsecutiveFailures = 3
    static let restartThreshold: TimeInterval = 3
    static let tickInterval: TimeInterval = 0.25
    /// Listening this long puts a song in "recently played"; shorter is treated as a skip.
    static let recentAfter: TimeInterval = 5
    static let streamExpirySafetyMargin: TimeInterval = 30
    static let idleStreamRefreshThreshold: TimeInterval = 15 * 60
    static let maxStreamRecoveryAttempts = 2

    init(library: LibraryStore, queues: QueueStore, history: PlayHistoryStore, engine: AudioEngine, settingsURL: URL,
         cloudAudio: CloudAudioCache = .shared,
         persistenceDelay: TimeInterval = Persistence.defaultDebounceDelay) {
        self.library = library
        self.queues = queues
        self.history = history
        self.engine = engine
        self.settingsURL = settingsURL
        self.cloudAudio = cloudAudio
        let loadedSettings = Persistence.load(PlayerSettingsFile.self, from: settingsURL)
        if let loadedSettings {
            eq = EQSettings(
                enabled: loadedSettings.enabled,
                preamp: loadedSettings.preamp,
                gains: loadedSettings.gains,
                presetName: loadedSettings.presetName
            )
            let loadedVolume = Self.clampVolume(loadedSettings.volume ?? 1.0)
            volume = loadedVolume
            preMuteVolume = loadedVolume > 0 ? loadedVolume : 1.0
            isMuted = loadedSettings.isMuted ?? false
        } else {
            eq = EQSettings()
            volume = 1.0
            preMuteVolume = 1.0
            isMuted = false
        }
        self.settingsWriter = MainActorDebouncedWriter(
            url: settingsURL,
            delay: persistenceDelay
        ) { [unowned self] in
            PlayerSettingsFile(
                enabled: self.eq.enabled,
                preamp: self.eq.preamp,
                gains: self.eq.gains,
                presetName: self.eq.presetName,
                volume: self.volume,
                isMuted: self.isMuted
            )
        }
        engine.apply(eq)
        applyEffectiveVolume()
        engine.onTrackEnded = { [weak self] in self?.trackDidEnd() }
        engine.onIsPlayingChanged = { [weak self] playing in
            guard let self else { return }
            if playing {
                self.streamRecoveryAttempts = 0
                self.pausedAt = nil
                if !self.isPlaying {
                    self.isPlaying = true
                    self.updateNowPlaying()
                }
            } else if self.isPlaying && !self.isBuffering {
                let pos = self.bestCurrentPosition()
                self.isPlaying = false
                self.currentTime = pos
                self.queues.setActivePosition(pos)
                self.updateNowPlaying()
            }
        }
        library.onBeforeDeletingTracks = { [weak self] ids in self?.prepareForDeletingTracks(ids) }
        library.onTracksRemoved = { [weak self] ids in self?.tracksRemoved(ids) }
        library.onTracksRemapped = { [weak self] map in self?.tracksRemapped(map) }
        library.onTrackUpdated = { [weak self] track in self?.trackUpdated(track) }
        library.onFolderAdded = { [weak self] name, trackIDs in self?.syncFolderQueue(name: name, trackIDs: trackIDs) }
        queues.onQueuesChanged = { [weak library] referencedIDs in
            library?.pruneEphemeralTracks(keeping: referencedIDs)
        }
        library.pruneEphemeralTracks(keeping: queues.allReferencedTrackIDs)
        configureAudioSession { try $0.setCategory(.playback, mode: .default) }
        observeSystem()
        registerRemoteCommands()
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Common modes, so progress and lyrics keep moving while a list or slider is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    /// Detaches from the system. The app keeps one controller for its lifetime; tests create many.
    func shutdown() {
        settingsWriter.flush()
        cancelCloudLoad()
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        ticker?.invalidate()
        ticker = nil
        sleepTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        commandTargets.forEach { $0.0.removeTarget($0.1) }
        commandTargets = []
        engine.onTrackEnded = nil
        engine.onIsPlayingChanged = nil
        engine.unload()
        isPlaying = false
    }

    // MARK: Loading

    private func cancelCloudLoad() {
        cloudLoadGeneration += 1
        cloudLoadTask?.cancel()
        cloudLoadTask = nil
        isBuffering = false
        bufferingProgress = nil
        engine.onStreamReady = nil
        engine.onStreamBufferingChanged = nil
        engine.onStreamFailed = nil
        engine.onStreamInitialChunk = nil
    }

    /// Loads the active queue's current track. Returns false if there is none or it cannot be opened.
    private func loadCurrent(autoplay: Bool, at position: TimeInterval) -> Bool {
        bufferingProgress = nil
        currentStreamQualityID = nil
        currentStreamQualityLabel = nil
        currentTrackQualityOverride = nil
        isLoaded = false
        guard let id = queues.active.currentTrackID, let track = library.track(id) else { return false }
        currentTrack = track
        duration = track.duration
        currentTime = 0
        guard let url = library.url(for: track) else { return false }
        // Opening an iCloud file that is not downloaded would block until it arrives.
        // Ask for it and treat it as unplayable for now.
        if let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
           status != .current {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            return false
        }
        do {
            try engine.load(url: url)
        } catch {
            return false
        }
        isLoaded = true
        currentStreamExpiresAt = nil
        currentStreamLoadedAt = nil
        streamNeedsReloadOnResume = false
        streamRecoveryAttempts = 0
        if autoplay { pausedAt = nil }
        listened = 0
        playCounted = false
        markedRecent = false
        duration = engine.duration
        if position > 0, position < engine.duration - 1 { engine.seek(to: position) }
        currentTime = engine.currentTime
        if autoplay { startEngine() }
        isPlaying = engine.isPlaying
        updateNowPlaying()
        return true
    }

    /// The audio session is an iPhone and iPad concept. A Mac app plays without one, and asking
    /// for it there can block the main thread at launch waiting on a system service.
    private func configureAudioSession(_ body: (AVAudioSession) throws -> Void) {
        #if !targetEnvironment(macCatalyst)
        try? body(AVAudioSession.sharedInstance())
        #endif
    }

    private func startEngine() {
        configureAudioSession {
            try $0.setCategory(.playback, mode: .default)
            try $0.setActive(true)
        }
        engine.play()
    }

    private func bestCurrentPosition() -> TimeInterval {
        let candidate: TimeInterval
        if isLoaded && engine.hasLoadedMedia {
            let engTime = engine.currentTime
            candidate = (engTime > 0 || currentTime == 0) ? engTime : currentTime
        } else if currentTime > 0 {
            candidate = currentTime
        } else {
            candidate = queues.active.position
        }
        guard candidate.isFinite else { return 0 }
        let clamped = max(0, candidate)
        return duration > 0 ? min(clamped, duration) : clamped
    }

    private func shouldRefreshRemoteStreamOnResume() -> Bool {
        if streamNeedsReloadOnResume || !engine.hasLoadedMedia {
            return true
        }
        let now = nowProvider()
        if let expiresAt = currentStreamExpiresAt,
           now >= expiresAt.addingTimeInterval(-Self.streamExpirySafetyMargin) {
            return true
        }
        if let pausedAt,
           now.timeIntervalSince(pausedAt) >= Self.idleStreamRefreshThreshold {
            return true
        }
        return false
    }

    /// Loads the current track, skipping forward over files that will not open.
    private func startCurrent(autoplay: Bool, at position: TimeInterval = 0, startingFailures: Int = 0) {
        wantsPlayback = autoplay
        cancelCloudLoad()
        if let activeID = queues.active.currentTrackID,
           currentTrackQualityOverride?.trackID != activeID {
            currentTrackQualityOverride = nil
        }
        var failures = startingFailures
        var position = position
        while true {
            guard let id = queues.active.currentTrackID else {
                clearPlayback()
                return
            }
            if let track = library.track(id), track.isCloud {
                if currentTrackQualityOverride?.trackID != track.id {
                    currentTrackQualityOverride = nil
                }
                startCloudTrack(track, autoplay: autoplay, at: position, failures: failures)
                return
            }
            if loadCurrent(autoplay: autoplay, at: position) { return }
            position = 0
            failures += 1
            var advanced: String?
            if failures < Self.maxConsecutiveFailures {
                queues.updateActive { advanced = $0.next(auto: false) }
            }
            if advanced == nil {
                engine.unload()
                isPlaying = false
                errorMessage = failures > 1
                    ? L10n.tr("Playback stopped: %@ songs in a row could not be played.", String(failures))
                    : L10n.tr("“%@” could not be played.", currentTrack?.title ?? L10n.tr("This song"))
                updateNowPlaying()
                return
            }
        }
    }

    var availableQualitiesForCurrentTrack: [CloudQualityOption] {
        guard let track = currentTrack, track.isCloud else { return [] }
        let root = library.root(track.rootID)
        return library.provider(for: track, root: root)?.availableQualities ?? []
    }

    var activeQualityIDForCurrentTrack: String? {
        guard let track = currentTrack, track.isCloud else { return nil }
        if let override = currentTrackQualityOverride, override.trackID == track.id {
            return override.qualityID
        }
        return currentStreamQualityID
    }

    /// Switches audio quality strictly for the currently loaded cloud track, preserving playback position.
    func switchCurrentTrackQuality(to qualityID: String) {
        guard let track = currentTrack, track.isCloud else { return }
        let cleanID = qualityID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else { return }
        let root = library.root(track.rootID)
        let validIDs = Set((library.provider(for: track, root: root)?.availableQualities ?? []).map(\.id))
        guard validIDs.isEmpty || validIDs.contains(cleanID) else { return }

        let wasPlaying = isPlaying || isBuffering
        let savedPosition = max(0, isLoaded ? engine.currentTime : currentTime)
        cancelCloudLoad()
        currentTrackQualityOverride = (trackID: track.id, qualityID: cleanID)
        startCloudTrack(
            track,
            autoplay: wasPlaying,
            at: savedPosition,
            failures: 0,
            qualityOverride: cleanID,
            forceRefresh: true
        )
    }

    private func fallbackQualityLabel(
        for qualityID: String?,
        track: Track,
        root: LibraryRoot?,
        cachedURL: URL? = nil
    ) -> String? {
        let provider = library.provider(for: track, root: root)
        let qualities = provider?.availableQualities ?? []
        guard !qualities.isEmpty else { return nil }
        if cachedURL?.pathExtension.lowercased() == "flac",
           qualityID == "highest" || qualityID == nil {
            return "FLAC"
        }
        let targetID = qualityID ?? provider?.effectiveQualityID(root: root, purpose: .stream, overrideQualityID: nil)
        if let targetID, let opt = qualities.first(where: { $0.id == targetID }) {
            return opt.badge ?? opt.label
        }
        return qualities.first.map { $0.badge ?? $0.label }
    }

    private func startCloudTrack(
        _ track: Track,
        autoplay: Bool,
        at position: TimeInterval,
        failures: Int,
        qualityOverride: String? = nil,
        forceRefresh: Bool = false
    ) {
        cloudLoadGeneration += 1
        let gen = cloudLoadGeneration
        wantsPlayback = autoplay
        engine.unload()
        isLoaded = false
        isPlaying = false
        currentStreamExpiresAt = nil
        currentStreamLoadedAt = nil
        streamNeedsReloadOnResume = false
        if autoplay { pausedAt = nil }
        currentTrack = track
        duration = track.duration
        currentTime = min(max(position, 0), track.duration)
        errorMessage = nil
        bufferingProgress = nil
        isBuffering = true

        let root = library.root(track.rootID)
        let cache = cloudAudio
        let activeOverride = qualityOverride ?? (currentTrackQualityOverride?.trackID == track.id ? currentTrackQualityOverride?.qualityID : nil)
        let initialQuality = library.provider(for: track, root: root)?
            .effectiveQualityID(root: root, purpose: .stream, overrideQualityID: activeOverride)
            ?? activeOverride
            ?? root?.streamQualityID
        currentStreamQualityID = initialQuality
        currentStreamQualityLabel = fallbackQualityLabel(for: initialQuality, track: track, root: root)
        updateNowPlaying()

        cloudLoadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let effectiveQuality = await cache.effectiveQualityID(
                    for: track,
                    root: root,
                    purpose: .stream,
                    overrideQualityID: activeOverride
                ) ?? initialQuality
                if self.currentStreamQualityID != effectiveQuality {
                    self.currentStreamQualityID = effectiveQuality
                    self.currentStreamQualityLabel = self.fallbackQualityLabel(for: effectiveQuality, track: track, root: root)
                }

                if !forceRefresh, let cachedURL = await cache.cachedURLIfPresent(for: track.id, qualityID: effectiveQuality) {
                    self.currentStreamQualityLabel = self.fallbackQualityLabel(
                        for: effectiveQuality,
                        track: track,
                        root: root,
                        cachedURL: cachedURL
                    )
                    try await self.loadCachedCloudFile(
                        cachedURL,
                        track: track,
                        root: root,
                        qualityID: effectiveQuality,
                        cache: cache,
                        autoplay: autoplay,
                        position: position,
                        gen: gen
                    )
                    return
                }

                var didResolveForStreamCheck = false
                if !cache.usesCustomDownloader {
                    let stream = try await cache.resolveStream(
                        track: track,
                        root: root,
                        purpose: .stream,
                        qualityID: effectiveQuality,
                        forceRefresh: forceRefresh
                    )
                    guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                    didResolveForStreamCheck = true
                    self.currentStreamQualityID = stream.actualQuality ?? effectiveQuality
                    self.currentStreamQualityLabel = stream.qualityLabel
                        ?? self.fallbackQualityLabel(for: self.currentStreamQualityID, track: track, root: root)

                    let shouldStream = (stream.contentLength ?? 0) > CloudAudioCache.streamingThresholdBytes
                        || track.duration > 600
                    if shouldStream {
                        if forceRefresh {
                            await cache.remove(trackID: track.id)
                        }
                        self.startProgressiveStream(
                            stream,
                            track: track,
                            root: root,
                            qualityID: effectiveQuality,
                            cache: cache,
                            autoplay: autoplay,
                            position: position,
                            failures: failures,
                            gen: gen,
                            hasRetried: false
                        )
                        return
                    }
                }

                if forceRefresh && didResolveForStreamCheck {
                    await cache.remove(trackID: track.id)
                }
                var cachedURL = try await cache.resolveAndCache(
                    track: track,
                    root: root,
                    purpose: .stream,
                    qualityID: effectiveQuality,
                    forceRefresh: didResolveForStreamCheck ? false : forceRefresh,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.cloudLoadGeneration == gen else { return }
                            self.bufferingProgress = progress
                        }
                    }
                )
                guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                if self.currentStreamQualityLabel == nil {
                    self.currentStreamQualityLabel = self.fallbackQualityLabel(
                        for: self.currentStreamQualityID ?? effectiveQuality,
                        track: track,
                        root: root,
                        cachedURL: cachedURL
                    )
                }

                do {
                    try self.engine.load(url: cachedURL)
                } catch {
                    // Cached file may be corrupt or incomplete; re-resolve once before failing over.
                    await cache.remove(trackID: track.id)
                    cachedURL = try await cache.resolveAndCache(
                        track: track,
                        root: root,
                        purpose: .stream,
                        qualityID: effectiveQuality,
                        forceRefresh: true,
                        onProgress: { [weak self] progress in
                            Task { @MainActor [weak self] in
                                guard let self, self.cloudLoadGeneration == gen else { return }
                                self.bufferingProgress = progress
                            }
                        }
                    )
                    guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                    try self.engine.load(url: cachedURL)
                }

                guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                if self.library.isFileEmbeddedCloudTrack(track) {
                    let lib = self.library
                    Task { @MainActor [weak self] in
                        await lib.enrichCachedCloudTrack(track.id, cachedURL: cachedURL)
                        if let self, self.currentTrack?.id == track.id, let refreshed = lib.track(track.id) {
                            self.currentTrack = refreshed
                            self.updateNowPlaying()
                        }
                    }
                }
                self.finishCloudFileLoad(track: track, autoplay: autoplay, position: position)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                self.handleCloudTrackFailure(track: track, autoplay: autoplay, failures: failures, error: error)
            }
        }
    }

    private func loadCachedCloudFile(
        _ initialURL: URL,
        track: Track,
        root: LibraryRoot?,
        qualityID: String?,
        cache: CloudAudioCache,
        autoplay: Bool,
        position: TimeInterval,
        gen: Int
    ) async throws {
        var cachedURL = initialURL
        do {
            try engine.load(url: cachedURL)
        } catch {
            await cache.remove(trackID: track.id)
            cachedURL = try await cache.resolveAndCache(
                track: track,
                root: root,
                purpose: .stream,
                qualityID: qualityID,
                forceRefresh: true,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.cloudLoadGeneration == gen else { return }
                        self.bufferingProgress = progress
                    }
                }
            )
            guard !Task.isCancelled, cloudLoadGeneration == gen else { return }
            try engine.load(url: cachedURL)
        }
        guard !Task.isCancelled, cloudLoadGeneration == gen else { return }
        if self.library.isFileEmbeddedCloudTrack(track) {
            let lib = self.library
            Task { @MainActor [weak self] in
                await lib.enrichCachedCloudTrack(track.id, cachedURL: cachedURL)
                if let self, self.currentTrack?.id == track.id, let refreshed = lib.track(track.id) {
                    self.currentTrack = refreshed
                    self.updateNowPlaying()
                }
            }
        }
        finishCloudFileLoad(track: track, autoplay: autoplay, position: position)
    }

    private func finishCloudFileLoad(track: Track, autoplay: Bool, position: TimeInterval) {
        isBuffering = false
        bufferingProgress = nil
        isLoaded = true
        currentStreamExpiresAt = nil
        currentStreamLoadedAt = nil
        streamNeedsReloadOnResume = false
        streamRecoveryAttempts = 0
        if autoplay { pausedAt = nil }
        listened = 0
        playCounted = false
        markedRecent = false
        duration = engine.duration > 0 ? engine.duration : track.duration
        if position > 0, position < engine.duration - 1 {
            engine.seek(to: position)
        }
        currentTime = engine.currentTime
        if autoplay { startEngine() }
        isPlaying = engine.isPlaying
        updateNowPlaying()
        prefetchNextCloudTrack()
    }

    private func startProgressiveStream(
        _ stream: CloudStreamResult,
        track: Track,
        root: LibraryRoot?,
        qualityID: String?,
        cache: CloudAudioCache,
        autoplay: Bool,
        position: TimeInterval,
        failures: Int,
        gen: Int,
        hasRetried: Bool
    ) {
        currentStreamExpiresAt = stream.expiresAt
        currentStreamLoadedAt = nowProvider()
        streamNeedsReloadOnResume = false
        engine.onStreamInitialChunk = { [weak self] chunkData in
            guard let self, self.cloudLoadGeneration == gen else { return }
            guard self.library.isFileEmbeddedCloudTrack(track) else { return }
            let lib = self.library
            Task { @MainActor [weak self] in
                await lib.enrichCloudTrackFromInitialData(track.id, data: chunkData)
                if let self, self.currentTrack?.id == track.id, let refreshed = lib.track(track.id) {
                    self.currentTrack = refreshed
                    if self.duration <= 0, refreshed.duration > 0 {
                        self.duration = refreshed.duration
                    }
                    self.updateNowPlaying()
                }
            }
        }
        engine.onStreamReady = { [weak self] dur in
            guard let self, self.cloudLoadGeneration == gen else { return }
            if dur > 0 { self.duration = dur }
            self.streamRecoveryAttempts = 0
            self.isBuffering = false
            self.bufferingProgress = nil
            self.isLoaded = true
            self.currentTime = self.engine.currentTime
            self.isPlaying = self.engine.isPlaying
            self.updateNowPlaying()
        }
        engine.onStreamBufferingChanged = { [weak self] buffering in
            guard let self, self.cloudLoadGeneration == gen else { return }
            if self.isLoaded {
                self.isBuffering = buffering
            }
        }
        engine.onStreamFailed = { [weak self] _ in
            guard let self, self.cloudLoadGeneration == gen else { return }
            let resumePos = self.bestCurrentPosition()
            self.queues.setActivePosition(resumePos)
            let shouldPlay = self.wantsPlayback
            if !shouldPlay {
                self.engine.unload()
                self.isLoaded = false
                self.isBuffering = false
                self.isPlaying = false
                self.streamNeedsReloadOnResume = true
                self.currentTime = resumePos
                self.updateNowPlaying()
                return
            }
            if self.streamRecoveryAttempts < Self.maxStreamRecoveryAttempts {
                self.streamRecoveryAttempts += 1
                self.isBuffering = true
                self.isPlaying = false
                self.cloudLoadTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        let refreshed = try await cache.resolveStream(
                            track: track,
                            root: root,
                            purpose: .stream,
                            qualityID: qualityID,
                            forceRefresh: true
                        )
                        guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                        self.currentStreamQualityID = refreshed.actualQuality ?? qualityID
                        self.currentStreamQualityLabel = refreshed.qualityLabel
                            ?? self.fallbackQualityLabel(for: self.currentStreamQualityID, track: track, root: root)
                        self.startProgressiveStream(
                            refreshed,
                            track: track,
                            root: root,
                            qualityID: qualityID,
                            cache: cache,
                            autoplay: true,
                            position: resumePos,
                            failures: failures,
                            gen: gen,
                            hasRetried: false
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled, self.cloudLoadGeneration == gen else { return }
                        self.handleCloudTrackFailure(track: track, autoplay: true, failures: failures, error: error)
                    }
                }
            } else {
                self.handleCloudTrackFailure(track: track, autoplay: true, failures: failures, error: nil)
            }
        }

        engine.loadStream(
            url: stream.url,
            fallbackURLs: stream.fallbackURLs,
            headers: stream.headers,
            contentLength: stream.contentLength,
            fileExtension: stream.fileExtension,
            estimatedDuration: track.duration
        )
        listened = 0
        playCounted = false
        markedRecent = false
        if position > 0, (track.duration == 0 || position < track.duration - 1) {
            engine.seek(to: position)
        }
        if autoplay { startEngine() }
        isPlaying = engine.isPlaying
        updateNowPlaying()
    }

    private func handleCloudTrackFailure(track: Track, autoplay: Bool, failures: Int, error: Error? = nil) {
        isBuffering = false
        bufferingProgress = nil
        let nextFailures = failures + 1
        var advanced: String?
        if nextFailures < Self.maxConsecutiveFailures {
            queues.updateActive { advanced = $0.next(auto: false) }
        }
        if advanced != nil {
            startCurrent(autoplay: autoplay, at: 0, startingFailures: nextFailures)
        } else {
            engine.unload()
            wantsPlayback = false
            isLoaded = false
            isPlaying = false
            currentStreamExpiresAt = nil
            currentStreamLoadedAt = nil
            streamNeedsReloadOnResume = true
            if let cloudErr = error as? CloudSourceError {
                switch cloudErr {
                case .extensionUnavailable:
                    errorMessage = cloudErr.localizedDescription
                case .permissionDenied, .rateLimited where nextFailures == 1:
                    errorMessage = cloudErr.localizedDescription
                default:
                    errorMessage = nextFailures > 1
                        ? L10n.tr("Playback stopped: %@ songs in a row could not be played.", String(nextFailures))
                        : L10n.tr("“%@” could not be played.", track.title)
                }
            } else {
                errorMessage = nextFailures > 1
                    ? L10n.tr("Playback stopped: %@ songs in a row could not be played.", String(nextFailures))
                    : L10n.tr("“%@” could not be played.", track.title)
            }
            updateNowPlaying()
        }
    }

    private func prefetchNextCloudTrack() {
        guard let nextIndex = queues.active.upcomingIndices.first,
              queues.active.trackIDs.indices.contains(nextIndex),
              let nextTrack = library.track(queues.active.trackIDs[nextIndex]),
              nextTrack.isCloud,
              nextTrack.duration <= 900 else { return }
        let root = library.root(nextTrack.rootID)
        let cache = cloudAudio
        Task.detached(priority: .utility) {
            await cache.prefetch(track: nextTrack, root: root)
        }
    }

    private func clearPlayback() {
        wantsPlayback = false
        cancelCloudLoad()
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        engine.unload()
        isLoaded = false
        currentStreamExpiresAt = nil
        currentStreamLoadedAt = nil
        pausedAt = nil
        streamRecoveryAttempts = 0
        streamNeedsReloadOnResume = false
        currentTrack = nil
        currentStreamQualityID = nil
        currentStreamQualityLabel = nil
        currentTrackQualityOverride = nil
        isPlaying = false
        duration = 0
        currentTime = 0
        updateNowPlaying()
    }

    // MARK: Starting playback

    /// Replaces the active queue with `ids` and plays from `startAt`.
    func play(_ ids: [String], startAt: Int) {
        guard !ids.isEmpty else { return }
        errorMessage = nil
        queues.updateActive { $0.replace(with: ids, startAt: startAt) }
        startCurrent(autoplay: true)
    }

    func playInNewQueue(_ ids: [String], startAt: Int = 0, name: String? = nil) {
        guard !ids.isEmpty else { return }
        persistPosition()
        _ = queues.addQueue(name: name, trackIDs: ids, startAt: startAt, activate: true)
        errorMessage = nil
        startCurrent(autoplay: true)
    }

    func playInNamedQueue(_ ids: [String], name: String, startAt: Int = 0, shuffle: Bool? = nil) {
        guard !ids.isEmpty else { return }
        if isLoaded {
            queues.setActivePosition(engine.currentTime)
        }
        _ = queues.activateOrCreateNamedQueue(name: name, trackIDs: ids, startAt: startAt, shuffle: shuffle)
        errorMessage = nil
        startCurrent(autoplay: true)
    }

    /// Creates or replaces a named queue without switching away from another active queue,
    /// preserving current-song playback when that named queue is already active.
    func syncNamedQueue(_ ids: [String], name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ids.isEmpty, !trimmed.isEmpty else { return }
        syncQueuePreservingPlayback(name: trimmed, trackIDs: ids)
    }

    func playNext(_ ids: [String]) {
        let wasEmpty = queues.active.currentTrackID == nil
        queues.updateActive { $0.insertNext(ids) }
        if wasEmpty { startCurrent(autoplay: true) }
    }

    /// Appends to a queue (the viewed queue when `queue` is nil).
    func addToQueue(_ ids: [String], queue: UUID?) {
        let target = queue ?? queues.viewedQueueID
        let startsPlayback = target == queues.activeID && queues.active.currentTrackID == nil
        queues.update(target) { $0.append(ids) }
        if startsPlayback { startCurrent(autoplay: true) }
    }

    // MARK: Transport

    func togglePlayPause() {
        if isPlaying && !isBuffering && !engine.isPlaying {
            isPlaying = false
        }
        if isPlaying || isBuffering {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        if isPlaying && !isBuffering && !engine.isPlaying {
            isPlaying = false
        }
        guard !isPlaying else { return }
        errorMessage = nil
        wantsPlayback = true
        let savedPosition = bestCurrentPosition()
        streamRecoveryAttempts = 0

        if isLoaded, let track = currentTrack, track.isCloud, engine.isRemoteStream,
           shouldRefreshRemoteStreamOnResume() {
            pausedAt = nil
            streamNeedsReloadOnResume = false
            startCloudTrack(track, autoplay: true, at: savedPosition, failures: 0, forceRefresh: true)
            return
        }

        if isLoaded && engine.hasLoadedMedia && !streamNeedsReloadOnResume {
            pausedAt = nil
            startEngine()
            isPlaying = engine.isPlaying
            if isPlaying {
                updateNowPlaying()
                return
            }
            if !isRecoveringResume {
                isRecoveringResume = true
                defer { isRecoveringResume = false }
                isLoaded = false
                queues.setActivePosition(savedPosition)
                if let track = currentTrack, track.isCloud {
                    startCloudTrack(track, autoplay: true, at: savedPosition, failures: 0, forceRefresh: true)
                } else {
                    startCurrent(autoplay: true, at: savedPosition)
                }
                return
            }
            updateNowPlaying()
        } else {
            let needsForceRefresh = streamNeedsReloadOnResume
            pausedAt = nil
            streamNeedsReloadOnResume = false
            if needsForceRefresh, let track = currentTrack, track.isCloud {
                startCloudTrack(track, autoplay: true, at: savedPosition, failures: 0, forceRefresh: true)
            } else {
                startCurrent(autoplay: true, at: savedPosition)
            }
        }
    }

    func pause() {
        wantsPlayback = false
        resumeAfterInterruption = false
        pausedAt = nowProvider()
        if isBuffering {
            if isLoaded {
                engine.pause()
                isBuffering = false
                isPlaying = false
                currentTime = engine.currentTime
                persistPosition()
            } else {
                cancelCloudLoad()
                engine.unload()
                isPlaying = false
                queues.setActivePosition(currentTime)
                queues.save()
                history.save()
            }
            updateNowPlaying()
            return
        }
        guard isPlaying else { return }
        engine.pause()
        isPlaying = false
        currentTime = engine.currentTime
        persistPosition()
        updateNowPlaying()
    }

    func next() {
        let wasPlaying = isPlaying || isBuffering
        var advanced: String?
        queues.updateActive { advanced = $0.next(auto: false) }
        if advanced != nil { startCurrent(autoplay: wasPlaying) }
    }

    /// Restarts the track when more than a few seconds in, otherwise goes to the previous one.
    func previous() {
        if isLoaded, engine.currentTime > Self.restartThreshold {
            seek(to: 0)
            return
        }
        let wasPlaying = isPlaying || isBuffering
        queues.updateActive { _ = $0.previous() }
        startCurrent(autoplay: wasPlaying)
    }

    func seek(to time: TimeInterval) {
        guard isLoaded else { return }
        let clamped = min(max(time, 0), max(duration, 0))
        engine.seek(to: clamped)
        currentTime = engine.currentTime
        queues.setActivePosition(currentTime)
        updateNowPlaying()
    }

    func seek(by delta: TimeInterval) {
        let base = isLoaded ? engine.currentTime : currentTime
        seek(to: base + delta)
    }

    func jump(to index: Int) {
        errorMessage = nil
        queues.updateActive { $0.jump(to: index) }
        startCurrent(autoplay: true)
    }

    func toggleShuffle() {
        var rng = SystemRandomNumberGenerator()
        queues.updateActive { $0.setShuffle(!$0.shuffle, using: &rng) }
    }

    func cycleRepeat() {
        queues.updateActive {
            switch $0.repeatMode {
            case .off: $0.repeatMode = .all
            case .all: $0.repeatMode = .one
            case .one: $0.repeatMode = .off
            }
        }
    }

    /// Adds listening time for the loaded track. A song counts as played once half of it has
    /// been listened to; skipping after a few seconds does not count.
    func noteListening(_ seconds: TimeInterval) {
        guard isLoaded, let track = currentTrack else { return }
        listened += seconds
        guard !track.isEphemeral, !PlayHistoryStore.isEphemeralTrackID(track.id) else { return }
        history.addListening(seconds)
        if !markedRecent, listened >= Self.recentAfter {
            markedRecent = true
            history.markStarted(track.id)
        }
        if !playCounted, duration > 0, listened >= duration / 2 { countPlay(track) }
    }

    private func countPlay(_ track: Track) {
        guard !track.isEphemeral, !PlayHistoryStore.isEphemeralTrackID(track.id) else { return }
        playCounted = true
        markedRecent = true
        history.recordPlay(track.id)
    }

    /// The loaded file finished playing by itself.
    func trackDidEnd() {
        if isLoaded, !playCounted, let track = currentTrack { countPlay(track) }
        let stopAfter = sleepMode == .endOfTrack
        if stopAfter { setSleep(.off) }
        var advanced: String?
        queues.updateActive { advanced = $0.next(auto: true) }
        if advanced != nil {
            startCurrent(autoplay: !stopAfter)
        } else {
            // End of the queue with repeat off: rest at the start of the last track.
            wantsPlayback = false
            engine.pause()
            engine.seek(to: 0)
            isPlaying = false
            currentTime = 0
            persistPosition()
            updateNowPlaying()
        }
    }

    // MARK: Queues

    func playTrack(inQueue queueID: UUID, at index: Int) {
        guard let queue = queues.queues.first(where: { $0.id == queueID }),
              queue.trackIDs.indices.contains(index) else { return }
        errorMessage = nil
        if queueID != queues.activeID {
            persistPosition()
            queues.setActive(queueID)
        }
        queues.updateActive { $0.jump(to: index) }
        startCurrent(autoplay: true)
    }

    func switchQueue(to id: UUID) {
        guard id != queues.activeID else { return }
        let wasPlaying = isPlaying || isBuffering
        persistPosition()
        queues.setActive(id)
        errorMessage = nil
        startCurrent(autoplay: wasPlaying, at: queues.active.position)
    }

    func deleteQueue(_ id: UUID) {
        _ = deleteQueueWithUndo(id)
    }

    /// Deletes a queue and returns a snapshot so playback, ephemeral tracks, and queue ordering can be restored.
    /// Returns `nil` when only one queue remains or `id` does not match an existing queue.
    @discardableResult
    func deleteQueueWithUndo(_ id: UUID) -> DeletedQueueEntry? {
        guard queues.queues.count > 1,
              let targetQueue = queues.queues.first(where: { $0.id == id }) else {
            return nil
        }
        let wasActive = id == queues.activeID
        let wasPlaying = wasActive && (isPlaying || isBuffering)
        if wasActive {
            queues.setActivePosition(bestCurrentPosition())
        }
        var seenEphemeral = Set<String>()
        let ephemeralTracks = targetQueue.trackIDs.compactMap { trackID -> Track? in
            guard seenEphemeral.insert(trackID).inserted,
                  let track = library.track(trackID),
                  track.isEphemeral || track.id.hasPrefix(Track.ephemeralIDPrefix) else {
                return nil
            }
            return track
        }
        guard let record = queues.deleteQueueWithUndo(id) else { return nil }
        if wasActive, queues.activeID != id {
            pauseAndLoadFallbackAfterQueueRemoval()
        }
        return DeletedQueueEntry(
            record: record,
            wasPlaying: wasPlaying,
            ephemeralTracks: ephemeralTracks
        )
    }

    /// Restores a queue deleted via `deleteQueueWithUndo(_:)`, re-registering any ephemeral tracks
    /// and resuming playback if the deleted queue had been active.
    func restoreDeletedQueue(_ entry: DeletedQueueEntry) {
        guard !queues.queues.contains(where: { $0.id == entry.record.queue.id }) else { return }
        if !entry.ephemeralTracks.isEmpty {
            library.registerEphemeralTracks(entry.ephemeralTracks)
        }
        if entry.wasActive {
            persistPosition()
        }
        queues.restoreDeletedQueue(entry.record)
        if entry.wasActive {
            errorMessage = nil
            startCurrent(autoplay: entry.wasPlaying, at: entry.record.queue.position)
        }
    }

    private func pauseAndLoadFallbackAfterQueueRemoval() {
        cancelCloudLoad()
        engine.unload()
        isLoaded = false
        isPlaying = false
        errorMessage = nil
        if let id = queues.active.currentTrackID, let track = library.track(id) {
            if track.isCloud {
                currentTrack = track
                duration = track.duration
                currentTime = min(max(queues.active.position, 0), track.duration)
                updateNowPlaying()
            } else if !loadCurrent(autoplay: false, at: queues.active.position) {
                clearPlayback()
            }
        } else {
            clearPlayback()
        }
    }

    func removeFromQueue(at index: Int, inQueue queueID: UUID? = nil) {
        let target = queueID ?? queues.viewedQueueID
        if target == queues.activeID {
            let removingCurrent = index == queues.active.currentIndex
            let wasPlaying = isPlaying || isBuffering
            queues.updateActive { $0.remove(at: index) }
            if removingCurrent { startCurrent(autoplay: wasPlaying) }
        } else {
            queues.update(target) { $0.remove(at: index) }
        }
    }

    func removeFromQueueWithUndo(at index: Int, inQueue queueID: UUID? = nil) -> RemovedQueueEntry? {
        let target = queueID ?? queues.viewedQueueID
        guard let targetQueue = queues.queues.first(where: { $0.id == target }),
              targetQueue.trackIDs.indices.contains(index) else {
            return nil
        }
        let trackID = targetQueue.trackIDs[index]
        let wasCurrent = (target == queues.activeID && index == targetQueue.currentIndex)
        let wasPlaying = isPlaying || isBuffering
        let pos = (wasCurrent && isLoaded) ? engine.currentTime : targetQueue.position
        let ephemeral = library.track(trackID).flatMap { $0.isEphemeral ? $0 : nil }
        let entry = RemovedQueueEntry(
            queueID: target,
            trackID: trackID,
            index: index,
            wasCurrent: wasCurrent,
            position: pos,
            wasPlaying: wasPlaying,
            ephemeralTrack: ephemeral
        )
        removeFromQueue(at: index, inQueue: target)
        return entry
    }

    func restoreToQueue(_ entry: RemovedQueueEntry) {
        guard queues.queues.contains(where: { $0.id == entry.queueID }) else { return }
        if let ephemeralTrack = entry.ephemeralTrack {
            library.registerEphemeralTracks([ephemeralTrack])
        }
        queues.update(entry.queueID) {
            $0.restore(
                at: entry.index,
                trackID: entry.trackID,
                makeCurrent: entry.wasCurrent,
                restoredPosition: entry.position
            )
        }
        if entry.wasCurrent && entry.queueID == queues.activeID {
            startCurrent(autoplay: entry.wasPlaying, at: entry.position)
        }
    }

    func moveInQueue(from source: IndexSet, to destination: Int, inQueue queueID: UUID? = nil) {
        queues.update(queueID ?? queues.viewedQueueID) { $0.move(from: source, to: destination) }
    }

    func sortActiveQueue(by order: TrackSortOrder) {
        sortQueue(queues.activeID, by: order)
    }

    func sortQueue(_ queueID: UUID? = nil, by order: TrackSortOrder) {
        let target = queueID ?? queues.viewedQueueID
        guard let queue = queues.queues.first(where: { $0.id == target }) else { return }
        var map = library.tracksByID
        for id in queue.trackIDs where map[id] == nil {
            if let track = library.track(id) {
                map[id] = track
            }
        }
        let history = self.history
        queues.update(target) {
            $0.sort(
                by: order,
                tracksByID: map,
                playCount: { history.count(for: $0) },
                lastPlayed: { history.lastPlayed(for: $0) }
            )
        }
    }

    func toggleMute() {
        if isMuted {
            isMuted = false
            if volume <= 0 {
                volume = preMuteVolume > 0 ? preMuteVolume : 0.5
            }
        } else {
            if volume > 0 { preMuteVolume = volume }
            isMuted = true
        }
    }

    private static func clampVolume(_ value: Float) -> Float {
        guard value.isFinite else { return 1.0 }
        return min(max(value, 0), 1)
    }

    private func applyEffectiveVolume() {
        engine.outputVolume = isMuted ? 0 : volume
    }

    private func persistSettings() {
        settingsWriter.schedule()
    }

    /// Commits live playback position and synchronously flushes queues, history, and player settings.
    func flushPersistence() {
        if isLoaded {
            queues.setActivePosition(engine.currentTime)
        }
        queues.flushPersistence()
        history.flushPersistence()
        settingsWriter.flush()
    }

    func clearQueue(_ id: UUID? = nil) {
        let target = id ?? queues.activeID
        if target == queues.activeID {
            queues.updateActive { $0.replace(with: [], startAt: 0) }
            clearPlayback()
        } else {
            queues.update(target) { $0.replace(with: [], startAt: 0) }
        }
    }

    func restoreQueue(_ snapshot: PlayQueue, ephemeralTracks: [Track] = [], autoplay: Bool = false) {
        if !ephemeralTracks.isEmpty {
            library.registerEphemeralTracks(ephemeralTracks)
        }
        queues.update(snapshot.id) { $0 = snapshot }
        if snapshot.id == queues.activeID {
            startCurrent(autoplay: autoplay, at: snapshot.position)
        }
    }

    private func prepareForDeletingTracks(_ ids: Set<String>) {
        guard let current = currentTrack, ids.contains(current.id) else { return }
        clearPlayback()
    }

    private func trackUpdated(_ track: Track) {
        guard currentTrack?.id == track.id else { return }
        currentTrack = track
        updateNowPlaying()
    }

    private func syncFolderQueue(name: String, trackIDs: [String]) {
        syncQueuePreservingPlayback(name: name, trackIDs: trackIDs)
    }

    private func syncQueuePreservingPlayback(name: String, trackIDs: [String]) {
        let previousCurrentID = queues.active.currentTrackID
        let wasPlaying = isPlaying || isBuffering
        let queueID = queues.createOrReplaceQueue(named: name, trackIDs: trackIDs, startAt: nil)
        if queueID == queues.activeID, queues.active.currentTrackID != previousCurrentID {
            startCurrent(autoplay: wasPlaying)
        }
    }

    private func tracksRemoved(_ ids: Set<String>) {
        let currentRemoved = currentTrack.map { ids.contains($0.id) } ?? false
        let wasPlaying = isPlaying || isBuffering
        queues.removeTracks(ids)
        history.removeTracks(ids)
        if currentRemoved { startCurrent(autoplay: wasPlaying) }
    }

    func tracksRemapped(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        queues.remapTracks(map)
        history.remapTracks(map)
        if let current = currentTrack,
           let newID = map[current.id],
           let updated = library.track(newID) {
            currentTrack = updated
            if !updated.isCloud {
                currentStreamQualityID = nil
                currentStreamQualityLabel = nil
                currentTrackQualityOverride = nil
            }
            updateNowPlaying()
        }
    }

    // MARK: Persistence

    /// Shows the saved queue's track, paused at its saved position, after launch.
    func restore() {
        library.pruneEphemeralTracks(keeping: queues.allReferencedTrackIDs)
        if let id = queues.active.currentTrackID, let track = library.track(id), track.isCloud {
            cancelCloudLoad()
            isLoaded = false
            currentTrack = track
            let root = library.root(track.rootID)
            let defaultQ = library.provider(for: track, root: root)?
                .effectiveQualityID(root: root, purpose: .stream, overrideQualityID: nil)
            currentStreamQualityID = defaultQ
            currentStreamQualityLabel = fallbackQualityLabel(for: defaultQ, track: track, root: root)
            currentTrackQualityOverride = nil
            duration = track.duration
            currentTime = min(max(queues.active.position, 0), track.duration)
            isPlaying = false
            updateNowPlaying()
            return
        }
        _ = loadCurrent(autoplay: false, at: queues.active.position)
    }

    /// Records the position. `flush` writes it to disk; playback ticks pass false most of the time.
    func persistPosition(flush: Bool = true) {
        guard isLoaded else { return }
        queues.setActivePosition(engine.currentTime)
        if flush {
            queues.save()
            history.save()
        }
    }

    func tick() {
        guard isPlaying else { return }
        if !isBuffering && !engine.isPlaying {
            let pos = bestCurrentPosition()
            isPlaying = false
            currentTime = pos
            queues.setActivePosition(pos)
            updateNowPlaying()
            return
        }
        currentTime = engine.currentTime
        if !isBuffering {
            noteListening(Self.tickInterval)
        }
        tickCount += 1
        // Every 5 s in memory, every 30 s to disk; pausing and backgrounding flush immediately.
        if tickCount % 20 == 0 { persistPosition(flush: tickCount % 120 == 0) }
    }

    /// Internal test seam for verifying buffering-excluded listening stats deterministically.
    func setBufferingForTesting(_ buffering: Bool) {
        isBuffering = buffering
    }

    func reconcileOnForeground() {
        if isPlaying && !isBuffering && !engine.isPlaying {
            let pos = bestCurrentPosition()
            isPlaying = false
            currentTime = pos
            queues.setActivePosition(pos)
            updateNowPlaying()
        }
        if isLoaded && !engine.hasLoadedMedia {
            isLoaded = false
            if currentTrack?.isCloud == true {
                streamNeedsReloadOnResume = true
            }
        }
    }

    // MARK: Sleep timer

    func setSleep(_ mode: SleepMode) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepMode = mode
        guard case .until(let date) = mode else { return }
        sleepTask = Task { [weak self] in
            let delay = max(date.timeIntervalSinceNow, 0)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.sleepMode = .off
            self.pause()
        }
    }

    // MARK: System integration

    private func observeSystem() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                guard let self else { return }
                if type == .began {
                    let wasPlaying = self.isPlaying
                    self.pause()
                    self.resumeAfterInterruption = wasPlaying
                } else if type == .ended, self.resumeAfterInterruption {
                    self.resumeAfterInterruption = false
                    if options.contains(.shouldResume) { self.resume() }
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.pause() }
        })
        #if !targetEnvironment(macCatalyst)
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.configureAudioSession { try $0.setCategory(.playback, mode: .default) }
                let wasPlaying = self.isPlaying
                let pos = self.bestCurrentPosition()
                self.engine.handleMediaServicesReset()
                if wasPlaying {
                    self.resume()
                } else {
                    self.queues.setActivePosition(pos)
                    self.updateNowPlaying()
                }
            }
        })
        #endif
    }

    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor (PlayerController, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            commandTargets.append((command, command.addTarget(handler: Self.handler(self, action))))
        }
        add(center.playCommand) { player, _ in player.resume() }
        add(center.pauseCommand) { player, _ in player.pause() }
        add(center.togglePlayPauseCommand) { player, _ in player.togglePlayPause() }
        add(center.nextTrackCommand) { player, _ in player.next() }
        add(center.previousTrackCommand) { player, _ in player.previous() }
        add(center.changePlaybackPositionCommand) { player, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { player.seek(to: event.positionTime) }
        }
    }

    /// Built outside the main actor's isolation because the system may call these from any thread.
    private nonisolated static func handler(
        _ player: PlayerController, _ action: @escaping @MainActor (PlayerController, MPRemoteCommandEvent) -> Void
    ) -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { [weak player] event in
            Task { @MainActor in
                if let player { action(player, event) }
            }
            return .success
        }
    }

    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func updateNowPlaying() {
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let key = track.artworkKey {
            if let cached = library.artwork.cachedImage(forKey: key) {
                info[MPMediaItemPropertyArtwork] = Self.makeArtwork(cached)
            } else {
                let artworkCache = library.artwork
                nowPlayingArtworkTask = Task.detached(priority: .utility) { [weak self] in
                    guard let image = artworkCache.image(forKey: key), !Task.isCancelled else { return }
                    let mediaArtwork = Self.makeArtwork(image)
                    await MainActor.run { [weak self] in
                        guard let self,
                              !Task.isCancelled,
                              self.currentTrack?.artworkKey == key else { return }
                        var latest = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                        latest[MPMediaItemPropertyArtwork] = mediaArtwork
                        MPNowPlayingInfoCenter.default().nowPlayingInfo = latest
                    }
                }
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
