import CryptoKit
import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

/// Enrolled boards are read using a private, read-only Gitea credential.
struct GiteaBoardConfiguration: Decodable, Sendable {
    struct Board: Decodable, Sendable {
        let owner: String
        let repository: String?
        let projectID: Int
        let name: String

        var path: String {
            let scope = repository.map { "repos/\(owner)/\($0)" } ?? "orgs/\(owner)"
            return "\(scope)/projects/\(projectID)"
        }
    }

    let origin: URL
    let feedPathPrefix: String?
    let token: String
    let decisionAssignee: String
    let boards: [Board]

    var valid: Bool {
        guard origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil, (1...512).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              Self.component(decisionAssignee), (1...16).contains(boards.count),
              feedPathPrefix.map(Self.validPrefix) ?? true,
              Set(boards.map(\.path)).count == boards.count else { return false }
        return boards.allSatisfy {
            Self.component($0.owner) && ($0.repository.map(Self.component) ?? true) &&
                $0.projectID > 0 && (1...160).contains($0.name.utf8.count) &&
                $0.name.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }

    func requestURL(for path: String) -> URL {
        let prefix = feedPathPrefix.map { String($0.dropFirst()) + "/" } ?? ""
        return origin.appending(path: prefix + "api/v1/" + path)
    }

    private static func validPrefix(_ value: String) -> Bool {
        value.utf8.count <= 128 &&
            value.range(of: #"^(/[A-Za-z0-9_-]+)+$"#, options: .regularExpression) != nil
    }

    private static func component(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9_.-]{0,99}$"#, options: .regularExpression) != nil
    }
}

struct GiteaBoardReader: Sendable {
    private struct Column: Decodable { let id: Int; let title: String }
    private struct Record: Decodable {
        struct User: Decodable { let login: String }
        let id: Int64
        let number: Int
        let title: String
        let state: String
        let assignees: [User]?
        let assignee: User?
        let pullRequest: [String: IgnoredValue]?
        let htmlUrl: URL
        let updatedAt: Date
    }
    private struct IgnoredValue: Decodable { init(from decoder: Decoder) throws {} }
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private let load: @Sendable (URLRequest) async throws -> Data

    init(load: @escaping @Sendable (URLRequest) async throws -> Data = Self.download) { self.load = load }

    func fetch(_ configuration: GiteaBoardConfiguration) async throws -> [GiteaIssue] {
        guard configuration.valid else { throw FleetBridgeError.invalid }
        var byID: [Int64: GiteaIssue] = [:]
        for board in configuration.boards {
            let columns: [Column] = try await pages(board.path + "/columns", configuration)
            for column in columns {
                guard column.id > 0, let status = GiteaIssueStatus(rawValue: column.title) else { continue }
                let issues: [Record] = try await pages("\(board.path)/columns/\(column.id)/issues", configuration)
                for record in issues {
                    guard let issue = normalized(record, board: board, status: status, configuration: configuration) else { continue }
                    if let prior = byID[issue.id], prior.status == .needsAnand || status != .needsAnand { continue }
                    byID[issue.id] = issue
                    guard byID.count <= GiteaIssueFeed.maximumIssues else { throw FleetBridgeError.oversized }
                }
            }
        }
        return byID.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id > $1.id
        }
    }

    private func normalized(_ record: Record, board: GiteaBoardConfiguration.Board, status: GiteaIssueStatus,
                            configuration: GiteaBoardConfiguration) -> GiteaIssue? {
        guard record.id > 0, record.number > 0, record.pullRequest == nil,
              record.state == "open" || (record.state == "closed" && status == .done),
              record.htmlUrl.scheme == "https", record.htmlUrl.host == configuration.origin.host,
              record.htmlUrl.port == configuration.origin.port, record.htmlUrl.user == nil, record.htmlUrl.password == nil,
              record.htmlUrl.query == nil, record.htmlUrl.fragment == nil, record.htmlUrl.absoluteString.utf8.count <= 1024 else { return nil }
        let base = configuration.origin.path.split(separator: "/")
        let route = record.htmlUrl.path.split(separator: "/")
        guard route.count == base.count + 4, route.starts(with: base),
              route.suffix(2).map(String.init) == ["issues", String(record.number)] else { return nil }
        let title = record.title.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let line = String(String.UnicodeScalarView(title).prefix(120))
        guard !line.isEmpty else { return nil }
        if status == .needsAnand {
            let assignees = (record.assignees ?? []) + [record.assignee].compactMap { $0 }
            guard assignees.contains(where: { $0.login.caseInsensitiveCompare(configuration.decisionAssignee) == .orderedSame }) else { return nil }
        }
        return GiteaIssue(id: record.id, number: record.number, project: board.name, title: line,
                          status: status, updatedAt: record.updatedAt, url: record.htmlUrl)
    }

