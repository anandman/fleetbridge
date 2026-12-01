import Foundation
import CryptoKit
import Security
import FleetBridgeCore
import FleetBridgeMacTransport

public struct ServiceArtifactManifest:Codable,Equatable,Sendable {
    public let version:String
    public let protocolVersion:Int
    public let runtimeSHA256:String
    public let collectorSHA256:String
    public let sourceRevision:String?
    public init(version:String,protocolVersion:Int,runtimeSHA256:String,collectorSHA256:String,sourceRevision:String?=nil) {
        self.version=version;self.protocolVersion=protocolVersion;self.runtimeSHA256=runtimeSHA256;self.collectorSHA256=collectorSHA256;self.sourceRevision=sourceRevision
    }
    public var isValid:Bool {
        (sourceRevision==nil || sourceRevision!.range(of:"^[a-f0-9]{40,64}$",options:.regularExpression) != nil) &&
        version.range(of:"^[0-9]{1,6}\\.[0-9]{1,6}\\.[0-9]{1,6}$",options:.regularExpression) != nil &&
        [runtimeSHA256,collectorSHA256].allSatisfy{$0.range(of:"^[a-f0-9]{64}$",options:.regularExpression) != nil}
    }
    public var installationName:String {version+"-"+String(runtimeSHA256.prefix(12))}
}
public struct ServiceArtifact:Sendable {
    public let directory:URL
    public let manifest:ServiceArtifactManifest
    private let runtimeOverride:URL?
    public var runtime:URL {runtimeOverride ?? directory.appendingPathComponent("fleetbridge")}
    public var collector:URL {directory.appendingPathComponent("wokintosh_agent.py")}
    public init(directory:URL,runtime:URL?=nil)throws {
        self.directory=directory;runtimeOverride=runtime
        let data=try Self.read(directory.appendingPathComponent("manifest.json"),limit:16384)
        manifest=try JSONDecoder().decode(ServiceArtifactManifest.self,from:data)
        guard manifest.isValid else {throw FleetBridgeError.invalid}
    }
    public func validate(signature:(URL)throws->Void)throws {
        guard manifest.protocolVersion==FleetBridgeVersion.protocolVersion else {throw FleetBridgeError.unsupported}
        guard Self.sha256(try Self.read(runtime,limit:64*1024*1024))==manifest.runtimeSHA256,
              Self.sha256(try Self.read(collector,limit:8*1024*1024))==manifest.collectorSHA256 else {throw FleetBridgeError.invalid}
        try signature(runtime)
    }
    public static func sha256(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
    static func read(_ url:URL,limit:Int)throws->Data {
        let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard values.isRegularFile==true,values.isSymbolicLink != true,(values.fileSize ?? Int.max)<=limit else {throw FleetBridgeError.invalid}
        let handle=try FileHandle(forReadingFrom:url);defer {try? handle.close()}
        let data=try handle.read(upToCount:limit+1) ?? Data()
        guard data.count<=limit else {throw FleetBridgeError.oversized};return data
    }
    public static func verifySignature(_ url:URL)throws {
        var code:SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL,[],&code)==errSecSuccess,let code,
              SecStaticCodeCheckValidity(code,SecCSFlags(rawValue:kSecCSStrictValidate),nil)==errSecSuccess else {throw FleetBridgeError.invalid}
    }
}
