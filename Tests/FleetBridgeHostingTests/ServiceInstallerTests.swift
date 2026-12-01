import XCTest
import CryptoKit
import FleetBridgeCore
import FleetBridgeMacTransport
@testable import FleetBridgeHosting

@MainActor final class ServiceInstallerTests:XCTestCase {
    final class Launcher:ServiceLaunching {
        var starts=0;var stops=0;var failedStarts=0
        func start(plist:URL)throws {starts+=1;if failedStarts>0 {failedStarts-=1;throw FleetBridgeError.unavailable}}
        func stop()throws {stops+=1}
    }
    func root()throws->URL {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try ServicePrivateFiles.prepareDirectory(root)
        addTeardownBlock {try? FileManager.default.removeItem(at:root)};return root
    }
    func artifact(_ root:URL,version:String="0.2.0",protocolVersion:Int=1)throws->ServiceArtifact {
        let directory=root.appendingPathComponent(UUID().uuidString)
        try ServicePrivateFiles.prepareDirectory(directory)
        let runtime=Data(("runtime"+version).utf8),collector=Data("collector".utf8)
        try ServicePrivateFiles.write(runtime,to:directory.appendingPathComponent("fleetbridge"),maximumBytes:1024)
        try ServicePrivateFiles.write(collector,to:directory.appendingPathComponent("wokintosh_agent.py"),maximumBytes:1024)
        let manifest=ServiceArtifactManifest(version:version,protocolVersion:protocolVersion,runtimeSHA256:ServiceArtifact.sha256(runtime),collectorSHA256:ServiceArtifact.sha256(collector))
        try ServicePrivateFiles.write(JSONEncoder().encode(manifest),to:directory.appendingPathComponent("manifest.json"),maximumBytes:16384)
        return try ServiceArtifact(directory:directory)
    }
    func installer(_ root:URL,launcher:Launcher,verify:@escaping(URL)throws->Void={_ in})->ServiceInstaller {
        ServiceInstaller(root:root.appendingPathComponent("installation"),launchAgentURL:root.appendingPathComponent("agents/dev.fleetbridge.service.plist"),launcher:launcher,verifySignature:verify,health:{_,_ in true})
    }
    func testInstallOnceReusesNewerAndConcurrentCallers()async throws {
        let root=try root(),launcher=Launcher(),installer=installer(root,launcher:launcher)
        let current=try artifact(root,version:"0.3.0"),old=try artifact(root)
        async let first=installer.ensureInstalled(current)
        async let second=installer.ensureInstalled(current)
        let values=try await [first,second]
        XCTAssertEqual(values[0].directory,values[1].directory);XCTAssertEqual(launcher.starts,1)
        let reused=try await installer.ensureInstalled(old)
        XCTAssertEqual(reused.manifest.version,"0.3.0");XCTAssertEqual(launcher.starts,1)
        let plist=try Data(contentsOf:root.appendingPathComponent("agents/dev.fleetbridge.service.plist"))
        let object=try XCTUnwrap(PropertyListSerialization.propertyList(from:plist,format:nil) as? [String:Any])
        XCTAssertEqual(object["KeepAlive"] as? Bool,true);XCTAssertEqual(object["RunAtLoad"] as? Bool,true)
    }
    func testConcurrentWaiterOutlastsHealthyDelayedInstallation()async throws {
        let root=try root(),launcher=Launcher(),artifact=try artifact(root)
        var healthChecks=0
        let installer=ServiceInstaller(root:root.appendingPathComponent("installation"),launchAgentURL:root.appendingPathComponent("agents/service.plist"),launcher:launcher,verifySignature:{_ in},health:{_,_ in
            healthChecks+=1
            if healthChecks==1 {try await Task.sleep(for:.seconds(6))}
            return true
        })
        async let first=installer.ensureInstalled(artifact)
        async let second=installer.ensureInstalled(artifact)
        let both=try await [first,second]
        XCTAssertEqual(both[0].directory,both[1].directory);XCTAssertEqual(launcher.starts,1)
    }
    func testInstallsFromSeparateBundleCodeAndResources()async throws {
        let root=try root(),launcher=Launcher(),resources=try artifact(root)
        let helper=root.appendingPathComponent("Helpers/fleetbridge")
        try FileManager.default.createDirectory(at:helper.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.moveItem(at:resources.runtime,to:helper)
        let bundle=try ServiceArtifact(directory:resources.directory,runtime:helper)
        let installed=try await installer(root,launcher:launcher).ensureInstalled(bundle)
        XCTAssertEqual(try Data(contentsOf:installed.runtime),try Data(contentsOf:helper))
        XCTAssertEqual(try Data(contentsOf:installed.collector),try Data(contentsOf:resources.collector))
    }
    func testRejectsCorruptBytesSignatureAndIncompatibleProtocolBeforeStopping()async throws {
        let root=try root(),launcher=Launcher(),artifact=try artifact(root)
        let installer=installer(root,launcher:launcher,verify:{_ in throw FleetBridgeError.invalid})
        do {_ = try await installer.ensureInstalled(artifact);XCTFail("signature accepted")} catch {}
        XCTAssertEqual(launcher.stops,0)
        let bad=try self.artifact(root,protocolVersion:2)
        do {_ = try await self.installer(root,launcher:launcher).ensureInstalled(bad);XCTFail("protocol accepted")} catch {}
        try Data("changed".utf8).write(to:artifact.directory.appendingPathComponent("fleetbridge"))
        do {_ = try await self.installer(root,launcher:launcher).ensureInstalled(artifact);XCTFail("changed bytes accepted")} catch {}
        XCTAssertEqual(launcher.starts,0);XCTAssertEqual(launcher.stops,0)
    }
    final class ProcessLauncher:ServiceLaunching {
        var process:Process?
        func start(plist:URL)throws {
            let object=try PropertyListSerialization.propertyList(from:Data(contentsOf:plist),format:nil) as! [String:Any]
            let arguments=object["ProgramArguments"] as! [String]
            let process=Process();process.executableURL=URL(fileURLWithPath:arguments[0]);process.arguments=Array(arguments.dropFirst())
            process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
            try process.run();self.process=process
        }
        func stop()throws {if let process,process.isRunning {process.terminate();process.waitUntilExit()};process=nil}
    }
    func testRealTemporaryInstallAndInterruptedMarkerRecovery()async throws {
        guard let binary=ProcessInfo.processInfo.environment["FLEETBRIDGE_TEST_BINARY"] else {throw XCTSkip("Set FLEETBRIDGE_TEST_BINARY for owned-process installation test")}
        let root=try root(),source=root.appendingPathComponent("bundle"),launcher=ProcessLauncher()
        try ServicePrivateFiles.prepareDirectory(source)
        defer {try? launcher.stop()}
        let runtime=try Data(contentsOf:URL(fileURLWithPath:binary))
        let collector=Data("import json,datetime; print(json.dumps({'schemaVersion':1,'host':{'id':'fixture','name':'Fixture','platform':'macos'},'generatedAt':datetime.datetime.now(datetime.timezone.utc).isoformat(),'sessions':[],'system':{}}))".utf8)
        let manifest=ServiceArtifactManifest(version:FleetBridgeVersion.current,protocolVersion:1,runtimeSHA256:ServiceArtifact.sha256(runtime),collectorSHA256:ServiceArtifact.sha256(collector))
        try ServicePrivateFiles.write(runtime,to:source.appendingPathComponent("fleetbridge"),maximumBytes:64*1024*1024)
        try ServicePrivateFiles.write(collector,to:source.appendingPathComponent("wokintosh_agent.py"),maximumBytes:1024)
        try ServicePrivateFiles.write(JSONEncoder().encode(manifest),to:source.appendingPathComponent("manifest.json"),maximumBytes:16384)
        let installation=root.appendingPathComponent("installation"),plist=root.appendingPathComponent("agents/service.plist")
        let installer=ServiceInstaller(root:installation,launchAgentURL:plist,launcher:launcher,verifySignature:ServiceArtifact.verifySignature)
        _ = try await installer.ensureInstalled(ServiceArtifact(directory:source))
        let client=try await installer.client(),snapshot=try await client.snapshot()
        var config=snapshot.state.configuration;config.views[0].name="Retained after interruption"
        _ = try await client.configure(config,expectedRevision:config.revision)
        try FileManager.default.removeItem(at:installation.appendingPathComponent("installed.json"))
        _ = try await installer.ensureInstalled(ServiceArtifact(directory:source))
        let restarted=try await installer.client().snapshot()
        XCTAssertEqual(restarted.state.configuration.views[0].name,"Retained after interruption")
        XCTAssertNotNil(restarted.state.migration)
    }
    func testFailedUpgradeRestoresPreviousLaunchConfigurationAndRecovers()async throws {
        let root=try root(),launcher=Launcher(),installer=installer(root,launcher:launcher)
        let first=try artifact(root),new=try artifact(root,version:"0.3.0")
        let original=try await installer.ensureInstalled(first)
        let plist=root.appendingPathComponent("agents/dev.fleetbridge.service.plist"),before=try Data(contentsOf:plist)
        launcher.failedStarts=1
        do {_ = try await installer.ensureInstalled(new);XCTFail("upgrade succeeded")} catch {}
        XCTAssertEqual(try Data(contentsOf:plist),before)
        let recovered=try await installer.ensureInstalled(first)
        XCTAssertEqual(recovered.directory,original.directory)
        let upgraded=try await installer.ensureInstalled(new)
        XCTAssertEqual(upgraded.manifest.version,"0.3.0")
    }
}
