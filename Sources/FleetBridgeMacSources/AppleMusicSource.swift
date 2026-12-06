import AppKit
import Carbon
import FleetBridgeCore
import ImageIO
import UniformTypeIdentifiers

private enum MusicAccess: Error {
    case notRunning, needsConsent, denied, event(OSStatus)

    var message: String {
        switch self {
        case .notRunning: return "Open Apple Music to share Now Playing"
        case .needsConsent: return "Connect Apple Music in FleetBridge Sources to allow access"
        case .denied: return "Allow FleetBridge Sources to control Music in System Settings → Privacy & Security → Automation"
        case .event: return "Apple Music is unavailable"
        }
    }

    static func check(_ status: OSStatus) throws {
        switch status {
        case noErr: return
        case OSStatus(errAEEventWouldRequireUserConsent): throw MusicAccess.needsConsent
        case OSStatus(errAEEventNotPermitted): throw MusicAccess.denied
        case OSStatus(procNotFound): throw MusicAccess.notRunning
        default: throw MusicAccess.event(status)
        }
    }
}

/// Reuses the Music scripting dictionary's player properties directly. Addressing an existing PID
/// lets background polls avoid opening Music, and every event explicitly suppresses consent prompts.
actor AppleMusicSource: MusicReading {
    private struct Metadata {
        let info: NowPlayingInfo
        let identity: MusicTrackIdentity?
        let track: NSAppleEventDescriptor?
    }

    private var artworkIdentity: MusicTrackIdentity?
    private var artwork: Data?
    private var artworkRetryAfter = Date.distantPast

    func connect() -> String? {
        do {
            let target = try target()
            try MusicAccess.check(AEDeterminePermissionToAutomateTarget(
                target.aeDesc, OSType(typeWildCard), OSType(typeWildCard), true))
            return nil
        } catch {
            return (error as? MusicAccess)?.message ?? "Apple Music is unavailable"
        }
    }

    func read() -> MusicReadingResult {
        do {
            let target = try target()
            let metadata = try readMetadata(from: target, includePosition: true)
            let data = readArtwork(for: metadata, from: target)
            return .ready(metadata.info, identity: metadata.identity, artwork: data)
        } catch {
            artworkIdentity = nil
            artwork = nil
            return .unavailable((error as? MusicAccess)?.message ?? "Apple Music is unavailable")
        }
    }

    func perform(_ action: MusicAction, for identity: MusicTrackIdentity,
                 authorized: @Sendable () -> MusicResponseStatus?) -> MusicResponseStatus {
        do {
            let target = try target()
            guard try readMetadata(from: target, includePosition: false).identity == identity else { return .unavailable }
            if let rejection = authorized() { return rejection }
            let eventID: String
            switch action {
            case .play: eventID = "Play"
            case .pause: eventID = "Paus"
            case .next: eventID = "Next"
            case .previous: eventID = "Prev"
            }
            _ = try send(to: target, eventClass: code("hook"), eventID: code(eventID))
            return .ok
        } catch MusicAccess.denied {
            return .denied
        } catch MusicAccess.needsConsent {
            return .denied
        } catch MusicAccess.notRunning {
            return .unavailable
        } catch {
            return .error
        }
    }

    private func target() throws -> NSAppleEventDescriptor {
        guard let music = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").first,
              !music.isTerminated else { throw MusicAccess.notRunning }
        return NSAppleEventDescriptor(processIdentifier: music.processIdentifier)
    }

    private func readMetadata(from target: NSAppleEventDescriptor, includePosition: Bool) throws -> Metadata {
        let state = try get("pPlS", from: target)?.enumCodeValue
        guard state != nil, state != code("kPSS"),
              let track = try get("pTrk", from: target), track.descriptorType == typeObjectSpecifier else {
            return Metadata(info: .init(status: "No current track"), identity: nil, track: nil)
        }
        func text(_ property: String) -> String {
            guard let value = try? get(property, from: target, in: track),
                  AEGetDescDataSize(value.aeDesc) <= 64 * 1024 else { return "" }
            return value.stringValue ?? ""
        }
        let title = text("pnam")
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Metadata(info: .init(status: "No current track"), identity: nil, track: nil)
        }
        let playing = state == code("kPSP")
        let duration = try? get("pDur", from: target, in: track)?.doubleValue
        let position = includePosition ? try? get("pPos", from: target)?.doubleValue : nil
        let safeDuration = duration.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 0
        let safePosition = position.flatMap { $0.isFinite ? min(safeDuration, max(0, $0)) : nil } ?? 0
        let info = NowPlayingInfo(title: title, artist: text("pArt"), album: text("pAlb"),
                                  isPlaying: playing, position: safePosition, duration: safeDuration,
                                  status: playing ? "Playing" : "Paused")
        return Metadata(info: info, identity: MusicTrackIdentity(persistentID: text("pPIS"), info: info), track: track)
    }

    private func readArtwork(for metadata: Metadata, from target: NSAppleEventDescriptor) -> Data? {
        guard let identity = metadata.identity, let track = metadata.track else {
            artworkIdentity = nil
            artwork = nil
            return nil
        }
        if artworkIdentity == identity, artwork != nil || Date() < artworkRetryAfter { return artwork }
        artworkIdentity = identity
        artwork = nil
        artworkRetryAfter = Date().addingTimeInterval(30)
        guard let first = try? specifier(desired: code("cArt"), container: track, form: OSType(formAbsolutePosition),
                                         key: NSAppleEventDescriptor(int32: 1)),
              let raw = try? get("pRaw", from: target, in: first),
              AEGetDescDataSize(raw.aeDesc) <= 16 * 1024 * 1024 else { return nil }
        artwork = Self.thumbnail(raw.data)
        return artwork
    }

    static func thumbnail(_ data: Data) -> Data? {
        guard !data.isEmpty, data.count <= 16 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0, width.doubleValue * height.doubleValue <= 16 * 1024 * 1024 else { return nil }
        for edge in [320, 160] {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                          kCGImageSourceCreateThumbnailWithTransform: true,
                                          kCGImageSourceThumbnailMaxPixelSize: edge]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= SharedMusic.maximumArtworkBytes { return output as Data }
        }
        return nil
    }

    private func get(_ name: String, from target: NSAppleEventDescriptor,
                     in container: NSAppleEventDescriptor = .null()) throws -> NSAppleEventDescriptor? {
        let property = try specifier(desired: OSType(cProperty), container: container, form: OSType(formPropertyID),
                                     key: NSAppleEventDescriptor(typeCode: code(name)))
        return try send(to: target, eventClass: OSType(kAECoreSuite), eventID: OSType(kAEGetData), parameter: property)
    }

    private func specifier(desired: OSType, container: NSAppleEventDescriptor, form: OSType,
                           key: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        try withExtendedLifetime((container, key)) {
            guard var containerDesc = container.aeDesc?.pointee, var keyDesc = key.aeDesc?.pointee else {
                throw MusicAccess.event(OSStatus(errAEWrongDataType))
            }
            var result = AEDesc()
            try MusicAccess.check(OSStatus(CreateObjSpecifier(desired, &containerDesc, form, &keyDesc, false, &result)))
            return NSAppleEventDescriptor(aeDescNoCopy: &result)
        }
    }

    private func send(to target: NSAppleEventDescriptor, eventClass: OSType, eventID: OSType,
                      parameter: NSAppleEventDescriptor? = nil) throws -> NSAppleEventDescriptor? {
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let parameter { event.setParam(parameter, forKeyword: OSType(keyDirectObject)) }
        var reply = AppleEvent()
        try MusicAccess.check(AESendMessage(event.aeDesc, &reply,
                                            AESendMode(kAEWaitReply | kAENeverInteract | kAEDoNotPromptForUserConsent), 45))
        let response = NSAppleEventDescriptor(aeDescNoCopy: &reply)
        if let status = response.paramDescriptor(forKeyword: OSType(keyErrorNumber))?.int32Value {
            try MusicAccess.check(status)
        }
        return response.paramDescriptor(forKeyword: OSType(keyDirectObject))
    }

    private func code(_ value: String) -> OSType {
        value.utf8.reduce(0) { ($0 << 8) | OSType($1) }
    }
}
