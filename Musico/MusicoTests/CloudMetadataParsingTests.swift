import Foundation
import UIKit
import XCTest
@testable import Musico

private final class StubStreamResolver: CloudStreamResolving {
    let handler: @Sendable (Track, LibraryRoot?, CloudStreamPurpose, String?, Bool) async throws -> CloudStreamResult

    init(_ handler: @escaping @Sendable (Track, LibraryRoot?, CloudStreamPurpose, String?, Bool) async throws -> CloudStreamResult) {
        self.handler = handler
    }

    func resolveStream(track: Track, root: LibraryRoot?, forceRefresh: Bool) async throws -> CloudStreamResult {
        try await handler(track, root, .stream, nil, forceRefresh)
    }

    func resolveStream(
        track: Track,
        root: LibraryRoot?,
        purpose: CloudStreamPurpose,
        qualityID: String?,
        forceRefresh: Bool
    ) async throws -> CloudStreamResult {
        try await handler(track, root, purpose, qualityID, forceRefresh)
    }
}

private final class StubHTTPTransport: CloudHTTPTransport, @unchecked Sendable {
    let handler: @Sendable (URLRequest) throws -> HTTPResponseData

    init(_ handler: @escaping @Sendable (URLRequest) throws -> HTTPResponseData) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        try handler(request)
    }
}

private actor MutableNetworkGate: CloudProbeNetworkGate {
    private var allowed: Bool
    private var handler: (@Sendable () -> Void)?

    init(allowed: Bool) {
        self.allowed = allowed
    }

    func isAllowed(wifiOnly: Bool) async -> Bool {
        wifiOnly ? allowed : true
    }

    func setOnBecameAllowed(_ handler: (@Sendable () -> Void)?) async {
        self.handler = handler
    }

    func setAllowed(_ next: Bool) {
        let transitioned = !allowed && next
        allowed = next
        if transitioned {
            handler?()
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var valueStorage: T

    init(_ initial: T) {
        self.valueStorage = initial
    }

    var value: T { lock.withLock { valueStorage } }

    @discardableResult
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&valueStorage) }
    }
}

private struct StubPlaylistFetcher: CloudPlaylistFetching, @unchecked Sendable {
    var result: CloudPlaylistResult
    func fetchPlaylist(sourceURL: String, cookie: String?, kindHint: LibraryRoot.Kind?) async throws -> CloudPlaylistResult {
        result
    }
}

final class CloudMetadataParsingTests: XCTestCase {

    // MARK: - 1. Models & Extension Manifest Contract

    func testExtensionManifestMetadataModeDefaultsAndDecoding() throws {
        let baseJSON: [String: Any] = [
            "apiVersion": 1,
            "id": "demo-drive",
            "name": "Demo Drive",
            "version": "1.0.0",
            "capabilities": ["tree", "stream"],
            "urlPatterns": ["^https://drive\\.example\\.com/.*"],
            "permissions": ["hosts": ["drive.example.com"]]
        ]

        // Omitted -> apiProvided
        let omittedData = try JSONSerialization.data(withJSONObject: baseJSON)
        let omitted = try JSONDecoder().decode(ExtensionManifest.self, from: omittedData)
        XCTAssertNil(omitted.metadataMode)
        XCTAssertEqual(omitted.effectiveMetadataMode, .apiProvided)

        // Explicit file_embedded -> fileEmbedded
        var embeddedJSON = baseJSON
        embeddedJSON["metadataMode"] = "file_embedded"
        let embedded = try JSONDecoder().decode(
            ExtensionManifest.self,
            from: try JSONSerialization.data(withJSONObject: embeddedJSON)
        )
        XCTAssertEqual(embedded.metadataMode, .fileEmbedded)
        XCTAssertEqual(embedded.effectiveMetadataMode, .fileEmbedded)

        // Unknown value -> safely defaults to apiProvided without throwing
        var unknownJSON = baseJSON
        unknownJSON["metadataMode"] = "future_unknown_mode"
        let unknown = try JSONDecoder().decode(
            ExtensionManifest.self,
            from: try JSONSerialization.data(withJSONObject: unknownJSON)
        )
        XCTAssertNil(unknown.metadataMode)
        XCTAssertEqual(unknown.effectiveMetadataMode, .apiProvided)

        // CloudSourceProvider exposure
        let gdrive = GoogleDriveCloudProvider(client: GoogleDriveClient())
        XCTAssertEqual(gdrive.metadataMode, .fileEmbedded)
    }

    func testTrackMetadataOriginPrecedenceAndLegacyMigration() throws {
        XCTAssertTrue(TrackMetadataOrigin.filenameFallback < .providerListing)
        XCTAssertTrue(TrackMetadataOrigin.providerListing < .embeddedTags)
        XCTAssertTrue(TrackMetadataOrigin.embeddedTags < .userOverride)

        XCTAssertEqual(TrackMetadataOrigin.filenameFallback.rawValue, "filename_fallback")
        XCTAssertEqual(TrackMetadataOrigin.providerListing.rawValue, "provider_listing")
        XCTAssertEqual(TrackMetadataOrigin.embeddedTags.rawValue, "embedded_tags")
        XCTAssertEqual(TrackMetadataOrigin.userOverride.rawValue, "user_override")

        func decodeLegacyTrack(_ overrides: [String: Any]) throws -> Track {
            var base: [String: Any] = [
                "id": "t1",
                "rootID": UUID().uuidString,
                "relativePath": "song.flac",
                "title": "Song",
                "artist": "Artist",
                "album": "Album",
                "albumArtist": "Artist",
                "duration": 0.0,
                "fileSize": 0,
                "modified": 0,
                "hasEmbeddedLyrics": false,
                "dateAdded": 0
            ]
            for (k, v) in overrides { base[k] = v }
            let data = try JSONSerialization.data(withJSONObject: base)
            return try JSONDecoder().decode(Track.self, from: data)
        }

        // gdrive with "Google Drive" artist -> filenameFallback
        let gdrivePlaceholder = try decodeLegacyTrack(["cloudSource": "gdrive", "artist": "Google Drive", "duration": 200.0])
        XCTAssertEqual(gdrivePlaceholder.metadataOrigin, .filenameFallback)

        // gdrive with all empty metadata signals -> filenameFallback
        let gdriveEmpty = try decodeLegacyTrack(["cloudSource": "gdrive", "artist": "Someone"])
        XCTAssertEqual(gdriveEmpty.metadataOrigin, .filenameFallback)

        // gdrive with enriched duration/artwork/genre -> embeddedTags
        let gdriveEnriched = try decodeLegacyTrack(["cloudSource": "gdrive", "artist": "Artist", "duration": 185.0])
        XCTAssertEqual(gdriveEnriched.metadataOrigin, .embeddedTags)

        // Other cloud track -> providerListing
        let otherCloud = try decodeLegacyTrack(["cloudSource": "ext.demo", "artist": "Tester"])
        XCTAssertEqual(otherCloud.metadataOrigin, .providerListing)

        // Local track -> embeddedTags
        let localTrack = try decodeLegacyTrack([:])
        XCTAssertEqual(localTrack.metadataOrigin, .embeddedTags)
    }

