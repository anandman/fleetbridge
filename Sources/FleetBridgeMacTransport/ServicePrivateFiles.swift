import Foundation
import Darwin
import Security
import FleetBridgeCore

public enum ServicePrivateFiles {
    public static func prepareDirectory(_ directory:URL)throws {
        var info=stat()
        if lstat(directory.path,&info) != 0 {
            guard errno==ENOENT else {throw error()}
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            guard lstat(directory.path,&info)==0 else {throw error()}
        }
        guard info.st_mode & S_IFMT == S_IFDIR,info.st_uid==geteuid(),info.st_mode & 0o077 == 0 else {throw CocoaError(.fileReadNoPermission)}
    }
    public static func read(_ url:URL,maximumBytes:Int)throws->Data? {
        var parent=stat()
        if lstat(url.deletingLastPathComponent().path,&parent) != 0 {
            if errno==ENOENT {return nil};throw error()
        }
        try prepareDirectory(url.deletingLastPathComponent())
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        if fd<0 {if errno==ENOENT {return nil};throw error()}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer {try? file.close()}
        var info=stat();guard fstat(fd,&info)==0 else {throw error()};try check(info)
        guard info.st_size<=maximumBytes else {throw FleetBridgeError.oversized}
        let data=try file.read(upToCount:maximumBytes+1) ?? Data()
        guard data.count<=maximumBytes else {throw FleetBridgeError.oversized};return data
    }
    public static func write(_ data:Data,to url:URL,maximumBytes:Int)throws {
        guard data.count<=maximumBytes else {throw FleetBridgeError.oversized}
        let directory=url.deletingLastPathComponent();try prepareDirectory(directory)
        var old=stat()
        if lstat(url.path,&old)==0 {try check(old)} else if errno != ENOENT {throw error()}
        let temporary=directory.appendingPathComponent(".private-"+UUID().uuidString)
        let fd=Darwin.open(temporary.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw error()}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close();try? FileManager.default.removeItem(at:temporary)}
        try file.write(contentsOf:data);guard fsync(fd)==0 else {throw error()};try file.close()
        guard Darwin.rename(temporary.path,url.path)==0 else {throw error()}
        let parent=Darwin.open(directory.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_DIRECTORY)
        if parent>=0 {_ = fsync(parent);_ = Darwin.close(parent)}
    }
    public static func randomToken()throws->String {
        var bytes=[UInt8](repeating:0,count:32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes)==errSecSuccess else {throw FleetBridgeError.unavailable}
        return Data(bytes).base64EncodedString().replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }
    public static func check(_ info:stat)throws {
        guard info.st_mode & S_IFMT == S_IFREG,info.st_uid==geteuid(),info.st_mode & 0o077 == 0 else {throw CocoaError(.fileReadNoPermission)}
    }
    private static func error()->POSIXError {POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
}

public enum ServiceLockError:Error,LocalizedError {
    case busy
    public var errorDescription:String? {"FleetBridge is already running or another installation is in progress."}
}

public final class ServiceInstanceLock {
    private var descriptor:Int32 = -1
    public init(directory:URL)throws {
        try ServicePrivateFiles.prepareDirectory(directory)
        let fd=Darwin.open(directory.appendingPathComponent("instance.lock").path,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd>=0 else {throw FleetBridgeError.unavailable}
        do {
            var info=stat();guard fstat(fd,&info)==0 else {throw FleetBridgeError.unavailable};try ServicePrivateFiles.check(info)
            guard flock(fd,LOCK_EX|LOCK_NB)==0 else {
                if errno==EWOULDBLOCK {throw ServiceLockError.busy}
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            descriptor=fd
        } catch {Darwin.close(fd);throw error}
    }
    deinit {if descriptor>=0 {_ = flock(descriptor,LOCK_UN);_ = Darwin.close(descriptor)}}
}

public enum ServiceRegistryFile {
    public static func load(directory:URL)throws->ServiceRegistry? {
        guard let data=try ServicePrivateFiles.read(directory.appendingPathComponent("service.json"),maximumBytes:16384) else {return nil}
        let value=try JSONDecoder().decode(ServiceRegistry.self,from:data)
        guard value.protocolVersion==1 else {throw FleetBridgeError.unsupported}
        guard value.isValid else {throw FleetBridgeError.invalid};return value
    }
    public static func save(_ value:ServiceRegistry,directory:URL)throws {
        guard value.isValid else {throw FleetBridgeError.invalid}
        try ServicePrivateFiles.write(JSONEncoder().encode(value),to:directory.appendingPathComponent("service.json"),maximumBytes:16384)
    }
}
