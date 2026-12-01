import Foundation
import Darwin
import FleetBridgeCore

/// The process lock/engine supplies one writer; file operations never follow a
/// state-file symlink and acknowledgements happen after an atomic private write.
public final class FileServiceStateStore {
    public let directory:URL
    private let maximumBytes:Int
    private var validatedExisting=false
    private var url:URL {directory.appendingPathComponent("state.json")}
    public init(directory:URL,maximumBytes:Int=64*1024*1024) {self.directory=directory.standardizedFileURL;self.maximumBytes=maximumBytes}
    public func load()throws->FleetBridgeState? {
        guard try checkDirectory(create:false) else {validatedExisting=true;return nil}
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW)
        if fd<0 {if errno==ENOENT {validatedExisting=true;return nil};throw posix()}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? handle.close()}
        var info=stat();guard fstat(fd,&info)==0 else {throw posix()}
        try checkFile(info)
        guard info.st_size<=maximumBytes else {throw FleetBridgeError.oversized}
        let data=try handle.read(upToCount:maximumBytes+1) ?? Data()
        guard data.count<=maximumBytes else {throw FleetBridgeError.oversized}
        let state=try JSONDecoder().decode(FleetBridgeState.self,from:data)
        try validate(state);validatedExisting=true;return state
    }
    public func save(_ state:FleetBridgeState)throws {
        try validate(state)
        let encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys
        let data=try encoder.encode(state)
        guard data.count<=maximumBytes else {throw FleetBridgeError.oversized}
        _ = try checkDirectory(create:true)
        if !validatedExisting {_ = try load()}
        var existing=stat()
        if lstat(url.path,&existing)==0 {try checkFile(existing)}
        else if errno != ENOENT {throw posix()}
        let temporary=directory.appendingPathComponent(".state-"+UUID().uuidString)
        let fd=Darwin.open(temporary.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw posix()}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? handle.close();try? FileManager.default.removeItem(at:temporary)}
        try handle.write(contentsOf:data)
        guard fsync(fd)==0 else {throw posix()}
        try handle.close()
        guard Darwin.rename(temporary.path,url.path)==0 else {throw posix()}
        let parent=Darwin.open(directory.path,O_RDONLY|O_NOFOLLOW|O_DIRECTORY)
        if parent>=0 {_ = fsync(parent);_ = Darwin.close(parent)}
        validatedExisting=true
    }
    private func validate(_ state:FleetBridgeState)throws {
        guard state.version==1 else {throw FleetBridgeError.unsupported}
        guard state.configuration.isValid,state.feeds.count<=129 else {throw FleetBridgeError.invalid}
    }
    private func checkDirectory(create:Bool)throws->Bool {
        var info=stat()
        if lstat(directory.path,&info) != 0 {
            guard errno==ENOENT else {throw posix()}
            guard create else {return false}
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            guard lstat(directory.path,&info)==0 else {throw posix()}
        }
        guard info.st_mode & S_IFMT == S_IFDIR,info.st_uid==geteuid(),info.st_mode & 0o077 == 0 else {throw CocoaError(.fileReadNoPermission)}
        return true
    }
    private func checkFile(_ info:stat)throws {
        guard info.st_mode & S_IFMT == S_IFREG,info.st_uid==geteuid(),info.st_mode & 0o077 == 0 else {throw CocoaError(.fileReadNoPermission)}
    }
    private func posix()->POSIXError {POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
}
