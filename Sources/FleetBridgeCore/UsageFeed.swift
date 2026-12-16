import Foundation

public struct UsageFeed: Codable, Equatable, Sendable {
    public static let maximumBytes = 4 * 1024 * 1024

    public struct Source: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public let unavailable: Bool
        public let providers: [Provider]

        public init(id: String, name: String, unavailable: Bool, providers: [Provider]) {
            self.id = id
            self.name = name
            self.unavailable = unavailable
            self.providers = providers
        }
    }

    public struct Provider: Codable, Equatable, Identifiable, Sendable {
        public struct Window: Codable, Equatable, Identifiable, Sendable {
            public let kind: String
            public let label: String
            public let remaining: Double?
            public let resetsAt: Double?
            public let windowMinutes: Int?
            public var id: String { kind }

            public init(kind: String, label: String, remaining: Double?, resetsAt: Double?, windowMinutes: Int? = nil) {
                self.kind = kind
                self.label = label
                self.remaining = remaining
                self.resetsAt = resetsAt
                self.windowMinutes = windowMinutes
            }
        }

        public let provider: String
        public let name: String
        public let observedAt: Double?
        public let windows: [Window]
        public let unavailable: Bool
        public var id: String { provider }

        public init(provider: String, name: String, observedAt: Double?, windows: [Window], unavailable: Bool) {
            self.provider = provider
            self.name = name
            self.observedAt = observedAt
            self.windows = windows
            self.unavailable = unavailable
        }

        public var isValid: Bool {
            !provider.isEmpty && provider.utf8.count <= 48 && !name.isEmpty && name.utf8.count <= 64 &&
            windows.count <= 24 && windows.allSatisfy {
                !$0.kind.isEmpty && $0.kind.utf8.count <= 80 && !$0.label.isEmpty && $0.label.utf8.count <= 64 &&
                ($0.remaining.map { (0...100).contains($0) } ?? true) &&
                ($0.resetsAt.map { $0.isFinite && $0 > 0 } ?? true) &&
                ($0.windowMinutes.map { (1...527040).contains($0) } ?? true)
            } && (observedAt.map { $0.isFinite && $0 > 0 } ?? windows.isEmpty)
        }
    }

    public let version: Int
    public let publisherID: UUID
    public let sources: [Source]

    public init(publisherID: UUID, sources: [Source]) {
        version = 1
        self.publisherID = publisherID
        self.sources = sources
    }

    public static func decode(_ data: Data) throws -> UsageFeed {
        guard data.count <= maximumBytes else { throw FleetBridgeError.oversized }
        let feed = try JSONDecoder().decode(Self.self, from: data)
        guard feed.version == 1 else { throw FleetBridgeError.unsupported }
        guard feed.sources.count <= 17, Set(feed.sources.map(\.id)).count == feed.sources.count,
              feed.sources.allSatisfy({
                  !$0.id.isEmpty && $0.id.utf8.count <= 64 && !$0.name.isEmpty && $0.name.utf8.count <= 512 &&
                  $0.providers.count <= 24 && Set($0.providers.map(\.id)).count == $0.providers.count &&
                  $0.providers.allSatisfy(\.isValid)
              }) else { throw FleetBridgeError.invalid }
        return feed
    }
}
