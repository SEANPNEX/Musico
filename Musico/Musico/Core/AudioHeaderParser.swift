import Foundation

enum AudioContainerFormat: String, Equatable, Hashable, Sendable {
    case flac
    case mp3
    case m4a
    case ogg
    case opus
    case wav
    case aiff
    case caf
    case webm

    var fileExtension: String { rawValue }

    var mimeType: String {
        switch self {
        case .flac: "audio/flac"
        case .mp3: "audio/mpeg"
        case .m4a: "audio/mp4"
        case .ogg: "audio/ogg"
        case .opus: "audio/opus"
        case .wav: "audio/wav"
        case .aiff: "audio/aiff"
        case .caf: "audio/x-caf"
        case .webm: "audio/webm"
        }
    }
}

struct FLACStreamDetails: Equatable, Sendable {
    var sampleRate: Double
    var channels: Int
    var bitDepth: Int
    var duration: TimeInterval?
}

// MARK: - Seekable ByteSource

protocol ByteSource: Sendable {
    var totalLength: Int64? { get async }
    func read(offset: Int64, length: Int) async throws -> Data
}

enum ByteSourceError: Error, Sendable {
    case invalidRange
    case budgetExceeded
    case rangeUnsupported
    case networkFailure(String)
}

final class DataByteSource: ByteSource, @unchecked Sendable {
    private let data: Data

    init(data: Data) {
        self.data = data
    }

    var totalLength: Int64? {
        get async { Int64(data.count) }
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length >= 0 else { throw ByteSourceError.invalidRange }
        let total = Int64(data.count)
        guard offset < total, length > 0 else { return Data() }
        let end = Int(min(total, offset + Int64(length)))
        let start = Int(offset)
        return data.subdata(in: start..<end)
    }
}

actor LocalFileByteSource: ByteSource {
    private let url: URL
    private let cachedTotalLength: Int64?
    private var handle: FileHandle?

    init(url: URL) {
        self.url = url
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.int64Value,
           size >= 0 {
            self.cachedTotalLength = size
        } else {
            self.cachedTotalLength = nil
        }
    }

    deinit {
        try? handle?.close()
    }

    var totalLength: Int64? {
        if let cachedTotalLength { return cachedTotalLength }
        guard let h = ensureHandle(),
              let end = try? h.seekToEnd() else { return nil }
        return Int64(end)
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length >= 0 else { throw ByteSourceError.invalidRange }
        guard length > 0 else { return Data() }
        if let total = totalLength, offset >= total { return Data() }
        guard let h = ensureHandle() else { return Data() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: length) ?? Data()
    }

    private func ensureHandle() -> FileHandle? {
        if let handle { return handle }
        let opened = try? FileHandle(forReadingFrom: url)
        self.handle = opened
        return opened
    }
}

actor HTTPRangeByteSource: ByteSource {
    static let defaultInitialWindowBytes = 256 * 1024
    static let defaultReadAlignBytes = 64 * 1024
    static let defaultMaxBudgetBytes = 4 * 1024 * 1024

    typealias RangeFetcher = @Sendable (_ url: URL, _ headers: [String: String], _ rangeHeader: String, _ maxBytes: Int) async throws -> HTTPResponseData

    private struct Segment {
        var start: Int64
        var data: Data
        var end: Int64 { start + Int64(data.count) }
    }

    private let url: URL
    private let headers: [String: String]
    private let maxBudgetBytes: Int
    private let initialWindowBytes: Int
    private let fetcher: RangeFetcher

    private var segments: [Segment] = []
    private var bytesDownloaded = 0
    private var knownTotalLength: Int64?
    private var fullBodyDownloaded = false

    init(
        url: URL,
        headers: [String: String] = [:],
        knownTotalLength: Int64? = nil,
        initialData: Data? = nil,
        maxBudgetBytes: Int = HTTPRangeByteSource.defaultMaxBudgetBytes,
        initialWindowBytes: Int = HTTPRangeByteSource.defaultInitialWindowBytes,
        fetcher: RangeFetcher? = nil
    ) {
        self.url = url
        self.headers = headers
        self.knownTotalLength = (knownTotalLength ?? 0) > 0 ? knownTotalLength : nil
        self.maxBudgetBytes = max(1, maxBudgetBytes)
        self.initialWindowBytes = max(1024, initialWindowBytes)
        self.fetcher = fetcher ?? Self.defaultFetch
        if let initialData, !initialData.isEmpty {
            self.segments = [Segment(start: 0, data: initialData)]
            if let total = self.knownTotalLength, Int64(initialData.count) >= total {
                self.fullBodyDownloaded = true
            }
        }
    }

    var totalLength: Int64? {
        knownTotalLength
    }

    var consumedBudgetBytes: Int {
        bytesDownloaded
    }

    func read(offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0, length >= 0 else { throw ByteSourceError.invalidRange }
        guard length > 0 else { return Data() }
        if let total = knownTotalLength, offset >= total { return Data() }

        let targetEnd: Int64
        if let total = knownTotalLength {
            targetEnd = min(total, offset + Int64(length))
        } else {
            targetEnd = offset + Int64(length)
        }
        guard targetEnd > offset else { return Data() }

        if let covered = sliceFromSegments(start: offset, end: targetEnd) {
            return covered
        }
        if fullBodyDownloaded {
            return bestAvailablePrefix(start: offset, maxEnd: targetEnd)
        }

        let remainingBudget = maxBudgetBytes - bytesDownloaded
        if remainingBudget <= 0 {
            return bestAvailablePrefix(start: offset, maxEnd: targetEnd)
        }

        // Determine missing gap(s) and fetch with a sensible window size so small peeks batch cleanly.
        let desiredLength: Int
        if segments.isEmpty && offset == 0 {
            desiredLength = max(length, initialWindowBytes)
        } else {
            desiredLength = max(length, Self.defaultReadAlignBytes)
        }
        let cappedLength = min(desiredLength, remainingBudget)
        var reqStart = offset
        // Advance reqStart past any already-cached prefix starting at offset.
        for seg in segments where seg.start <= reqStart && seg.end > reqStart {
            reqStart = seg.end
        }
        if reqStart >= targetEnd {
            return bestAvailablePrefix(start: offset, maxEnd: targetEnd)
        }

        var reqEnd = reqStart + Int64(cappedLength) - 1
        if let total = knownTotalLength {
            reqEnd = min(reqEnd, total - 1)
        }
        guard reqEnd >= reqStart else {
            return bestAvailablePrefix(start: offset, maxEnd: targetEnd)
        }

        let rangeHeader = "bytes=\(reqStart)-\(reqEnd)"
        let response = try await fetcher(url, headers, rangeHeader, remainingBudget)

        if response.statusCode == 206 {
            if let total = Self.parseContentRangeTotal(response.header("Content-Range")) {
                knownTotalLength = total
            }
            let received = response.data.prefix(remainingBudget)
            if !received.isEmpty {
                bytesDownloaded += received.count
                insertSegment(start: reqStart, data: Data(received))
            }
        } else if response.statusCode == 200 {
            if reqStart > 0 {
                throw ByteSourceError.rangeUnsupported
            }
            if let cl = response.header("Content-Length"),
               let parsedTotal = Int64(cl.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsedTotal > 0 {
                knownTotalLength = parsedTotal
            }
            let received = response.data.prefix(remainingBudget)
            bytesDownloaded += received.count
            if !received.isEmpty {
                insertSegment(start: 0, data: Data(received))
            }
            if response.data.count <= remainingBudget {
                if knownTotalLength == nil {
                    knownTotalLength = Int64(received.count)
                }
                fullBodyDownloaded = true
            }
        } else {
            throw ByteSourceError.networkFailure("HTTP \(response.statusCode)")
        }

        return bestAvailablePrefix(start: offset, maxEnd: targetEnd)
    }

    private func insertSegment(start: Int64, data: Data) {
        guard !data.isEmpty else { return }
        segments.append(Segment(start: start, data: data))
        segments.sort { $0.start < $1.start }

        var merged: [Segment] = []
        for seg in segments {
            guard var last = merged.last else {
                merged.append(seg)
                continue
            }
            if seg.start <= last.end {
                if seg.end > last.end {
                    let overlap = Int(last.end - seg.start)
                    last.data.append(seg.data.subdata(in: overlap..<seg.data.count))
                    merged[merged.count - 1] = last
                }
            } else {
                merged.append(seg)
            }
        }
        segments = merged
    }

    private func sliceFromSegments(start: Int64, end: Int64) -> Data? {
        for seg in segments {
            if seg.start <= start && seg.end >= end {
                let localStart = Int(start - seg.start)
                let localEnd = Int(end - seg.start)
                return seg.data.subdata(in: localStart..<localEnd)
            }
        }
        return nil
    }

    private func bestAvailablePrefix(start: Int64, maxEnd: Int64) -> Data {
        for seg in segments {
            if seg.start <= start && seg.end > start {
                let localStart = Int(start - seg.start)
                let localEnd = Int(min(seg.end, maxEnd) - seg.start)
                if localEnd > localStart {
                    return seg.data.subdata(in: localStart..<localEnd)
                }
            }
        }
        return Data()
    }

    private static func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let totalPart = header[header.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard totalPart != "*", let total = Int64(totalPart), total > 0 else { return nil }
        return total
    }

    private static let defaultFetch: RangeFetcher = { url, headers, rangeHeader, maxBytes in
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (key, value) in headers {
            req.setValue(value, forHTTPHeaderField: key)
        }
        req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        req.setValue("*/*", forHTTPHeaderField: "Accept")

        let (asyncBytes, response) = try await session.bytes(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ByteSourceError.networkFailure("Invalid HTTP response")
        }
        var normalizedHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            normalizedHeaders[String(describing: k)] = String(describing: v)
        }
        if let ct = normalizedHeaders.first(where: { $0.key.lowercased() == "content-type" })?.value.lowercased(),
           ct.contains("text/html") {
            throw ByteSourceError.networkFailure("Unexpected HTML response")
        }

        var buffer = Data()
        buffer.reserveCapacity(min(maxBytes, 256 * 1024))
        for try await byte in asyncBytes {
            if Task.isCancelled { throw CancellationError() }
            buffer.append(byte)
            if buffer.count >= maxBytes {
                break
            }
        }
        return HTTPResponseData(
            statusCode: http.statusCode,
            headers: normalizedHeaders,
            data: buffer,
            finalURL: http.url
        )
    }
}

