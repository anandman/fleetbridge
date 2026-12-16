import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor
final class DeviceWidgetTests: XCTestCase {
    private let token = String(repeating: "A", count: 43)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let controlID = "2e6e9164-e77c-4dd5-80a6-488d021028bd"

    func testDeviceFeedUsesPrivateMobileInterfaceAndEmptyDefault() throws {
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let engine = AgentStateEngine(state: state)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let admin = ServiceRouter(engine: engine, interface: .admin, token: token)
        let get = request("GET", "/v1/device-widgets")
        XCTAssertEqual(admin.respond(to: get, at: now).status, 404)
        XCTAssertEqual(mobile.respond(to: request("GET", "/v1/device-widgets", auth: "bad"), at: now).status, 401)
        let result = mobile.respond(to: get, at: now)
        XCTAssertEqual(result.status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["publisherID"] as? String, state.configuration.publishing.publisherID.uuidString)
        XCTAssertEqual((json["music"] as? [Any])?.count, 0)
        XCTAssertEqual((json["systems"] as? [Any])?.count, 0)
        let head = mobile.respond(to: request("HEAD", "/wokintosh/v1/device-widgets"), at: now)
        XCTAssertEqual(head.status, 200)
        XCTAssertTrue(String(decoding: head.encoded(head: true), as: UTF8.self).hasSuffix("\r\n\r\n"))
        let agents = mobile.respond(to: request("GET", "/wokintosh/v1/widgets"), at: now)
        XCTAssertEqual(agents.status, 200)
        XCTAssertEqual(try PublishedWidgetFeed.decode(agents.body).version, 1)
        XCTAssertEqual(mobile.respond(to: request("GET", "/v1/music-actions"), at: now).status, 404)
    }

    func testDisabledPublisherRejectsDeviceFeed() {
        let mobile = ServiceRouter(engine: AgentStateEngine(), interface: .mobile, token: token)
        XCTAssertEqual(mobile.respond(to: request("GET", "/v1/device-widgets"), at: now).status, 503)
    }

    func testFeedProjectsOnlySelectedSystemHostsAndSharedMusic() throws {
        var state = fixture()
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(
            musicHostIDs: ["local-host", "remote-host"], systemHostIDs: ["local-host"], allowMusicControls: true
        )
        let engine = AgentStateEngine(state: state)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let result = mobile.respond(to: request("GET", "/wokintosh/v1/device-widgets"), at: now)
        XCTAssertEqual(result.status, 200)
        let feed = try DeviceWidgetFeed.decode(result.body)
        XCTAssertEqual(feed.music.map(\.hostID), ["remote-host"])
        XCTAssertEqual(feed.music.first?.title, "Shared song")
        XCTAssertEqual(feed.music.first?.name, "Remote Mac")
        XCTAssertEqual(feed.music.first?.controlID, controlID)
        XCTAssertEqual(feed.music.first?.artwork, Data([0x01, 0x02]))
        XCTAssertEqual(feed.systems.map(\.hostID), ["local-host"])
        XCTAssertEqual(feed.systems.first?.cpuPercent, 34)
        XCTAssertEqual(feed.systems.first?.memoryUsedBytes, 2048)
        XCTAssertEqual(feed.systems.first?.drives.map(\.name), ["Startup disk", "Drive"])
        let json = String(decoding: result.body, as: UTF8.self)
        for privateValue in ["Local song", "Private session", "Private calendar", "Internal mount", "10.10.10.10", "/Users/private", token] {
            XCTAssertFalse(json.contains(privateValue), "Exposed: \(privateValue)")
        }
    }

