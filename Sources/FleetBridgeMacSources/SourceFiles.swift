import Darwin
import FleetBridgeCore
import FleetBridgeMacTransport
import Foundation

struct SourceFiles: Sendable {
    let directory: URL

    static let live = Self(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FleetBridge/Sources", isDirectory: true))

    func write(_ data: Data, named name: String, limit: Int) throws {
        try ServicePrivateFiles.write(data, to: directory.appendingPathComponent(name), maximumBytes: limit)
    }

    func legacySharingOptions() -> SourceSharingOptions? {
        guard let (data, _) = try? read("sharing-settings.json", limit: 128 * 1024,
                                        allowPublicDirectory: true) else { return nil }
        return try? JSONDecoder().decode(SourceSharingOptions.self, from: data)
    }

    static let legacy = Self(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Wokintosh", isDirectory: true))

    func read(_ name: String, limit: Int) throws -> (Data, String)? {
        try read(name, limit: limit, allowPublicDirectory: false)
    }

    private func read(_ name: String, limit: Int, allowPublicDirectory: Bool) throws -> (Data, String)? {
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(parent) }
        var directoryInfo = stat()
        guard fstat(parent, &directoryInfo) == 0 else { throw POSIXError(.EIO) }
        let invalidPermissions: mode_t = allowPublicDirectory ? 0o022 : 0o077
        guard directoryInfo.st_uid == geteuid(), directoryInfo.st_mode & invalidPermissions == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(.EIO) }
        try ServicePrivateFiles.check(info)
        guard info.st_size <= limit else { throw FleetBridgeError.oversized }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw FleetBridgeError.oversized }
        let revision = "\(info.st_ino):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
        return (data, revision)
    }

    func remove(_ name: String) {
        _ = unlink(directory.appendingPathComponent(name).path)
    }
}
