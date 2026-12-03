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

    public init(agentName: String, kind: AgentAlertKind, status: String? = nil) {
        self.agentName = Self.oneLine(agentName, maximumBytes: 480)
        self.kind = kind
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
        guard !agentName.isEmpty, agentName == Self.oneLine(agentName, maximumBytes: 480) else { return false }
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
