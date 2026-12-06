import Foundation
import FleetBridgeCore

enum FleetMusicRouting {
    static func feeds(in state: FleetBridgeState) -> [String: FeedStatus] {
        let enabled = Set(state.configuration.machines.filter(\.enabled).map { $0.id.uuidString }).union(["local"])
        return state.feeds.filter { enabled.contains($0.key) }
    }

    static func listing(in state: FleetBridgeState, at now: Date, sharedOnly: Bool = false) -> [FleetMusicSource] {
        let active = feeds(in: state)
        let sources = active.values.compactMap { $0.snapshot?.host.id }
        return Set(sources).compactMap { hostID in
            let matching = active.filter { $0.value.snapshot?.host.id == hostID }
            guard matching.count == 1, let (key, feed) = matching.first,
                  let sources = feed.snapshot?.sharedSources, sources.music != nil else { return nil }
            var presentation = NativeSourcePresentation.music(hostID: hostID, feeds: matching, at: now)
            if sharedOnly && key == "local" {
                guard let sharing = sources.musicSharing, sharing != .off else { return nil }
                if sharing != .controls { presentation.controlID = nil }
            }
            return FleetMusicSource(hostID: hostID, presentation: presentation)
        }.sorted { ($0.name.lowercased(), $0.hostID) < ($1.name.lowercased(), $1.hostID) }
    }

    static func target(for command: FleetMusicCommand, in state: FleetBridgeState, at now: Date, sharedOnly: Bool = false) throws -> String {
        guard command.isValid else { throw FleetMusicError.invalid }
        let matching = feeds(in: state).filter { $0.value.snapshot?.host.id == command.hostID }
        guard matching.count == 1, let (key, feed) = matching.first else { throw FleetMusicError.changed }
        if sharedOnly && key == "local" && feed.snapshot?.sharedSources?.musicSharing != .controls {
            throw FleetMusicError.disabled
        }
        let presentation = NativeSourcePresentation.music(hostID: command.hostID, feeds: matching, at: now)
        guard presentation.source?.state == .ready else { throw FleetMusicError.changed }
        guard presentation.allowsPlayback else { throw FleetMusicError.disabled }
        guard presentation.controlID == command.controlID else { throw FleetMusicError.changed }
        return key
    }
}
