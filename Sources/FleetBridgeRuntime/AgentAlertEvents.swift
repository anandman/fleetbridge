import Foundation
import CryptoKit
import FleetBridgeCore

struct AgentAlertEvent: Codable, Equatable, Sendable {
    let kind: AgentAlertKind
    let rowID: String
    let hostID: String
    let updatedAt: Date
    let observedAt: Date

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
            guard row.connected, row.session.state == .needsAttention, let baseline = advanced[row.hostID],
                  fresh(row.session.updatedAt, at: now), row.session.updatedAt > baseline else { return nil }
            if let prior = previousRows[row.id] {
                guard prior.connected, prior.session.state != .needsAttention,
                      row.session.updatedAt > prior.session.updatedAt else { return nil }
            }
            return event(.needsYou, row: row, at: now)
        }
        let done = current.state.completions.pending.compactMap { receipt -> AgentAlertEvent? in
            guard let baseline = advanced[receipt.hostID], receipt.observedAt == now,
                  previousReceipts[receipt.id].map({ $0 < receipt.session.updatedAt }) ?? true,
                  let row = currentRows[receipt.id], row.connected,
                  row.session.backgroundCompletionCandidate.state == .finished,
                  fresh(receipt.session.updatedAt, at: now), receipt.session.updatedAt > baseline else { return nil }
            return event(.done, row: receipt.row, at: now)
        }
        return (attention + done).sorted { $0.identity < $1.identity }
    }

    static func visible(_ event: AgentAlertEvent, in view: AgentView, snapshot: FleetBridgeSnapshot, at now: Date) -> Bool {
        guard view.published, snapshot.state.feeds.values.contains(where: {
            $0.connected && $0.snapshot?.host.id == event.hostID && ($0.snapshot.map { fresh($0.generatedAt, at: now) } ?? false)
        }), let row = snapshot.rows(for: view, at: now).first(where: { $0.id == event.rowID && $0.connected }) else { return false }
        switch event.kind {
        case .needsYou:
            return row.session.state == .needsAttention && row.session.updatedAt == event.updatedAt
        case .done:
            return row.completionPending && row.session.updatedAt == event.updatedAt
        }
    }

    private static func event(_ kind: AgentAlertKind, row: SessionRow, at now: Date) -> AgentAlertEvent {
        AgentAlertEvent(kind: kind, rowID: row.id, hostID: row.hostID, updatedAt: row.session.updatedAt, observedAt: now)
    }

    private static func advancingSources(from previous: FleetBridgeSnapshot, to current: FleetBridgeSnapshot, at now: Date) -> [String: Date] {
        // Ambiguous sources for the same machine cannot prove a transition.
        let connected = current.state.feeds.filter { $0.value.connected }
        let hosts = Dictionary(grouping: connected.values.compactMap { $0.snapshot?.host.id }, by: { $0 })
        var sources: [String: Date] = [:]
        for (key, feed) in connected {
            guard let after = feed.snapshot, hosts[after.host.id]?.count == 1,
                  let old = previous.state.feeds[key], old.connected, let before = old.snapshot,
                  before.host.id == after.host.id, after.generatedAt > before.generatedAt,
                  fresh(before.generatedAt, at: now), fresh(after.generatedAt, at: now) else { continue }
            sources[after.host.id] = before.generatedAt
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
