import Foundation
import XCTest
import FleetBridgeCore

final class AgentNotificationPreviewTests: XCTestCase {
    private let pairing = String(repeating: "A", count: 43)
    private let otherPairing = String(repeating: "B", count: 43)

    func testPreviewDecryptsOnlyWithTheMatchingPairing() throws {
        let preview = AgentNotificationPreview(agentName: "Fixture Private Agent", kind: .needsYou, status: "Waiting for approval")
        let first = try preview.seal(pairingToken: pairing)
        let second = try preview.seal(pairingToken: pairing)
        XCTAssertNotEqual(first, second)
        let bytes = try XCTUnwrap(Data(base64Encoded: first))
        XCTAssertNil(bytes.range(of: Data(preview.agentName.utf8)))
        XCTAssertNil(bytes.range(of: Data("Waiting for approval".utf8)))
        XCTAssertEqual(try AgentNotificationPreview.open(first, pairingToken: pairing), preview)
        XCTAssertEqual(preview.notificationTitle, "Fixture Private Agent needs you")
        XCTAssertThrowsError(try AgentNotificationPreview.open(first, pairingToken: otherPairing))
        XCTAssertThrowsError(try preview.seal(pairingToken: "weak"))
    }

    func testEncryptedRouteResolvesOnlyItsPublisherListAndRow() throws {
        let now = Date()
        let session = AgentSession(id: "private-fixture-session", provider: "codex", title: "Fixture", project: "fixture", state: .finished, updatedAt: now)
        let row = SessionRow(hostID: "mac", hostName: "Mac", session: session, completionPending: true,
                             completionObservedAt: now.addingTimeInterval(-3600))
        let agents = PublishedAgents.make(rows: [row], sourceObservations: ["mac": now], interval: .minutes15, showFinished: false, at: now)
        let list = PublishedWidget(id: UUID(), name: "Fleet", agents: agents)
        let other = PublishedWidget(id: UUID(), name: "Other", agents: agents)
        var feed = PublishedWidgetFeed(publisherID: UUID(), publisherName: "Mac", publishedAt: now, widgets: [list, other])
        let route = AgentNotificationRoute(publisherID: feed.publisherID, widgetID: list.id, rowID: row.id)
        let preview = AgentNotificationPreview(agentName: "Fixture", kind: .done, route: route)
        let envelope = try preview.seal(pairingToken: pairing)
        let decoded = try AgentNotificationPreview.open(envelope, pairingToken: pairing)
        XCTAssertEqual(decoded.route?.resolve(in: feed), PhoneRoute(publisherID: feed.publisherID, widgetID: list.id, rowID: row.id))
        feed.widgets = [other]
        XCTAssertNil(decoded.route?.resolve(in: feed))
        feed.widgets = [list]
        let replacement = PublishedWidgetFeed(publisherID: UUID(), publisherName: "Mac", publishedAt: now, widgets: [list])
        XCTAssertNil(decoded.route?.resolve(in: replacement))
        let old = try AgentNotificationPreview(agentName: "Fixture", kind: .done).seal(pairingToken: pairing)
        XCTAssertNil(try AgentNotificationPreview.open(old, pairingToken: pairing).route)
    }

    func testUnauthenticatedAndOversizedInputsAreRejected() throws {
        let preview = AgentNotificationPreview(agentName: "Fixture Private Agent", kind: .done)
        let sealed = try preview.seal(pairingToken: pairing)
        var bytes = try XCTUnwrap(Data(base64Encoded: sealed))
        bytes[bytes.index(before: bytes.endIndex)] ^= 1
        XCTAssertThrowsError(try AgentNotificationPreview.open(bytes.base64EncodedString(), pairingToken: pairing))
        XCTAssertThrowsError(try AgentNotificationPreview.open("AAAA", pairingToken: pairing))
        XCTAssertThrowsError(try AgentNotificationPreview.open(String(repeating: "A", count: 4096), pairingToken: pairing))
        XCTAssertThrowsError(try AgentNotificationPreview(agentName: "", kind: .done).seal(pairingToken: pairing))
        XCTAssertEqual(try AgentNotificationPreview.open(sealed, pairingToken: pairing).notificationTitle, "Fixture Private Agent finished")
    }

    func testNamesFitOnOneLineAndLargeUnicodeNamesStayWithinTheEnvelope() throws {
        let preview = AgentNotificationPreview(agentName: "  Agent\n\tName  ", kind: .done, status: "Turn completed")
        XCTAssertEqual(preview.agentName, "Agent Name")
        let longPreview = AgentNotificationPreview(agentName: String(repeating: "👩🏿‍💻", count: 300), kind: .done)
        let sealed = try longPreview.seal(pairingToken: pairing)
        XCTAssertLessThan(sealed.utf8.count, 3000)
        XCTAssertLessThan(longPreview.agentName.utf8.count, 500)
        XCTAssertEqual(try AgentNotificationPreview.open(sealed, pairingToken: pairing), longPreview)
    }
}