// MARK: - AudioHeaderParser

enum AudioHeaderParser {
    // MARK: Magic-Byte Detection

    static func detectFormat(in data: Data) -> AudioContainerFormat? {
        guard data.count >= 4 else { return nil }
        let b = [UInt8](data.prefix(64))

        // fLaC
        if b.starts(with: [0x66, 0x4C, 0x61, 0x43]) {
            return .flac
        }

        // ID3v2 prefix (either ID3+FLAC or MP3)
        if b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
            let tagSize = syncSafeInt(b[6], b[7], b[8], b[9])
            let afterID3 = 10 + tagSize
            if afterID3 + 4 <= data.count {
                let tail = [UInt8](data[afterID3..<(afterID3 + 4)])
                if tail == [0x66, 0x4C, 0x61, 0x43] {
                    return .flac
                }
            }
            return .mp3
        }

        // MP4 / M4A: ....ftyp
        if b.count >= 8, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 {
            return .m4a
        }

        // Ogg / Opus: OggS
        if b.starts(with: [0x4F, 0x67, 0x67, 0x53]) {
            if data.count >= 28 {
                let segCount = Int(data[26])
                let payloadOffset = 27 + segCount
                if payloadOffset + 8 <= data.count {
                    let magic = [UInt8](data[payloadOffset..<(payloadOffset + 8)])
                    if magic == [0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64] { // "OpusHead"
                        return .opus
                    }
                }
            }
            return .ogg
        }

        // WAV: RIFF....WAVE
        if b.count >= 12,
           b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x41, b[10] == 0x56, b[11] == 0x45 {
            return .wav
        }

        // AIFF: FORM....AIFF or FORM....AIFC
        if b.count >= 12,
           b[0] == 0x46, b[1] == 0x4F, b[2] == 0x52, b[3] == 0x4D,
           b[8] == 0x41, b[9] == 0x49, b[10] == 0x46, (b[11] == 0x46 || b[11] == 0x43) {
            return .aiff
        }

        // CAF: caff
        if b.starts(with: [0x63, 0x61, 0x66, 0x66]) {
            return .caf
        }

