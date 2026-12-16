import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport
@testable import FleetBridgeRuntime
import XCTest

@MainActor final class GiteaIssueTests: XCTestCase {
    private let config = Data("""
        {"origin":"https://gitea.example.com/git","token":"test-only","decisionAssignee":"owner",
         "boards":[{"owner":"team","projectID":1,"name":"Operations"},
                   {"owner":"team","repository":"app","projectID":2,"name":"Application"}]}
        """.utf8)

    func testEnrollmentUsesOriginalIssueLinksAndFiltersDecisionOwner() async throws {
        let source = BoardFixture()
        let reader = GiteaBoardReader(load: { try await source.read($0) })
        let issues = try await reader.fetch(JSONDecoder().decode(GiteaBoardConfiguration.self, from: config))
        XCTAssertEqual(issues.map(\.id), [30, 10])
        XCTAssertEqual(issues.map(\.status), [.ready, .needsAnand])
        XCTAssertEqual(issues.map(\.project), ["Application", "Operations"])
        XCTAssertEqual(issues.last?.url.absoluteString, "https://gitea.example.com/git/team/infra/issues/10")
        let native = try XCTUnwrap(GiteaIssue.nativeURL(for: XCTUnwrap(issues.last?.url)))
        let components = try XCTUnwrap(URLComponents(url: native, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "gitboba")
        XCTAssertEqual(components.host, "open")
        XCTAssertEqual(components.queryItems?.first?.value, issues.last?.url.absoluteString)
        let feed = GiteaIssueFeed(publisherID: UUID(), state: .current, issues: issues)
        XCTAssertEqual(try GiteaIssueFeed.decode(JSONEncoder().encode(feed)).matching([.needsAnand]).map(\.id), [10])
        XCTAssertEqual(feed.matching([.needsAnand, .ready]).count, 2)
    }

    func testScopedFeedRequestsKeepCanonicalIssueLinks() async throws {
        let scoped = String(decoding: config, as: UTF8.self)
            .replacingOccurrences(of: ".com/git", with: ".com")
            .replacingOccurrences(of: #""token":"test-only""#,
                                  with: #""token":"test-only","feedPathPrefix":"/feeds/commandore""#)
        let fixture = BoardFixture(installationPath: "", feedPrefix: "/feeds/commandore")
        let reader = GiteaBoardReader(load: { try await fixture.read($0) })
        let configuration = try JSONDecoder().decode(GiteaBoardConfiguration.self, from: Data(scoped.utf8))
        let issues = try await reader.fetch(configuration)
        XCTAssertEqual(issues.map(\.id), [30, 10])
        XCTAssertEqual(issues.last?.url.absoluteString, "https://gitea.example.com/team/infra/issues/10")
        let unsafe = scoped.replacingOccurrences(of: "/feeds/commandore", with: "/feeds/../api")
        XCTAssertFalse(try JSONDecoder().decode(GiteaBoardConfiguration.self, from: Data(unsafe.utf8)).valid)
    }

    func testPickupAndOfflineReturnDoNotRepeatDecisionAlerts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try ServicePrivateFiles.write(config, to: folder.appendingPathComponent("gitea-issues.json"), maximumBytes: 16384)
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let engine = AgentStateEngine(state: state)
        let source = BoardFixture()
        let reader = GiteaBoardReader(load: { try await source.read($0) })
        var alerts: [GiteaDecisionRoute] = []
        let poller = GiteaIssuePolling(engine: engine, directory: folder, reader: reader) { alerts.append($0) }
        func snapshot() throws -> GiteaIssueFeed { try GiteaIssueFeed.decode(poller.encodedFeed()) }

        await poller.poll()
        XCTAssertTrue(alerts.isEmpty, "First enrollment establishes a baseline")
        XCTAssertEqual(try snapshot().matching([.needsAnand]).map(\.id), [10])
        await source.setDecision(11)
        await poller.poll()
        await poller.poll()
        XCTAssertEqual(alerts.map(\.url.lastPathComponent), ["11"])
        await source.setUnavailable(true)
        await poller.poll()
        XCTAssertEqual(try snapshot().state, .offline)
        XCTAssertEqual(try snapshot().matching([.needsAnand]).map(\.id), [11])
        await source.setDecision(nil)
        await source.setUnavailable(false)
        await poller.poll()
        XCTAssertEqual(try snapshot().state, .current)
        XCTAssertTrue(try snapshot().matching([.needsAnand]).isEmpty)
        XCTAssertEqual(alerts.count, 1)
        await source.setDecision(11)
        let restarted = GiteaIssuePolling(engine: engine, directory: folder, reader: reader) { alerts.append($0) }
        await restarted.poll()
        await restarted.poll()
        XCTAssertEqual(alerts.map(\.url.lastPathComponent), ["11", "11"], "A new entry after pickup gets one alert")
    }

    func testFeedRequiresMobilePairingAndRejectsAdminRoute() throws {
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let engine = AgentStateEngine(state: state)
        let phoneToken = String(repeating: "A", count: 43)
        let adminToken = String(repeating: "B", count: 43)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: phoneToken)
        let local = ServiceRouter(engine: engine, interface: .admin, token: adminToken)
        let publisher = engine.state.configuration.publishing.publisherID
        mobile.giteaFeed = { try JSONEncoder().encode(GiteaIssueFeed(publisherID: publisher, state: .disabled)) }
        func request(_ token: String? = nil) throws -> ServiceHTTPRequest {
            let headers = token.map { "Authorization: Bearer \($0)\r\n" } ?? ""
            return try XCTUnwrap(ServiceHTTPRequest.parse(
                Data("GET /wokintosh/v1/gitea-issues HTTP/1.1\r\n\(headers)\r\n".utf8), maximumBodyBytes: 16384))
        }
        XCTAssertEqual(mobile.respond(to: try request()).status, 401)
        XCTAssertEqual(mobile.respond(to: try request(adminToken)).status, 401)
        XCTAssertEqual(local.respond(to: try request(adminToken)).status, 404)
        let response = mobile.respond(to: try request(phoneToken))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try GiteaIssueFeed.decode(response.body).publisherID, publisher)
    }
}

