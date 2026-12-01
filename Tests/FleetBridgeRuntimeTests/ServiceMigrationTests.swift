import XCTest
import FleetBridgeCore
import FleetBridgeMacTransport
@testable import FleetBridgeRuntime

@MainActor final class ServiceMigrationTests:XCTestCase {
    final class Credentials:ServiceCredentials {
        var token:String?;var denied=false
        func load(account:UUID)throws->String? {token}
        func save(_ token:String,account:UUID)throws {if denied {throw FleetBridgeError.unavailable};self.token=token}
    }
    func directory()throws->URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try ServicePrivateFiles.prepareDirectory(url)
        addTeardownBlock {try? FileManager.default.removeItem(at:url)};return url
    }
    func bootstrap()->ServiceBootstrap {
        var state=FleetBridgeState();state.configuration.publishing.enabled=true
        state.configuration.publishing.allowAgentControls=true
        let oldID=UUID();state.configuration.views.append(AgentView(id:oldID,name:"Previous view"))
        return ServiceBootstrap(id:UUID(),sourceDigest:String(repeating:"a",count:64),state:state,mobileToken:String(repeating:"A",count:43))
    }
    func put(_ value:ServiceBootstrap,in directory:URL)throws {
        try ServicePrivateFiles.write(JSONEncoder().encode(value),to:directory.appendingPathComponent("bootstrap.json"),maximumBytes:64*1024*1024)
    }
    func testImportPreservesIdentityAndViewsAndIsIdempotentAfterMutations()throws {
        let directory=try directory(),bootstrap=bootstrap(),credentials=Credentials(),engine=AgentStateEngine()
        try put(bootstrap,in:directory)
        let request=ServiceMigrationRequest(id:bootstrap.id,sourceDigest:bootstrap.sourceDigest)
        try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials)
        XCTAssertEqual(engine.state.configuration,bootstrap.state.configuration)
        XCTAssertEqual(credentials.token,bootstrap.mobileToken)
        var changed=engine.state.configuration;changed.views[0].name="Changed after handoff"
        try engine.updateConfiguration(changed,expectedRevision:changed.revision)
        try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials)
        XCTAssertEqual(engine.state.configuration.views[0].name,"Changed after handoff")
        var other=bootstrap;other.id=UUID();try put(other,in:directory)
        XCTAssertThrowsError(try ServiceMigration.apply(.init(id:other.id,sourceDigest:other.sourceDigest),directory:directory,engine:engine,credentials:credentials))
    }
    func testDeniedCredentialAndFailedSaveDoNotTransferAuthority()throws {
        let directory=try directory(),bootstrap=bootstrap(),credentials=Credentials()
        try put(bootstrap,in:directory)
        let request=ServiceMigrationRequest(id:bootstrap.id,sourceDigest:bootstrap.sourceDigest)
        let engine=AgentStateEngine();credentials.denied=true
        XCTAssertThrowsError(try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials))
        XCTAssertNil(engine.state.migration)
        credentials.denied=false
        let broken=AgentStateEngine(persist:{_ in throw FleetBridgeError.unavailable})
        XCTAssertThrowsError(try ServiceMigration.apply(request,directory:directory,engine:broken,credentials:credentials))
        XCTAssertNil(broken.state.migration)
        try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials)
        XCTAssertEqual(engine.state.migration?.id,request.id)
    }
    func testMissingCredentialCannotBeSilentlyReplacedAndChangedServiceCannotBeImported()throws {
        let directory=try directory(),credentials=Credentials(),engine=AgentStateEngine()
        var bootstrap=bootstrap();bootstrap.mobileToken=nil;try put(bootstrap,in:directory)
        let request=ServiceMigrationRequest(id:bootstrap.id,sourceDigest:bootstrap.sourceDigest)
        XCTAssertThrowsError(try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials))
        XCTAssertNil(credentials.token)
        bootstrap.mobileToken=String(repeating:"A",count:43);try put(bootstrap,in:directory)
        var configuration=engine.state.configuration;configuration.views[0].name="Already configured"
        try engine.updateConfiguration(configuration,expectedRevision:configuration.revision)
        XCTAssertThrowsError(try ServiceMigration.apply(request,directory:directory,engine:engine,credentials:credentials))
        XCTAssertEqual(engine.state.configuration.views[0].name,"Already configured")
    }
}
