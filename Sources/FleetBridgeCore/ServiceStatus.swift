import Foundation

public enum FleetBridgeVersion {
    public static let current="0.3.13"
    public static let protocolVersion=1
}

public struct ServiceStatus:Codable,Equatable,Sendable {
    public var protocolVersion=FleetBridgeVersion.protocolVersion
    public var buildVersion=FleetBridgeVersion.current
    public let instanceID:UUID
    public let processID:Int32
    public let startedAt:Date
    public let lastPollAt:Date?
    public let sourceCount:Int
    public let publishingEnabled:Bool
    public var problem:String?
    public init(instanceID:UUID,processID:Int32,startedAt:Date,lastPollAt:Date?,sourceCount:Int,publishingEnabled:Bool,problem:String?=nil) {
        self.instanceID=instanceID;self.processID=processID;self.startedAt=startedAt;self.lastPollAt=lastPollAt
        self.sourceCount=sourceCount;self.publishingEnabled=publishingEnabled;self.problem=problem
    }
}

/// Private per-user registry. Never serialize this into status output or feeds.
public struct ServiceRegistry:Codable,Equatable,Sendable {
    public var protocolVersion=FleetBridgeVersion.protocolVersion
    public var buildVersion=FleetBridgeVersion.current
    public let instanceID:UUID
    public let processID:Int32
    public let startedAt:Date
    public let adminPort:UInt16
    public let adminToken:String
    public var mobilePort:UInt16?
    public init(instanceID:UUID,processID:Int32,startedAt:Date,adminPort:UInt16,adminToken:String,mobilePort:UInt16?=nil) {
        self.instanceID=instanceID;self.processID=processID;self.startedAt=startedAt;self.adminPort=adminPort;self.adminToken=adminToken;self.mobilePort=mobilePort
    }
    public var isValid:Bool {
        protocolVersion==1 && processID>0 && adminPort>0 && startedAt.timeIntervalSince1970.isFinite &&
        buildVersion.utf8.count<=180 && adminToken.range(of:"^[A-Za-z0-9_-]{43}$",options:.regularExpression) != nil
    }
    public var adminURL:URL {URL(string:"http://127.0.0.1:\(adminPort)")!}
}
