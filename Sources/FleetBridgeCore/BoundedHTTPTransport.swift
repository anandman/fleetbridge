import Foundation

/// Reuses connections while keeping each request's bounded buffer, errors and cancellation isolated.
final class BoundedHTTPTransport: Sendable {
    struct ResponseLimits: Sendable {
        let maximumBytes: Int
        let invalid: Error
        let oversized: Error
        let rejection: @Sendable (Int) -> Error
        var networkError: @Sendable (Error) -> Error = { $0 }
    }

    private let delegate = ResponseDelegate()
    private let session: URLSession

    init(configuration: URLSessionConfiguration, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) {
        let options = configuration.copy() as! URLSessionConfiguration
        options.urlCache = nil
        options.requestCachePolicy = .reloadIgnoringLocalCacheData
        options.timeoutIntervalForRequest = requestTimeout
        options.timeoutIntervalForResource = resourceTimeout
        options.httpShouldSetCookies = false
        session = URLSession(configuration: options, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, limits: ResponseLimits) async throws -> Data {
        let response = Response(limits: limits, delegate: delegate)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                response.start(session.dataTask(with: request), continuation: $0)
            }
        } onCancel: {
            response.cancel()
        }
    }

    private final class ResponseDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [Int: Response] = [:]

        func add(_ response: Response, id: Int) { lock.withLock { requests[id] = response } }
        func remove(_ id: Int) { _ = lock.withLock { requests.removeValue(forKey: id) } }
        private func response(_ task: URLSessionTask) -> Response? { lock.withLock { requests[task.taskIdentifier] } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive received: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let response = response(dataTask) else { completionHandler(.cancel); return }
            if let error = response.rejection(received) {
                completionHandler(.cancel)
                response.finish(.failure(error))
            } else {
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            response(dataTask)?.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            response(task)?.complete(error)
        }
    }

    private final class Response: @unchecked Sendable {
        private let limits: ResponseLimits
        private weak var delegate: ResponseDelegate?
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data, Error>?
        private var task: URLSessionDataTask?
        private var bytes = Data()
        private var cancelled = false

        init(limits: ResponseLimits, delegate: ResponseDelegate) {
            self.limits = limits
            self.delegate = delegate
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
            lock.lock()
            if cancelled {
                lock.unlock()
                task.cancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.task = task
            self.continuation = continuation
            delegate?.add(self, id: task.taskIdentifier)
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.withLock { cancelled = true }
            finish(.failure(CancellationError()))
        }

        func rejection(_ received: URLResponse) -> Error? {
            guard let response = received as? HTTPURLResponse else { return limits.invalid }
            guard response.statusCode == 200 else { return limits.rejection(response.statusCode) }
            return received.expectedContentLength <= limits.maximumBytes ? nil : limits.oversized
        }

        func append(_ data: Data) {
            lock.lock()
            guard continuation != nil else { lock.unlock(); return }
            guard data.count <= limits.maximumBytes - bytes.count else {
                lock.unlock()
                finish(.failure(limits.oversized))
                return
            }
            bytes.append(data)
            lock.unlock()
        }

        func complete(_ error: Error?) {
            if let error { finish(.failure(limits.networkError(error))); return }
            let result = lock.withLock { bytes }
            finish(.success(result))
        }

        func finish(_ result: Result<Data, Error>) {
            lock.lock()
            guard let continuation else { lock.unlock(); return }
            self.continuation = nil
            let task = self.task
            self.task = nil
            bytes = Data()
            lock.unlock()
            if let task {
                delegate?.remove(task.taskIdentifier)
                if case .failure = result { task.cancel() }
            }
            continuation.resume(with: result)
        }
    }
}