    func testVersionOneDeviceFeedIncludesPlaybackTimingFromSourceObservation() throws {
        var state = fixture()
        let remote = try XCTUnwrap(state.configuration.machines.first)
        state.feeds[remote.id.uuidString]?.snapshot?.sharedSources?.music?.position = 15.5
        state.feeds[remote.id.uuidString]?.snapshot?.sharedSources?.music?.duration = 180.25
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["remote-host"])
        let mobile = ServiceRouter(engine: AgentStateEngine(state: state), interface: .mobile, token: token)
        let result = mobile.respond(to: request("GET", "/v1/device-widgets"), at: now.addingTimeInterval(8))
        XCTAssertEqual(result.status, 200)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
        XCTAssertEqual(envelope["version"] as? Int, 1)
        let music = try XCTUnwrap((envelope["music"] as? [[String: Any]])?.first)
        XCTAssertEqual(music["position"] as? Double, 15.5)
        XCTAssertEqual(music["duration"] as? Double, 180.25)
        XCTAssertEqual(music["observedAt"] as? Double, now.timeIntervalSinceReferenceDate)
        XCTAssertEqual(music["isPlaying"] as? Bool, false)
    }

    func testSystemFeedSuppressesOnlyMacRecoveryWithMatchingStartupReading() throws {
        var state = fixture()
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(systemHostIDs: ["local-host"])
        let startup = DriveReading(id: "/", name: "System", mountPoint: "/", freeBytes: 161027182592, totalBytes: 494332366848)
        var recovery = DriveReading(id: "/Volumes/Recovery", name: "Recovery", mountPoint: "/Volumes/Recovery",
                                    freeBytes: 161027182592, totalBytes: 494332366848)
        let external = DriveReading(id: "/Volumes/Wokintosh HD", name: "Wokintosh HD", mountPoint: "/Volumes/Wokintosh HD",
                                    freeBytes: 1439173386240, totalBytes: 2048198492160)
        let sameName = DriveReading(id: "/Volumes/External Recovery", name: "Recovery", mountPoint: "/Volumes/External Recovery",
                                    freeBytes: 161027182592, totalBytes: 494332366848)
        state.feeds["local"]?.snapshot?.system.drives = [recovery, external, startup, sameName]
        func names() throws -> [String] {
            let feed = try DeviceWidgetRouting.feed(in: state, at: now)
            return try XCTUnwrap(feed.systems.first).drives.map(\.name)
        }
        XCTAssertEqual(try names(), ["Startup disk", "Wokintosh HD", "Recovery"])

        state.feeds["local"]?.snapshot?.host.platform = "linux"
        XCTAssertEqual(try names(), ["Startup disk", "Recovery", "Wokintosh HD", "Recovery"])
        state.feeds["local"]?.snapshot?.host.platform = "macos"
        recovery.freeBytes = 10
        state.feeds["local"]?.snapshot?.system.drives = [startup, recovery, external]
        XCTAssertEqual(try names(), ["Startup disk", "Recovery", "Wokintosh HD"])
        state.feeds["local"]?.snapshot?.system.drives = [recovery, external]
        XCTAssertEqual(try names(), ["Recovery", "Wokintosh HD"])
    }

    func testReadOnlyHubAndReadOnlySourceWithholdPlaybackCapability() throws {
        var state = fixture()
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["remote-host"])
        let hubReadOnly = try DeviceWidgetRouting.feed(in: state, at: now)
        XCTAssertEqual(hubReadOnly.music.first?.title, "Shared song")
        XCTAssertNil(hubReadOnly.music.first?.controlID)
        let remote = try XCTUnwrap(state.configuration.machines.first)
        state.configuration.publishing.deviceWidgets?.allowMusicControls = true
        state.feeds[remote.id.uuidString]?.snapshot?.sharedSources?.music?.controlID = nil
        state.feeds["local"]?.snapshot?.sharedSources?.musicSharing = .readOnly
        state.configuration.publishing.deviceWidgets?.musicHostIDs = ["local-host", "remote-host"]
        let sourcesReadOnly = try DeviceWidgetRouting.feed(in: state, at: now)
        XCTAssertEqual(sourcesReadOnly.music.map(\.title), ["Local song", "Shared song"])
        XCTAssertTrue(sourcesReadOnly.music.allSatisfy { $0.controlID == nil })
    }

    func testStaleAndOfflineSourcesKeepObservationAndWithholdPlayback() throws {
        var state = fixture()
        let remote = try XCTUnwrap(state.configuration.machines.first)
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(
            musicHostIDs: ["remote-host"], systemHostIDs: ["remote-host"], allowMusicControls: true
        )
        let later = now.addingTimeInterval(91)
        let stale = try DeviceWidgetRouting.feed(in: state, at: later)
        XCTAssertEqual(stale.music.first?.state, .stale)
        XCTAssertEqual(stale.systems.first?.state, .stale)
        XCTAssertEqual(stale.systems.first?.observedAt, now)
        XCTAssertNil(stale.music.first?.controlID)
        XCTAssertEqual(stale.systems.first?.drives.first, DeviceWidgetDrive(name: "Startup disk", freeBytes: 20, totalBytes: 50))
        state.feeds[remote.id.uuidString]?.error = "Private failure message"
        let offline = try DeviceWidgetRouting.feed(in: state, at: now)
        XCTAssertEqual(offline.music.first?.state, .offline)
        XCTAssertEqual(offline.systems.first?.state, .offline)
        XCTAssertNil(offline.music.first?.artwork)
        XCTAssertNil(offline.music.first?.controlID)
    }

    func testMaximumPublicationStaysUnderMobileResponseBudget() throws {
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        var options = DeviceWidgetPublishing()
        let artwork = Data(repeating: 255, count: 128 * 1024)
        for index in 0..<16 {
            let source = Snapshot(schemaVersion: 1, host: HostInfo(id: "host-\(index)", name: "Host \(index)", platform: "macos"),
                                  generatedAt: now, sessions: [], system: SystemReading(drives: (0..<30).map {
                                      DriveReading(id: "volume-\($0)", name: String(repeating: "\"", count: 512), mountPoint: "/Volumes/\($0)")
                                  }), sharedSources: SharedSourcesSnapshot(generatedAt: now, music: SharedMusic(
                                    info: NowPlayingInfo(title: String(repeating: "\"", count: 512), updatedAt: now),
                                    available: true, at: now, artwork: artwork
                                  )))
            let machine = RemoteHost(name: String(repeating: "\"", count: 720), destination: "machine-\(index)")
            state.configuration.machines.append(machine)
            state.feeds[machine.id.uuidString] = FeedStatus(name: machine.name, snapshot: source)
            options.musicHostIDs.append(source.host.id)
            options.systemHostIDs.append(source.host.id)
        }
        state.configuration.publishing.deviceWidgets = options
        let bytes = try DeviceWidgetRouting.feed(in: state, at: now).encoded()
        XCTAssertLessThan(bytes.count, 1024 * 1024)
        let feed = try DeviceWidgetFeed.decode(bytes)
        XCTAssertEqual(feed.music.count, 16)
        XCTAssertEqual(feed.music.compactMap(\.artwork).count, 3)
        XCTAssertEqual(feed.systems.count, 16)
        XCTAssertTrue(feed.systems.allSatisfy { $0.drives.count == 12 })
    }

    func testMusicActionDispatchesOnlyCurrentAuthorizedTarget() async throws {
        var state = fixture()
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["local-host", "remote-host"],
                                                                                allowMusicControls: true)
        let engine = AgentStateEngine(state: state)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let admin = ServiceRouter(engine: engine, interface: .admin, token: token)
        let publisherID = state.configuration.publishing.publisherID
        let command = FleetMusicCommand(hostID: "remote-host", controlID: controlID, action: .next)
        let expected = MobileMusicCommand(publisherID: publisherID, command: command)
        let body = try JSONEncoder().encode(expected)
        let route = "/wokintosh/v1/music-actions"
        var dispatched: [MobileMusicCommand] = []
        var targets: [String] = []
        let perform: (MobileMusicCommand, String) async throws -> Bool = { command, target in
            dispatched.append(command)
            targets.append(target)
            return false
        }
        let valid = await mobile.respondToMobileMusicControl(request("POST", route, body: body), at: now, perform: perform)
        XCTAssertEqual(valid.status, 200)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: valid.body), ["status": "ok"])
        let wrongBearer = await mobile.respondToMobileMusicControl(request("POST", route, auth: "bad", body: body), at: now, perform: perform)
        XCTAssertEqual(wrongBearer.status, 401)
        let wrongInterface = await admin.respondToMobileMusicControl(request("POST", route, body: body), at: now, perform: perform)
        XCTAssertEqual(wrongInterface.status, 404)
        let inspect = await mobile.respondToMobileMusicControl(request("POST", "/v1/state", body: body), at: now, perform: perform)
        XCTAssertEqual(inspect.status, 404)

        let local = MobileMusicCommand(publisherID: publisherID, command: FleetMusicCommand(hostID: "local-host", controlID: controlID, action: .next))
        let wrongPublisher = MobileMusicCommand(publisherID: UUID(), command: command)
        let old = MobileMusicCommand(publisherID: publisherID, command: FleetMusicCommand(hostID: "remote-host", controlID: UUID().uuidString.lowercased(), action: .pause))
        for (denied, status) in [(local, 403), (wrongPublisher, 409), (old, 409)] {
            let rejected = await mobile.respondToMobileMusicControl(request("POST", "/v1/music-actions", body: try JSONEncoder().encode(denied)),
                                                                    at: now, perform: perform)
            XCTAssertEqual(rejected.status, status)
        }
        var config = engine.state.configuration
        config.publishing.deviceWidgets = DeviceWidgetPublishing()
        try engine.updateConfiguration(config, expectedRevision: config.revision)
        let unselected = await mobile.respondToMobileMusicControl(request("POST", route, body: body), at: now, perform: perform)
        XCTAssertEqual(unselected.status, 403)
        XCTAssertEqual(dispatched, [expected])
        XCTAssertEqual(targets, [try XCTUnwrap(state.configuration.machines.first).id.uuidString])
    }

    func testOldConfigurationWritePreservesChoicesAndExplicitEmptyOptionsClearThem() throws {
        var state = fixture()
        let options = DeviceWidgetPublishing(musicHostIDs: ["remote-host"], systemHostIDs: ["local-host"], allowMusicControls: true)
        state.configuration.publishing.deviceWidgets = options
        let engine = AgentStateEngine(state: state)
        var olderConfig = state.configuration
        olderConfig.publishing.deviceWidgets = nil
        olderConfig.publishing.allowAgentControls = true
        let decoded = try JSONDecoder().decode(FleetBridgeConfiguration.self, from: JSONEncoder().encode(olderConfig))
        try engine.updateConfiguration(decoded, expectedRevision: decoded.revision)
        XCTAssertTrue(engine.state.configuration.publishing.allowAgentControls)
        XCTAssertEqual(engine.state.configuration.publishing.deviceWidgets, options)
        var newConfig = engine.state.configuration
        newConfig.publishing.deviceWidgets = DeviceWidgetPublishing()
        try engine.updateConfiguration(newConfig, expectedRevision: newConfig.revision)
        XCTAssertEqual(engine.state.configuration.publishing.deviceWidgets, DeviceWidgetPublishing())
    }

    func testPlaybackReadbackPublishesBeforeTheFleetPollAndSurvivesAnOlderPoll() async throws {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 0.75)
        var state = fixture(at: now.addingTimeInterval(-0.5))
        state.feeds["local"]?.snapshot?.sharedSources?.musicSharing = .controls
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["local-host"],
                                                                                allowMusicControls: true)
        let engine = AgentStateEngine(state: state)
        let music = SharedMusic(info: NowPlayingInfo(title: "Local song", position: 17.25, duration: 120, updatedAt: now),
                                available: true, at: now, controlID: controlID)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.ISO8601Format(.init(includingFractionalSeconds: true)))
        }
        let payload = String(decoding: try encoder.encode(music), as: UTF8.self)
        let reply = String(decoding: try JSONEncoder().encode(["status": "ok", "music": payload]), as: UTF8.self)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let collector = directory.appendingPathComponent("collector.py")
        try ("import sys\nsys.stdout.write(" + String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
             + ")\n").write(to: collector, atomically: true, encoding: .utf8)

        let polling = ServicePolling(engine: engine, collector: collector)
        let command = MobileMusicCommand(publisherID: state.configuration.publishing.publisherID,
                                         command: FleetMusicCommand(hostID: "local-host", controlID: controlID, action: .pause))
        let optedIn = MobileMusicCommand(publisherID: command.publisherID, command: command.command, includeObservation: true)
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let result = await mobile.respondToMobileMusicControl(
            request("POST", "/v1/music-actions", body: try JSONEncoder().encode(optedIn)), at: now
        ) { try await polling.controlMobileNowPlaying($0, target: $1) {} }
        XCTAssertEqual(result.status, 200)
        let published = try DeviceWidgetFeed.decode(result.body)
        XCTAssertEqual(published.music.first?.position, 17.25)
        XCTAssertEqual(published.music.map(\.hostID), ["local-host"])

        try engine.ingest(state.feeds, at: now)
        let afterPoll = try DeviceWidgetRouting.feed(in: engine.state, at: now)
        XCTAssertEqual(afterPoll.music.first?.position, 17.25)
    }

    func testDispatchRechecksHostSelectionBeforeStartingCollector() async throws {
        let current = Date()
        var state = fixture(at: current)
        state.configuration.publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["remote-host"], allowMusicControls: true)
        let engine = AgentStateEngine(state: state)
        let command = MobileMusicCommand(publisherID: state.configuration.publishing.publisherID,
                                         command: FleetMusicCommand(hostID: "remote-host", controlID: controlID, action: .pause))
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let polling = ServicePolling(engine: engine, collector: URL(fileURLWithPath: "/nonexistent"))
        let result = await mobile.respondToMobileMusicControl(
            request("POST", "/v1/music-actions", body: try JSONEncoder().encode(command)), at: current
        ) { command, target in
            var config = engine.state.configuration
            config.publishing.deviceWidgets?.musicHostIDs = []
            try engine.updateConfiguration(config, expectedRevision: config.revision)
            return try await polling.controlMobileNowPlaying(command, target: target) { }
        }
        XCTAssertEqual(result.status, 403)
    }

    func testWidgetRefreshFingerprintsIgnoreRoutinePollsAndIncludeThreeKinds() throws {
        var state = fixture()
        state.configuration.publishing.deviceWidgets = .init(musicHostIDs: ["remote-host"], systemHostIDs: ["local-host"])
        let engine = AgentStateEngine(state: state)
        var configuration = engine.state.configuration
        let index = try XCTUnwrap(configuration.views.indices.first)
        configuration.views[index].published = true
        try engine.updateConfiguration(configuration, expectedRevision: configuration.revision)
        var feeds = engine.state.feeds
        let remote = try XCTUnwrap(state.configuration.machines.first).id.uuidString
        let kinds = Set(WidgetRefreshKind.allCases)
        func current() -> [WidgetRefreshKind: Data] { WidgetRefreshContent.fingerprints(in: engine.snapshot, kinds: kinds, at: now) }
        let original = current()
        XCTAssertEqual(Set(original.keys), kinds)
        feeds["local"]?.snapshot?.system.cpuPercent = 39
        feeds["local"]?.snapshot?.sessions[0].updatedAt = now.addingTimeInterval(1)
        feeds[remote]?.snapshot?.sharedSources?.music?.updatedAt = now.addingTimeInterval(1)
        try engine.ingest(feeds, at: now)
        XCTAssertEqual(current(), original)

        feeds["local"]?.snapshot?.sessions[0].state = .needsAttention
        try engine.ingest(feeds, at: now)
        let needsYou = current()
        XCTAssertNotEqual(needsYou[.agents], original[.agents])
        XCTAssertEqual(needsYou[.system], original[.system])
        XCTAssertEqual(needsYou[.nowPlaying], original[.nowPlaying])

        feeds[remote]?.snapshot?.sharedSources?.music?.title = "Next song"
        feeds["local"]?.snapshot?.system.cpuPercent = 95
        try engine.ingest(feeds, at: now)
        XCTAssertNotEqual(current()[.nowPlaying], needsYou[.nowPlaying])
        XCTAssertNotEqual(current()[.system], needsYou[.system])
    }

    func testWidgetRefreshRegistrationRequiresPrivatePairingAndMatchesPublisher() throws {
        let engine = AgentStateEngine(state: fixture())
        let mobile = ServiceRouter(engine: engine, interface: .mobile, token: token)
        let admin = ServiceRouter(engine: engine, interface: .admin, token: token)
        var registered: [WidgetRefreshRegistration] = []
        mobile.onWidgetRefreshRegistration = { registration, _ in
            registered.append(registration)
            return WidgetRefreshReceipt(registered: true, deliveryConfigured: true)
        }
        let registration = WidgetRefreshRegistration(
            publisherID: engine.state.configuration.publishing.publisherID, deviceID: UUID(), revision: 1,
            options: WidgetRefreshOptions(deviceToken: String(repeating: "a1", count: 32), environment: .sandbox,
                                          kinds: Set(WidgetRefreshKind.allCases)))
        let body = try JSONEncoder().encode(registration)
        let path = "/wokintosh/v1/widget-refresh"
        XCTAssertEqual(mobile.respond(to: request("POST", path, auth: "wrong", body: body), at: now).status, 401)
        XCTAssertEqual(admin.respond(to: request("POST", path, body: body), at: now).status, 404)
        let wrong = WidgetRefreshRegistration(publisherID: UUID(), deviceID: registration.deviceID, revision: 1,
                                              options: registration.options)
        XCTAssertEqual(mobile.respond(to: request("POST", path, body: try JSONEncoder().encode(wrong)), at: now).status, 403)
        let response = mobile.respond(to: request("POST", path, body: body), at: now)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(try JSONDecoder().decode(WidgetRefreshReceipt.self, from: response.body).registered, true)
        XCTAssertEqual(registered, [registration])
    }

    private func fixture(at timestamp: Date? = nil) -> FleetBridgeState {
        let date = timestamp ?? now
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let remote = RemoteHost(name: "10.10.10.10", destination: "10.10.10.10")
        state.configuration.machines = [remote]
        let session = AgentSession(id: "session", provider: "codex", title: "Private session", project: "Private", state: .working, updatedAt: date)
        let localMusic = SharedMusic(info: NowPlayingInfo(title: "Local song", updatedAt: date), available: true, at: date, controlID: controlID)
        let calendar = SharedCalendar(info: CalendarInfo(status: "Private calendar"), available: false, calendarIDs: [], at: date)
        let local = Snapshot(schemaVersion: 1, host: HostInfo(id: "local-host", name: "Local Mac", platform: "macos"), generatedAt: date,
                             sessions: [session], system: SystemReading(cpuPercent: 34, memoryUsedBytes: 2048, memoryTotalBytes: 4096, drives: [
                                 DriveReading(id: "Internal mount", name: "/Users/private/Secret", mountPoint: "/Users/private/Secret", freeBytes: 5, totalBytes: 25),
                                 DriveReading(id: "/", name: "Macintosh HD", mountPoint: "/", freeBytes: 10, totalBytes: 50)
                             ]), sharedSources: SharedSourcesSnapshot(generatedAt: date, music: localMusic, calendar: calendar, musicSharing: .off))
        let remoteMusic = SharedMusic(info: NowPlayingInfo(title: "Shared song", artist: "Shared artist", updatedAt: date),
                                      available: true, at: date, artwork: Data([0x01, 0x02]), controlID: controlID)
        let other = Snapshot(schemaVersion: 1, host: HostInfo(id: "remote-host", name: "Remote Mac", platform: "macos"), generatedAt: date,
                             sessions: [], system: SystemReading(diskFreeBytes: 20, diskTotalBytes: 50),
                             sharedSources: SharedSourcesSnapshot(generatedAt: date, music: remoteMusic))
        state.feeds["local"] = FeedStatus(name: "This Mac", snapshot: local, refreshedAt: date)
        state.feeds[remote.id.uuidString] = FeedStatus(name: remote.name, snapshot: other, refreshedAt: date)
        return state
    }

    private func request(_ method: String, _ path: String, auth: String? = nil, body: Data = Data()) -> ServiceHTTPRequest {
        ServiceHTTPRequest(method: method, path: path, headers: ["authorization": "Bearer \(auth ?? token)"], body: body)
    }
}
