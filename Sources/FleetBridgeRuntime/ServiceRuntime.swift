import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

@MainActor public final class ServiceRuntime {
    public let engine:AgentStateEngine
    public let directory:URL
    public let instanceID=UUID()
    private let startedAt=Date()
    private let instanceLock:ServiceInstanceLock
    private let store:FileServiceStateStore
    private let credentials:any ServiceCredentials
    private let tokenFreeWidgetFeeds: Set<MobileWidgetFeed>
    private let requestedMobilePort:UInt16
    private let adminToken:String
    private let polling:ServicePolling
    private let weather: WeatherService
    private let usage: CodexBarUsagePolling
    private let gitea: GiteaIssuePolling
    private let notifications: AgentNotificationDelivery
    private let widgetRefresh: WidgetRefreshDelivery
    private var adminServer:ServiceHTTPServer?
    private var mobileServer:ServiceHTTPServer?
    private var adminPort:UInt16=0
    private var mobilePort:UInt16?
    private var runningMobileToken:String?
    private var networking:Task<Void,Error>?
    private var shuttingDown=false
    private var connectionProblem:String?
    private var recoveryTask:Task<Void,Never>?
    private let recoveryInterval:TimeInterval

    private struct WidgetReadAccess: Decodable {
        let withoutToken: Set<MobileWidgetFeed>
    }

