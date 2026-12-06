import Foundation

/// Local administration only. The endpoint is constructed from a validated
/// private registry; redirects never forward its separate administration key.
public final class FleetBridgeClient:@unchecked Sendable {
    public let registry:ServiceRegistry
    private let configuration:URLSessionConfiguration
    public init(registry:ServiceRegistry,configuration:URLSessionConfiguration = .ephemeral)throws {
        guard registry.protocolVersion==FleetBridgeVersion.protocolVersion else {throw FleetBridgeError.unsupported}
        guard registry.isValid else {throw FleetBridgeError.invalid}
        self.registry=registry
        self.configuration=configuration.copy() as! URLSessionConfiguration
        self.configuration.urlCache=nil;self.configuration.httpShouldSetCookies=false
        self.configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.configuration.timeoutIntervalForRequest=8;self.configuration.timeoutIntervalForResource=12
    }
    public func status()async throws->ServiceStatus {
        let value=try JSONDecoder().decode(ServiceStatus.self,from:await request("v1/status"))
        guard value.protocolVersion==1,value.instanceID==registry.instanceID,value.processID==registry.processID else {throw FleetBridgeError.unsupported}
        return value
    }
    public func snapshot()async throws->FleetBridgeSnapshot {try decodeSnapshot(await request("v1/state"))}
    public func pairing()async throws->PhonePairing? {
        try JSONDecoder().decode(PhonePairing?.self,from:await request("v1/pairing"))
    }
    public func rotateKey()async throws {
        _ = try await request("v1/access-key",body:Data("{}".utf8))
    }
    public func migrate(_ transfer:ServiceMigrationRequest)async throws->FleetBridgeSnapshot {
        try decodeSnapshot(await request("v1/migration",body:JSONEncoder().encode(transfer)))
    }
    public func configure(_ next:FleetBridgeConfiguration,expectedRevision:UUID)async throws->FleetBridgeSnapshot {
        let body=try JSONEncoder().encode(ServiceConfigurationChange(configuration:next,expectedRevision:expectedRevision))
        return try decodeSnapshot(await request("v1/configuration",body:body))
    }
    public func perform(_ command:AgentControlCommand,view:AgentView)async throws->FleetBridgeSnapshot {
        guard command.isValid,view.isValid else {throw AgentControlError.invalid}
        let body=try JSONEncoder().encode(LocalAgentAction(view:view,command:command))
        let data=try await request("v1/agent-actions",body:body,action:true)
        do {return try decodeSnapshot(data)} catch {throw AgentControlError.unconfirmed}
    }
    public func nowPlaying(sharedOnly: Bool = false) async throws -> [FleetMusicSource] {
        try JSONDecoder().decode([FleetMusicSource].self, from: await request(sharedOnly ? "v1/shared-now-playing" : "v1/now-playing"))
    }

    public func controlNowPlaying(_ command: FleetMusicCommand, sharedOnly: Bool = false) async throws {
        guard command.isValid else { throw FleetMusicError.invalid }
        let data = try await request(sharedOnly ? "v1/shared-now-playing" : "v1/now-playing", body: JSONEncoder().encode(command), musicAction: true)
        guard (try? JSONDecoder().decode([String: String].self, from: data)["status"]) == "ok" else {
            throw FleetMusicError.unconfirmed
        }
    }

    public func configureWeather(_ locations: [FleetWeatherLocation]) async throws {
        _ = try await request("v1/weather", body: JSONEncoder().encode(locations))
    }

    public func weather() async throws -> [FleetWeatherReading] {
        try JSONDecoder().decode([FleetWeatherReading].self, from: await request("v1/weather"))
    }

    public func searchWeatherPlaces(_ query: String) async throws -> [PlaceResult] {
        let body = try JSONEncoder().encode(FleetWeatherSearch(query: query))
        return try JSONDecoder().decode([PlaceResult].self, from: await request("v1/weather/search", body: body))
    }

