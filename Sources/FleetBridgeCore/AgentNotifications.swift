import Foundation

public enum AgentPushEnvironment: String, Codable, Sendable {
    case sandbox, production
}

public enum AgentAlertKind: String, Codable, Sendable {
    case needsYou, done
}

public struct AgentNotificationOptions: Codable, Equatable, Sendable {
    public let deviceToken: String
    public let environment: AgentPushEnvironment
    public let viewID: UUID
    public let needsYou: Bool
    public let done: Bool
    public let decisions: Bool?

    public init(deviceToken: String, environment: AgentPushEnvironment, viewID: UUID, needsYou: Bool, done: Bool, decisions: Bool? = nil) {
        self.deviceToken = deviceToken.lowercased()
        self.environment = environment
        self.viewID = viewID
        self.needsYou = needsYou
        self.done = done
        self.decisions = decisions
    }

    public var valid: Bool {
        let bytes = deviceToken.utf8
        return (needsYou || done || decisions == true) && (2...512).contains(bytes.count) && bytes.count.isMultiple(of: 2)
            && bytes.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    public func includes(_ kind: AgentAlertKind) -> Bool {
        switch kind {
        case .needsYou: return needsYou
        case .done: return done
        }
    }
}

public struct AgentNotificationRegistration: Codable, Equatable, Sendable {
    public static let maximumBytes = 4096
    public let schemaVersion: Int
    public let publisherID: UUID
    public let deviceID: UUID
    public let revision: UInt64
    public let options: AgentNotificationOptions?

    public init(publisherID: UUID, deviceID: UUID, revision: UInt64 = 1, options: AgentNotificationOptions?) {
        schemaVersion = 1
        self.publisherID = publisherID
        self.deviceID = deviceID
        self.revision = revision
        self.options = options
    }

    public var valid: Bool {
        schemaVersion == 1 && revision > 0 && (options?.valid ?? true)
    }
}

public struct AgentNotificationReceipt: Codable, Equatable, Sendable {
    public let registered: Bool
    public let deliveryConfigured: Bool

    public init(registered: Bool, deliveryConfigured: Bool) {
        self.registered = registered
        self.deliveryConfigured = deliveryConfigured
    }
}
