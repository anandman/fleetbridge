import Foundation
import Darwin
import FleetBridgeCore
import FleetBridgeMacTransport

@MainActor public protocol ServiceLaunching {
    func start(plist:URL)throws
    func stop()throws
    func startForInstallation(plist: URL) async throws
    func stopForInstallation() async throws
}

public extension ServiceLaunching {
    func startForInstallation(plist: URL) async throws { try start(plist: plist) }
    func stopForInstallation() async throws { try stop() }
}
@MainActor public struct LaunchctlService:ServiceLaunching {
    public init() {}
    private var domain:String {"gui/"+String(geteuid())}
    public func start(plist:URL)throws {
        do {_ = try CommandRunner.run("/bin/launchctl",arguments:["bootstrap",domain,plist.path],timeout:10)}
        catch {_ = try CommandRunner.run("/bin/launchctl",arguments:["kickstart",domain+"/dev.fleetbridge.service"],timeout:10)}
    }
    public func stop()throws {
        do {_ = try CommandRunner.run("/bin/launchctl",arguments:["bootout",domain+"/dev.fleetbridge.service"],timeout:25)}
        catch {
            // A job that is not loaded is already stopped; a running job must not
            // be replaced merely because bootout failed.
            if (try? CommandRunner.run("/bin/launchctl",arguments:["print",domain+"/dev.fleetbridge.service"],timeout:5)) != nil {throw error}
        }
    }

    public func startForInstallation(plist: URL) async throws {
        let domain = self.domain
        try await Task.detached {
            do {
                _ = try await CommandRunner.runAsync("/bin/launchctl",
                            arguments: ["bootstrap", domain, plist.path], timeout: 10, interactive: true)
            } catch {
                _ = try await CommandRunner.runAsync("/bin/launchctl",
                            arguments: ["kickstart", domain + "/dev.fleetbridge.service"], timeout: 10, interactive: true)
            }
        }.value
    }

    public func stopForInstallation() async throws {
        let job = domain + "/dev.fleetbridge.service"
        // Cleanup and rollback must run even when the installer’s caller is cancelled.
        try await Task.detached {
            do {
                _ = try await CommandRunner.runAsync("/bin/launchctl",
                            arguments: ["bootout", job], timeout: 25, interactive: true)
            } catch {
                if (try? await CommandRunner.runAsync("/bin/launchctl",
                            arguments: ["print", job], timeout: 5, interactive: true)) != nil { throw error }
            }
        }.value
    }
}

