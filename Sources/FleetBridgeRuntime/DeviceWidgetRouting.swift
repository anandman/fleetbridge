import Foundation
import Network
import FleetBridgeCore

enum MobileMusicAccessError: Error { case unauthorized }

enum DeviceWidgetRouting {
    static func feed(in state: FleetBridgeState, at now: Date) throws -> DeviceWidgetFeed {
        let publishing = state.configuration.publishing
        guard publishing.enabled else { throw FleetBridgeError.unavailable }
        let options = publishing.deviceWidgets ?? DeviceWidgetPublishing()
        guard options.isValid else { throw FleetBridgeError.invalid }

        let active = FleetMusicRouting.feeds(in: state)
        let feedsByHost = Dictionary(grouping: active.values) { $0.snapshot?.host.id }
        let musicByHost = Dictionary(uniqueKeysWithValues: FleetMusicRouting.listing(in: state, at: now, sharedOnly: true)
            .map { ($0.hostID, $0) })
        var artworkRemaining = DeviceWidgetFeed.maximumArtworkBytes
        let music = options.musicHostIDs.compactMap { hostID -> DeviceWidgetMusic? in
            guard let source = musicByHost[hostID], let feed = feedsByHost[hostID]?.first else { return nil }
            var artwork: Data?
            if source.state == .ready,
               let image = feed.snapshot?.sharedSources?.music?.artworkBase64,
               image.count <= SharedMusic.maximumArtworkBytes, image.count <= artworkRemaining {
                artwork = image
                artworkRemaining -= image.count
            }
            return DeviceWidgetMusic(hostID: source.hostID, name: machineName(feed), observedAt: source.updatedAt,
                                     state: source.state, title: text(source.title, maxBytes: 384), artist: text(source.artist, maxBytes: 384),
                                     album: text(source.album, maxBytes: 384), isPlaying: source.isPlaying,
                                     controlID: options.allowMusicControls ? source.controlID : nil, artwork: artwork,
                                     position: source.position, duration: source.duration)
        }
        let systems = options.systemHostIDs.compactMap { hostID -> DeviceWidgetSystem? in
            guard let matches = feedsByHost[hostID], matches.count == 1,
                  let feed = matches.first, let snapshot = feed.snapshot else { return nil }
            return system(feed, snapshot: snapshot, at: now)
        }
        return DeviceWidgetFeed(publisherID: publishing.publisherID, generatedAt: now, music: music, systems: systems)
    }

    static func authorize(_ request: MobileMusicCommand, in state: FleetBridgeState) throws {
        let publishing = state.configuration.publishing
        guard publishing.publisherID == request.publisherID else { throw FleetMusicError.changed }
        guard publishing.enabled, let options = publishing.deviceWidgets, options.isValid,
              options.allowMusicControls, options.musicHostIDs.contains(request.command.hostID) else {
            throw FleetMusicError.disabled
        }
    }

    private static func system(_ feed: FeedStatus, snapshot: Snapshot, at now: Date) -> DeviceWidgetSystem {
        let reading = snapshot.system
        let observedAt = snapshot.generatedAt.timeIntervalSinceReferenceDate.isFinite ? snapshot.generatedAt : nil
        let age = observedAt.map { now.timeIntervalSince($0) } ?? .infinity
        let sourceState: RemoteSourceState
        if !feed.connected { sourceState = .offline }
        else if !(-30...NativeSourcePresentation.freshnessInterval).contains(age) { sourceState = .stale }
        else { sourceState = .ready }

        let cpuPercent = SystemMetricFraction.cpu(reading.cpuPercent) == nil ? nil : reading.cpuPercent
        return DeviceWidgetSystem(hostID: snapshot.host.id, name: machineName(feed), observedAt: observedAt,
                                  state: sourceState, cpuPercent: cpuPercent, memoryUsedBytes: reading.memoryUsedBytes,
                                  memoryTotalBytes: reading.memoryTotalBytes, drives: drives(reading, platform: snapshot.host.platform))
    }

    private static func drives(_ reading: SystemReading, platform: String) -> [DeviceWidgetDrive] {
        let source = reading.drives ?? []
        if source.isEmpty, reading.diskFreeBytes != nil || reading.diskTotalBytes != nil {
            return [DeviceWidgetDrive(name: "Startup disk", freeBytes: reading.diskFreeBytes, totalBytes: reading.diskTotalBytes)]
        }
        let startup = source.first { $0.id == "/" && $0.mountPoint == "/" }
        let recoveryMount = "/Volumes/Recovery"
        let volumes = source.filter { drive in
            // Older collectors lack APFS roles. Require the macOS Recovery
            // mount signature and matching startup space before suppressing it.
            guard platform == "macos", drive.id == recoveryMount, drive.mountPoint == recoveryMount, drive.name == "Recovery",
                  let total = startup?.totalBytes, let free = startup?.freeBytes, total > 0, free <= total else { return true }
            return drive.totalBytes != total || drive.freeBytes != free
        }
        let ordered = volumes.filter(SystemDrivePresentation.isStartup) + volumes.filter { !SystemDrivePresentation.isStartup($0) }
        return ordered.prefix(DeviceWidgetFeed.maximumDrivesPerHost).map { drive in
            let label = SystemDrivePresentation.label(for: drive)
            let safeLabel = label.isEmpty || label.contains("/") || label.contains("\\") ? "Drive" : text(label, maxBytes: 120)
            return DeviceWidgetDrive(name: safeLabel, freeBytes: drive.freeBytes, totalBytes: drive.totalBytes)
        }
    }

    private static func machineName(_ feed: FeedStatus) -> String {
        // Older machine settings may use the SSH destination as their display name.
        for name in [feed.displayName, feed.snapshot?.host.name ?? ""] {
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let address = label.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard !label.isEmpty, !label.contains("@"), !label.contains("/"), !label.contains("\\"),
                  IPv4Address(address) == nil, IPv6Address(address) == nil else { continue }
            return text(label, maxBytes: 180)
        }
        return "Selected machine"
    }

    private static func text(_ value: String, maxBytes: Int) -> String {
        var result = String.UnicodeScalarView()
        var count = 0
        for scalar in value.unicodeScalars {
            count += scalar.utf8.count
            guard count <= maxBytes else { break }
            result.append(CharacterSet.controlCharacters.contains(scalar) ? " " : scalar)
        }
        return String(result)
    }
}
