import AVFoundation

struct TrackMetadata: Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var trackNumber: Int?
    var discNumber: Int?
    var duration: TimeInterval
    var artwork: Data?
    var lyrics: String?
}

/// Thread-safe directory cache mapping each scanned directory to `<stem> -> <artwork URL>`,
/// so scanning a folder with many tracks reads the directory listing only once.
final class SiblingArtworkCache: @unchecked Sendable {
    private static let extensionPriority: [String: Int] = [
        "jpg": 0,
        "jpeg": 1,
        "png": 2,
        "webp": 3,
    ]

    private let lock = NSLock()
    private var entriesByDirectory: [URL: [String: URL]] = [:]
    private var _directoryScanCount = 0

    var directoryScanCount: Int {
        lock.withLock { _directoryScanCount }
    }

    func artworkURL(for audioURL: URL) -> URL? {
        let dir = audioURL.deletingLastPathComponent().standardizedFileURL
        let stem = audioURL.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }

        if let cached = lock.withLock({ entriesByDirectory[dir] }) {
            return cached[stem]
        }

        let scanned = Self.scanDirectory(dir)
        let resolved = lock.withLock { () -> [String: URL] in
            if let existing = entriesByDirectory[dir] {
                return existing
            }
            _directoryScanCount += 1
            entriesByDirectory[dir] = scanned
            return scanned
        }
        return resolved[stem]
    }

    private static func scanDirectory(_ dir: URL) -> [String: URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }
        var bestByStem: [String: (priority: Int, url: URL)] = [:]
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            guard let priority = extensionPriority[ext] else { continue }
            let stem = entry.deletingPathExtension().lastPathComponent
            guard !stem.isEmpty else { continue }
            if let existing = bestByStem[stem], existing.priority <= priority {
                continue
            }
            bestByStem[stem] = (priority, entry)
        }
        return bestByStem.mapValues(\.url)
    }
}

protocol MetadataReading: Sendable {
    func read(_ url: URL) async -> TrackMetadata
    func read(_ url: URL, siblingCache: SiblingArtworkCache?) async -> TrackMetadata
}

extension MetadataReading {
    func read(_ url: URL, siblingCache: SiblingArtworkCache?) async -> TrackMetadata {
        await read(url)
    }
}

/// Reads tags with AVFoundation (ID3, iTunes/MP4 atoms) and `AudioHeaderParser`
/// (container-header-first for FLAC/OGG/OPUS and fallback for AVFoundation formats).
struct MetadataReader: MetadataReading {
    private static let containerHeaderFirstExtensions: Set<String> = ["flac", "ogg", "opus"]

    func read(_ url: URL) async -> TrackMetadata {
        await read(url, siblingCache: nil)
    }

    func read(_ url: URL, siblingCache: SiblingArtworkCache?) async -> TrackMetadata {
        let ext = url.pathExtension.lowercased()
        var result: TrackMetadata

        if Self.containerHeaderFirstExtensions.contains(ext) {
            result = await AudioHeaderParser.parse(url: url)
            if result.duration <= 0 {
                let asset = AVURLAsset(url: url)
                if let duration = try? await asset.load(.duration) {
                    let seconds = CMTimeGetSeconds(duration)
                    if seconds.isFinite, seconds > 0 {
                        result.duration = seconds
                    }
                }
            }
        } else {
            result = await Self.readWithAVFoundation(url: url)
            if result.duration <= 0 || (result.title == nil && result.artist == nil && result.album == nil) {
                let parsed = await AudioHeaderParser.parse(url: url)
                result.title = result.title ?? parsed.title
                result.artist = result.artist ?? parsed.artist
                result.album = result.album ?? parsed.album
                result.albumArtist = result.albumArtist ?? parsed.albumArtist
                result.genre = result.genre ?? parsed.genre
                result.trackNumber = result.trackNumber ?? parsed.trackNumber
                result.discNumber = result.discNumber ?? parsed.discNumber
                if result.duration <= 0, parsed.duration > 0 {
                    result.duration = parsed.duration
                }
                result.artwork = result.artwork ?? parsed.artwork
                result.lyrics = result.lyrics ?? parsed.lyrics
            }
        }

        if result.artwork == nil {
            result.artwork = Self.loadSiblingArtwork(for: url, siblingCache: siblingCache)
        }
        return result
    }

    private static func readWithAVFoundation(url: URL) async -> TrackMetadata {
        let asset = AVURLAsset(url: url)
        var result = TrackMetadata(duration: 0)
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > 0 { result.duration = seconds }
        }

