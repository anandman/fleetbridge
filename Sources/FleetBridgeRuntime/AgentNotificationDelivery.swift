import Foundation
import CryptoKit
import OSLog
import FleetBridgeCore
import FleetBridgeMacTransport

struct AgentNotificationQueue: Codable, Equatable {
    struct Device: Codable, Equatable {
        let options: AgentNotificationOptions
        let lastRegistered: Date
    }

    struct Delivery: Codable, Equatable {
        let id: UUID
        let deviceID: UUID
        let event: AgentAlertEvent
    }

    struct Mutation: Codable, Equatable {
        let revision: UInt64
        let acceptedAt: Date
    }

    var binding: String?
    var mutations: [UUID: Mutation] = [:]
    var devices: [UUID: Device] = [:]
    var pending: [Delivery] = []
    var seen: [String: Date] = [:]

    mutating func register(_ registration: AgentNotificationRegistration, at now: Date) throws {
        let id = registration.deviceID
        guard registration.revision > (mutations[id]?.revision ?? 0) else { throw FleetBridgeError.conflict }
        guard mutations[id] != nil || mutations.count < 256 else { throw AgentControlError.busy }
        mutations[id] = Mutation(revision: registration.revision, acceptedAt: now)
        guard let proposed = registration.options else { remove(id); return }
        let options = AgentNotificationOptions(deviceToken: proposed.deviceToken, environment: proposed.environment,
                                               viewID: proposed.viewID, needsYou: proposed.needsYou, done: proposed.done,
                                               decisions: proposed.decisions)
        let duplicateIDs = devices.keys.filter { otherID in
            otherID != id && devices[otherID]?.options.environment == options.environment &&
                devices[otherID]?.options.deviceToken == options.deviceToken
        }
        for duplicateID in duplicateIDs { remove(duplicateID) }
        guard devices[id] != nil || devices.count < 32 else { throw AgentControlError.busy }
        if let previous = devices[id]?.options, previous != options {
            pending.removeAll { delivery in
                delivery.deviceID == id && (previous.deviceToken != options.deviceToken ||
                    previous.environment != options.environment || previous.viewID != options.viewID ||
                    !options.includes(delivery.event.kind))
            }
        }
        devices[id] = Device(options: options, lastRegistered: now)
    }

    mutating func enqueue(_ event: AgentAlertEvent, recipients: Set<UUID>) {
        guard seen[event.identity] == nil else { return }
        seen[event.identity] = event.observedAt
        pending.removeAll { $0.event.rowID == event.rowID }
        for deviceID in recipients.sorted(by: { $0.uuidString < $1.uuidString }) {
            pending.append(Delivery(id: UUID(), deviceID: deviceID, event: event))
        }
        if pending.count > 128 { pending.removeFirst(pending.count - 128) }
        if seen.count > 2048 {
            seen = Dictionary(uniqueKeysWithValues: seen.sorted { $0.value > $1.value }.prefix(2048).map { ($0.key, $0.value) })
        }
    }

    mutating func remove(_ deviceID: UUID) {
        devices.removeValue(forKey: deviceID)
        pending.removeAll { $0.deviceID == deviceID }
    }

    mutating func prune(at now: Date) {
        let expired = devices.compactMap { id, device in
            now.timeIntervalSince(device.lastRegistered) >= 30 * 86400 ? id : nil
        }
        for id in expired { remove(id) }
        pending.removeAll { now.timeIntervalSince($0.event.observedAt) >= 120 || now < $0.event.observedAt }
        seen = seen.filter { now.timeIntervalSince($0.value) < 7 * 86400 }
        mutations = mutations.filter { now.timeIntervalSince($0.value.acceptedAt) < 30 * 86400 }
    }
}

@MainActor final class AgentNotificationDelivery {
    private static let maximumBytes = 1024 * 1024
    private let log = Logger(subsystem: "dev.fleetbridge.service", category: "AgentNotifications")
    private let file: URL
    private let engine: AgentStateEngine
    private let sender: AgentPushSender
    private var queue: AgentNotificationQueue?
    private var previous: FleetBridgeSnapshot?
    private var activeBinding: String?
    private var pairingToken: String?
    private var drain: Task<Void, Never>?

    init(directory: URL, engine: AgentStateEngine, sender: AgentPushSender? = nil) {
        self.engine = engine
        file = directory.appendingPathComponent("notification-subscriptions.json")
        self.sender = sender ?? AgentPushSender(directory: directory)
        do {
            if let stored = try ServicePrivateFiles.read(file, maximumBytes: Self.maximumBytes) {
                queue = try JSONDecoder().decode(AgentNotificationQueue.self, from: stored)
            } else {
                queue = AgentNotificationQueue()
            }
        } catch {
            // Preserve the file for recovery and keep agent collection available.
            queue = nil
        }
    }

    func activate(token: String?) {
        let publisher = engine.state.configuration.publishing.publisherID
        let binding = token.map { key in
            SHA256.hash(data: Data("\(publisher.uuidString)|\(key)".utf8)).map { String(format: "%02x", $0) }.joined()
        }
        if activeBinding != binding { previous = nil }
        activeBinding = binding
        pairingToken = token
        guard let queue, queue.binding != binding else { return }
        do { try save(AgentNotificationQueue(binding: binding)) }
        catch { self.queue = nil }
    }

