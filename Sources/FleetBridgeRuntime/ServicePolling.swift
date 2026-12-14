import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

@MainActor public final class ServicePolling {
    private struct Request:Sendable {let id:String;let name:String;let executable:String;let arguments:[String];let machine:RemoteHost?}
    private struct Result:Sendable {let request:Request;let snapshot:Snapshot?;let error:String?}
    private let engine:AgentStateEngine
    private let collector:URL
    private let interval:TimeInterval
    private let python=LocalPythonDiscovery()
    private var task:Task<Void,Never>?
    private var controllingMusic: Set<String> = []
    private var resolvingRexTab = false
    public private(set) var lastPollAt:Date?
    var didIngest: ((FleetBridgeSnapshot, Date) -> Void)?
    public private(set) var problem:String?
    public init(engine:AgentStateEngine,collector:URL,interval:TimeInterval=8) {self.engine=engine;self.collector=collector;self.interval=max(0.1,min(3600,interval))}
    public func start() {
        guard task==nil else {return}
        task=Task { [weak self] in
            while !Task.isCancelled {
                guard let self else {return}
                await self.poll()
                do {try await Task.sleep(for:.seconds(self.interval))} catch {return}
            }
        }
    }
    public func stop()async {let current=task;task=nil;current?.cancel();await current?.value}
    func controlMobileNowPlaying(_ request: MobileMusicCommand, target: String,
                                 checkPairing: () throws -> Void) async throws -> Bool {
        try await controlNowPlaying(request.command, sharedOnly: true) { current in
            try checkPairing()
            try DeviceWidgetRouting.authorize(request, in: engine.state)
            guard current == target else { throw FleetMusicError.changed }
        }
    }

    func controlNowPlaying(_ command: FleetMusicCommand, sharedOnly: Bool,
                           authorize: (String) throws -> Void = { _ in }) async throws -> Bool {
        let key = try FleetMusicRouting.target(for: command, in: engine.state, at: Date(), sharedOnly: sharedOnly)
        try authorize(key)
        guard controllingMusic.insert(key).inserted else { throw FleetMusicError.busy }
        defer { controllingMusic.remove(key) }

        let executable: String
        let arguments: [String]
        if key == "local" {
            guard let python = await python.path() else { throw FleetMusicError.unconfirmed }
            guard try FleetMusicRouting.target(for: command, in: engine.state, at: Date(), sharedOnly: sharedOnly) == key else { throw FleetMusicError.changed }
            try authorize(key)
            executable = python
            arguments = [collector.path, "now-playing-control", command.action.rawValue, command.controlID] + (sharedOnly ? [] : ["--local-sources"])
        } else {
            guard let machine = engine.state.configuration.machines.first(where: { $0.id.uuidString == key && $0.enabled }),
                  let remote = RemoteCommand.nowPlayingArguments(destination: machine.destination, collectorPath: machine.collectorPath, command: command) else {
                throw FleetMusicError.changed
            }
            executable = "/usr/bin/ssh"
            arguments = remote
        }
        let result: [String: String]
        do {
            result = try await Task.detached(priority: .userInitiated) {
                let data = try CommandRunner.run(executable, arguments: arguments, timeout: 11, maxBytes: 4096)
                return try JSONDecoder().decode([String: String].self, from: data)
            }.value
        } catch { throw FleetMusicError.unconfirmed }
        guard result["status"] == "ok" else { throw FleetMusicError.unconfirmed }
        try authorize(key)
        guard let value = result["music"], let reading = Self.decodeReadback(value),
              reading.available, reading.isValid, !reading.title.isEmpty,
              FleetMusicCommand.validControlID(reading.controlID),
              (-30...NativeSourcePresentation.freshnessInterval).contains(Date().timeIntervalSince(reading.updatedAt))
              else { return false }
        switch command.action {
        case .play where reading.isPlaying, .pause where !reading.isPlaying:
            return try engine.recordPlayback(reading, hostID: command.hostID, key: key)
        default: return false
        }
    }

