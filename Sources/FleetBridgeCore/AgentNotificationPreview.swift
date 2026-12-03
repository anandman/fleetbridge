import CryptoKit
import Foundation

/// Notification details shared by FleetBridge and a paired Commandore extension.
public struct AgentNotificationPreview: Codable, Equatable, Sendable {
    public static let payloadKey = "commandore-preview-v1"
    private static let domain = Data("dev.commandore.notification-preview.v1".utf8)
    private static let maximumSealedBytes = 2048

    public let agentName: String
    public let kind: AgentAlertKind
    public let status: String?
    public let route: AgentNotificationRoute?

    public init(agentName: String, kind: AgentAlertKind, status: String? = nil, route: AgentNotificationRoute? = nil) {
        self.agentName = Self.oneLine(agentName, maximumBytes: 480)
        self.kind = kind
        self.route = route
        let line = status.map { Self.oneLine($0, maximumBytes: 128) }
        self.status = line == "" ? nil : line
    }

    public var notificationTitle: String {
        switch kind {
        case .needsYou: return "\(agentName) needs you"
        case .done: return "\(agentName) finished"
        }
    }

    public func seal(pairingToken: String) throws -> String {
        guard valid else { throw WidgetFeedError.invalid }
        let key = try Self.key(pairingToken)
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: key, authenticating: Self.domain)
        guard let combined = box.combined else { throw WidgetFeedError.invalid }
        let sealed = combined.base64EncodedString()
        guard sealed.utf8.count <= Self.maximumSealedBytes else { throw WidgetFeedError.oversized }
        return sealed
    }

    public static func open(_ sealed: String, pairingToken: String) throws -> Self {
        guard sealed.utf8.count <= maximumSealedBytes else { throw WidgetFeedError.oversized }
        guard let bytes = Data(base64Encoded: sealed) else { throw WidgetFeedError.invalid }
        let box = try AES.GCM.SealedBox(combined: bytes)
        let plaintext = try AES.GCM.open(box, using: key(pairingToken), authenticating: domain)
        let preview = try JSONDecoder().decode(Self.self, from: plaintext)
        guard preview.valid else { throw WidgetFeedError.invalid }
        return preview
    }

    private var valid: Bool {
        guard route?.isValid != false, !agentName.isEmpty, agentName == Self.oneLine(agentName, maximumBytes: 480) else { return false }
        return status.map { !$0.isEmpty && $0 == Self.oneLine($0, maximumBytes: 128) } ?? true
    }

    private static func key(_ pairingToken: String) throws -> SymmetricKey {
        guard PhonePairing.isValidToken(pairingToken) else { throw WidgetFeedError.invalid }
        // Separate the preview key from the bearer used by the private feed.
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(pairingToken.utf8)),
                                     salt: domain, info: Data("APNs AES-GCM".utf8), outputByteCount: 32)
    }

    private static func oneLine(_ text: String, maximumBytes: Int) -> String {
        let words = text.components(separatedBy: .controlCharacters).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
        var space = maximumBytes
        var line = ""
        for character in words.joined(separator: " ") {
            let size = character.utf8.count
            guard size <= space else { break }
            line.append(character)
            space -= size
        }
        return line.trimmingCharacters(in: .whitespaces)
    }
}


/// A sealed alert targets a list and a stable row identity without exposing the
/// underlying session identifier or including a launch URL in APNs metadata.
public struct AgentNotificationRoute: Codable, Equatable, Sendable {
    public let publisherID: UUID
    public let widgetID: UUID
    private let rowDigest: String

    public init(publisherID: UUID, widgetID: UUID, rowID: String) {
        self.publisherID = publisherID
        self.widgetID = widgetID
        rowDigest = Self.digest(rowID)
    }

    fileprivate var isValid: Bool {
        rowDigest.utf8.count == 64 && rowDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public func resolve(in feed: PublishedWidgetFeed) -> PhoneRoute? {
        guard isValid, feed.publisherID == publisherID,
              let agents = feed.widgets.first(where: { $0.id == widgetID })?.agents,
              let row = (agents.rows + (agents.earlierRows ?? [])).first(where: { Self.digest($0.id) == rowDigest }) else { return nil }
        return PhoneRoute(publisherID: publisherID, widgetID: widgetID, rowID: row.id)
    }

    private static func digest(_ rowID: String) -> String {
        SHA256.hash(data: Data(rowID.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
