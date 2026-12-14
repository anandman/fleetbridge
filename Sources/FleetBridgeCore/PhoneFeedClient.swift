import Foundation

public enum PhoneFetchError:Error,Equatable,LocalizedError {
    case unauthorized,unavailable,oversized,invalidResponse
    public var errorDescription:String? {
        switch self {
        case .unauthorized:return "Pair this iPhone again to restore access."
        case .unavailable:return "The publishing Mac could not be reached."
        case .oversized:return "The publishing Mac sent too much data."
        case .invalidResponse:return "The publishing Mac sent an unreadable response."
        }
    }
}

public final class PhoneFeedClient:@unchecked Sendable {
    private let configuration:URLSessionConfiguration
    public init(configuration:URLSessionConfiguration = .ephemeral) {
        self.configuration=configuration.copy() as! URLSessionConfiguration
        self.configuration.urlCache=nil
        self.configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration.timeoutIntervalForRequest=15
        self.configuration.timeoutIntervalForResource=20
        self.configuration.httpShouldSetCookies=false
    }
    public func fetch(_ pairing:PhonePairing)async throws->PublishedWidgetFeed {
        var request=URLRequest(url:pairing.endpointURL)
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        return try PublishedWidgetFeed.decode(await send(request,kind:.legacyRead))
    }
    public func perform(_ command:AgentControlCommand,pairing:PhonePairing)async throws->PublishedWidgetFeed {
        var request=URLRequest(url:pairing.endpointURL.deletingLastPathComponent().appendingPathComponent("agent-actions"))
        request.httpMethod="POST";request.httpBody=try command.encoded()
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        return try PublishedWidgetFeed.decode(await send(request,kind:.agentControl))
    }
    public func updateNotifications(_ registration:AgentNotificationRegistration,pairing:PhonePairing)async throws->AgentNotificationReceipt {
        var request=URLRequest(url:pairing.endpointURL.deletingLastPathComponent().appendingPathComponent("notifications"))
        request.httpMethod="POST"
        request.httpBody=try JSONEncoder().encode(registration)
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        let data=try await send(request,kind:.legacyRead,maximumBytes:AgentNotificationRegistration.maximumBytes)
        return try JSONDecoder().decode(AgentNotificationReceipt.self,from:data)
    }
    public func registerWidgetRefresh(_ registration: WidgetRefreshRegistration,
                                      pairing: PhonePairing) async throws -> WidgetRefreshReceipt {
        guard registration.isValid else { throw FleetBridgeError.invalid }
        var request = deviceRequest("widget-refresh", pairing: pairing)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(registration)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .widgetRefresh, maximumBytes: WidgetRefreshRegistration.maximumBytes)
        return try JSONDecoder().decode(WidgetRefreshReceipt.self, from: data)
    }

    public func rexTab(for route: PhoneRoute, pairing: PhonePairing) async throws -> RexTabLink? {
        guard route.isValid else { return nil }
        var request = deviceRequest("rex-tab", pairing: pairing)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.httpBody = try JSONEncoder().encode(route)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .deviceWidgets, maximumBytes: 512)
        let link = try JSONDecoder().decode(RexTabLink?.self, from: data)
        return link?.url != nil ? link : nil
    }

    public func fetchDeviceWidgets(_ pairing: PhonePairing) async throws -> DeviceWidgetFeed {
        let request = deviceRequest("device-widgets", pairing: pairing)
        return try DeviceWidgetFeed.decode(await send(request, kind: .deviceWidgets, maximumBytes: DeviceWidgetFeed.maximumBytes))
    }

    @discardableResult
    public func performMusic(_ command: MobileMusicCommand, pairing: PhonePairing) async throws -> DeviceWidgetFeed? {
        guard command.command.isValid else { throw FleetMusicError.invalid }
        var request = deviceRequest("music-actions", pairing: pairing)
        request.httpMethod = "POST"
        let optedIn = MobileMusicCommand(publisherID: command.publisherID, command: command.command, includeObservation: true)
        request.httpBody = try JSONEncoder().encode(optedIn)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .musicControl, maximumBytes: DeviceWidgetFeed.maximumBytes)
        if let receipt = try? JSONDecoder().decode([String: String].self, from: data), receipt["status"] == "ok" {
            return nil
        }
        guard let feed = try? DeviceWidgetFeed.decode(data), feed.publisherID == command.publisherID, feed.systems.isEmpty,
              feed.music.map(\.hostID) == [command.command.hostID] else { throw FleetMusicError.unconfirmed }
        return feed
    }

    private func deviceRequest(_ path: String, pairing: PhonePairing) -> URLRequest {
        var request = URLRequest(url: pairing.endpointURL.deletingLastPathComponent().appendingPathComponent(path))
        request.setValue("Bearer " + pairing.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func send(_ request:URLRequest,kind:PhoneRequestKind,maximumBytes:Int=PublishedWidgetFeed.maximumBytes)async throws->Data {
        let operation=PhoneFetchOperation(kind:kind,maximumBytes:maximumBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {continuation in
                operation.start(request,configuration:configuration,continuation:continuation)
            }
        } onCancel: {operation.cancel()}
    }
}

private enum PhoneRequestKind {
    case legacyRead, agentControl, deviceWidgets, musicControl, widgetRefresh

    func rejection(status: Int) -> Error {
        if status == 401 { return PhoneFetchError.unauthorized }
        switch self {
        case .legacyRead:
            return status == 403 ? PhoneFetchError.unauthorized : PhoneFetchError.unavailable
        case .agentControl:
            if [403, 405].contains(status) { return AgentControlError.disabled }
            if status == 409 { return AgentControlError.conflict }
            return PhoneFetchError.unavailable
        case .widgetRefresh:
            if status == 404 { return FleetBridgeError.unsupported }
            if status == 409 { return FleetBridgeError.conflict }
            return PhoneFetchError.unavailable
        case .deviceWidgets:
            return PhoneFetchError.unavailable
        case .musicControl:
            switch status {
            case 400: return FleetMusicError.invalid
            case 403, 404, 405: return FleetMusicError.disabled
            case 409: return FleetMusicError.changed
            case 429: return FleetMusicError.busy
            default: return FleetMusicError.unconfirmed
            }
        }
    }
}

/// Stream into a bounded buffer. URLSession's data(for:) would allocate the whole
/// response before a size check, and redirects must never forward the access key.
private final class PhoneFetchOperation:NSObject,URLSessionDataDelegate,@unchecked Sendable {
    private let kind:PhoneRequestKind
    private let maximumBytes:Int
    init(kind:PhoneRequestKind,maximumBytes:Int) {
        self.kind=kind
        self.maximumBytes=maximumBytes
        super.init()
    }
    private let lock=NSLock()
    private var continuation:CheckedContinuation<Data,Error>?
    private var session:URLSession?
    private var task:URLSessionDataTask?
    private var bytes=Data()
    private var cancelled=false
    func start(_ request:URLRequest,configuration:URLSessionConfiguration,continuation:CheckedContinuation<Data,Error>) {
        lock.lock()
        self.continuation=continuation
        if cancelled {lock.unlock();finish(.failure(CancellationError()));return}
        let session=URLSession(configuration:configuration,delegate:self,delegateQueue:nil)
        let task=session.dataTask(with:request)
        self.session=session;self.task=task
        lock.unlock();task.resume()
    }
    func cancel() {
        lock.lock();cancelled=true;lock.unlock()
        finish(.failure(CancellationError()))
    }
    private func finish(_ result:Result<Data,Error>) {
        lock.lock()
        guard let continuation else {lock.unlock();return}
        self.continuation=nil
        let session=self.session;self.session=nil;task=nil;bytes=Data()
        lock.unlock()
        session?.invalidateAndCancel()
        continuation.resume(with:result)
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {
        completionHandler(nil)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping(URLSession.ResponseDisposition)->Void) {
        guard let http=response as? HTTPURLResponse else {completionHandler(.cancel);finish(.failure(PhoneFetchError.invalidResponse));return}
        guard http.statusCode==200 else {
            completionHandler(.cancel)
            finish(.failure(kind.rejection(status: http.statusCode)))
            return
        }
        guard response.expectedContentLength<=maximumBytes else {completionHandler(.cancel);finish(.failure(PhoneFetchError.oversized));return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        lock.lock()
        guard continuation != nil else {lock.unlock();return}
        guard data.count<=maximumBytes-bytes.count else {lock.unlock();finish(.failure(PhoneFetchError.oversized));return}
        bytes.append(data);lock.unlock()
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        if let error {finish(.failure(error));return}
        lock.lock();let data=bytes;lock.unlock()
        finish(.success(data))
    }
}
