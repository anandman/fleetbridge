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
    private var collectors: [String: Task<Void, Never>] = [:]
    private var retry: [String: (machine: RemoteHost, failures: Int, after: Date)] = [:]
    private var pendingFeeds: [String: Result] = [:]
    private var flushTask: Task<Void, Never>?
    private var controllingMusic: Set<String> = []
    private var resolvingRexTab = false
    private var rexUnreadQueue: [String: (source: RexSource, unread: Bool)] = [:]
    private var rexUnreadWorkers: [String: Task<Void, Never>] = [:]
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
    public func stop() async {
        let current = task
        task = nil
        current?.cancel()
        let collectionWorkers = Array(collectors.values)
        collectors.removeAll()
        for worker in collectionWorkers { worker.cancel() }
        let flush = flushTask
        flushTask = nil
        flush?.cancel()
        pendingFeeds.removeAll()
        retry.removeAll()
        let workers = Array(rexUnreadWorkers.values)
        rexUnreadQueue.removeAll()
        for worker in workers { worker.cancel() }
        await current?.value
        await flush?.value
        for worker in collectionWorkers { await worker.value }
        for worker in workers { await worker.value }
    }

    func mirrorManualBlock(_ row: PublishedAgentRow, unread: Bool) {
        guard let source = rexSource(for: row),
              rexUnreadWorkers[row.id] != nil || rexUnreadWorkers.count < 32 else { return }
        let id = row.id
        rexUnreadQueue[id] = (source, unread)
        guard rexUnreadWorkers[id] == nil else { return }
        // Serialize changes for the same pane and keep only the newest waiting intent.
        rexUnreadWorkers[id] = Task { [weak self] in await self?.drainRexUnread(row) }
    }

    private func drainRexUnread(_ row: PublishedAgentRow) async {
        defer {
            rexUnreadQueue.removeValue(forKey: row.id)
            rexUnreadWorkers.removeValue(forKey: row.id)
        }
        guard let label = Host.current().localizedName else { return }
        while !Task.isCancelled, let wish = rexUnreadQueue.removeValue(forKey: row.id) {
            let (source, unread) = wish
            let executable: String
            let arguments: [String]
            if let machine = source.machine {
                guard let remote = RemoteCommand.rexUnreadArguments(destination: machine.destination,
                        collectorPath: machine.collectorPath, provider: source.provider,
                        sessionID: source.sessionID, hostID: source.hostID, clientLabel: label, unread: unread)
                else { continue }
                executable = "/usr/bin/ssh"
                arguments = remote
            } else {
                guard let lookup = RemoteCommand.rexUnreadLookup(provider: source.provider,
                        sessionID: source.sessionID, hostID: source.hostID, clientLabel: label, unread: unread),
                      let interpreter = await python.path() else { continue }
                executable = interpreter
                arguments = [collector.path] + lookup
            }
            guard !Task.isCancelled, engine.state.blockedSessions.contains(row.id) == unread,
                  rexSource(for: row) == source else { continue }
            // Rex availability has no effect on the durable FleetBridge action.
            _ = try? await CommandRunner.runAsync(executable, arguments: arguments, timeout: 10, maxBytes: 512)
        }
    }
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
            let data = try await CommandRunner.runAsync(executable, arguments: arguments, timeout: 11,
                                                        maxBytes: 4096, interactive: true)
            result = try JSONDecoder().decode([String: String].self, from: data)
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

        guard let data = try? await CommandRunner.runAsync(executable, arguments: arguments, timeout: 3.5,
                                                         maxBytes: 512, interactive: true),
              let link = try? JSONDecoder().decode(RexTabLink.self, from: data),
              link.url != nil, rexSource(for: route) == source else { return nil }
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
              row.freshness(at: now) == .current else { return nil }
        return rexSource(for: row)
    }

    private func rexSource(for row: PublishedAgentRow) -> RexSource? {
        guard row.connected, row.session.isHelper != true else { return nil }
        let matchingFeeds = engine.state.feeds.filter { $0.value.connected && $0.value.snapshot?.host.id == row.hostID }
        guard matchingFeeds.count == 1, let (key, feed) = matchingFeeds.first,
              feed.snapshot?.sessions.contains(where: {
                  $0.id == row.session.id && $0.provider == row.session.provider && !$0.isHelper && $0.parentId == nil
              }) == true else { return nil }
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

    private func poll() async {
        let localPython = await python.path()
        guard !Task.isCancelled else { return }
        if let executable = localPython {
            schedule(Request(id: "local", name: "This Mac", executable: executable,
                             arguments: [collector.path, "snapshot", "--json", "--local-sources"], machine: nil))
        } else if engine.state.feeds["local"]?.error != "Python 3.10 or later is unavailable" {
            let request = Request(id: "local", name: "This Mac", executable: "", arguments: [], machine: nil)
            stage(Result(request: request, snapshot: nil, error: "Python 3.10 or later is unavailable"))
        }
        let now = Date()
        let machines = engine.state.configuration.machines.filter(\.enabled)
        let allowed = Set(machines.map { $0.id.uuidString }).union(["local"])
        retry = retry.filter { allowed.contains($0.key) }
        for host in machines {
            let id = host.id.uuidString
            if let previous = retry[id], previous.machine == host, now < previous.after { continue }
            guard let arguments = RemoteCommand.arguments(destination: host.destination,
                                                            collectorPath: host.collectorPath) else { continue }
            schedule(Request(id: id, name: host.name, executable: "/usr/bin/ssh", arguments: arguments, machine: host))
        }
        if !pendingFeeds.isEmpty || engine.state.feeds.keys.contains(where: { !allowed.contains($0) }) { scheduleFlush() }
    }

    private func schedule(_ request: Request) {
        guard collectors[request.id] == nil else { return }
        collectors[request.id] = Task { [weak self] in
            let result: Result
            do {
                let snapshot = try await CommandRunner.offload {
                    try Snapshot.decode(CommandRunner.run(request.executable, arguments: request.arguments, timeout: 12))
                }
                result = Result(request: request, snapshot: snapshot, error: nil)
            } catch {
                result = Result(request: request, snapshot: nil, error: error.localizedDescription)
            }
            guard let self, !Task.isCancelled else { return }
            self.collectors.removeValue(forKey: request.id)
            guard self.configured(request) else { return }
            if let machine = request.machine, result.snapshot == nil {
                let previous = self.retry[request.id]
                let failures = (previous?.machine == machine ? previous?.failures ?? 0 : 0) + 1
                let pause = min(60, self.interval * pow(2, Double(min(10, failures))))
                self.retry[request.id] = (machine, failures, Date().addingTimeInterval(pause))
            } else {
                self.retry.removeValue(forKey: request.id)
            }
            self.stage(result)
        }
    }

    private func configured(_ request: Request) -> Bool {
        guard let machine = request.machine else { return true }
        return engine.state.configuration.machines.contains(machine) && machine.enabled
    }

    private func stage(_ result: Result) {
        pendingFeeds[result.request.id] = result
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            guard let self else { return }
            // Combine results which arrive together without waiting for the slowest host.
            do { try await Task.sleep(for: .seconds(min(0.1, self.interval / 3))) }
            catch { return }
            self.flushTask = nil
            self.ingestAvailableFeeds()
        }
    }

    private func ingestAvailableFeeds() {
        let now = Date()
        let allowed = Set(engine.state.configuration.machines.filter(\.enabled).map { $0.id.uuidString }).union(["local"])
        var feeds = engine.state.feeds.filter { allowed.contains($0.key) }
        let results = pendingFeeds.values.filter { configured($0.request) }
        guard !results.isEmpty || feeds.count != engine.state.feeds.count else {
            pendingFeeds.removeAll()
            return
        }
        for result in results {
            let request = result.request
            if let snapshot = result.snapshot {
                feeds[request.id] = FeedStatus(name: request.name, snapshot: snapshot, refreshedAt: now)
            } else {
                var previous = feeds[request.id] ?? FeedStatus(name: request.name)
                previous.error = result.error ?? "Collector unavailable"
                previous.refreshedAt = now
                feeds[request.id] = previous
            }
        }
        do {
            try engine.ingest(feeds, at: now)
            pendingFeeds.removeAll()
            lastPollAt = now
            problem = nil
            didIngest?(engine.snapshot, now)
        } catch {
            problem = "Collector state could not be saved"
        }
    }
}
