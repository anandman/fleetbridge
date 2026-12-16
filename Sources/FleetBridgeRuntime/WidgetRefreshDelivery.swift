import CryptoKit
import Foundation
import OSLog
import FleetBridgeCore
import FleetBridgeMacTransport

/// Track material changes independently of the observation timestamps and timer ticks.
@MainActor enum WidgetRefreshContent {
    struct Agent: Encodable {
        let id: String
        let name: String
        let project: String
        let state: AgentState
        let connected: Bool
        let unread: Bool
        let monitoring: Bool
    }

    struct AgentList: Encodable {
        let id: UUID
        let name: String
        let offline: Int
        let earlierDone: Int
        let visible: [Agent]
        let earlier: [Agent]
    }

    struct Music: Encodable {
        let host: String
        let state: RemoteSourceState
        let title: String
        let artist: String
        let album: String
        let playing: Bool
    }

    struct System: Encodable {
        let host: String
        let state: RemoteSourceState
        let highCPU: Bool
        let highMemory: Bool
        let lowDrives: [String]
        let drives: [String]
    }

    static func fingerprints(in snapshot: FleetBridgeSnapshot, kinds: Set<WidgetRefreshKind>, at now: Date) -> [WidgetRefreshKind: Data] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        func digest<Value: Encodable>(_ value: Value) -> Data? {
            guard let serialized = try? encoder.encode(value) else { return nil }
            return Data(SHA256.hash(data: serialized))
        }
        var result: [WidgetRefreshKind: Data] = [:]
        if kinds.contains(.agents) {
            let lists = snapshot.state.configuration.views.filter(\.published).map { view in
                let agents = snapshot.agents(for: view, at: now)
                return AgentList(id: view.id, name: view.name, offline: agents.offlineSourceCount ?? 0,
                                 earlierDone: agents.earlierDoneCount, visible: rows(agents.rows),
                                 earlier: rows(agents.earlierRows ?? []))
            }
            result[.agents] = digest(lists)
        }

        if kinds.contains(.nowPlaying) || kinds.contains(.system),
           let feed = try? DeviceWidgetRouting.feed(in: snapshot.state, at: now) {
            if kinds.contains(.nowPlaying) {
                result[.nowPlaying] = digest(feed.music.map {
                    Music(host: $0.hostID, state: $0.state, title: $0.title, artist: $0.artist, album: $0.album, playing: $0.isPlaying)
                })
            }
            if kinds.contains(.system) {
                result[.system] = digest(feed.systems.map { source in
                    let cpu = SystemMetricFraction.cpu(source.cpuPercent)
                    let memory = SystemMetricFraction.used(source.memoryUsedBytes, total: source.memoryTotalBytes)
                    let low = source.drives.filter { (SystemMetricFraction.driveUsed(free: $0.freeBytes, total: $0.totalBytes) ?? 0) >= 0.9 }
                    return System(host: source.hostID, state: source.state,
                                  highCPU: (cpu ?? 0) >= 0.9, highMemory: (memory ?? 0) >= 0.9,
                                  lowDrives: low.map(\.name).sorted(), drives: source.drives.map(\.name).sorted())
                })
            }
        }
        return result
    }

    private static func rows(_ rows: [PublishedAgentRow]) -> [Agent] {
        rows.sorted { $0.id < $1.id }.map { row in
            Agent(id: row.id, name: row.session.title, project: row.session.project, state: row.session.state,
                  connected: row.connected, unread: row.completionPending,
                  monitoring: row.session.background?.activeTasks.contains { $0.effectiveRole == .monitor } == true)
        }
    }
}

@MainActor final class WidgetRefreshDelivery {
    private static let limit = 128 * 1024
    private static let expiry: TimeInterval = 7 * 86400
    private static let minimumInterval: TimeInterval = 90
    private let file: URL
    private let sender: AgentPushSender
    private let log = Logger(subsystem: "dev.fleetbridge.service", category: "WidgetRefresh")

    private struct Subscription: Codable, Equatable {
        let revision: UInt64
        let registeredAt: Date
        var options: WidgetRefreshOptions?
        var lastAttempt: Date?
    }

    private struct Store: Codable, Equatable {
        var binding: String?
        var subscriptions: [UUID: Subscription] = [:]
    }

    private var store: Store?
    private var binding: String?
    private var baseline: [UUID: [WidgetRefreshKind: Data]] = [:]
    private var deliveries: [UUID: Task<Void, Never>] = [:]

    init(directory: URL, sender: AgentPushSender) {
        file = directory.appendingPathComponent("widget-refresh-subscriptions.json")
        self.sender = sender
        do {
            if let data = try ServicePrivateFiles.read(file, maximumBytes: Self.limit) {
                store = try JSONDecoder().decode(Store.self, from: data)
            } else {
                store = Store()
            }
        } catch {
            // Keep the registration file available for recovery.
            store = nil
        }
    }

