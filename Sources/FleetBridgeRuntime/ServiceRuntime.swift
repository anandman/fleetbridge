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
    private let requestedMobilePort:UInt16
    private let adminToken:String
    private let polling:ServicePolling
    private var adminServer:ServiceHTTPServer?
    private var mobileServer:ServiceHTTPServer?
    private var adminPort:UInt16=0
    private var mobilePort:UInt16?
    private var runningMobileToken:String?
    private var networking:Task<Void,Error>?
    private var shuttingDown=false
    private var connectionProblem:String?
    public init(directory:URL,collector:URL,mobilePort:UInt16=8787,pollInterval:TimeInterval=8,credentials:any ServiceCredentials=KeychainServiceCredentials())throws {
        self.directory=directory.standardizedFileURL
        instanceLock=try ServiceInstanceLock(directory:self.directory)
        store=FileServiceStateStore(directory:self.directory)
        var state=try store.load() ?? FleetBridgeState()
        for key in state.feeds.keys {if state.feeds[key]?.error==nil {state.feeds[key]?.error="Waiting for collector refresh"}}
        let persistence=store
        engine=AgentStateEngine(state:state,persist:{try persistence.save($0)})
        self.credentials=credentials;requestedMobilePort=mobilePort
        adminToken=try ServicePrivateFiles.randomToken()
        polling=ServicePolling(engine:engine,collector:collector,interval:pollInterval)
    }
    public var status:ServiceStatus {
        ServiceStatus(instanceID:instanceID,processID:ProcessInfo.processInfo.processIdentifier,startedAt:startedAt,
                      lastPollAt:polling.lastPollAt,sourceCount:engine.state.feeds.count,publishingEnabled:engine.state.configuration.publishing.enabled,
                      problem:connectionProblem ?? polling.problem)
    }
    public func start()async throws {
        try store.save(engine.state)
        let router=ServiceRouter(engine:engine,interface:.admin,token:adminToken)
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
        try await synchronizeMobile(createIfMissing:false)
        try saveRegistry();polling.start()
    }
    public func shutdown()async {
        guard !shuttingDown else {return};shuttingDown=true
        if let networking {_ = try? await networking.value}
        if let server=adminServer {await server.stop()};adminServer=nil
        if let server=mobileServer {await server.stop()};mobileServer=nil
        await polling.stop()
        if let saved=try? ServiceRegistryFile.load(directory:directory),saved.instanceID==instanceID {
            try? FileManager.default.removeItem(at:directory.appendingPathComponent("service.json"))
        }
        withExtendedLifetime(instanceLock) {}
    }
    private func adminRequest(_ request:ServiceHTTPRequest,router:ServiceRouter)async->ServiceHTTPResult {
        guard !shuttingDown else {return ServiceHTTPResult(status:503,message:"Unavailable")}
        let reply=router.respond(to:request)
        if reply.status==200,request.method=="POST",["/v1/configuration","/v1/migration","/v1/access-key"].contains(request.path) {
            do {
                try await synchronizeMobile(createIfMissing:true)
                try saveRegistry()
                if request.path=="/v1/migration" {try? FileManager.default.removeItem(at:directory.appendingPathComponent("bootstrap.json"))}
                return ServiceHTTPResult(status:200,message:"OK",body:try JSONEncoder().encode(engine.snapshot))
            } catch {connectionProblem="Private publishing could not be started";return ServiceHTTPResult(status:503,message:"Settings Saved; Publishing Unavailable")}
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
        if let server=mobileServer {await server.stop()}
        mobileServer=nil;mobilePort=nil;runningMobileToken=nil
        let router=ServiceRouter(engine:engine,interface:.mobile,token:token)
        let server=try ServiceHTTPServer(port:requestedMobilePort,maximumBodyBytes:16384) { [weak self] request in
            guard let self else {return ServiceHTTPResult(status:503,message:"Unavailable")}
            return await self.mobileRequest(request,router:router)
        }
        mobileServer=server;mobilePort=try await server.start();runningMobileToken=token;connectionProblem=nil
    }
    private func mobileRequest(_ request:ServiceHTTPRequest,router:ServiceRouter)->ServiceHTTPResult {
        guard !shuttingDown else {return ServiceHTTPResult(status:503,message:"Unavailable")}
        return router.respond(to:request)
    }
    private func saveRegistry()throws {
        let registry=ServiceRegistry(instanceID:instanceID,processID:ProcessInfo.processInfo.processIdentifier,startedAt:startedAt,
                                     adminPort:adminPort,adminToken:adminToken,mobilePort:mobilePort)
        try ServiceRegistryFile.save(registry,directory:directory)
    }
}
