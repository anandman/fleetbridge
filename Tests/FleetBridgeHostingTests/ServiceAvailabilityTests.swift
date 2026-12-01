import XCTest
import FleetBridgeCore
import FleetBridgeMacTransport
import FleetBridgeRuntime
@testable import FleetBridgeHosting

@MainActor final class ServiceAvailabilityTests:XCTestCase {
    final class Credentials:ServiceCredentials {
        var denied=false;var token:String?=String(repeating:"A",count:43)
        func load(account:UUID)throws->String? {if denied {throw FleetBridgeError.unavailable};return token}
        func save(_ token:String,account:UUID)throws {self.token=token}
    }
    func fixture(enabled:Bool,port:UInt16,credentials:Credentials)throws->(URL,ServiceRuntime) {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try ServicePrivateFiles.prepareDirectory(root)
        let collector=root.appendingPathComponent("fixture.py")
        let script="import json,datetime; print(json.dumps({'schemaVersion':1,'host':{'id':'fixture','name':'Fixture','platform':'macos'},'generatedAt':datetime.datetime.now(datetime.timezone.utc).isoformat(),'sessions':[],'system':{'cpuPercent':42}}))"
        try ServicePrivateFiles.write(Data(script.utf8),to:collector,maximumBytes:4096)
        var state=FleetBridgeState();state.configuration.publishing.enabled=enabled
        try FileServiceStateStore(directory:root.appendingPathComponent("data")).save(state)
        let runtime=try ServiceRuntime(directory:root.appendingPathComponent("data"),collector:collector,mobilePort:port,pollInterval:0.1,credentials:credentials)
        addTeardownBlock {await runtime.shutdown();try? FileManager.default.removeItem(at:root)}
        return (root,runtime)
    }
    func broker()async throws->(ServiceHTTPServer,UInt16) {
        let server=try ServiceHTTPServer(maximumBodyBytes:16384) {_ in ServiceHTTPResult(status:404,message:"Fixture")}
        let port=try await server.start();addTeardownBlock {await server.stop()};return (server,port)
    }
    func client(_ root:URL)throws->FleetBridgeClient {
        try FleetBridgeClient(registry:XCTUnwrap(ServiceRegistryFile.load(directory:root.appendingPathComponent("data"))))
    }
    func waitForCollection(_ runtime:ServiceRuntime)async throws {
        for _ in 0..<50 {
            if runtime.engine.state.feeds["local"]?.snapshot?.system.cpuPercent==42 {return}
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTFail("Collector did not run while mobile publishing was unavailable")
    }
    func testReceiptRetryActivatesMobileAfterPortBecomesFree()async throws {
        let (broker,port)=try await broker(),credentials=Credentials()
        let (root,runtime)=try fixture(enabled:false,port:port,credentials:credentials)
        try await runtime.start()
        var imported=runtime.engine.state;imported.configuration.publishing.enabled=true
        let transfer=ServiceBootstrap(id:UUID(),sourceDigest:String(repeating:"a",count:64),state:imported,mobileToken:credentials.token)
        let installer=ServiceInstaller(root:root,launchAgentURL:root.appendingPathComponent("unused.plist"))
        do {_ = try await installer.migrateIfNeeded {transfer};XCTFail("Occupied mobile port accepted")} catch {}
        XCTAssertEqual(runtime.engine.state.migration?.id,transfer.id)
        do {_ = try await installer.migrateIfNeeded {XCTFail("Import repeated");return transfer};XCTFail("Receipt bypassed unavailable mobile feed")} catch {}
        await broker.stop()
        _ = try await installer.migrateIfNeeded {XCTFail("Import repeated");return transfer}
        let registry=try XCTUnwrap(ServiceRegistryFile.load(directory:root.appendingPathComponent("data")))
        let mobile=try XCTUnwrap(registry.mobilePort)
        var request=URLRequest(url:URL(string:"http://127.0.0.1:\(mobile)/wokintosh/v1/widgets")!)
        request.setValue("Bearer "+credentials.token!,forHTTPHeaderField:"Authorization")
        let (data,response)=try await URLSession.shared.data(for:request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode,200)
        XCTAssertEqual(try PublishedWidgetFeed.decode(data).publisherID,transfer.state.configuration.publishing.publisherID)
    }
    func testBusyMobilePortDoesNotStopAdminOrCollectionOnRestart()async throws {
        let (broker,port)=try await broker(),credentials=Credentials()
        let (root,runtime)=try fixture(enabled:true,port:port,credentials:credentials)
        try await runtime.start()
        let client=try client(root)
        let status=try await client.status();XCTAssertNotNil(status.problem)
        var config=runtime.engine.state.configuration;config.views[0].name="Saved while publishing recovers"
        let saved=try await client.configure(config,expectedRevision:config.revision)
        XCTAssertEqual(saved.state.configuration.views[0].name,"Saved while publishing recovers")
        try await waitForCollection(runtime)
        await broker.stop()
        for _ in 0..<60 {
            if try ServiceRegistryFile.load(directory:root.appendingPathComponent("data"))?.mobilePort != nil {return}
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTFail("Mobile listener did not recover automatically")
    }
    func testTemporarilyDeniedCredentialLeavesAdminAvailableWithoutRotatingKey()async throws {
        let credentials=Credentials();credentials.denied=true
        let (root,runtime)=try fixture(enabled:true,port:0,credentials:credentials)
        try await runtime.start()
        let client=try client(root)
        let status=try await client.status();XCTAssertNotNil(status.problem)
        try await waitForCollection(runtime)
        credentials.denied=false
        for _ in 0..<60 {
            if try ServiceRegistryFile.load(directory:root.appendingPathComponent("data"))?.mobilePort != nil {
                XCTAssertEqual(credentials.token,String(repeating:"A",count:43));return
            }
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTFail("Credential recovery did not restart publishing")
    }
}
