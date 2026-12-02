import Foundation
import Dispatch
import Darwin
import Security
import FleetBridgeCore
import FleetBridgeMacTransport
import FleetBridgeRuntime

private final class SignalWaiter:@unchecked Sendable {
    private let lock=NSLock()
    private var continuation:CheckedContinuation<Void,Never>?
    private var sources:[DispatchSourceSignal]=[]
    func wait()async {
        await withCheckedContinuation {continuation in
            lock.lock();self.continuation=continuation;lock.unlock()
            for code in [SIGTERM,SIGINT] {
                signal(code,SIG_IGN)
                let source=DispatchSource.makeSignalSource(signal:code,queue:.global())
                source.setEventHandler { [weak self] in self?.finish() }
                sources.append(source);source.resume()
            }
        }
        for source in sources {source.cancel()};sources.removeAll()
    }
    private func finish() {lock.lock();let continuation=self.continuation;self.continuation=nil;lock.unlock();continuation?.resume()}
}

@main @MainActor struct FleetBridgeCommand {
    static func main()async {
        do {try await run(Array(CommandLine.arguments.dropFirst()))}
        catch {
            FileHandle.standardError.write(Data(("FleetBridge: "+error.localizedDescription+"\n").utf8))
            exit(1)
        }
    }
    private static func run(_ arguments:[String])async throws {
        guard let command=arguments.first else {throw UsageError()}
        if command=="--version" {print("FleetBridge \(FleetBridgeVersion.current) (protocol \(FleetBridgeVersion.protocolVersion))");return}
        guard ["serve","status","stop","configure-push"].contains(command) else {throw UsageError()}
        var options:[String:String]=[:];var index=1
        let allowed:Set<String>
        switch command {
        case "configure-push":
            allowed = ["--data-dir","--environment","--team-id","--key-id","--topic","--key-file"]
        case "serve":
            allowed = ["--data-dir","--collector","--mobile-token-file","--mobile-port","--poll-interval"]
        default:
            allowed = ["--data-dir"]
        }
        while index<arguments.count {
            let key=arguments[index]
            guard allowed.contains(key),options[key]==nil,index+1<arguments.count else {throw UsageError()}
            options[key]=arguments[index+1];index+=2
        }
        guard let path=options["--data-dir"],path.hasPrefix("/") else {throw UsageError()}
        let directory=URL(fileURLWithPath:path,isDirectory:true).standardizedFileURL
        if command=="configure-push" {
            guard let teamID=options["--team-id"],let keyID=options["--key-id"],let topic=options["--topic"],
                  let keyPath=options["--key-file"],keyPath.hasPrefix("/"),let environmentName=options["--environment"],
                  let environment=AgentPushEnvironment(rawValue:environmentName) else {throw UsageError()}
            let key=try readPushKey(keyPath)
            try AgentPushSender.install(directory:directory,teamID:teamID,keyID:keyID,topic:topic,keyPEM:key,environment:environment)
            print("APNs credentials saved. Restart FleetBridge to activate them.")
            return
        }
        if command=="status" || command=="stop" {
            guard let registry=try ServiceRegistryFile.load(directory:directory) else {throw FleetBridgeError.unavailable}
            let client=try FleetBridgeClient(registry:registry),status=try await client.status()
            if command=="stop" {
                guard kill(status.processID,SIGTERM)==0 else {throw FleetBridgeError.unavailable}
                print("Stopping FleetBridge.")
            } else {
                let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
                print(String(decoding:try encoder.encode(status),as:UTF8.self))
            }
            return
        }
        guard let collectorPath=options["--collector"],collectorPath.hasPrefix("/") else {throw UsageError()}
        let port:UInt16
        if let value=options["--mobile-port"] {guard let parsed=UInt16(value) else {throw UsageError()};port=parsed} else {port=8787}
        let interval:Double
        if let value=options["--poll-interval"] {guard let parsed=Double(value),parsed.isFinite,(0.1...3600).contains(parsed) else {throw UsageError()};interval=parsed} else {interval=8}
        let credentials:any ServiceCredentials
        if let file=options["--mobile-token-file"] {
            guard file.hasPrefix("/") else {throw UsageError()}
            credentials=FileServiceCredentials(url:URL(fileURLWithPath:file))
        } else {
            // This process has no credential UI. Legacy macOS Keychain requests
            // must fail promptly while locked so collection/admin stay usable.
            SecKeychainSetUserInteractionAllowed(false)
            credentials=KeychainServiceCredentials()
        }
        let runtime=try ServiceRuntime(directory:directory,collector:URL(fileURLWithPath:collectorPath),mobilePort:port,pollInterval:interval,credentials:credentials)
        do {
            try await runtime.start()
            print("FleetBridge is running.")
            await SignalWaiter().wait()
            await runtime.shutdown()
        } catch {await runtime.shutdown();throw error}
    }
    private static func readPushKey(_ path: String) throws -> Data {
        let descriptor = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadNoPermission) }
        try ServicePrivateFiles.check(info)
        let maximumBytes = 4096
        guard info.st_size <= maximumBytes, let data = try file.read(upToCount: maximumBytes + 1),
              data.count <= maximumBytes else { throw FleetBridgeError.invalid }
        return data
    }

    private struct UsageError:LocalizedError {
        var errorDescription:String? {
            """
            Usage:
              fleetbridge serve --data-dir ABSOLUTE_PATH --collector ABSOLUTE_PATH
              fleetbridge status|stop --data-dir ABSOLUTE_PATH
              fleetbridge configure-push --data-dir ABSOLUTE_PATH --environment sandbox|production --team-id TEAM --key-id KEY --topic APP_ID --key-file ABSOLUTE_PATH
              fleetbridge --version
            """
        }
    }
}
