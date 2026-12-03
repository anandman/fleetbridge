import Foundation
import CryptoKit
import FleetBridgeCore

struct AgentAlertEvent: Codable, Equatable, Sendable {
    let kind: AgentAlertKind
    let rowID: String
    let hostID: String
    let updatedAt: Date
    let observedAt: Date
    // Alerts already queued by older versions can still use the generic message.
    let sourceKey: String?

    var identity: String {
        let value = "\(kind.rawValue)|\(rowID)|\(updatedAt.timeIntervalSinceReferenceDate)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum AgentAlertEvents {
    static func transitions(from previous: FleetBridgeSnapshot?, to current: FleetBridgeSnapshot, at now: Date) -> [AgentAlertEvent] {
        guard let previous, previous.authorityID == current.authorityID else { return [] }
        let advanced = advancingSources(from: previous, to: current, at: now)
        guard !advanced.isEmpty else { return [] }
        let previousRows = indexed(previous.sourceRows(at: now))
        let currentRows = indexed(current.sourceRows(at: now))
        let previousReceipts = Dictionary(previous.state.completions.pending.map { ($0.id, $0.session.updatedAt) },
                                          uniquingKeysWith: max)

        let attention = currentRows.values.compactMap { row -> AgentAlertEvent? in
            guard row.connected, row.session.state == .needsAttention, let source = advanced[row.hostID],
                  fresh(row.session.updatedAt, at: now), row.session.updatedAt > source.baseline else { return nil }
            if let prior = previousRows[row.id] {
                guard prior.connected, prior.session.state != .needsAttention,
                      row.session.updatedAt > prior.session.updatedAt else { return nil }
            }
            return event(.needsYou, row: row, sourceKey: source.key, at: now)
        }
        let done = current.state.completions.pending.compactMap { receipt -> AgentAlertEvent? in
            guard let source = advanced[receipt.hostID], receipt.observedAt == now,
                  previousReceipts[receipt.id].map({ $0 < receipt.session.updatedAt }) ?? true,
                  let row = currentRows[receipt.id], row.connected,
                  row.session.backgroundCompletionCandidate.state == .finished,
                  fresh(receipt.session.updatedAt, at: now), receipt.session.updatedAt > source.baseline else { return nil }
            return event(.done, row: receipt.row, sourceKey: source.key, at: now)
        }
        return (attention + done).sorted { $0.identity < $1.identity }
    }

    static func visibleRow(_ event: AgentAlertEvent, in view: AgentView, snapshot: FleetBridgeSnapshot, at now: Date) -> SessionRow? {
        let sources = snapshot.state.feeds.filter { $0.value.connected && $0.value.snapshot?.host.id == event.hostID }
        guard view.published, sources.count == 1, let source = sources.first,
              event.sourceKey.map({ $0 == source.key }) ?? true,
              let observedAt = source.value.snapshot?.generatedAt, fresh(observedAt, at: now),
              let row = snapshot.rows(for: view, at: now).first(where: { $0.id == event.rowID && $0.connected }),
              row.session.updatedAt == event.updatedAt else { return nil }
        switch event.kind {
        case .needsYou: return row.session.state == .needsAttention ? row : nil
        case .done: return row.completionPending ? row : nil
        }
    }

    static func preview(kind: AgentAlertKind, row: SessionRow, route: AgentNotificationRoute? = nil) -> AgentNotificationPreview {
        let status: String?
        switch (kind, row.session.activity) {
        case (.needsYou, "Approval needed"): status = "Waiting for approval"
        case (.needsYou, "Input needed"): status = "Waiting for input"
        case (.needsYou, "Background agent needs input"): status = "Background agent needs input"
        case (.done, "Turn completed"): status = "Turn completed"
        default: status = nil
        }
        return AgentNotificationPreview(agentName: row.session.title, kind: kind, status: status, route: route)
    }

    private static func event(_ kind: AgentAlertKind, row: SessionRow, sourceKey: String, at now: Date) -> AgentAlertEvent {
        AgentAlertEvent(kind: kind, rowID: row.id, hostID: row.hostID, updatedAt: row.session.updatedAt,
                        observedAt: now, sourceKey: sourceKey)
    }

    private static func advancingSources(from previous: FleetBridgeSnapshot, to current: FleetBridgeSnapshot, at now: Date) -> [String: (key: String, baseline: Date)] {
        // Ambiguous sources for the same machine cannot prove a transition.
        let connected = current.state.feeds.filter { $0.value.connected }
        let hosts = Dictionary(grouping: connected.values.compactMap { $0.snapshot?.host.id }, by: { $0 })
        let previousHosts = Dictionary(grouping: previous.state.feeds.values.filter(\.connected).compactMap { $0.snapshot?.host.id }, by: { $0 })
        var sources: [String: (key: String, baseline: Date)] = [:]
        for (key, feed) in connected {
            guard let after = feed.snapshot, hosts[after.host.id]?.count == 1, previousHosts[after.host.id]?.count == 1,
                  let old = previous.state.feeds[key], old.connected, let before = old.snapshot,
                  before.host.id == after.host.id, after.generatedAt > before.generatedAt,
                  fresh(before.generatedAt, at: now), fresh(after.generatedAt, at: now) else { continue }
            sources[after.host.id] = (key, before.generatedAt)
        }
        return sources
    }

    private static func indexed(_ rows: [SessionRow]) -> [String: SessionRow] {
        Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func fresh(_ timestamp: Date, at now: Date) -> Bool {
        (-60...90).contains(now.timeIntervalSince(timestamp))
    }
}
