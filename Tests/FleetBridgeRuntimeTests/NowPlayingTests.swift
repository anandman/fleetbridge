import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor
final class NowPlayingTests: XCTestCase {
    private let token = String(repeating: "X", count: 43)
    private let revision = "2e6e9164-e77c-4dd5-80a6-488d021028bd"
    private let now = Date(timeIntervalSince1970: 1_796_588_000)

    func testDesktopOnlyListingAndControl() throws {
        let state = try fixture()
        let desktop = ServiceRouter(engine: AgentStateEngine(state: state), interface: .admin, token: token)
        let mobile = ServiceRouter(engine: AgentStateEngine(state: state), interface: .mobile, token: token)
        let request = try request("GET", "/v1/now-playing")
        let result = desktop.respond(to: request, at: now)
        XCTAssertEqual(result.status, 200)
        let list = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [[String: Any]])
        XCTAssertEqual(list.first?["hostID"] as? String, "music-source")
        XCTAssertEqual(mobile.respond(to: request, at: now).status, 404)
        XCTAssertEqual(mobile.respond(to: try self.request("POST", "/v1/now-playing"), at: now).status, 404)
    }

    func testLegacyPublicationAndStaleSourceCannotAuthorizePlayback() throws {
        let state = try fixture()
        let live = NativeSourcePresentation.music(hostID: "music-source", feeds: state.feeds, at: now)
        let stale = NativeSourcePresentation.music(hostID: "music-source", feeds: state.feeds, at: now.addingTimeInterval(100))
        XCTAssertTrue(live.allowsPlayback)
        XCTAssertFalse(stale.allowsPlayback)
        var legacy = state
        let key = try XCTUnwrap(legacy.feeds.keys.first)
        legacy.feeds[key]?.snapshot?.sharedSources?.music = SharedMusic(info: live.info, available: true, at: now)
        XCTAssertFalse(NativeSourcePresentation.music(hostID: "music-source", feeds: legacy.feeds, at: now).allowsPlayback)
    }

    func testCommandTargetsOnlyCurrentEnabledSource() throws {
        var state = try fixture()
        let machine = try XCTUnwrap(state.configuration.machines.first)
        let command = FleetMusicCommand(hostID: "music-source", controlID: revision, action: .next)
        XCTAssertEqual(try FleetMusicRouting.target(for: command, in: state, at: now), machine.id.uuidString)
        let ssh = RemoteCommand.nowPlayingArguments(destination: machine.destination, collectorPath: machine.collectorPath, command: command)
        XCTAssertEqual(ssh?.suffix(2).first, "media-host")
        XCTAssertTrue(ssh?.last?.hasSuffix("now-playing-control next " + revision) == true)
        XCTAssertNil(RemoteCommand.nowPlayingArguments(destination: machine.destination, collectorPath: machine.collectorPath,
                                                       command: FleetMusicCommand(hostID: command.hostID, controlID: "other", action: .next)))
        var changed = command
        changed.controlID = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try FleetMusicRouting.target(for: changed, in: state, at: now))
        state.configuration.machines[0].enabled = false
        XCTAssertThrowsError(try FleetMusicRouting.target(for: command, in: state, at: now))
        XCTAssertTrue(FleetMusicRouting.listing(in: state, at: now).isEmpty)
    }

    func testRouterOnlyDispatchesValidatedDesktopRequests() async throws {
        let engine = AgentStateEngine(state: try fixture())
        let local = ServiceRouter(engine: engine, interface: .admin, token: token)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let command = FleetMusicCommand(hostID: "music-source", controlID: revision, action: .previous)
        let data = try JSONEncoder().encode(command)
        let valid = try request("POST", "/v1/now-playing", body: data)
        let invalid = try request("POST", "/v1/now-playing")
        let wrongToken = try request("POST", "/v1/now-playing", token: "wrong-token", body: data)
        var commands: [FleetMusicCommand] = []
        let perform: (FleetMusicCommand) async throws -> Void = { commands.append($0) }
        let outcomes = await [
            local.respondToNowPlayingControl(valid, perform: perform).status,
            local.respondToNowPlayingControl(invalid, perform: perform).status,
            local.respondToNowPlayingControl(wrongToken, perform: perform).status,
            mobile.respondToNowPlayingControl(valid, perform: perform).status
        ]
        XCTAssertEqual(outcomes, [200, 400, 401, 404])
        XCTAssertEqual(commands, [command])
    }

    private func fixture() throws -> FleetBridgeState {
        let machine = RemoteHost(name: "Music computer", destination: "media-host")
        let metadata = Data("""
        {"version":1,"generatedAt":\(now.timeIntervalSinceReferenceDate),
          "music":{"available":true,"updatedAt":\(now.timeIntervalSinceReferenceDate),"status":"Playing",
          "title":"A fictional song","artist":"An artist","album":"An album","isPlaying":true,"position":6,"duration":180,
          "controlID":"\(revision)"}}
        """.utf8)
        let publication = try JSONDecoder().decode(SharedSourcesSnapshot.self, from: metadata)
        let source = Snapshot(schemaVersion: 1, host: HostInfo(id: "music-source", name: "media-host", platform: "linux"),
                              generatedAt: now, sessions: [], system: SystemReading(), sharedSources: publication)
        var state = FleetBridgeState()
        state.configuration.machines = [machine]
        state.feeds[machine.id.uuidString] = FeedStatus(name: machine.name, snapshot: source, refreshedAt: now)
        return state
    }

    private func request(_ method: String, _ path: String, token supplied: String? = nil, body: Data = Data("{}".utf8)) throws -> ServiceHTTPRequest {
        var header = "\(method) \(path) HTTP/1.1\r\nAuthorization: Bearer \(supplied ?? token)\r\n"
        if method == "POST" {
            header += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        }
        return try XCTUnwrap(ServiceHTTPRequest.parse(Data((header + "\r\n").utf8) + (method == "POST" ? body : Data())))
    }
}
