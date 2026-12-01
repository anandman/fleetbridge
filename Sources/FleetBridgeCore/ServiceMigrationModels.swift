import Foundation

/// One-shot private transfer, never a setup export or a mobile payload.
public struct ServiceBootstrap:Codable,Sendable {
    public var id:UUID
    public var sourceDigest:String
    public var state:FleetBridgeState
    public var mobileToken:String?
    public init(id:UUID,sourceDigest:String,state:FleetBridgeState,mobileToken:String?) {
        self.id=id;self.sourceDigest=sourceDigest;self.state=state;self.mobileToken=mobileToken
    }
    public var isValid:Bool {
        state.version==1 && state.configuration.isValid && state.migration==nil &&
        sourceDigest.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil &&
        (!state.configuration.publishing.enabled || mobileToken != nil) &&
        (mobileToken==nil || mobileToken!.range(of:"^[A-Za-z0-9_-]{43}$",options:.regularExpression) != nil)
    }
}
public struct ServiceMigrationRequest:Codable,Sendable {
    public let id:UUID
    public let sourceDigest:String
    public init(id:UUID,sourceDigest:String) {self.id=id;self.sourceDigest=sourceDigest}
}
