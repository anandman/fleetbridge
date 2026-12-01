import Foundation
import FleetBridgeCore
import FleetBridgeMacTransport

@MainActor public enum ServiceMigration {
    public static func apply(_ request:ServiceMigrationRequest,directory:URL,engine:AgentStateEngine,credentials:any ServiceCredentials)throws {
        if let receipt=engine.state.migration {
            guard receipt.id==request.id,receipt.sourceDigest==request.sourceDigest else {throw FleetBridgeError.conflict}
            return
        }
        guard let data=try ServicePrivateFiles.read(directory.appendingPathComponent("bootstrap.json"),maximumBytes:64*1024*1024) else {throw FleetBridgeError.unavailable}
        let transfer=try JSONDecoder().decode(ServiceBootstrap.self,from:data)
        guard transfer.isValid,transfer.id==request.id,transfer.sourceDigest==request.sourceDigest else {throw FleetBridgeError.invalid}
        if let token=transfer.mobileToken {try credentials.save(token,account:transfer.state.configuration.publishing.publisherID)}
        try engine.migrate(transfer.state,id:transfer.id,sourceDigest:transfer.sourceDigest)
    }
}