    func activate(token: String?, publisherID: UUID) {
        let nextBinding = token.map {
            SHA256.hash(data: Data("\(publisherID.uuidString)|\($0)".utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if binding != nextBinding {
            for task in deliveries.values { task.cancel() }
            baseline.removeAll()
        }
        binding = nextBinding
        guard let binding, let store, store.binding != binding else { return }
        do { try save(Store(binding: binding)) }
        catch { self.store = nil }
    }

    func register(_ request: WidgetRefreshRegistration, at now: Date) throws -> WidgetRefreshReceipt {
        guard request.isValid else { throw FleetBridgeError.invalid }
        guard binding != nil, var next = store, next.binding == binding else { throw FleetBridgeError.unavailable }
        prune(&next, at: now)
        let previous = next.subscriptions[request.deviceID]
        guard request.revision > (previous?.revision ?? 0) else { throw FleetBridgeError.conflict }
        guard previous != nil || next.subscriptions.count < 128 else { throw AgentControlError.busy }
        if let options = request.options {
            let duplicates = next.subscriptions.filter { id, subscription in
                id != request.deviceID && subscription.options?.deviceToken == options.deviceToken
                    && subscription.options?.environment == options.environment
            }
            for (id, var subscription) in duplicates {
                subscription.options = nil
                next.subscriptions[id] = subscription
            }
            let active = next.subscriptions.values.filter { $0.options != nil }.count
            guard previous?.options != nil || active < 32 else { throw AgentControlError.busy }
        }
        next.subscriptions[request.deviceID] = Subscription(revision: request.revision, registeredAt: now,
                                                            options: request.options, lastAttempt: previous?.lastAttempt)
        try save(next)
        if previous?.options != request.options { baseline.removeValue(forKey: request.deviceID) }
        for (id, task) in deliveries where next.subscriptions[id]?.options == nil || id == request.deviceID && request.options != previous?.options {
            task.cancel()
        }
        return WidgetRefreshReceipt(registered: request.options != nil,
                                    deliveryConfigured: request.options.map { sender.configured(for: $0.environment) } ?? false)
    }

    func observe(_ snapshot: FleetBridgeSnapshot, at now: Date) {
        guard binding != nil, var next = store, next.binding == binding,
              snapshot.state.configuration.publishing.enabled else { return }
        prune(&next, at: now)
        let eligible = next.subscriptions.compactMapValues(\.options).filter { id, options in
            if baseline[id] == nil { return true }
            let due = next.subscriptions[id]?.lastAttempt.map { now.timeIntervalSince($0) >= Self.minimumInterval } ?? true
            return due && deliveries[id] == nil && sender.configured(for: options.environment)
        }
        let kinds = Set(eligible.values.flatMap(\.kinds))
        if kinds.isEmpty {
            try? save(next)
            return
        }
        let fingerprints = WidgetRefreshContent.fingerprints(in: snapshot, kinds: kinds, at: now)
        var outbound: [(UUID, WidgetRefreshOptions)] = []
        var updatedBaseline = baseline
        for (id, options) in eligible {
            let reading = fingerprints.filter { options.kinds.contains($0.key) }
            if let previous = baseline[id], reading != previous {
                next.subscriptions[id]?.lastAttempt = now
                outbound.append((id, options))
            }
            updatedBaseline[id] = reading
        }
        do { try save(next) } catch { return }
        baseline = updatedBaseline
        let currentBinding = binding
        for (id, options) in outbound {
            deliveries[id] = Task { [weak self] in
                await self?.deliver(options, to: id, binding: currentBinding, at: now)
            }
        }
    }

    func shutdown() async {
        let tasks = Array(deliveries.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func deliver(_ options: WidgetRefreshOptions, to id: UUID, binding: String?, at now: Date) async {
        defer { deliveries.removeValue(forKey: id) }
        guard !Task.isCancelled, self.binding == binding, store?.subscriptions[id]?.options == options else { return }
        let result = await sender.refreshWidgets(token: options.deviceToken, environment: options.environment, at: now)
        switch result {
        case .accepted: log.info("APNs accepted a WidgetKit refresh signal.")
        case .failed: log.error("APNs did not accept a WidgetKit refresh signal.")
        case .invalidToken:
            log.info("APNs rejected a stale WidgetKit registration.")
            guard self.binding == binding, var next = store, next.subscriptions[id]?.options == options else { return }
            next.subscriptions[id]?.options = nil
            baseline.removeValue(forKey: id)
            try? save(next)
        }
    }

    private func prune(_ next: inout Store, at now: Date) {
        next.subscriptions = next.subscriptions.filter { now.timeIntervalSince($0.value.registeredAt) < Self.expiry }
        baseline = baseline.filter { next.subscriptions[$0.key]?.options != nil }
    }

    private func save(_ next: Store) throws {
        guard next != store else { return }
        try ServicePrivateFiles.write(JSONEncoder().encode(next), to: file, maximumBytes: Self.limit)
        store = next
    }
}
