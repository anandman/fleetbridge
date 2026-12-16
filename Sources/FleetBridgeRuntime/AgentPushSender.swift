import CryptoKit
import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

public enum AgentPushResult: Equatable, Sendable {
    case accepted
    case invalidToken
    case failed
}

@MainActor public final class AgentPushSender {
    private let credentials: Credentials?
    private let session: URLSession
    private var providerToken: (issuedAt: Int64, value: String)?

    public var configured: Bool { credentials != nil }

    public func configured(for environment: AgentPushEnvironment) -> Bool {
        matchingCredentials(for: environment) != nil
    }

    public convenience init(directory: URL) {
        self.init(directory: directory, protocolClasses: [])
    }

    init(directory: URL, protocolClasses: [AnyClass]) {
        credentials = try? CredentialFile.load(from: directory)
        let settings = URLSessionConfiguration.ephemeral
        settings.httpShouldSetCookies = false
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForRequest = 8
        settings.timeoutIntervalForResource = 10
        settings.tlsMinimumSupportedProtocolVersion = .TLSv12
        if !protocolClasses.isEmpty { settings.protocolClasses = protocolClasses }
        session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public nonisolated static func install(directory: URL, teamID: String, keyID: String, topic: String,
                                            keyPEM: Data, environment: AgentPushEnvironment? = nil) throws {
        let file = CredentialFile(teamID: teamID, keyID: keyID, topic: topic, keyPEM: keyPEM, environment: environment)
        _ = try file.validatedCredentials()
        try ServicePrivateFiles.write(JSONEncoder().encode(file), to: CredentialFile.url(in: directory), maximumBytes: CredentialFile.maximumBytes)
    }

    public func deliver(_ kind: AgentAlertKind, id: UUID, token: String, environment: AgentPushEnvironment, at now: Date,
                        sealedPreview: String? = nil) async -> AgentPushResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let payload = try? encoder.encode(AlertPayload(kind: kind, sealedPreview: sealedPreview)) else { return .failed }
        return await deliver(token: token, environment: environment, at: now, delivery: .init(
            payload: payload, type: "alert", topicSuffix: "", priority: "10", expiration: "0",
            collapseID: id.uuidString.lowercased()))
    }

    func deliverDecision(_ sealed: String, token: String, environment: AgentPushEnvironment, at now: Date) async -> AgentPushResult {
        let payload = [
            "aps": ["alert": ["title": "Needs Anand", "body": "A decision is waiting."]],
            GiteaDecisionRoute.payloadKey: sealed
        ] as [String: Any]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let expiration = Int64(exactly: now.timeIntervalSince1970.rounded(.down) + 900) else { return .failed }
        return await deliver(token: token, environment: environment, at: now, delivery: .init(
            payload: data, type: "alert", topicSuffix: "", priority: "10", expiration: String(expiration),
            collapseID: UUID().uuidString.lowercased()))
    }

