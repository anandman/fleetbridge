import Foundation
import XCTest
@testable import FleetBridgeCore

private final class PhoneFixtureProtocol:URLProtocol {
    static var status=200
    static var bytes=Data()
    static var lastRequest:URLRequest?
    override class func canInit(with request:URLRequest)->Bool {true}
    override class func canonicalRequest(for request:URLRequest)->URLRequest {request}
    override func startLoading() {
        Self.lastRequest=request
        let response=HTTPURLResponse(url:request.url!,statusCode:Self.status,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"application/json"])!
        client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Self.bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class PhoneFeedClientTests:XCTestCase {
    let now=Date(timeIntervalSince1970:1800000000)
    func feed()->PublishedWidgetFeed {PublishedWidgetFeed(publisherID:UUID(),publisherName:"Display",publishedAt:now,widgets:[])}
    func client()->PhoneFeedClient {
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[PhoneFixtureProtocol.self]
        return PhoneFeedClient(configuration:config)
    }
    func pairing()throws->PhonePairing {try PhonePairing(endpoint:"https://display.example.ts.net:9443/wokintosh/v1/widgets",token:String(repeating:"A",count:43))}
    func testFetchingUsesHeaderAuthenticationWithoutPuttingCredentialInURL() async throws {
        let expected=feed();PhoneFixtureProtocol.status=200;PhoneFixtureProtocol.bytes=try expected.encoded()
        let received=try await client().fetch(pairing())
        XCTAssertEqual(received.publisherID,expected.publisherID)
        let request=try XCTUnwrap(PhoneFixtureProtocol.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField:"Authorization"),"Bearer "+String(repeating:"A",count:43))
        XCTAssertNil(request.url?.query)
    }
    func testAgentCommandUsesPrivatePostAndConflictIsNotPairingRevocation()async throws {
        let expected=feed();PhoneFixtureProtocol.status=200;PhoneFixtureProtocol.bytes=try expected.encoded()
        let command=AgentControlCommand(publisherID:expected.publisherID,widgetID:UUID(),rowID:"host:codex:fixture",action:.reviewDone,revision:String(repeating:"a",count:64))
        _=try await client().perform(command,pairing:pairing())
        XCTAssertEqual(PhoneFixtureProtocol.lastRequest?.httpMethod,"POST")
        XCTAssertEqual(PhoneFixtureProtocol.lastRequest?.url?.path,"/wokintosh/v1/agent-actions")
        for status in [403,409] {
            PhoneFixtureProtocol.status=status
            do {_=try await client().perform(command,pairing:pairing());XCTFail("Expected rejection")}
            catch {XCTAssertEqual(error as? AgentControlError,status==409 ? .conflict : .disabled)}
        }
    }
    func testAuthorizationFailureIsDistinctFromTemporaryServerFailure() async throws {
        for status in [401,403,503,302] {
            PhoneFixtureProtocol.status=status;PhoneFixtureProtocol.bytes=Data()
            do {_ = try await client().fetch(pairing());XCTFail("Expected HTTP rejection")} catch {
                XCTAssertEqual(error as? PhoneFetchError,status==401 || status==403 ? .unauthorized : .unavailable)
            }
        }
    }
    func testStreamingRejectsOversizedResponsesEvenWithoutContentLength() async throws {
        PhoneFixtureProtocol.status=200;PhoneFixtureProtocol.bytes=Data(repeating:32,count:PublishedWidgetFeed.maximumBytes+1)
        do {_ = try await client().fetch(pairing());XCTFail("Expected size rejection")} catch {
            XCTAssertEqual(error as? PhoneFetchError,.oversized)
        }
    }
    func testDeviceFeedReusesPairingWithIndependentPathAndErrorHandling() async throws {
        let expected = DeviceWidgetFeed(publisherID: UUID(), generatedAt: now,
                                        music: [DeviceWidgetMusic(hostID: "host", name: "Mac", observedAt: now, state: .ready,
                                                                  title: "Song", artwork: Data([1, 2, 3]))],
                                        systems: [DeviceWidgetSystem(hostID: "mac", name: "Mac", state: .ready, cpuPercent: 12)])
        PhoneFixtureProtocol.status = 200
        PhoneFixtureProtocol.bytes = try expected.encoded()
        let actual = try await client().fetchDeviceWidgets(pairing())
        XCTAssertEqual(actual, expected)
        let request = try XCTUnwrap(PhoneFixtureProtocol.lastRequest)
        XCTAssertEqual(request.url?.path, "/wokintosh/v1/device-widgets")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "A", count: 43))
        XCTAssertNil(request.url?.query)
        for (status, expectedError) in [(401, PhoneFetchError.unauthorized), (403, .unavailable), (404, .unavailable), (302, .unavailable)] {
            PhoneFixtureProtocol.status = status
            do {
                _ = try await client().fetchDeviceWidgets(pairing())
                XCTFail("Accepted HTTP \(status)")
            } catch {
                XCTAssertEqual(error as? PhoneFetchError, expectedError)
            }
        }
    }

    func testDeviceFeedDecodesVersionOneMusicRowsWithoutTiming() throws {
        let row: [String: Any] = ["hostID": "host", "name": "Mac", "observedAt": now.timeIntervalSinceReferenceDate,
                                  "state": "ready", "title": "Song", "artist": "", "album": "", "isPlaying": true]
        let envelope: [String: Any] = ["version": 1, "publisherID": UUID().uuidString, "generatedAt": now.timeIntervalSinceReferenceDate,
                                       "music": [row], "systems": []]
        let feed = try DeviceWidgetFeed.decode(JSONSerialization.data(withJSONObject: envelope))
        let track = try XCTUnwrap(feed.music.first)
        XCTAssertEqual(track.title, "Song")
        XCTAssertNil(track.position)
        XCTAssertNil(track.duration)
    }

    func testDeviceMusicOmitsUnavailableTimingWhilePreservingTrack() throws {
        let cases: [(Double?, Double?, RemoteSourceState)] = [
            (nil, 30, .ready), (3, nil, .ready), (0, 0, .ready), (-1, 30, .ready), (31, 30, .ready),
            (.nan, 30, .ready), (1, .infinity, .ready), (1, 604801, .ready), (1, 30, .stale), (1, 30, .offline)
        ]
        for (position, duration, state) in cases {
            let track = DeviceWidgetMusic(hostID: "host", name: "Mac", observedAt: now, state: state,
                                          title: "Song", position: position, duration: duration)
            XCTAssertEqual(track.title, "Song")
            XCTAssertNil(track.position)
            XCTAssertNil(track.duration)
        }
        let firstSample = DeviceWidgetMusic(hostID: "host", name: "Mac", observedAt: now, state: .ready,
                                            title: "Song", position: 0, duration: 604800)
        let existing = DeviceWidgetFeed(publisherID: UUID(), generatedAt: now, music: [firstSample])
        let decoded = try DeviceWidgetFeed.decode(existing.encoded())
        XCTAssertEqual(decoded.music.first?.position, 0)
        XCTAssertEqual(decoded.music.first?.duration, 604800)
    }

    func testMusicActionReturnsTheRequestedHostsObservation() async throws {
        let publisher = UUID()
        let command = MobileMusicCommand(publisherID: publisher, command: FleetMusicCommand(hostID: "host",
                                         controlID: "2e6e9164-e77c-4dd5-80a6-488d021028bd", action: .pause))
        let observedAt = Date()
        let valid = DeviceWidgetMusic(hostID: "host", name: "Music Mac", observedAt: observedAt, state: .ready,
                                      title: "Song", position: 27.25, duration: 120)
        PhoneFixtureProtocol.status = 200
        PhoneFixtureProtocol.bytes = try DeviceWidgetFeed(publisherID: publisher, generatedAt: observedAt, music: [valid]).encoded()
        let receipt = try await client().performMusic(command, pairing: pairing())
        XCTAssertEqual(receipt?.music, [valid])

        PhoneFixtureProtocol.bytes = try DeviceWidgetFeed(publisherID: UUID(), generatedAt: observedAt, music: [valid]).encoded()
        do {
            try await client().performMusic(command, pairing: pairing())
            XCTFail("Accepted a music observation from another publisher")
        } catch {
            XCTAssertEqual(error as? FleetMusicError, .unconfirmed)
        }
    }

    func testMusicActionUsesPrivatePostAndOnly401RevokesPairing() async throws {
        let command = MobileMusicCommand(publisherID: UUID(), command: FleetMusicCommand(hostID: "host",
                                         controlID: "2e6e9164-e77c-4dd5-80a6-488d021028bd", action: .pause))
        PhoneFixtureProtocol.status = 200
        PhoneFixtureProtocol.bytes = Data("{\"status\":\"ok\"}".utf8)
        let legacy = try await client().performMusic(command, pairing: pairing())
        XCTAssertNil(legacy)
        let request = try XCTUnwrap(PhoneFixtureProtocol.lastRequest)
        XCTAssertEqual(request.url?.path, "/wokintosh/v1/music-actions")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "A", count: 43))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        for (status, expectedError) in [(400, FleetMusicError.invalid), (403, .disabled), (404, .disabled), (409, .changed), (429, .busy), (503, .unconfirmed)] {
            PhoneFixtureProtocol.status = status
            do {
                try await client().performMusic(command, pairing: pairing())
                XCTFail("Accepted HTTP \(status)")
            } catch {
                XCTAssertEqual(error as? FleetMusicError, expectedError)
            }
        }
        PhoneFixtureProtocol.status = 401
        do {
            try await client().performMusic(command, pairing: pairing())
            XCTFail("Accepted HTTP 401")
        } catch {
            XCTAssertEqual(error as? PhoneFetchError, .unauthorized)
        }
    }

    func testDeviceFeedRejectsOversizedResponsesAndUnsupportedVersion() async throws {
        PhoneFixtureProtocol.status = 200
        PhoneFixtureProtocol.bytes = Data(repeating: 32, count: DeviceWidgetFeed.maximumBytes + 1)
        do {
            _ = try await client().fetchDeviceWidgets(pairing())
            XCTFail("Accepted oversized response")
        } catch {
            XCTAssertEqual(error as? PhoneFetchError, .oversized)
        }
        let unsupported = DeviceWidgetFeed(version: 2, publisherID: UUID(), generatedAt: now)
        XCTAssertThrowsError(try DeviceWidgetFeed.decode(JSONEncoder().encode(unsupported))) { error in
            XCTAssertEqual(error as? WidgetFeedError, .unsupported)
        }
    }

    func testPublishingRejectsDuplicateOrOutOfBoundsHostIDs() throws {
        var publishing = ServicePublishingOptions()
        XCTAssertTrue(publishing.isValid)
        XCTAssertNil(publishing.deviceWidgets)
        for ids in [["repeat", "repeat"], ["bad\nvalue"], [String(repeating: "a", count: 181)], (0..<17).map(String.init)] {
            publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ids)
            XCTAssertFalse(publishing.isValid)
        }
        publishing.deviceWidgets = DeviceWidgetPublishing(musicHostIDs: ["host"], systemHostIDs: ["host"])
        XCTAssertTrue(publishing.isValid)
    }

    func testNetworkFailureRetainsOriginalCacheTimeButAuthFailureClearsContent() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let cache=PhoneSnapshotCache(directory:directory),expected=feed()
        try cache.store(expected,fetchedAt:now)
        try cache.markUnavailable()
        XCTAssertEqual(cache.load()?.publisherID,expected.publisherID)
        XCTAssertEqual(cache.status().state,.offline)
        XCTAssertEqual(cache.status().lastFetchedAt,now)
        try cache.requirePairing()
        XCTAssertNil(cache.load())
        XCTAssertEqual(cache.status().state,.authorizationRequired)
        XCTAssertNil(cache.status().lastFetchedAt)
    }
    func testCorruptOrOversizedCacheNeverBecomesAUsableFeed() throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:directory)}
        let cache=PhoneSnapshotCache(directory:directory)
        try cache.store(feed(),fetchedAt:now)
        let file=directory.appendingPathComponent("feed.json")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:file.path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        try Data(repeating:65,count:PublishedWidgetFeed.maximumBytes+1).write(to:file)
        XCTAssertNil(cache.load())
        try cache.clear()
        XCTAssertEqual(cache.status().state,.unpaired)
    }
}
