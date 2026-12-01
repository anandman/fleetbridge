import XCTest
@testable import FleetBridgeCore

final class CommandoreRouteTests: XCTestCase {
    func testSessionRouteTargetsFreshCommandoreApplication() throws {
        let publisher = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let widget = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let link = URL(string: "commandore://session?publisher=11111111-1111-4111-8111-111111111111&widget=22222222-2222-4222-8222-222222222222&row=host%3Acodex%3Asession")!
        let route = try XCTUnwrap(PhoneRoute(url: link))
        XCTAssertEqual(route.publisherID, publisher)
        XCTAssertEqual(route.widgetID, widget)
        XCTAssertEqual(route.rowID, "host:codex:session")
        XCTAssertEqual(PhoneRoute(url: route.url), route)
        XCTAssertNil(PhoneRoute(url: URL(string: link.absoluteString.replacingOccurrences(of: "commandore://", with: "wokintosh://"))!))
    }
    func testWidgetRouteTargetsSameFreshApplication() throws {
        let link = URL(string: "commandore://agents?publisher=11111111-1111-4111-8111-111111111111&widget=22222222-2222-4222-8222-222222222222")!
        let route = try XCTUnwrap(PhoneWidgetRoute(url: link))
        XCTAssertEqual(route.section, .agents)
        XCTAssertEqual(PhoneWidgetRoute(url: route.url), route)
        XCTAssertNil(PhoneWidgetRoute(url: URL(string: link.absoluteString.replacingOccurrences(of: "commandore://", with: "wokintosh://"))!))
    }
}