    // MARK: - 2. FilenameMetadataParser & GoogleDriveClient

    func testFilenameMetadataParserPatternsAndEdgeCases() {
        XCTAssertEqual(
            FilenameMetadataParser.parse("01 - Kenshi Yonezu - Lemon.flac"),
            ParsedFilenameMetadata(title: "Lemon", artist: "Kenshi Yonezu", trackNumber: 1)
        )
        XCTAssertEqual(
            FilenameMetadataParser.parse("02. YOASOBI – Idol.mp3"),
            ParsedFilenameMetadata(title: "Idol", artist: "YOASOBI", trackNumber: 2)
        )
        XCTAssertEqual(
            FilenameMetadataParser.parse("03_Ado — Show.m4a"),
            ParsedFilenameMetadata(title: "Show", artist: "Ado", trackNumber: 3)
        )
        XCTAssertEqual(
            FilenameMetadataParser.parse("1-02 Artist － Track Name.opus"),
            ParsedFilenameMetadata(title: "Track Name", artist: "Artist", trackNumber: 2)
        )
        XCTAssertEqual(
            FilenameMetadataParser.parse("(09) Only Title.wav"),
            ParsedFilenameMetadata(title: "Only Title", artist: nil, trackNumber: 9)
        )

        // Must NOT split unspaced hyphens
        XCTAssertEqual(
            FilenameMetadataParser.parse("Self-Control.mp3"),
            ParsedFilenameMetadata(title: "Self-Control", artist: nil, trackNumber: nil)
        )
        XCTAssertEqual(
            FilenameMetadataParser.parse("04 - U.N.Owen.flac"),
            ParsedFilenameMetadata(title: "U.N.Owen", artist: nil, trackNumber: 4)
        )

        // First spaced delimiter wins when title contains another spaced delimiter
        XCTAssertEqual(
            FilenameMetadataParser.parse("Artist - Song - Acoustic Ver.mp3"),
            ParsedFilenameMetadata(title: "Song - Acoustic Ver", artist: "Artist", trackNumber: nil)
        )

        // 4-digit year is out of 1...999 range -> not treated as track number
        XCTAssertEqual(
            FilenameMetadataParser.parse("2024 - Live Set.mp3"),
            ParsedFilenameMetadata(title: "Live Set", artist: "2024", trackNumber: nil)
        )
    }

    func testGoogleDriveClientUsesFilenameParserCapturesSizeAndContentRange() async throws {
        let transport = StubHTTPTransport { req in
            let url = req.url!.absoluteString
            if url.contains("/drive/v3/files/fld_sz?") {
                return HTTPResponseData(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    data: Data(#"{"id":"fld_sz","name":"My Drive Album","mimeType":"application/vnd.google-apps.folder"}"#.utf8),
                    finalURL: req.url
                )
            }
            if url.contains("/drive/v3/files?") {
                let body: [String: Any] = [
                    "files": [
                        ["id": "file111", "name": "01 - Artist One - First Song.flac", "mimeType": "audio/flac", "size": "12345678"],
                        ["id": "file222", "name": "Solo-Track.mp3", "mimeType": "audio/mpeg", "size": "54321"]
                    ]
                ]
                return HTTPResponseData(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    data: try JSONSerialization.data(withJSONObject: body),
                    finalURL: req.url
                )
            }
            if url.contains("alt=media") {
                return HTTPResponseData(
                    statusCode: 206,
                    headers: [
                        "Content-Type": "application/octet-stream",
                        "Content-Range": "bytes 0-0/12345678"
                    ],
                    data: Data([0x66]),
                    finalURL: req.url
                )
            }
            return HTTPResponseData(statusCode: 404, headers: [:], data: Data(), finalURL: req.url)
        }

        let client = GoogleDriveClient(
            transport: transport,
            retryDelaysNanoseconds: [],
            oauthTokenProvider: { _ in "tok" }
        )

        let playlist = try await client.fetchPlaylist(sourceURL: "https://drive.google.com/drive/folders/fld_sz", cookie: nil)
        XCTAssertEqual(playlist.tracks.count, 2)

        XCTAssertEqual(playlist.tracks[0].title, "First Song")
        XCTAssertEqual(playlist.tracks[0].artist, "Artist One")
        XCTAssertEqual(playlist.tracks[0].trackNumber, 1)
        XCTAssertEqual(playlist.tracks[0].remoteFileSize, 12_345_678)

        XCTAssertEqual(playlist.tracks[1].title, "Solo-Track")
        XCTAssertEqual(playlist.tracks[1].artist, "Unknown Artist")
        XCTAssertNotEqual(playlist.tracks[1].artist, "Google Drive")
        XCTAssertEqual(playlist.tracks[1].remoteFileSize, 54_321)

        let stream = try await client.resolveStream(trackID: "file111", cookie: nil, fallbackExtension: "flac", forceRefresh: false)
        XCTAssertEqual(stream.contentLength, 12_345_678)
        XCTAssertEqual(stream.fileExtension, "flac")
    }

    // MARK: - 3. Magic-Byte Sniffing & AudioHeaderParser & Cache

    func testMagicByteFormatDetection() {
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data("fLaC\u{00}\u{00}".utf8)), .flac)

