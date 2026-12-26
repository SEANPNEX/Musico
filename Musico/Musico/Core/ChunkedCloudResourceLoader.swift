import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// `AVAssetResourceLoaderDelegate` that streams remote audio over bounded 2 MB HTTP Range
/// requests with a 16 MB in-memory LRU chunk cache so large cloud tracks start immediately
/// and never trigger CDN throttling or unbounded full-file buffering.
final class ChunkedCloudResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let chunkSize: Int64 = 2 * 1024 * 1024
    static let maxCacheBytes = 16 * 1024 * 1024

    private struct CachedChunk {
        let data: Data
        var accessOrder: UInt64
    }

    private let headers: [String: String]
    private let fileExtension: String
    private let fallbackURLs: [URL]
    private let session: URLSession
    private let ownsSession: Bool

    var onInitialChunkAvailable: (@Sendable (Data) -> Void)?
    var onTerminalLoadFailure: (@Sendable (String) -> Void)?

    private let lock = NSLock()
    private var preferredCandidateIndex = 0
    private var knownTotalLength: Int64?
    private var chunkCache: [Int64: CachedChunk] = [:]
    private var cachedBytesCount = 0
    private var accessCounter: UInt64 = 0
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var didEmitInitialChunk = false
    private var didReportTerminalFailure = false
    private var isCancelled = false

    init(
        headers: [String: String],
        contentLength: Int64?,
        fileExtension: String,
        fallbackURLs: [URL] = [],
        session: URLSession? = nil
    ) {
        self.headers = headers
        self.knownTotalLength = (contentLength ?? 0) > 0 ? contentLength : nil
        self.fileExtension = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        var dedupedFallbacks: [URL] = []
        var seen: Set<String> = []
        for url in fallbackURLs {
            let key = url.absoluteString
            if !key.isEmpty && seen.insert(key).inserted {
                dedupedFallbacks.append(url)
            }
        }
        self.fallbackURLs = dedupedFallbacks
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 300
            config.httpMaximumConnectionsPerHost = 4
            self.session = URLSession(configuration: config)
            self.ownsSession = true
        }
        super.init()
    }

    static func resourceURL(for url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if components.scheme?.lowercased() == "http" {
            components.scheme = "musico-stream-http"
        } else {
            components.scheme = "musico-stream"
        }
        return components.url ?? url
    }

    static func originalURL(for resourceURL: URL) -> URL? {
        guard var components = URLComponents(url: resourceURL, resolvingAgainstBaseURL: false) else { return nil }
        switch components.scheme?.lowercased() {
        case "musico-stream":
            components.scheme = "https"
        case "musico-stream-http":
            components.scheme = "http"
        default:
            return nil
        }
        return components.url
    }

    func cancelAll() {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            isCancelled = true
            onInitialChunkAvailable = nil
            onTerminalLoadFailure = nil
            let all = Array(activeTasks.values)
            activeTasks.removeAll()
            chunkCache.removeAll()
            cachedBytesCount = 0
            return all
        }
        for task in tasksToCancel {
            task.cancel()
        }
        if ownsSession {
            session.invalidateAndCancel()
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let requestURL = loadingRequest.request.url,
              let sourceURL = Self.originalURL(for: requestURL) else {
            return false
        }

        let requestID = ObjectIdentifier(loadingRequest)
        lock.lock()
        if isCancelled {
            lock.unlock()
            return false
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.removeTask(id: requestID) }
            await self.handle(loadingRequest: loadingRequest, sourceURL: sourceURL)
        }
        activeTasks[requestID] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let requestID = ObjectIdentifier(loadingRequest)
        let task = lock.withLock { activeTasks.removeValue(forKey: requestID) }
        task?.cancel()
    }

    // MARK: - Request Handling

    private func handle(loadingRequest: AVAssetResourceLoadingRequest, sourceURL: URL) async {
        do {
            try Task.checkCancellation()

            if let infoRequest = loadingRequest.contentInformationRequest,
               loadingRequest.dataRequest == nil {
                if getKnownTotal() == nil {
                    _ = try await fetchAndCacheChunk(
                        chunkIndex: 0,
                        sourceURL: sourceURL,
                        infoRequest: infoRequest,
                        onBytes: nil
                    )
                } else {
                    populateContentInfo(infoRequest, mimeType: nil, totalLength: getKnownTotal())
                }
                try Task.checkCancellation()
                loadingRequest.finishLoading()
                return
            }

            guard let dataRequest = loadingRequest.dataRequest else {
                if let infoRequest = loadingRequest.contentInformationRequest {
                    populateContentInfo(infoRequest, mimeType: nil, totalLength: getKnownTotal())
                }
                loadingRequest.finishLoading()
                return
            }

            final class StreamCursorState: @unchecked Sendable {
                var cursor: Int64
                var populatedInfo: Bool = false

                init(cursor: Int64) {
                    self.cursor = cursor
                }
            }

            let streamState = StreamCursorState(cursor: dataRequest.currentOffset)
            let requestsAllToEnd = dataRequest.requestsAllDataToEndOfResource
            let targetEnd = requestsAllToEnd ? Int64.max : (dataRequest.requestedOffset + Int64(dataRequest.requestedLength))

            if !requestsAllToEnd && streamState.cursor >= targetEnd {
                if let infoRequest = loadingRequest.contentInformationRequest {
                    populateContentInfo(infoRequest, mimeType: nil, totalLength: getKnownTotal())
                }
                loadingRequest.finishLoading()
                return
            }

            while !Task.isCancelled {
                if !requestsAllToEnd && streamState.cursor >= targetEnd {
                    break
                }
                if requestsAllToEnd, let knownTotal = getKnownTotal(), streamState.cursor >= knownTotal {
                    break
                }

                let chunkIndex = streamState.cursor / Self.chunkSize
                let chunkStart = chunkIndex * Self.chunkSize

                if let cached = cachedChunk(for: chunkIndex) {
                    if !streamState.populatedInfo, let infoRequest = loadingRequest.contentInformationRequest {
                        populateContentInfo(infoRequest, mimeType: nil, totalLength: getKnownTotal() ?? Int64(cached.count))
                        streamState.populatedInfo = true
                    }
                    let offsetInChunk = Int(streamState.cursor - chunkStart)
                    if offsetInChunk >= cached.count {
                        break
                    }
                    let maxEndInChunk: Int
                    if requestsAllToEnd {
                        maxEndInChunk = cached.count
                    } else {
                        maxEndInChunk = min(cached.count, Int(min(targetEnd - chunkStart, Int64(cached.count))))
                    }
                    if maxEndInChunk > offsetInChunk {
                        let slice = cached.subdata(in: offsetInChunk..<maxEndInChunk)
                        dataRequest.respond(with: slice)
                        streamState.cursor += Int64(slice.count)
                    }
                    if Int64(cached.count) < Self.chunkSize && maxEndInChunk >= cached.count {
                        break
                    }
                    continue
                }

                let infoToPopulate = streamState.populatedInfo ? nil : loadingRequest.contentInformationRequest
                let chunkData = try await fetchAndCacheChunk(
                    chunkIndex: chunkIndex,
                    sourceURL: sourceURL,
                    infoRequest: infoToPopulate,
                    onBytes: { chunkBytes, startOffsetInChunk in
                        if infoToPopulate != nil {
                            streamState.populatedInfo = true
                        }
                        let currentChunkOffset = Int(streamState.cursor - chunkStart)
                        let availableEnd = startOffsetInChunk + chunkBytes.count
                        guard availableEnd > currentChunkOffset else { return }

                        let sliceEnd: Int
                        if requestsAllToEnd {
                            sliceEnd = availableEnd
                        } else {
                            let neededEnd = Int(min(targetEnd - chunkStart, Int64(availableEnd)))
                            sliceEnd = neededEnd
                        }
                        if sliceEnd > currentChunkOffset {
                            let localStart = max(0, currentChunkOffset - startOffsetInChunk)
                            let localEnd = sliceEnd - startOffsetInChunk
                            if localEnd > localStart {
                                let slice: Data
                                if localStart == 0 && localEnd == chunkBytes.count {
                                    slice = chunkBytes
                                } else {
                                    let base = chunkBytes.startIndex
                                    slice = Data(chunkBytes[(base + localStart)..<(base + localEnd)])
                                }
                                dataRequest.respond(with: slice)
                                streamState.cursor += Int64(slice.count)
                            }
                        }
                    }
                )
                if infoToPopulate != nil {
                    streamState.populatedInfo = true
                }
                if Int64(chunkData.count) < Self.chunkSize {
                    break
                }
            }

            if Task.isCancelled { return }
            loadingRequest.finishLoading()
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return
            }
            loadingRequest.finishLoading(with: error)
            let failureHandler: (@Sendable (String) -> Void)? = lock.withLock {
                guard !isCancelled, !didReportTerminalFailure else { return nil }
                didReportTerminalFailure = true
                return onTerminalLoadFailure
            }
            failureHandler?(error.localizedDescription)
        }
    }

    private func orderedCandidates(primary: URL) -> [(index: Int, url: URL)] {
        var all: [URL] = []
        var seen: Set<String> = []
        for candidate in [primary] + fallbackURLs {
            let key = candidate.absoluteString
            if !key.isEmpty && seen.insert(key).inserted {
                all.append(candidate)
            }
        }
        guard !all.isEmpty else { return [] }
        let preferred = lock.withLock { preferredCandidateIndex }
        var indices = Array(all.indices)
        if preferred > 0 && preferred < all.count {
            indices.removeAll { $0 == preferred }
            indices.insert(preferred, at: 0)
        }
        return indices.map { (index: $0, url: all[$0]) }
    }

    private final class ChunkFetchAccumulator: @unchecked Sendable {
        var fullChunk = Data()
        var chunkOffset = 0
        var didPopulateInfo = false
    }

    func fetchAndCacheChunk(
        chunkIndex: Int64,
        sourceURL: URL,
        infoRequest: AVAssetResourceLoadingContentInformationRequest?,
        onBytes: (@Sendable (Data, Int) -> Void)?
    ) async throws -> Data {
        try Task.checkCancellation()
        let chunkStart = chunkIndex * Self.chunkSize
        let knownTotal = getKnownTotal()
        let chunkEnd: Int64
        if let knownTotal {
            guard chunkStart < knownTotal else { return Data() }
            chunkEnd = min(chunkStart + Self.chunkSize - 1, knownTotal - 1)
        } else {
            chunkEnd = chunkStart + Self.chunkSize - 1
        }

        let candidates = orderedCandidates(primary: sourceURL)
        guard !candidates.isEmpty else {
            throw CloudSourceError.noPlayableStream
        }

        let accumulator = ChunkFetchAccumulator()
        var lastError: Error?

        for candidate in candidates {
            try Task.checkCancellation()
            let reqStart = chunkStart + Int64(accumulator.chunkOffset)
            if let currentTotal = getKnownTotal(), reqStart >= currentTotal {
                break
            }
            let effectiveEnd: Int64
            if let currentTotal = getKnownTotal() {
                effectiveEnd = min(chunkStart + Self.chunkSize - 1, currentTotal - 1)
            } else {
                effectiveEnd = chunkEnd
            }

            var req = URLRequest(url: candidate.url)
            for (key, value) in headers {
                req.setValue(value, forHTTPHeaderField: key)
            }
            req.setValue("bytes=\(reqStart)-\(effectiveEnd)", forHTTPHeaderField: "Range")

            do {
                let http = try await ChunkedURLSessionStream.stream(
                    request: req,
                    session: session,
                    onResponse: { [self] http in
                        let contentTypeHeader = http.value(forHTTPHeaderField: "Content-Type")
                        if let ct = contentTypeHeader?.lowercased(), ct.contains("text/html") {
                            throw CloudSourceError.noPlayableStream
                        }
                        guard http.statusCode == 206 || (http.statusCode == 200 && reqStart == 0) else {
                            if http.statusCode == 200 && reqStart > 0 {
                                throw CloudSourceError.networkError("Server ignored Range header.")
                            }
                            throw CloudSourceError.networkError(L10n.trNonisolated("Stream returned HTTP %@.", String(http.statusCode)))
                        }

                        if let rangeTotal = Self.parseContentRangeTotal(http.value(forHTTPHeaderField: "Content-Range")) {
                            self.setKnownTotal(rangeTotal)
                        } else if http.statusCode == 200, http.expectedContentLength > 0 {
                            self.setKnownTotal(http.expectedContentLength)
                        }

                        if !accumulator.didPopulateInfo, let infoRequest {
                            self.populateContentInfo(infoRequest, mimeType: contentTypeHeader, totalLength: self.getKnownTotal())
                            accumulator.didPopulateInfo = true
                        }
                        return true
                    },
                    onChunk: { chunk in
                        if Task.isCancelled { throw CancellationError() }
                        onBytes?(chunk, accumulator.chunkOffset)
                        accumulator.fullChunk.append(chunk)
                        accumulator.chunkOffset += chunk.count
                        return true
                    }
                )

                if http.statusCode == 200, reqStart == 0, getKnownTotal() == nil, !accumulator.fullChunk.isEmpty {
                    setKnownTotal(Int64(accumulator.fullChunk.count))
                }

                lock.withLock {
                    preferredCandidateIndex = candidate.index
                }
                lastError = nil
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                lastError = error
                continue
            }
        }

        if let lastError {
            throw lastError
        }

        if !accumulator.fullChunk.isEmpty && !Task.isCancelled {
            storeChunk(accumulator.fullChunk, for: chunkIndex)
        }
        return accumulator.fullChunk
    }

    private func populateContentInfo(
        _ infoRequest: AVAssetResourceLoadingContentInformationRequest,
        mimeType: String?,
        totalLength: Int64?
    ) {
        infoRequest.contentType = resolvedUTI(mimeType: mimeType)
        infoRequest.isByteRangeAccessSupported = true
        if let totalLength, totalLength > 0 {
            infoRequest.contentLength = totalLength
        }
    }

    private func resolvedUTI(mimeType: String?) -> String {
        if !fileExtension.isEmpty, let byExt = UTType(filenameExtension: fileExtension), byExt.conforms(to: .audiovisualContent) {
            return byExt.identifier
        }
        if let mime = mimeType?.split(separator: ";").first.map({ String($0).trimmingCharacters(in: .whitespacesAndNewlines) }),
           !mime.isEmpty,
           let byMime = UTType(mimeType: mime) {
            return byMime.identifier
        }
        return UTType.mpeg4Audio.identifier
    }

    // MARK: - Helpers & LRU Cache

    private func removeTask(id: ObjectIdentifier) {
        lock.withLock {
            _ = activeTasks.removeValue(forKey: id)
        }
    }

    private func getKnownTotal() -> Int64? {
        lock.withLock { knownTotalLength }
    }

    private func setKnownTotal(_ total: Int64) {
        guard total > 0 else { return }
        lock.withLock {
            if knownTotalLength == nil {
                knownTotalLength = total
            }
        }
    }

    private func cachedChunk(for index: Int64) -> Data? {
        lock.withLock {
            guard var entry = chunkCache[index] else { return nil }
            accessCounter += 1
            entry.accessOrder = accessCounter
            chunkCache[index] = entry
            return entry.data
        }
    }

    private func storeChunk(_ data: Data, for index: Int64) {
        let shouldEmitInitial: Bool = lock.withLock {
            if index == 0, !didEmitInitialChunk {
                didEmitInitialChunk = true
                return true
            }
            return false
        }
        if shouldEmitInitial {
            onInitialChunkAvailable?(data)
        }
        guard data.count <= Self.maxCacheBytes else { return }
        lock.withLock {
            if let existing = chunkCache[index] {
                cachedBytesCount -= existing.data.count
            }
            accessCounter += 1
            chunkCache[index] = CachedChunk(data: data, accessOrder: accessCounter)
            cachedBytesCount += data.count

            while cachedBytesCount > Self.maxCacheBytes,
                  let oldest = chunkCache.min(by: { $0.value.accessOrder < $1.value.accessOrder })?.key {
                if let removed = chunkCache.removeValue(forKey: oldest) {
                    cachedBytesCount -= removed.data.count
                }
            }
        }
    }

    private static func parseContentRangeTotal(_ header: String?) -> Int64? {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        let totalPart = header[header.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard totalPart != "*", let total = Int64(totalPart), total > 0 else { return nil }
        return total
    }
}
