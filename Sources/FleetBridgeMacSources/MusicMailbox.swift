import Darwin
import FleetBridgeCore
import FleetBridgeMacTransport
import Foundation

struct MusicSettings: Codable, Equatable {
    var enabled: Bool
    var allowControls: Bool
    var shareMusic: Bool
    var lookupArtwork: Bool?

    init(enabled: Bool, allowControls: Bool, shareMusic: Bool = true, lookupArtwork: Bool? = nil) {
        self.enabled = enabled
        self.allowControls = allowControls
        self.shareMusic = shareMusic
        self.lookupArtwork = lookupArtwork
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        allowControls = try values.decode(Bool.self, forKey: .allowControls)
        shareMusic = values.contains(.shareMusic) ? try values.decode(Bool.self, forKey: .shareMusic) : true
        lookupArtwork = try values.decodeIfPresent(Bool.self, forKey: .lookupArtwork)
    }

    static func connecting(previous: Self?, legacyFiles: SourceFiles, legacyArtworkChoice: Bool? = nil) -> Self {
        var settings = previous ?? .init(enabled: true, allowControls: false,
                                        shareMusic: legacyFiles.legacySharingOptions()?.shareMusic ?? false)
        settings.enabled = true
        settings.lookupArtwork = settings.lookupArtwork ?? legacyArtworkChoice
        return settings
    }

    func permits(_ request: MusicRequest) -> Bool {
        enabled && (request.local == true || (shareMusic && allowControls))
    }
}

extension SourceFiles {
    func settings() throws -> MusicSettings? { try settingsSnapshot()?.settings }

    func settingsSnapshot() throws -> (settings: MusicSettings, revision: String)? {
        guard let (data, revision) = try read("music-settings.json", limit: 1024) else { return nil }
        return (try JSONDecoder().decode(MusicSettings.self, from: data), revision)
    }

    func save(_ settings: MusicSettings) throws {
        var settings = settings
        if !settings.enabled { settings.allowControls = false }
        // Older collectors understand music.json without reading sharing or control consent.
        clearMusicPublications()
        try write(JSONEncoder().encode(settings), named: "music-settings.json", limit: 1024)
    }

    func clearMusicPublications() {
        remove("music.json")
        remove("music-local.json")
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
    let local: Bool?
    let includeObservation: Bool?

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
    let files: SourceFiles
    private var seen: [String: Date] = [:]

    init(files: SourceFiles) { self.files = files }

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

    func complete(_ claim: ClaimedMusicRequest, with status: MusicResponseStatus, reading: SharedMusic? = nil) throws {
        struct Response: Encodable {
            var version = 1
            let id: String
            let status: MusicResponseStatus
            let music: SharedMusic?
        }
        defer { files.remove(claim.id + ".processing") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .musicTimestamp
        let response = try encoder.encode(Response(id: claim.id, status: status, music: reading))
        try files.write(response, named: claim.id + ".response", limit: 16 * 1024)
    }
}
