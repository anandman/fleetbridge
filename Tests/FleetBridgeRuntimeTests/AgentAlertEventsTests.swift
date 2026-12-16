import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor final class AgentAlertEventsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 2_000_000)

    private func feeds(_ state: AgentState, at second: Double, updatedAt: Double? = nil, disconnected: Bool = false) -> [String: FeedStatus] {
        let time = start.addingTimeInterval(second)
        let session = AgentSession(id: "session", provider: "codex", title: "Fixture", project: "project",
                                   state: state, updatedAt: start.addingTimeInterval(updatedAt ?? second))
        let host = HostInfo(id: "host", name: "Example Mac", platform: "macos")
        let snapshot = Snapshot(schemaVersion: 1, host: host, generatedAt: time, sessions: [session], system: SystemReading())
        return ["local": FeedStatus(name: "This Mac", snapshot: snapshot, error: disconnected ? "Offline" : nil, refreshedAt: time)]
    }

    func testOnlyNewProviderTransitionAlerts() throws {
        let engine = AgentStateEngine()
        try engine.ingest(feeds(.working, at: 0), at: start)
        let first = engine.snapshot
        let second = start.addingTimeInterval(8)
        try engine.ingest(feeds(.needsAttention, at: 8), at: second)
        let waiting = engine.snapshot
        let events = AgentAlertEvents.transitions(from: first, to: waiting, at: second)
        XCTAssertEqual(events.map(\.kind), [.needsYou])
        XCTAssertTrue(AgentAlertEvents.transitions(from: nil, to: waiting, at: second).isEmpty)
        try engine.ingest(feeds(.needsAttention, at: 16), at: start.addingTimeInterval(16))
        XCTAssertTrue(AgentAlertEvents.transitions(from: waiting, to: engine.snapshot, at: start.addingTimeInterval(16)).isEmpty)
        XCTAssertTrue(AgentAlertEvents.transitions(from: first, to: waiting, at: start.addingTimeInterval(150)).isEmpty)
    }

    func testCodexApprovalAlertsOnlyWhileConfirmedWaitIsCurrent() throws {
        let engine = AgentStateEngine()
        try engine.ingest(feeds(.working, at: 0), at: start)
        let initial = engine.snapshot
        let reviewing = start.addingTimeInterval(8)
        try engine.ingest(feeds(.working, at: 8), at: reviewing)
        let review = engine.snapshot
        XCTAssertTrue(AgentAlertEvents.transitions(from: initial, to: review, at: reviewing).isEmpty)

        let waiting = start.addingTimeInterval(16)
        var approval = try XCTUnwrap(feeds(.needsAttention, at: 16)["local"])
        approval.snapshot?.sessions[0].activity = "Approval needed"
        try engine.ingest(["local": approval], at: waiting)
        let pending = engine.snapshot
        let event = try XCTUnwrap(AgentAlertEvents.transitions(from: review, to: pending, at: waiting).first)
        let view = try XCTUnwrap(engine.state.configuration.views.first)
        let row = try XCTUnwrap(AgentAlertEvents.visibleRow(event, in: view, snapshot: pending, at: waiting))
        XCTAssertEqual(event.kind, .needsYou)
        XCTAssertEqual(AgentAlertEvents.preview(kind: event.kind, row: row).status, "Waiting for approval")

        let stillWaiting = start.addingTimeInterval(24)
        approval.snapshot?.generatedAt = stillWaiting
        try engine.ingest(["local": approval], at: stillWaiting)
        XCTAssertTrue(AgentAlertEvents.transitions(from: pending, to: engine.snapshot, at: stillWaiting).isEmpty)

        let done = start.addingTimeInterval(32)
        let beforeCompletion = engine.snapshot
        try engine.ingest(feeds(.finished, at: 32), at: done)
        XCTAssertNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: engine.snapshot, at: done))
        XCTAssertEqual(AgentAlertEvents.transitions(from: beforeCompletion, to: engine.snapshot, at: done).map(\.kind), [.done])
    }

    func testDisconnectedAndBackdatedUpdatesDoNotAlert() throws {
        let engine = AgentStateEngine()
        try engine.ingest(feeds(.working, at: 0), at: start)
        let first = engine.snapshot
        let second = start.addingTimeInterval(8)
        try engine.ingest(feeds(.needsAttention, at: 8, updatedAt: -10), at: second)
        XCTAssertTrue(AgentAlertEvents.transitions(from: first, to: engine.snapshot, at: second).isEmpty)
        try engine.ingest(feeds(.working, at: 16, disconnected: true), at: start.addingTimeInterval(16))
        let disconnected = engine.snapshot
        try engine.ingest(feeds(.needsAttention, at: 24), at: start.addingTimeInterval(24))
        XCTAssertTrue(AgentAlertEvents.transitions(from: disconnected, to: engine.snapshot, at: start.addingTimeInterval(24)).isEmpty)
    }

    func testObservationWatermarkRejectsBackfilledAttentionAndDone() throws {
        for status in [AgentState.needsAttention, .finished] {
            let engine = AgentStateEngine()
            try engine.ingest(feeds(.working, at: 0, updatedAt: -40), at: start)
            let first = engine.snapshot
            let second = start.addingTimeInterval(8)
            try engine.ingest(feeds(status, at: 8, updatedAt: -18), at: second)
            XCTAssertTrue(AgentAlertEvents.transitions(from: first, to: engine.snapshot, at: second).isEmpty)
        }
    }

    func testDeliveryRejectsTheSameHostFromAnAmbiguousOrReplacementSource() throws {
        let engine = AgentStateEngine()
        try engine.ingest(feeds(.working, at: 0), at: start)
        let previous = engine.snapshot
        let now = start.addingTimeInterval(8)
        let original = try XCTUnwrap(feeds(.needsAttention, at: 8)["local"])
        try engine.ingest(["local": original], at: now)
        let event = try XCTUnwrap(AgentAlertEvents.transitions(from: previous, to: engine.snapshot, at: now).first)
        let view = try XCTUnwrap(engine.state.configuration.views.first)
        XCTAssertNotNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: engine.snapshot, at: now))

        var replacement = original
        replacement.snapshot?.sessions[0].title = "Replacement details"
        try engine.ingest(["local": original, "mirror": replacement], at: now)
        XCTAssertNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: engine.snapshot, at: now))
        try engine.ingest(["mirror": replacement], at: now)
        XCTAssertNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: engine.snapshot, at: now))
    }

    func testPreviewUsesTheAgentNameAndOnlyRecognizedActivity() {
        var session = AgentSession(id: "session", provider: "codex", title: "Fixture Agent", project: "project",
                                   state: .needsAttention, updatedAt: start, activity: "Approval needed")
        var row = SessionRow(hostID: "host", hostName: "Fixture Mac", session: session)
        let attention = AgentAlertEvents.preview(kind: .needsYou, row: row)
        XCTAssertEqual(attention.notificationTitle, "Fixture Agent needs you")
        XCTAssertEqual(attention.status, "Waiting for approval")
        row.session.activity = "A raw command in a private path"
        XCTAssertNil(AgentAlertEvents.preview(kind: .needsYou, row: row).status)
        session.state = .finished
        session.activity = "Turn completed"
        row.session = session
        let done = AgentAlertEvents.preview(kind: .done, row: row)
        XCTAssertEqual(done.notificationTitle, "Fixture Agent finished")
        XCTAssertEqual(done.status, "Turn completed")
    }

    func testDoneUsesNewAuthoritativeReceiptAndPublishedView() throws {
        let engine = AgentStateEngine()
        try engine.ingest(feeds(.working, at: 0), at: start)
        let working = engine.snapshot
        let now = start.addingTimeInterval(8)
        try engine.ingest(feeds(.finished, at: 8), at: now)
        let done = engine.snapshot
        let events = AgentAlertEvents.transitions(from: working, to: done, at: now)
        XCTAssertEqual(events.map(\.kind), [.done])
        let event = try XCTUnwrap(events.first)
        let view = try XCTUnwrap(engine.state.configuration.views.first)
        XCTAssertNotNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: done, at: now))
        var unrelated = view
        unrelated.provider = "claude"
        XCTAssertNil(AgentAlertEvents.visibleRow(event, in: unrelated, snapshot: done, at: now))
        XCTAssertTrue(AgentAlertEvents.transitions(from: done, to: done, at: now).isEmpty)

        let row = try XCTUnwrap(engine.agents(for: view, local: true, at: now).rows.first)
        var command = AgentControlCommand(publisherID:engine.state.configuration.publishing.publisherID, widgetID:view.id,
                                          rowID:row.id, action:.reviewDone, revision:try XCTUnwrap(row.controls).revision)
        command.issuedAt = now
        try engine.apply(command, origin: .local(view), at: now)
        XCTAssertNil(AgentAlertEvents.visibleRow(event, in: view, snapshot: engine.snapshot, at: now))
    }
}
