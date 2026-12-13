import Foundation

/// Separate opt-in choices for an existing private phone pairing.
public struct DeviceWidgetPublishing: Codable, Equatable, Sendable {
    public static let maximumHosts = 16

    public var musicHostIDs: [String]
    public var systemHostIDs: [String]
    public var allowMusicControls: Bool

    public init(musicHostIDs: [String] = [], systemHostIDs: [String] = [], allowMusicControls: Bool = false) {
        self.musicHostIDs = musicHostIDs
        self.systemHostIDs = systemHostIDs
        self.allowMusicControls = allowMusicControls
    }

    public var isValid: Bool {
        Self.validHostIDs(musicHostIDs) && Self.validHostIDs(systemHostIDs)
    }

    private enum CodingKeys: String, CodingKey { case musicHostIDs, systemHostIDs, allowMusicControls }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        musicHostIDs = try fields.decodeIfPresent([String].self, forKey: .musicHostIDs) ?? []
        systemHostIDs = try fields.decodeIfPresent([String].self, forKey: .systemHostIDs) ?? []
        allowMusicControls = try fields.decodeIfPresent(Bool.self, forKey: .allowMusicControls) ?? false
    }

    fileprivate static func validHostIDs(_ ids: [String]) -> Bool {
        ids.count <= maximumHosts && Set(ids).count == ids.count && ids.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 180 && $0.rangeOfCharacter(from: .controlCharacters) == nil
        }
    }
}

/// Published device readings never include source configuration or raw snapshots.
public struct DeviceWidgetFeed: Codable, Equatable, Sendable {
    public static let maximumBytes = 1024 * 1024
    public static let maximumDrivesPerHost = 12
    public static let maximumArtworkBytes = 384 * 1024

    public let version: Int
    public let publisherID: UUID
    public let generatedAt: Date
    public let music: [DeviceWidgetMusic]
    public let systems: [DeviceWidgetSystem]

    public init(version: Int = 1, publisherID: UUID, generatedAt: Date,
                music: [DeviceWidgetMusic] = [], systems: [DeviceWidgetSystem] = []) {
        self.version = version
        self.publisherID = publisherID
        self.generatedAt = generatedAt
        self.music = music
        self.systems = systems
    }

    public static func decode(_ data: Data) throws -> DeviceWidgetFeed {
        guard data.count <= maximumBytes else { throw WidgetFeedError.oversized }
        let feed = try JSONDecoder().decode(Self.self, from: data)
        try feed.validate()
        return feed
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw WidgetFeedError.oversized }
        return data
    }

    private func validate() throws {
        guard version == 1 else { throw WidgetFeedError.unsupported }
        guard generatedAt.timeIntervalSinceReferenceDate.isFinite,
              DeviceWidgetPublishing.validHostIDs(music.map(\.hostID)),
              DeviceWidgetPublishing.validHostIDs(systems.map(\.hostID)),
              music.allSatisfy({
                  ($0.observedAt?.timeIntervalSinceReferenceDate.isFinite ?? true) &&
                  ($0.artwork?.count ?? 0) <= SharedMusic.maximumArtworkBytes &&
                  ($0.controlID == nil || ($0.state == .ready && FleetMusicCommand.validControlID($0.controlID))) &&
                  $0.hasValidTiming
              }),
              systems.allSatisfy({
                  ($0.observedAt?.timeIntervalSinceReferenceDate.isFinite ?? true) &&
                  $0.drives.count <= Self.maximumDrivesPerHost &&
                  ($0.cpuPercent == nil || SystemMetricFraction.cpu($0.cpuPercent) != nil)
              }) else { throw WidgetFeedError.invalid }
        guard music.reduce(0, { $0 + ($1.artwork?.count ?? 0) }) <= Self.maximumArtworkBytes else {
            throw WidgetFeedError.oversized
        }
    }
}

public struct DeviceWidgetMusic: Codable, Equatable, Sendable {
    public let hostID: String
    public let name: String
    public let observedAt: Date?
    public let state: RemoteSourceState
    public let title: String
    public let artist: String
    public let album: String
    public let isPlaying: Bool
    public let controlID: String?
    public let artwork: Data?
    /// Playback position and track duration in seconds, measured at observedAt.
    public let position: Double?
    public let duration: Double?

    public init(hostID: String, name: String, observedAt: Date? = nil, state: RemoteSourceState,
                title: String = "", artist: String = "", album: String = "", isPlaying: Bool = false,
                controlID: String? = nil, artwork: Data? = nil, position: Double? = nil, duration: Double? = nil) {
        self.hostID = hostID
        self.name = name
        self.observedAt = observedAt
        self.state = state
        self.title = title
        self.artist = artist
        self.album = album
        self.isPlaying = isPlaying
        self.controlID = controlID
        self.artwork = artwork
        let hasTiming = Self.canShowTiming(state: state, title: title, observedAt: observedAt, position: position, duration: duration)
        self.position = hasTiming ? position : nil
        self.duration = hasTiming ? duration : nil
    }

    fileprivate var hasValidTiming: Bool {
        (position == nil && duration == nil) ||
            Self.canShowTiming(state: state, title: title, observedAt: observedAt, position: position, duration: duration)
    }

    private static func canShowTiming(state: RemoteSourceState, title: String, observedAt: Date?,
                                      position: Double?, duration: Double?) -> Bool {
        guard state == .ready, !title.isEmpty, observedAt != nil, let position, let duration else { return false }
        return duration > 0 && duration <= 604800 && position >= 0 && position <= duration
    }
}

public struct DeviceWidgetSystem: Codable, Equatable, Sendable {
    public let hostID: String
    public let name: String
    public let observedAt: Date?
    public let state: RemoteSourceState
    public let cpuPercent: Double?
    public let memoryUsedBytes: UInt64?
    public let memoryTotalBytes: UInt64?
    public let drives: [DeviceWidgetDrive]

    public init(hostID: String, name: String, observedAt: Date? = nil, state: RemoteSourceState,
                cpuPercent: Double? = nil, memoryUsedBytes: UInt64? = nil, memoryTotalBytes: UInt64? = nil,
                drives: [DeviceWidgetDrive] = []) {
        self.hostID = hostID
        self.name = name
        self.observedAt = observedAt
        self.state = state
        self.cpuPercent = cpuPercent
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.drives = drives
    }
}

public struct DeviceWidgetDrive: Codable, Equatable, Sendable {
    public let name: String
    public let freeBytes: UInt64?
    public let totalBytes: UInt64?

    public init(name: String, freeBytes: UInt64? = nil, totalBytes: UInt64? = nil) {
        self.name = name
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
    }
}

public struct MobileMusicCommand: Codable, Equatable, Sendable {
    public let publisherID: UUID
    public let command: FleetMusicCommand
    public let includeObservation: Bool?

    public init(publisherID: UUID, command: FleetMusicCommand, includeObservation: Bool? = nil) {
        self.publisherID = publisherID
        self.command = command
        self.includeObservation = includeObservation
    }
}