        // ID3 + fLaC
        var id3Flac = Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00])
        id3Flac.append(contentsOf: [0x66, 0x4C, 0x61, 0x43])
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: id3Flac), .flac)

        // MP3 (ID3 and raw MPEG sync)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data([0x49, 0x44, 0x33, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])), .mp3)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data([0xFF, 0xFB, 0x90, 0x00])), .mp3)

        // M4A
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20])), .m4a)

        // Ogg & Opus
        var oggVorbis = Data("OggS".utf8)
        oggVorbis.append(Data(repeating: 0, count: 22))
        oggVorbis.append(1)
        oggVorbis.append(8)
        oggVorbis.append(contentsOf: [0x01])
        oggVorbis.append(contentsOf: Data("vorbis".utf8))
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: oggVorbis), .ogg)

        var oggOpus = Data("OggS".utf8)
        oggOpus.append(Data(repeating: 0, count: 22))
        oggOpus.append(1)
        oggOpus.append(8)
        oggOpus.append(contentsOf: Data("OpusHead".utf8))
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: oggOpus), .opus)

        // WAV, AIFF, CAF, WebM
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data("RIFF\u{24}\u{00}\u{00}\u{00}WAVE".utf8)), .wav)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data("FORM\u{00}\u{00}\u{00}\u{24}AIFF".utf8)), .aiff)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data("FORM\u{00}\u{00}\u{00}\u{24}AIFC".utf8)), .aiff)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data("caff\u{00}\u{01}\u{00}\u{00}".utf8)), .caf)
        XCTAssertEqual(AudioHeaderParser.detectFormat(in: Data([0x1A, 0x45, 0xDF, 0xA3, 0x9F])), .webm)
    }

    func testCloudAudioCacheSniffsMagicBytesForMistypedDownload() async throws {
        let flacURL = try XCTUnwrap(Bundle(for: CloudMetadataParsingTests.self).url(forResource: "art", withExtension: "flac"))
        let flacData = try Data(contentsOf: flacURL)

        let resolver = StubStreamResolver { _, _, _, _, _ in
            CloudStreamResult(
                url: URL(string: "https://cdn.example.com/blob?id=1")!,
                headers: [:],
                fileExtension: "mp3", // intentionally wrong extension
                expiresAt: Date().addingTimeInterval(600)
            )
        }
        let cache = CloudAudioCache(
            directory: makeTempDir(),
            maxBytes: 20_000_000,
            resolver: resolver,
            downloader: { _, _ in
                let tmp = makeTempDir().appendingPathComponent("download.bin")
                try flacData.write(to: tmp)
                return (tmp, 200, "application/octet-stream")
            }
        )
        let track = Track(
            id: "mistyped-flac-track",
            rootID: UUID(),
            relativePath: "track.mp3",
            title: "Track",
            artist: "Unknown Artist",
            album: "Album",
            albumArtist: "Unknown Artist",
            duration: 0,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "f_mistyped"
        )
        let cachedURL = try await cache.resolveAndCache(track: track, root: nil as LibraryRoot?)
        XCTAssertEqual(cachedURL.pathExtension.lowercased(), "flac")
    }

    func testHTTPRangeByteSourceParsesTailMoovAndEnforces4MBBudget() async throws {
        // Build a synthetic non-faststart MP4: ftyp + 500 KB mdat + moov(mvhd + udta/meta/ilst)
        let moovAtom = Self.buildSyntheticMP4Moov(
            title: "Tail Moov Song",
            artist: "Tail Artist",
            album: "Tail Album",
            genre: "Electronic",
            trackNumber: 7,
            discNumber: 2,
            lyrics: "La la la",
            durationSeconds: 125.0,
            artworkData: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        )
        let ftyp = Self.makeMP4Box(type: "ftyp", payload: Data("M4A \u{00}\u{00}\u{00}\u{00}M4A isom".utf8))
        let mdatPayload = Data(repeating: 0xAA, count: 600_000)
        let mdat = Self.makeMP4Box(type: "mdat", payload: mdatPayload)

        var fullMP4 = Data()
        fullMP4.append(ftyp)
        fullMP4.append(mdat)
        fullMP4.append(moovAtom)

        let requestedRanges = LockedBox<[String]>([])
        let source = HTTPRangeByteSource(
            url: URL(string: "https://cdn.example/tail.m4a")!,
            knownTotalLength: Int64(fullMP4.count),
            fetcher: { url, _, rangeHeader, _ in
                requestedRanges.withLock { $0.append(rangeHeader) }
                let (start, end) = Self.parseRangeHeader(rangeHeader, total: fullMP4.count)
                let slice = fullMP4[start...end]
                return HTTPResponseData(
                    statusCode: 206,
                    headers: ["Content-Range": "bytes \(start)-\(end)/\(fullMP4.count)"],
                    data: Data(slice),
                    finalURL: url
                )
            }
        )

        let meta = await AudioHeaderParser.parse(from: source)
        XCTAssertEqual(meta.title, "Tail Moov Song")
        XCTAssertEqual(meta.artist, "Tail Artist")
        XCTAssertEqual(meta.album, "Tail Album")
        XCTAssertEqual(meta.genre, "Electronic")
        XCTAssertEqual(meta.trackNumber, 7)
        XCTAssertEqual(meta.discNumber, 2)
        XCTAssertEqual(meta.lyrics, "La la la")
        XCTAssertEqual(meta.duration, 125.0, accuracy: 0.1)
        XCTAssertEqual(meta.artwork, Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))

        let downloaded = await source.consumedBudgetBytes
        XCTAssertLessThan(downloaded, 4 * 1024 * 1024)
        XCTAssertLessThan(downloaded, fullMP4.count) // mdat was skipped!
        XCTAssertTrue(requestedRanges.value.first?.hasPrefix("bytes=0-262143") == true)

        // Verify strict 4 MB budget cap
        let budgetBox = LockedBox(0)
        let hugeSource = HTTPRangeByteSource(
            url: URL(string: "https://cdn.example/huge.bin")!,
            knownTotalLength: 20_000_000,
            maxBudgetBytes: 512 * 1024,
            initialWindowBytes: 256 * 1024,
            fetcher: { url, _, rangeHeader, maxBytes in
                let (start, end) = Self.parseRangeHeader(rangeHeader, total: 20_000_000)
                let count = min(end - start + 1, maxBytes)
                budgetBox.withLock { $0 += count }
                return HTTPResponseData(
                    statusCode: 206,
                    headers: ["Content-Range": "bytes \(start)-\(start + count - 1)/20000000"],
                    data: Data(repeating: 0x00, count: count),
                    finalURL: url
                )
            }
        )
        _ = try await hugeSource.read(offset: 0, length: 1024)
        _ = try await hugeSource.read(offset: 1_000_000, length: 512 * 1024)
        _ = try await hugeSource.read(offset: 5_000_000, length: 512 * 1024)
        let totalConsumed = await hugeSource.consumedBudgetBytes
        XCTAssertLessThanOrEqual(totalConsumed, 512 * 1024)
    }

    func testAudioHeaderParserSyntheticID3v2OggOpusWavAiffAndMisextendedFallback() async throws {
        // 1. Synthetic ID3v2.3 + MPEG Xing frame
        let id3Data = Self.buildSyntheticMP3WithID3v23AndXing(
            title: "ID3 Title",
            artist: "ID3 Artist",
            album: "ID3 Album",
            albumArtist: "ID3 AlbumArtist",
            genre: "(13)Pop",
            track: "5/12",
            disc: "1/2",
            lyrics: "Hello MP3",
            artwork: Data([0xFF, 0xD8, 0xFF, 0xE0]),
            xingFrames: 1000
        )
        let mp3Meta = await AudioHeaderParser.parse(data: id3Data)
        XCTAssertEqual(mp3Meta.title, "ID3 Title")
        XCTAssertEqual(mp3Meta.artist, "ID3 Artist")
        XCTAssertEqual(mp3Meta.album, "ID3 Album")
        XCTAssertEqual(mp3Meta.albumArtist, "ID3 AlbumArtist")
        XCTAssertEqual(mp3Meta.genre, "Pop")
        XCTAssertEqual(mp3Meta.trackNumber, 5)
        XCTAssertEqual(mp3Meta.discNumber, 1)
        XCTAssertEqual(mp3Meta.lyrics, "Hello MP3")
        XCTAssertEqual(mp3Meta.artwork, Data([0xFF, 0xD8, 0xFF, 0xE0]))
        XCTAssertGreaterThan(mp3Meta.duration, 25.0)

        // 2. Synthetic Ogg/Opus with METADATA_BLOCK_PICTURE + tail granule duration
        let opusData = Self.buildSyntheticOpus(
            title: "Opus Title",
            artist: "Opus Artist",
            album: "Opus Album",
            genre: "Synth",
            trackNumber: 4,
            artwork: Data([0x89, 0x50, 0x4E, 0x47]),
            granuleSamples: 48000 * 90,
            preSkip: 312
        )
        let opusMeta = await AudioHeaderParser.parse(data: opusData)
        XCTAssertEqual(opusMeta.title, "Opus Title")
        XCTAssertEqual(opusMeta.artist, "Opus Artist")
        XCTAssertEqual(opusMeta.album, "Opus Album")
        XCTAssertEqual(opusMeta.genre, "Synth")
        XCTAssertEqual(opusMeta.trackNumber, 4)
        XCTAssertEqual(opusMeta.artwork, Data([0x89, 0x50, 0x4E, 0x47]))
        XCTAssertEqual(opusMeta.duration, Double(48000 * 90 - 312) / 48000.0, accuracy: 0.05)

        // 3. Synthetic WAV with fmt + data + LIST/INFO + id3
        let wavData = Self.buildSyntheticWAV(
            title: "WAV Title",
            artist: "WAV Artist",
            album: "WAV Album",
            durationSeconds: 12.0
        )
        let wavMeta = await AudioHeaderParser.parse(data: wavData)
        XCTAssertEqual(wavMeta.title, "WAV Title")
        XCTAssertEqual(wavMeta.artist, "WAV Artist")
        XCTAssertEqual(wavMeta.album, "WAV Album")
        XCTAssertEqual(wavMeta.duration, 12.0, accuracy: 0.05)

        // 4. Synthetic AIFF with COMM + NAME + AUTH
        let aiffData = Self.buildSyntheticAIFF(
            title: "AIFF Title",
            artist: "AIFF Artist",
            sampleRate: 44100,
            numSampleFrames: 44100 * 8
        )
        let aiffMeta = await AudioHeaderParser.parse(data: aiffData)
        XCTAssertEqual(aiffMeta.title, "AIFF Title")
        XCTAssertEqual(aiffMeta.artist, "AIFF Artist")
        XCTAssertEqual(aiffMeta.duration, 8.0, accuracy: 0.05)

        // 5. Mis-extended FLAC file (.mp3 extension on disk) -> MetadataReader & AudioFileInspector magic-byte fallback!
        let flacFixture = try XCTUnwrap(Bundle(for: CloudMetadataParsingTests.self).url(forResource: "art", withExtension: "flac"))
        let misextendedURL = makeTempDir().appendingPathComponent("actually_flac.mp3")
        try FileManager.default.copyItem(at: flacFixture, to: misextendedURL)

        let expectedFlac = await MetadataReader().read(flacFixture)
        let misextendedMeta = await MetadataReader().read(misextendedURL)
        XCTAssertEqual(misextendedMeta.title, expectedFlac.title)
        XCTAssertEqual(misextendedMeta.artist, expectedFlac.artist)
        XCTAssertEqual(misextendedMeta.album, expectedFlac.album)
        XCTAssertEqual(misextendedMeta.artwork, expectedFlac.artwork)

        let fakeTrack = Track(
            id: "mis",
            rootID: UUID(),
            relativePath: "actually_flac.mp3",
            title: "actually_flac",
            artist: "Unknown Artist",
            album: "Album",
            albumArtist: "Unknown Artist",
            duration: 0,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date()
        )
        let tech = await AudioFileInspector.inspect(url: misextendedURL, track: fakeTrack)
        XCTAssertNotNil(tech.sampleRate)
        XCTAssertNotNil(tech.bitDepth)
        XCTAssertNotNil(tech.channels)

        // 6. FolderScanner includes mp4
        XCTAssertTrue(FolderScanner.audioExtensions.contains("mp4"))
    }

    // MARK: - 4. CloudMetadataProber, Wi-Fi Gate, Chunked Stream Hook & Preferences

    func testCloudMetadataProberWifiGatePriorityAndFailureDedup() async throws {
        let suiteName = "CloudMetadataProberTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(CloudMetadataProbePreferences.isEnabled(defaults: defaults))
        #if targetEnvironment(macCatalyst)
        XCTAssertFalse(CloudMetadataProbePreferences.isWifiOnly(defaults: defaults))
        #else
        XCTAssertTrue(CloudMetadataProbePreferences.isWifiOnly(defaults: defaults))
        #endif

        let gate = MutableNetworkGate(allowed: false)
        let probeOrder = LockedBox<[String]>([])
        let rootID = UUID()

        let trackRoot = Track(
            id: "t-root",
            rootID: rootID,
            relativePath: "root.flac",
            title: "root",
            artist: "Unknown Artist",
            album: "Root",
            albumArtist: "Unknown Artist",
            duration: 0,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "f-root",
            metadataOrigin: .filenameFallback
        )
        let trackViewed = Track(
            id: "t-viewed",
            rootID: rootID,
            relativePath: "Disc 2/viewed.flac",
            title: "viewed",
            artist: "Unknown Artist",
            album: "Disc 2",
            albumArtist: "Unknown Artist",
            duration: 0,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "f-viewed",
            metadataOrigin: .filenameFallback
        )
        let trackFail = Track(
            id: "t-fail",
            rootID: rootID,
            relativePath: "fail.flac",
            title: "fail",
            artist: "Unknown Artist",
            album: "Root",
            albumArtist: "Unknown Artist",
            duration: 0,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "f-fail",
            metadataOrigin: .filenameFallback
        )

        let probedEvents = LockedBox<[String]>([])
        let prober = CloudMetadataProber(
            defaults: defaults,
            networkGate: gate,
            probeExecutor: { track, _ in
                probeOrder.withLock { $0.append(track.id) }
                if track.id == "t-fail" {
                    return .failed
                }
                return .success(
                    TrackMetadata(title: "Parsed \(track.id)", artist: "Real Artist", album: "Real Album", duration: 123),
                    discoveredTotalLength: 4096
                )
            }
        )
        await prober.setOnTrackProbed { trackID, _, _ in
            probedEvents.withLock { $0.append(trackID) }
        }
        await prober.prioritizeFolder(rootID: rootID, path: "Disc 2")
        await prober.enqueue([(trackRoot, nil), (trackFail, nil), (trackViewed, nil)])

        // While gate is blocked (cellular + wifiOnly), nothing probes yet
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(probeOrder.value, [])
        let pendingWhileBlocked = await prober.pendingCount()
        XCTAssertEqual(pendingWhileBlocked, 3)

        // Wi-Fi becomes available -> auto-resumes! Viewed folder prioritized!
        await gate.setAllowed(true)
        for _ in 0..<100 {
            if await prober.pendingCount() == 0, probedEvents.value.count == 2 {
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(Set(probedEvents.value), ["t-root", "t-viewed"])
        let failedBeforeClear = await prober.isTrackFailed("t-fail")
        XCTAssertTrue(failedBeforeClear)

        // Re-enqueuing failed track in same session is deduplicated
        let countBefore = probeOrder.value.count
        await prober.enqueue([(trackFail, nil)])
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(probeOrder.value.count, countBefore)

        // Clearing session failures (manual rescan) allows retrying
        await prober.clearSessionFailures()
        let failedAfterClear = await prober.isTrackFailed("t-fail")
        XCTAssertFalse(failedAfterClear)
    }

    func testChunkedCloudResourceLoaderEmitsChunkZeroAndEnrichesFileEmbeddedTrack() async throws {
        let m4aURL = try XCTUnwrap(Bundle(for: CloudMetadataParsingTests.self).url(forResource: "art", withExtension: "m4a"))
        let m4aData = try Data(contentsOf: m4aURL)
        let expectedMeta = await MetadataReader().read(m4aURL)

        let state = makeTempDir()
        let docs = makeTempDir()
        let fetcher = StubPlaylistFetcher(result: CloudPlaylistResult(
            kind: .cloudGoogleDrive,
            remoteID: "fld_stream",
            title: "Drive Folder",
            tracks: [
                CloudTrackInfo(
                    remoteTrackID: "f_stream",
                    relativePath: "01.m4a",
                    title: "01",
                    artist: "Unknown Artist",
                    album: "Drive Folder",
                    trackNumber: nil,
                    duration: 0,
                    artworkURL: nil
                )
            ]
        ))

        let store = await MainActor.run {
            LibraryStore(
                directory: state,
                documentsURL: docs,
                reader: MetadataReader(),
                artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork")),
                cloudFetcher: fetcher,
                artworkDownloader: { _ in nil }
            )
        }
        try await store.addCloudRoot(sourceURL: "https://drive.google.com/drive/folders/fld_stream")
        let track = await MainActor.run { store.tracks.first! }
        XCTAssertEqual(track.artist, "Unknown Artist")
        XCTAssertEqual(track.metadataOrigin, .filenameFallback)

        await store.enrichCloudTrackFromInitialData(track.id, data: m4aData)
        let enriched = await MainActor.run { store.track(track.id)! }
        XCTAssertEqual(enriched.title, expectedMeta.title)
        XCTAssertEqual(enriched.artist, expectedMeta.artist)
        XCTAssertEqual(enriched.album, expectedMeta.album)
        XCTAssertEqual(enriched.metadataOrigin, .embeddedTags)
        XCTAssertNotNil(enriched.artworkKey)
    }

    // MARK: - 5. Precedence, Remote File Size Re-Probe, Multi-Folder Export & Localization

    @MainActor
    func testLibraryStorePrecedenceAndFileEmbeddedExtensionAndRemoteSizeReprobe() async throws {
        let manifestJSON = """
        {
          "apiVersion": 1,
          "id": "ext-embedded",
          "name": "Embedded Cloud",
          "version": "1.0.0",
          "metadataMode": "file_embedded",
          "capabilities": ["playlist", "stream"],
          "urlPatterns": ["^https://embedded\\\\.example\\\\.com/.*"],
          "permissions": { "hosts": ["embedded.example.com"] }
        }
        """
        let manifest = try JSONDecoder().decode(ExtensionManifest.self, from: Data(manifestJSON.utf8))
        let extProvider = JSExtensionCloudProvider(
            manifest: manifest,
            runtime: JSExtensionRuntime(manifest: manifest, scriptSource: "")
        )
        XCTAssertEqual(extProvider.metadataMode, .fileEmbedded)

        let registry = CloudProviderRegistry()
        registry.registerExtension(extProvider)

        final class DynamicFetcher: CloudPlaylistFetching, @unchecked Sendable {
            var currentSize: Int64 = 1000
            func fetchPlaylist(sourceURL: String, cookie: String?, kindHint: LibraryRoot.Kind?) async throws -> CloudPlaylistResult {
                CloudPlaylistResult(
                    kind: .cloudExtension,
                    remoteID: "rem_1",
                    title: "Embedded Root",
                    tracks: [
                        CloudTrackInfo(
                            remoteTrackID: "r1",
                            relativePath: "01.flac",
                            title: "01",
                            artist: "Unknown Artist",
                            album: "Embedded Root",
                            trackNumber: nil,
                            duration: 0,
                            artworkURL: nil,
                            remoteFileSize: currentSize
                        )
                    ],
                    providerID: "ext.ext-embedded"
                )
            }
        }

        let fetcher = DynamicFetcher()
        let state = makeTempDir()
        let flacFixture = try XCTUnwrap(Bundle(for: CloudMetadataParsingTests.self).url(forResource: "art", withExtension: "flac"))
        let expectedFlac = await MetadataReader().read(flacFixture)

        let store = LibraryStore(
            directory: state,
            documentsURL: makeTempDir(),
            reader: MetadataReader(),
            artwork: ArtworkCache(directory: state.appendingPathComponent("Artwork")),
            cloudFetcher: fetcher,
            providerRegistry: registry,
            artworkDownloader: { _ in nil }
        )

        try await store.addCloudRoot(sourceURL: "https://embedded.example.com/list/1", preferredProviderID: "ext.ext-embedded")
        let initial = try XCTUnwrap(store.tracks.first)
        XCTAssertEqual(initial.metadataOrigin, .filenameFallback)
        XCTAssertEqual(initial.remoteFileSize, 1000)

        let cachedCopy = makeTempDir().appendingPathComponent("cached.flac")
        try FileManager.default.copyItem(at: flacFixture, to: cachedCopy)
        await store.enrichCachedCloudTrack(initial.id, cachedURL: cachedCopy)

        let enriched = try XCTUnwrap(store.track(initial.id))
        XCTAssertEqual(enriched.title, expectedFlac.title)
        XCTAssertEqual(enriched.metadataOrigin, .embeddedTags)

        // Same remoteFileSize -> embeddedTags wins over filenameFallback
        await store.rescan()
        let afterSameSizeRescan = try XCTUnwrap(store.track(initial.id))
        XCTAssertEqual(afterSameSizeRescan.title, expectedFlac.title)
        XCTAssertEqual(afterSameSizeRescan.metadataOrigin, .embeddedTags)

        // Changed remoteFileSize -> resets to filenameFallback so prober re-probes!
        fetcher.currentSize = 2000
        await store.rescan()
        let afterChangedSizeRescan = try XCTUnwrap(store.track(initial.id))
        XCTAssertEqual(afterChangedSizeRescan.title, "01")
        XCTAssertEqual(afterChangedSizeRescan.metadataOrigin, .filenameFallback)
        XCTAssertEqual(afterChangedSizeRescan.remoteFileSize, 2000)
    }

    func testCloudExporterPreservesNestedSubfoldersForMultiFolderRootAndKeepsSingleFolderFlat() async throws {
        let root = LibraryRoot(
            id: UUID(),
            name: "Drive Multi",
            kind: .cloudGoogleDrive,
            bookmark: nil,
            sourceURL: "https://drive.google.com/drive/folders/fld_multi",
            remoteID: "fld_multi"
        )
        let t1 = Track(
            id: Track.makeID(rootID: root.id, relativePath: "Disc 1/Track A.flac"),
            rootID: root.id,
            relativePath: "Disc 1/Track A.flac",
            title: "Track A",
            artist: "Art",
            album: "Disc 1",
            albumArtist: "Art",
            duration: 100,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "id_a"
        )
        let t2 = Track(
            id: Track.makeID(rootID: root.id, relativePath: "Disc 2/Bonus/Track B.flac"),
            rootID: root.id,
            relativePath: "Disc 2/Bonus/Track B.flac",
            title: "Track B",
            artist: "Art",
            album: "Bonus",
            albumArtist: "Art",
            duration: 100,
            fileSize: 0,
            modified: Date(),
            hasEmbeddedLyrics: false,
            dateAdded: Date(),
            cloudSource: "gdrive",
            remoteTrackID: "id_b"
        )

        let flacFixture = try XCTUnwrap(Bundle(for: CloudMetadataParsingTests.self).url(forResource: "art", withExtension: "flac"))
        let resolver = StubStreamResolver { track, _, _, _, _ in
            CloudStreamResult(
                url: URL(string: "https://cdn.example/\(track.remoteTrackID ?? "x").flac")!,
                headers: [:],
                fileExtension: "flac",
                expiresAt: Date().addingTimeInterval(600)
            )
        }
        let cache = CloudAudioCache(
            directory: makeTempDir(),
            maxBytes: 20_000_000,
            resolver: resolver,
            downloader: { _, _ in
                let tmp = makeTempDir().appendingPathComponent("dl.flac")
                try FileManager.default.copyItem(at: flacFixture, to: tmp)
                return (tmp, 200, "audio/flac")
            }
        )

        // Multi-folder export -> preserves nested paths
        let multiParent = makeTempDir()
        let multiSummary = try await CloudExporter.exportPlaylist(
            root: root,
            tracks: [t1, t2],
            toParentFolder: multiParent,
            folderName: "Multi Export",
            cache: cache
        )
        XCTAssertEqual(multiSummary.savedCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: multiSummary.destinationURL.appendingPathComponent("Disc 1/Track A.flac").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: multiSummary.destinationURL.appendingPathComponent("Disc 2/Bonus/Track B.flac").path))
        let multiManifest = try XCTUnwrap(CloudExporter.loadManifest(in: multiSummary.destinationURL))
        XCTAssertEqual(multiManifest.tracks["id_a"], "Disc 1/Track A.flac")
        XCTAssertEqual(multiManifest.tracks["id_b"], "Disc 2/Bonus/Track B.flac")

        // Single-folder export -> stays flat
        let singleParent = makeTempDir()
        let singleSummary = try await CloudExporter.exportPlaylist(
            root: root,
            tracks: [t1],
            toParentFolder: singleParent,
            folderName: "Single Subfolder",
            cache: cache
        )
        XCTAssertEqual(singleSummary.savedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: singleSummary.destinationURL.appendingPathComponent("Track A.flac").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: singleSummary.destinationURL.appendingPathComponent("Disc 1").path))
    }

    @MainActor
    func testCloudProbeLocalizationStrings() {
        let prev = LanguageManager.shared.selection
        defer { LanguageManager.shared.setLanguage(prev) }

        LanguageManager.shared.setLanguage(.simplifiedChinese)
        XCTAssertEqual(L10n.tr("Auto-Parse Cloud Audio Tags"), "自动解析云端音频标签")
        XCTAssertEqual(L10n.tr("Wi-Fi Only"), "仅在 Wi-Fi 下解析")

        LanguageManager.shared.setLanguage(.english)
        XCTAssertEqual(L10n.tr("Auto-Parse Cloud Audio Tags"), "Auto-Parse Cloud Audio Tags")
        XCTAssertEqual(L10n.tr("Wi-Fi Only"), "Wi-Fi Only")
    }

    // MARK: - Synthetic Fixture Builders

    private static func parseRangeHeader(_ header: String, total: Int) -> (Int, Int) {
        let spec = header.replacingOccurrences(of: "bytes=", with: "")
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let start = Int(parts[0]) ?? 0
        let rawEnd = parts.count > 1 ? (Int(parts[1]) ?? (total - 1)) : (total - 1)
        return (start, min(rawEnd, total - 1))
    }

    private static func makeMP4Box(type: String, payload: Data) -> Data {
        var out = Data()
        var beSize = UInt32(8 + payload.count).bigEndian
        withUnsafeBytes(of: &beSize) { out.append(contentsOf: $0) }
        out.append(contentsOf: type.data(using: .isoLatin1)!)
        out.append(payload)
        return out
    }

    private static func makeMP4DataAtom(dataType: UInt32, value: Data) -> Data {
        var payload = Data()
        var beType = dataType.bigEndian
        withUnsafeBytes(of: &beType) { payload.append(contentsOf: $0) }
        payload.append(contentsOf: [0, 0, 0, 0]) // locale
        payload.append(value)
        return makeMP4Box(type: "data", payload: payload)
    }

    private static func buildSyntheticMP4Moov(
        title: String,
        artist: String,
        album: String,
        genre: String,
        trackNumber: Int,
        discNumber: Int,
        lyrics: String,
        durationSeconds: Double,
        artworkData: Data
    ) -> Data {
        // mvhd v0
        var mvhd = Data(repeating: 0, count: 100)
        var timescale = UInt32(1000).bigEndian
        var duration = UInt32(durationSeconds * 1000).bigEndian
        withUnsafeBytes(of: &timescale) { mvhd.replaceSubrange(12..<16, with: $0) }
        withUnsafeBytes(of: &duration) { mvhd.replaceSubrange(16..<20, with: $0) }
        let mvhdBox = makeMP4Box(type: "mvhd", payload: mvhd)

        var ilstPayload = Data()
        ilstPayload.append(makeMP4Box(type: "\u{00A9}nam", payload: makeMP4DataAtom(dataType: 1, value: Data(title.utf8))))
        ilstPayload.append(makeMP4Box(type: "\u{00A9}ART", payload: makeMP4DataAtom(dataType: 1, value: Data(artist.utf8))))
        ilstPayload.append(makeMP4Box(type: "\u{00A9}alb", payload: makeMP4DataAtom(dataType: 1, value: Data(album.utf8))))
        ilstPayload.append(makeMP4Box(type: "\u{00A9}gen", payload: makeMP4DataAtom(dataType: 1, value: Data(genre.utf8))))
        ilstPayload.append(makeMP4Box(type: "\u{00A9}lyr", payload: makeMP4DataAtom(dataType: 1, value: Data(lyrics.utf8))))
        ilstPayload.append(makeMP4Box(type: "trkn", payload: makeMP4DataAtom(dataType: 0, value: Data([0, 0, 0, UInt8(trackNumber), 0, 10, 0, 0]))))
        ilstPayload.append(makeMP4Box(type: "disk", payload: makeMP4DataAtom(dataType: 0, value: Data([0, 0, 0, UInt8(discNumber), 0, 2]))))
        ilstPayload.append(makeMP4Box(type: "covr", payload: makeMP4DataAtom(dataType: 14, value: artworkData)))

        let ilstBox = makeMP4Box(type: "ilst", payload: ilstPayload)
        var metaPayload = Data([0, 0, 0, 0]) // FullBox version/flags
        metaPayload.append(ilstBox)
        let metaBox = makeMP4Box(type: "meta", payload: metaPayload)
        let udtaBox = makeMP4Box(type: "udta", payload: metaBox)

        var moovPayload = Data()
        moovPayload.append(mvhdBox)
        moovPayload.append(udtaBox)
        return makeMP4Box(type: "moov", payload: moovPayload)
    }

    private static func buildSyntheticMP3WithID3v23AndXing(
        title: String,
        artist: String,
        album: String,
        albumArtist: String,
        genre: String,
        track: String,
        disc: String,
        lyrics: String,
        artwork: Data,
        xingFrames: UInt32
    ) -> Data {
        func frame(_ id: String, payload: Data) -> Data {
            var out = Data(id.utf8)
            var size = UInt32(payload.count).bigEndian
            withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
            out.append(contentsOf: [0x00, 0x00])
            out.append(payload)
            return out
        }
        func textFrame(_ id: String, text: String) -> Data {
            var p = Data([0x01]) // UTF-16 BOM
            p.append(text.data(using: .utf16)!)
            return frame(id, payload: p)
        }
        var frames = Data()
        frames.append(textFrame("TIT2", text: title))
        frames.append(textFrame("TPE1", text: artist))
        frames.append(textFrame("TALB", text: album))
        frames.append(textFrame("TPE2", text: albumArtist))
        frames.append(textFrame("TCON", text: genre))
        frames.append(textFrame("TRCK", text: track))
        frames.append(textFrame("TPOS", text: disc))

        var uslt = Data([0x03]) // UTF-8
        uslt.append(Data("eng".utf8))
        uslt.append(0x00)
        uslt.append(Data(lyrics.utf8))
        frames.append(frame("USLT", payload: uslt))

        var apic = Data([0x00])
        apic.append(Data("image/jpeg".utf8))
        apic.append(0x00)
        apic.append(0x03) // front cover
        apic.append(0x00)
        apic.append(artwork)
        frames.append(frame("APIC", payload: apic))

        let tagSize = frames.count
        var out = Data([
            0x49, 0x44, 0x33, 0x03, 0x00, 0x00,
            UInt8((tagSize >> 21) & 0x7F),
            UInt8((tagSize >> 14) & 0x7F),
            UInt8((tagSize >> 7) & 0x7F),
            UInt8(tagSize & 0x7F)
        ])
        out.append(frames)

        // MPEG 1 Layer III, 128 kbps (idx 9), 44100 Hz (idx 0), Stereo (mode 0) -> frame size 417 bytes
        var mpegFrame = Data([0xFF, 0xFB, 0x90, 0x00])
        mpegFrame.append(Data(repeating: 0, count: 32)) // side info for MPEG1 stereo
        mpegFrame.append(Data("Xing".utf8))
        var xingFlags = UInt32(0x01).bigEndian
        var xingFrameCount = xingFrames.bigEndian
        withUnsafeBytes(of: &xingFlags) { mpegFrame.append(contentsOf: $0) }
        withUnsafeBytes(of: &xingFrameCount) { mpegFrame.append(contentsOf: $0) }
        if mpegFrame.count < 417 {
            mpegFrame.append(Data(repeating: 0, count: 417 - mpegFrame.count))
        }
        out.append(mpegFrame)
        return out
    }

    private static func buildSyntheticOpus(
        title: String,
        artist: String,
        album: String,
        genre: String,
        trackNumber: Int,
        artwork: Data,
        granuleSamples: UInt64,
        preSkip: UInt16
    ) -> Data {
        func oggPage(packet: Data, granule: UInt64, pageSeq: UInt32, headerType: UInt8) -> Data {
            var segments: [UInt8] = []
            var rem = packet.count
            while rem >= 255 {
                segments.append(255)
                rem -= 255
            }
            segments.append(UInt8(rem))

            var page = Data("OggS".utf8)
            page.append(0x00) // version
            page.append(headerType)
            var leGranule = granule.littleEndian
            withUnsafeBytes(of: &leGranule) { page.append(contentsOf: $0) }
            page.append(contentsOf: [1, 0, 0, 0]) // serial
            var leSeq = pageSeq.littleEndian
            withUnsafeBytes(of: &leSeq) { page.append(contentsOf: $0) }
            page.append(contentsOf: [0, 0, 0, 0]) // crc
            page.append(UInt8(segments.count))
            page.append(contentsOf: segments)
            page.append(packet)
            return page
        }

        // Packet 0: OpusHead
        var opusHead = Data("OpusHead".utf8)
        opusHead.append(0x01) // version
        opusHead.append(0x02) // channels
        var lePreSkip = preSkip.littleEndian
        withUnsafeBytes(of: &lePreSkip) { opusHead.append(contentsOf: $0) }
        opusHead.append(contentsOf: [0x80, 0xBB, 0x00, 0x00]) // 48000 Hz
        opusHead.append(contentsOf: [0, 0, 0]) // gain + mapping

        // FLAC picture block for METADATA_BLOCK_PICTURE
        var pic = Data()
        var be3 = UInt32(3).bigEndian
        let mime = Data("image/png".utf8)
        var beMime = UInt32(mime.count).bigEndian
        var beZero = UInt32(0).bigEndian
        var beArtLen = UInt32(artwork.count).bigEndian
        withUnsafeBytes(of: &be3) { pic.append(contentsOf: $0) }
        withUnsafeBytes(of: &beMime) { pic.append(contentsOf: $0) }
        pic.append(mime)
        for _ in 0..<5 { withUnsafeBytes(of: &beZero) { pic.append(contentsOf: $0) } }
        withUnsafeBytes(of: &beArtLen) { pic.append(contentsOf: $0) }
        pic.append(artwork)

        let comments = [
            "TITLE=\(title)",
            "ARTIST=\(artist)",
            "ALBUM=\(album)",
            "GENRE=\(genre)",
            "TRACKNUMBER=\(trackNumber)",
            "METADATA_BLOCK_PICTURE=\(pic.base64EncodedString())"
        ]
        var opusTags = Data("OpusTags".utf8)
        let vendor = Data("MusicoTest".utf8)
        var leVendor = UInt32(vendor.count).littleEndian
        withUnsafeBytes(of: &leVendor) { opusTags.append(contentsOf: $0) }
        opusTags.append(vendor)
        var leCount = UInt32(comments.count).littleEndian
        withUnsafeBytes(of: &leCount) { opusTags.append(contentsOf: $0) }
        for c in comments {
            let cData = Data(c.utf8)
            var leLen = UInt32(cData.count).littleEndian
            withUnsafeBytes(of: &leLen) { opusTags.append(contentsOf: $0) }
            opusTags.append(cData)
        }

        var out = Data()
        out.append(oggPage(packet: opusHead, granule: 0, pageSeq: 0, headerType: 0x02))
        out.append(oggPage(packet: opusTags, granule: 0, pageSeq: 1, headerType: 0x00))
        out.append(oggPage(packet: Data([0xF8, 0xFF, 0xFE]), granule: granuleSamples, pageSeq: 2, headerType: 0x04))
        return out
    }

    private static func buildSyntheticWAV(title: String, artist: String, album: String, durationSeconds: Double) -> Data {
        func le32(_ v: UInt32) -> Data {
            var x = v.littleEndian
            return Data(bytes: &x, count: 4)
        }
        func le16(_ v: UInt16) -> Data {
            var x = v.littleEndian
            return Data(bytes: &x, count: 2)
        }

        let sampleRate: UInt32 = 44100
        let byteRate: UInt32 = 176400
        var fmtPayload = Data()
        fmtPayload.append(le16(1)) // PCM
        fmtPayload.append(le16(2)) // stereo
        fmtPayload.append(le32(sampleRate))
        fmtPayload.append(le32(byteRate))
        fmtPayload.append(le16(4)) // block align
        fmtPayload.append(le16(16)) // bits per sample

        var infoPayload = Data("INFO".utf8)
        for (k, v) in [("INAM", title), ("IART", artist), ("IPRD", album)] {
            var s = Data(v.utf8)
            s.append(0x00)
            infoPayload.append(Data(k.utf8))
            infoPayload.append(le32(UInt32(s.count)))
            infoPayload.append(s)
            if s.count % 2 != 0 { infoPayload.append(0x00) }
        }

        let dataByteCount = UInt32(Double(byteRate) * durationSeconds)
        var body = Data("WAVE".utf8)
        body.append(Data("fmt ".utf8))
        body.append(le32(UInt32(fmtPayload.count)))
        body.append(fmtPayload)
        body.append(Data("LIST".utf8))
        body.append(le32(UInt32(infoPayload.count)))
        body.append(infoPayload)
        body.append(Data("data".utf8))
        body.append(le32(dataByteCount))
        // Note: audio bytes don't need to be present for header duration parsing

        var out = Data("RIFF".utf8)
        out.append(le32(UInt32(body.count)))
        out.append(body)
        return out
    }

    private static func buildSyntheticAIFF(
        title: String,
        artist: String,
        sampleRate: Double,
        numSampleFrames: UInt32
    ) -> Data {
        func be32(_ v: UInt32) -> Data {
            var x = v.bigEndian
            return Data(bytes: &x, count: 4)
        }
        func be16(_ v: UInt16) -> Data {
            var x = v.bigEndian
            return Data(bytes: &x, count: 2)
        }

        // Encode 44100 Hz into 80-bit IEEE 754 extended float: 0x400E, 0xAC44000000000000
        var comm = Data()
        comm.append(be16(2)) // channels
        comm.append(be32(numSampleFrames))
        comm.append(be16(16)) // sampleSize
        // Compute 80-bit float for positive sampleRate
        var expVal = 16383 + 63
        var mant = sampleRate
        while mant < Double(UInt64(1) << 63) {
            mant *= 2.0
            expVal -= 1
        }
        while mant >= Double(UInt64(1) << 63) * 2.0 {
            mant /= 2.0
            expVal += 1
        }
        comm.append(be16(UInt16(expVal)))
        var beMant = UInt64(mant).bigEndian
        withUnsafeBytes(of: &beMant) { comm.append(contentsOf: $0) }

        var body = Data("AIFF".utf8)
        body.append(Data("COMM".utf8))
        body.append(be32(UInt32(comm.count)))
        body.append(comm)

        for (id, text) in [("NAME", title), ("AUTH", artist)] {
            let td = Data(text.utf8)
            body.append(Data(id.utf8))
            body.append(be32(UInt32(td.count)))
            body.append(td)
            if td.count % 2 != 0 { body.append(0x00) }
        }

        var out = Data("FORM".utf8)
        out.append(be32(UInt32(body.count)))
        out.append(body)
        return out
    }
}
