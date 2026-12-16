import CryptoKit
import Foundation
import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor final class AgentPushSenderTests: XCTestCase {
    private let teamID = "TEAMID1234"
    private let keyID = "KEYID12345"
    private let topic = "com.example.wokintosh"
    private let deviceToken = String(repeating: "9a", count: 32)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let eventID = UUID(uuidString: "98765432-1ABC-4DEF-89AB-0123456789AB")!

    func testInstallationRequiresValidCredentialsAndPrivatePermissions() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertFalse(AgentPushSender(directory: directory).configured)
        let key = P256.Signing.PrivateKey()
        try install(key, in: directory)
        XCTAssertTrue(AgentPushSender(directory: directory).configured)

        let config = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: config.path)[.posixPermissions] as? NSNumber)
        let directoryMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(fileMode.intValue, 0o600)
        XCTAssertEqual(directoryMode.intValue, 0o700)
        XCTAssertThrowsError(try AgentPushSender.install(directory: directory, teamID: teamID, keyID: keyID, topic: topic, keyPEM: Data("invalid".utf8)))
        XCTAssertTrue(AgentPushSender(directory: directory).configured)
        XCTAssertThrowsError(try AgentPushSender.install(directory: directory, teamID: teamID, keyID: keyID, topic: topic + "\r\n", keyPEM: Data(key.pemRepresentation.utf8)))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path)
        XCTAssertFalse(AgentPushSender(directory: directory).configured)
        XCTAssertThrowsError(try install(key, in: directory))

        let original = directory.appendingPathComponent("original-private-file")
        try FileManager.default.moveItem(at: config, to: original)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: original.path)
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: original)
        XCTAssertFalse(AgentPushSender(directory: directory).configured)
        XCTAssertThrowsError(try install(key, in: directory))
    }

    func testAlertRequestUsesPrivatePayloadAndSignedCachedProviderToken() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        let key = P256.Signing.PrivateKey()
        try install(key, in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 200)

        let first = await sender.deliver(.needsYou, id: eventID, token: deviceToken, environment: .sandbox, at: now)
        let next = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .production, at: now.addingTimeInterval(30 * 60))
        let refreshed = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .production, at: now.addingTimeInterval(45 * 60))
        XCTAssertEqual(first, .accepted)
        XCTAssertEqual(next, .accepted)
        XCTAssertEqual(refreshed, .accepted)
        let requests = PushURLProtocol.stub.requests
        XCTAssertEqual(requests.count, 3)
        let firstRequest = try XCTUnwrap(requests.first)
        XCTAssertEqual(firstRequest.url?.absoluteString, "https://api.sandbox.push.apple.com/3/device/\(deviceToken)")
        XCTAssertEqual(requests.last?.url?.absoluteString, "https://api.push.apple.com/3/device/\(deviceToken)")
        XCTAssertEqual(firstRequest.httpMethod, "POST")
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "apns-topic"), topic)
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "apns-push-type"), "alert")
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "apns-priority"), "10")
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "apns-collapse-id"), "98765432-1abc-4def-89ab-0123456789ab")
        XCTAssertEqual(firstRequest.value(forHTTPHeaderField: "apns-expiration"), "0")
        XCTAssertLessThanOrEqual(firstRequest.timeoutInterval, 10)
        let firstAlert = try alert(in: firstRequest)
        let lastAlert = try alert(in: XCTUnwrap(requests.last))
        XCTAssertNotEqual(firstAlert["title"], lastAlert["title"])

        let authorization = try XCTUnwrap(firstRequest.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests.dropFirst().first?.value(forHTTPHeaderField: "Authorization"), authorization)
        XCTAssertNotEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), authorization)
        XCTAssertTrue(authorization.hasPrefix("bearer "))
        let jwt = authorization.dropFirst(7).split(separator: ".")
        XCTAssertEqual(jwt.count, 3)
        guard jwt.count == 3 else { return }
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: base64URL(jwt[0])) as? [String: String])
        XCTAssertEqual(header, ["alg": "ES256", "kid": keyID])
        let claims = try XCTUnwrap(JSONSerialization.jsonObject(with: base64URL(jwt[1])) as? [String: Any])
        XCTAssertEqual(Set(claims.keys), ["iss", "iat"])
        XCTAssertEqual(claims["iss"] as? String, teamID)
        XCTAssertEqual(claims["iat"] as? Int, 1_800_000_000)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: base64URL(jwt[2]))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data("\(jwt[0]).\(jwt[1])".utf8)))
    }

    func testDecisionDeliveryIsPrivateAndIndependentOfAgentAlerts() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        PushURLProtocol.stub.respond(status: 200)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let engine = AgentStateEngine(state: state)
        let view = state.configuration.fleetViewID
        let publisher = state.configuration.publishing.publisherID
        let token = String(repeating: "A", count: 43)
        let delivery = AgentNotificationDelivery(directory: directory, engine: engine, sender: sender)
        delivery.activate(token: token)
        let options = AgentNotificationOptions(deviceToken: deviceToken, environment: .sandbox, viewID: view,
                                               needsYou: false, done: false, decisions: true)
        let device = UUID()
        let actualNow = Date()
        XCTAssertTrue(options.valid)
        XCTAssertTrue(try delivery.register(.init(publisherID: publisher, deviceID: device, options: options), at: actualNow).registered)
        let other = AgentNotificationOptions(deviceToken: String(repeating: "8b", count: 32), environment: .sandbox, viewID: view,
                                             needsYou: true, done: false)
        _ = try delivery.register(.init(publisherID: publisher, deviceID: UUID(), options: other), at: actualNow)
        let route = GiteaDecisionRoute(publisherID: publisher,
                                       url: URL(string: "https://gitea.example.com/team/private/issues/42")!)
        await delivery.deliverDecision(route)
        XCTAssertEqual(PushURLProtocol.stub.requests.count, 1)
        let request = try XCTUnwrap(PushURLProtocol.stub.requests.first)
        XCTAssertEqual(request.url?.lastPathComponent, deviceToken)
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("gitea.example.com"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["aps", GiteaDecisionRoute.payloadKey])
        let aps = try XCTUnwrap(payload["aps"] as? [String: [String: String]])
        XCTAssertEqual(aps["alert"], ["title": "Needs Anand", "body": "A decision is waiting."])
        let sealed = try XCTUnwrap(payload[GiteaDecisionRoute.payloadKey] as? String)
        XCTAssertEqual(try GiteaDecisionRoute.open(sealed, pairingToken: token), route)
        XCTAssertThrowsError(try GiteaDecisionRoute.open(sealed, pairingToken: String(repeating: "B", count: 43)))
        _ = try delivery.register(.init(publisherID: publisher, deviceID: device, revision: 2, options: nil), at: actualNow)
        await delivery.deliverDecision(route)
        XCTAssertEqual(PushURLProtocol.stub.requests.count, 1)
    }

    func testWidgetRefreshUsesTheWidgetTopicAndOnlyAContentChangedSignal() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 200)
        let result = await sender.refreshWidgets(token: deviceToken, environment: .sandbox, at: now)
        XCTAssertEqual(result, .accepted)
        let request = try XCTUnwrap(PushURLProtocol.stub.requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-topic"), topic + ".push-type.widgets")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-push-type"), "widgets")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-priority"), "5")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apns-collapse-id"), "widget-refresh")
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: [String: Bool]])
        XCTAssertEqual(payload, ["aps": ["content-changed": true]])
    }

    func testWidgetRefreshCoalescesCommitsAndStopsAfterOptOut() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 200)
        var state = FleetBridgeState()
        state.configuration.publishing.enabled = true
        let engine = AgentStateEngine(state: state)
        var configuration = engine.state.configuration
        let index = try XCTUnwrap(configuration.views.indices.first)
        configuration.views[index].published = true
        try engine.updateConfiguration(configuration, expectedRevision: configuration.revision)
        let publisherID = configuration.publishing.publisherID
        let delivery = WidgetRefreshDelivery(directory: directory, sender: sender)
        delivery.activate(token: String(repeating: "A", count: 43), publisherID: publisherID)
        let device = UUID()
        let options = WidgetRefreshOptions(deviceToken: deviceToken, environment: .sandbox, kinds: [.agents, .system])
        XCTAssertTrue(try delivery.register(.init(publisherID: publisherID, deviceID: device, revision: 1,
                                                  options: options), at: now).deliveryConfigured)
        func observe(_ status: AgentState, offset: TimeInterval) throws {
            let at = now.addingTimeInterval(offset)
            let session = AgentSession(id: "fixture", provider: "codex", title: "Fixture agent", project: "Fixture",
                                       state: status, updatedAt: at)
            let snapshot = Snapshot(schemaVersion: 1, host: HostInfo(id: "local", name: "Test Mac", platform: "macos"),
                                    generatedAt: at, sessions: [session], system: SystemReading())
            try engine.ingest(["local": FeedStatus(name: "Test Mac", snapshot: snapshot, refreshedAt: at)], at: at)
            delivery.observe(engine.snapshot, at: at)
        }
        try observe(.working, offset: 0)
        try observe(.working, offset: 1)
        XCTAssertTrue(PushURLProtocol.stub.requests.isEmpty)
        try observe(.needsAttention, offset: 2)
        try await waitForWidgetSignals(1)
        try observe(.finished, offset: 3)
        XCTAssertEqual(PushURLProtocol.stub.requests.count, 1)
        try observe(.finished, offset: 100)
        try await waitForWidgetSignals(2)
        XCTAssertFalse(try delivery.register(.init(publisherID: publisherID, deviceID: device, revision: 2,
                                                   options: nil), at: now.addingTimeInterval(101)).registered)
        XCTAssertThrowsError(try delivery.register(.init(publisherID: publisherID, deviceID: device, revision: 1,
                                                        options: options), at: now.addingTimeInterval(102)))
        try observe(.working, offset: 200)
        await delivery.shutdown()
        XCTAssertEqual(PushURLProtocol.stub.requests.count, 2)
    }

    private func waitForWidgetSignals(_ count: Int) async throws {
        for _ in 0..<100 {
            if PushURLProtocol.stub.requests.count >= count {
                // Allow the request's mocked response to finish before the next observation.
                try await Task.sleep(for: .milliseconds(50))
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Missing WidgetKit signal")
    }

    func testAPNsPayloadKeepsTheNameAndStatusInsideTheEncryptedPreview() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 200)
        let pairing = String(repeating: "A", count: 43)
        let privateName = "Private Fixture Agent"
        let privateStatus = "Waiting for approval"
        let preview = AgentNotificationPreview(agentName: privateName, kind: .needsYou, status: privateStatus)
        let result = await sender.deliver(.needsYou, id: eventID, token: deviceToken, environment: .sandbox, at: now,
                                          sealedPreview: try preview.seal(pairingToken: pairing))
        XCTAssertEqual(result, .accepted)
        let body = try XCTUnwrap(PushURLProtocol.stub.requests.first?.httpBody)
        let text = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertFalse(text.contains(privateName))
        XCTAssertFalse(text.contains(privateStatus))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["aps", AgentNotificationPreview.payloadKey])
        let aps = try XCTUnwrap(payload["aps"] as? [String: Any])
        XCTAssertEqual(aps["mutable-content"] as? Int, 1)
        XCTAssertEqual((aps["alert"] as? [String: String])?["title"], "Agent needs your attention")
        let sealed = try XCTUnwrap(payload[AgentNotificationPreview.payloadKey] as? String)
        XCTAssertEqual(try AgentNotificationPreview.open(sealed, pairingToken: pairing), preview)
    }

    func testOnlyExplicitAPNsTokenRejectionsInvalidateDeviceTokens() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        let cases: [(Int, String, AgentPushResult)] = [
            (400, #"{"reason":"BadDeviceToken"}"#, .invalidToken),
            (410, #"{"reason":"Unregistered","timestamp":1800000000000}"#, .invalidToken),
            (410, #"{"reason":"ExpiredToken"}"#, .failed),
            (400, #"{"reason":"DeviceTokenNotForTopic"}"#, .failed),
            (403, #"{"reason":"InvalidProviderToken"}"#, .failed),
            (500, #"{"reason":"BadDeviceToken"}"#, .failed),
            (410, #"{"reason":"Unregistered"}"# + String(repeating: " ", count: 4096), .failed),
            (410, "", .failed),
            (503, "", .failed)
        ]
        for (status, body, expected) in cases {
            PushURLProtocol.stub.respond(status: status, body: Data(body.utf8))
            let result = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .production, at: now)
            XCTAssertEqual(result, expected, "HTTP \(status)")
        }
    }

    func testEnvironmentScopedCredentialsNeverGoToTheOtherEndpoint() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        let key = P256.Signing.PrivateKey()
        try AgentPushSender.install(directory: directory, teamID: teamID, keyID: keyID, topic: topic, keyPEM: Data(key.pemRepresentation.utf8), environment: .sandbox)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 200)
        XCTAssertTrue(sender.configured(for: .sandbox))
        XCTAssertFalse(sender.configured(for: .production))

        let declined = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .production, at: now)
        XCTAssertEqual(declined, .failed)
        XCTAssertTrue(PushURLProtocol.stub.requests.isEmpty)
        let accepted = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .sandbox, at: now)
        XCTAssertEqual(accepted, .accepted)
    }

    func testRedirectsAndMalformedTokenCannotForwardTheProviderCredential() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer { PushURLProtocol.stub.reset() }
        try install(P256.Signing.PrivateKey(), in: directory)
        let sender = AgentPushSender(directory: directory, protocolClasses: [PushURLProtocol.self])
        PushURLProtocol.stub.respond(status: 307, redirect: URL(string: "https://example.invalid/capture")!)

        let malformed = await sender.deliver(.done, id: eventID, token: "a/other-path?token", environment: .production, at: now)
        XCTAssertEqual(malformed, .failed)
        XCTAssertEqual(PushURLProtocol.stub.requests.count, 0)
        let redirected = await sender.deliver(.done, id: eventID, token: deviceToken, environment: .production, at: now)
        XCTAssertEqual(redirected, .failed)
        XCTAssertEqual(PushURLProtocol.stub.requests.compactMap { $0.url?.host }, ["api.push.apple.com"])
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func install(_ key: P256.Signing.PrivateKey, in directory: URL) throws {
        try AgentPushSender.install(directory: directory, teamID: teamID, keyID: keyID, topic: topic, keyPEM: Data(key.pemRepresentation.utf8))
    }

    private func alert(in request: URLRequest) throws -> [String: String] {
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["aps"])
        let aps = try XCTUnwrap(payload["aps"] as? [String: Any])
        XCTAssertEqual(Set(aps.keys), ["alert"])
        let alert = try XCTUnwrap(aps["alert"] as? [String: String])
        XCTAssertEqual(Set(alert.keys), ["title", "body"])
        return alert
    }

    private func base64URL(_ value: Substring) throws -> Data {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return try XCTUnwrap(Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)))
    }
}

