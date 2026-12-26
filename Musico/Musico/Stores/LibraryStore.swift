import Foundation
import Observation

enum LibraryError: LocalizedError {
    case duplicateRoot
    case notAFolder
    case invalidCloudURL
    case cannotDeleteAppFolderRoot
    case fileNotFoundOnDisk
    case cannotDeleteCloudItem
    var errorDescription: String? {
        switch self {
        case .duplicateRoot: L10n.trNonisolated("That location is already in your library.")
        case .notAFolder: L10n.trNonisolated("That location could not be opened as a folder.")
        case .invalidCloudURL: L10n.trNonisolated("Enter a valid Google Drive link or a link supported by an installed extension.")
        case .cannotDeleteAppFolderRoot: L10n.trNonisolated("The built-in music folder cannot be deleted from disk.")
        case .fileNotFoundOnDisk: L10n.trNonisolated("The file or folder could not be found on disk.")
        case .cannotDeleteCloudItem: L10n.trNonisolated("Cloud items can only be removed from the library.")
        }
    }
}

/// The music library: folder roots, the track index, playlists and favourites.
@MainActor @Observable
final class LibraryStore {
    struct CloudSyncProgress: Equatable, Sendable {
        var foldersDone: Int
        var foldersTotal: Int
        var tracksLoaded: Int
    }

    struct KnownDriveSubfolder: Equatable, Sendable {
        var id: String
        var resourceKey: String?
        var pathSegments: [String]
        var depth: Int
        var isLoaded: Bool = false
        var extraJSON: String? = nil

        var relativePath: String { pathSegments.joined(separator: "/") }
    }

    struct Album: Identifiable, Hashable, Sendable {
        var id: String
        var title: String
        var artist: String
        var trackIDs: [String]
        var artworkKey: String?
    }

    private struct LibraryFile: Codable, Sendable {
        var roots: [LibraryRoot]
        var tracks: [Track]
        var readerVersion: Int?
        var appFolderRemoved: Bool?
        var metadataOverrides: [String: TrackMetadataOverride]?
        var folderSortOrders: [String: FolderOrderState]?
        var knownAppFolders: [String]?
        var ephemeralTracks: [String: Track]?
    }
    /// Raised when tag reading improves, so songs indexed by an older build are read again.
    private static let readerVersion = 3
    @ObservationIgnored private var rereadAll = false

    private(set) var roots: [LibraryRoot] = []
    private(set) var tracks: [Track] = []
    private var index: LibraryIndex = .empty
    private(set) var tracksVersion: UInt64 = 0
    private(set) var ephemeralTracks: [String: Track] = [:]
    private(set) var metadataOverrides: [String: TrackMetadataOverride] = [:]
    private(set) var folderOrders: [String: FolderOrderState] = [:]
    @ObservationIgnored private var knownAppFolders: Set<String> = []
    private(set) var isScanning = false
    private(set) var scanProgress: (done: Int, total: Int) = (0, 0)
    private(set) var cloudSyncErrors: [UUID: String] = [:]
    private(set) var cloudSyncProgress: [UUID: CloudSyncProgress] = [:]
    private(set) var mergedFolderRedirects: [UUID: FolderRef] = [:]
    private var knownDriveSubfolders: [UUID: [String: KnownDriveSubfolder]] = [:]
    private var rootURLs: [UUID: URL] = [:]
    /// True once the user has removed the built-in root (only possible where it is removable).
    private(set) var appFolderRemoved = false
    /// On the Mac the built-in root is the user's Music folder, which they may not want indexed.
    @ObservationIgnored let appFolderRemovable: Bool

    @ObservationIgnored let playlistStore: PlaylistStore
    @ObservationIgnored private let cloudSync = CloudSyncCoordinator()
    @ObservationIgnored private var libraryWriter: MainActorDebouncedWriter<LibraryFile>!
    @ObservationIgnored private var tagWriteTask: Task<Void, Never>?

    var albums: [Album] { index.albums }
    var artists: [String] { index.artists }
    var tracksByID: [String: Track] { index.byID }
    var playlists: [Playlist] { playlistStore.playlists }
    var favourites: Set<String> { playlistStore.favourites }
    var favouritesSortOrder: TrackSortOrder { playlistStore.favouritesSortOrder }
    var favouritesOrder: [String] { playlistStore.favouritesOrder }

    @ObservationIgnored var onBeforeDeletingTracks: ((Set<String>) -> Void)?
    @ObservationIgnored var onTracksRemoved: ((Set<String>) -> Void)?
    @ObservationIgnored var onTracksRemapped: (([String: String]) -> Void)?
    @ObservationIgnored var onTrackUpdated: ((Track) -> Void)?
    @ObservationIgnored var onFolderAdded: ((_ name: String, _ trackIDs: [String]) -> Void)?
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let documentsURL: URL
    @ObservationIgnored private let reader: MetadataReading
    @ObservationIgnored let artwork: ArtworkCache
    @ObservationIgnored private let cloudFetcher: any CloudPlaylistFetching
    @ObservationIgnored private let providerRegistry: CloudProviderRegistry
    @ObservationIgnored private let extensionAvailabilityProvider: @Sendable (String) -> CloudExtensionAvailability
    @ObservationIgnored private let artworkDownloader: @Sendable (URL) async -> Data?
    /// How many newly read songs are published at a time during a scan.
    @ObservationIgnored private let scanBatchSize: Int
    @ObservationIgnored private let cloudProber: CloudMetadataProber?

    /// The built-in root: the app's own folder in Files, or the user's Music folder on the Mac.
    static var appFolderName: String {
        #if targetEnvironment(macCatalyst)
        "Music Folder"
        #else
        "Musico Folder"
        #endif
    }

    /// Files hides an app's folder while it is empty, so a first launch leaves a note in it.
    private static var appFolderRoot: LibraryRoot {
        LibraryRoot(id: LibraryRoot.appFolderID, name: appFolderName, kind: .appFolder, bookmark: nil)
    }

