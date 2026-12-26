import Foundation

/// Shared `URLSessionDataDelegate` streaming engine used by:
/// 1. `CloudAudioCache` & `ChunkedCloudResourceLoader` to receive full network `Data` chunks
///    instead of iterating byte-by-byte through `URLSession.AsyncBytes`.
/// 2. `URLSessionCloudTransport.rawRequest(_:maxBytes:)` to enforce a hard streaming byte cap
///    that cancels the `URLSessionDataTask` immediately upon reaching `maxBytes` and returns
///    the capped `HTTPResponseData` without unbounded buffering.
enum ChunkedURLSessionStream {
    /// Streams an HTTP response via per-task `URLSessionDataDelegate` callbacks.
    ///
    /// - Parameters:
    ///   - request: Request to execute.
    ///   - session: `URLSession` executing the task (uses `task.delegate`, so callers may supply
    ///     any `URLSession`, including ephemeral sessions with custom `URLProtocol` classes).
    ///   - allowRedirects: Whether HTTP redirects are followed automatically (default `true`).
    ///   - onResponse: Invoked once when HTTP headers arrive. Return `true` to stream the body,
    ///     `false` to cancel cleanly with 0 body bytes, or throw to abort with that error.
    ///   - onChunk: Invoked serially for each non-empty network `Data` chunk. Return `true` to
    ///     keep streaming, `false` to cancel cleanly and return the `HTTPURLResponse`, or throw
    ///     to abort with that error.
    @discardableResult
    static func stream(
        request: URLRequest,
        session: URLSession,
        allowRedirects: Bool = true,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Bool,
        onChunk: @escaping @Sendable (Data) throws -> Bool
    ) async throws -> HTTPURLResponse {
        try Task.checkCancellation()

        let delegate = StreamTaskDelegate(
            allowRedirects: allowRedirects,
            onResponse: onResponse,
            onChunk: onChunk
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// Buffers an HTTP response up to `maxBytes` (when non-nil), cancelling the underlying
    /// `URLSessionDataTask` immediately once `maxBytes` have been collected and returning
    /// the capped `HTTPResponseData`.
    static func fetchData(
        request: URLRequest,
        session: URLSession,
        allowRedirects: Bool = true,
        maxBytes: Int? = nil
    ) async throws -> HTTPResponseData {
        let cap = maxBytes.map { max(0, $0) }
        let buffer = CappedDataBuffer(maxBytes: cap)

        let http = try await stream(
            request: request,
            session: session,
            allowRedirects: allowRedirects,
            onResponse: { response in
                if let cap, cap == 0 {
                    return false
                }
                buffer.reserveCapacityIfAppropriate(expectedContentLength: response.expectedContentLength)
                return true
            },
            onChunk: { chunk in
                buffer.append(chunk)
            }
        )

        var normalizedHeaders: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            normalizedHeaders[String(describing: key)] = String(describing: value)
        }
        return HTTPResponseData(
            statusCode: http.statusCode,
            headers: normalizedHeaders,
            data: buffer.snapshot(),
            finalURL: http.url
        )
    }
}

private final class CappedDataBuffer: @unchecked Sendable {
    private static let maxPreallocationBytes = 4 * 1024 * 1024

    private let maxBytes: Int?
    private var data = Data()

    init(maxBytes: Int?) {
        self.maxBytes = maxBytes
    }

    func reserveCapacityIfAppropriate(expectedContentLength: Int64) {
        guard expectedContentLength > 0 else { return }
        let upperBound = maxBytes.map { min($0, Self.maxPreallocationBytes) } ?? Self.maxPreallocationBytes
        let clamped = Int(min(expectedContentLength, Int64(upperBound)))
        if clamped > 0 {
            data.reserveCapacity(clamped)
        }
    }

    /// Appends up to `maxBytes`. Returns `true` to keep streaming, or `false` once the cap is reached.
    func append(_ chunk: Data) -> Bool {
        guard let maxBytes else {
            data.append(chunk)
            return true
        }
        let remaining = maxBytes - data.count
        if remaining <= 0 {
            return false
        }
        if chunk.count >= remaining {
            data.append(chunk.prefix(remaining))
            return false
        }
        data.append(chunk)
        return true
    }

    func snapshot() -> Data {
        data
    }
}

private final class StreamTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let allowRedirects: Bool
    private let onResponse: @Sendable (HTTPURLResponse) throws -> Bool
    private let onChunk: @Sendable (Data) throws -> Bool

    /// Serializes `onResponse`/`onChunk` callbacks and guarantees `cancel()` never resumes
    /// while a callback is still writing to a caller's file descriptor or buffer.
    /// Lock ordering: never acquire `callbackLock` while holding `stateLock`.
    private let callbackLock = NSLock()
    private let stateLock = NSLock()

    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var receivedResponse: HTTPURLResponse?
    private var didInvokeOnResponse = false
    private var cancelled = false
    private var finished = false

