import Foundation

public enum WidgetRefreshKind: String, Codable, CaseIterable, Hashable, Sendable {
    case agents, nowPlaying, system
}

public struct WidgetRefreshOptions: Codable, Equatable, Sendable {
    public let deviceToken: String
    public let environment: AgentPushEnvironment
    public let kinds: [WidgetRefreshKind]

    public init(deviceToken: String, environment: AgentPushEnvironment, kinds: Set<WidgetRefreshKind>) {
        self.deviceToken = deviceToken.lowercased()
        self.environment = environment
        self.kinds = kinds.sorted { $0.rawValue < $1.rawValue }
    }

    public var isValid: Bool {
        let bytes = deviceToken.utf8
        return !kinds.isEmpty && kinds.count <= WidgetRefreshKind.allCases.count
            && Set(kinds).count == kinds.count && (2...512).contains(bytes.count)
            && bytes.count.isMultiple(of: 2) && bytes.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct WidgetRefreshRegistration: Codable, Equatable, Sendable {
    public static let maximumBytes = 4096
    public let schemaVersion: Int
    public let publisherID: UUID
    public let deviceID: UUID
    public let revision: UInt64
    public let options: WidgetRefreshOptions?

    public init(publisherID: UUID, deviceID: UUID, revision: UInt64, options: WidgetRefreshOptions?) {
        schemaVersion = 1
        self.publisherID = publisherID
        self.deviceID = deviceID
        self.revision = revision
        self.options = options
    }

    public var isValid: Bool { schemaVersion == 1 && revision > 0 && (options?.isValid ?? true) }
}

public struct WidgetRefreshReceipt: Codable, Equatable, Sendable {
    public let registered: Bool
    public let deliveryConfigured: Bool

    public init(registered: Bool, deliveryConfigured: Bool) {
        self.registered = registered
        self.deliveryConfigured = deliveryConfigured
    }
}