    func resolveMobileRexTab(_ route: PhoneRoute) async -> RexTabLink? {
        guard !resolvingRexTab, let source = rexSource(for: route) else { return nil }
        resolvingRexTab = true
        defer { resolvingRexTab = false }

        let executable: String
        let arguments: [String]
        if let machine = source.machine {
            guard let remote = RemoteCommand.rexTabArguments(destination: machine.destination,
                    collectorPath: machine.collectorPath, provider: source.provider,
                    sessionID: source.sessionID, hostID: source.hostID) else { return nil }
            executable = "/usr/bin/ssh"
            arguments = remote
        } else {
            guard let lookup = RemoteCommand.rexTabLookup(provider: source.provider, sessionID: source.sessionID,
                    hostID: source.hostID), let interpreter = await python.path(),
                  rexSource(for: route) == source else { return nil }
            executable = interpreter
            arguments = [collector.path] + lookup
        }

        let link = await Task.detached(priority: .userInitiated) {
            guard let data = try? CommandRunner.run(executable, arguments: arguments, timeout: 3.5, maxBytes: 512),
                  let decoded = try? JSONDecoder().decode(RexTabLink.self, from: data),
                  decoded.url != nil else { return nil as RexTabLink? }
            return decoded
        }.value
        guard rexSource(for: route) == source else { return nil }
        return link
    }

    private struct RexSource: Equatable {
        let hostID: String
        let provider: String
        let sessionID: String
        let machine: RemoteHost?
    }

    private func rexSource(for route: PhoneRoute) -> RexSource? {
        let now = Date()
        guard engine.state.configuration.publishing.enabled,
              let feed = try? engine.feed(at: now), let row = route.resolve(in: feed),
              row.freshness(at: now) == .current, row.session.isHelper != true else { return nil }
        let matchingFeeds = engine.state.feeds.filter { $0.value.connected && $0.value.snapshot?.host.id == row.hostID }
        guard matchingFeeds.count == 1, let key = matchingFeeds.first?.key else { return nil }
        var machine: RemoteHost?
        if key != "local" {
            guard let configured = engine.state.configuration.machines.first(where: { $0.id.uuidString == key && $0.enabled })
            else { return nil }
            machine = configured
        }
        return RexSource(hostID: row.hostID, provider: row.session.provider, sessionID: row.session.id, machine: machine)
    }

    private static func decodeReadback(_ value: String) -> SharedMusic? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let time = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time) { return date }
            return try Date.ISO8601FormatStyle().parse(time)
        }
        return try? decoder.decode(SharedMusic.self, from: Data(value.utf8))
    }

    private func poll()async {
        var feeds=engine.state.feeds
        var requests:[Request]=[]
        if let executable=await python.path() {
            requests.append(Request(id:"local",name:"This Mac",executable:executable,arguments:[collector.path,"snapshot","--json","--local-sources"],machine:nil))
        } else {
            var feed=feeds["local"] ?? FeedStatus(name:"This Mac")
            feed.error="Python 3.10 or later is unavailable";feed.refreshedAt=Date();feeds["local"]=feed
        }
        for host in engine.state.configuration.machines where host.enabled {
            guard let arguments=RemoteCommand.arguments(destination:host.destination,collectorPath:host.collectorPath) else {continue}
            requests.append(Request(id:host.id.uuidString,name:host.name,executable:"/usr/bin/ssh",arguments:arguments,machine:host))
        }
        await withTaskGroup(of:Result.self) {group in
            for request in requests {
                group.addTask {
                    do {
                        let snapshot=try await Task.detached(priority:.utility) {
                            try Snapshot.decode(CommandRunner.run(request.executable,arguments:request.arguments,timeout:12))
                        }.value
                        return Result(request:request,snapshot:snapshot,error:nil)
                    } catch {return Result(request:request,snapshot:nil,error:error.localizedDescription)}
                }
            }
            for await result in group {
                guard !Task.isCancelled else {continue}
                if let machine=result.request.machine,!engine.state.configuration.machines.contains(machine) {continue}
                if let snapshot=result.snapshot {feeds[result.request.id]=FeedStatus(name:result.request.name,snapshot:snapshot,refreshedAt:Date())}
                else {
                    var retained=feeds[result.request.id] ?? FeedStatus(name:result.request.name)
                    retained.error=result.error ?? "Collector unavailable";retained.refreshedAt=Date();feeds[result.request.id]=retained
                }
            }
        }
        guard !Task.isCancelled else {return}
        let allowed=Set(engine.state.configuration.machines.filter(\.enabled).map{$0.id.uuidString}).union(["local"])
        feeds=feeds.filter{allowed.contains($0.key)}
        do {
            let now = Date()
            try engine.ingest(feeds, at: now)
            lastPollAt = now
            problem = nil
            didIngest?(engine.snapshot, now)
        }
        catch {problem="Collector state could not be saved"}
    }
}
