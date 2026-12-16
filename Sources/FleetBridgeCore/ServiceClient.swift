import Foundation

/// Local administration only. The endpoint is constructed from a validated
/// private registry; redirects never forward its separate administration key.
public final class FleetBridgeClient:@unchecked Sendable {
    public let registry:ServiceRegistry
    private let transport: BoundedHTTPTransport
    public init(registry:ServiceRegistry,configuration:URLSessionConfiguration = .ephemeral)throws {
        guard registry.protocolVersion==FleetBridgeVersion.protocolVersion else {throw FleetBridgeError.unsupported}
        guard registry.isValid else {throw FleetBridgeError.invalid}
        self.registry=registry
        transport = BoundedHTTPTransport(configuration: configuration, requestTimeout: 8, resourceTimeout: 12)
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

    public func usage() async throws -> UsageFeed {
        try UsageFeed.decode(await request("v1/usage", maximumBytes: UsageFeed.maximumBytes))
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
    private func request(_ path:String,body:Data?=nil,action:Bool=false,musicAction:Bool=false,maximumBytes:Int=64 * 1024 * 1024)async throws->Data {
        guard body?.count ?? 0 <= 1024*1024 else {throw FleetBridgeError.oversized}
        var request=URLRequest(url:registry.adminURL.appendingPathComponent(path))
        request.setValue("Bearer "+registry.adminToken,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        if let body {request.httpMethod="POST";request.httpBody=body;request.setValue("application/json",forHTTPHeaderField:"Content-Type")}
        return try await transport.send(request, limits: .init(maximumBytes: maximumBytes,
            invalid: FleetBridgeError.invalid, oversized: FleetBridgeError.oversized,
            rejection: { status in
                if musicAction {
                    switch status {
                    case 400: return FleetMusicError.invalid
                    case 403: return FleetMusicError.disabled
                    case 409: return FleetMusicError.changed
                    case 429: return FleetMusicError.busy
                    default: return FleetMusicError.unconfirmed
                    }
                }
                if action {
                    switch status {
                    case 400: return AgentControlError.invalid
                    case 403: return AgentControlError.disabled
                    case 409: return AgentControlError.conflict
                    default: return AgentControlError.unconfirmed
                    }
                }
                switch status {
                case 400: return FleetBridgeError.invalid
                case 409: return FleetBridgeError.conflict
                case 413: return FleetBridgeError.oversized
                default: return FleetBridgeError.unavailable
                }
            },
            networkError: { _ in
                if action { return AgentControlError.unconfirmed }
                return FleetBridgeError.unavailable
            }))
    }
}
