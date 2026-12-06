import Foundation

public enum MusicStartup: String, Codable, Sendable {
    case atLogin, manual, approvalRequired, unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = (try? container.decode(String.self)).flatMap(Self.init(rawValue:)) ?? .unknown
    }
}

public enum MusicSharing: String, Codable, Sendable {
    case off, readOnly, controls

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = (try? container.decode(String.self)).flatMap(Self.init(rawValue:)) ?? .off
    }
}

public enum NowPlayingAction: String, Codable, CaseIterable, Sendable {
    case play, pause, next, previous
}

public struct FleetMusicCommand: Codable, Equatable, Sendable {
    public var hostID: String
    public var controlID: String
    public var action: NowPlayingAction

    public init(hostID: String, controlID: String, action: NowPlayingAction) {
        self.hostID = hostID
        self.controlID = controlID
        self.action = action
    }

    public static func validControlID(_ value: String?) -> Bool {
        guard let value, let id = UUID(uuidString: value) else { return false }
        return value == id.uuidString.lowercased()
    }

    public var isValid: Bool {
        !hostID.isEmpty && hostID.utf8.count <= 180 &&
            hostID.rangeOfCharacter(from: .controlCharacters) == nil && Self.validControlID(controlID)
    }
}

public enum FleetMusicError: LocalizedError {
    case invalid, changed, disabled, busy, unconfirmed

    public var errorDescription: String? {
        switch self {
        case .invalid: return "The playback command was invalid."
        case .changed: return "The playback source changed. Refresh and try again."
        case .disabled: return "Playback control is off on the source machine."
        case .busy: return "Another playback command is in progress."
        case .unconfirmed: return "The source could not confirm playback."
        }
    }
}

public struct FleetMusicSource: Codable, Equatable, Sendable {
    public let hostID: String
    public let name: String
    public let state: RemoteSourceState
    public let updatedAt: Date?
    public let title: String
    public let artist: String
    public let album: String
    public let isPlaying: Bool
    public let position: Double
    public let duration: Double
    public let controlID: String?

    public init(hostID: String, presentation: MusicSourcePresentation) {
        self.hostID = hostID
        name = presentation.source?.name ?? "This Mac"
        state = presentation.source?.state ?? .ready
        updatedAt = presentation.source?.updatedAt
        title = presentation.info.title
        artist = presentation.info.artist
        album = presentation.info.album
        isPlaying = presentation.info.isPlaying
        position = presentation.info.position
        duration = presentation.info.duration
        controlID = presentation.allowsPlayback ? presentation.controlID : nil
    }
}
