import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

/// A separate cadence keeps provider requests outside agent and system polling.
@MainActor final class CodexBarUsagePolling {
    private struct CollectorReport: Codable, Sendable {
        enum Status: String, Codable, Sendable { case disabled, ready, unavailable }
        let status: Status
        let providers: [Provider]
    }

    private typealias Provider = UsageFeed.Provider
    private typealias Source = UsageFeed.Source

    private struct Request: Sendable {
        let id: String
        let name: String
        let executable: String
        let arguments: [String]
        let machine: RemoteHost?
    }

    private let engine: AgentStateEngine
    private let collector: URL
    private let python = LocalPythonDiscovery()
    private var task: Task<Void, Never>?
    private var refresh: Task<Void, Never>?
    private var nextPollAt = Date.distantPast
    private var desktopInterestUntil = Date.distantPast
    private var reports: [String: (request: Request, source: Source)] = [:]
    private var publisher: UUID?

    init(engine: AgentStateEngine, collector: URL) {
        self.engine = engine
        self.collector = collector
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.refreshIfDue()
                do { try await Task.sleep(for: .seconds(15)) }
                catch { return }
            }
        }
    }

    func stop() async {
        let ticker = task
        let running = refresh
        task = nil
        ticker?.cancel()
        running?.cancel()
        await ticker?.value
        await running?.value
        reports.removeAll()
    }

    private func hasConsumers(at now: Date) -> Bool {
        engine.state.configuration.publishing.enabled || now < desktopInterestUntil
    }

    private func refreshIfDue(at now: Date = .now) {
        guard task != nil, refresh == nil else { return }
        guard hasConsumers(at: now) else {
            reports.removeAll()
            publisher = nil
            nextPollAt = .distantPast
            return
        }
        let publisherID = engine.state.configuration.publishing.publisherID
        guard publisherID != publisher || now >= nextPollAt else { return }
        nextPollAt = now.addingTimeInterval(300)
        refresh = Task {
            await poll(publisherID: publisherID)
            refresh = nil
        }
    }

    func encodedFeed(local: Bool = false) throws -> Data {
        if local {
            desktopInterestUntil = Date.now.addingTimeInterval(90)
            refreshIfDue()
        }
        let configuration = engine.state.configuration
        let sources = publisher == configuration.publishing.publisherID ? reports.values.compactMap { record in
            isConfigured(record.request) ? record.source : nil
        } : []
        return try JSONEncoder().encode(UsageFeed(publisherID: configuration.publishing.publisherID,
                                            sources: sources.sorted { $0.name < $1.name }))
    }

    private func isConfigured(_ request: Request) -> Bool {
        guard let machine = request.machine else { return true }
        return engine.state.configuration.machines.contains(machine) && machine.enabled
    }

    private func poll(publisherID: UUID) async {
        if publisher != publisherID { reports.removeAll(); publisher = publisherID }
        var requests: [Request] = []
        if let interpreter = await python.path() {
            requests.append(Request(id: "local", name: engine.state.feeds["local"]?.displayName ?? "This Mac",
                                    executable: interpreter, arguments: [collector.path, "usage-source", "snapshot"], machine: nil))
        }
        requests += engine.state.configuration.machines.filter(\.enabled).prefix(16).compactMap { host in
            guard let arguments = RemoteCommand.codexBarUsageArguments(destination: host.destination, collectorPath: host.collectorPath) else { return nil }
            return Request(id: host.id.uuidString, name: host.name, executable: "/usr/bin/ssh", arguments: arguments, machine: host)
        }
        reports = reports.filter { isConfigured($0.value.request) }
        await withTaskGroup(of: (Request, CollectorReport?).self) { group in
            for request in requests {
                group.addTask {
                    let data = try? await CommandRunner.runAsync(request.executable, arguments: request.arguments,
                                                      timeout: 24, maxBytes: 192 * 1024)
                    let report = data.flatMap { try? JSONDecoder().decode(CollectorReport.self, from: $0) }
                    return (request, report)
                }
            }
            for await (request, report) in group {
                let publishing = engine.state.configuration.publishing
                guard !Task.isCancelled, hasConsumers(at: .now), publishing.publisherID == publisherID,
                      isConfigured(request) else { continue }
                if report?.status == .disabled {
                    reports.removeValue(forKey: request.id)
                } else if let report, report.status == .ready, report.providers.count <= 24,
                          report.providers.allSatisfy(\.isValid),
                          Set(report.providers.map(\.provider)).count == report.providers.count {
                    reports[request.id] = (request, Source(id: request.id, name: request.name, unavailable: false, providers: report.providers))
                } else if report?.status == .unavailable || reports[request.id] != nil {
                    let previous = reports[request.id]?.source.providers ?? []
                    reports[request.id] = (request, Source(id: request.id, name: request.name, unavailable: true, providers: previous))
                }
            }
        }
    }
}