    public init(directory:URL,collector:URL,mobilePort:UInt16=8787,pollInterval:TimeInterval=8,credentials:any ServiceCredentials=KeychainServiceCredentials())throws {
        self.directory=directory.standardizedFileURL
        instanceLock=try ServiceInstanceLock(directory:self.directory)
        let accessFile = self.directory.appendingPathComponent("widget-read-access.json")
        if let data = try? ServicePrivateFiles.read(accessFile, maximumBytes: 4096),
           let access = try? JSONDecoder().decode(WidgetReadAccess.self, from: data) {
            tokenFreeWidgetFeeds = access.withoutToken
        } else {
            tokenFreeWidgetFeeds = []
        }
        store=FileServiceStateStore(directory:self.directory)
        var state=try store.load() ?? FleetBridgeState()
        for key in state.feeds.keys {if state.feeds[key]?.error==nil {state.feeds[key]?.error="Waiting for collector refresh"}}
        let persistence=store
        engine=AgentStateEngine(state:state,persist:{try persistence.save($0)})
        self.credentials=credentials;requestedMobilePort=mobilePort;recoveryInterval=max(0.1,min(8,pollInterval))
        adminToken=try ServicePrivateFiles.randomToken()
        polling=ServicePolling(engine:engine,collector:collector,interval:pollInterval)
        let pushSender = AgentPushSender(directory: self.directory)
        notifications = AgentNotificationDelivery(directory: self.directory, engine: engine, sender: pushSender)
        widgetRefresh = WidgetRefreshDelivery(directory: self.directory, sender: pushSender)
        engine.didCommit = { [weak widgetRefresh] snapshot, now in
            widgetRefresh?.observe(snapshot, at: now)
        }
        engine.didChangeManualBlock = { [weak polling] row, unread in
            polling?.mirrorManualBlock(row, unread: unread)
        }
        weather = WeatherService(directory: self.directory)
        usage = CodexBarUsagePolling(engine: engine, collector: collector)
        gitea = GiteaIssuePolling(engine: engine, directory: self.directory) { [weak notifications] route in
            await notifications?.deliverDecision(route)
        }
        polling.didIngest = { [weak notifications] snapshot, now in
            notifications?.observe(snapshot, at: now)
        }
    }
    public var status:ServiceStatus {
        ServiceStatus(instanceID:instanceID,processID:ProcessInfo.processInfo.processIdentifier,startedAt:startedAt,
                      lastPollAt:polling.lastPollAt,sourceCount:engine.state.feeds.count,publishingEnabled:engine.state.configuration.publishing.enabled,
                      problem:connectionProblem ?? polling.problem)
    }
    public func start()async throws {
        try store.save(engine.state)
        let router=ServiceRouter(engine:engine,interface:.admin,token:adminToken)
        router.weatherService = weather
        router.usageFeed = { [weak usage] in
            guard let usage else { throw FleetBridgeError.unavailable }
            return try usage.encodedFeed(local: true)
        }
        router.statusProvider={ [weak self] in self?.status }
        router.pairingProvider={ [weak self] in
            guard let self else {throw FleetBridgeError.unavailable}
            let options=self.engine.state.configuration.publishing
            guard options.enabled,!options.endpoint.isEmpty else {return nil}
            guard let token=try self.credentials.load(account:options.publisherID) else {throw FleetBridgeError.unavailable}
            return try PhonePairing(endpoint:options.endpoint,token:token)
        }
        router.onRotateKey={ [weak self] in
            guard let self,self.engine.state.configuration.publishing.enabled else {throw FleetBridgeError.unavailable}
            try self.credentials.save(ServicePrivateFiles.randomToken(),account:self.engine.state.configuration.publishing.publisherID)
        }
        router.onMigration={ [weak self] request in
            guard let self else {throw FleetBridgeError.unavailable}
            try ServiceMigration.apply(request,directory:self.directory,engine:self.engine,credentials:self.credentials)
        }
        let server=try ServiceHTTPServer(maximumBodyBytes:1024*1024) { [weak self] request in
            guard let self else {return ServiceHTTPResult(status:503,message:"Unavailable")}
            return await self.adminRequest(request,router:router)
        }
        adminServer=server;adminPort=try await server.start()
        do {try await synchronizeMobile(createIfMissing:false)}
        catch {connectionProblem="Private publishing could not be started"}
        try saveRegistry();polling.start()
        weather.start()
        usage.start()
        gitea.start()
        recoveryTask=Task { [weak self] in
            while !Task.isCancelled {
                guard let interval=self?.recoveryInterval else {return}
                do {try await Task.sleep(for:.seconds(interval))} catch {return}
                guard let self,!self.shuttingDown else {return}
                if self.engine.state.configuration.publishing.enabled && (self.mobileServer==nil || self.connectionProblem != nil) {
                    do {
                        try await self.synchronizeMobile(createIfMissing:false)
                        _ = try self.engine.feed();try self.saveRegistry()
                    } catch {self.connectionProblem="Private publishing could not be started"}
                }
            }
        }
    }
    public func shutdown()async {
        guard !shuttingDown else {return};shuttingDown=true
        let recovery=recoveryTask;recoveryTask=nil;recovery?.cancel();await recovery?.value
        if let networking {_ = try? await networking.value}
        if let server=adminServer {await server.stop()};adminServer=nil
        if let server=mobileServer {await server.stop()};mobileServer=nil
        await polling.stop()
        await weather.stop()
        await gitea.stop()
        await usage.stop()
        await notifications.shutdown()
        await widgetRefresh.shutdown()
        if let saved=try? ServiceRegistryFile.load(directory:directory),saved.instanceID==instanceID {
            try? FileManager.default.removeItem(at:directory.appendingPathComponent("service.json"))
        }
        withExtendedLifetime(instanceLock) {}
    }
    private func adminRequest(_ request:ServiceHTTPRequest,router:ServiceRouter)async->ServiceHTTPResult {
        guard !shuttingDown else {return ServiceHTTPResult(status:503,message:"Unavailable")}
        if request.method=="POST",["/v1/now-playing","/v1/shared-now-playing"].contains(request.path) {
            let sharedOnly=request.path=="/v1/shared-now-playing"
            return await router.respondToNowPlayingControl(request) { [polling] command in
                try await polling.controlNowPlaying(command,sharedOnly:sharedOnly)
            }
        }
        if request.method == "POST", request.path == "/v1/weather/search" {
            return await router.respondToWeatherSearch(request)
        }
        let wasPublishing=engine.state.configuration.publishing.enabled
        let reply=router.respond(to:request)
        if reply.status==200,request.method=="POST",["/v1/configuration","/v1/migration","/v1/access-key"].contains(request.path) {
            do {
                let firstEnable=request.path=="/v1/configuration" && !wasPublishing && engine.state.configuration.publishing.enabled
                try await synchronizeMobile(createIfMissing:firstEnable)
                if engine.state.configuration.publishing.enabled {_ = try engine.feed()}
                try saveRegistry()
                if request.path=="/v1/migration" {try? FileManager.default.removeItem(at:directory.appendingPathComponent("bootstrap.json"))}
                return ServiceHTTPResult(status:200,message:"OK",body:try JSONEncoder().encode(engine.snapshot))
            } catch {
                connectionProblem="Private publishing could not be started"
                // Configuration is a durable transaction; publishing readiness is
                // separate. Migration/key activation still require a ready feed.
                if request.path=="/v1/configuration",let body=try? JSONEncoder().encode(engine.snapshot) {
                    return ServiceHTTPResult(status:200,message:"OK",body:body)
                }
                return ServiceHTTPResult(status:503,message:"Publishing Unavailable")
            }
        }
        return reply
    }
    private func synchronizeMobile(createIfMissing:Bool)async throws {
        let previous=networking
        let next=Task { [self] in
            if let previous {_ = try? await previous.value}
            try await self.updateMobile(createIfMissing:createIfMissing)
        }
        networking=next
        try await next.value
    }
    private func updateMobile(createIfMissing:Bool)async throws {
        guard !shuttingDown else {return}
        guard engine.state.configuration.publishing.enabled else {
            notifications.activate(token: nil)
            widgetRefresh.activate(token: nil, publisherID: engine.state.configuration.publishing.publisherID)
            if let server=mobileServer {await server.stop()}
            mobileServer=nil;mobilePort=nil;runningMobileToken=nil;connectionProblem=nil;return
        }
        let account=engine.state.configuration.publishing.publisherID
        var token=try credentials.load(account:account)
        if token==nil && createIfMissing {
            token=try ServicePrivateFiles.randomToken();try credentials.save(token!,account:account)
        }
        guard let token else {throw FleetBridgeError.unavailable}
        if mobileServer != nil,runningMobileToken==token {return}
        if let server=mobileServer {
            notifications.activate(token: nil)
            widgetRefresh.activate(token: nil, publisherID: engine.state.configuration.publishing.publisherID)
            await server.stop()
        }
        mobileServer=nil;mobilePort=nil;runningMobileToken=nil
        let router=ServiceRouter(engine:engine,interface:.mobile,token:token)
        router.tokenFreeWidgetFeeds = tokenFreeWidgetFeeds
        router.usageFeed = { [weak usage] in
            guard let usage else { throw FleetBridgeError.unavailable }
            return try usage.encodedFeed()
        }
        router.giteaFeed = { [weak gitea] in
            guard let gitea else { throw FleetBridgeError.unavailable }
            return try gitea.encodedFeed()
        }
        router.onWidgetRefreshRegistration = { [weak self] registration, now in
            guard let self, self.runningMobileToken == token else { throw FleetBridgeError.unavailable }
            return try self.widgetRefresh.register(registration, at: now)
        }
        router.onNotificationRegistration = { [weak self] registration, now in
            guard let self, self.runningMobileToken == token else { throw FleetBridgeError.unavailable }
            return try self.notifications.register(registration, at: now)
        }
        let server=try ServiceHTTPServer(port:requestedMobilePort,maximumBodyBytes:16384) { [weak self] request in
            guard let self else {return ServiceHTTPResult(status:503,message:"Unavailable")}
            return await self.mobileRequest(request, router: router, token: token)
        }
        do {
            let port=try await server.start()
            mobileServer=server;mobilePort=port;runningMobileToken=token;connectionProblem=nil
            notifications.activate(token: token)
            widgetRefresh.activate(token: token, publisherID: account)
        } catch {await server.stop();throw error}
    }
    private func mobileRequest(_ request: ServiceHTTPRequest, router: ServiceRouter, token: String) async -> ServiceHTTPResult {
        guard !shuttingDown else { return ServiceHTTPResult(status: 503, message: "Unavailable") }
        if request.isMobileRexLookup {
            return await router.respondToMobileRexLookup(request) { route in
                guard self.runningMobileToken == token else { return nil }
                let link = await self.polling.resolveMobileRexTab(route)
                guard !self.shuttingDown, self.runningMobileToken == token else { return nil }
                return link
            }
        }
        if request.isMobileMusicAction {
            return await router.respondToMobileMusicControl(request) { command, target in
                try await polling.controlMobileNowPlaying(command, target: target) {
                    guard !self.shuttingDown else { throw FleetMusicError.unconfirmed }
                    guard self.runningMobileToken == token else { throw MobileMusicAccessError.unauthorized }
                }
            }
        }
        return router.respond(to: request)
    }
    private func saveRegistry()throws {
        let registry=ServiceRegistry(instanceID:instanceID,processID:ProcessInfo.processInfo.processIdentifier,startedAt:startedAt,
                                     adminPort:adminPort,adminToken:adminToken,mobilePort:mobilePort)
        try ServiceRegistryFile.save(registry,directory:directory)
    }
}