    func register(_ registration: AgentNotificationRegistration, at now: Date) throws -> AgentNotificationReceipt {
        guard activeBinding != nil, var next = queue, next.binding == activeBinding else { throw FleetBridgeError.unavailable }
        next.prune(at: now)
        try next.register(registration, at: now)
        try save(next)
        let ready = registration.options.map { sender.configured(for: $0.environment) } ?? false
        return AgentNotificationReceipt(registered: registration.options != nil, deliveryConfigured: ready)
    }

    func observe(_ snapshot: FleetBridgeSnapshot, at now: Date) {
        guard snapshot.state.configuration.publishing.enabled, activeBinding != nil, var next = queue,
              next.binding == activeBinding else { return }
        next.prune(at: now)
        let views = snapshot.state.configuration.views.filter(\.published)
        if !next.devices.isEmpty {
            for event in AgentAlertEvents.transitions(from: previous, to: snapshot, at: now) {
                let matching = Set(views.filter { AgentAlertEvents.visibleRow(event, in: $0, snapshot: snapshot, at: now) != nil }.map(\.id))
                let recipients = next.devices.filter { _, device in
                    let options = device.options
                    return matching.contains(options.viewID) && options.includes(event.kind) && sender.configured(for: options.environment)
                }
                next.enqueue(event, recipients: Set(recipients.keys))
            }
        }
        do {
            try save(next)
            previous = snapshot
        } catch {
            // A disk failure must not send an unrecorded alert.
            previous = nil
            return
        }
        if drain == nil && !next.pending.isEmpty {
            drain = Task { [weak self] in await self?.deliverPending() }
        }
    }

    func deliverDecision(_ route: GiteaDecisionRoute) async {
        guard let binding = activeBinding, let token = pairingToken, let queue, queue.binding == binding,
              route.publisherID == engine.state.configuration.publishing.publisherID,
              let sealed = try? route.seal(pairingToken: token) else { return }
        let now = Date()
        for (id, device) in queue.devices where device.options.decisions == true {
            guard !Task.isCancelled, activeBinding == binding,
                  engine.state.configuration.publishing.enabled else { return }
            guard self.queue?.devices[id] == device,
                  now.timeIntervalSince(device.lastRegistered) < 30 * 24 * 60 * 60 else { continue }
            let result = await sender.deliverDecision(sealed, token: device.options.deviceToken,
                                                      environment: device.options.environment, at: now)
            switch result {
            case .accepted: log.info("APNs accepted a Gitea decision alert.")
            case .invalidToken: log.info("APNs rejected the device registration for a Gitea decision alert.")
            case .failed: log.error("APNs did not accept a Gitea decision alert.")
            }
        }
    }

    func shutdown() async {
        drain?.cancel()
        await drain?.value
    }

    private func deliverPending() async {
        defer { drain = nil }
        while !Task.isCancelled, activeBinding != nil, let queue, queue.binding == activeBinding,
              engine.state.configuration.publishing.enabled, let delivery = queue.pending.first {
            var next = queue
            next.pending.removeFirst()
            // Claim before sending. An ambiguous network failure cannot replay this alert.
            do { try save(next) } catch { return }
            let now = Date()
            guard now.timeIntervalSince(delivery.event.observedAt) < 120, now >= delivery.event.observedAt,
                  let device = next.devices[delivery.deviceID], device.options.includes(delivery.event.kind),
                  let view = engine.state.configuration.views.first(where: { $0.id == device.options.viewID }),
                  let row = AgentAlertEvents.visibleRow(delivery.event, in: view, snapshot: engine.snapshot, at: now) else { continue }
            let sealedPreview: String?
            if delivery.event.sourceKey != nil, let pairingToken {
                let route = AgentNotificationRoute(publisherID: engine.state.configuration.publishing.publisherID,
                                                   widgetID: view.id, rowID: row.id)
                sealedPreview = try? AgentAlertEvents.preview(kind: delivery.event.kind, row: row, route: route)
                    .seal(pairingToken: pairingToken)
            } else {
                sealedPreview = nil
            }
            let result = await sender.deliver(delivery.event.kind, id: delivery.id, token: device.options.deviceToken,
                                              environment: device.options.environment, at: now, sealedPreview: sealedPreview)
            switch result {
            case .accepted: log.info("APNs accepted an agent alert.")
            case .invalidToken: log.info("APNs rejected a stale device registration.")
            case .failed: log.error("APNs did not accept an agent alert.")
            }
            if result == .invalidToken, var latest = self.queue, latest.binding == queue.binding,
               latest.devices[delivery.deviceID] == device {
                latest.remove(delivery.deviceID)
                try? save(latest)
            }
        }
    }

    private func save(_ next: AgentNotificationQueue) throws {
        guard next != queue else { return }
        let data = try JSONEncoder().encode(next)
        try ServicePrivateFiles.write(data, to: file, maximumBytes: Self.maximumBytes)
        queue = next
    }
}
