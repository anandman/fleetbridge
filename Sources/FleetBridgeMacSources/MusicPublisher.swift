import FleetBridgeCore
import Foundation

struct MusicTrackIdentity: Equatable, Sendable {
    let persistentID: String
    let title: String
    let artist: String
    let album: String
    let duration: Double

    init(persistentID: String, info: NowPlayingInfo) {
        self.persistentID = persistentID
        title = info.title
        artist = info.artist
        album = info.album
        duration = info.duration
    }
}

enum MusicReadingResult: Sendable {
    case ready(NowPlayingInfo, identity: MusicTrackIdentity?, artwork: Data?)
    case unavailable(String)
}

protocol MusicReading: Sendable {
    func read() async -> MusicReadingResult
    func perform(_ action: MusicAction, for identity: MusicTrackIdentity,
                 authorized: @Sendable () -> MusicResponseStatus?) async -> MusicResponseStatus
}

actor MusicPublisher {
    private struct Capability: Equatable {
        let identity: MusicTrackIdentity
        let revision: String
        let id: String
    }

    private let files: MusicFiles
    private let source: any MusicReading
    private var mailbox: MusicMailbox
    private var capability: Capability?

    init(files: MusicFiles, source: any MusicReading) {
        self.files = files
        self.source = source
        self.mailbox = MusicMailbox(files: files)
    }

    @discardableResult func refresh(startup: MusicStartup) async -> String {
        guard let settings = try? files.settingsSnapshot(), settings.settings.enabled else {
            capability = nil
            files.remove("music.json")
            return "Apple Music sharing is off"
        }
        let read = await source.read()
        guard let latest = try? files.settingsSnapshot(), latest.settings.enabled, latest.revision == settings.revision else {
            capability = nil
            files.remove("music.json")
            return "Apple Music sharing settings changed"
        }

        let now = Date()
        var music: SharedMusic
        switch read {
        case let .ready(info, identity, artwork):
            music = SharedMusic(info: info, available: true, at: now, artwork: artwork)
            if let identity, latest.settings.allowControls {
                if capability?.identity != identity || capability?.revision != latest.revision {
                    capability = .init(identity: identity, revision: latest.revision, id: UUID().uuidString.lowercased())
                }
            } else {
                capability = nil
            }
        case let .unavailable(status):
            capability = nil
            music = SharedMusic(info: NowPlayingInfo(updatedAt: now, status: status), available: false, at: now)
        }
        music.controlID = capability?.id
        let snapshot = SharedSourcesSnapshot(generatedAt: now, music: music, musicStartup: startup)
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try files.write(encoder.encode(snapshot), named: "music.json", limit: 256 * 1024)
        } catch {
            capability = nil
            files.remove("music.json")
            return "Unable to publish Apple Music to the collector"
        }
        return music.status
    }

    func drainRequests() async {
        for claim in mailbox.claim() {
            let status = await resolve(claim)
            try? mailbox.complete(claim, with: status)
        }
    }

    private func resolve(_ claim: ClaimedMusicRequest) async -> MusicResponseStatus {
        guard let request = claim.request else { return .denied }
        guard let settings = try? files.settingsSnapshot(), settings.settings.enabled, settings.settings.allowControls else {
            return .denied
        }
        guard let capability, capability.id == request.target, capability.revision == settings.revision else {
            return .unavailable
        }
        return await source.perform(request.action, for: capability.identity) { [files] in
            // Re-read on the execution side of the last await, after Music is checked.
            guard let latest = try? files.settingsSnapshot(), latest.settings.enabled,
                  latest.settings.allowControls, latest.revision == settings.revision,
                  request.isValid(id: claim.id, now: Date()) else { return .denied }
            return nil
        }
    }
}
