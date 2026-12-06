import Foundation
import FleetBridgeCore
import XCTest
@testable import FleetBridgeMacSources

final class MusicMailboxTests: XCTestCase {
    private let id = "61ca5806-9f83-417d-9eaa-58ac6257f10c"
    private let target = "ea74e31a-2615-4b2c-b6e5-66c644011a17"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testSettingsFileDistinguishesMissingFromExplicitDisable() throws {
        let files = try makeFiles()
        XCTAssertNil(try files.settings())
        try files.save(.init(enabled: false, allowControls: true))
        XCTAssertEqual(try files.settings(), .init(enabled: false, allowControls: false))
        let attributes = try FileManager.default.attributesOfItem(atPath: files.directory.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
    }

    func testClaimsAndAcknowledgesARequestOnlyOnce() throws {
        let files = try makeFiles()
        var mailbox = MusicMailbox(files: files)
        try request(in: files)
        let first = try XCTUnwrap(mailbox.claim(now: now).first)
        XCTAssertEqual(first.request?.action, .pause)
        XCTAssertTrue(mailbox.claim(now: now).isEmpty)
        try mailbox.complete(first, with: .ok)
        let response = try readResponse(in: files)
        XCTAssertEqual(response["id"] as? String, id)
        XCTAssertEqual(response["status"] as? String, "ok")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.appendingPathComponent(id + ".processing").path))
        try request(in: files)
        XCTAssertTrue(mailbox.claim(now: now).isEmpty)
    }

    func testRejectsExpiredRequestsAndRequestsTooFarInTheFuture() throws {
        let files = try makeFiles()
        for expiry in [now.timeIntervalSince1970, now.timeIntervalSince1970 + 1000] {
            var mailbox = MusicMailbox(files: files)
            try request(in: files, expiry: expiry)
            XCTAssertNil(try XCTUnwrap(mailbox.claim(now: now).first).request)
            try FileManager.default.removeItem(at: files.directory.appendingPathComponent(id + ".processing"))
        }
    }

    func testRevocationWhileCheckingMusicPreventsPlayback() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let source = RecordingMusic()
        let engine = MusicPublisher(files: files, source: source)
        await engine.refresh(startup: .manual)
        let controlID = try XCTUnwrap(publishedMusic(in: files)["controlID"] as? String)
        try request(in: files, target: controlID, expiry: Date().addingTimeInterval(4).timeIntervalSince1970)
        await source.beforeAction { try? files.save(.init(enabled: true, allowControls: false)) }
        await engine.drainRequests()
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "denied")
        let actions = await source.actions
        XCTAssertTrue(actions.isEmpty)
        await engine.refresh(startup: .manual)
        XCTAssertNil(try publishedMusic(in: files)["controlID"])
    }

    func testExecutesFreshRequestForThePublishedCapability() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let source = RecordingMusic()
        let engine = MusicPublisher(files: files, source: source)
        await engine.refresh(startup: .atLogin)
        let capability = try XCTUnwrap(publishedMusic(in: files)["controlID"] as? String)
        try request(in: files, target: capability, expiry: Date().addingTimeInterval(4).timeIntervalSince1970)
        await engine.drainRequests()
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "ok")
        let actions = await source.actions
        XCTAssertEqual(actions, [.pause])
    }

    func testRevokingThenReenablingControlsInvalidatesAnInFlightRequest() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let source = RecordingMusic()
        let engine = MusicPublisher(files: files, source: source)
        await engine.refresh(startup: .manual)
        let capability = try XCTUnwrap(publishedMusic(in: files)["controlID"] as? String)
        try request(in: files, target: capability, expiry: Date().addingTimeInterval(4).timeIntervalSince1970)
        await source.beforeAction {
            try? files.save(.init(enabled: true, allowControls: false))
            try? files.save(.init(enabled: true, allowControls: true))
        }
        await engine.drainRequests()
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "denied")
        let actions = await source.actions
        XCTAssertTrue(actions.isEmpty)
        await engine.refresh(startup: .manual)
        XCTAssertNotEqual(try publishedMusic(in: files)["controlID"] as? String, capability)
    }

    func testRefusesSymlinkedRequestWithoutChangingItsTarget() throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let settings = files.directory.appendingPathComponent("music-settings.json")
        let link = files.directory.appendingPathComponent(id + ".request")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: settings)
        var mailbox = MusicMailbox(files: files)
        let claim = try XCTUnwrap(mailbox.claim(now: now).first)
        XCTAssertNil(claim.request)
        try mailbox.complete(claim, with: .denied)
        XCTAssertEqual(try files.settings(), .init(enabled: true, allowControls: true))
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "denied")
    }

    func testDeniedAndOutdatedTargetNeverReachPlayback() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let source = RecordingMusic()
        let engine = MusicPublisher(files: files, source: source)
        await engine.refresh(startup: .atLogin)
        try request(in: files, expiry: Date().addingTimeInterval(4).timeIntervalSince1970)
        await engine.drainRequests()
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "unavailable")
        let actions = await source.actions
        XCTAssertTrue(actions.isEmpty)
    }

    func testPublishesTrackAndLoginStateWithoutControlConsent() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: false))
        let engine = MusicPublisher(files: files, source: RecordingMusic())
        await engine.refresh(startup: .approvalRequired)
        let publication = try readJSON("music.json", in: files)
        XCTAssertEqual(publication["version"] as? Int, 1)
        XCTAssertEqual(publication["musicStartup"] as? String, "approvalRequired")
        XCTAssertNotNil(ISO8601DateFormatter().date(from: try XCTUnwrap(publication["generatedAt"] as? String)))
        let music = try XCTUnwrap(publication["music"] as? [String: Any])
        XCTAssertEqual(music["title"] as? String, "Playing now")
        XCTAssertNil(music["controlID"])
        try files.save(.init(enabled: false, allowControls: false))
        await engine.refresh(startup: .manual)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.appendingPathComponent("music.json").path))
    }

    private func makeFiles() throws -> MusicFiles {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return MusicFiles(directory: directory)
    }

    private func request(in files: MusicFiles, target: String? = nil, expiry: Double? = nil) throws {
        let object: [String: Any] = [
            "version": 1, "id": id, "target": target ?? self.target,
            "action": "pause", "expiresAt": expiry ?? now.timeIntervalSince1970 + 4
        ]
        try files.write(JSONSerialization.data(withJSONObject: object), named: id + ".request", limit: 2048)
    }

    private func readJSON(_ file: String, in files: MusicFiles) throws -> [String: Any] {
        let data = try Data(contentsOf: files.directory.appendingPathComponent(file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func publishedMusic(in files: MusicFiles) throws -> [String: Any] {
        try XCTUnwrap(readJSON("music.json", in: files)["music"] as? [String: Any])
    }

    private func readResponse(in files: MusicFiles) throws -> [String: Any] {
        try readJSON(id + ".response", in: files)
    }
}

private actor RecordingMusic: MusicReading {
    var actions: [MusicAction] = []
    private var beforeAction: (@Sendable () -> Void)?

    func beforeAction(_ block: @escaping @Sendable () -> Void) { beforeAction = block }

    func read() -> MusicReadingResult {
        let info = NowPlayingInfo(title: "Playing now", isPlaying: true, duration: 80, status: "Playing")
        return .ready(info, identity: .init(persistentID: "test", info: info), artwork: nil)
    }

    func perform(_ action: MusicAction, for identity: MusicTrackIdentity, authorized: @Sendable () -> MusicResponseStatus?) -> MusicResponseStatus {
        beforeAction?()
        if let rejection = authorized() { return rejection }
        actions.append(action)
        return .ok
    }
}