        let common = (try? await asset.load(.commonMetadata)) ?? []
        func commonString(_ id: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: id).first else { return nil }
            return Self.clean(try? await item.load(.stringValue))
        }
        result.title = await commonString(.commonIdentifierTitle)
        result.artist = await commonString(.commonIdentifierArtist)
        result.album = await commonString(.commonIdentifierAlbumName)
        if let item = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork).first {
            result.artwork = try? await item.load(.dataValue)
        }

        for item in (try? await asset.load(.metadata)) ?? [] {
            let name = ((item.key as? String) ?? item.identifier?.rawValue.components(separatedBy: "/").last ?? "").uppercased()
            switch (item.identifier, name) {
            case (.id3MetadataTrackNumber?, _), (.iTunesMetadataTrackNumber?, _), (_, "TRACKNUMBER"):
                if result.trackNumber == nil { result.trackNumber = await Self.number(item) }
            case (.id3MetadataPartOfASet?, _), (.iTunesMetadataDiscNumber?, _), (_, "DISCNUMBER"):
                if result.discNumber == nil { result.discNumber = await Self.number(item) }
            case (.id3MetadataBand?, _), (.iTunesMetadataAlbumArtist?, _), (_, "ALBUMARTIST"), (_, "ALBUM ARTIST"):
                if result.albumArtist == nil { result.albumArtist = Self.clean(try? await item.load(.stringValue)) }
            case (.id3MetadataUnsynchronizedLyric?, _), (.iTunesMetadataLyrics?, _), (_, "LYRICS"), (_, "UNSYNCEDLYRICS"):
                if result.lyrics == nil { result.lyrics = Self.clean(try? await item.load(.stringValue)) }
            case (.id3MetadataContentType?, _), (.iTunesMetadataUserGenre?, _), (.quickTimeMetadataGenre?, _), (_, "GENRE"), (_, "TCON"), (_, "©GEN"):
                if result.genre == nil {
                    result.genre = Self.cleanGenre(try? await item.load(.stringValue))
                }
            default:
                break
            }
        }
        if result.genre == nil {
            result.genre = await commonString(.commonIdentifierType).flatMap { Self.cleanGenre($0) }
        }
        if result.lyrics == nil { result.lyrics = Self.clean(try? await asset.load(.lyrics)) }
        return result
    }

    private static let siblingArtworkExtensions = ["jpg", "jpeg", "png", "webp"]

    /// Loads `<stem>.jpg` / `<stem>.jpeg` / `<stem>.png` / `<stem>.webp` next to an audio file when embedded art is absent.
    static func loadSiblingArtwork(for audioURL: URL, siblingCache: SiblingArtworkCache? = nil) -> Data? {
        if let siblingCache {
            guard let artURL = siblingCache.artworkURL(for: audioURL),
                  let data = try? Data(contentsOf: artURL),
                  !data.isEmpty else {
                return nil
            }
            return data
        }

        let dir = audioURL.deletingLastPathComponent()
        let stem = audioURL.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return nil }
        let fm = FileManager.default
        for ext in siblingArtworkExtensions {
            let candidate = dir.appendingPathComponent("\(stem).\(ext)")
            if fm.fileExists(atPath: candidate.path),
               let data = try? Data(contentsOf: candidate),
               !data.isEmpty {
                return data
            }
        }
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return nil
        }
        for entry in entries {
            let ext = entry.pathExtension.lowercased()
            guard siblingArtworkExtensions.contains(ext) else { continue }
            if entry.deletingPathExtension().lastPathComponent == stem,
               let data = try? Data(contentsOf: entry),
               !data.isEmpty {
                return data
            }
        }
        return nil
    }

    private static func cleanGenre(_ value: String??) -> String? {
        guard var text = clean(value) else { return nil }
        if text.hasPrefix("("), let close = text.firstIndex(of: ")") {
            let inside = text[text.index(after: text.startIndex)..<close]
            if !inside.isEmpty, inside.allSatisfy(\.isNumber) {
                let after = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    text = after
                }
            }
        }
        return text
    }

    private static func clean(_ value: String??) -> String? {
        guard let text = (value ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Track/disc numbers come as "3", "3/12", a number, or the MP4 binary form (bytes 2-3 big-endian).
    private static func number(_ item: AVMetadataItem) async -> Int? {
        if let text = try? await item.load(.stringValue) {
            let digits = text.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }
            if let value = Int(digits), value > 0 { return value }
        }
        if let value = try? await item.load(.numberValue), value.intValue > 0 { return value.intValue }
        if let data = try? await item.load(.dataValue), data.count >= 4 {
            let bytes = [UInt8](data)
            let value = Int(bytes[2]) << 8 | Int(bytes[3])
            if value > 0 { return value }
        }
        return nil
    }
}
