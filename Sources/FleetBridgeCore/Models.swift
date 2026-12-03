import Foundation
public enum AgentState: String, Codable, CaseIterable, Sendable {
    case working, needsAttention, blocked, idle, finished, unknown
    public init(from decoder: Decoder) throws { self = AgentState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown }
}
public struct AgentSession: Codable, Equatable, Sendable {
    public var id: String; public var provider: String; public var title: String; public var project: String
    public var state: AgentState; public var updatedAt: Date; public var activity: String?; public var parentId: String?
    public var isHelper: Bool
    public var goalBlocked: Bool?
    public var openURLs:SessionOpenURLs?
    public var background:BackgroundTaskEvidence?
    public init(id: String, provider: String, title: String, project: String, state: AgentState, updatedAt: Date, activity: String? = nil, parentId: String? = nil, isHelper: Bool = false, goalBlocked: Bool? = nil,openURLs:SessionOpenURLs?=nil,background:BackgroundTaskEvidence?=nil) {
        self.id=id; self.provider=provider; self.title=title; self.project=project; self.state=state; self.updatedAt=updatedAt; self.activity=activity; self.parentId=parentId; self.isHelper=isHelper || parentId != nil;self.goalBlocked=goalBlocked
        self.openURLs=openURLs
        self.background=background
    }
    private enum CodingKeys: String, CodingKey { case id,provider,title,project,state,updatedAt,activity,parentId,isHelper,goalBlocked,openURLs,background }
    public init(from decoder: Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        id=try c.decode(String.self,forKey:.id);provider=try c.decode(String.self,forKey:.provider)
        title=try c.decode(String.self,forKey:.title);project=try c.decode(String.self,forKey:.project)
        state=try c.decode(AgentState.self,forKey:.state);updatedAt=try c.decode(Date.self,forKey:.updatedAt)
        activity=try c.decodeIfPresent(String.self,forKey:.activity);parentId=try c.decodeIfPresent(String.self,forKey:.parentId)
        isHelper=(try c.decodeIfPresent(Bool.self,forKey:.isHelper) ?? false) || parentId != nil
        goalBlocked=try c.decodeIfPresent(Bool.self,forKey:.goalBlocked)
        openURLs=try? c.decode(SessionOpenURLs.self,forKey:.openURLs)
        let evidence=try? c.decode(BackgroundTaskEvidence.self,forKey:.background)
        background=evidence?.isValid == true ? evidence : nil
        if c.contains(.background),!(try c.decodeNil(forKey:.background)),background == nil,state != .needsAttention,state != .blocked {state = .unknown}
    }
}
public struct HostInfo: Codable, Equatable, Sendable { public var id: String; public var name: String; public var platform: String; public init(id:String,name:String,platform:String) {self.id=id;self.name=name;self.platform=platform} }
public struct SystemReading: Codable, Equatable, Sendable {
    public var cpuPercent: Double?; public var memoryUsedBytes: UInt64?; public var memoryTotalBytes: UInt64?; public var diskFreeBytes: UInt64?; public var diskTotalBytes: UInt64?
    public var drives: [DriveReading]?
    public init(cpuPercent: Double? = nil, memoryUsedBytes: UInt64? = nil, memoryTotalBytes: UInt64? = nil, diskFreeBytes: UInt64? = nil, diskTotalBytes: UInt64? = nil, drives: [DriveReading]? = nil) {
        self.cpuPercent=cpuPercent; self.memoryUsedBytes=memoryUsedBytes; self.memoryTotalBytes=memoryTotalBytes; self.diskFreeBytes=diskFreeBytes; self.diskTotalBytes=diskTotalBytes; self.drives=drives
    }
}
public struct Snapshot: Codable, Equatable, Sendable {
    public var schemaVersion: Int; public var host: HostInfo; public var generatedAt: Date; public var sessions: [AgentSession]; public var system: SystemReading; public var errors: [String]?
    public var sharedSources:SharedSourcesSnapshot?
    public var collector:CollectorInfo?
    public private(set) var continuedClaudeSessions: [String: Date]?
    public init(schemaVersion:Int,host:HostInfo,generatedAt:Date,sessions:[AgentSession],system:SystemReading,errors:[String]?=nil,sharedSources:SharedSourcesSnapshot?=nil,collector:CollectorInfo?=nil) {
        self.schemaVersion=schemaVersion;self.host=host;self.generatedAt=generatedAt;self.sessions=sessions;self.system=system;self.errors=errors;self.sharedSources=sharedSources;self.collector=collector
    }
    private enum CodingKeys:String,CodingKey {case schemaVersion,host,generatedAt,sessions,system,errors,sharedSources,collector,continuedClaudeSessions}
    public init(from decoder:Decoder) throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        schemaVersion=try c.decode(Int.self,forKey:.schemaVersion);host=try c.decode(HostInfo.self,forKey:.host)
        generatedAt=try c.decode(Date.self,forKey:.generatedAt);sessions=try c.decode([AgentSession].self,forKey:.sessions)
        system=try c.decode(SystemReading.self,forKey:.system);errors=try c.decodeIfPresent([String].self,forKey:.errors)
        let publication=try? c.decodeIfPresent(SharedSourcesSnapshot.self,forKey:.sharedSources)
        sharedSources=publication?.isValid == true ? publication : nil
        let info=try? c.decode(CollectorInfo.self,forKey:.collector)
        collector=info?.isValid == true ? info : nil
        if let handoffs = try? c.decodeIfPresent([String: Date].self, forKey: .continuedClaudeSessions),
           handoffs.count <= 256 {
            let activeIDs = Set(sessions.filter { $0.provider == "claude" }.map(\.id))
            let observedAt = generatedAt
            continuedClaudeSessions = handoffs.filter { id, date in
                UUID(uuidString: id) != nil && date <= observedAt && !activeIDs.contains(id)
            }
        }
    }
    public static func decode(_ data: Data) throws -> Snapshot {
        guard data.count <= 16 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = format.date(from: value) { return date }
            format.formatOptions = [.withInternetDateTime]
            if let date = format.date(from: value) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid timestamp")
        }
        let value = try decoder.decode(Snapshot.self, from: data)
        guard value.schemaVersion == 1 else { throw CocoaError(.fileReadUnsupportedScheme) }
        return value
    }
}
public struct SessionRow: Identifiable, Equatable, Sendable {
    public var hostID: String; public var hostName: String; public var session: AgentSession; public var connected: Bool; public var completionPending: Bool; public var completionObservedAt: Date?
    public var id: String { [hostID, session.provider, session.id].map { "\($0.utf8.count):\($0)" }.joined() }
    public init(hostID: String, hostName: String, session: AgentSession, connected: Bool = true, completionPending: Bool = false, completionObservedAt: Date? = nil) { self.hostID=hostID; self.hostName=hostName; self.session=session; self.connected=connected; self.completionPending=completionPending;self.completionObservedAt=completionObservedAt }
}
public struct AgentPresentation {
    public var monitoringCount:Int = 0
    public var doneCount: Int = 0
    public var visible: [SessionRow]; public var hiddenCount: Int; public var attentionCount: Int; public var workingCount: Int
    public var hiddenAttentionCount: Int {
        attentionCount-visible.filter { $0.session.state == .blocked || ($0.connected && $0.session.state == .needsAttention) }.count
    }
    public var overflowLabel: String? {
        if hiddenAttentionCount > 0 { return "+\(hiddenCount) more · \(hiddenAttentionCount) \(hiddenAttentionCount == 1 ? "needs" : "need") you" }
        return hiddenCount > 0 ? "+\(hiddenCount) more \(hiddenCount == 1 ? "session" : "sessions")" : nil
    }
    public static func make(rows: [SessionRow], capacity: Int, showFinished: Bool = false) -> AgentPresentation {
        let filtered = rows.filter { showFinished || $0.completionPending || $0.session.isMonitoring || ($0.session.state != .finished && $0.session.state != .idle) }
        let sorted = filtered.sorted {
            let first = priority($0)
            let second = priority($1)
            if first != second { return first < second }
            if $0.session.updatedAt != $1.session.updatedAt { return $0.session.updatedAt > $1.session.updatedAt }
            return $0.id < $1.id
        }
        let visible = Array(sorted.prefix(max(0, capacity)))
        return AgentPresentation(monitoringCount:filtered.filter{$0.connected && $0.session.isMonitoring}.count,doneCount: filtered.filter(\.completionPending).count, visible: visible, hiddenCount: sorted.count-visible.count,
                                 attentionCount: filtered.filter { $0.session.state == .blocked || ($0.connected && $0.session.state == .needsAttention) }.count,
                                 workingCount: filtered.filter { $0.connected && $0.session.state == .working }.count)
    }
    private static func priority(_ row: SessionRow) -> Int {
        if row.connected && row.session.state == .needsAttention { return 0 }
        if row.session.state == .blocked { return 1 }
        if row.completionPending { return 2 }
        if row.connected && row.session.state == .working { return 3 }
        if row.connected && row.session.isMonitoring {return 4}
        return 5+(row.connected ? row.session.state.priority : AgentState.unknown.priority)
    }
}

public extension AgentState {
    var priority: Int { switch self { case .needsAttention: return 0; case .blocked: return 1; case .working: return 2; case .unknown: return 3; case .idle: return 4; case .finished: return 5 } }
    var label: String { switch self { case .needsAttention: return "Needs you"; case .blocked: return "Blocked"; case .working: return "Working"; case .unknown: return "Unknown"; case .idle: return "Idle"; case .finished: return "Done" } }
}
