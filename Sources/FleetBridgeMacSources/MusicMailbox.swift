import Darwin
import FleetBridgeCore
import FleetBridgeMacTransport
import Foundation

struct MusicSettings: Codable, Equatable {
    var enabled: Bool
    var allowControls: Bool
}

struct MusicFiles: Sendable {
    let directory: URL

    static let live = Self(directory: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FleetBridge/Sources", isDirectory: true))

    func settings() throws -> MusicSettings? { try settingsSnapshot()?.settings }

    func settingsSnapshot() throws -> (settings: MusicSettings, revision: String)? {
        guard let (data, revision) = try read("music-settings.json", limit: 1024) else { return nil }
        return (try JSONDecoder().decode(MusicSettings.self, from: data), revision)
    }

    func save(_ settings: MusicSettings) throws {
        var settings = settings
        if !settings.enabled { settings.allowControls = false }
        try write(JSONEncoder().encode(settings), named: "music-settings.json", limit: 1024)
    }

    func write(_ data: Data, named name: String, limit: Int) throws {
        try ServicePrivateFiles.write(data, to: directory.appendingPathComponent(name), maximumBytes: limit)
    }

    func read(_ name: String, limit: Int) throws -> (Data, String)? {
        try ServicePrivateFiles.prepareDirectory(directory)
        let fd = Darwin.open(directory.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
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

enum MusicAction: String, Decodable, Sendable { case play, pause, next, previous }
enum MusicResponseStatus: String, Encodable, Sendable { case ok, denied, unavailable, error }

struct MusicRequest: Decodable, Sendable {
    let version: Int
    let id: String
    let target: String
    let action: MusicAction
    let expiresAt: TimeInterval

    static func isUUID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    func isValid(id: String, now: Date) -> Bool {
        version == 1 && self.id == id && Self.isUUID(target) &&
            now.timeIntervalSince1970 < expiresAt && expiresAt <= now.timeIntervalSince1970 + 30
    }
}

struct ClaimedMusicRequest: Sendable {
    let id: String
    let request: MusicRequest?
}

/// The helper owns this mailbox under its process lock. The collector only creates requests and consumes responses.
struct MusicMailbox {
    let files: MusicFiles
    private var seen: [String: Date] = [:]

    init(files: MusicFiles) { self.files = files }

    mutating func claim(now: Date = Date()) -> [ClaimedMusicRequest] {
        guard (try? ServicePrivateFiles.prepareDirectory(files.directory)) != nil,
              let directory = opendir(files.directory.path) else { return [] }
        defer { closedir(directory) }
        seen = seen.filter { $0.value > now }
        var claimed: [ClaimedMusicRequest] = []
        for _ in 0..<512 {
            guard claimed.count < 4, let entry = readdir(directory) else { break }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(cString: $0)
                }
            }
            guard let suffix = name.split(separator: ".").last, let dot = name.lastIndex(of: ".") else { continue }
            let id = String(name[..<dot])
            guard MusicRequest.isUUID(id) else { continue }
            let url = files.directory.appendingPathComponent(name)
            if suffix == "response" || suffix == "processing" {
                var info = stat()
                if lstat(url.path, &info) == 0, now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 120 {
                    files.remove(name)
                }
                continue
            }
            guard suffix == "request" else { continue }
            let processingName = id + ".processing"
            let processing = files.directory.appendingPathComponent(processingName)
            // The exclusive rename never replaces a prior claim left by an interrupted operation.
            guard renamex_np(url.path, processing.path, UInt32(RENAME_EXCL)) == 0 else { continue }
            if seen[id] != nil {
                files.remove(processingName)
                continue
            }
            seen[id] = now.addingTimeInterval(30)
            let request = (try? files.read(processingName, limit: 2048)).flatMap {
                try? JSONDecoder().decode(MusicRequest.self, from: $0.0)
            }
            claimed.append(.init(id: id, request: request.flatMap { $0.isValid(id: id, now: now) ? $0 : nil }))
        }
        return claimed
    }

    func complete(_ claim: ClaimedMusicRequest, with status: MusicResponseStatus) throws {
        struct Response: Encodable {
            var version = 1
            let id: String
            let status: MusicResponseStatus
        }
        defer { files.remove(claim.id + ".processing") }
        let response = try JSONEncoder().encode(Response(id: claim.id, status: status))
        try files.write(response, named: claim.id + ".response", limit: 1024)
    }
}