        // WebM / Matroska: 1A 45 DF A3
        if b.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
            return .webm
        }

        // Raw MPEG ADTS/MP3 sync (0xFFE0 mask)
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0, (b[1] & 0x18) != 0x08, (b[1] & 0x06) != 0x00 {
            return .mp3
        }

        return nil
    }

    static func detectFormat(url: URL) -> AudioContainerFormat? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64), !head.isEmpty else { return nil }
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let tagSize = syncSafeInt(head[6], head[7], head[8], head[9])
            let target = UInt64(10 + tagSize)
            if (try? handle.seek(toOffset: target)) != nil,
               let after = try? handle.read(upToCount: 4),
               after == Data([0x66, 0x4C, 0x61, 0x43]) {
                return .flac
            }
            return .mp3
        }
        return detectFormat(in: head)
    }

    static func detectFormat(from source: any ByteSource) async -> AudioContainerFormat? {
        guard let head = try? await source.read(offset: 0, length: 64), !head.isEmpty else { return nil }
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let tagSize = syncSafeInt(head[6], head[7], head[8], head[9])
            if let after = try? await source.read(offset: Int64(10 + tagSize), length: 4),
               after == Data([0x66, 0x4C, 0x61, 0x43]) {
                return .flac
            }
            return .mp3
        }
        return detectFormat(in: head)
    }

    // MARK: Entry Points

    static func parse(data: Data) async -> TrackMetadata {
        await parse(from: DataByteSource(data: data))
    }

    static func parse(url: URL) async -> TrackMetadata {
        await parse(from: LocalFileByteSource(url: url))
    }

    static func parse(from source: any ByteSource) async -> TrackMetadata {
        guard let format = await detectFormat(from: source) else {
            return TrackMetadata(duration: 0)
        }
        switch format {
        case .flac:
            return await parseFLAC(from: source)
        case .mp3:
            return await parseMP3(from: source)
        case .m4a:
            return await parseMP4(from: source)
        case .ogg, .opus:
            return await parseOgg(from: source, isOpus: format == .opus)
        case .wav:
            return await parseWAV(from: source)
        case .aiff:
            return await parseAIFF(from: source)
        case .caf, .webm:
            return TrackMetadata(duration: 0)
        }
    }

    static func readFLACStreamInfo(from source: any ByteSource) async -> FLACStreamDetails? {
        guard let head = try? await source.read(offset: 0, length: 10), head.count >= 4 else { return nil }
        var offset: Int64 = 0
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            offset = Int64(10 + syncSafeInt(head[6], head[7], head[8], head[9]))
        }
        guard let magic = try? await source.read(offset: offset, length: 4),
              magic == Data([0x66, 0x4C, 0x61, 0x43]) else {
            return nil
        }
        offset += 4
        guard let blockHeader = try? await source.read(offset: offset, length: 4),
              blockHeader.count == 4 else {
            return nil
        }
        let type = blockHeader[0] & 0x7F
        let length = (Int(blockHeader[1]) << 16) | (Int(blockHeader[2]) << 8) | Int(blockHeader[3])
        guard type == 0, length >= 18,
              let bodyData = try? await source.read(offset: offset + 4, length: length),
              bodyData.count >= 18 else {
            return nil
        }
        return parseFLACStreamInfoBlock([UInt8](bodyData))
    }

    // MARK: - FLAC

    private static func parseFLAC(from source: any ByteSource) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        guard let head = try? await source.read(offset: 0, length: 10), head.count >= 4 else { return result }
        var offset: Int64 = 0
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let tagSize = syncSafeInt(head[6], head[7], head[8], head[9])
            if let id3Body = try? await source.read(offset: 0, length: min(10 + tagSize, 2 * 1024 * 1024)) {
                mergeMetadata(&result, with: parseID3v2Tag(id3Body))
            }
            offset = Int64(10 + tagSize)
        }

        guard let magic = try? await source.read(offset: offset, length: 4),
              magic == Data([0x66, 0x4C, 0x61, 0x43]) else {
            return result
        }
        offset += 4

        var frontCoverFound = false
        var commentPicture: Data?
        var blockCount = 0

        while blockCount < 256 {
            blockCount += 1
            guard let headerData = try? await source.read(offset: offset, length: 4),
                  headerData.count == 4 else {
                break
            }
            offset += 4
            let header = [UInt8](headerData)
            let isLast = (header[0] & 0x80) != 0
            let type = header[0] & 0x7F
            let length = (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])

            if type == 0, length >= 18 {
                if let body = try? await source.read(offset: offset, length: min(length, 64)),
                   body.count >= 18,
                   let info = parseFLACStreamInfoBlock([UInt8](body)),
                   let dur = info.duration, dur > 0 {
                    result.duration = dur
                }
            } else if type == 4, length > 0, length <= 3 * 1024 * 1024 {
                if let body = try? await source.read(offset: offset, length: length), !body.isEmpty {
                    let comments = parseVorbisCommentBlock([UInt8](body))
                    applyVorbisComments(comments, to: &result, fallbackPicture: &commentPicture)
                }
            } else if type == 6, length > 0, length <= 3 * 1024 * 1024, !frontCoverFound {
                if let body = try? await source.read(offset: offset, length: length),
                   let (kind, imgData) = parseFLACPictureBlock([UInt8](body)) {
                    if result.artwork == nil || kind == 3 {
                        result.artwork = imgData
                    }
                    frontCoverFound = (kind == 3)
                }
            }

            offset += Int64(length)
            if isLast { break }
        }

        if result.artwork == nil, let commentPicture {
            result.artwork = commentPicture
        }
        return result
    }

    private static func parseFLACStreamInfoBlock(_ body: [UInt8]) -> FLACStreamDetails? {
        guard body.count >= 18 else { return nil }
        let sampleRate = (Int(body[10]) << 12) | (Int(body[11]) << 4) | (Int(body[12]) >> 4)
        let channels = ((Int(body[12]) >> 1) & 0x07) + 1
        let bitDepth = (((Int(body[12]) & 0x01) << 4) | (Int(body[13]) >> 4)) + 1
        let totalSamples = (UInt64(body[13] & 0x0F) << 32)
            | (UInt64(body[14]) << 24)
            | (UInt64(body[15]) << 16)
            | (UInt64(body[16]) << 8)
            | UInt64(body[17])
        let duration: TimeInterval? = (sampleRate > 0 && totalSamples > 0)
            ? Double(totalSamples) / Double(sampleRate)
            : nil
        return FLACStreamDetails(
            sampleRate: Double(sampleRate),
            channels: channels,
            bitDepth: bitDepth,
            duration: duration
        )
    }

    private static func parseVorbisCommentBlock(_ body: [UInt8]) -> [String: String] {
        var cursor = 0
        func readLE32() -> Int? {
            guard cursor + 4 <= body.count else { return nil }
            defer { cursor += 4 }
            let val = UInt32(body[cursor])
                | (UInt32(body[cursor + 1]) << 8)
                | (UInt32(body[cursor + 2]) << 16)
                | (UInt32(body[cursor + 3]) << 24)
            return Int(exactly: val)
        }
        guard let vendorLen = readLE32(), vendorLen >= 0, cursor + vendorLen <= body.count else { return [:] }
        cursor += vendorLen
        guard let count = readLE32(), count >= 0 else { return [:] }
        var comments: [String: String] = [:]
        for _ in 0..<min(count, 4096) {
            guard let length = readLE32(), length >= 0, cursor + length <= body.count else { break }
            let text = String(decoding: body[cursor..<(cursor + length)], as: UTF8.self)
            cursor += length
            guard let equals = text.firstIndex(of: "=") else { continue }
            let key = text[..<equals].uppercased()
            let value = String(text[text.index(after: equals)...])
            if comments[key] == nil, !value.isEmpty {
                comments[key] = value
            }
        }
        return comments
    }

    private static func applyVorbisComments(
        _ comments: [String: String],
        to result: inout TrackMetadata,
        fallbackPicture: inout Data?
    ) {
        func text(_ keys: String...) -> String? {
            keys.lazy.compactMap { cleanString(comments[$0]) }.first
        }
        func number(_ key: String) -> Int? {
            parseLeadingPositiveInt(comments[key])
        }
        result.title = result.title ?? text("TITLE")
        result.artist = result.artist ?? text("ARTIST")
        result.album = result.album ?? text("ALBUM")
        result.albumArtist = result.albumArtist ?? text("ALBUMARTIST", "ALBUM ARTIST")
        result.genre = result.genre ?? cleanGenre(text("GENRE"))
        result.trackNumber = result.trackNumber ?? number("TRACKNUMBER")
        result.discNumber = result.discNumber ?? number("DISCNUMBER")
        result.lyrics = result.lyrics ?? text("LYRICS", "UNSYNCEDLYRICS")
        if fallbackPicture == nil,
           let b64 = comments["METADATA_BLOCK_PICTURE"],
           let rawPic = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
           let (_, picData) = parseFLACPictureBlock([UInt8](rawPic)) {
            fallbackPicture = picData
        }
    }

    private static func parseFLACPictureBlock(_ body: [UInt8]) -> (Int, Data)? {
        var cursor = 0
        func readBE32() -> Int? {
            guard cursor + 4 <= body.count else { return nil }
            defer { cursor += 4 }
            let val = (UInt32(body[cursor]) << 24)
                | (UInt32(body[cursor + 1]) << 16)
                | (UInt32(body[cursor + 2]) << 8)
                | UInt32(body[cursor + 3])
            return Int(exactly: val)
        }
        guard let kind = readBE32(),
              let mimeLen = readBE32(), mimeLen >= 0, cursor + mimeLen <= body.count else { return nil }
        cursor += mimeLen
        guard let descLen = readBE32(), descLen >= 0, cursor + descLen + 16 <= body.count else { return nil }
        cursor += descLen + 16
        guard let length = readBE32(), length > 0, cursor + length <= body.count else { return nil }
        return (kind, Data(body[cursor..<(cursor + length)]))
    }

    // MARK: - MP3 & ID3v2

    private static func parseMP3(from source: any ByteSource) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        guard let head = try? await source.read(offset: 0, length: 10), head.count >= 4 else { return result }

        var audioStart: Int64 = 0
        if head.count >= 10, head[0] == 0x49, head[1] == 0x44, head[2] == 0x33 {
            let tagSize = syncSafeInt(head[6], head[7], head[8], head[9])
            let readSize = min(10 + tagSize, 3 * 1024 * 1024)
            if let tagData = try? await source.read(offset: 0, length: readSize), !tagData.isEmpty {
                result = parseID3v2Tag(tagData)
            }
            audioStart = Int64(10 + tagSize)
        }

        let totalLen = await source.totalLength
        if let frameWindow = try? await source.read(offset: audioStart, length: 16 * 1024),
           !frameWindow.isEmpty {
            let duration = parseMPEGDuration(
                frameWindow: [UInt8](frameWindow),
                audioStartOffset: audioStart,
                totalFileLength: totalLen
            )
            if duration > 0 {
                result.duration = duration
            }
        }

        // Optional ID3v1 tail fallback when key tags are missing
        if (result.title == nil || result.artist == nil || result.album == nil),
           let totalLen, totalLen >= 128,
           let tail = try? await source.read(offset: totalLen - 128, length: 128),
           tail.count == 128 {
            mergeMetadata(&result, with: parseID3v1Tag(tail))
        }

        return result
    }

    static func parseID3v2Tag(_ data: Data) -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        guard data.count >= 10,
              data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 else {
            return result
        }
        let major = data[3]
        guard major == 2 || major == 3 || major == 4 else { return result }
        let tagFlags = data[5]
        let declaredTagSize = syncSafeInt(data[6], data[7], data[8], data[9])
        let availableBodyEnd = min(data.count, 10 + declaredTagSize)
        guard availableBodyEnd > 10 else { return result }

        var bytes = [UInt8](data[10..<availableBodyEnd])
        if (tagFlags & 0x80) != 0 && major <= 3 {
            bytes = undoID3Unsynchronisation(bytes)
        }

        var cursor = 0
        if major == 3, (tagFlags & 0x40) != 0, bytes.count >= 4 {
            let extSize = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
            if extSize >= 0, 4 + extSize <= bytes.count {
                cursor = 4 + extSize
            }
        } else if major == 4, (tagFlags & 0x40) != 0, bytes.count >= 4 {
            let extSize = syncSafeInt(bytes[0], bytes[1], bytes[2], bytes[3])
            if extSize >= 4, extSize <= bytes.count {
                cursor = extSize
            }
        }

        var frontCoverFound = false

        while cursor < bytes.count {
            let frameID: String
            let frameSize: Int
            var frameFlags: UInt16 = 0
            let headerSize: Int

            if major == 2 {
                guard cursor + 6 <= bytes.count else { break }
                let idBytes = bytes[cursor..<(cursor + 3)]
                if idBytes.allSatisfy({ $0 == 0 }) { break }
                frameID = String(bytes: idBytes, encoding: .ascii) ?? ""
                frameSize = (Int(bytes[cursor + 3]) << 16) | (Int(bytes[cursor + 4]) << 8) | Int(bytes[cursor + 5])
                headerSize = 6
            } else {
                guard cursor + 10 <= bytes.count else { break }
                let idBytes = bytes[cursor..<(cursor + 4)]
                if idBytes.allSatisfy({ $0 == 0 }) { break }
                frameID = String(bytes: idBytes, encoding: .ascii) ?? ""
                if major == 4 {
                    frameSize = syncSafeInt(bytes[cursor + 4], bytes[cursor + 5], bytes[cursor + 6], bytes[cursor + 7])
                } else {
                    let rawSize = (UInt32(bytes[cursor + 4]) << 24)
                        | (UInt32(bytes[cursor + 5]) << 16)
                        | (UInt32(bytes[cursor + 6]) << 8)
                        | UInt32(bytes[cursor + 7])
                    frameSize = Int(exactly: rawSize) ?? -1
                }
                frameFlags = (UInt16(bytes[cursor + 8]) << 8) | UInt16(bytes[cursor + 9])
                headerSize = 10
            }

            guard frameSize > 0, cursor + headerSize + frameSize <= bytes.count else { break }
            var payload = Array(bytes[(cursor + headerSize)..<(cursor + headerSize + frameSize)])
            cursor += headerSize + frameSize

            if major == 4 {
                if (frameFlags & 0x0002) != 0 {
                    payload = undoID3Unsynchronisation(payload)
                }
                if (frameFlags & 0x0001) != 0, payload.count >= 4 {
                    payload.removeFirst(4)
                }
            }
            guard !payload.isEmpty else { continue }

            switch frameID {
            case "TIT2", "TT2":
                result.title = result.title ?? cleanString(decodeID3Text(payload))
            case "TPE1", "TP1":
                result.artist = result.artist ?? cleanString(decodeID3Text(payload))
            case "TALB", "TAL":
                result.album = result.album ?? cleanString(decodeID3Text(payload))
            case "TPE2", "TP2":
                result.albumArtist = result.albumArtist ?? cleanString(decodeID3Text(payload))
            case "TCON", "TCO":
                result.genre = result.genre ?? cleanGenre(decodeID3Text(payload))
            case "TRCK", "TRK":
                result.trackNumber = result.trackNumber ?? parseLeadingPositiveInt(decodeID3Text(payload))
            case "TPOS", "TPA":
                result.discNumber = result.discNumber ?? parseLeadingPositiveInt(decodeID3Text(payload))
            case "USLT", "ULT":
                result.lyrics = result.lyrics ?? cleanString(decodeID3Lyrics(payload))
            case "APIC":
                if !frontCoverFound, let (kind, img) = decodeAPICFrame(payload) {
                    if result.artwork == nil || kind == 3 {
                        result.artwork = img
                    }
                    frontCoverFound = (kind == 3)
                }
            case "PIC":
                if !frontCoverFound, let (kind, img) = decodePICFrame(payload) {
                    if result.artwork == nil || kind == 3 {
                        result.artwork = img
                    }
                    frontCoverFound = (kind == 3)
                }
            default:
                break
            }
        }

        return result
    }

    private static func parseID3v1Tag(_ data: Data) -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        guard data.count == 128, data.prefix(3) == Data([0x54, 0x41, 0x47]) else { return result }
        func field(_ range: Range<Int>) -> String? {
            let slice = data[range]
            let trimmedBytes = slice.prefix { $0 != 0 }
            return cleanString(String(data: Data(trimmedBytes), encoding: .isoLatin1))
        }
        result.title = field(3..<33)
        result.artist = field(33..<63)
        result.album = field(63..<93)
        if data[125] == 0, data[126] > 0 {
            result.trackNumber = Int(data[126])
        }
        let genreIdx = Int(data[127])
        if genreIdx < id3v1Genres.count {
            result.genre = id3v1Genres[genreIdx]
        }
        return result
    }

    private static func decodeID3Text(_ payload: [UInt8]) -> String? {
        guard !payload.isEmpty else { return nil }
        let encoding = payload[0]
        let raw = Array(payload.dropFirst())
        return decodeEncodedString(raw, encoding: encoding)
    }

    private static func decodeID3Lyrics(_ payload: [UInt8]) -> String? {
        guard payload.count >= 4 else { return nil }
        let encoding = payload[0]
        // Bytes 1..3 are ISO-639-2 language code; followed by null-terminated content descriptor.
        let rest = Array(payload.dropFirst(4))
        let (_, textBytes) = splitNullTerminated(rest, encoding: encoding)
        return decodeEncodedString(textBytes, encoding: encoding)
    }

    private static func decodeAPICFrame(_ payload: [UInt8]) -> (Int, Data)? {
        guard payload.count >= 4 else { return nil }
        let encoding = payload[0]
        var idx = 1
        while idx < payload.count, payload[idx] != 0 {
            idx += 1
        }
        guard idx + 2 < payload.count else { return nil }
        let pictureType = Int(payload[idx + 1])
        let descStart = idx + 2
        let (_, imgBytes) = splitNullTerminated(Array(payload[descStart...]), encoding: encoding)
        guard !imgBytes.isEmpty else { return nil }
        return (pictureType, Data(imgBytes))
    }

    private static func decodePICFrame(_ payload: [UInt8]) -> (Int, Data)? {
        guard payload.count >= 6 else { return nil }
        let encoding = payload[0]
        // Bytes 1..3 are 3-char image format (e.g. "PNG", "JPG")
        let pictureType = Int(payload[4])
        let (_, imgBytes) = splitNullTerminated(Array(payload[5...]), encoding: encoding)
        guard !imgBytes.isEmpty else { return nil }
        return (pictureType, Data(imgBytes))
    }

    private static func splitNullTerminated(_ bytes: [UInt8], encoding: UInt8) -> ([UInt8], [UInt8]) {
        if encoding == 1 || encoding == 2 {
            var i = 0
            while i + 1 < bytes.count {
                if bytes[i] == 0 && bytes[i + 1] == 0 {
                    return (Array(bytes[0..<i]), Array(bytes[(i + 2)...]))
                }
                i += 2
            }
            return ([], bytes)
        } else {
            if let zero = bytes.firstIndex(of: 0) {
                return (Array(bytes[..<zero]), Array(bytes[(zero + 1)...]))
            }
            return ([], bytes)
        }
    }

    private static func decodeEncodedString(_ bytes: [UInt8], encoding: UInt8) -> String? {
        var trimmed = bytes
        switch encoding {
        case 0: // ISO-8859-1
            if let zero = trimmed.firstIndex(of: 0) { trimmed = Array(trimmed[..<zero]) }
            return String(bytes: trimmed, encoding: .isoLatin1)
        case 1: // UTF-16 with BOM
            while trimmed.count >= 2 && trimmed[trimmed.count - 1] == 0 && trimmed[trimmed.count - 2] == 0 {
                trimmed.removeLast(2)
            }
            return String(bytes: trimmed, encoding: .utf16)
        case 2: // UTF-16BE without BOM
            while trimmed.count >= 2 && trimmed[trimmed.count - 1] == 0 && trimmed[trimmed.count - 2] == 0 {
                trimmed.removeLast(2)
            }
            return String(bytes: trimmed, encoding: .utf16BigEndian)
        case 3: // UTF-8
            if let zero = trimmed.firstIndex(of: 0) { trimmed = Array(trimmed[..<zero]) }
            return String(bytes: trimmed, encoding: .utf8)
        default:
            return String(bytes: trimmed, encoding: .utf8) ?? String(bytes: trimmed, encoding: .isoLatin1)
        }
    }

    private static func parseMPEGDuration(
        frameWindow: [UInt8],
        audioStartOffset: Int64,
        totalFileLength: Int64?
    ) -> TimeInterval {
        let bitrateMPEG1L1 = [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0]
        let bitrateMPEG1L2 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0]
        let bitrateMPEG1L3 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        let bitrateMPEG2L1 = [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0]
        let bitrateMPEG2L23 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]

        let ratesMPEG1 = [44100, 48000, 32000]
        let ratesMPEG2 = [22050, 24000, 16000]
        let ratesMPEG25 = [11025, 12000, 8000]

        var idx = 0
        while idx + 4 <= frameWindow.count {
            let b0 = frameWindow[idx]
            let b1 = frameWindow[idx + 1]
            let b2 = frameWindow[idx + 2]
            let b3 = frameWindow[idx + 3]

            guard b0 == 0xFF, (b1 & 0xE0) == 0xE0 else {
                idx += 1
                continue
            }
            let versionBits = Int((b1 >> 3) & 0x03)
            let layerBits = Int((b1 >> 1) & 0x03)
            let bitrateIdx = Int((b2 >> 4) & 0x0F)
            let sampleRateIdx = Int((b2 >> 2) & 0x03)
            let padding = Int((b2 >> 1) & 0x01)
            let channelMode = Int((b3 >> 6) & 0x03)

            guard versionBits != 1, layerBits != 0,
                  bitrateIdx != 0, bitrateIdx != 15,
                  sampleRateIdx != 3 else {
                idx += 1
                continue
            }

            let sampleRate: Int = {
                switch versionBits {
                case 3: ratesMPEG1[sampleRateIdx]
                case 2: ratesMPEG2[sampleRateIdx]
                default: ratesMPEG25[sampleRateIdx]
                }
            }()

            let bitrateKbps: Int = {
                if versionBits == 3 { // MPEG 1
                    switch layerBits {
                    case 3: return bitrateMPEG1L1[bitrateIdx]
                    case 2: return bitrateMPEG1L2[bitrateIdx]
                    default: return bitrateMPEG1L3[bitrateIdx]
                    }
                } else {
                    if layerBits == 3 { return bitrateMPEG2L1[bitrateIdx] }
                    return bitrateMPEG2L23[bitrateIdx]
                }
            }()
            guard bitrateKbps > 0, sampleRate > 0 else {
                idx += 1
                continue
            }

            let samplesPerFrame: Int = {
                if layerBits == 3 { return 384 }
                if layerBits == 2 { return 1152 }
                return versionBits == 3 ? 1152 : 576
            }()
            let isMono = (channelMode == 3)
            let sideInfoSize: Int = (versionBits == 3) ? (isMono ? 17 : 32) : (isMono ? 9 : 17)

            // Check Xing / Info header
            let xingOffset = idx + 4 + sideInfoSize
            if xingOffset + 12 <= frameWindow.count {
                let tag = String(bytes: frameWindow[xingOffset..<(xingOffset + 4)], encoding: .ascii)
                if tag == "Xing" || tag == "Info" {
                    let flags = readBEUInt32(frameWindow, at: xingOffset + 4)
                    if (flags & 0x01) != 0 {
                        let frames = readBEUInt32(frameWindow, at: xingOffset + 8)
                        if frames > 0 {
                            return Double(frames) * Double(samplesPerFrame) / Double(sampleRate)
                        }
                    }
                }
            }

            // Check VBRI header
            let vbriOffset = idx + 4 + 32
            if vbriOffset + 18 <= frameWindow.count {
                let tag = String(bytes: frameWindow[vbriOffset..<(vbriOffset + 4)], encoding: .ascii)
                if tag == "VBRI" {
                    let frames = readBEUInt32(frameWindow, at: vbriOffset + 14)
                    if frames > 0 {
                        return Double(frames) * Double(samplesPerFrame) / Double(sampleRate)
                    }
                }
            }

            // Validate next frame header if in window so false sync bytes don't fool CBR calculation
            let bitrateBps = bitrateKbps * 1000
            let frameSize: Int = {
                if layerBits == 3 {
                    return ((12 * bitrateBps) / sampleRate + padding) * 4
                }
                return ((samplesPerFrame / 8) * bitrateBps) / sampleRate + padding
            }()
            if frameSize >= 24, idx + frameSize + 2 <= frameWindow.count {
                let nb0 = frameWindow[idx + frameSize]
                let nb1 = frameWindow[idx + frameSize + 1]
                if nb0 != 0xFF || (nb1 & 0xE0) != 0xE0 {
                    idx += 1
                    continue
                }
            }

            if let totalFileLength, totalFileLength > audioStartOffset + Int64(idx) {
                let audioBytes = totalFileLength - (audioStartOffset + Int64(idx))
                return Double(audioBytes * 8) / Double(bitrateBps)
            }
            return 0
        }
        return 0
    }

    // MARK: - MP4 / M4A (including tail moov)

    private static func parseMP4(from source: any ByteSource) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        let totalLen = await source.totalLength
        var offset: Int64 = 0
        var boxCount = 0

        while boxCount < 256 {
            boxCount += 1
            if let totalLen, offset >= totalLen { break }
            guard let box = await readMP4BoxHeader(from: source, at: offset, containerEnd: totalLen) else {
                break
            }
            if box.type == "moov" {
                await parseMP4Moov(from: source, start: box.payloadOffset, end: box.boxEnd, into: &result)
                break
            }
            guard box.boxEnd > offset else { break }
            offset = box.boxEnd
        }

        return result
    }

    private struct MP4BoxHeader {
        var type: String
        var payloadOffset: Int64
        var boxEnd: Int64
    }

    private static func readMP4BoxHeader(
        from source: any ByteSource,
        at offset: Int64,
        containerEnd: Int64?
    ) async -> MP4BoxHeader? {
        guard let header = try? await source.read(offset: offset, length: 16), header.count >= 8 else {
            return nil
        }
        let b = [UInt8](header)
        let size32 = readBEUInt32(b, at: 0)
        let type = String(bytes: b[4..<8], encoding: .isoLatin1) ?? ""
        var headerSize: Int64 = 8
        var boxSize: Int64
        if size32 == 1 {
            guard b.count >= 16 else { return nil }
            let ext = readBEUInt64(b, at: 8)
            guard ext >= 16, let signed = Int64(exactly: ext) else { return nil }
            boxSize = signed
            headerSize = 16
        } else if size32 == 0 {
            guard let containerEnd, containerEnd > offset else { return nil }
            boxSize = containerEnd - offset
        } else {
            boxSize = Int64(size32)
        }
        guard boxSize >= headerSize else { return nil }
        let boxEnd = min(offset + boxSize, containerEnd ?? (offset + boxSize))
        return MP4BoxHeader(type: type, payloadOffset: offset + headerSize, boxEnd: boxEnd)
    }

    private static func parseMP4Moov(
        from source: any ByteSource,
        start: Int64,
        end: Int64,
        into result: inout TrackMetadata
    ) async {
        var offset = start
        var count = 0
        while offset + 8 <= end, count < 256 {
            count += 1
            guard let box = await readMP4BoxHeader(from: source, at: offset, containerEnd: end) else { break }
            if box.type == "mvhd" {
                let len = Int(min(box.boxEnd - box.payloadOffset, 128))
                if len >= 20, let payload = try? await source.read(offset: box.payloadOffset, length: len) {
                    let b = [UInt8](payload)
                    let version = b[0]
                    if version == 0, b.count >= 20 {
                        let timescale = readBEUInt32(b, at: 12)
                        let rawDuration = readBEUInt32(b, at: 16)
                        if timescale > 0, rawDuration > 0 {
                            result.duration = Double(rawDuration) / Double(timescale)
                        }
                    } else if version == 1, b.count >= 32 {
                        let timescale = readBEUInt32(b, at: 20)
                        let rawDuration = readBEUInt64(b, at: 24)
                        if timescale > 0, rawDuration > 0 {
                            result.duration = Double(rawDuration) / Double(timescale)
                        }
                    }
                }
            } else if box.type == "udta" {
                let udtaLen = box.boxEnd - box.payloadOffset
                if udtaLen > 0, udtaLen <= 3 * 1024 * 1024,
                   let udtaData = try? await source.read(offset: box.payloadOffset, length: Int(udtaLen)) {
                    parseMP4Udta(udtaData, into: &result)
                }
            }
            guard box.boxEnd > offset else { break }
            offset = box.boxEnd
        }
    }

    private static func parseMP4Udta(_ data: Data, into result: inout TrackMetadata) {
        let b = [UInt8](data)
        var offset = 0
        while offset + 8 <= b.count {
            guard let (type, pStart, bEnd) = readInMemoryMP4Box(b, at: offset, end: b.count) else { break }
            if type == "meta" {
                // FullBox header is 4 bytes (version + flags).
                let metaStart: Int
                if pStart + 8 <= bEnd,
                   let probe = String(bytes: b[(pStart + 4)..<(pStart + 8)], encoding: .isoLatin1),
                   ["hdlr", "ilst", "free", "mhdr"].contains(probe) {
                    metaStart = pStart + 4
                } else if pStart + 4 <= bEnd,
                          b[pStart] == 0 && b[pStart + 1] == 0 && b[pStart + 2] == 0 && b[pStart + 3] == 0 {
                    metaStart = pStart + 4
                } else {
                    metaStart = pStart
                }
                parseMP4Meta(b, start: metaStart, end: bEnd, into: &result)
            }
            guard bEnd > offset else { break }
            offset = bEnd
        }
    }

    private static func parseMP4Meta(_ b: [UInt8], start: Int, end: Int, into result: inout TrackMetadata) {
        var offset = start
        while offset + 8 <= end {
            guard let (type, pStart, bEnd) = readInMemoryMP4Box(b, at: offset, end: end) else { break }
            if type == "ilst" {
                parseMP4Ilst(b, start: pStart, end: bEnd, into: &result)
                return
            }
            guard bEnd > offset else { break }
            offset = bEnd
        }
    }

    private static func parseMP4Ilst(_ b: [UInt8], start: Int, end: Int, into result: inout TrackMetadata) {
        var offset = start
        while offset + 8 <= end {
            guard let (atomType, pStart, bEnd) = readInMemoryMP4Box(b, at: offset, end: end) else { break }
            var inner = pStart
            while inner + 8 <= bEnd {
                guard let (childType, cStart, cEnd) = readInMemoryMP4Box(b, at: inner, end: bEnd) else { break }
                if childType == "data", cStart + 8 <= cEnd {
                    let dataType = readBEUInt32(b, at: cStart)
                    let valueBytes = Array(b[(cStart + 8)..<cEnd])
                    applyMP4IlstValue(atomType: atomType, dataType: dataType, value: valueBytes, to: &result)
                }
                guard cEnd > inner else { break }
                inner = cEnd
            }
            guard bEnd > offset else { break }
            offset = bEnd
        }
    }

    private static func applyMP4IlstValue(
        atomType: String,
        dataType: UInt32,
        value: [UInt8],
        to result: inout TrackMetadata
    ) {
        func textValue() -> String? {
            if dataType == 2 {
                return cleanString(String(bytes: value, encoding: .utf16BigEndian))
            }
            return cleanString(String(bytes: value, encoding: .utf8) ?? String(bytes: value, encoding: .isoLatin1))
        }

        switch atomType {
        case "\u{00A9}nam":
            result.title = result.title ?? textValue()
        case "\u{00A9}ART":
            result.artist = result.artist ?? textValue()
        case "\u{00A9}alb":
            result.album = result.album ?? textValue()
        case "aART":
            result.albumArtist = result.albumArtist ?? textValue()
        case "\u{00A9}gen":
            result.genre = result.genre ?? cleanGenre(textValue())
        case "gnre":
            if result.genre == nil, value.count >= 2 {
                let code = Int(value[0]) << 8 | Int(value[1])
                if code >= 1, (code - 1) < id3v1Genres.count {
                    result.genre = id3v1Genres[code - 1]
                }
            }
        case "trkn":
            if result.trackNumber == nil, value.count >= 4 {
                let n = (Int(value[2]) << 8) | Int(value[3])
                if n > 0 { result.trackNumber = n }
            }
        case "disk":
            if result.discNumber == nil, value.count >= 4 {
                let n = (Int(value[2]) << 8) | Int(value[3])
                if n > 0 { result.discNumber = n }
            }
        case "\u{00A9}lyr":
            result.lyrics = result.lyrics ?? textValue()
        case "covr":
            if result.artwork == nil, !value.isEmpty {
                result.artwork = Data(value)
            }
        default:
            break
        }
    }

    private static func readInMemoryMP4Box(_ b: [UInt8], at offset: Int, end: Int) -> (type: String, payloadStart: Int, boxEnd: Int)? {
        guard offset + 8 <= end else { return nil }
        let size32 = readBEUInt32(b, at: offset)
        let type = String(bytes: b[(offset + 4)..<(offset + 8)], encoding: .isoLatin1) ?? ""
        var headerSize = 8
        let boxSize: Int
        if size32 == 1 {
            guard offset + 16 <= end else { return nil }
            let ext = readBEUInt64(b, at: offset + 8)
            guard ext >= 16, let signed = Int(exactly: ext) else { return nil }
            boxSize = signed
            headerSize = 16
        } else if size32 == 0 {
            boxSize = end - offset
        } else {
            boxSize = Int(size32)
        }
        guard boxSize >= headerSize else { return nil }
        let boxEnd = min(offset + boxSize, end)
        return (type, offset + headerSize, boxEnd)
    }

    // MARK: - Ogg / Opus

    private static func parseOgg(from source: any ByteSource, isOpus: Bool) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        var offset: Int64 = 0
        var pageCount = 0
        var currentPacket = Data()
        var packetIndex = 0
        var sampleRate: Int = isOpus ? 48000 : 0
        var preSkip: Int = 0
        var fallbackPicture: Data?
        var parsedCommentHeader = false

        while pageCount < 256 && !parsedCommentHeader {
            pageCount += 1
            guard let headerData = try? await source.read(offset: offset, length: 27),
                  headerData.count == 27 else {
                break
            }
            let h = [UInt8](headerData)
            guard h[0] == 0x4F, h[1] == 0x67, h[2] == 0x67, h[3] == 0x53 else { break } // "OggS"
            let segCount = Int(h[26])
            let pageHeaderLen = 27 + segCount
            guard let lacingData = try? await source.read(offset: offset + 27, length: segCount),
                  lacingData.count == segCount else {
                break
            }
            let lacing = [UInt8](lacingData)
            let bodySize = lacing.reduce(0) { $0 + Int($1) }
            guard let bodyData = try? await source.read(offset: offset + Int64(pageHeaderLen), length: bodySize),
                  bodyData.count == bodySize else {
                break
            }
            offset += Int64(pageHeaderLen + bodySize)

            var bodyCursor = 0
            for segLenU8 in lacing {
                let segLen = Int(segLenU8)
                guard bodyCursor + segLen <= bodyData.count else { break }
                if segLen > 0 {
                    currentPacket.append(bodyData[bodyCursor..<(bodyCursor + segLen)])
                }
                bodyCursor += segLen
                if segLen < 255 {
                    if packetIndex == 0 {
                        if currentPacket.starts(with: Data("OpusHead".utf8)), currentPacket.count >= 12 {
                            let pb = [UInt8](currentPacket)
                            preSkip = Int(pb[10]) | (Int(pb[11]) << 8)
                            sampleRate = 48000
                        } else if currentPacket.count >= 16,
                                  currentPacket[0] == 0x01,
                                  currentPacket[1..<7] == Data("vorbis".utf8) {
                            let pb = [UInt8](currentPacket)
                            sampleRate = Int(pb[12]) | (Int(pb[13]) << 8) | (Int(pb[14]) << 16) | (Int(pb[15]) << 24)
                        }
                    } else if packetIndex == 1 {
                        if currentPacket.starts(with: Data("OpusTags".utf8)), currentPacket.count > 8 {
                            let comments = parseVorbisCommentBlock([UInt8](currentPacket.dropFirst(8)))
                            applyVorbisComments(comments, to: &result, fallbackPicture: &fallbackPicture)
                        } else if currentPacket.count > 7,
                                  currentPacket[0] == 0x03,
                                  currentPacket[1..<7] == Data("vorbis".utf8) {
                            let comments = parseVorbisCommentBlock([UInt8](currentPacket.dropFirst(7)))
                            applyVorbisComments(comments, to: &result, fallbackPicture: &fallbackPicture)
                        }
                        parsedCommentHeader = true
                    }
                    currentPacket.removeAll(keepingCapacity: true)
                    packetIndex += 1
                    if parsedCommentHeader { break }
                }
            }
        }

        if result.artwork == nil, let fallbackPicture {
            result.artwork = fallbackPicture
        }

        // Tail seek for last OggS granule position -> duration
        if sampleRate > 0, let totalLen = await source.totalLength, totalLen > 27 {
            let tailSize = Int(min(65_536, totalLen))
            let tailStart = totalLen - Int64(tailSize)
            if let tail = try? await source.read(offset: tailStart, length: tailSize), tail.count >= 27 {
                let tb = [UInt8](tail)
                var pos = tb.count - 27
                while pos >= 0 {
                    if tb[pos] == 0x4F && tb[pos + 1] == 0x67 && tb[pos + 2] == 0x67 && tb[pos + 3] == 0x53 && tb[pos + 4] == 0 {
                        let granule = readLEUInt64(tb, at: pos + 6)
                        if granule != UInt64.max && granule > 0 {
                            let effectiveSamples = isOpus ? max(Int64(granule) - Int64(preSkip), 0) : Int64(granule)
                            result.duration = Double(effectiveSamples) / Double(sampleRate)
                            break
                        }
                    }
                    pos -= 1
                }
            }
        }

        return result
    }

    // MARK: - WAV

    private static func parseWAV(from source: any ByteSource) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        let totalLen = await source.totalLength
        var offset: Int64 = 12 // after "RIFF" + size + "WAVE"
        var byteRate: UInt32 = 0
        var dataSize: UInt32 = 0
        var chunkCount = 0

        while chunkCount < 256 {
            chunkCount += 1
            if let totalLen, offset + 8 > totalLen { break }
            guard let chunkHeader = try? await source.read(offset: offset, length: 8),
                  chunkHeader.count == 8 else {
                break
            }
            let h = [UInt8](chunkHeader)
            let chunkID = String(bytes: h[0..<4], encoding: .isoLatin1) ?? ""
            let chunkSize = readLEUInt32(h, at: 4)
            let payloadOffset = offset + 8
            let paddedSize = Int64(chunkSize) + (Int64(chunkSize) & 1)

            if chunkID == "fmt ", chunkSize >= 16 {
                if let fmt = try? await source.read(offset: payloadOffset, length: 16), fmt.count >= 16 {
                    let fb = [UInt8](fmt)
                    byteRate = readLEUInt32(fb, at: 8)
                }
            } else if chunkID == "data" {
                dataSize = chunkSize
            } else if chunkID == "LIST", chunkSize >= 4, chunkSize <= 1024 * 1024 {
                if let listData = try? await source.read(offset: payloadOffset, length: Int(chunkSize)),
                   listData.count >= 4,
                   listData.prefix(4) == Data("INFO".utf8) {
                    parseRIFFInfoList([UInt8](listData.dropFirst(4)), into: &result)
                }
            } else if chunkID.caseInsensitiveCompare("id3 ") == .orderedSame,
                      chunkSize >= 10,
                      chunkSize <= 3 * 1024 * 1024 {
                if let id3 = try? await source.read(offset: payloadOffset, length: Int(chunkSize)) {
                    mergeMetadata(&result, with: parseID3v2Tag(id3))
                }
            }

            offset = payloadOffset + paddedSize
        }

        if byteRate > 0, dataSize > 0 {
            result.duration = Double(dataSize) / Double(byteRate)
        }
        return result
    }

    private static func parseRIFFInfoList(_ bytes: [UInt8], into result: inout TrackMetadata) {
        var cursor = 0
        while cursor + 8 <= bytes.count {
            let id = String(bytes: bytes[cursor..<(cursor + 4)], encoding: .isoLatin1) ?? ""
            let size = Int(readLEUInt32(bytes, at: cursor + 4))
            cursor += 8
            guard size >= 0, cursor + size <= bytes.count else { break }
            let rawSlice = bytes[cursor..<(cursor + size)]
            let trimmed = rawSlice.prefix { $0 != 0 }
            let value = cleanString(String(bytes: trimmed, encoding: .utf8) ?? String(bytes: trimmed, encoding: .isoLatin1))
            switch id {
            case "INAM": result.title = result.title ?? value
            case "IART": result.artist = result.artist ?? value
            case "IPRD": result.album = result.album ?? value
            case "IGNR": result.genre = result.genre ?? cleanGenre(value)
            case "ITRK": result.trackNumber = result.trackNumber ?? parseLeadingPositiveInt(value)
            default: break
            }
            cursor += size + (size & 1)
        }
    }

    // MARK: - AIFF

    private static func parseAIFF(from source: any ByteSource) async -> TrackMetadata {
        var result = TrackMetadata(duration: 0)
        let totalLen = await source.totalLength
        var offset: Int64 = 12 // after "FORM" + size + "AIFF"/"AIFC"
        var chunkCount = 0

        while chunkCount < 256 {
            chunkCount += 1
            if let totalLen, offset + 8 > totalLen { break }
            guard let chunkHeader = try? await source.read(offset: offset, length: 8),
                  chunkHeader.count == 8 else {
                break
            }
            let h = [UInt8](chunkHeader)
            let chunkID = String(bytes: h[0..<4], encoding: .isoLatin1) ?? ""
            let chunkSize = readBEUInt32(h, at: 4)
            let payloadOffset = offset + 8
            let paddedSize = Int64(chunkSize) + (Int64(chunkSize) & 1)

            if chunkID == "COMM", chunkSize >= 18 {
                if let comm = try? await source.read(offset: payloadOffset, length: 18), comm.count >= 18 {
                    let cb = [UInt8](comm)
                    let numSampleFrames = readBEUInt32(cb, at: 2)
                    let sampleRate = decodeIEEE80Extended([UInt8](cb[8..<18]))
                    if sampleRate > 0, numSampleFrames > 0 {
                        result.duration = Double(numSampleFrames) / sampleRate
                    }
                }
            } else if chunkID == "NAME", chunkSize > 0, chunkSize <= 65536 {
                if let nameData = try? await source.read(offset: payloadOffset, length: Int(chunkSize)) {
                    result.title = result.title ?? cleanString(String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1))
                }
            } else if chunkID == "AUTH", chunkSize > 0, chunkSize <= 65536 {
                if let authData = try? await source.read(offset: payloadOffset, length: Int(chunkSize)) {
                    result.artist = result.artist ?? cleanString(String(data: authData, encoding: .utf8) ?? String(data: authData, encoding: .isoLatin1))
                }
            } else if chunkID == "ID3 ", chunkSize >= 10, chunkSize <= 3 * 1024 * 1024 {
                if let id3 = try? await source.read(offset: payloadOffset, length: Int(chunkSize)) {
                    mergeMetadata(&result, with: parseID3v2Tag(id3))
                }
            }

            offset = payloadOffset + paddedSize
        }

        return result
    }

    private static func decodeIEEE80Extended(_ bytes: [UInt8]) -> Double {
        guard bytes.count == 10 else { return 0 }
        let sign = (bytes[0] & 0x80) != 0
        let exponent = ((Int(bytes[0] & 0x7F) << 8) | Int(bytes[1]))
        let mantissa = readBEUInt64(bytes, at: 2)
        if exponent == 0 && mantissa == 0 { return 0 }
        if exponent == 0x7FFF { return 0 }
        let value = ldexp(Double(mantissa), exponent - 16383 - 63)
        return sign ? -value : value
    }

    // MARK: - Shared Utilities

    private static func mergeMetadata(_ target: inout TrackMetadata, with incoming: TrackMetadata) {
        target.title = target.title ?? incoming.title
        target.artist = target.artist ?? incoming.artist
        target.album = target.album ?? incoming.album
        target.albumArtist = target.albumArtist ?? incoming.albumArtist
        target.genre = target.genre ?? incoming.genre
        target.trackNumber = target.trackNumber ?? incoming.trackNumber
        target.discNumber = target.discNumber ?? incoming.discNumber
        if target.duration <= 0, incoming.duration > 0 {
            target.duration = incoming.duration
        }
        target.artwork = target.artwork ?? incoming.artwork
        target.lyrics = target.lyrics ?? incoming.lyrics
    }

    private static func syncSafeInt(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Int {
        (Int(b0 & 0x7F) << 21) | (Int(b1 & 0x7F) << 14) | (Int(b2 & 0x7F) << 7) | Int(b3 & 0x7F)
    }

    private static func undoID3Unsynchronisation(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            out.append(bytes[i])
            if bytes[i] == 0xFF, i + 1 < bytes.count, bytes[i + 1] == 0x00 {
                i += 2
            } else {
                i += 1
            }
        }
        return out
    }

    private static func readBEUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readBEUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var val: UInt64 = 0
        for i in 0..<8 {
            val = (val << 8) | UInt64(bytes[offset + i])
        }
        return val
    }

    private static func readLEUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readLEUInt64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var val: UInt64 = 0
        for i in (0..<8).reversed() {
            val = (val << 8) | UInt64(bytes[offset + i])
        }
        return val
    }

    private static func cleanString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func parseLeadingPositiveInt(_ value: String?) -> Int? {
        guard let cleaned = cleanString(value) else { return nil }
        let digits = cleaned.prefix { $0.isNumber }
        guard let num = Int(digits), num > 0 else { return nil }
        return num
    }

    private static func cleanGenre(_ value: String?) -> String? {
        guard var text = cleanString(value) else { return nil }
        if text.hasPrefix("("), let close = text.firstIndex(of: ")") {
            let inside = text[text.index(after: text.startIndex)..<close]
            if !inside.isEmpty, inside.allSatisfy(\.isNumber) {
                let after = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty {
                    text = after
                } else if let idx = Int(inside), idx >= 0, idx < id3v1Genres.count {
                    text = id3v1Genres[idx]
                }
            }
        }
        return text
    }

    private static let id3v1Genres: [String] = [
        "Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop",
        "Jazz", "Metal", "New Age", "Oldies", "Other", "Pop", "R&B", "Rap",
        "Reggae", "Rock", "Techno", "Industrial", "Alternative", "Ska", "Death Metal", "Pranks",
        "Soundtrack", "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance",
        "Classical", "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise",
        "Alt. Rock", "Bass", "Soul", "Punk", "Space", "Meditative", "Instrumental Pop", "Instrumental Rock",
        "Ethnic", "Gothic", "Darkwave", "Techno-Industrial", "Electronic", "Pop-Folk", "Eurodance", "Dream",
        "Southern Rock", "Comedy", "Cult", "Gangsta", "Top 40", "Christian Rap", "Pop/Funk", "Jungle",
        "Native American", "Cabaret", "New Wave", "Psychedelic", "Rave", "Showtunes", "Trailer", "Lo-Fi",
        "Tribal", "Acid Punk", "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll", "Hard Rock"
    ]
}