/// Shared per-user installation, independent of either client's app directory.
@MainActor public final class ServiceInstaller {
    public let root:URL
    public let launchAgentURL:URL
    public var dataDirectory:URL {root.appendingPathComponent("data",isDirectory:true)}
    private let launcher:any ServiceLaunching
    private let verifySignature:(URL)throws->Void
    private let health:(URL,ServiceArtifactManifest)async throws->Bool
    public nonisolated static var defaultRoot:URL {FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/FleetBridge",isDirectory:true)}
    public nonisolated static var defaultLaunchAgent:URL {FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/dev.fleetbridge.service.plist")}
    public init(root:URL=ServiceInstaller.defaultRoot,launchAgentURL:URL=ServiceInstaller.defaultLaunchAgent,launcher:(any ServiceLaunching)?=nil,
                verifySignature:@escaping(URL)throws->Void=ServiceArtifact.verifySignature,health:((URL,ServiceArtifactManifest)async throws->Bool)?=nil) {
        self.root=root;self.launchAgentURL=launchAgentURL;self.launcher=launcher ?? LaunchctlService();self.verifySignature=verifySignature
        self.health=health ?? {directory,manifest in
            guard let registry=try ServiceRegistryFile.load(directory:directory) else {return false}
            let status=try await FleetBridgeClient(registry:registry).status();return status.buildVersion==manifest.version && status.protocolVersion==manifest.protocolVersion
        }
    }
    public func client()async throws->FleetBridgeClient {
        guard let registry=try ServiceRegistryFile.load(directory:dataDirectory) else {throw FleetBridgeError.unavailable}
        let client=try FleetBridgeClient(registry:registry);_ = try await client.status();return client
    }
    /// Only the first authority may import a dashboard. A later client adopts
    /// the existing service and never writes its stale layout over it.
    public func migrateIfNeeded(_ makeBootstrap:()throws->ServiceBootstrap)async throws->FleetBridgeSnapshot {
        let lockDirectory=root.appendingPathComponent("migration",isDirectory:true)
        let migrationLock=try await acquireLock(in:lockDirectory)
        defer {withExtendedLifetime(migrationLock) {}}
        let client=try await client(),snapshot=try await client.snapshot()
        let path=dataDirectory.appendingPathComponent("bootstrap.json")
        if let receipt=snapshot.state.migration {
            // A durable receipt means authority moved, not necessarily that the
            // mobile bind succeeded. Repeat activation before completing handoff.
            let activated=try await client.migrate(ServiceMigrationRequest(id:receipt.id,sourceDigest:receipt.sourceDigest))
            if let data=try ServicePrivateFiles.read(path,maximumBytes:64*1024*1024),
               let transfer=try? JSONDecoder().decode(ServiceBootstrap.self,from:data),
               transfer.id==receipt.id,transfer.sourceDigest==receipt.sourceDigest {try? FileManager.default.removeItem(at:path)}
            return activated
        }
        let transfer:ServiceBootstrap
        if let saved=try ServicePrivateFiles.read(path,maximumBytes:64*1024*1024) {transfer=try JSONDecoder().decode(ServiceBootstrap.self,from:saved)}
        else {
            transfer=try makeBootstrap()
            guard transfer.isValid else {throw FleetBridgeError.invalid}
            try ServicePrivateFiles.write(JSONEncoder().encode(transfer),to:path,maximumBytes:64*1024*1024)
        }
        guard transfer.isValid else {throw FleetBridgeError.invalid}
        let result=try await client.migrate(ServiceMigrationRequest(id:transfer.id,sourceDigest:transfer.sourceDigest))
        guard result.state.migration?.id==transfer.id,result.state.migration?.sourceDigest==transfer.sourceDigest else {throw FleetBridgeError.conflict}
        return result
    }
    public func ensureInstalled(_ bundled:ServiceArtifact)async throws->ServiceArtifact {
        try ServicePrivateFiles.prepareDirectory(root)
        let installationLock=try await acquireLock(in:root)
        defer {withExtendedLifetime(installationLock) {}}
        // Validate the supplied signed bundle even if a newer service will be
        // reused. A corrupt candidate must never change a working installation.
        try bundled.validate(signature:verifySignature)
        let current=try installedArtifact()
        if let current,compare(current.manifest.version,bundled.manifest.version) != .orderedAscending {
            try current.validate(signature:verifySignature)
            if (try? await health(dataDirectory,current.manifest)) != true {
                try writeLaunchAgent(current);try await launcher.startForInstallation(plist: launchAgentURL);try await waitForHealth(current.manifest)
            }
            return current
        }
        let versions=root.appendingPathComponent("versions",isDirectory:true)
        try ServicePrivateFiles.prepareDirectory(versions)
        let destination=versions.appendingPathComponent(bundled.manifest.installationName,isDirectory:true)
        if !FileManager.default.fileExists(atPath:destination.path) {
            let staging=versions.appendingPathComponent(".stage-"+UUID().uuidString,isDirectory:true)
            try ServicePrivateFiles.prepareDirectory(staging)
            defer {try? FileManager.default.removeItem(at:staging)}
            for (name,limit) in [("fleetbridge",64*1024*1024),("wokintosh_agent.py",8*1024*1024),("manifest.json",16384)] {
                let source=name=="fleetbridge" ? bundled.runtime : bundled.directory.appendingPathComponent(name)
                try ServicePrivateFiles.write(ServiceArtifact.read(source,limit:limit),to:staging.appendingPathComponent(name),maximumBytes:limit)
            }
            guard chmod(staging.appendingPathComponent("fleetbridge").path,0o700)==0 else {throw FleetBridgeError.unavailable}
            try ServiceArtifact(directory:staging).validate(signature:verifySignature)
            try FileManager.default.moveItem(at:staging,to:destination)
        }
        let candidate=try ServiceArtifact(directory:destination)
        try candidate.validate(signature:verifySignature)
        try ServicePrivateFiles.prepareDirectory(dataDirectory)
        let oldPlist=try readLaunchAgent()
        let oldMarker=try ServicePrivateFiles.read(root.appendingPathComponent("installed.json"),maximumBytes:16384)
        try await launcher.stopForInstallation()
        do {
            try writeLaunchAgent(candidate)
            try await launcher.startForInstallation(plist: launchAgentURL);try await waitForHealth(candidate.manifest)
            try ServicePrivateFiles.write(JSONEncoder().encode(candidate.manifest),to:root.appendingPathComponent("installed.json"),maximumBytes:16384)
            return candidate
        } catch {
            let failure=error
            // Preserve live data even if a candidate got far enough to mutate
            // it. Roll back executables/launch metadata only.
            do {
                try await launcher.stopForInstallation()
                if let oldPlist {try writeLaunchBytes(oldPlist)} else {try? FileManager.default.removeItem(at:launchAgentURL)}
                if let oldMarker {try ServicePrivateFiles.write(oldMarker,to:root.appendingPathComponent("installed.json"),maximumBytes:16384)}
                else {try? FileManager.default.removeItem(at:root.appendingPathComponent("installed.json"))}
                if oldPlist != nil {try await launcher.startForInstallation(plist: launchAgentURL)}
            } catch {throw FleetBridgeError.unavailable}
            throw failure
        }
    }
    private func installedArtifact()throws->ServiceArtifact? {
        guard let data=try ServicePrivateFiles.read(root.appendingPathComponent("installed.json"),maximumBytes:16384) else {return nil}
        let manifest=try JSONDecoder().decode(ServiceArtifactManifest.self,from:data)
        guard manifest.isValid else {throw FleetBridgeError.invalid}
        guard manifest.protocolVersion==FleetBridgeVersion.protocolVersion else {throw FleetBridgeError.unsupported}
        let artifact=try ServiceArtifact(directory:root.appendingPathComponent("versions/"+manifest.installationName))
        guard artifact.manifest==manifest else {throw FleetBridgeError.invalid};return artifact
    }
    private func acquireLock(in directory:URL)async throws->ServiceInstanceLock {
        let clock=ContinuousClock(),deadline=ContinuousClock.now.advanced(by:.seconds(180))
        while clock.now<deadline {
            do {return try ServiceInstanceLock(directory:directory)}
            catch ServiceLockError.busy {try await Task.sleep(for:.milliseconds(50))}
        }
        throw FleetBridgeError.unavailable
    }
    private func waitForHealth(_ manifest:ServiceArtifactManifest)async throws {
        let clock=ContinuousClock(),deadline=ContinuousClock.now.advanced(by:.seconds(10))
        while clock.now<deadline {
            if (try? await health(dataDirectory,manifest))==true {return}
            try await Task.sleep(for:.milliseconds(200))
        }
        throw FleetBridgeError.unavailable
    }
    private func compare(_ a:String,_ b:String)->ComparisonResult {a.compare(b,options:.numeric)}
    private func writeLaunchAgent(_ artifact:ServiceArtifact)throws {
        let properties:[String:Any]=[
            "Label":"dev.fleetbridge.service",
            "ProgramArguments":[artifact.runtime.path,"serve","--data-dir",dataDirectory.path,"--collector",artifact.collector.path],
            "RunAtLoad":true,"KeepAlive":true,"ThrottleInterval":10,"ExitTimeOut":20,"LimitLoadToSessionType":"Aqua"
        ]
        try writeLaunchBytes(PropertyListSerialization.data(fromPropertyList:properties,format:.xml,options:0))
    }
    private func readLaunchAgent()throws->Data? {
        var info=stat()
        if lstat(launchAgentURL.path,&info) != 0 {if errno==ENOENT {return nil};throw FleetBridgeError.unavailable}
        try ServicePrivateFiles.check(info)
        return try ServiceArtifact.read(launchAgentURL,limit:16384)
    }
    private func writeLaunchBytes(_ bytes:Data)throws {
        let parent=launchAgentURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var info=stat();guard lstat(parent.path,&info)==0,info.st_mode & S_IFMT == S_IFDIR,info.st_uid==geteuid(),info.st_mode & 0o022==0 else {throw FleetBridgeError.invalid}
        _ = try readLaunchAgent()
        let temporary=parent.appendingPathComponent(".fleetbridge-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:temporary)}
        guard FileManager.default.createFile(atPath:temporary.path,contents:bytes,attributes:[.posixPermissions:0o600]),rename(temporary.path,launchAgentURL.path)==0 else {throw FleetBridgeError.unavailable}
    }
}