    private func pages<T: Decodable>(_ path: String, _ configuration: GiteaBoardConfiguration) async throws -> [T] {
        var output: [T] = []
        let endpoint = configuration.requestURL(for: path)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        for page in 1...41 {
            try Task.checkCancellation()
            guard var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw FleetBridgeError.invalid }
            url.queryItems = [.init(name: "limit", value: "50"), .init(name: "page", value: String(page))]
            guard let target = url.url else { throw FleetBridgeError.invalid }
            var request = URLRequest(url: target)
            request.setValue("token " + configuration.token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let batch = try decoder.decode([T].self, from: await load(request))
            output.append(contentsOf: batch)
            guard output.count <= GiteaIssueFeed.maximumIssues else { throw FleetBridgeError.oversized }
            if batch.count < 50 { return output }
        }
        throw FleetBridgeError.oversized
    }

    private static func download(_ request: URLRequest) async throws -> Data {
        // Read the page with a bounded buffer. Gitea issue descriptions are not published.
        let maximumBytes = 4 * 1024 * 1024
        let (bytes, response) = try await session.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw FleetBridgeError.unavailable }
        guard response.expectedContentLength <= maximumBytes else { throw FleetBridgeError.oversized }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumBytes else { throw FleetBridgeError.oversized }
            data.append(byte)
        }
        return data
    }
}

@MainActor final class GiteaIssuePolling {
    private struct Baseline: Codable {
        let source: Data
        let issues: Set<Int64>
    }

    private let engine: AgentStateEngine
    private let directory: URL
    private let reader: GiteaBoardReader
    private let onDecision: (GiteaDecisionRoute) async -> Void
    private var task: Task<Void, Never>?
    private var latest: GiteaIssueFeed?
    private var source: Data?
    private var baselineFile: URL { directory.appendingPathComponent("gitea-decisions.json") }

    init(engine: AgentStateEngine, directory: URL, reader: GiteaBoardReader = .init(),
         onDecision: @escaping (GiteaDecisionRoute) async -> Void) {
        self.engine = engine
        self.directory = directory
        self.reader = reader
        self.onDecision = onDecision
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    func stop() async {
        let running = task
        task = nil
        running?.cancel()
        await running?.value
    }

    func encodedFeed() throws -> Data {
        let publisher = engine.state.configuration.publishing.publisherID
        let feed = latest?.publisherID == publisher ? latest : nil
        let data = try JSONEncoder().encode(feed ?? GiteaIssueFeed(publisherID: publisher, state: .waiting))
        guard data.count <= GiteaIssueFeed.maximumBytes else { throw FleetBridgeError.oversized }
        return data
    }

    func poll() async {
        let publishing = engine.state.configuration.publishing
        guard publishing.enabled else { latest = nil; return }
        let publisher = publishing.publisherID
        let url = directory.appendingPathComponent("gitea-issues.json")
        do {
            guard let data = try ServicePrivateFiles.read(url, maximumBytes: 16384) else {
                source = nil
                latest = GiteaIssueFeed(publisherID: publisher, state: .disabled)
                return
            }
            let fingerprint = Data(SHA256.hash(data: data + Data(publisher.uuidString.utf8)))
            if fingerprint != source {
                source = fingerprint
                latest = GiteaIssueFeed(publisherID: publisher, state: .waiting)
            }
            let config = try JSONDecoder().decode(GiteaBoardConfiguration.self, from: data)
            let issues = try await reader.fetch(config)
            try Task.checkCancellation()
            guard engine.state.configuration.publishing.enabled,
                  engine.state.configuration.publishing.publisherID == publisher,
                  try ServicePrivateFiles.read(url, maximumBytes: 16384) == data else { return }
            latest = GiteaIssueFeed(publisherID: publisher, state: .current, observedAt: .now, issues: issues)

            let decisions = issues.filter { $0.status == .needsAnand }
            let ids = Set(decisions.map(\.id))
            let previous = try ServicePrivateFiles.read(baselineFile, maximumBytes: 65536)
                .flatMap { try? JSONDecoder().decode(Baseline.self, from: $0) }
            guard previous?.source != fingerprint || previous?.issues != ids else { return }
            let baseline = Baseline(source: fingerprint, issues: ids)
            try ServicePrivateFiles.write(JSONEncoder().encode(baseline), to: baselineFile, maximumBytes: 65536)
            guard let previous, previous.source == fingerprint else { return }
            for issue in decisions where !previous.issues.contains(issue.id) {
                guard !Task.isCancelled else { return }
                await onDecision(GiteaDecisionRoute(publisherID: publisher, url: issue.url))
            }
        } catch {
            guard !Task.isCancelled else { return }
            let prior = latest?.publisherID == publisher ? latest : nil
            latest = GiteaIssueFeed(publisherID: publisher, state: .offline,
                                    observedAt: prior?.observedAt, issues: prior?.issues ?? [])
        }
    }
}