    public func refreshWidgets(token: String, environment: AgentPushEnvironment, at now: Date) async -> AgentPushResult {
        let expiration = now.timeIntervalSince1970.rounded(.down) + 180
        guard let until = Int64(exactly: expiration) else { return .failed }
        return await deliver(token: token, environment: environment, at: now, delivery: .init(
            payload: Data(#"{"aps":{"content-changed":true}}"#.utf8), type: "widgets",
            topicSuffix: ".push-type.widgets", priority: "5", expiration: String(until), collapseID: "widget-refresh"))
    }

    private struct PushDelivery {
        let payload: Data
        let type: String
        let topicSuffix: String
        let priority: String
        let expiration: String
        let collapseID: String
    }

    private func deliver(token: String, environment: AgentPushEnvironment, at now: Date,
                         delivery: PushDelivery) async -> AgentPushResult {
        let timestamp = now.timeIntervalSince1970
        guard let credentials = matchingCredentials(for: environment), timestamp >= 1,
              let issuedAt = Int64(exactly: timestamp.rounded(.down)),
              Self.isHexToken(token), !Task.isCancelled else { return .failed }

        // https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns
        let host: String
        switch environment {
        case .sandbox: host = "api.sandbox.push.apple.com"
        case .production: host = "api.push.apple.com"
        }
        guard let url = URL(string: "https://\(host)/3/device/\(token)") else { return .failed }
        do {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("bearer \(try authorizationToken(using: credentials, issuedAt: issuedAt))", forHTTPHeaderField: "Authorization")
            request.setValue(credentials.topic + delivery.topicSuffix, forHTTPHeaderField: "apns-topic")
            request.setValue(delivery.type, forHTTPHeaderField: "apns-push-type")
            request.setValue(delivery.priority, forHTTPHeaderField: "apns-priority")
            request.setValue(delivery.expiration, forHTTPHeaderField: "apns-expiration")
            request.setValue(delivery.collapseID, forHTTPHeaderField: "apns-collapse-id")
            request.httpBody = delivery.payload
            return try await send(request)
        } catch {
            return .failed
        }
    }

    private func matchingCredentials(for environment: AgentPushEnvironment) -> Credentials? {
        guard let credentials, credentials.environment == nil || credentials.environment == environment else { return nil }
        return credentials
    }

    private func authorizationToken(using credentials: Credentials, issuedAt: Int64) throws -> String {
        // https://developer.apple.com/documentation/usernotifications/establishing-a-token-based-connection-to-apns
        if let cached = providerToken, (0..<(40 * 60)).contains(issuedAt - cached.issuedAt) {
            return cached.value
        }
        let encoder = JSONEncoder()
        let header = try encoder.encode(["alg": "ES256", "kid": credentials.keyID])
        let claims = try encoder.encode(ProviderClaims(iss: credentials.teamID, iat: issuedAt))
        let signingInput = Self.base64URL(header) + "." + Self.base64URL(claims)
        let signature = try credentials.key.signature(for: Data(signingInput.utf8))
        let value = signingInput + "." + Self.base64URL(signature.rawRepresentation)
        providerToken = (issuedAt, value)
        return value
    }

    private func send(_ request: URLRequest) async throws -> AgentPushResult {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse else { return .failed }
        if response.statusCode == 200 { return .accepted }

        // https://developer.apple.com/documentation/usernotifications/handling-notification-responses-from-apns
        let maximumBytes = 4096
        guard [400, 410].contains(response.statusCode), response.expectedContentLength <= Int64(maximumBytes) else { return .failed }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { return .failed }
            data.append(byte)
        }
        let reason = (try? JSONDecoder().decode(ProviderError.self, from: data))?.reason
        switch (response.statusCode, reason) {
        case (400, "BadDeviceToken"), (410, "Unregistered"): return .invalidToken
        default: return .failed
        }
    }

    private static func isHexToken(_ token: String) -> Bool {
        let bytes = token.utf8
        return (2...512).contains(bytes.count) && bytes.count.isMultiple(of: 2) && bytes.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private struct ProviderClaims: Encodable {
        let iss: String
        let iat: Int64
    }

    private struct ProviderError: Decodable {
        let reason: String
    }

    private struct AlertPayload: Encodable {
        struct APS: Encodable {
            struct Alert: Encodable {
                let title: String
                let body: String
            }
            let alert: Alert
            let mutableContent: Int?

            enum CodingKeys: String, CodingKey {
                case alert
                case mutableContent = "mutable-content"
            }
        }

        let aps: APS
        let sealedPreview: String?

        enum CodingKeys: String, CodingKey {
            case aps
            case sealedPreview = "commandore-preview-v1"
        }

        init(kind: AgentAlertKind, sealedPreview: String?) {
            let title: String
            switch kind {
            case .needsYou: title = "Agent needs your attention"
            case .done: title = "Agent finished"
            }
            self.sealedPreview = sealedPreview
            aps = APS(alert: APS.Alert(title: title, body: "Open Commandore to view your agents."),
                      mutableContent: sealedPreview == nil ? nil : 1)
        }
    }
}

private struct Credentials {
    let teamID: String
    let keyID: String
    let topic: String
    let key: P256.Signing.PrivateKey
    let environment: AgentPushEnvironment?
}

private struct CredentialFile: Codable {
    static let maximumBytes = 16 * 1024
    let teamID: String
    let keyID: String
    let topic: String
    let keyPEM: Data
    let environment: AgentPushEnvironment?

    static func url(in directory: URL) -> URL { directory.appendingPathComponent("apns.json") }

    static func load(from directory: URL) throws -> Credentials? {
        guard let data = try ServicePrivateFiles.read(url(in: directory), maximumBytes: maximumBytes) else { return nil }
        return try JSONDecoder().decode(CredentialFile.self, from: data).validatedCredentials()
    }

    func validatedCredentials() throws -> Credentials {
        guard Self.isAppleID(teamID), Self.isAppleID(keyID), Self.isBundleID(topic),
              (1...8192).contains(keyPEM.count), let pem = String(data: keyPEM, encoding: .utf8),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { throw FleetBridgeError.invalid }
        return Credentials(teamID: teamID, keyID: keyID, topic: topic, key: key, environment: environment)
    }

    private static func isAppleID(_ value: String) -> Bool {
        value.utf8.count == 10 && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) }
    }

    private static func isBundleID(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
