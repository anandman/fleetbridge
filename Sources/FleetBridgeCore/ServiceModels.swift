import Foundation

/// A service-owned list. Its lifetime is independent of any client's layout.
public struct AgentView:Codable,Equatable,Identifiable,Sendable {
    public var id:UUID
    public var name:String
    public var hostID:String?
    public var provider:String?
    public var showFinished=false
    public var showHelpers=false
    public var doneCollapseInterval=DoneCollapseInterval.untilReviewed
    public var published=true
    public init(id:UUID=UUID(),name:String="Fleet") {self.id=id;self.name=name}
    public var isValid:Bool {
        !name.isEmpty && name.utf8.count<=720 && name.rangeOfCharacter(from:.controlCharacters)==nil &&
        [hostID,provider].compactMap{$0}.allSatisfy{!$0.isEmpty && $0.utf8.count<=720 && $0.rangeOfCharacter(from:.controlCharacters)==nil}
    }
}

public struct ServicePublishingOptions:Codable,Equatable,Sendable {
    public var publisherID=UUID()
    public var enabled=false
    public var endpoint=""
    public var allowAgentControls=false
    public var deviceWidgets: DeviceWidgetPublishing?
    public init() {}
    public var isValid:Bool {
        (deviceWidgets?.isValid ?? true) &&
            (endpoint.isEmpty || (try? PhonePairing(endpoint:endpoint,token:String(repeating:"A",count:43))) != nil)
    }
}

public struct FleetBridgeConfiguration:Codable,Equatable,Sendable {
    public var revision=UUID()
    public var machines:[RemoteHost]=[]
    public var fleetViewID:UUID
    public var views:[AgentView]
    public var publishing=ServicePublishingOptions()
    public init() {let fleet=AgentView();fleetViewID=fleet.id;views=[fleet]}
    public mutating func ensureFleetView() {
        if !views.contains(where:{$0.id==fleetViewID}) {views.insert(AgentView(id:fleetViewID),at:0)}
    }
    public var isValid:Bool {
        publishing.isValid && views.count<=129 && views.filter(\.published).count<=128 && views.contains(where:{$0.id==fleetViewID}) &&
        views.allSatisfy(\.isValid) && Set(views.map(\.id)).count==views.count && machines.count<=128 &&
        Set(machines.map(\.id)).count==machines.count && machines.allSatisfy {
            !$0.name.isEmpty && $0.name.utf8.count<=720 && $0.name.rangeOfCharacter(from:.controlCharacters)==nil &&
            RemoteCommand.isValidDestination($0.destination) && RemoteCommand.isValidCollectorPath($0.collectorPath)
        }
    }
}

public struct ServiceMigrationReceipt:Codable,Equatable,Sendable {
    public let id:UUID
    public let sourceDigest:String
    public let appliedAt:Date
    public init(id:UUID,sourceDigest:String,appliedAt:Date) {self.id=id;self.sourceDigest=sourceDigest;self.appliedAt=appliedAt}
}

/// The backend owns these fields. Client caches are never an alternative writer.
public struct FleetBridgeState:Codable,Equatable,Sendable {
    public var version=1
    public var configuration=FleetBridgeConfiguration()
    public var feeds:[String:FeedStatus]=[:]
    public var completions=CompletionTracker()
    public var blockedSessions=BlockedSessionTracker()
    public var reportedBlockedSessions=ReportedBlockedSessionTracker()
    public var backgroundRoles=BackgroundTaskRoleStore()
    public var migration:ServiceMigrationReceipt?
    public init() {}
}

/// Local-only state needed to render arbitrary client views and checked actions.
/// The mobile interface never returns this envelope or its authority material.
public struct FleetBridgeSnapshot:Codable,Equatable,Sendable {
    public var protocolVersion=1
    public let epoch:UUID
    public let versions:[String:UUID]
    public let state:FleetBridgeState
    public let authorityID:UUID?
    public let sequence:UInt64?
    public init(state:FleetBridgeState,epoch:UUID,versions:[String:UUID]=[:],authorityID:UUID?=nil,sequence:UInt64?=nil) {
        self.state=state;self.epoch=epoch;self.versions=versions;self.authorityID=authorityID;self.sequence=sequence
    }
}

public struct LocalAgentAction:Codable,Equatable,Sendable {
    public let view:AgentView
    public let command:AgentControlCommand
    public init(view:AgentView,command:AgentControlCommand) {self.view=view;self.command=command}
}

public struct ServiceConfigurationChange:Codable,Sendable {
    public let expectedRevision:UUID
    public let configuration:FleetBridgeConfiguration
    public init(configuration:FleetBridgeConfiguration,expectedRevision:UUID) {self.configuration=configuration;self.expectedRevision=expectedRevision}
}

public enum FleetBridgeError:Error,Equatable,LocalizedError {
    case invalid,conflict,unavailable,unsupported,oversized
    public var errorDescription:String? {
        switch self {
        case .invalid:return "FleetBridge configuration could not be read."
        case .conflict:return "FleetBridge settings changed. Refresh and try again."
        case .unavailable:return "FleetBridge is unavailable. Showing saved readings."
        case .unsupported:return "This FleetBridge service needs a compatible client."
        case .oversized:return "FleetBridge data exceeds the supported size."
        }
    }
}