private final class PushURLProtocol: URLProtocol, @unchecked Sendable {
    final class Stub: @unchecked Sendable {
        struct Response {
            let status: Int
            let body: Data
            let redirect: URL?
        }

        private let lock = NSLock()
        private var response = Response(status: 500, body: Data(), redirect: nil)
        private var recorded: [URLRequest] = []

        var requests: [URLRequest] { lock.withLock { recorded } }

        func respond(status: Int, body: Data = Data(), redirect: URL? = nil) {
            lock.withLock { response = Response(status: status, body: body, redirect: redirect) }
        }

        func record(_ request: URLRequest) -> Response {
            lock.withLock {
                var captured = request
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 256)
                    var body = Data()
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        guard count > 0 else { break }
                        body.append(contentsOf: buffer.prefix(count))
                    }
                    captured.httpBody = body
                }
                recorded.append(captured)
                return response
            }
        }

        func reset() {
            lock.withLock {
                recorded = []
                response = Response(status: 500, body: Data(), redirect: nil)
            }
        }
    }

    static let stub = Stub()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let fixture = Self.stub.record(request)
        if let redirect = fixture.redirect, url != redirect {
            let response = HTTPURLResponse(url: url, statusCode: fixture.status, httpVersion: "HTTP/2", headerFields: ["Location": redirect.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirect), redirectResponse: response)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: fixture.status, httpVersion: "HTTP/2", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
