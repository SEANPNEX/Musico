import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Per-folder manifest stored as `.musico-cloud.json` so saved local folders remember their
/// originating cloud playlist and can pull newly added songs incrementally.
struct CloudFolderManifest: Codable, Equatable, Sendable {
    static let fileName = ".musico-cloud.json"

    var sourceURL: String
    var remoteID: String?
    var cloudKind: LibraryRoot.Kind
    var lastSyncedEpochMs: Int64
    var tracks: [String: String]
    var providerID: String? = nil
    var streamQualityID: String? = nil
    var downloadQualityID: String? = nil

    var resolvedProviderID: String? {
        if let providerID, !providerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return providerID
        }
        return cloudKind.builtInProviderID
    }
}

/// Exports cached or fetched cloud tracks and playlists into user-selected local folders.
enum CloudExporter {
    struct ExportProgress: Sendable, Equatable {
        var completedTracks: Int
        var totalTracks: Int
        var currentTrackTitle: String
        var bytesDownloaded: Int64
        var totalBytes: Int64?
        var bytesPerSecond: Double
    }

    struct ExportSummary: Sendable, Equatable {
        let savedCount: Int
        let failedCount: Int
        let destinationURL: URL
        let errors: [String]
    }

    struct CloudUpdateSummary: Sendable, Equatable {
        let addedCount: Int
        let skippedCount: Int
        let failedCount: Int
        let totalRemoteCount: Int
        let errors: [String]
    }

    private static let illegalFileNameCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        .union(.controlCharacters)
        .union(.newlines)

    /// Produces a filesystem-safe file or folder name, falling back when the result would be empty.
    static func sanitizeFileName(_ name: String, fallback: String = "Untitled") -> String {
        let cleaned = sanitizeComponent(name)
        if !cleaned.isEmpty, cleaned != ".", cleaned != ".." {
            return cleaned
        }
        let cleanFallback = sanitizeComponent(fallback)
        if !cleanFallback.isEmpty, cleanFallback != ".", cleanFallback != ".." {
            return cleanFallback
        }
        return "Untitled"
    }

    private static func sanitizeComponent(_ raw: String) -> String {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if illegalFileNameCharacters.contains(scalar) {
                scalars.append("-")
            } else {
                scalars.append(scalar)
            }
        }
        let replaced = String(String.UnicodeScalarView(scalars))
        let collapsed = replaced
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let trimmed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if trimmed.count > 180 {
            return String(trimmed.prefix(180)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        }
        return trimmed
    }

    /// Returns a non-colliding file URL in `directory`, appending ` (2)`, ` (3)`, ... if needed.
    static func uniqueFileURL(in directory: URL, baseName: String, fileExtension: String) -> URL {
        let sanitizedBase = sanitizeFileName(baseName, fallback: "Track")
        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        func fileName(suffix: String) -> String {
            cleanExt.isEmpty ? "\(sanitizedBase)\(suffix)" : "\(sanitizedBase)\(suffix).\(cleanExt)"
        }

        let first = directory.appendingPathComponent(fileName(suffix: ""))
        if !FileManager.default.fileExists(atPath: first.path) {
            return first
        }
        var attempt = 2
        while true {
            let candidate = directory.appendingPathComponent(fileName(suffix: " (\(attempt))"))
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            attempt += 1
        }
    }

    /// Downloads/reuses cached audio for all cloud `tracks` and copies them into `<parentURL>/<sanitizedFolderName>/`.
    static func exportPlaylist(
        root: LibraryRoot,
        tracks: [Track],
        toParentFolder parentURL: URL,
        folderName: String,
        cache: CloudAudioCache = .shared,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared,
        metadataOverrides: [String: TrackMetadataOverride] = [:],
        onProgress: (@MainActor @Sendable (Int, Int, String) -> Void)? = nil
    ) async throws -> ExportSummary {
        try await performExportPlaylist(
            root: root,
            tracks: tracks,
            toParentFolder: parentURL,
            folderName: folderName,
            cache: cache,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache,
            metadataOverrides: metadataOverrides,
            onDetailedProgress: onProgress.map { callback in
                { @MainActor progress in
                    callback(progress.completedTracks, progress.totalTracks, progress.currentTrackTitle)
                }
            }
        )
    }