private actor BoardFixture {
    private let installationPath: String
    private let feedPrefix: String

    init(installationPath: String = "/git", feedPrefix: String = "") {
        self.installationPath = installationPath
        self.feedPrefix = feedPrefix
    }

    private var decision: Int? = 10
    private var offline = false

    func setDecision(_ number: Int?) { decision = number }
    func setUnavailable(_ offline: Bool) { self.offline = offline }

    func read(_ request: URLRequest) throws -> Data {
        guard !offline else { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token test-only")
        let path = try XCTUnwrap(request.url?.path)
        let api = installationPath + feedPrefix + "/api/v1"
        XCTAssertTrue(path.hasPrefix(api + "/"))
        XCTAssertEqual(request.url?.query, "limit=50&page=1")
        if path.hasSuffix("/columns") {
            let column = path.contains("/orgs/") ? (1, "Needs Anand") : (2, "Ready")
            return Data(#"[{"id":\#(column.0),"title":"\#(column.1)"}]"#.utf8)
        }
        if path.contains("/orgs/") {
            XCTAssertEqual(path, api + "/orgs/team/projects/1/columns/1/issues")
            let records = (decision.map { [row($0, user: "owner")] } ?? []) + [
                row(20, user: "agent"), row(21, user: "owner", state: "closed"),
                row(22, user: "owner", host: "untrusted.example.com")
            ]
            return Data(("[" + records.joined(separator: ",") + "]").utf8)
        }
        XCTAssertEqual(path, api + "/repos/team/app/projects/2/columns/2/issues")
        let rows = [row(30, user: "agent"), row(10, user: "owner")]
        return Data(("[" + rows.joined(separator: ",") + "]").utf8)
    }

    private func row(_ number: Int, user: String, state: String = "open", host: String = "gitea.example.com") -> String {
        #"""
        {"id":\#(number),"number":\#(number),"state":"\#(state)","title":"Test issue \#(number)",
         "updated_at":"2026-12-14T23:43:25Z","html_url":"https://\#(host)\#(installationPath)/team/infra/issues/\#(number)",
         "assignees":[{"login":"\#(user)"}],"body":"This private body must not appear in Commandore"}
        """#
    }
}
