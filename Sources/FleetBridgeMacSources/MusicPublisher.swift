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

// Keep the final settings check and publication on the same actor as settings edits.
@MainActor
final class MusicPublisher {
    typealias ArtworkLookup = @Sendable (MusicArtworkTrack) async -> Data?

    private struct CatalogCover {
        let identity: MusicTrackIdentity
        let requestID: UUID
        let retryAt: Date
        var data: Data?
    }

    private struct Capability: Equatable {
        let identity: MusicTrackIdentity
        let revision: String
        let id: String
    }

    private let files: SourceFiles
    private let source: any MusicReading
    private var mailbox: MusicMailbox
    private var capability: Capability?
    private let artworkLookup: ArtworkLookup
    private var catalogCover: CatalogCover?
    private var catalogTask: Task<Void, Never>?
    private var nextCatalogLookup = Date.distantPast

    init(files: SourceFiles, source: any MusicReading, artworkLookup: @escaping ArtworkLookup) {
        self.files = files
        self.source = source
        self.mailbox = MusicMailbox(files: files)
        self.artworkLookup = artworkLookup
    }

    convenience init(files: SourceFiles, source: any MusicReading) {
        let http = MusicArtworkHTTPClient()
        self.init(files: files, source: source, artworkLookup: { track in
            let lookup = MusicArtworkLookup { url, limit in try await http.fetch(url, maxBytes: limit) }
            guard let data = try? await lookup.artwork(for: track) else { return nil }
            return AppleMusicSource.thumbnail(data)
        })
    }

    @discardableResult func refresh(startup: MusicStartup) async -> String {
        guard let settings = try? files.settingsSnapshot(), settings.settings.enabled else {
            capability = nil
            discardCatalogArtwork()
            files.clearMusicPublications()
            return "Apple Music is disconnected"
        }
        let read = await source.read()
        guard !Task.isCancelled else { return "Apple Music refresh canceled" }
        guard let latest = try? files.settingsSnapshot(), latest.settings.enabled, latest.revision == settings.revision else {
            capability = nil
            discardCatalogArtwork()
            files.clearMusicPublications()
            return "Apple Music settings changed"
        }

        let now = Date()
        var music: SharedMusic
        switch read {
        case let .ready(info, identity, artwork):
            let image: Data?
            if artwork == nil, let identity, latest.settings.lookupArtwork == true {
                image = catalogArtwork(for: identity, at: now)
            } else {
                discardCatalogArtwork()
                image = artwork
            }
            music = SharedMusic(info: info, available: true, at: now, artwork: image)
            if let identity {
                if capability?.identity != identity || capability?.revision != latest.revision {
                    capability = .init(identity: identity, revision: latest.revision, id: UUID().uuidString.lowercased())
                }
            } else {
                capability = nil
            }
        case let .unavailable(status):
            capability = nil
            discardCatalogArtwork()
            music = SharedMusic(info: NowPlayingInfo(updatedAt: now, status: status), available: false, at: now)
        }
        if !latest.settings.shareMusic { files.remove("music.json") }

        music.controlID = capability?.id
        let localSaved = publish(music, named: "music-local.json", at: now, startup: startup)
        var sharedSaved = true
        if latest.settings.shareMusic {
            if !latest.settings.allowControls { music.controlID = nil }
            sharedSaved = publish(music, named: "music.json", at: now, startup: startup)
        }
        if !localSaved && (!latest.settings.shareMusic || !sharedSaved) { capability = nil }
        return localSaved && sharedSaved ? music.status : "Unable to publish Apple Music for FleetBridge"
    }

    private func publish(_ music: SharedMusic, named name: String, at now: Date, startup: MusicStartup) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let snapshot = SharedSourcesSnapshot(generatedAt: now, music: music, musicStartup: startup)
            try files.write(encoder.encode(snapshot), named: name, limit: 256 * 1024)
            return true
        } catch {
            files.remove(name)
            return false
        }
    }

    func discardCatalogArtwork() {
        catalogTask?.cancel()
        catalogTask = nil
        catalogCover = nil
    }

    private func catalogArtwork(for identity: MusicTrackIdentity, at now: Date) -> Data? {
        if let cover = catalogCover {
            if cover.identity != identity {
                discardCatalogArtwork()
            } else if cover.data != nil || now < cover.retryAt {
                return cover.data
            }
        }
        let track = MusicArtworkTrack(title: identity.title, artist: identity.artist,
                                      album: identity.album, duration: identity.duration)
        guard catalogTask == nil, now >= nextCatalogLookup, MusicArtworkCatalog.searchURL(for: track) != nil else {
            return nil
        }
        nextCatalogLookup = now.addingTimeInterval(3)
        let requestID = UUID()
        catalogCover = CatalogCover(identity: identity, requestID: requestID, retryAt: now.addingTimeInterval(60))
        catalogTask = Task.detached(priority: .utility) { [weak self, artworkLookup] in
            let data = await artworkLookup(track)
            if !Task.isCancelled { await self?.finishCatalogArtwork(data, requestID: requestID) }
        }
        return nil
    }

    private func finishCatalogArtwork(_ data: Data?, requestID: UUID) {
        guard catalogCover?.requestID == requestID else { return }
        catalogCover?.data = data
        catalogTask = nil
    }

    func drainRequests() async {
        for claim in mailbox.claim() {
            let status = await resolve(claim)
            try? mailbox.complete(claim, with: status)
        }
    }

    private func resolve(_ claim: ClaimedMusicRequest) async -> MusicResponseStatus {
        guard let request = claim.request else { return .denied }
        guard let settings = try? files.settingsSnapshot(), settings.settings.permits(request) else {
            return .denied
        }
        guard let capability, capability.id == request.target, capability.revision == settings.revision else {
            return .unavailable
        }
        return await source.perform(request.action, for: capability.identity) { [files] in
            // Re-read on the execution side of the last await, after Music is checked.
            guard let latest = try? files.settingsSnapshot(), latest.settings.permits(request),
                  latest.revision == settings.revision,
                  request.isValid(id: claim.id, now: Date()) else { return .denied }
            return nil
        }
    }
}