    private func decodeSnapshot(_ data:Data)throws->FleetBridgeSnapshot {
        let value=try JSONDecoder().decode(FleetBridgeSnapshot.self,from:data)
        guard value.protocolVersion==1,value.state.version==1 else {throw FleetBridgeError.unsupported}
        guard value.state.configuration.isValid,value.state.feeds.count<=129 else {throw FleetBridgeError.invalid}
        return value
    }
    private func request(_ path:String,body:Data?=nil,action:Bool=false,musicAction:Bool=false)async throws->Data {
        guard body?.count ?? 0 <= 1024*1024 else {throw FleetBridgeError.oversized}
        var request=URLRequest(url:registry.adminURL.appendingPathComponent(path))
        request.setValue("Bearer "+registry.adminToken,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        if let body {request.httpMethod="POST";request.httpBody=body;request.setValue("application/json",forHTTPHeaderField:"Content-Type")}
        let operation=ServiceFetchOperation(action:action,musicAction:musicAction)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {operation.start(request,configuration:configuration,continuation:$0)}
        } onCancel: {operation.cancel()}
    }
}

private final class ServiceFetchOperation:NSObject,URLSessionDataDelegate,@unchecked Sendable {
    private let action:Bool
    private let musicAction:Bool
    private let maximumBytes=64*1024*1024
    private let lock=NSLock()
    private var continuation:CheckedContinuation<Data,Error>?
    private var session:URLSession?
    private var bytes=Data()
    private var cancelled=false
    init(action:Bool,musicAction:Bool) {self.action=action;self.musicAction=musicAction;super.init()}
    func start(_ request:URLRequest,configuration:URLSessionConfiguration,continuation:CheckedContinuation<Data,Error>) {
        lock.lock();self.continuation=continuation
        if cancelled {lock.unlock();finish(.failure(CancellationError()));return}
        let session=URLSession(configuration:configuration,delegate:self,delegateQueue:nil)
        self.session=session
        let task=session.dataTask(with:request)
        lock.unlock();task.resume()
    }
    func cancel() {lock.lock();cancelled=true;lock.unlock();finish(.failure(CancellationError()))}
    private func finish(_ result:Result<Data,Error>) {
        lock.lock();guard let continuation else {lock.unlock();return}
        self.continuation=nil;let session=self.session;self.session=nil;bytes=Data();lock.unlock()
        session?.invalidateAndCancel();continuation.resume(with:result)
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,willPerformHTTPRedirection response:HTTPURLResponse,newRequest request:URLRequest,completionHandler:@escaping(URLRequest?)->Void) {completionHandler(nil)}
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive response:URLResponse,completionHandler:@escaping(URLSession.ResponseDisposition)->Void) {
        guard let http=response as? HTTPURLResponse else {completionHandler(.cancel);finish(.failure(FleetBridgeError.invalid));return}
        guard http.statusCode==200 else {
            completionHandler(.cancel)
            let error:Error
            if musicAction {
                switch http.statusCode {
                case 400: error=FleetMusicError.invalid
                case 403: error=FleetMusicError.disabled
                case 409: error=FleetMusicError.changed
                case 429: error=FleetMusicError.busy
                default: error=FleetMusicError.unconfirmed
                }
            } else if action {switch http.statusCode {case 409:error=AgentControlError.conflict;case 403:error=AgentControlError.disabled;case 400:error=AgentControlError.invalid;default:error=AgentControlError.unconfirmed}}
            else {switch http.statusCode {case 409:error=FleetBridgeError.conflict;case 400:error=FleetBridgeError.invalid;case 413:error=FleetBridgeError.oversized;default:error=FleetBridgeError.unavailable}}
            finish(.failure(error));return
        }
        guard response.expectedContentLength<=maximumBytes else {completionHandler(.cancel);finish(.failure(FleetBridgeError.oversized));return}
        completionHandler(.allow)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        lock.lock();guard continuation != nil else {lock.unlock();return}
        guard data.count<=maximumBytes-bytes.count else {lock.unlock();finish(.failure(FleetBridgeError.oversized));return}
        bytes.append(data);lock.unlock()
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        if error != nil {finish(.failure(action ? AgentControlError.unconfirmed : FleetBridgeError.unavailable));return}
        lock.lock();let data=bytes;lock.unlock();finish(.success(data))
    }
}
