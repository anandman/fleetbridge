import CryptoKit
import Foundation

/// The shared coordination board's workflow columns.
public enum GiteaIssueStatus: String, Codable, CaseIterable, Sendable {
    case needsAnand = "Needs Anand"
    case ready = "Ready"
    case doing = "Doing"
    case waiting = "Waiting"
    case done = "Done"
}

public struct GiteaIssue: Codable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let number: Int
    public let project: String
    public let title: String
    public let status: GiteaIssueStatus
    public let updatedAt: Date
    public let url: URL

    public init(id: Int64, number: Int, project: String, title: String, status: GiteaIssueStatus,
                updatedAt: Date, url: URL) {
        self.id = id
        self.number = number
        self.project = project
        self.title = title
        self.status = status
        self.updatedAt = updatedAt
        self.url = url
    }

    fileprivate var valid: Bool {
        id > 0 && number > 0 && (1...160).contains(project.utf8.count) &&
            (1...512).contains(title.utf8.count) && Self.isIssueURL(url, number: number)
    }

    static func isIssueURL(_ url: URL, number: Int? = nil) -> Bool {
        guard url.absoluteString.utf8.count <= 1024, url.scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        let parts = url.pathComponents
        guard parts.count >= 5, parts[parts.count - 2] == "issues",
              let suffix = parts.last, let issue = Int(suffix), issue > 0, suffix == String(issue) else { return false }
        return number == nil || issue == number
    }

    /// Include the server in the route so that GitBoba can select the matching account.
    public static func nativeURL(for webURL: URL) -> URL? {
        guard isIssueURL(webURL) else { return nil }
        var link = URLComponents()
        link.scheme = "gitboba"
        link.host = "open"
        link.queryItems = [URLQueryItem(name: "url", value: webURL.absoluteString)]
        return link.url
    }
}

public struct GiteaIssueFeed: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case disabled, waiting, current, offline }
    public static let maximumBytes = 2 * 1024 * 1024
    public static let maximumIssues = 2000
    public let version: Int
    public let publisherID: UUID
    public let state: State
    public let observedAt: Date?
    public let issues: [GiteaIssue]

    public init(publisherID: UUID, state: State, observedAt: Date? = nil, issues: [GiteaIssue] = []) {
        self.version = 1
        self.publisherID = publisherID
        self.state = state
        self.observedAt = observedAt
        self.issues = issues
    }

    public func matching(_ statuses: Set<GiteaIssueStatus>) -> [GiteaIssue] {
        issues.filter { statuses.contains($0.status) }
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumBytes else { throw WidgetFeedError.oversized }
        let feed = try JSONDecoder().decode(Self.self, from: bytes)
        guard feed.version == 1, feed.issues.count <= maximumIssues,
              Set(feed.issues.map(\.id)).count == feed.issues.count, feed.issues.allSatisfy(\.valid),
              (feed.state == .current || feed.state == .offline || feed.issues.isEmpty) else {
            throw WidgetFeedError.invalid
        }
        return feed
    }
}

/// The Lock Screen shows generic text. Only a paired device can open this destination.
public struct GiteaDecisionRoute: Codable, Equatable, Sendable {
    public static let payloadKey = "commandore-decision-v1"
    private static let domain = Data("dev.commandore.gitea-decision.v1".utf8)
    public let publisherID: UUID
    public let url: URL

    public init(publisherID: UUID, url: URL) {
        self.publisherID = publisherID
        self.url = url
    }

    public func seal(pairingToken: String) throws -> String {
        guard GiteaIssue.isIssueURL(url) else { throw WidgetFeedError.invalid }
        let box = try AES.GCM.seal(JSONEncoder().encode(self), using: Self.key(pairingToken), authenticating: Self.domain)
        guard let bytes = box.combined else { throw WidgetFeedError.invalid }
        return bytes.base64EncodedString()
    }

    public static func open(_ sealed: String, pairingToken: String) throws -> Self {
        guard sealed.utf8.count <= 2048, let bytes = Data(base64Encoded: sealed) else { throw WidgetFeedError.invalid }
        let box = try AES.GCM.SealedBox(combined: bytes)
        let raw = try AES.GCM.open(box, using: key(pairingToken), authenticating: domain)
        let route = try JSONDecoder().decode(Self.self, from: raw)
        guard GiteaIssue.isIssueURL(route.url) else { throw WidgetFeedError.invalid }
        return route
    }

    private static func key(_ token: String) throws -> SymmetricKey {
        guard PhonePairing.isValidToken(token) else { throw WidgetFeedError.invalid }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)), salt: domain,
                                     info: Data("APNs AES-GCM".utf8), outputByteCount: 32)
    }
}