    private static func makeAppFolderVisible(_ folder: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path), names.isEmpty else { return }
        let note = "Copy music files or folders here, then open Musico and tap Rescan on the Folders tab.\n"
        try? Data(note.utf8).write(to: folder.appendingPathComponent("Put your music in this folder.txt"))
    }

    init(directory: URL, documentsURL: URL, reader: MetadataReading, artwork: ArtworkCache, scanBatchSize: Int = 100,
         appFolderRemovable: Bool = false,
         cloudFetcher: any CloudPlaylistFetching = LiveCloudService.shared,
         providerRegistry: CloudProviderRegistry? = nil,
         extensionAvailability: (@Sendable (String) -> CloudExtensionAvailability)? = nil,
         artworkDownloader: (@Sendable (URL) async -> Data?)? = nil,
         cloudStreamResolver: (any CloudStreamResolving)? = nil,
         cloudMetadataProber: CloudMetadataProber? = nil,
         persistenceDelay: TimeInterval = Persistence.defaultDebounceDelay,
         onLibraryDidWrite: (@Sendable (URL) -> Void)? = nil) {
        self.appFolderRemovable = appFolderRemovable
        self.scanBatchSize = max(scanBatchSize, 1)
        self.directory = directory
        self.documentsURL = documentsURL
        self.reader = reader
        self.artwork = artwork
        self.cloudFetcher = cloudFetcher
        self.playlistStore = PlaylistStore(directory: directory, persistenceDelay: persistenceDelay)
        let resolvedRegistry = providerRegistry ?? (cloudFetcher as? LiveCloudService)?.registry ?? .shared
        self.providerRegistry = resolvedRegistry
        if let cloudMetadataProber {
            self.cloudProber = cloudMetadataProber
        } else if let resolver = cloudStreamResolver ?? (cloudFetcher as? any CloudStreamResolving) {
            self.cloudProber = CloudMetadataProber(
                streamResolver: resolver,
                cachedFileLookup: { trackID in
                    let cacheDir = CloudAudioCache.shared.directory
                    let stem = Track.safeCacheStem(for: trackID)
                    for ext in ["flac", "m4a", "mp4", "mp3", "aac", "wav", "ogg", "opus", "webm", "aif", "aiff", "alac", "caf"] {
                        let url = cacheDir.appendingPathComponent("\(stem).\(ext)")
                        if FileManager.default.fileExists(atPath: url.path) {
                            return url
                        }
                    }
                    return nil
                }
            )
        } else {
            self.cloudProber = nil
        }
        self.extensionAvailabilityProvider = extensionAvailability ?? { [resolvedRegistry] pid in
            if resolvedRegistry.provider(forID: pid) != nil {
                return .available
            }
            if resolvedRegistry === CloudProviderRegistry.shared {
                return ExtensionStore.shared.availability(forProviderID: pid)
            }
            return .missing(providerID: pid)
        }
        self.artworkDownloader = artworkDownloader ?? Self.defaultArtworkDownload

        let file = Persistence.load(LibraryFile.self, from: directory.appendingPathComponent("library.json"))
        rereadAll = file != nil && file?.readerVersion != Self.readerVersion
        let savedAppRoot = file?.roots.first { $0.kind == .appFolder }
        var loadedRoots = file?.roots.filter { $0.kind != .appFolder } ?? []
        appFolderRemoved = appFolderRemovable && file?.appFolderRemoved == true
        if !appFolderRemoved {
            var appRoot = Self.appFolderRoot
            appRoot.excludedPaths = savedAppRoot?.excludedPaths
            appRoot.sourceURL = savedAppRoot?.sourceURL
            appRoot.remoteID = savedAppRoot?.remoteID
            appRoot.cookie = savedAppRoot?.cookie
            appRoot.lastSynced = savedAppRoot?.lastSynced
            appRoot.providerID = savedAppRoot?.providerID
            appRoot.linkedCloudKind = savedAppRoot?.linkedCloudKind
            appRoot.linkedProviderID = savedAppRoot?.linkedProviderID
            appRoot.trackedSubfolders = savedAppRoot?.trackedSubfolders
            loadedRoots.insert(appRoot, at: 0)
            rootURLs[LibraryRoot.appFolderID] = documentsURL
        }
        roots = loadedRoots
        #if !targetEnvironment(macCatalyst)
        Self.makeAppFolderVisible(documentsURL)
        #endif
        for index in roots.indices where roots[index].kind == .picked { resolve(rootAt: index) }
        metadataOverrides = file?.metadataOverrides ?? [:]
        folderOrders = file?.folderSortOrders ?? [:]
        let loadedTracks = file?.tracks ?? []
        if let savedKnown = file?.knownAppFolders {
            knownAppFolders = Set(savedKnown)
        } else if file != nil {
            knownAppFolders = Set(loadedTracks.filter { $0.rootID == LibraryRoot.appFolderID }.compactMap { Self.topFolderName($0.relativePath) })
        } else {
            knownAppFolders = Self.existingSubfolderNames(in: documentsURL)
        }
        ephemeralTracks = (file?.ephemeralTracks ?? [:]).mapValues { item in
            var copy = item
            copy.isEphemeral = true
            return copy
        }

        self.libraryWriter = MainActorDebouncedWriter(
            url: directory.appendingPathComponent("library.json"),
            delay: persistenceDelay,
            onDidWrite: onLibraryDidWrite
        ) { [unowned self] in
            LibraryFile(
                roots: self.roots,
                tracks: self.tracks,
                readerVersion: self.rereadAll ? nil : Self.readerVersion,
                appFolderRemoved: self.appFolderRemoved ? true : nil,
                metadataOverrides: self.metadataOverrides.isEmpty ? nil : self.metadataOverrides,
                folderSortOrders: self.folderOrders.isEmpty ? nil : self.folderOrders,
                knownAppFolders: Array(self.knownAppFolders).sorted(),
                ephemeralTracks: self.ephemeralTracks.isEmpty ? nil : self.ephemeralTracks
            )
        }

        commitTracks(loadedTracks.map { applyOverride(to: $0) }, save: false)

        cloudSync.setOnFlushProbes { [weak self] updates in
            self?.applyEnrichedMetadataBatch(updates)
        }

        if let prober = self.cloudProber {
            let artworkCache = self.artwork
            Task { @MainActor [weak self] in
                await prober.setOnTrackProbed { [weak self, artworkCache] trackID, metadata, discoveredLength in
                    let preStoredKey = await CloudSyncCoordinator.storeArtworkOffMain(metadata.artwork, artwork: artworkCache)
                    await MainActor.run {
                        self?.cloudSync.enqueueProbedUpdate(
                            CloudSyncCoordinator.PendingProbeUpdate(
                                trackID: trackID,
                                metadata: metadata,
                                preStoredArtworkKey: preStoredKey,
                                fileSize: nil,
                                remoteFileSize: discoveredLength,
                                markAsEmbeddedWhenEmpty: true
                            )
                        )
                    }
                }
                self?.enqueueCloudProbes()
            }
        }
    }

    func flushPendingProbes() {
        cloudSync.flushPendingProbes()
    }

    func flushPersistence() {
        cloudSync.flushPendingProbes()
        libraryWriter.flush()
        playlistStore.flushPersistence()
    }

    private func scheduleSaveLibrary() {
        libraryWriter.schedule()
    }

    /// Chains local file tag writes serially so rapid edits to the same track cannot race on disk.
    private func enqueueTagWrite(_ operation: @escaping @Sendable () async -> Void) {
        let previous = tagWriteTask
        tagWriteTask = Task.detached(priority: .utility) {
            await previous?.value
            await operation()
        }
    }

    private func commitTracks(_ newTracks: [Track], save: Bool = true) {
        let built = LibraryIndex.build(tracks: newTracks)
        index = built
        tracks = newTracks
        tracksVersion &+= 1
        if save {
            scheduleSaveLibrary()
        }
    }

    // MARK: Roots

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// On the Mac a bookmark only keeps its access across launches when it is made, and resolved,
    /// as a security-scoped one; iOS bookmarks of picked folders carry that implicitly.
    private static func makeBookmark(_ url: URL) -> Data? {
        #if targetEnvironment(macCatalyst)
        if let scoped = try? url.bookmarkData(options: [.withSecurityScope]) {
            return scoped
        }
        return try? url.bookmarkData()
        #else
        try? url.bookmarkData()
        #endif
    }

    private static func resolveBookmark(_ data: Data, isStale: inout Bool) -> URL? {
        #if targetEnvironment(macCatalyst)
        if let scoped = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &isStale) {
            return scoped
        }
        return try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale)
        #else
        try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale)
        #endif
    }

    /// Resolves a picked root's bookmark and starts security-scoped access, held for the life of the process.
    private func resolve(rootAt index: Int) {
        guard let bookmark = roots[index].bookmark else { return }
        var stale = false
        guard let url = Self.resolveBookmark(bookmark, isStale: &stale) else { return }
        _ = url.startAccessingSecurityScopedResource()
        guard Self.isDirectory(url) else {
            url.stopAccessingSecurityScopedResource()
            return
        }
        if stale, let fresh = Self.makeBookmark(url) { roots[index].bookmark = fresh }
        rootURLs[roots[index].id] = url
    }

    func provider(for root: LibraryRoot) -> (any CloudSourceProvider)? {
        providerRegistry.provider(forRoot: root)
    }

    func provider(for track: Track, root: LibraryRoot? = nil) -> (any CloudSourceProvider)? {
        let resolvedRoot = root ?? self.root(track.rootID)
        return providerRegistry.provider(forTrack: track, root: resolvedRoot)
    }

    func compatibleProviders(
        forSourceURL sourceURL: String?,
        excludingProviderID: String? = nil
    ) -> [any CloudSourceProvider] {
        let raw = (sourceURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return [] }
        let extracted = CloudSourceInput.extractFast(from: raw, registry: providerRegistry)
        guard !extracted.isEmpty else { return [] }
        return providerRegistry.allProviders().filter { provider in
            guard provider.supportsCollection else { return false }
            if let excludingProviderID, provider.id == excludingProviderID { return false }
            if provider.matchesURLPattern(rawText: raw, extractedURL: extracted) != nil {
                return true
            }
            if provider.id == BuiltInProviderID.googleDrive, GoogleDriveClient.isValidDriveID(extracted) {
                return true
            }
            return false
        }
    }

    func compatibleProviders(for root: LibraryRoot) -> [any CloudSourceProvider] {
        compatibleProviders(forSourceURL: root.sourceURL, excludingProviderID: root.effectiveProviderID)
    }

    func cloudExtensionAvailability(for root: LibraryRoot) -> CloudExtensionAvailability {
        guard root.kind == .cloudExtension else { return .available }
        if providerRegistry.provider(forRoot: root) != nil {
            return .available
        }
        guard let pid = root.resolvedProviderID,
              !pid.isEmpty,
              !CloudProviderRegistry.isLegacyRemovedBuiltInID(pid) else {
            return .missing(providerID: "")
        }
        return extensionAvailabilityProvider(pid)
    }

    func isAvailable(_ root: LibraryRoot) -> Bool {
        if root.kind == .cloudExtension {
            return cloudExtensionAvailability(for: root) == .available
        }
        return root.kind.isCloud || rootURLs[root.id] != nil
    }
    func isRemovable(_ root: LibraryRoot) -> Bool { root.kind != .appFolder || appFolderRemovable }
    func rootURL(_ id: UUID) -> URL? { rootURLs[id] }
    func root(_ id: UUID) -> LibraryRoot? { roots.first { $0.id == id } }
    func trackCount(forRoot rootID: UUID) -> Int { index.trackCount(forRoot: rootID) }

    private static func canonicalPath(_ url: URL) -> String {
        let raw = url.resolvingSymlinksInPath().standardizedFileURL.path
        if raw.count > 1 && raw.hasSuffix("/") {
            return String(raw.dropLast())
        }
        return raw
    }

    private func sameLocation(_ a: URL, _ b: URL) -> Bool {
        Self.canonicalPath(a) == Self.canonicalPath(b)
    }

    /// Returns the local root containing `url` (exact root match gives `relativePath == ""`).
    func containingLocalRoot(for url: URL) -> (root: LibraryRoot, relativePath: String)? {
        let targetPath = Self.canonicalPath(url)
        var bestMatch: (root: LibraryRoot, relativePath: String, rootLength: Int)?
        for root in roots where root.kind.isLocal {
            guard let rootURL = rootURLs[root.id] else { continue }
            let rootPath = Self.canonicalPath(rootURL)
            if targetPath == rootPath {
                return (root, "")
            }
            let prefix = rootPath == "/" ? "/" : rootPath + "/"
            if targetPath.hasPrefix(prefix) {
                let rel = LibraryRoot.normalizeFolderPath(String(targetPath.dropFirst(prefix.count)))
                if bestMatch == nil || rootPath.count > bestMatch!.rootLength {
                    bestMatch = (root, rel, rootPath.count)
                }
            }
        }
        return bestMatch.map { ($0.root, $0.relativePath) }
    }

    /// True when `url` is an existing local root or resides inside one.
    func containsLocalURL(_ url: URL) -> Bool {
        containingLocalRoot(for: url) != nil
    }

    func addRoot(url: URL) async throws {
        try await addRoot(url: url, notifyFolderAdded: true, skippingCloudRootID: nil)
    }

    private func addRoot(url: URL, notifyFolderAdded: Bool, skippingCloudRootID: UUID?) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        func fail(_ error: LibraryError) -> LibraryError {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return error
        }
        guard Self.isDirectory(url) else { throw fail(.notAFolder) }
        guard containingLocalRoot(for: url) == nil else { throw fail(.duplicateRoot) }
        guard let bookmark = Self.makeBookmark(url) else { throw fail(.notAFolder) }

        let newRootID = UUID()
        let parentPath = Self.canonicalPath(url)
        let parentPrefix = parentPath == "/" ? "/" : parentPath + "/"

        var migratedTrackedSubfolders: [String: CloudTrackingInfo] = [:]
        var migratedExcludedPaths: [String] = []
        var containedPickedIDs: [(id: UUID, relPath: String)] = []

        for existingRoot in roots where existingRoot.kind == .picked {
            guard let childURL = rootURLs[existingRoot.id] else { continue }
            let childPath = Self.canonicalPath(childURL)
            guard childPath.hasPrefix(parentPrefix) else { continue }
            let relPath = LibraryRoot.normalizeFolderPath(String(childPath.dropFirst(parentPrefix.count)))
            guard !relPath.isEmpty else { continue }
            containedPickedIDs.append((existingRoot.id, relPath))

            if existingRoot.isCloudTrackedLocal, let src = existingRoot.sourceURL {
                migratedTrackedSubfolders[relPath] = CloudTrackingInfo(
                    sourceURL: src,
                    remoteID: existingRoot.remoteID,
                    cloudKind: existingRoot.linkedCloudKind ?? .cloudExtension,
                    cookie: existingRoot.cookie,
                    lastSynced: existingRoot.lastSynced,
                    providerID: existingRoot.effectiveProviderID
                )
            }
            for (subRel, subInfo) in existingRoot.normalizedTrackedSubfolders {
                migratedTrackedSubfolders["\(relPath)/\(subRel)"] = subInfo
            }
            for excluded in existingRoot.normalizedExcludedPaths {
                let normEx = LibraryRoot.normalizeFolderPath(excluded)
                if !normEx.isEmpty {
                    migratedExcludedPaths.append("\(relPath)/\(normEx)")
                }
            }
        }

        if !containedPickedIDs.isEmpty {
            let relByChildID = Dictionary(uniqueKeysWithValues: containedPickedIDs.map { ($0.id, $0.relPath) })
            var trackIDMap: [String: String] = [:]
            var updatedTracks = tracks
            for idx in updatedTracks.indices {
                guard let relPrefix = relByChildID[updatedTracks[idx].rootID] else { continue }
                let oldID = updatedTracks[idx].id
                let newRel = LibraryRoot.normalizeFolderPath("\(relPrefix)/\(updatedTracks[idx].relativePath)")
                let newID = Track.makeID(rootID: newRootID, relativePath: newRel)
                updatedTracks[idx].rootID = newRootID
                updatedTracks[idx].relativePath = newRel
                updatedTracks[idx].id = newID
                trackIDMap[oldID] = newID
            }

            for (childID, relPrefix) in containedPickedIDs {
                let oldPrefix = "\(childID.uuidString)::"
                let matchingKeys = folderOrders.keys.filter { $0.hasPrefix(oldPrefix) }
                for oldKey in matchingKeys {
                    if let state = folderOrders.removeValue(forKey: oldKey) {
                        let sub = String(oldKey.dropFirst(oldPrefix.count))
                        let combined = sub.isEmpty ? relPrefix : "\(relPrefix)/\(sub)"
                        folderOrders[Self.folderKey(rootID: newRootID, path: combined)] = state
                    }
                }
                rootURLs[childID]?.stopAccessingSecurityScopedResource()
                rootURLs[childID] = nil
                cloudSyncErrors[childID] = nil
            }
            let removedIDs = Set(containedPickedIDs.map(\.id))
            roots.removeAll { removedIDs.contains($0.id) }
            commitTracks(updatedTracks, save: false)
            remapTrackIDs(trackIDMap)
        }

        let manifest = CloudExporter.loadManifest(in: url)
        let root = LibraryRoot(
            id: newRootID,
            name: url.lastPathComponent,
            kind: .picked,
            bookmark: bookmark,
            sourceURL: manifest?.sourceURL,
            remoteID: manifest?.remoteID,
            lastSynced: manifest.map { Date(timeIntervalSince1970: Double($0.lastSyncedEpochMs) / 1000.0) },
            excludedPaths: migratedExcludedPaths.isEmpty ? nil : migratedExcludedPaths.sorted(),
            linkedCloudKind: manifest?.cloudKind,
            trackedSubfolders: migratedTrackedSubfolders.isEmpty ? nil : migratedTrackedSubfolders,
            linkedProviderID: manifest?.resolvedProviderID
        )
        roots.append(root)
        rootURLs[root.id] = url
        scheduleSaveLibrary()
        if notifyFolderAdded {
            onFolderAdded?(root.name, [])
        }
        await rescan(skippingCloudRootID: skippingCloudRootID)
        if notifyFolderAdded {
            onFolderAdded?(root.name, tracks(under: root.id, path: "").map(\.id))
        }
    }

    func notifyFolderQueueSync(folderURL: URL) {
        let name = folderURL.lastPathComponent
        guard !name.isEmpty else { return }
        if let matchingRoot = roots.first(where: { root in
            guard let u = rootURLs[root.id] else { return false }
            return sameLocation(u, folderURL)
        }) {
            onFolderAdded?(matchingRoot.name, tracks(under: matchingRoot.id, path: "").map(\.id))
        } else {
            onFolderAdded?(name, [])
        }
    }

    func attachCloudTracking(toFolderURL folderURL: URL, from cloudRoot: LibraryRoot) {
        guard let match = containingLocalRoot(for: folderURL),
              let index = roots.firstIndex(where: { $0.id == match.root.id }) else { return }
        let normPath = LibraryRoot.normalizeFolderPath(match.relativePath)
        if normPath.isEmpty {
            roots[index].sourceURL = cloudRoot.sourceURL
            roots[index].remoteID = cloudRoot.remoteID
            roots[index].linkedCloudKind = cloudRoot.effectiveCloudKind
            roots[index].linkedProviderID = cloudRoot.effectiveProviderID
            roots[index].cookie = cloudRoot.cookie
            roots[index].streamQualityID = cloudRoot.streamQualityID
            roots[index].downloadQualityID = cloudRoot.downloadQualityID
            roots[index].lastSynced = Date()
        } else if let sourceURL = cloudRoot.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !sourceURL.isEmpty,
                  let cloudKind = cloudRoot.effectiveCloudKind {
            var map = roots[index].normalizedTrackedSubfolders
            map[normPath] = CloudTrackingInfo(
                sourceURL: sourceURL,
                remoteID: cloudRoot.remoteID,
                cloudKind: cloudKind,
                cookie: cloudRoot.cookie,
                lastSynced: Date(),
                providerID: cloudRoot.effectiveProviderID,
                streamQualityID: cloudRoot.streamQualityID,
                downloadQualityID: cloudRoot.downloadQualityID
            )
            roots[index].trackedSubfolders = map
        }
        scheduleSaveLibrary()
    }

    func registerExportedCloudFolder(
        destinationURL: URL,
        from cloudRoot: LibraryRoot,
        mergeCloudRoot: Bool = false
    ) async throws {
        let now = Date()
        let trimmedSource = cloudRoot.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trackingInfo: CloudTrackingInfo? = {
            guard let trimmedSource, !trimmedSource.isEmpty,
                  let cloudKind = cloudRoot.effectiveCloudKind else {
                return nil
            }
            return CloudTrackingInfo(
                sourceURL: trimmedSource,
                remoteID: cloudRoot.remoteID,
                cloudKind: cloudKind,
                cookie: cloudRoot.cookie,
                lastSynced: now,
                providerID: cloudRoot.effectiveProviderID,
                streamQualityID: cloudRoot.streamQualityID,
                downloadQualityID: cloudRoot.downloadQualityID
            )
        }()

        let shouldMerge = mergeCloudRoot
            && cloudRoot.kind.isCloud
            && roots.contains(where: { $0.id == cloudRoot.id })
        let cloudTracksSnapshot = shouldMerge ? (index.tracksByRoot[cloudRoot.id] ?? []) : []

        let targetRootID: UUID
        let targetRelPath: String
        let folderName: String
        var createdStandaloneRootID: UUID? = nil

        if let match = containingLocalRoot(for: destinationURL),
           let index = roots.firstIndex(where: { $0.id == match.root.id }) {
            let rootID = match.root.id
            let relPath = LibraryRoot.normalizeFolderPath(match.relativePath)
            if relPath.isEmpty {
                if let info = trackingInfo {
                    roots[index].sourceURL = info.sourceURL
                    roots[index].remoteID = info.remoteID
                    roots[index].linkedCloudKind = info.cloudKind
                    roots[index].linkedProviderID = info.resolvedProviderID
                    roots[index].cookie = info.cookie
                    roots[index].streamQualityID = info.streamQualityID
                    roots[index].downloadQualityID = info.downloadQualityID
                    roots[index].lastSynced = info.lastSynced
                }
            } else {
                let currentExcluded = roots[index].normalizedExcludedPaths.map(LibraryRoot.normalizeFolderPath)
                let filteredExcluded = currentExcluded.filter { ex in
                    guard !ex.isEmpty else { return false }
                    return !(relPath == ex || relPath.hasPrefix(ex + "/") || ex.hasPrefix(relPath + "/"))
                }
                roots[index].excludedPaths = filteredExcluded.isEmpty ? nil : filteredExcluded
                if let info = trackingInfo {
                    var map = roots[index].normalizedTrackedSubfolders
                    map[relPath] = info
                    roots[index].trackedSubfolders = map
                }
            }
            scheduleSaveLibrary()
            await rescan(skippingCloudRootID: shouldMerge ? cloudRoot.id : nil)
            targetRootID = rootID
            targetRelPath = relPath
            folderName = relPath.isEmpty ? (root(rootID)?.name ?? destinationURL.lastPathComponent) : destinationURL.lastPathComponent
        } else {
            try await addRoot(url: destinationURL, notifyFolderAdded: !shouldMerge, skippingCloudRootID: shouldMerge ? cloudRoot.id : nil)
            attachCloudTracking(toFolderURL: destinationURL, from: cloudRoot)
            guard let addedMatch = containingLocalRoot(for: destinationURL) else {
                return
            }
            targetRootID = addedMatch.root.id
            targetRelPath = LibraryRoot.normalizeFolderPath(addedMatch.relativePath)
            folderName = addedMatch.root.name
            if targetRelPath.isEmpty {
                createdStandaloneRootID = addedMatch.root.id
            }
        }

        if shouldMerge {
            let localTracks = tracks(under: targetRootID, path: targetRelPath)
            let manifest = CloudExporter.loadManifest(in: destinationURL)
            let trackIDMap = Self.buildMergedTrackIDMap(
                cloudTracks: cloudTracksSnapshot,
                localTracks: localTracks,
                targetRelPath: targetRelPath,
                manifest: manifest
            )

            let unmappedIDs = Set(cloudTracksSnapshot.map(\.id)).subtracting(trackIDMap.keys)
            guard !cloudTracksSnapshot.isEmpty, unmappedIDs.isEmpty else {
                // Keep the cloud root and user state intact when any cloud track is missing locally.
                if createdStandaloneRootID == nil {
                    onFolderAdded?(folderName, tracks(under: targetRootID, path: targetRelPath).map(\.id))
                }
                return
            }

            let oldFolderKey = Self.folderKey(rootID: cloudRoot.id, path: "")
            let newFolderKey = Self.folderKey(rootID: targetRootID, path: targetRelPath)
            if oldFolderKey != newFolderKey, var oldOrder = folderOrders.removeValue(forKey: oldFolderKey) {
                oldOrder.customTrackIDs = oldOrder.customTrackIDs.map { trackIDMap[$0] ?? $0 }
                if folderOrders[newFolderKey] == nil {
                    folderOrders[newFolderKey] = oldOrder
                }
            }

            remapTrackIDs(trackIDMap)

            cloudSync.cancelDriveTasks(for: cloudRoot.id)
            cloudSyncProgress[cloudRoot.id] = nil
            knownDriveSubfolders[cloudRoot.id] = nil
            cloudSyncErrors[cloudRoot.id] = nil

            let cloudOriginalIdx = roots.firstIndex(where: { $0.id == cloudRoot.id })
            if let cloudOriginalIdx {
                roots.remove(at: cloudOriginalIdx)
            }
            if let standaloneID = createdStandaloneRootID,
               let cloudOriginalIdx,
               let currentStandaloneIdx = roots.firstIndex(where: { $0.id == standaloneID }) {
                let standaloneRoot = roots.remove(at: currentStandaloneIdx)
                let insertIdx = min(cloudOriginalIdx, roots.count)
                roots.insert(standaloneRoot, at: insertIdx)
            }

            let remainingTracks = tracks.filter { $0.rootID != cloudRoot.id }
            publish(remainingTracks)
            mergedFolderRedirects[cloudRoot.id] = FolderRef(root: targetRootID, path: targetRelPath)
            onFolderAdded?(folderName, tracks(under: targetRootID, path: targetRelPath).map(\.id))
        } else if createdStandaloneRootID == nil {
            onFolderAdded?(folderName, tracks(under: targetRootID, path: targetRelPath).map(\.id))
        }
    }

    private static func normalizedTrackMatchKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func buildMergedTrackIDMap(
        cloudTracks: [Track],
        localTracks: [Track],
        targetRelPath: String,
        manifest: CloudFolderManifest?
    ) -> [String: String] {
        guard !cloudTracks.isEmpty, !localTracks.isEmpty else { return [:] }

        func relativeInDestination(for localTrack: Track) -> String {
            guard !targetRelPath.isEmpty else { return localTrack.relativePath }
            let prefix = targetRelPath + "/"
            if localTrack.relativePath.hasPrefix(prefix) {
                return String(localTrack.relativePath.dropFirst(prefix.count))
            }
            return localTrack.fileName
        }

        var byRelExact: [String: Track] = [:]
        var byRelLower: [String: Track] = [:]
        var byFileLower: [String: Track] = [:]
        var byStem: [String: [Track]] = [:]
        var byTitleArtist: [String: [Track]] = [:]

        for lt in localTracks {
            let rel = relativeInDestination(for: lt)
            if byRelExact[rel] == nil { byRelExact[rel] = lt }
            let relLower = rel.lowercased()
            if byRelLower[relLower] == nil { byRelLower[relLower] = lt }
            let fileLower = lt.fileName.lowercased()
            if byFileLower[fileLower] == nil { byFileLower[fileLower] = lt }
            let stem = normalizedTrackMatchKey((lt.fileName as NSString).deletingPathExtension)
            if !stem.isEmpty { byStem[stem, default: []].append(lt) }
            let taKey = "\(normalizedTrackMatchKey(lt.title))\u{1F}\(normalizedTrackMatchKey(lt.artist))"
            byTitleArtist[taKey, default: []].append(lt)
        }

        var map: [String: String] = [:]
        var claimedLocalIDs: Set<String> = []

        func claim(_ candidate: Track?) -> Track? {
            guard let candidate, !claimedLocalIDs.contains(candidate.id) else { return nil }
            claimedLocalIDs.insert(candidate.id)
            return candidate
        }

        for cloudTrack in cloudTracks {
            var matched: Track? = nil

            if let manifest {
                let keys = [cloudTrack.remoteTrackID, cloudTrack.relativePath].compactMap { $0 }
                for key in keys where !key.isEmpty {
                    if let fileName = manifest.tracks[key] {
                        let cleanName = LibraryRoot.normalizeFolderPath(fileName)
                        matched = claim(byRelExact[cleanName])
                            ?? claim(byRelLower[cleanName.lowercased()])
                            ?? claim(byFileLower[(cleanName as NSString).lastPathComponent.lowercased()])
                        if matched != nil { break }
                    }
                }
            }

            if matched == nil {
                let sanitizedTitleStem = normalizedTrackMatchKey(
                    CloudExporter.sanitizeFileName(cloudTrack.title, fallback: cloudTrack.remoteTrackID ?? "")
                )
                let rawFileStem = normalizedTrackMatchKey((cloudTrack.fileName as NSString).deletingPathExtension)
                for stem in [sanitizedTitleStem, rawFileStem] where !stem.isEmpty {
                    if let hit = byStem[stem]?.first(where: { !claimedLocalIDs.contains($0.id) }) {
                        matched = claim(hit)
                        break
                    }
                }
            }

            if matched == nil {
                let taKey = "\(normalizedTrackMatchKey(cloudTrack.title))\u{1F}\(normalizedTrackMatchKey(cloudTrack.artist))"
                if let hit = byTitleArtist[taKey]?.first(where: { !claimedLocalIDs.contains($0.id) }) {
                    matched = claim(hit)
                }
            }

            if let matched, cloudTrack.id != matched.id {
                map[cloudTrack.id] = matched.id
            }
        }

        return map
    }

    func cloudTracking(rootID: UUID, path: String) -> CloudTrackingInfo? {
        guard let root = self.root(rootID) else { return nil }
        let normPath = LibraryRoot.normalizeFolderPath(path)
        if normPath.isEmpty {
            if root.kind.isCloud {
                guard let src = root.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines), !src.isEmpty else {
                    return nil
                }
                return CloudTrackingInfo(
                    sourceURL: src,
                    remoteID: root.remoteID,
                    cloudKind: root.kind,
                    cookie: root.cookie,
                    lastSynced: root.lastSynced,
                    providerID: root.resolvedProviderID,
                    streamQualityID: root.streamQualityID,
                    downloadQualityID: root.downloadQualityID
                )
            }
            guard root.isCloudTrackedLocal, let src = root.sourceURL else { return nil }
            return CloudTrackingInfo(
                sourceURL: src,
                remoteID: root.remoteID,
                cloudKind: root.linkedCloudKind ?? .cloudExtension,
                cookie: root.cookie,
                lastSynced: root.lastSynced,
                providerID: root.effectiveProviderID,
                streamQualityID: root.streamQualityID,
                downloadQualityID: root.downloadQualityID
            )
        }
        return root.normalizedTrackedSubfolders[normPath]
    }

    func updateCloudTrackingAddress(
        rootID: UUID,
        path: String,
        sourceURL: String,
        cookie: String?,
        preferredProviderID: String? = nil,
        streamQualityID: String? = nil,
        downloadQualityID: String? = nil
    ) throws {
        guard let index = roots.firstIndex(where: { $0.id == rootID }) else {
            throw LibraryError.notAFolder
        }
        let normPath = LibraryRoot.normalizeFolderPath(path)
        let existingTracking = cloudTracking(rootID: rootID, path: normPath)
        let fallbackKind = existingTracking?.cloudKind ?? roots[index].effectiveCloudKind
        let classified = try LiveCloudService.classifySource(
            sourceURL,
            fallbackKind: fallbackKind,
            preferredProviderID: preferredProviderID,
            registry: providerRegistry
        )
        try applyCloudTrackingUpdate(
            rootID: rootID,
            normPath: normPath,
            classified: classified,
            cookie: cookie,
            streamQualityID: streamQualityID,
            downloadQualityID: downloadQualityID
        )
    }

    func updateCloudTrackingAddressAsync(
        rootID: UUID,
        path: String,
        sourceURL: String,
        cookie: String?,
        preferredProviderID: String? = nil,
        streamQualityID: String? = nil,
        downloadQualityID: String? = nil
    ) async throws {
        guard let index = roots.firstIndex(where: { $0.id == rootID }) else {
            throw LibraryError.notAFolder
        }
        let normPath = LibraryRoot.normalizeFolderPath(path)
        let existingTracking = cloudTracking(rootID: rootID, path: normPath)
        let fallbackKind = existingTracking?.cloudKind ?? roots[index].effectiveCloudKind
        let classified = try await LiveCloudService.classifySourceAsync(
            sourceURL,
            fallbackKind: fallbackKind,
            preferredProviderID: preferredProviderID,
            registry: providerRegistry
        )
        try applyCloudTrackingUpdate(
            rootID: rootID,
            normPath: normPath,
            classified: classified,
            cookie: cookie,
            streamQualityID: streamQualityID,
            downloadQualityID: downloadQualityID
        )
    }

    private func applyCloudTrackingUpdate(
        rootID: UUID,
        normPath: String,
        classified: (extracted: String, kind: LibraryRoot.Kind, remoteID: String?, providerID: String?),
        cookie: String?,
        streamQualityID: String?,
        downloadQualityID: String?
    ) throws {
        guard let index = roots.firstIndex(where: { $0.id == rootID }) else {
            throw LibraryError.notAFolder
        }
        if normPath.isEmpty,
           roots[index].kind.isCloud,
           let remoteID = classified.remoteID,
           !remoteID.isEmpty,
           roots.contains(where: {
               $0.id != rootID
                   && $0.kind == classified.kind
                   && $0.resolvedProviderID == classified.providerID
                   && $0.remoteID == remoteID
           }) {
            throw LibraryError.duplicateRoot
        }

        let targetProvider = classified.providerID.flatMap { providerRegistry.provider(forID: $0) }
        let validQualities = Set((targetProvider?.availableQualities ?? []).map(\.id))
        let trimmedStreamQ = streamQualityID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanStreamQ = (trimmedStreamQ?.isEmpty == false && validQualities.contains(trimmedStreamQ!)) ? trimmedStreamQ : nil
        let trimmedDownloadQ = downloadQualityID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDownloadQ = (trimmedDownloadQ?.isEmpty == false && validQualities.contains(trimmedDownloadQ!)) ? trimmedDownloadQ : nil

        let trimmedCookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCookie = (targetProvider?.supportsCookie == false)
            ? nil
            : ((trimmedCookie?.isEmpty == false) ? trimmedCookie : nil)
        let now = Date()

        if normPath.isEmpty {
            roots[index].sourceURL = classified.extracted
            roots[index].remoteID = classified.remoteID
            roots[index].cookie = cleanCookie
            roots[index].streamQualityID = cleanStreamQ
            roots[index].downloadQualityID = cleanDownloadQ
            roots[index].lastSynced = now
            if roots[index].kind.isLocal {
                roots[index].linkedCloudKind = classified.kind
                roots[index].linkedProviderID = classified.providerID
            } else if roots[index].kind.isCloud {
                roots[index].kind = classified.kind
                roots[index].providerID = classified.providerID
                cloudSyncErrors[rootID] = nil
            }
        } else {
            var map = roots[index].normalizedTrackedSubfolders
            map[normPath] = CloudTrackingInfo(
                sourceURL: classified.extracted,
                remoteID: classified.remoteID,
                cloudKind: classified.kind,
                cookie: cleanCookie,
                lastSynced: now,
                providerID: classified.providerID,
                streamQualityID: cleanStreamQ,
                downloadQualityID: cleanDownloadQ
            )
            roots[index].trackedSubfolders = map
        }
        scheduleSaveLibrary()

        if roots[index].kind.isLocal, let rootURL = rootURLs[rootID] {
            let folderURL = normPath.isEmpty ? rootURL : rootURL.appendingPathComponent(normPath, isDirectory: true)
            if Self.isDirectory(folderURL) {
                let existingManifest = CloudExporter.loadManifest(in: folderURL)
                let updatedManifest = CloudFolderManifest(
                    sourceURL: classified.extracted,
                    remoteID: classified.remoteID,
                    cloudKind: classified.kind,
                    lastSyncedEpochMs: Int64(now.timeIntervalSince1970 * 1000),
                    tracks: existingManifest?.tracks ?? [:],
                    providerID: classified.providerID,
                    streamQualityID: cleanStreamQ,
                    downloadQualityID: cleanDownloadQ
                )
                try? CloudExporter.saveManifest(updatedManifest, in: folderURL)
            }
        }
    }

    /// Updates a cloud folder's source URL, provider binding, cookie, and quality preferences while keeping `root.id`,
    /// triggering a clean re-sync when the source binding or cookie changed.
    func rebindCloudRoot(
        _ rootID: UUID,
        sourceURL: String,
        cookie: String?,
        preferredProviderID: String?,
        streamQualityID: String? = nil,
        downloadQualityID: String? = nil
    ) async throws {
        guard let oldRoot = root(rootID), oldRoot.kind.isCloud else {
            throw LibraryError.notAFolder
        }
        try await updateCloudTrackingAddressAsync(
            rootID: rootID,
            path: "",
            sourceURL: sourceURL,
            cookie: cookie,
            preferredProviderID: preferredProviderID,
            streamQualityID: streamQualityID,
            downloadQualityID: downloadQualityID
        )
        guard let newRoot = root(rootID) else { return }
        let bindingChanged = oldRoot.kind != newRoot.kind
            || oldRoot.resolvedProviderID != newRoot.resolvedProviderID
            || oldRoot.sourceURL != newRoot.sourceURL
            || oldRoot.remoteID != newRoot.remoteID
        let cookieChanged = oldRoot.cookie != newRoot.cookie

        if bindingChanged {
            cloudSync.cancelDriveTasks(for: rootID)
            cloudSyncProgress[rootID] = nil
            knownDriveSubfolders[rootID] = nil
        }

        if bindingChanged || cookieChanged {
            await rescan()
        }
    }

    func updateTrackedLocalRoot(
        _ rootID: UUID,
        path: String = "",
        cache: CloudAudioCache = .shared,
        onProgress: (@MainActor @Sendable (Int, Int, String) -> Void)? = nil
    ) async throws -> CloudExporter.CloudUpdateSummary {
        try await performUpdateTrackedLocalRoot(
            rootID,
            path: path,
            cache: cache,
            onDetailedProgress: onProgress.map { callback in
                { @MainActor @Sendable progress in
                    callback(progress.completedTracks, progress.totalTracks, progress.currentTrackTitle)
                }
            }
        )
    }

    func updateTrackedLocalRoot(
        _ rootID: UUID,
        path: String = "",
        cache: CloudAudioCache = .shared,
        onDetailedProgress: @escaping @MainActor @Sendable (CloudExporter.ExportProgress) -> Void
    ) async throws -> CloudExporter.CloudUpdateSummary {
        try await performUpdateTrackedLocalRoot(
            rootID,
            path: path,
            cache: cache,
            onDetailedProgress: onDetailedProgress
        )
    }

    private func performUpdateTrackedLocalRoot(
        _ rootID: UUID,
        path: String,
        cache: CloudAudioCache,
        onDetailedProgress: (@MainActor @Sendable (CloudExporter.ExportProgress) -> Void)?
    ) async throws -> CloudExporter.CloudUpdateSummary {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        guard let index = roots.firstIndex(where: { $0.id == rootID }),
              let rootURL = rootURLs[rootID] else {
            throw LibraryError.notAFolder
        }
        guard let tracking = cloudTracking(rootID: rootID, path: normPath) else {
            throw LibraryError.invalidCloudURL
        }
        let folderURL = normPath.isEmpty ? rootURL : rootURL.appendingPathComponent(normPath, isDirectory: true)
        var lookupRoot = roots[index]
        lookupRoot.sourceURL = tracking.sourceURL
        lookupRoot.remoteID = tracking.remoteID
        lookupRoot.linkedCloudKind = tracking.cloudKind
        lookupRoot.linkedProviderID = tracking.resolvedProviderID
        lookupRoot.cookie = tracking.cookie
        lookupRoot.streamQualityID = tracking.streamQualityID
        lookupRoot.downloadQualityID = tracking.downloadQualityID

        let summary: CloudExporter.CloudUpdateSummary
        if let onDetailedProgress {
            summary = try await CloudExporter.updateLocalFolder(
                root: lookupRoot,
                folderURL: folderURL,
                fetcher: cloudFetcher,
                cache: cache,
                artworkCache: artwork,
                sourceURLOverride: tracking.sourceURL,
                cookieOverride: tracking.cookie,
                kindHintOverride: tracking.cloudKind,
                providerIDOverride: tracking.resolvedProviderID,
                onDetailedProgress: onDetailedProgress
            )
        } else {
            summary = try await CloudExporter.updateLocalFolder(
                root: lookupRoot,
                folderURL: folderURL,
                fetcher: cloudFetcher,
                cache: cache,
                artworkCache: artwork,
                sourceURLOverride: tracking.sourceURL,
                cookieOverride: tracking.cookie,
                kindHintOverride: tracking.cloudKind,
                providerIDOverride: tracking.resolvedProviderID,
                onProgress: nil
            )
        }
        if let updatedIdx = roots.firstIndex(where: { $0.id == rootID }) {
            let now = Date()
            if normPath.isEmpty {
                roots[updatedIdx].lastSynced = now
            } else {
                var map = roots[updatedIdx].normalizedTrackedSubfolders
                if var info = map[normPath] {
                    info.lastSynced = now
                    map[normPath] = info
                    roots[updatedIdx].trackedSubfolders = map
                }
            }
            scheduleSaveLibrary()
        }
        if summary.addedCount > 0 {
            await rescan()
        }
        return summary
    }

    /// Points an existing (usually unavailable) root at a newly picked folder, keeping its tracks' identities.
    func relocateRoot(_ id: UUID, to url: URL) async throws {
        guard let index = roots.firstIndex(where: { $0.id == id && $0.kind == .picked }) else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        guard Self.isDirectory(url), let bookmark = Self.makeBookmark(url) else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw LibraryError.notAFolder
        }
        rootURLs[id]?.stopAccessingSecurityScopedResource()
        roots[index].bookmark = bookmark
        roots[index].name = url.lastPathComponent
        rootURLs[id] = url
        scheduleSaveLibrary()
        await rescan()
    }

    private func isDuplicateCloudRoot(kind: LibraryRoot.Kind, providerID: String?, remoteID: String?) -> Bool {
        guard let remoteID, !remoteID.isEmpty else { return false }
        return roots.contains { existing in
            existing.kind == kind
                && existing.resolvedProviderID == providerID
                && existing.remoteID == remoteID
        }
    }

    private func isProgressiveTreeRoot(_ root: LibraryRoot) -> Bool {
        guard let treeFetcher = cloudFetcher as? any CloudTreeProgressiveFetching,
              let pid = root.resolvedProviderID else {
            return false
        }
        return treeFetcher.supportsProgressiveTree(for: pid)
    }

    func prioritizeCloudFolder(rootID: UUID, path: String) {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        if let cloudProber {
            Task { await cloudProber.prioritizeFolder(rootID: rootID, path: normPath) }
            enqueueCloudProbes(forRoot: rootID, folderPath: normPath)
        }
        guard !normPath.isEmpty else { return }
        if let priority = cloudSync.priorityState(for: rootID) {
            priority.prioritize(normPath)
            return
        }
        guard !cloudSync.hasActiveDriveCrawl(for: rootID),
              let sub = knownDriveSubfolders[rootID]?[normPath],
              !sub.isLoaded,
              let root = self.root(rootID),
              isProgressiveTreeRoot(root),
              let treeFetcher = cloudFetcher as? any CloudTreeProgressiveFetching else {
            return
        }
        let taskKey = Self.folderKey(rootID: rootID, path: normPath)
        guard !cloudSync.hasOnDemandTask(forKey: taskKey) else { return }
        let task = Task { @MainActor [weak self] in
            defer { self?.cloudSync.setOnDemandTask(nil, forKey: taskKey) }
            guard let self else { return }
            do {
                let batch = try await treeFetcher.fetchSingleTreeFolder(
                    providerID: root.resolvedProviderID,
                    folderID: sub.id,
                    resourceKey: sub.resourceKey,
                    pathSegments: sub.pathSegments,
                    depth: sub.depth,
                    rootTitle: root.name,
                    cookie: root.cookie,
                    extraJSON: sub.extraJSON
                )
                guard !Task.isCancelled, let activeRoot = self.root(rootID) else { return }
                self.recordDriveBatchMetadata(root: activeRoot, batch: batch)
                if self.mergeIncrementalCloudBatch(rootID: rootID, items: batch.tracks, now: Date()) {
                    await self.populateMissingCloudArtwork(forRoot: rootID)
                }
            } catch {
                // On-demand prioritization is best-effort; full rescan will report persistent errors.
            }
        }
        cloudSync.setOnDemandTask(task, forKey: taskKey)
    }

    func addCloudRoot(sourceURL: String, cookie: String? = nil, preferredProviderID: String? = nil) async throws {
        let rawInput = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = CloudSourceInput.extractFast(from: rawInput, registry: providerRegistry)
        guard !trimmedURL.isEmpty else { throw LibraryError.invalidCloudURL }
        let trimmedCookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCookie = (trimmedCookie?.isEmpty == false) ? trimmedCookie : nil

        let targetProvider: (any CloudSourceProvider)?
        let fetchSourceURL: String
        if let preferredProviderID, !preferredProviderID.isEmpty {
            guard let explicit = providerRegistry.provider(forID: preferredProviderID) else {
                if preferredProviderID.hasPrefix("ext.") {
                    throw CloudSourceError.extensionUnavailable(name: preferredProviderID)
                }
                throw LibraryError.invalidCloudURL
            }
            targetProvider = explicit
            let matched = await explicit.canHandleAsync(rawText: rawInput, extractedURL: trimmedURL)
            fetchSourceURL = (explicit.rootKind == .cloudExtension ? matched?.normalizedURL : nil) ?? trimmedURL
        } else if let match = await providerRegistry.matchAsync(rawText: rawInput, extractedURL: trimmedURL) {
            targetProvider = providerRegistry.provider(forID: match.providerID)
            fetchSourceURL = match.kind == .cloudExtension ? match.normalizedURL : trimmedURL
        } else {
            targetProvider = nil
            fetchSourceURL = trimmedURL
        }

        let treeFetcher = cloudFetcher as? any CloudTreeProgressiveFetching
        let targetPID = targetProvider?.id ?? preferredProviderID
        let shouldUseProgressiveTree = (treeFetcher != nil && targetPID != nil && treeFetcher!.supportsProgressiveTree(for: targetPID!))

        if shouldUseProgressiveTree, let treeFetcher, let targetPID {
            let discovery = try await treeFetcher.discoverTreeRoot(sourceURL: fetchSourceURL, cookie: cleanCookie, providerID: targetPID)

            let resolvedPID = discovery.providerID ?? targetPID
            guard !isDuplicateCloudRoot(kind: discovery.kind, providerID: resolvedPID, remoteID: discovery.rootID) else {
                throw LibraryError.duplicateRoot
            }

            if let single = discovery.singleFileResult {
                let singlePID = single.providerID ?? resolvedPID
                let now = Date()
                let root = LibraryRoot(
                    id: UUID(),
                    name: single.title,
                    kind: single.kind,
                    bookmark: nil,
                    sourceURL: trimmedURL,
                    remoteID: single.remoteID,
                    cookie: cleanCookie,
                    lastSynced: now,
                    providerID: singlePID
                )
                let (newTracks, _, _) = Self.mergeCloudTracks(
                    root: root,
                    items: single.tracks,
                    existing: [:],
                    now: now,
                    metadataMode: provider(for: root)?.metadataMode
                )
                roots.append(root)
                cloudSyncErrors[root.id] = nil
                publish(tracks + newTracks)
                onFolderAdded?(root.name, tracks(under: root.id, path: "").map(\.id))
                await populateMissingCloudArtwork(forRoot: root.id)
                enqueueCloudProbes(forRoot: root.id)
                return
            }

            guard !(discovery.initialBatch.tracks.isEmpty && discovery.initialBatch.discoveredSubfolders.isEmpty) else {
                if discovery.kind == .cloudGoogleDrive {
                    throw CloudSourceError.apiError(L10n.trNonisolated("No supported audio files were found in this Google Drive folder."))
                }
                throw CloudSourceError.emptyPlaylist
            }

            let now = Date()
            let root = LibraryRoot(
                id: UUID(),
                name: discovery.rootTitle,
                kind: discovery.kind,
                bookmark: nil,
                sourceURL: trimmedURL,
                remoteID: discovery.rootID,
                cookie: cleanCookie,
                lastSynced: now,
                providerID: resolvedPID
            )
            roots.append(root)
            cloudSyncErrors[root.id] = nil
            knownDriveSubfolders[root.id] = [:]
            recordDriveBatchMetadata(root: root, batch: discovery.initialBatch)

            let (initialTracks, _, _) = Self.mergeCloudTracks(
                root: root,
                items: discovery.initialBatch.tracks,
                existing: [:],
                now: now,
                metadataMode: provider(for: root)?.metadataMode
            )
            publish(tracks + initialTracks)
            onFolderAdded?(root.name, tracks(under: root.id, path: "").map(\.id))
            enqueueCloudProbes(forRoot: root.id)

            if !discovery.initialBatch.discoveredSubfolders.isEmpty {
                let priorityState = DriveCrawlPriorityState()
                cloudSync.setPriorityState(priorityState, for: root.id)
                cloudSyncProgress[root.id] = CloudSyncProgress(
                    foldersDone: 1,
                    foldersTotal: 1 + (knownDriveSubfolders[root.id]?.count ?? 0),
                    tracksLoaded: initialTracks.count
                )
                let rootID = root.id
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.runDriveCrawl(
                        rootID: rootID,
                        providerID: resolvedPID,
                        discovery: discovery,
                        cookie: cleanCookie,
                        treeFetcher: treeFetcher,
                        priorityState: priorityState,
                        pruneDeletedOnSuccess: false,
                        notifyFolderQueueOnComplete: true
                    )
                }
                cloudSync.setDriveCrawlTask(task, for: rootID)
            }
            return
        }

        let fetched: CloudPlaylistResult
        if let providerAware = cloudFetcher as? any CloudProviderPlaylistFetching {
            fetched = try await providerAware.fetchPlaylist(
                sourceURL: fetchSourceURL,
                cookie: cleanCookie,
                kindHint: targetProvider?.rootKind,
                providerIDHint: targetPID
            )
        } else {
            fetched = try await cloudFetcher.fetchPlaylist(
                sourceURL: trimmedURL,
                cookie: cleanCookie,
                kindHint: targetProvider?.rootKind
            )
        }

        let resolvedPID = fetched.providerID ?? targetPID ?? fetched.kind.builtInProviderID
        guard !isDuplicateCloudRoot(kind: fetched.kind, providerID: resolvedPID, remoteID: fetched.remoteID) else {
            throw LibraryError.duplicateRoot
        }

        let now = Date()
        let root = LibraryRoot(
            id: UUID(),
            name: fetched.title,
            kind: fetched.kind,
            bookmark: nil,
            sourceURL: trimmedURL,
            remoteID: fetched.remoteID,
            cookie: cleanCookie,
            lastSynced: now,
            providerID: resolvedPID
        )
        let (newTracks, _, _) = Self.mergeCloudTracks(
            root: root,
            items: fetched.tracks,
            existing: [:],
            now: now,
            metadataMode: provider(for: root)?.metadataMode
        )
        roots.append(root)
        cloudSyncErrors[root.id] = nil
        publish(tracks + newTracks)
        onFolderAdded?(root.name, tracks(under: root.id, path: "").map(\.id))
        await populateMissingCloudArtwork(forRoot: root.id)
        enqueueCloudProbes(forRoot: root.id)
    }

    func removeRoot(_ id: UUID) {
        guard let index = roots.firstIndex(where: { $0.id == id }) else { return }
        cloudSync.cancelDriveTasks(for: id)
        cloudSyncProgress[id] = nil
        knownDriveSubfolders[id] = nil

        if roots[index].kind == .appFolder {
            guard appFolderRemovable else { return }
            appFolderRemoved = true
        } else if roots[index].kind == .picked {
            rootURLs[id]?.stopAccessingSecurityScopedResource()
        }
        rootURLs[id] = nil
        cloudSyncErrors[id] = nil
        roots.remove(at: index)
        let removed = Set((self.index.tracksByRoot[id] ?? []).map(\.id))
        let remaining = tracks.filter { $0.rootID != id }
        commitTracks(remaining, save: true)
        forget(removed)
    }

    /// Excludes a subfolder from the library without deleting files on disk.
    func removeSubfolder(rootID: UUID, path: String) {
        let norm = LibraryRoot.normalizeFolderPath(path)
        guard !norm.isEmpty, let index = roots.firstIndex(where: { $0.id == rootID }) else { return }

        let current = roots[index].normalizedExcludedPaths.map(LibraryRoot.normalizeFolderPath).filter { !$0.isEmpty }
        let alreadyCovered = current.contains { ex in norm == ex || norm.hasPrefix(ex + "/") }
        if !alreadyCovered {
            var next = current.filter { ex in !(ex.hasPrefix(norm + "/")) }
            next.append(norm)
            next.sort()
            roots[index].excludedPaths = next
        }

        let removed = Set(tracks(under: rootID, path: norm).map(\.id))
        if !removed.isEmpty {
            let remaining = tracks.filter { !removed.contains($0.id) }
            commitTracks(remaining, save: false)
            forget(removed)
        }
        scheduleSaveLibrary()
        if !removed.isEmpty {
            let keys = Set(tracks.compactMap(\.artworkKey))
            let artwork = self.artwork
            Task.detached(priority: .utility) { artwork.prune(keeping: keys) }
        }
    }

    func displayLocation(for track: Track) -> String {
        if track.isEphemeral {
            return L10n.tr("Cloud Search")
        }
        if let fileURL = url(for: track) {
            return fileURL.path
        }
        if let root = self.root(track.rootID) {
            let rootName = L10n.displayRootName(root)
            if track.relativePath.isEmpty {
                return rootName
            }
            return track.isCloud ? "\(rootName) / \(track.relativePath)" : "\(rootName)/\(track.relativePath)"
        }
        return track.relativePath
    }

    func displayLocation(forRoot rootID: UUID, path: String) -> String {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        if let rootURL = rootURLs[rootID] {
            let targetURL = normPath.isEmpty ? rootURL : rootURL.appendingPathComponent(normPath, isDirectory: true)
            return targetURL.path
        }
        if let root = self.root(rootID) {
            let rootName = L10n.displayRootName(root)
            if normPath.isEmpty {
                return rootName
            }
            return root.kind.isCloud ? "\(rootName) / \(normPath)" : "\(rootName)/\(normPath)"
        }
        return normPath
    }

    /// Removes a single song from the library by excluding its relative path so rescans will not re-add it.
    func removeTrackFromLibrary(_ trackID: String) {
        guard let track = index.byID[trackID] else { return }
        let normRel = LibraryRoot.normalizeFolderPath(track.relativePath)
        if !normRel.isEmpty, let rootIndex = roots.firstIndex(where: { $0.id == track.rootID }) {
            let current = roots[rootIndex].normalizedExcludedPaths.map(LibraryRoot.normalizeFolderPath).filter { !$0.isEmpty }
            let alreadyCovered = current.contains { ex in normRel == ex || normRel.hasPrefix(ex + "/") }
            if !alreadyCovered {
                var next = current
                next.append(normRel)
                next.sort()
                roots[rootIndex].excludedPaths = next
            }
        }
        let remaining = tracks.filter { $0.id != trackID }
        commitTracks(remaining, save: true)
        forget([trackID])
        let keys = Set(tracks.compactMap(\.artworkKey))
        let artwork = self.artwork
        Task.detached(priority: .utility) { artwork.prune(keeping: keys) }
    }

    private static func trashOrRemoveItem(at url: URL) throws {
        let fm = FileManager.default
        #if targetEnvironment(macCatalyst)
        try fm.trashItem(at: url, resultingItemURL: nil)
        #else
        do {
            try fm.trashItem(at: url, resultingItemURL: nil)
        } catch {
            try fm.removeItem(at: url)
        }
        #endif
    }

    /// Deletes a local non-ephemeral track's file from disk (Trash with iOS fallback) and removes it from the library.
    func deleteTrackFile(_ trackID: String) throws {
        guard let track = index.byID[trackID], !track.isCloud, !track.isEphemeral else {
            throw LibraryError.cannotDeleteCloudItem
        }
        guard let fileURL = url(for: track), FileManager.default.fileExists(atPath: fileURL.path) else {
            throw LibraryError.fileNotFoundOnDisk
        }
        onBeforeDeletingTracks?([trackID])
        try Self.trashOrRemoveItem(at: fileURL)

        let remaining = tracks.filter { $0.id != trackID }
        commitTracks(remaining, save: true)
        forget([trackID])
        let keys = Set(tracks.compactMap(\.artworkKey))
        let artwork = self.artwork
        Task.detached(priority: .utility) { artwork.prune(keeping: keys) }
    }

    /// Deletes a local folder (picked root or subfolder) from disk (Trash with iOS fallback) and removes affected library state.
    func deleteFolderFiles(rootID: UUID, path: String) throws {
        let normPath = LibraryRoot.normalizeFolderPath(path)
        guard let rootIndex = roots.firstIndex(where: { $0.id == rootID }) else {
            throw LibraryError.notAFolder
        }
        let targetRoot = roots[rootIndex]
        guard targetRoot.kind.isLocal else {
            throw LibraryError.cannotDeleteCloudItem
        }
        if targetRoot.kind == .appFolder && normPath.isEmpty {
            throw LibraryError.cannotDeleteAppFolderRoot
        }
        guard let rootURL = rootURLs[rootID] else {
            throw LibraryError.fileNotFoundOnDisk
        }
        let targetURL = normPath.isEmpty ? rootURL : rootURL.appendingPathComponent(normPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            throw LibraryError.fileNotFoundOnDisk
        }

        let removedIDs: Set<String>
        if normPath.isEmpty {
            removedIDs = Set((index.tracksByRoot[rootID] ?? []).map(\.id))
        } else {
            removedIDs = Set(tracks(under: rootID, path: normPath).map(\.id))
        }

        onBeforeDeletingTracks?(removedIDs)
        try Self.trashOrRemoveItem(at: targetURL)

        let remainingTracks: [Track]
        if normPath.isEmpty {
            cloudSync.cancelDriveTasks(for: rootID)
            cloudSyncProgress[rootID] = nil
            knownDriveSubfolders[rootID] = nil
            let keyPrefix = "\(rootID.uuidString)::"
            if targetRoot.kind == .picked {
                rootURLs[rootID]?.stopAccessingSecurityScopedResource()
            }
            rootURLs[rootID] = nil
            cloudSyncErrors[rootID] = nil
            roots.remove(at: rootIndex)
            remainingTracks = tracks.filter { $0.rootID != rootID }
            for key in folderOrders.keys where key.hasPrefix(keyPrefix) {
                folderOrders.removeValue(forKey: key)
            }
        } else {
            remainingTracks = removedIDs.isEmpty ? tracks : tracks.filter { !removedIDs.contains($0.id) }
            if rootID == LibraryRoot.appFolderID && !normPath.contains("/") {
                knownAppFolders.remove(normPath)
            }
            if var tracked = roots[rootIndex].trackedSubfolders, !tracked.isEmpty {
                for key in tracked.keys where LibraryRoot.folder(normPath, contains: key) {
                    tracked.removeValue(forKey: key)
                }
                roots[rootIndex].trackedSubfolders = tracked.isEmpty ? nil : tracked
            }
            if var excluded = roots[rootIndex].excludedPaths, !excluded.isEmpty {
                excluded.removeAll { LibraryRoot.folder(normPath, contains: $0) }
                roots[rootIndex].excludedPaths = excluded.isEmpty ? nil : excluded
            }
            let prefixKey = Self.folderKey(rootID: rootID, path: normPath)
            for key in folderOrders.keys where key == prefixKey || key.hasPrefix(prefixKey + "/") {
                folderOrders.removeValue(forKey: key)
            }
        }

        commitTracks(remainingTracks, save: true)
        forget(removedIDs)
        let keys = Set(tracks.compactMap(\.artworkKey))
        let artwork = self.artwork
        Task.detached(priority: .utility) { artwork.prune(keeping: keys) }
    }

    /// Clears excluded subfolders on a root and rescans so their songs return.
    func restoreExcludedFolders(_ rootID: UUID) async {
        guard let index = roots.firstIndex(where: { $0.id == rootID }),
              !roots[index].normalizedExcludedPaths.isEmpty else { return }
        roots[index].excludedPaths = nil
        scheduleSaveLibrary()
        await rescan()
    }

    /// Puts the built-in root back after the user removed it.
    func restoreAppFolder() async {
        guard appFolderRemoved else { return }
        appFolderRemoved = false
        roots.insert(Self.appFolderRoot, at: 0)
        rootURLs[LibraryRoot.appFolderID] = documentsURL
        scheduleSaveLibrary()
        onFolderAdded?(Self.appFolderName, [])
        await rescan()
        onFolderAdded?(Self.appFolderName, tracks(under: LibraryRoot.appFolderID, path: "").map(\.id))
    }

    // MARK: Scanning

    /// Brings the index up to date with the folders. If a scan is already running, this asks it
    /// to run once more (so a folder added meanwhile is not missed) and waits for it.
    func rescan() async {
        await rescan(skippingCloudRootID: nil)
    }

    func rescan(skippingCloudRootID: UUID?) async {
        await cloudSync.runRescan(
            skippingCloudRootID: skippingCloudRootID,
            onScanningChanged: { [weak self] scanning in
                self?.isScanning = scanning
            },
            scanOnce: { [weak self] skipIDs in
                await self?.scanOnce(skippingCloudRootIDs: skipIDs)
            }
        )
    }

    private func sortedByTitle(_ list: [Track]) -> [Track] {
        list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func scanOnce(skippingCloudRootIDs: Set<UUID> = []) async {
        scanProgress = (0, 0)
        if skippingCloudRootIDs.isEmpty, let cloudProber {
            await cloudProber.clearSessionFailures()
        }

        // Roots that were unreachable (unplugged drive, moved folder) may be back.
        for index in roots.indices where roots[index].kind == .picked {
            if let url = rootURLs[roots[index].id] {
                if !Self.isDirectory(url) {
                    url.stopAccessingSecurityScopedResource()
                    rootURLs[roots[index].id] = nil
                }
            } else {
                resolve(rootAt: index)
            }
        }

        var kept = tracks.filter { track in
            rootURLs[track.rootID] == nil && self.root(track.rootID)?.kind.isCloud != true
        }
        let snapshottedRootIDs = Set(roots.map(\.id))
        var pending: [LocalLibraryScanner.PendingItem] = []
        var removed = Set<String>()
        var cloudChanged = false
        var manifestChanged = false
        var progressiveDriveRoots: [LibraryRoot] = []
        let treeFetcher = cloudFetcher as? any CloudTreeProgressiveFetching
        let providerAwareFetcher = cloudFetcher as? any CloudProviderPlaylistFetching
        let reread = rereadAll
        let syncNow = Date()

        for root in roots {
            let existingTracks = index.tracksByRoot[root.id] ?? []
            if skippingCloudRootIDs.contains(root.id) {
                kept.append(contentsOf: existingTracks)
                continue
            }
            if root.kind == .cloudExtension,
               cloudExtensionAvailability(for: root) != .available {
                // Non-destructive: keep tracks, playlists, stats, and cached audio intact while disabled or missing.
                cloudSyncErrors[root.id] = nil
                kept.append(contentsOf: existingTracks)
                continue
            }
            if isProgressiveTreeRoot(root) {
                progressiveDriveRoots.append(root)
                kept.append(contentsOf: existingTracks)
                continue
            }
            if root.kind.isCloud {
                do {
                    let source = root.sourceURL ?? root.remoteID ?? ""
                    let fetched: CloudPlaylistResult
                    if let providerAwareFetcher {
                        fetched = try await providerAwareFetcher.fetchPlaylist(
                            sourceURL: source,
                            cookie: root.cookie,
                            kindHint: root.kind,
                            providerIDHint: root.resolvedProviderID
                        )
                    } else {
                        fetched = try await cloudFetcher.fetchPlaylist(sourceURL: source, cookie: root.cookie, kindHint: root.kind)
                    }
                    // A root removed while fetching must not resurrect.
                    guard let rootIndex = roots.firstIndex(where: { $0.id == root.id }) else { continue }
                    cloudSyncErrors[root.id] = nil
                    roots[rootIndex].lastSynced = syncNow
                    if roots[rootIndex].name.isEmpty, !fetched.title.isEmpty {
                        roots[rootIndex].name = fetched.title
                    }
                    let existing = Dictionary(existingTracks.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
                    let (merged, didChange, migratedIDs) = Self.mergeCloudTracks(
                        root: roots[rootIndex],
                        items: fetched.tracks,
                        existing: existing,
                        now: syncNow,
                        metadataMode: provider(for: roots[rootIndex])?.metadataMode
                    )
                    remapTrackIDs(migratedIDs)
                    let seen = Set(merged.map(\.relativePath))
                    let dropped = existing.filter { !seen.contains($0.key) && migratedIDs[$0.value.id] == nil }.map(\.value.id)
                    removed.formUnion(dropped)
                    if didChange || !dropped.isEmpty || !migratedIDs.isEmpty { cloudChanged = true }
                    kept.append(contentsOf: merged)
                } catch {
                    cloudSyncErrors[root.id] = error.localizedDescription
                    kept.append(contentsOf: existingTracks)
                }
                continue
            }

            guard let rootURL = rootURLs[root.id] else { continue }
            let scannedRoot = await LocalLibraryScanner.scanRoot(rootURL)
            // A folder that cannot be listed, or a cloud/external folder that suddenly lists nothing,
            // is treated as temporarily unreadable: keep what we know rather than purge playlists.
            guard let scannedRoot, !(scannedRoot.files.isEmpty && !existingTracks.isEmpty && root.kind == .picked) else {
                kept.append(contentsOf: existingTracks)
                continue
            }
            if let rootIndex = roots.firstIndex(where: { $0.id == root.id }),
               reconcileLocalManifests(rootAt: rootIndex, rootURL: rootURL, manifests: scannedRoot.manifests) {
                manifestChanged = true
            }
            let activeRoot = roots.first { $0.id == root.id } ?? root
            let existing = Dictionary(existingTracks.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<String>()
            for file in scannedRoot.files {
                if activeRoot.isExcluded(file.relativePath) { continue }
                if file.isPlaceholder {
                    // Not downloaded from iCloud: keep a song we already know, ignore one we cannot read yet.
                    if let old = existing[file.relativePath], seen.insert(file.relativePath).inserted { kept.append(old) }
                    continue
                }
                guard seen.insert(file.relativePath).inserted else { continue }
                if !reread, let old = existing[file.relativePath], old.fileSize == file.fileSize,
                   abs(old.modified.timeIntervalSince(file.modified)) < 0.001 {
                    kept.append(old)
                } else {
                    pending.append(LocalLibraryScanner.PendingItem(root: activeRoot, rootURL: rootURL, file: file, old: existing[file.relativePath]))
                }
            }
            removed.formUnion(existing.filter { !seen.contains($0.key) }.map(\.value.id))
        }

        scanProgress = (0, pending.count)
        let now = Date()
        let baseKept = kept
        let readOutputs = await LocalLibraryScanner.readPending(
            pending,
            reader: reader,
            artwork: artwork,
            batchSize: scanBatchSize,
            onProgress: { [weak self] done, total in
                self?.scanProgress = (done, total)
            },
            onBatch: { [weak self] completedSoFar, completedIndices in
                guard let self else { return }
                let readTracks = completedSoFar.map { output in
                    self.makeTrack(
                        root: output.root,
                        file: output.file,
                        metadata: output.metadata,
                        artworkKey: output.artworkKey,
                        dateAdded: output.oldDateAdded ?? now
                    )
                }
                let notReached = pending.enumerated().compactMap { idx, item in
                    completedIndices.contains(idx) ? nil : item.old
                }
                let concurrentlyAdded = self.tracks.filter { !snapshottedRootIDs.contains($0.rootID) }
                self.publish(baseKept + readTracks + notReached + concurrentlyAdded, saveToDisk: false)
            }
        )

        for output in readOutputs {
            kept.append(makeTrack(
                root: output.root,
                file: output.file,
                metadata: output.metadata,
                artworkKey: output.artworkKey,
                dateAdded: output.oldDateAdded ?? now
            ))
        }

        // Preserve tracks from any root added concurrently during this scan.
        let concurrentlyAdded = tracks.filter { !snapshottedRootIDs.contains($0.rootID) }
        if !concurrentlyAdded.isEmpty {
            kept.append(contentsOf: concurrentlyAdded)
        }

        // A root or subfolder removed while we were reading must not come back as orphans.
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let final = kept.filter { track in
            guard let activeRoot = rootsByID[track.rootID] else { return false }
            return !activeRoot.isExcluded(track.relativePath)
        }
        removed.subtract(Set(final.map(\.id)))
        if reread { rereadAll = false }
        if !pending.isEmpty || !removed.isEmpty || final.count != tracks.count || cloudChanged {
            publish(final, saveToDisk: true)
            forget(removed)
            let keys = Set(tracks.compactMap(\.artworkKey))
            let artwork = self.artwork
            await Task.detached(priority: .utility) { artwork.prune(keeping: keys) }.value
        } else if reread || manifestChanged {
            scheduleSaveLibrary()
        }

        if let appRoot = rootsByID[LibraryRoot.appFolderID], rootURLs[LibraryRoot.appFolderID] != nil {
            let onDiskFolders = Self.existingSubfolderNames(in: documentsURL)
            let newlyDiscovered = onDiskFolders.subtracting(knownAppFolders)
                .filter { !appRoot.isExcluded($0) }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            if !newlyDiscovered.isEmpty {
                knownAppFolders.formUnion(newlyDiscovered)
                scheduleSaveLibrary()
                for folderName in newlyDiscovered {
                    let ids = tracks(under: LibraryRoot.appFolderID, path: folderName).map(\.id)
                    onFolderAdded?(folderName, ids)
                }
            }
        }

        if let treeFetcher {
            for driveRoot in progressiveDriveRoots {
                guard roots.contains(where: { $0.id == driveRoot.id }) else { continue }
                await rescanProgressiveDriveRoot(
                    driveRoot,
                    treeFetcher: treeFetcher,
                    syncNow: syncNow
                )
            }
        }

        await populateMissingCloudArtwork(forRoot: nil)
        enqueueCloudProbes()
    }

    private func reconcileLocalManifests(
        rootAt rootIndex: Int,
        rootURL: URL,
        manifests: [String: CloudFolderManifest]
    ) -> Bool {
        var changed = false

        if let rootManifest = manifests[""] {
            let manifestDate = Date(timeIntervalSince1970: Double(rootManifest.lastSyncedEpochMs) / 1000.0)
            let shouldAdoptRoot: Bool
            if !roots[rootIndex].isCloudTrackedLocal {
                shouldAdoptRoot = true
            } else if let currentLast = roots[rootIndex].lastSynced {
                shouldAdoptRoot = manifestDate > currentLast.addingTimeInterval(0.001)
            } else {
                shouldAdoptRoot = true
            }
            if shouldAdoptRoot {
                if roots[rootIndex].sourceURL != rootManifest.sourceURL
                    || roots[rootIndex].remoteID != rootManifest.remoteID
                    || roots[rootIndex].linkedCloudKind != rootManifest.cloudKind
                    || roots[rootIndex].linkedProviderID != rootManifest.resolvedProviderID
                    || roots[rootIndex].streamQualityID != rootManifest.streamQualityID
                    || roots[rootIndex].downloadQualityID != rootManifest.downloadQualityID
                    || roots[rootIndex].lastSynced != manifestDate {
                    roots[rootIndex].sourceURL = rootManifest.sourceURL
                    roots[rootIndex].remoteID = rootManifest.remoteID
                    roots[rootIndex].linkedCloudKind = rootManifest.cloudKind
                    roots[rootIndex].linkedProviderID = rootManifest.resolvedProviderID
                    roots[rootIndex].streamQualityID = rootManifest.streamQualityID
                    roots[rootIndex].downloadQualityID = rootManifest.downloadQualityID
                    roots[rootIndex].lastSynced = manifestDate
                    changed = true
                }
            }
        }

        let currentSubfolders = roots[rootIndex].normalizedTrackedSubfolders
        var updatedSubfolders: [String: CloudTrackingInfo] = [:]

        for (path, existingInfo) in currentSubfolders {
            guard !roots[rootIndex].isExcluded(path) else { continue }
            let subfolderURL = rootURL.appendingPathComponent(path, isDirectory: true)
            guard Self.isDirectory(subfolderURL) else {
                // Prune tracking entries whose folder no longer exists on disk.
                continue
            }
            if let manifest = manifests[path] {
                let manifestDate = Date(timeIntervalSince1970: Double(manifest.lastSyncedEpochMs) / 1000.0)
                if existingInfo.lastSynced == nil || manifestDate > existingInfo.lastSynced!.addingTimeInterval(0.001) {
                    updatedSubfolders[path] = CloudTrackingInfo(
                        sourceURL: manifest.sourceURL,
                        remoteID: manifest.remoteID,
                        cloudKind: manifest.cloudKind,
                        cookie: existingInfo.cookie,
                        lastSynced: manifestDate,
                        providerID: manifest.resolvedProviderID,
                        streamQualityID: manifest.streamQualityID ?? existingInfo.streamQualityID,
                        downloadQualityID: manifest.downloadQualityID ?? existingInfo.downloadQualityID
                    )
                } else {
                    updatedSubfolders[path] = existingInfo
                }
            } else {
                updatedSubfolders[path] = existingInfo
            }
        }

        for (path, manifest) in manifests where !path.isEmpty {
            guard !roots[rootIndex].isExcluded(path),
                  updatedSubfolders[path] == nil else { continue }
            let subfolderURL = rootURL.appendingPathComponent(path, isDirectory: true)
            guard Self.isDirectory(subfolderURL) else { continue }
            updatedSubfolders[path] = CloudTrackingInfo(
                sourceURL: manifest.sourceURL,
                remoteID: manifest.remoteID,
                cloudKind: manifest.cloudKind,
                cookie: nil,
                lastSynced: Date(timeIntervalSince1970: Double(manifest.lastSyncedEpochMs) / 1000.0),
                providerID: manifest.resolvedProviderID,
                streamQualityID: manifest.streamQualityID,
                downloadQualityID: manifest.downloadQualityID
            )
        }

        if updatedSubfolders != currentSubfolders {
            roots[rootIndex].trackedSubfolders = updatedSubfolders.isEmpty ? nil : updatedSubfolders
            changed = true
        }
        return changed
    }

    private func rescanProgressiveDriveRoot(
        _ rootSnapshot: LibraryRoot,
        treeFetcher: any CloudTreeProgressiveFetching,
        syncNow: Date
    ) async {
        cloudSync.cancelDriveTasks(for: rootSnapshot.id)
        cloudSyncProgress[rootSnapshot.id] = nil

        let source = rootSnapshot.sourceURL ?? rootSnapshot.remoteID ?? ""
        do {
            guard let pid = rootSnapshot.resolvedProviderID,
                  treeFetcher.supportsProgressiveTree(for: pid) else {
                return
            }
            let discovery = try await treeFetcher.discoverTreeRoot(sourceURL: source, cookie: rootSnapshot.cookie, providerID: pid)
            guard let rootIndex = roots.firstIndex(where: { $0.id == rootSnapshot.id }) else { return }
            cloudSyncErrors[rootSnapshot.id] = nil
            if roots[rootIndex].name.isEmpty, !discovery.rootTitle.isEmpty {
                roots[rootIndex].name = discovery.rootTitle
            }

            if let single = discovery.singleFileResult {
                roots[rootIndex].lastSynced = syncNow
                knownDriveSubfolders[rootSnapshot.id] = nil
                let existingTracks = index.tracksByRoot[rootSnapshot.id] ?? []
                let existing = Dictionary(existingTracks.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
                let (merged, didChange, migratedIDs) = Self.mergeCloudTracks(
                    root: roots[rootIndex],
                    items: single.tracks,
                    existing: existing,
                    now: syncNow,
                    metadataMode: provider(for: roots[rootIndex])?.metadataMode
                )
                remapTrackIDs(migratedIDs)
                let seen = Set(merged.map(\.relativePath))
                let dropped = Set(existing.filter { !seen.contains($0.key) && migratedIDs[$0.value.id] == nil }.map(\.value.id))
                if didChange || !dropped.isEmpty || !migratedIDs.isEmpty {
                    let otherTracks = tracks.filter { $0.rootID != rootSnapshot.id }
                    publish(otherTracks + merged)
                    forget(dropped)
                } else {
                    scheduleSaveLibrary()
                }
                return
            }

            knownDriveSubfolders[rootSnapshot.id] = [:]
            recordDriveBatchMetadata(root: roots[rootIndex], batch: discovery.initialBatch)
            _ = mergeIncrementalCloudBatch(rootID: rootSnapshot.id, items: discovery.initialBatch.tracks, now: syncNow)

            if discovery.initialBatch.discoveredSubfolders.isEmpty {
                if !discovery.initialBatch.hadError,
                   let idx = roots.firstIndex(where: { $0.id == rootSnapshot.id }) {
                    roots[idx].lastSynced = Date()
                    let keeping = Set(discovery.initialBatch.tracks.map(\.relativePath))
                    pruneTracks(forRoot: rootSnapshot.id, keepingPaths: keeping)
                }
                return
            }

            let priorityState = DriveCrawlPriorityState()
            cloudSync.setPriorityState(priorityState, for: rootSnapshot.id)
            cloudSyncProgress[rootSnapshot.id] = CloudSyncProgress(
                foldersDone: 1,
                foldersTotal: 1 + (knownDriveSubfolders[rootSnapshot.id]?.count ?? 0),
                tracksLoaded: trackCount(forRoot: rootSnapshot.id)
            )
            let rootID = rootSnapshot.id
            let providerID = discovery.providerID ?? rootSnapshot.resolvedProviderID
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runDriveCrawl(
                    rootID: rootID,
                    providerID: providerID,
                    discovery: discovery,
                    cookie: rootSnapshot.cookie,
                    treeFetcher: treeFetcher,
                    priorityState: priorityState,
                    pruneDeletedOnSuccess: true,
                    notifyFolderQueueOnComplete: false
                )
            }
            cloudSync.setDriveCrawlTask(task, for: rootID)
            await task.value
        } catch is CancellationError {
            cloudSyncProgress[rootSnapshot.id] = nil
        } catch {
            cloudSyncErrors[rootSnapshot.id] = error.localizedDescription
            cloudSyncProgress[rootSnapshot.id] = nil
        }
    }

    private func runDriveCrawl(
        rootID: UUID,
        providerID: String?,
        discovery: DriveFolderDiscovery,
        cookie: String?,
        treeFetcher: any CloudTreeProgressiveFetching,
        priorityState: DriveCrawlPriorityState,
        pruneDeletedOnSuccess: Bool,
        notifyFolderQueueOnComplete: Bool
    ) async {
        defer {
            cloudSync.clearPendingDriveBatch(for: rootID)
            cloudSync.setDriveCrawlTask(nil, for: rootID)
            cloudSync.setPriorityState(nil, for: rootID)
            cloudSyncProgress[rootID] = nil
        }

        @MainActor
        final class DriveCrawlTracker {
            var crawledPaths: Set<String>
            var foldersDone = 1

            init(initialPaths: [String]) {
                self.crawledPaths = Set(initialPaths)
            }
        }

        let initialCount = trackCount(forRoot: rootID)
        let tracker = DriveCrawlTracker(initialPaths: discovery.initialBatch.tracks.map(\.relativePath))

        do {
            let batchHandler: @Sendable (DriveFolderBatch) async -> Void = { @Sendable [weak self] batch in
                await MainActor.run {
                    guard let store = self, !Task.isCancelled, let activeRoot = store.root(rootID) else { return }
                    tracker.foldersDone += 1
                    store.recordDriveBatchMetadata(root: activeRoot, batch: batch)
                    for item in batch.tracks {
                        tracker.crawledPaths.insert(item.relativePath)
                    }
                    store.cloudSync.enqueueDriveBatch(
                        rootID: rootID,
                        folderPath: batch.folderPath,
                        items: batch.tracks,
                        priorityState: priorityState
                    ) { [weak store] coalescedItems in
                        guard let store else { return }
                        _ = store.mergeIncrementalCloudBatch(rootID: rootID, items: coalescedItems, now: Date())
                    }
                    let totalFolders = max(tracker.foldersDone, 1 + (store.knownDriveSubfolders[rootID]?.count ?? 0))
                    let loadedCount = max(store.trackCount(forRoot: rootID), tracker.crawledPaths.count)
                    store.cloudSyncProgress[rootID] = CloudSyncProgress(
                        foldersDone: tracker.foldersDone,
                        foldersTotal: totalFolders,
                        tracksLoaded: loadedCount
                    )
                }
            }

            let summary = try await treeFetcher.crawlTree(
                discovery: discovery,
                providerID: providerID,
                cookie: cookie,
                priorityState: priorityState,
                onBatch: batchHandler
            )

            // Flush any buffered subfolder tracks before completing or pruning.
            cloudSync.flushDriveBatch(for: rootID) { [weak self] coalescedItems in
                _ = self?.mergeIncrementalCloudBatch(rootID: rootID, items: coalescedItems, now: Date())
            }

            guard !Task.isCancelled, let rootIndex = roots.firstIndex(where: { $0.id == rootID }) else { return }
            let fullCrawlSucceeded = !summary.hadErrors && !summary.wasTruncated && !Task.isCancelled
            if fullCrawlSucceeded {
                roots[rootIndex].lastSynced = Date()
                if pruneDeletedOnSuccess {
                    pruneTracks(forRoot: rootID, keepingPaths: tracker.crawledPaths)
                } else {
                    scheduleSaveLibrary()
                }
            } else {
                scheduleSaveLibrary()
            }

            let finalCount = trackCount(forRoot: rootID)
            if notifyFolderQueueOnComplete, finalCount > initialCount {
                onFolderAdded?(roots[rootIndex].name, tracks(under: rootID, path: "").map(\.id))
            }
            await populateMissingCloudArtwork(forRoot: rootID)
        } catch {
            // Failed mid-crawl (not cancelled): flush any already-fetched subfolder tracks before defer clears the buffer.
            if !Task.isCancelled {
                cloudSync.flushDriveBatch(for: rootID) { [weak self] coalescedItems in
                    _ = self?.mergeIncrementalCloudBatch(rootID: rootID, items: coalescedItems, now: Date())
                }
            }
        }
    }

    private func recordDriveBatchMetadata(root: LibraryRoot, batch: DriveFolderBatch) {
        var map = knownDriveSubfolders[root.id] ?? [:]
        let normFolderPath = LibraryRoot.normalizeFolderPath(batch.folderPath)
        if !normFolderPath.isEmpty, var current = map[normFolderPath] {
            current.isLoaded = true
            map[normFolderPath] = current
        }
        var knownIDs = Set(map.values.map(\.id))
        if let rootRemoteID = root.remoteID, !rootRemoteID.isEmpty {
            knownIDs.insert(rootRemoteID)
        }
        for sub in batch.discoveredSubfolders {
            let normSub = LibraryRoot.normalizeFolderPath(sub.relativePath)
            guard !normSub.isEmpty, !root.isExcluded(normSub) else { continue }
            guard knownIDs.insert(sub.id).inserted else { continue }
            if map[normSub] == nil {
                map[normSub] = KnownDriveSubfolder(
                    id: sub.id,
                    resourceKey: sub.resourceKey,
                    pathSegments: sub.pathSegments,
                    depth: sub.depth,
                    isLoaded: false,
                    extraJSON: sub.extraJSON
                )
            }
        }
        knownDriveSubfolders[root.id] = map
    }

    @discardableResult
    private func mergeIncrementalCloudBatch(rootID: UUID, items: [CloudTrackInfo], now: Date) -> Bool {
        guard !items.isEmpty, let activeRoot = self.root(rootID) else { return false }
        let existingRootTracks = index.tracksByRoot[rootID] ?? []
        let existingByPath = Dictionary(existingRootTracks.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        let (mergedBatch, changed, migratedIDs, consumedOldIDs) = Self.mergeCloudTracksDetailed(
            root: activeRoot,
            items: items,
            existing: existingByPath,
            now: now,
            metadataMode: provider(for: activeRoot)?.metadataMode
        )
        guard changed || !migratedIDs.isEmpty else { return false }
        remapTrackIDs(migratedIDs)
        let otherTracks = tracks.filter { $0.rootID != rootID }
        let remainingRootTracks = existingRootTracks.filter { !consumedOldIDs.contains($0.id) }
        publish(otherTracks + remainingRootTracks + mergedBatch)
        enqueueCloudProbes(forRoot: rootID)
        return true
    }

    private func pruneTracks(forRoot rootID: UUID, keepingPaths: Set<String>) {
        let rootTracks = index.tracksByRoot[rootID] ?? []
        let droppedIDs = Set(rootTracks.filter { !keepingPaths.contains($0.relativePath) }.map(\.id))
        guard !droppedIDs.isEmpty else {
            scheduleSaveLibrary()
            return
        }
        let remaining = tracks.filter { !droppedIDs.contains($0.id) }
        publish(remaining)
        forget(droppedIDs)
        let keys = Set(tracks.compactMap(\.artworkKey))
        let artwork = self.artwork
        Task.detached(priority: .utility) { artwork.prune(keeping: keys) }
    }

    private func remapTrackIDs(_ map: [String: String]) {
        guard !map.isEmpty else { return }
        playlistStore.remapTracks(map)
        var libraryChanged = false
        for (oldID, newID) in map where oldID != newID {
            if var ov = metadataOverrides.removeValue(forKey: oldID), metadataOverrides[newID] == nil {
                if ov.artist == "Google Drive" {
                    ov.artist = nil
                }
                if !ov.isEmpty {
                    metadataOverrides[newID] = ov
                }
                libraryChanged = true
            }
        }
        for key in folderOrders.keys {
            if let existing = folderOrders[key]?.customTrackIDs {
                let updated = existing.map { map[$0] ?? $0 }
                if updated != existing {
                    folderOrders[key]?.customTrackIDs = updated
                    libraryChanged = true
                }
            }
        }
        if libraryChanged { scheduleSaveLibrary() }
        onTracksRemapped?(map)
    }

    private func publish(_ list: [Track], saveToDisk: Bool = true) {
        let rootsByID = Dictionary(uniqueKeysWithValues: roots.map { ($0.id, $0) })
        let filtered = list.filter { track in
            guard let activeRoot = rootsByID[track.rootID] else { return false }
            return !activeRoot.isExcluded(track.relativePath)
        }.map { applyOverride(to: $0) }
        commitTracks(sortedByTitle(filtered), save: saveToDisk)
    }

    private func applyOverride(to track: Track) -> Track {
        guard let ov = metadataOverrides[track.id] else { return track }
        var updated = track
        if let title = ov.title { updated.title = title }
        if let artist = ov.artist {
            if updated.albumArtist == updated.artist {
                updated.albumArtist = artist
            }
            updated.artist = artist
        }
        if let album = ov.album { updated.album = album }
        if let genre = ov.genre { updated.genre = genre }
        if let artworkKey = ov.artworkKey { updated.artworkKey = artworkKey }
        return updated
    }

    private static func topFolderName(_ relativePath: String) -> String? {
        let norm = LibraryRoot.normalizeFolderPath(relativePath)
        guard let slash = norm.firstIndex(of: "/") else { return nil }
        return String(norm[..<slash])
    }

    private static func existingSubfolderNames(in rootURL: URL) -> Set<String> {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var names = Set<String>()
        for url in urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                names.insert(url.lastPathComponent)
            }
        }
        return names
    }

    private func makeTrack(root: LibraryRoot, file: ScannedFile, metadata: TrackMetadata, artworkKey: String?, dateAdded: Date) -> Track {
        let name = (file.relativePath as NSString).lastPathComponent
        let folder = ((file.relativePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let artist = metadata.artist ?? "Unknown Artist"
        let base = Track(
            id: Track.makeID(rootID: root.id, relativePath: file.relativePath),
            rootID: root.id,
            relativePath: file.relativePath,
            title: metadata.title ?? (name as NSString).deletingPathExtension,
            artist: artist,
            album: metadata.album ?? (folder.isEmpty ? "Unknown Album" : folder),
            albumArtist: metadata.albumArtist ?? artist,
            trackNumber: metadata.trackNumber,
            discNumber: metadata.discNumber,
            duration: metadata.duration,
            fileSize: file.fileSize,
            modified: file.modified,
            hasEmbeddedLyrics: metadata.lyrics != nil,
            dateAdded: dateAdded,
            artworkKey: artworkKey,
            genre: metadata.genre,
            metadataOrigin: .embeddedTags)
        return applyOverride(to: base)
    }

    private static func mergeCloudTracks(
        root: LibraryRoot,
        items: [CloudTrackInfo],
        existing: [String: Track],
        now: Date,
        metadataMode: CloudMetadataMode? = nil
    ) -> (tracks: [Track], changed: Bool, migratedIDs: [String: String]) {
        let detailed = mergeCloudTracksDetailed(
            root: root,
            items: items,
            existing: existing,
            now: now,
            metadataMode: metadataMode
        )
        return (detailed.tracks, detailed.changed, detailed.migratedIDs)
    }

    private static func mergeCloudTracksDetailed(
        root: LibraryRoot,
        items: [CloudTrackInfo],
        existing: [String: Track],
        now: Date,
        metadataMode: CloudMetadataMode? = nil
    ) -> (tracks: [Track], changed: Bool, migratedIDs: [String: String], consumedOldIDs: Set<String>) {
        let sourceName = root.kind.cloudSourceSlug ?? root.resolvedProviderID ?? "cloud"
        let effectiveMode = metadataMode ?? (root.kind == .cloudGoogleDrive ? .fileEmbedded : .apiProvided)
        let incomingOrigin: TrackMetadataOrigin = (effectiveMode == .fileEmbedded) ? .filenameFallback : .providerListing
        var legacyByFileID: [String: Track] = [:]
        if root.kind == .cloudGoogleDrive {
            for track in existing.values where track.relativePath.hasPrefix("gdrive/") {
                let key = GoogleDriveClient.decodeTrackID(track.remoteTrackID ?? track.relativePath).fileID
                if legacyByFileID[key] == nil {
                    legacyByFileID[key] = track
                }
            }
        }

        var seen = Set<String>()
        var result: [Track] = []
        var changed = false
        var migratedIDs: [String: String] = [:]
        var consumedOldIDs = Set<String>()

        var remainingByRemoteID: [String: Track] = [:]
        for track in existing.values {
            if let rid = track.remoteTrackID, !rid.isEmpty, remainingByRemoteID[rid] == nil {
                remainingByRemoteID[rid] = track
            }
        }

        for item in items {
            if root.isExcluded(item.relativePath) { continue }
            guard seen.insert(item.relativePath).inserted else { continue }
            let directMatch = existing[item.relativePath]
            let legacyMatch: Track? = {
                guard directMatch == nil, root.kind == .cloudGoogleDrive else { return nil }
                let fileID = GoogleDriveClient.decodeTrackID(item.remoteTrackID).fileID
                return legacyByFileID[fileID]
            }()
            let remoteMatch: Track? = {
                guard directMatch == nil, legacyMatch == nil, !item.remoteTrackID.isEmpty else { return nil }
                guard let candidate = remainingByRemoteID[item.remoteTrackID],
                      !consumedOldIDs.contains(candidate.id) else {
                    return nil
                }
                return candidate
            }()
            let old = directMatch ?? legacyMatch ?? remoteMatch
            if let old {
                consumedOldIDs.insert(old.id)
            }

            let remoteSizeChanged = (old?.remoteFileSize != nil && item.remoteFileSize != nil && old?.remoteFileSize != item.remoteFileSize)
            let oldOrigin = old?.effectiveMetadataOrigin ?? incomingOrigin
            let preserveHigherOrigin = (old != nil) && !remoteSizeChanged && (oldOrigin > incomingOrigin)
            let resolvedRemoteSize = item.remoteFileSize ?? (remoteSizeChanged ? item.remoteFileSize : old?.remoteFileSize)

            if let directMatch {
                if preserveHigherOrigin && directMatch.remoteFileSize == resolvedRemoteSize {
                    result.append(directMatch)
                    continue
                }
                if !remoteSizeChanged && !preserveHigherOrigin {
                    let sameMetadata = directMatch.title == item.title
                        && directMatch.artist == item.artist
                        && directMatch.album == item.album
                        && directMatch.trackNumber == item.trackNumber
                        && abs(directMatch.duration - item.duration) < 0.5
                        && directMatch.remoteTrackID == item.remoteTrackID
                        && directMatch.remoteArtworkURL == item.artworkURL
                        && directMatch.cloudSource == sourceName
                        && directMatch.albumArtist == item.artist
                        && directMatch.remoteFileSize == resolvedRemoteSize
                        && directMatch.metadataOrigin == incomingOrigin
                    if sameMetadata {
                        result.append(directMatch)
                        continue
                    }
                }
            }

            changed = true
            let newID = Track.makeID(rootID: root.id, relativePath: item.relativePath)
            if let old, old.id != newID {
                migratedIDs[old.id] = newID
            }
            let keepArtworkKey: String? = {
                if preserveHigherOrigin {
                    return old?.artworkKey
                }
                if !remoteSizeChanged, old?.remoteArtworkURL == item.artworkURL {
                    return old?.artworkKey
                }
                return nil
            }()
            let finalOrigin: TrackMetadataOrigin = preserveHigherOrigin ? oldOrigin : incomingOrigin
            result.append(Track(
                id: newID,
                rootID: root.id,
                relativePath: item.relativePath,
                title: preserveHigherOrigin ? (old?.title ?? item.title) : item.title,
                artist: preserveHigherOrigin ? (old?.artist ?? item.artist) : item.artist,
                album: preserveHigherOrigin ? (old?.album ?? item.album) : item.album,
                albumArtist: preserveHigherOrigin ? (old?.albumArtist ?? item.artist) : item.artist,
                trackNumber: preserveHigherOrigin ? (old?.trackNumber ?? item.trackNumber) : item.trackNumber,
                discNumber: preserveHigherOrigin ? old?.discNumber : nil,
                duration: preserveHigherOrigin ? (old?.duration ?? item.duration) : item.duration,
                fileSize: preserveHigherOrigin ? (old?.fileSize ?? 0) : 0,
                modified: now,
                hasEmbeddedLyrics: preserveHigherOrigin ? (old?.hasEmbeddedLyrics ?? false) : false,
                dateAdded: old?.dateAdded ?? now,
                artworkKey: keepArtworkKey,
                genre: preserveHigherOrigin ? old?.genre : nil,
                cloudSource: sourceName,
                remoteTrackID: item.remoteTrackID,
                remoteArtworkURL: item.artworkURL,
                metadataOrigin: finalOrigin,
                remoteFileSize: resolvedRemoteSize
            ))
        }
        return (result, changed, migratedIDs, consumedOldIDs)
    }

    private func populateMissingCloudArtwork(forRoot rootID: UUID?) async {
        let candidateTracks = rootID.flatMap { index.tracksByRoot[$0] } ?? tracks
        let targets = candidateTracks.filter { track in
            track.isCloud
                && track.artworkKey == nil
                && track.remoteArtworkURL != nil
        }
        guard !targets.isEmpty else { return }

        // Deduplicate thumbnail URLs so shared covers download once.
        var byURL: [String: [String]] = [:]
        for track in targets {
            if let urlStr = track.remoteArtworkURL {
                byURL[urlStr, default: []].append(track.id)
            }
        }

        let downloader = self.artworkDownloader
        let artwork = self.artwork
        var urlToKey: [String: String] = [:]

        let urlStrings = Array(byURL.keys)
        let batchLimit = 6
        for start in stride(from: 0, to: urlStrings.count, by: batchLimit) {
            let batch = Array(urlStrings[start..<min(start + batchLimit, urlStrings.count)])
            await withTaskGroup(of: (String, String?).self) { group in
                for urlStr in batch {
                    group.addTask {
                        guard let url = URL(string: urlStr),
                              let data = await downloader(url),
                              let key = artwork.store(data) else {
                            return (urlStr, nil)
                        }
                        return (urlStr, key)
                    }
                }
                for await (urlStr, key) in group {
                    if let key { urlToKey[urlStr] = key }
                }
            }
        }

        guard !urlToKey.isEmpty else { return }
        var updated = tracks
        var changed = false
        for index in updated.indices {
            if updated[index].artworkKey == nil,
               let urlStr = updated[index].remoteArtworkURL,
               let key = urlToKey[urlStr] {
                updated[index].artworkKey = key
                changed = true
            }
        }
        if changed {
            publish(updated)
        }
    }

    private static let defaultArtworkDownload: @Sendable (URL) async -> Data? = { url in
        var req = URLRequest(url: url, timeoutInterval: 10)
        CloudProviderRegistry.shared.configureArtworkRequest(&req)
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty else {
            return nil
        }
        return data
    }

    /// Removes vanished tracks from playlists and favourites and tells the player.
    private func forget(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        playlistStore.forgetTracks(ids)
        for id in ids { metadataOverrides.removeValue(forKey: id) }
        for key in folderOrders.keys {
            folderOrders[key]?.customTrackIDs.removeAll { ids.contains($0) }
        }
        onTracksRemoved?(ids)
    }

    // MARK: Lookup

    func track(_ id: String) -> Track? { index.byID[id] ?? ephemeralTracks[id] }
    func tracks(_ ids: [String]) -> [Track] { ids.compactMap { index.byID[$0] } }

    func registerEphemeralTracks(_ items: [Track]) {
        guard !items.isEmpty else { return }
        var changed = false
        for item in items {
            guard item.isEphemeral || item.id.hasPrefix(Track.ephemeralIDPrefix) else { continue }
            var normalized = item
            normalized.isEphemeral = true
            if ephemeralTracks[normalized.id] != normalized {
                ephemeralTracks[normalized.id] = normalized
                changed = true
            }
        }
        if changed {
            scheduleSaveLibrary()
        }
    }

    func pruneEphemeralTracks(keeping referencedIDs: Set<String>) {
        guard !ephemeralTracks.isEmpty else { return }
        let staleKeys = ephemeralTracks.keys.filter { !referencedIDs.contains($0) }
        guard !staleKeys.isEmpty else { return }
        for key in staleKeys {
            ephemeralTracks.removeValue(forKey: key)
        }
        scheduleSaveLibrary()
    }

    var defaultLocalSaveDirectory: URL { documentsURL }

    @discardableResult
    func saveCloudTrack(
        _ track: Track,
        toFolder folderURL: URL? = nil,
        cache: CloudAudioCache = .shared,
        artworkData: Data? = nil,
        thumbnailCache: CloudThumbnailCache = .shared
    ) async throws -> URL {
        let targetFolder = folderURL ?? defaultLocalSaveDirectory
        let savedURL = try await CloudExporter.exportTrack(
            track,
            root: root(track.rootID),
            toFolder: targetFolder,
            cache: cache,
            artworkData: artworkData,
            artworkCache: artwork,
            thumbnailCache: thumbnailCache
        )
        if containsLocalURL(savedURL) {
            await rescan()
        }
        return savedURL
    }

    func hasCloudRoot(providerID: String, remoteID: String) -> Bool {
        let cleanRemote = remoteID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRemote.isEmpty else { return false }
        return roots.contains {
            $0.kind == .cloudExtension
                && $0.resolvedProviderID == providerID
                && $0.remoteID == cleanRemote
        }
    }

    /// The file's current location, or nil while its folder is unavailable.
    func url(for track: Track) -> URL? {
        guard !track.isEphemeral else { return nil }
        return rootURLs[track.rootID].map { FolderScanner.url(root: $0, relativePath: track.relativePath) }
    }

    func isAvailable(_ track: Track) -> Bool {
        if track.isEphemeral || track.id.hasPrefix(Track.ephemeralIDPrefix) {
            if let pid = CloudProviderRegistry.providerID(for: track, root: nil) {
                return extensionAvailabilityProvider(pid) == .available
                    || CloudAudioCache.shared.hasCachedFileSync(for: track.id)
            }
            return false
        }
        if track.isCloud {
            if let root = self.root(track.rootID), root.kind == .cloudExtension {
                return isAvailable(root) || CloudAudioCache.shared.hasCachedFileSync(for: track.id)
            }
            return true
        }
        return rootURLs[track.rootID] != nil
    }

    func embeddedLyrics(for track: Track) async -> String? {
        guard track.hasEmbeddedLyrics, let url = url(for: track) else { return nil }
        return await reader.read(url).lyrics
    }

    func albums(byArtist artist: String) -> [Album] {
        index.albums(byArtist: artist)
    }

    func tracks(byArtist artist: String) -> [Track] {
        index.tracks(byArtist: artist)
    }

    // MARK: Metadata editing & search

    @discardableResult
    func updateTrackMetadata(
        id: String,
        title: String,
        artist: String,
        album: String,
        genre: String,
        artworkData: Data? = nil
    ) -> Track? {
        guard let trackIndex = tracks.firstIndex(where: { $0.id == id }) else { return nil }
        let existing = tracks[trackIndex]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGenre = genre.trimmingCharacters(in: .whitespacesAndNewlines)

        let finalTitle = cleanTitle.isEmpty ? existing.title : cleanTitle
        let finalArtist = cleanArtist.isEmpty ? "Unknown Artist" : cleanArtist
        let finalAlbum = cleanAlbum.isEmpty ? "Unknown Album" : cleanAlbum
        let newArtworkKey = artworkData.flatMap { artwork.store($0) } ?? metadataOverrides[id]?.artworkKey

        let override = TrackMetadataOverride(
            title: finalTitle,
            artist: finalArtist,
            album: finalAlbum,
            genre: cleanGenre,
            artworkKey: newArtworkKey
        )
        metadataOverrides[id] = override

        var updated = existing
        updated.title = finalTitle
        if updated.albumArtist == updated.artist {
            updated.albumArtist = finalArtist
        }
        updated.artist = finalArtist
        updated.album = finalAlbum
        updated.genre = cleanGenre
        if let newArtworkKey {
            updated.artworkKey = newArtworkKey
        }
        updated.metadataOrigin = .userOverride
        var updatedTracks = tracks
        updatedTracks[trackIndex] = updated
        commitTracks(updatedTracks, save: true)
        onTrackUpdated?(updated)

        if !updated.isCloud, let fileURL = url(for: updated) {
            let payload = AudioTagWriter.Payload(
                title: finalTitle,
                artist: finalArtist,
                album: finalAlbum,
                genre: cleanGenre,
                artworkData: artworkData
            )
            enqueueTagWrite { [weak self] in
                let wrote = await AudioTagWriter.write(payload, to: fileURL)
                if wrote,
                   let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                   let mtime = attrs[.modificationDate] as? Date,
                   let size = (attrs[.size] as? NSNumber)?.int64Value {
                    await MainActor.run {
                        self?.syncFileStatsAfterTagWrite(id: id, fileSize: size, modified: mtime)
                    }
                }
            }
        }
        return updated
    }

    @discardableResult
    func batchUpdateTrackMetadata(ids: [String], artist: String?, album: String?) -> Int {
        let cleanArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedArtist = cleanArtist.map { $0.isEmpty ? "Unknown Artist" : $0 }
        let resolvedAlbum = cleanAlbum.map { $0.isEmpty ? "Unknown Album" : $0 }
        guard resolvedArtist != nil || resolvedAlbum != nil else { return 0 }

        var uniqueIDs: [String] = []
        var seenIDs = Set<String>()
        for id in ids where !id.hasPrefix(Track.ephemeralIDPrefix) {
            if seenIDs.insert(id).inserted {
                uniqueIDs.append(id)
            }
        }
        guard !uniqueIDs.isEmpty else { return 0 }

        var updatedTracks = tracks
        let indexByID = Dictionary(updatedTracks.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })

        var changedTracks: [Track] = []
        var pendingFileWrites: [(id: String, url: URL)] = []

        for id in uniqueIDs {
            guard let trackIndex = indexByID[id] else { continue }
            let existing = updatedTracks[trackIndex]
            guard !existing.isEphemeral else { continue }

            var override = metadataOverrides[id] ?? TrackMetadataOverride()
            var updated = existing
            if let resolvedArtist {
                override.artist = resolvedArtist
                updated.artist = resolvedArtist
                updated.albumArtist = resolvedArtist
            }
            if let resolvedAlbum {
                override.album = resolvedAlbum
                updated.album = resolvedAlbum
            }
            updated.metadataOrigin = .userOverride
            metadataOverrides[id] = override
            updatedTracks[trackIndex] = updated
            changedTracks.append(updated)

            if !updated.isCloud, let fileURL = url(for: updated) {
                pendingFileWrites.append((id, fileURL))
            }
        }

        guard !changedTracks.isEmpty else { return 0 }
        commitTracks(updatedTracks, save: true)
        for track in changedTracks {
            onTrackUpdated?(track)
        }

        if !pendingFileWrites.isEmpty {
            let payload = AudioTagWriter.Payload(
                title: nil,
                artist: resolvedArtist,
                album: resolvedAlbum,
                genre: nil,
                artworkData: nil,
                albumArtist: resolvedArtist
            )
            enqueueTagWrite { [weak self] in
                var statsUpdates: [(id: String, size: Int64, modified: Date)] = []
                for item in pendingFileWrites {
                    let wrote = await AudioTagWriter.write(payload, to: item.url)
                    if wrote,
                       let attrs = try? FileManager.default.attributesOfItem(atPath: item.url.path),
                       let mtime = attrs[.modificationDate] as? Date,
                       let size = (attrs[.size] as? NSNumber)?.int64Value {
                        statsUpdates.append((item.id, size, mtime))
                    }
                }
                guard !statsUpdates.isEmpty else { return }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    var current = self.tracks
                    var touched = false
                    for entry in statsUpdates {
                        if let idx = current.firstIndex(where: { $0.id == entry.id }) {
                            current[idx].fileSize = entry.size
                            current[idx].modified = entry.modified
                            touched = true
                        }
                    }
                    if touched {
                        self.commitTracks(current, save: true)
                    }
                }
            }
        }

        return changedTracks.count
    }

    func isFileEmbeddedCloudTrack(_ track: Track) -> Bool {
        guard track.isCloud else { return false }
        if let provider = provider(for: track) {
            return provider.metadataMode == .fileEmbedded
        }
        return track.cloudSource?.lowercased() == "gdrive"
            || root(track.rootID)?.effectiveCloudKind == .cloudGoogleDrive
    }

    func refreshCloudMetadataProbing() {
        guard let cloudProber else { return }
        Task {
            await cloudProber.handlePreferencesChanged()
            await MainActor.run {
                self.enqueueCloudProbes()
            }
        }
    }

    private func enqueueCloudProbes(forRoot rootID: UUID? = nil, folderPath: String? = nil) {
        guard let cloudProber else { return }
        let normFolder = folderPath.map { LibraryRoot.normalizeFolderPath($0) }
        let candidateTracks = rootID.flatMap { index.tracksByRoot[$0] } ?? tracks
        var items: [(track: Track, root: LibraryRoot?)] = []
        for track in candidateTracks where isFileEmbeddedCloudTrack(track) && track.effectiveMetadataOrigin == .filenameFallback {
            if let normFolder, LibraryRoot.normalizeFolderPath(track.folderPath) != normFolder { continue }
            items.append((track, root(track.rootID)))
        }
        guard !items.isEmpty else { return }
        Task {
            await cloudProber.enqueue(items)
        }
    }

    /// Enriches a cached `fileEmbedded` cloud track from the downloaded audio file's embedded tags and artwork,
    /// without overwriting any user-authored `TrackMetadataOverride`.
    func enrichCachedCloudTrack(_ trackID: String, cachedURL: URL) async {
        guard let initial = index.byID[trackID],
              isFileEmbeddedCloudTrack(initial),
              FileManager.default.fileExists(atPath: cachedURL.path) else {
            return
        }

        let reader = self.reader
        let artwork = self.artwork
        let hasOverrideArtwork = metadataOverrides[trackID]?.artworkKey != nil
        let (meta, cachedSize, preStoredKey) = await Task.detached(priority: .utility) { () -> (TrackMetadata, Int64, String?) in
            let meta = await reader.read(cachedURL)
            let fileAttrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path)
            let size = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0
            let key: String?
            if !hasOverrideArtwork, let artData = meta.artwork, !artData.isEmpty {
                key = artwork.store(artData)
            } else {
                key = nil
            }
            return (meta, size, key)
        }.value

        applyEnrichedMetadataBatch([
            CloudSyncCoordinator.PendingProbeUpdate(
                trackID: trackID,
                metadata: meta,
                preStoredArtworkKey: preStoredKey,
                fileSize: cachedSize > 0 ? cachedSize : nil,
                remoteFileSize: cachedSize > 0 ? cachedSize : nil,
                markAsEmbeddedWhenEmpty: true
            )
        ])
    }

    /// Enriches a `fileEmbedded` cloud track from chunk 0 (initial 2 MB) during progressive streaming.
    func enrichCloudTrackFromInitialData(_ trackID: String, data: Data) async {
        guard !data.isEmpty,
              let initial = index.byID[trackID],
              isFileEmbeddedCloudTrack(initial) else {
            return
        }
        let artwork = self.artwork
        let hasOverrideArtwork = metadataOverrides[trackID]?.artworkKey != nil
        let (meta, preStoredKey) = await Task.detached(priority: .utility) { () -> (TrackMetadata, String?) in
            let meta = await AudioHeaderParser.parse(data: data)
            guard CloudMetadataProber.hasUsefulMetadata(meta) else { return (meta, nil) }
            let key: String?
            if !hasOverrideArtwork, let artData = meta.artwork, !artData.isEmpty {
                key = artwork.store(artData)
            } else {
                key = nil
            }
            return (meta, key)
        }.value
        guard CloudMetadataProber.hasUsefulMetadata(meta) else { return }

        applyEnrichedMetadataBatch([
            CloudSyncCoordinator.PendingProbeUpdate(
                trackID: trackID,
                metadata: meta,
                preStoredArtworkKey: preStoredKey,
                fileSize: nil,
                remoteFileSize: nil,
                markAsEmbeddedWhenEmpty: false
            )
        ])
    }

    private func applyEnrichedMetadataBatch(_ updates: [CloudSyncCoordinator.PendingProbeUpdate]) {
        guard !updates.isEmpty else { return }
        var updatedTracks = tracks
        let indexByID = Dictionary(updatedTracks.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var changedTracks: [Track] = []

        for item in updates {
            guard let trackIndex = indexByID[item.trackID] else { continue }
            let current = updatedTracks[trackIndex]
            guard isFileEmbeddedCloudTrack(current) else { continue }
            let ov = metadataOverrides[item.trackID]
            let meta = item.metadata
            var updated = current

            if ov?.title == nil, let title = meta.title, !title.isEmpty {
                updated.title = title
            }
            if ov?.artist == nil, let artist = meta.artist, !artist.isEmpty {
                updated.artist = artist
                if let albumArtist = meta.albumArtist, !albumArtist.isEmpty {
                    updated.albumArtist = albumArtist
                } else {
                    updated.albumArtist = artist
                }
            } else if ov?.artist == nil, let albumArtist = meta.albumArtist, !albumArtist.isEmpty {
                updated.albumArtist = albumArtist
            }
            if ov?.album == nil, let album = meta.album, !album.isEmpty {
                updated.album = album
            }
            if ov?.genre == nil, let genre = meta.genre, !genre.isEmpty {
                updated.genre = genre
            }
            if let trackNumber = meta.trackNumber, trackNumber > 0 {
                updated.trackNumber = trackNumber
            }
            if let discNumber = meta.discNumber, discNumber > 0 {
                updated.discNumber = discNumber
            }
            if meta.duration > 0 {
                updated.duration = meta.duration
            }
            if meta.lyrics != nil {
                updated.hasEmbeddedLyrics = true
            }
            if let fileSize = item.fileSize, fileSize > 0 {
                updated.fileSize = fileSize
            }
            if let remoteFileSize = item.remoteFileSize, remoteFileSize > 0, updated.remoteFileSize == nil {
                updated.remoteFileSize = remoteFileSize
            }
            if ov?.artworkKey == nil, let storedKey = item.preStoredArtworkKey {
                updated.artworkKey = storedKey
            }

            if CloudMetadataProber.hasUsefulMetadata(meta) || item.markAsEmbeddedWhenEmpty {
                if let ov, !ov.isEmpty {
                    updated.metadataOrigin = .userOverride
                } else {
                    updated.metadataOrigin = .embeddedTags
                }
            }

            if updated != current {
                updatedTracks[trackIndex] = updated
                changedTracks.append(updated)
            }
        }

        guard !changedTracks.isEmpty else { return }
        commitTracks(updatedTracks, save: true)
        for track in changedTracks {
            onTrackUpdated?(track)
        }
    }

    private func syncFileStatsAfterTagWrite(id: String, fileSize: Int64, modified: Date) {
        guard let trackIndex = tracks.firstIndex(where: { $0.id == id }) else { return }
        var updatedTracks = tracks
        updatedTracks[trackIndex].fileSize = fileSize
        updatedTracks[trackIndex].modified = modified
        commitTracks(updatedTracks, save: true)
    }

    private func usesFlatCloudListing(root: LibraryRoot) -> Bool {
        guard root.kind.isCloud else { return false }
        let rootTracks = index.tracksByRoot[root.id] ?? []
        switch root.kind {
        case .cloudExtension:
            if let provider = provider(for: root), provider.supportsTree {
                return false
            }
            if let known = knownDriveSubfolders[root.id], !known.isEmpty {
                return false
            }
            if rootTracks.contains(where: { $0.relativePath.contains("/") }) {
                return false
            }
            return true
        case .cloudGoogleDrive:
            if let known = knownDriveSubfolders[root.id], !known.isEmpty { return false }
            if rootTracks.isEmpty { return false }
            let hasHierarchicalTrack = rootTracks.contains {
                $0.relativePath.contains("/") && !$0.relativePath.hasPrefix("gdrive/")
            }
            if hasHierarchicalTrack { return false }
            return rootTracks.allSatisfy {
                !$0.relativePath.contains("/") || $0.relativePath.hasPrefix("gdrive/")
            }
        case .picked, .appFolder:
            return false
        }
    }

    /// Direct children of a folder: subfolder names, then the songs in it.
    func folderContents(root: UUID, path: String) -> (folders: [String], tracks: [Track]) {
        let rootObj = self.root(root)
        let isFlat = rootObj.map { usesFlatCloudListing(root: $0) } ?? false
        return index.folderContents(
            rootID: root,
            path: path,
            knownSubfolders: knownDriveSubfolders[root],
            root: rootObj,
            isFlatCloud: isFlat
        )
    }

    /// Every song in a folder and its subfolders, in path order.
    func tracks(under root: UUID, path: String) -> [Track] {
        index.tracks(under: root, path: path)
    }

    // MARK: Folder sorting & custom reordering

    nonisolated static func folderKey(rootID: UUID, path: String) -> String {
        "\(rootID.uuidString)::\(LibraryRoot.normalizeFolderPath(path))"
    }

    func folderSortOrder(root: UUID, path: String) -> TrackSortOrder {
        folderOrders[Self.folderKey(rootID: root, path: path)]?.sortOrder ?? .custom
    }

    func setFolderSortOrder(_ order: TrackSortOrder, root: UUID, path: String) {
        let key = Self.folderKey(rootID: root, path: path)
        var state = folderOrders[key] ?? FolderOrderState()
        state.sortOrder = order
        folderOrders[key] = state
        scheduleSaveLibrary()
    }

    func orderedFolderTracks(root: UUID, path: String, history: PlayHistoryStore? = nil) -> [Track] {
        let rootObj = self.root(root)
        let isFlat = rootObj.map { usesFlatCloudListing(root: $0) } ?? false
        return index.orderedFolderTracks(
            rootID: root,
            path: path,
            folderOrders: folderOrders,
            knownSubfolders: knownDriveSubfolders[root],
            root: rootObj,
            isFlatCloud: isFlat,
            playCount: { history?.count(for: $0) ?? 0 },
            lastPlayed: { history?.lastPlayed(for: $0) }
        )
    }

    func orderedTracks(under root: UUID, path: String, history: PlayHistoryStore? = nil) -> [Track] {
        let rootObj = self.root(root)
        let isFlat = rootObj.map { usesFlatCloudListing(root: $0) } ?? false
        return index.orderedTracks(
            under: root,
            path: path,
            folderOrders: folderOrders,
            knownSubfolders: knownDriveSubfolders[root],
            root: rootObj,
            isFlatCloud: isFlat,
            playCount: { history?.count(for: $0) ?? 0 },
            lastPlayed: { history?.lastPlayed(for: $0) }
        )
    }

    func moveFolderTracks(root: UUID, path: String, currentTrackIDs: [String], from source: IndexSet, to destination: Int) {
        var reordered = currentTrackIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        let key = Self.folderKey(rootID: root, path: path)
        folderOrders[key] = FolderOrderState(sortOrder: .custom, customTrackIDs: reordered)
        scheduleSaveLibrary()
    }

    func search(_ query: String, field: SearchField = .keyword) -> [Track] {
        index.search(query, field: field, in: tracks)
    }

    // MARK: Favourites and playlists (forwarded to PlaylistStore)

    func isFavourite(_ id: String) -> Bool {
        playlistStore.isFavourite(id)
    }

    func toggleFavourite(_ id: String) {
        playlistStore.toggleFavourite(id)
    }

    func orderedFavourites(history: PlayHistoryStore? = nil) -> [Track] {
        playlistStore.orderedFavourites(tracksByID: index.byID, history: history)
    }

    func sortFavourites(by order: TrackSortOrder, history: PlayHistoryStore? = nil) {
        playlistStore.sortFavourites(by: order, tracksByID: index.byID, history: history)
    }

    func moveFavourites(currentTrackIDs: [String], from source: IndexSet, to destination: Int) {
        playlistStore.moveFavourites(currentTrackIDs: currentTrackIDs, from: source, to: destination)
    }

    @discardableResult
    func createPlaylist(name: String) -> UUID {
        playlistStore.createPlaylist(name: name)
    }

    func renamePlaylist(_ id: UUID, to name: String) {
        playlistStore.renamePlaylist(id, to: name)
    }

    func deletePlaylist(_ id: UUID) {
        playlistStore.deletePlaylist(id)
    }

    func add(_ ids: [String], toPlaylist id: UUID) {
        playlistStore.add(ids, toPlaylist: id)
    }

    func removeFromPlaylist(_ id: UUID, at offsets: IndexSet) {
        playlistStore.removeFromPlaylist(id, at: offsets)
    }

    func restorePlaylistTracks(_ id: UUID, trackIDs: [String]) {
        playlistStore.restorePlaylistTracks(id, trackIDs: trackIDs)
    }

    func sortPlaylist(_ id: UUID, by order: TrackSortOrder, history: PlayHistoryStore? = nil) {
        playlistStore.sortPlaylist(id, by: order, tracksByID: index.byID, history: history)
    }

    func movePlaylistTracks(_ id: UUID, from source: IndexSet, to destination: Int) {
        playlistStore.movePlaylistTracks(id, from: source, to: destination)
    }
}