    init(
        allowRedirects: Bool,
        onResponse: @escaping @Sendable (HTTPURLResponse) throws -> Bool,
        onChunk: @escaping @Sendable (Data) throws -> Bool
    ) {
        self.allowRedirects = allowRedirects
        self.onResponse = onResponse
        self.onChunk = onChunk
        super.init()
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        let shouldAbortImmediately: Bool = stateLock.withLock {
            if finished || cancelled || Task.isCancelled {
                finished = true
                cancelled = true
                return true
            }
            self.task = task
            self.continuation = continuation
            return false
        }

        if shouldAbortImmediately {
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }

        task.delegate = self
        task.resume()
    }

    func cancel() {
        let taskToCancel: URLSessionDataTask? = stateLock.withLock {
            if finished { return nil }
            cancelled = true
            return task
        }

        // Immediately cancel network I/O outside locks.
        taskToCancel?.cancel()

        // Wait for any in-progress onResponse/onChunk callback to return so caller teardown
        // (closing FDs, deleting temp files) cannot race with an active write callback.
        callbackLock.lock()
        callbackLock.unlock()

        let cont: CheckedContinuation<HTTPURLResponse, Error>? = stateLock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            task = nil
            return c
        }
        cont?.resume(throwing: CancellationError())
    }

    // MARK: - URLSessionTaskDelegate / URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if allowRedirects {
            completionHandler(request)
        } else {
            stateLock.withLock {
                receivedResponse = response
            }
            completionHandler(nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        callbackLock.lock()

        let inactive = stateLock.withLock { finished || cancelled }
        if inactive {
            callbackLock.unlock()
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let cont = finishLocked()
            callbackLock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: CloudSourceError.networkError(L10n.trNonisolated("Invalid server response.")))
            return
        }

        stateLock.withLock {
            receivedResponse = http
            didInvokeOnResponse = true
        }

        do {
            let shouldContinue = try onResponse(http)
            if shouldContinue {
                let abortedDuringCallback = stateLock.withLock { finished || cancelled }
                callbackLock.unlock()
                completionHandler(abortedDuringCallback ? .cancel : .allow)
            } else {
                let cont = finishLocked()
                callbackLock.unlock()
                completionHandler(.cancel)
                cont?.resume(returning: http)
            }
        } catch {
            let cont = finishLocked()
            callbackLock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        callbackLock.lock()
        let inactive = stateLock.withLock { finished || cancelled }
        if inactive {
            callbackLock.unlock()
            return
        }

        do {
            let shouldContinue = try onChunk(data)
            if shouldContinue {
                callbackLock.unlock()
            } else {
                let (cont, taskToCancel, http) = finishWithResponseLocked()
                callbackLock.unlock()
                taskToCancel?.cancel()
                if let http {
                    cont?.resume(returning: http)
                } else {
                    cont?.resume(throwing: CloudSourceError.networkError(L10n.trNonisolated("Invalid server response.")))
                }
            }
        } catch {
            let (cont, taskToCancel, _) = finishWithResponseLocked()
            callbackLock.unlock()
            taskToCancel?.cancel()
            cont?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        callbackLock.lock()

        let state: (finished: Bool, cancelled: Bool, http: HTTPURLResponse?, invoked: Bool) = stateLock.withLock {
            let http = receivedResponse ?? (task.response as? HTTPURLResponse)
            return (finished, cancelled, http, didInvokeOnResponse)
        }

        if state.finished {
            callbackLock.unlock()
            return
        }

        if state.cancelled {
            let cont = finishLocked()
            callbackLock.unlock()
            cont?.resume(throwing: CancellationError())
            return
        }

        // When redirects are disallowed, URLSession delivers the 3xx response to
        // `willPerformHTTPRedirection` and may skip `didReceive response:` before completing.
        if error == nil, let http = state.http, !state.invoked {
            stateLock.withLock {
                receivedResponse = http
                didInvokeOnResponse = true
            }
            do {
                _ = try onResponse(http)
            } catch {
                let cont = finishLocked()
                callbackLock.unlock()
                cont?.resume(throwing: error)
                return
            }
        }

        let cont = finishLocked()
        callbackLock.unlock()

        if let error {
            if (error as? URLError)?.code == .cancelled, stateLock.withLock({ cancelled }) {
                cont?.resume(throwing: CancellationError())
            } else {
                cont?.resume(throwing: error)
            }
        } else if let http = state.http {
            cont?.resume(returning: http)
        } else {
            cont?.resume(throwing: CloudSourceError.networkError(L10n.trNonisolated("Invalid server response.")))
        }
    }

    private func finishLocked() -> CheckedContinuation<HTTPURLResponse, Error>? {
        stateLock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            task = nil
            return c
        }
    }

    private func finishWithResponseLocked() -> (
        CheckedContinuation<HTTPURLResponse, Error>?,
        URLSessionDataTask?,
        HTTPURLResponse?
    ) {
        stateLock.withLock {
            guard !finished else { return (nil, nil, nil) }
            finished = true
            let c = continuation
            let t = task
            let r = receivedResponse ?? (t?.response as? HTTPURLResponse)
            continuation = nil
            task = nil
            return (c, t, r)
        }
    }
}
