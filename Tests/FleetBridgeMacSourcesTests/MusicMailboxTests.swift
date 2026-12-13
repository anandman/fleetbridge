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

    @MainActor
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
        XCTAssertNotEqual(try publishedMusic(in: files, name: "music-local.json")["controlID"] as? String, controlID)
    }

    @MainActor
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

    @MainActor
    func testPausePublishesThePlayerPositionBeforeAcknowledging() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true))
        let source = RecordingMusic(playingReadbacksAfterPause: 2)
        let publisher = MusicPublisher(files: files, source: source)
        await publisher.refresh(startup: .atLogin)
        let capability = try XCTUnwrap(publishedMusic(in: files)["controlID"] as? String)
        try request(in: files, target: capability, expiry: Date().addingTimeInterval(4).timeIntervalSince1970, includeObservation: true)
        await publisher.drainRequests(startup: .atLogin)
        let reply = try readResponse(in: files)
        XCTAssertEqual(reply["status"] as? String, "ok")
        let observed = try XCTUnwrap(reply["music"] as? [String: Any])
        XCTAssertEqual(observed["isPlaying"] as? Bool, false)
        XCTAssertEqual(observed["position"] as? Double, 27.5)
        let published = try publishedMusic(in: files)
        XCTAssertEqual(published["isPlaying"] as? Bool, false)
        XCTAssertEqual(published["position"] as? Double, 27.5)
        let actions = await source.actions
        XCTAssertEqual(actions, [.pause])
    }

    @MainActor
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

    @MainActor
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

    @MainActor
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
        XCTAssertNotNil(try publishedMusic(in: files, name: "music-local.json")["controlID"])
        try files.save(.init(enabled: false, allowControls: false))
        XCTAssertNil(try files.read("music.json", limit: 256 * 1024))
        XCTAssertNil(try files.read("music-local.json", limit: 256 * 1024))
        await engine.refresh(startup: .manual)
        XCTAssertNil(try files.read("music.json", limit: 256 * 1024))
        XCTAssertNil(try files.read("music-local.json", limit: 256 * 1024))
    }

    func testMusicSharingDefaultsOnForLegacySettingsAndRejectsWrongFlagType() throws {
        let files = try makeFiles()
        try files.write(Data(#"{"enabled":true,"allowControls":false}"#.utf8),
                        named: "music-settings.json", limit: 1024)
        XCTAssertTrue(try XCTUnwrap(files.settings()).shareMusic)
        try files.write(Data(#"{"enabled":true,"allowControls":false,"shareMusic":null}"#.utf8),
                        named: "music-settings.json", limit: 1024)
        XCTAssertThrowsError(try files.settings())
    }

    func testFirstConnectionImportsMusicSharingOnlyWhenLegacyConsentExists() throws {
        let legacy = try makeFiles()
        XCTAssertFalse(MusicSettings.connecting(previous: nil, legacyFiles: legacy).shareMusic)
        try legacy.write(Data(#"{"shareMusic":true,"shareCalendar":false,"calendarIDs":[]}"#.utf8),
                         named: "sharing-settings.json", limit: 1024)
        XCTAssertTrue(MusicSettings.connecting(previous: nil, legacyFiles: legacy).shareMusic)
        let previous = MusicSettings(enabled: true, allowControls: false, shareMusic: false)
        XCTAssertEqual(MusicSettings.connecting(previous: previous, legacyFiles: legacy), previous)
    }

    @MainActor
    func testOnlyLocalPlaybackWorksWhenMusicSharingIsOff() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: true, shareMusic: true))
        let source = RecordingMusic()
        let engine = MusicPublisher(files: files, source: source)
        await engine.refresh(startup: .manual)
        XCTAssertNotNil(try publishedMusic(in: files)["controlID"])
        try files.save(.init(enabled: true, allowControls: true, shareMusic: false))
        XCTAssertNil(try files.read("music.json", limit: 256 * 1024))
        await engine.refresh(startup: .manual)
        XCTAssertNil(try files.read("music.json", limit: 256 * 1024))
        let controlID = try XCTUnwrap(publishedMusic(in: files, name: "music-local.json")["controlID"] as? String)
        try request(in: files, target: controlID, expiry: Date().addingTimeInterval(4).timeIntervalSince1970)
        await engine.drainRequests()
        XCTAssertEqual(try readResponse(in: files)["status"] as? String, "denied")

        let localID = "3f17a30c-be31-4521-9996-3884c3acf672"
        try request(in: files, id: localID, target: controlID,
                    expiry: Date().addingTimeInterval(4).timeIntervalSince1970, local: true)
        await engine.drainRequests()
        XCTAssertEqual(try readJSON(localID + ".response", in: files)["status"] as? String, "ok")
        let actions = await source.actions
        XCTAssertEqual(actions, [.pause])
    }

    @MainActor
    func testCatalogArtworkRequiresConsentAndDoesNotDelayNowPlaying() async throws {
        let files = try makeFiles()
        try files.save(.init(enabled: true, allowControls: false, lookupArtwork: true))
        let requested = expectation(description: "catalog artwork requested")
        let engine = MusicPublisher(files: files, source: RecordingMusic(), artworkLookup: { _ in
            requested.fulfill()
            return Data([1, 2, 3])
        })

        await engine.refresh(startup: .manual)
        XCTAssertNil(try publishedMusic(in: files)["artworkBase64"])
        await fulfillment(of: [requested], timeout: 1)
        for _ in 0..<20 {
            await engine.refresh(startup: .manual)
            if try publishedMusic(in: files)["artworkBase64"] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(try publishedMusic(in: files)["artworkBase64"] as? String, "AQID")

        try files.save(.init(enabled: true, allowControls: false, lookupArtwork: false))
        await engine.refresh(startup: .manual)
        XCTAssertNil(try publishedMusic(in: files)["artworkBase64"])
    }

    private func makeFiles() throws -> SourceFiles {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return SourceFiles(directory: directory)
    }

    private func request(in files: SourceFiles, id: String? = nil, target: String? = nil,
                         expiry: Double? = nil, local: Bool? = nil, includeObservation: Bool? = nil) throws {
        let id = id ?? self.id
        var object: [String: Any] = [
            "version": 1, "id": id, "target": target ?? self.target,
            "action": "pause", "expiresAt": expiry ?? now.timeIntervalSince1970 + 4
        ]
        if let local { object["local"] = local }
        if let includeObservation { object["includeObservation"] = includeObservation }
        try files.write(JSONSerialization.data(withJSONObject: object), named: id + ".request", limit: 2048)
    }

    private func readJSON(_ file: String, in files: SourceFiles) throws -> [String: Any] {
        let data = try Data(contentsOf: files.directory.appendingPathComponent(file))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func publishedMusic(in files: SourceFiles, name: String = "music.json") throws -> [String: Any] {
        try XCTUnwrap(readJSON(name, in: files)["music"] as? [String: Any])
    }

    private func readResponse(in files: SourceFiles) throws -> [String: Any] {
        try readJSON(id + ".response", in: files)
    }
}

private actor RecordingMusic: MusicReading {
    var actions: [MusicAction] = []
    private var beforeAction: (@Sendable () -> Void)?
    private var playingReadbacksAfterPause: Int

    init(playingReadbacksAfterPause: Int = 0) {
        self.playingReadbacksAfterPause = playingReadbacksAfterPause
    }

    func beforeAction(_ block: @escaping @Sendable () -> Void) { beforeAction = block }

    func read() -> MusicReadingResult {
        let playing = actions.last != .pause || playingReadbacksAfterPause > 0
        if actions.last == .pause, playingReadbacksAfterPause > 0 { playingReadbacksAfterPause -= 1 }
        let info = NowPlayingInfo(title: "Playing now", artist: "Test artist", album: "Test album",
                                  isPlaying: playing, position: playing ? 22 : 27.5, duration: 80,
                                  status: playing ? "Playing" : "Paused")
        return .ready(info, identity: .init(persistentID: "test", info: info), artwork: nil)
    }

    func perform(_ action: MusicAction, for identity: MusicTrackIdentity, authorized: @Sendable () -> MusicResponseStatus?) -> MusicResponseStatus {
        beforeAction?()
        if let rejection = authorized() { return rejection }
        actions.append(action)
        return .ok
    }
}