    private static func existingTrackedFileURL(relativePath: String, under destinationURL: URL) -> URL? {
        let normalized = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }
        let baseStd = destinationURL.standardizedFileURL
        let candidate = parts.reduce(baseStd) { partial, part in
            partial.appendingPathComponent(part, isDirectory: false)
        }.standardizedFileURL
        let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : (baseStd.path + "/")
        guard candidate.path.hasPrefix(basePrefix) else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return candidate
    }

    static func exportPlaylist(
        root: LibraryRoot,
        tracks: [Track],
        toParentFolder parentURL: URL,
        folderName: String,
        cache: CloudAudioCache = .shared,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared,
        metadataOverrides: [String: TrackMetadataOverride] = [:],
        onDetailedProgress: @escaping @MainActor @Sendable (ExportProgress) -> Void
    ) async throws -> ExportSummary {
        try await performExportPlaylist(
            root: root,
            tracks: tracks,
            toParentFolder: parentURL,
            folderName: folderName,
            cache: cache,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache,
            metadataOverrides: metadataOverrides,
            onDetailedProgress: onDetailedProgress
        )
    }

    private static func performExportPlaylist(
        root: LibraryRoot,
        tracks: [Track],
        toParentFolder parentURL: URL,
        folderName: String,
        cache: CloudAudioCache,
        artworkCache: ArtworkCache,
        thumbnailCache: CloudThumbnailCache,
        metadataOverrides: [String: TrackMetadataOverride],
        onDetailedProgress: (@MainActor @Sendable (ExportProgress) -> Void)?
    ) async throws -> ExportSummary {
        try Task.checkCancellation()
        let sanitizedFolder = sanitizeFileName(folderName, fallback: sanitizeFileName(root.name, fallback: "Cloud Playlist"))
        let destinationURL = parentURL.appendingPathComponent(sanitizedFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        let cloudTracks = tracks.filter(\.isCloud)
        let total = cloudTracks.count
        var savedCount = 0
        var failedCount = 0
        var errors: [String] = []

        let preserveSubfolders = shouldPreserveSubfolders(
            root: root,
            relativePaths: cloudTracks.map(\.relativePath),
            cloudSource: cloudTracks.first?.cloudSource
        )
        var trackedMap = loadManifest(in: destinationURL)?.tracks ?? [:]

        for (index, track) in cloudTracks.enumerated() {
            try Task.checkCancellation()
            await onDetailedProgress?(ExportProgress(
                completedTracks: index,
                totalTracks: total,
                currentTrackTitle: track.title,
                bytesDownloaded: 0,
                totalBytes: nil,
                bytesPerSecond: 0
            ))
            let trackKey = track.remoteTrackID ?? track.relativePath
            if !trackKey.isEmpty,
               let existingRel = trackedMap[trackKey],
               existingTrackedFileURL(relativePath: existingRel, under: destinationURL) != nil {
                savedCount += 1
                continue
            }
            do {
                let cachedURL = try await cache.resolveAndCache(
                    track: track,
                    root: root,
                    purpose: .download,
                    qualityID: root.downloadQualityID,
                    onProgress: onDetailedProgress.map { callback in
                        { dlProgress in
                            Task { @MainActor in
                                callback(ExportProgress(
                                    completedTracks: index,
                                    totalTracks: total,
                                    currentTrackTitle: track.title,
                                    bytesDownloaded: dlProgress.bytesDownloaded,
                                    totalBytes: dlProgress.totalBytes,
                                    bytesPerSecond: dlProgress.bytesPerSecond
                                ))
                            }
                        }
                    }
                )
                try Task.checkCancellation()
                let ext = cachedURL.pathExtension.isEmpty ? "m4a" : cachedURL.pathExtension
                let logicalFolder = logicalRelativeFolder(
                    for: track.relativePath,
                    cloudSource: track.cloudSource,
                    rootKind: root.effectiveCloudKind
                )
                let (targetDir, relPrefix): (URL, String)
                if preserveSubfolders && !logicalFolder.isEmpty {
                    (targetDir, relPrefix) = sanitizedRelativeSubfolderURL(for: logicalFolder, under: destinationURL)
                    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                } else {
                    (targetDir, relPrefix) = (destinationURL, "")
                }
                let targetURL = uniqueFileURL(in: targetDir, baseName: track.title, fileExtension: ext)
                try FileManager.default.copyItem(at: cachedURL, to: targetURL)
                await writeMetadataAndArtwork(
                    for: track,
                    root: root,
                    metadataOverride: metadataOverrides[track.id],
                    to: targetURL,
                    suppliedArtworkData: nil,
                    artworkCache: artworkCache,
                    thumbnailCache: thumbnailCache
                )
                let trackKey = track.remoteTrackID ?? track.relativePath
                if !trackKey.isEmpty {
                    trackedMap[trackKey] = relPrefix + targetURL.lastPathComponent
                }
                savedCount += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedCount += 1
                errors.append("\(track.title): \(error.localizedDescription)")
            }
        }
        await onDetailedProgress?(ExportProgress(
            completedTracks: total,
            totalTracks: total,
            currentTrackTitle: "",
            bytesDownloaded: 0,
            totalBytes: nil,
            bytesPerSecond: 0
        ))

        if let sourceURL = root.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !sourceURL.isEmpty,
           let cloudKind = root.effectiveCloudKind {
            let manifest = CloudFolderManifest(
                sourceURL: sourceURL,
                remoteID: root.remoteID,
                cloudKind: cloudKind,
                lastSyncedEpochMs: Int64(Date().timeIntervalSince1970 * 1000),
                tracks: trackedMap,
                providerID: root.effectiveProviderID,
                streamQualityID: root.streamQualityID,
                downloadQualityID: root.downloadQualityID
            )
            try? saveManifest(manifest, in: destinationURL)
        }

        return ExportSummary(
            savedCount: savedCount,
            failedCount: failedCount,
            destinationURL: destinationURL,
            errors: errors
        )
    }

    static func manifestURL(in directory: URL) -> URL {
        directory.appendingPathComponent(CloudFolderManifest.fileName)
    }

    static func loadManifest(in directory: URL) -> CloudFolderManifest? {
        let url = manifestURL(in: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CloudFolderManifest.self, from: data)
    }

    static func saveManifest(_ manifest: CloudFolderManifest, in directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        let url = manifestURL(in: directory)
        try data.write(to: url, options: .atomic)
    }

    /// Fetches the latest remote playlist for a tracked local folder and downloads only missing/new tracks.
    static func updateLocalFolder(
        root: LibraryRoot,
        folderURL: URL,
        fetcher: any CloudPlaylistFetching = LiveCloudService.shared,
        cache: CloudAudioCache = .shared,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared,
        sourceURLOverride: String? = nil,
        cookieOverride: String? = nil,
        kindHintOverride: LibraryRoot.Kind? = nil,
        providerIDOverride: String? = nil,
        onProgress: (@MainActor @Sendable (Int, Int, String) -> Void)? = nil
    ) async throws -> CloudUpdateSummary {
        try await performUpdateLocalFolder(
            root: root,
            folderURL: folderURL,
            fetcher: fetcher,
            cache: cache,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache,
            sourceURLOverride: sourceURLOverride,
            cookieOverride: cookieOverride,
            kindHintOverride: kindHintOverride,
            providerIDOverride: providerIDOverride,
            onDetailedProgress: onProgress.map { callback in
                { @MainActor progress in
                    callback(progress.completedTracks, progress.totalTracks, progress.currentTrackTitle)
                }
            }
        )
    }

    static func updateLocalFolder(
        root: LibraryRoot,
        folderURL: URL,
        fetcher: any CloudPlaylistFetching = LiveCloudService.shared,
        cache: CloudAudioCache = .shared,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared,
        sourceURLOverride: String? = nil,
        cookieOverride: String? = nil,
        kindHintOverride: LibraryRoot.Kind? = nil,
        providerIDOverride: String? = nil,
        onDetailedProgress: @escaping @MainActor @Sendable (ExportProgress) -> Void
    ) async throws -> CloudUpdateSummary {
        try await performUpdateLocalFolder(
            root: root,
            folderURL: folderURL,
            fetcher: fetcher,
            cache: cache,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache,
            sourceURLOverride: sourceURLOverride,
            cookieOverride: cookieOverride,
            kindHintOverride: kindHintOverride,
            providerIDOverride: providerIDOverride,
            onDetailedProgress: onDetailedProgress
        )
    }

    private static func performUpdateLocalFolder(
        root: LibraryRoot,
        folderURL: URL,
        fetcher: any CloudPlaylistFetching,
        cache: CloudAudioCache,
        artworkCache: ArtworkCache,
        thumbnailCache: CloudThumbnailCache,
        sourceURLOverride: String?,
        cookieOverride: String?,
        kindHintOverride: LibraryRoot.Kind?,
        providerIDOverride: String?,
        onDetailedProgress: (@MainActor @Sendable (ExportProgress) -> Void)?
    ) async throws -> CloudUpdateSummary {
        try Task.checkCancellation()
        let existingManifest = loadManifest(in: folderURL)
        let explicitSource = (sourceURLOverride ?? root.sourceURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSource: String
        if let explicitSource, !explicitSource.isEmpty {
            rawSource = explicitSource
        } else {
            rawSource = (existingManifest?.sourceURL ?? root.remoteID ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !rawSource.isEmpty else {
            throw CloudSourceError.invalidURL
        }
        let effectiveCookie = cookieOverride ?? root.cookie
        let kindHint = kindHintOverride ?? root.effectiveCloudKind ?? existingManifest?.cloudKind
        let providerHint = providerIDOverride ?? root.effectiveProviderID ?? existingManifest?.resolvedProviderID
        let fetched: CloudPlaylistResult
        if let providerFetcher = fetcher as? any CloudProviderPlaylistFetching {
            fetched = try await providerFetcher.fetchPlaylist(
                sourceURL: rawSource,
                cookie: effectiveCookie,
                kindHint: kindHint,
                providerIDHint: providerHint
            )
        } else {
            fetched = try await fetcher.fetchPlaylist(sourceURL: rawSource, cookie: effectiveCookie, kindHint: kindHint)
        }
        try Task.checkCancellation()

        let registry = (fetcher as? LiveCloudService)?.registry ?? CloudProviderRegistry.shared
        let resolvedProviderID = fetched.providerID ?? providerHint ?? fetched.kind.builtInProviderID
        let resolvedProvider = registry.provider(forID: resolvedProviderID)

        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        var trackedMap = existingManifest?.tracks ?? [:]
        var cloudLookupRoot = root
        cloudLookupRoot.kind = fetched.kind
        cloudLookupRoot.providerID = resolvedProviderID
        cloudLookupRoot.linkedProviderID = resolvedProviderID
        cloudLookupRoot.sourceURL = rawSource
        cloudLookupRoot.remoteID = fetched.remoteID
        cloudLookupRoot.cookie = effectiveCookie
        cloudLookupRoot.streamQualityID = root.streamQualityID ?? existingManifest?.streamQualityID
        cloudLookupRoot.downloadQualityID = root.downloadQualityID ?? existingManifest?.downloadQualityID

        let now = Date()
        let sourceSlug = resolvedProvider?.trackCloudSource
            ?? fetched.kind.cloudSourceSlug
            ?? resolvedProviderID
            ?? "cloud"
        let preserveSubfolders = shouldPreserveSubfolders(
            root: cloudLookupRoot,
            relativePaths: fetched.tracks.map(\.relativePath),
            cloudSource: sourceSlug
        )
        let incomingOrigin: TrackMetadataOrigin = (resolvedProvider?.metadataMode == .fileEmbedded || fetched.kind == .cloudGoogleDrive)
            ? .filenameFallback
            : .providerListing
        let total = fetched.tracks.count
        var addedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var errors: [String] = []

        for (index, item) in fetched.tracks.enumerated() {
            try Task.checkCancellation()
            await onDetailedProgress?(ExportProgress(
                completedTracks: index,
                totalTracks: total,
                currentTrackTitle: item.title,
                bytesDownloaded: 0,
                totalBytes: nil,
                bytesPerSecond: 0
            ))

            if let existingName = trackedMap[item.remoteTrackID],
               FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(existingName).path) {
                skippedCount += 1
                continue
            }

            let tempTrack = Track(
                id: Track.makeID(rootID: root.id, relativePath: item.relativePath),
                rootID: root.id,
                relativePath: item.relativePath,
                title: item.title,
                artist: item.artist,
                album: item.album,
                albumArtist: item.artist,
                trackNumber: item.trackNumber,
                discNumber: nil,
                duration: item.duration,
                fileSize: 0,
                modified: now,
                hasEmbeddedLyrics: false,
                dateAdded: now,
                artworkKey: nil,
                cloudSource: sourceSlug,
                remoteTrackID: item.remoteTrackID,
                remoteArtworkURL: item.artworkURL,
                metadataOrigin: incomingOrigin,
                remoteFileSize: item.remoteFileSize
            )

            do {
                let logicalFolder = logicalRelativeFolder(
                    for: item.relativePath,
                    cloudSource: sourceSlug,
                    rootKind: fetched.kind
                )
                let (targetFolder, relPrefix): (URL, String)
                if preserveSubfolders && !logicalFolder.isEmpty {
                    (targetFolder, relPrefix) = sanitizedRelativeSubfolderURL(for: logicalFolder, under: folderURL)
                } else {
                    (targetFolder, relPrefix) = (folderURL, "")
                }
                let targetURL = try await exportTrack(
                    tempTrack,
                    root: cloudLookupRoot,
                    toFolder: targetFolder,
                    cache: cache,
                    artworkCache: artworkCache,
                    thumbnailCache: thumbnailCache,
                    onProgress: onDetailedProgress.map { callback in
                        { @MainActor dlProgress in
                            callback(ExportProgress(
                                completedTracks: index,
                                totalTracks: total,
                                currentTrackTitle: item.title,
                                bytesDownloaded: dlProgress.bytesDownloaded,
                                totalBytes: dlProgress.totalBytes,
                                bytesPerSecond: dlProgress.bytesPerSecond
                            ))
                        }
                    }
                )
                trackedMap[item.remoteTrackID] = relPrefix + targetURL.lastPathComponent
                addedCount += 1
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failedCount += 1
                errors.append("\(item.title): \(error.localizedDescription)")
            }
        }
        await onDetailedProgress?(ExportProgress(
            completedTracks: total,
            totalTracks: total,
            currentTrackTitle: "",
            bytesDownloaded: 0,
            totalBytes: nil,
            bytesPerSecond: 0
        ))

        let updatedManifest = CloudFolderManifest(
            sourceURL: rawSource,
            remoteID: fetched.remoteID,
            cloudKind: fetched.kind,
            lastSyncedEpochMs: Int64(Date().timeIntervalSince1970 * 1000),
            tracks: trackedMap,
            providerID: resolvedProviderID,
            streamQualityID: cloudLookupRoot.streamQualityID,
            downloadQualityID: cloudLookupRoot.downloadQualityID
        )
        try saveManifest(updatedManifest, in: folderURL)

        return CloudUpdateSummary(
            addedCount: addedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            totalRemoteCount: total,
            errors: errors
        )
    }

    /// Resolves cover art in priority order: supplied bytes -> disk ArtworkCache -> remote HTTPS fetch.
    static func resolveArtworkData(
        for track: Track,
        suppliedData: Data? = nil,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared
    ) async -> Data? {
        if let suppliedData, !suppliedData.isEmpty {
            return suppliedData
        }
        if let key = track.artworkKey,
           let cachedDisk = artworkCache.data(forKey: key),
           !cachedDisk.isEmpty {
            return cachedDisk
        }
        if let remoteURL = track.remoteArtworkURL,
           let fetched = await thumbnailCache.loadImageData(from: remoteURL),
           !fetched.isEmpty {
            return fetched
        }
        return nil
    }

    private static func isFileEmbeddedTrack(_ track: Track, root: LibraryRoot?) -> Bool {
        if let rootProviderID = root?.effectiveProviderID,
           let provider = CloudProviderRegistry.shared.provider(forID: rootProviderID) {
            return provider.metadataMode == .fileEmbedded
        }
        if let trackProvider = CloudProviderRegistry.shared.provider(forTrack: track, root: root) {
            return trackProvider.metadataMode == .fileEmbedded
        }
        if track.metadataOrigin == .filenameFallback {
            return true
        }
        return (root?.effectiveCloudKind == .cloudGoogleDrive)
            || (track.cloudSource?.lowercased() == "gdrive")
    }

    private static func logicalRelativeFolder(
        for trackRelativePath: String,
        cloudSource: String?,
        rootKind: LibraryRoot.Kind?
    ) -> String {
        let norm = LibraryRoot.normalizeFolderPath(trackRelativePath)
        guard let slash = norm.lastIndex(of: "/") else { return "" }
        let folder = String(norm[..<slash])
        if folder == "gdrive",
           (cloudSource?.lowercased() == "gdrive" || rootKind == .cloudGoogleDrive) {
            return ""
        }
        return folder
    }

    private static func shouldPreserveSubfolders(
        root: LibraryRoot,
        relativePaths: [String],
        cloudSource: String?
    ) -> Bool {
        let distinctFolders = Set(relativePaths.map {
            logicalRelativeFolder(for: $0, cloudSource: cloudSource, rootKind: root.effectiveCloudKind)
        })
        return distinctFolders.count > 1
    }

    private static func sanitizedRelativeSubfolderURL(
        for folderPath: String,
        under destinationURL: URL
    ) -> (directoryURL: URL, relativeFolderPrefix: String) {
        let segments = folderPath
            .split(separator: "/")
            .map { sanitizeFileName(String($0), fallback: "Folder") }
            .filter { !$0.isEmpty }
        guard !segments.isEmpty else {
            return (destinationURL, "")
        }
        var dir = destinationURL
        for seg in segments {
            dir.appendPathComponent(seg, isDirectory: true)
        }
        return (dir, segments.joined(separator: "/") + "/")
    }

    private static func writeMetadataAndArtwork(
        for track: Track,
        root: LibraryRoot? = nil,
        metadataOverride: TrackMetadataOverride? = nil,
        to targetURL: URL,
        suppliedArtworkData: Data?,
        artworkCache: ArtworkCache,
        thumbnailCache: CloudThumbnailCache
    ) async {
        let isFileEmbedded = isFileEmbeddedTrack(track, root: root)

        if isFileEmbedded {
            let existingMeta = await MetadataReader().read(targetURL)
            let hasEmbeddedTags = existingMeta.title != nil
                || existingMeta.artist != nil
                || existingMeta.album != nil
                || existingMeta.albumArtist != nil
                || existingMeta.genre != nil
            let hasEmbeddedArtwork = existingMeta.artwork.map { !$0.isEmpty } ?? false
            let sanitizedOverride = sanitizedGoogleDriveOverride(metadataOverride)

            if sanitizedOverride == nil && suppliedArtworkData == nil {
                if hasEmbeddedTags || hasEmbeddedArtwork {
                    return
                }
                let fallbackArtwork = await resolveArtworkData(
                    for: track,
                    suppliedData: nil,
                    artworkCache: artworkCache,
                    thumbnailCache: thumbnailCache
                )
                let cleanTitle = existingMeta.title == nil && !track.title.isEmpty ? track.title : nil
                let cleanArtist = existingMeta.artist == nil && track.artist != "Google Drive" && track.artist != "Unknown Artist" && !track.artist.isEmpty ? track.artist : nil
                let cleanAlbum = existingMeta.album == nil && !track.album.isEmpty ? track.album : nil
                let cleanGenre = existingMeta.genre == nil && !track.displayGenre.isEmpty ? track.displayGenre : nil
                if cleanArtist == nil && cleanAlbum == nil && cleanGenre == nil && fallbackArtwork == nil {
                    return
                }
                let payload = AudioTagWriter.Payload(
                    title: cleanTitle,
                    artist: cleanArtist,
                    album: cleanAlbum,
                    genre: cleanGenre,
                    artworkData: fallbackArtwork
                )
                if AudioTagWriter.supportsEmbeddedArtwork(for: targetURL) {
                    let wrote = await AudioTagWriter.write(payload, to: targetURL)
                    if !wrote, let fallbackArtwork {
                        _ = AudioTagWriter.writeArtworkSidecar(fallbackArtwork, alongside: targetURL)
                    }
                } else if let fallbackArtwork {
                    _ = AudioTagWriter.writeArtworkSidecar(fallbackArtwork, alongside: targetURL)
                }
                return
            }

            let overrideArtworkData: Data? = {
                if let suppliedArtworkData, !suppliedArtworkData.isEmpty {
                    return suppliedArtworkData
                }
                if let key = sanitizedOverride?.artworkKey,
                   let data = artworkCache.data(forKey: key),
                   !data.isEmpty {
                    return data
                }
                return nil
            }()
            let resolvedArtwork: Data?
            if let overrideArtworkData {
                resolvedArtwork = overrideArtworkData
            } else if hasEmbeddedArtwork {
                resolvedArtwork = nil
            } else {
                resolvedArtwork = await resolveArtworkData(
                    for: track,
                    suppliedData: nil,
                    artworkCache: artworkCache,
                    thumbnailCache: thumbnailCache
                )
            }

            let titleToWrite = sanitizedOverride?.title
                ?? (existingMeta.title == nil && !track.title.isEmpty ? track.title : nil)
            let artistToWrite = sanitizedOverride?.artist
                ?? (existingMeta.artist == nil && track.artist != "Google Drive" && track.artist != "Unknown Artist" && !track.artist.isEmpty ? track.artist : nil)
            let albumToWrite = sanitizedOverride?.album
                ?? (existingMeta.album == nil && !track.album.isEmpty ? track.album : nil)
            let genreToWrite = sanitizedOverride?.genre
                ?? (existingMeta.genre == nil && !track.displayGenre.isEmpty ? track.displayGenre : nil)
            let albumArtistToWrite = sanitizedOverride?.artist

            if titleToWrite == nil
                && artistToWrite == nil
                && albumToWrite == nil
                && genreToWrite == nil
                && albumArtistToWrite == nil
                && resolvedArtwork == nil {
                return
            }

            let payload = AudioTagWriter.Payload(
                title: titleToWrite,
                artist: artistToWrite,
                album: albumToWrite,
                genre: genreToWrite,
                artworkData: resolvedArtwork,
                albumArtist: albumArtistToWrite
            )
            if AudioTagWriter.supportsEmbeddedArtwork(for: targetURL) {
                let wrote = await AudioTagWriter.write(payload, to: targetURL)
                if !wrote, let resolvedArtwork {
                    _ = AudioTagWriter.writeArtworkSidecar(resolvedArtwork, alongside: targetURL)
                }
            } else if let resolvedArtwork {
                _ = AudioTagWriter.writeArtworkSidecar(resolvedArtwork, alongside: targetURL)
            }
            return
        }

        let resolvedArtwork = await resolveArtworkData(
            for: track,
            suppliedData: suppliedArtworkData,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache
        )
        let payload = AudioTagWriter.Payload(
            title: track.title,
            artist: track.artist,
            album: track.album,
            genre: track.displayGenre,
            artworkData: resolvedArtwork
        )
        if AudioTagWriter.supportsEmbeddedArtwork(for: targetURL) {
            let wrote = await AudioTagWriter.write(payload, to: targetURL)
            if !wrote, let resolvedArtwork {
                _ = AudioTagWriter.writeArtworkSidecar(resolvedArtwork, alongside: targetURL)
            }
        } else if let resolvedArtwork {
            _ = AudioTagWriter.writeArtworkSidecar(resolvedArtwork, alongside: targetURL)
        }
    }

    private static func sanitizedGoogleDriveOverride(_ override: TrackMetadataOverride?) -> TrackMetadataOverride? {
        guard var ov = override else { return nil }
        if ov.artist == "Google Drive" {
            ov.artist = nil
        }
        return ov.isEmpty ? nil : ov
    }

    /// Downloads/reuses cached audio for a single cloud `track` and copies it into `folderURL`.
    @discardableResult
    static func exportTrack(
        _ track: Track,
        root: LibraryRoot?,
        toFolder folderURL: URL,
        cache: CloudAudioCache = .shared,
        artworkData: Data? = nil,
        artworkCache: ArtworkCache = .shared,
        thumbnailCache: CloudThumbnailCache = .shared,
        qualityID: String? = nil,
        metadataOverride: TrackMetadataOverride? = nil,
        onProgress: (@MainActor @Sendable (CloudDownloadProgress) -> Void)? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let cachedURL = try await cache.resolveAndCache(
            track: track,
            root: root,
            purpose: .download,
            qualityID: qualityID ?? root?.downloadQualityID,
            onProgress: onProgress.map { callback in
                { progress in
                    Task { @MainActor in
                        callback(progress)
                    }
                }
            }
        )
        try Task.checkCancellation()
        let ext = cachedURL.pathExtension.isEmpty ? "m4a" : cachedURL.pathExtension
        let targetURL = uniqueFileURL(in: folderURL, baseName: track.title, fileExtension: ext)
        try FileManager.default.copyItem(at: cachedURL, to: targetURL)

        await writeMetadataAndArtwork(
            for: track,
            root: root,
            metadataOverride: metadataOverride,
            to: targetURL,
            suppliedArtworkData: artworkData,
            artworkCache: artworkCache,
            thumbnailCache: thumbnailCache
        )
        return targetURL
    }
}

/// Request carrier so context menu items can trigger single-track cloud export after closing.
@MainActor @Observable
final class CloudExportPrompt {
    struct Request {
        let track: Track
        let root: LibraryRoot?
        var metadataOverride: TrackMetadataOverride? = nil
        var artworkCache: ArtworkCache = .shared
        let onSaved: @MainActor (URL) async -> Void
    }

    var request: Request?
}

/// Hosts single-song cloud folder picker, background download submission, and completion alerts.
/// Kept free of store `@Environment` dependencies so evaluating it at a Mac sheet root is always safe.
struct CloudExportHostModifier: ViewModifier {
    @Environment(\.downloadManager) private var downloadManager
    @State private var prompt = CloudExportPrompt()
    @State private var showQualityPicker = false
    @State private var showFolderPicker = false
    @State private var pendingRequest: CloudExportPrompt.Request?
    @State private var pendingQualityOptions: [CloudQualityOption] = []
    @State private var selectedQualityID: String?
    @State private var alertTitle = ""
    @State private var alertMessage: String?

    func body(content: Content) -> some View {
        content
            .environment(prompt)
            .onChange(of: prompt.request != nil) { _, hasRequest in
                guard hasRequest, let req = prompt.request else { return }
                pendingRequest = req
                prompt.request = nil
                selectedQualityID = nil
                let providerID = CloudProviderRegistry.providerID(for: req.track, root: req.root)
                let qualities = CloudProviderRegistry.shared.provider(forID: providerID)?.availableQualities ?? []
                if qualities.count > 1 {
                    pendingQualityOptions = qualities
                    showQualityPicker = true
                } else {
                    pendingQualityOptions = []
                    showFolderPicker = true
                }
            }
            .confirmationDialog(
                L10n.tr("Download Quality"),
                isPresented: $showQualityPicker,
                titleVisibility: .visible
            ) {
                ForEach(pendingQualityOptions) { option in
                    Button(option.label) {
                        selectedQualityID = option.id
                        showFolderPicker = true
                    }
                }
                Button(L10n.tr("Cancel"), role: .cancel) {
                    pendingRequest = nil
                    pendingQualityOptions = []
                    selectedQualityID = nil
                }
            } message: {
                if let title = pendingRequest?.track.title {
                    Text(title)
                }
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder]) { result in
                guard let req = pendingRequest else { return }
                let chosenQuality = selectedQualityID
                pendingRequest = nil
                pendingQualityOptions = []
                selectedQualityID = nil
                switch result {
                case .failure(let error):
                    alertTitle = L10n.tr("Couldn’t Save Song")
                    alertMessage = error.localizedDescription
                case .success(let folderURL):
                    startSingleExport(req, to: folderURL, qualityID: chosenQuality)
                }
            }
            .alert(
                alertTitle,
                isPresented: Binding(
                    get: { alertMessage != nil },
                    set: { if !$0 { alertMessage = nil } }
                )
            ) {
                Button(L10n.tr("OK"), role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
    }

    private func startSingleExport(_ req: CloudExportPrompt.Request, to folderURL: URL, qualityID: String?) {
        let job = downloadManager.startSingleTrackExport(
            track: req.track,
            root: req.root,
            folderURL: folderURL,
            qualityID: qualityID,
            metadataOverride: req.metadataOverride,
            artworkCache: req.artworkCache,
            onSaved: req.onSaved
        )
        Task { @MainActor in
            while job.state == .running {
                try? await Task.sleep(for: .milliseconds(150))
            }
            switch job.state {
            case .completed:
                alertTitle = L10n.tr("Saved Song")
                alertMessage = job.summaryMessage
            case .failed(let message):
                alertTitle = L10n.tr("Couldn’t Save Song")
                alertMessage = message
            case .cancelled, .running:
                break
            }
        }
    }
}
