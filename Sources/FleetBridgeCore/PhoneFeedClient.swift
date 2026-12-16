import Foundation

public enum PhoneFetchError:Error,Equatable,LocalizedError {
    case unauthorized,unavailable,oversized,invalidResponse
    public var errorDescription:String? {
        switch self {
        case .unauthorized:return "Pair this iPhone again to restore access."
        case .unavailable:return "The publishing Mac could not be reached."
        case .oversized:return "The publishing Mac sent too much data."
        case .invalidResponse:return "The publishing Mac sent an unreadable response."
        }
    }
}

public final class PhoneFeedClient:@unchecked Sendable {
    private static let defaultTransport = BoundedHTTPTransport(configuration: .ephemeral,
                                                                requestTimeout: 15, resourceTimeout: 20)
    private let transport: BoundedHTTPTransport

    public init(configuration: URLSessionConfiguration? = nil) {
        transport = configuration.map {
            BoundedHTTPTransport(configuration: $0, requestTimeout: 15, resourceTimeout: 20)
        } ?? Self.defaultTransport
    }
    public func fetch(_ pairing:PhonePairing)async throws->PublishedWidgetFeed {
        var request=URLRequest(url:pairing.endpointURL)
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        return try PublishedWidgetFeed.decode(await send(request,kind:.legacyRead))
    }
    public func perform(_ command:AgentControlCommand,pairing:PhonePairing)async throws->PublishedWidgetFeed {
        var request=URLRequest(url:pairing.endpointURL.deletingLastPathComponent().appendingPathComponent("agent-actions"))
        request.httpMethod="POST";request.httpBody=try command.encoded()
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        return try PublishedWidgetFeed.decode(await send(request,kind:.agentControl))
    }
    public func updateNotifications(_ registration:AgentNotificationRegistration,pairing:PhonePairing)async throws->AgentNotificationReceipt {
        var request=URLRequest(url:pairing.endpointURL.deletingLastPathComponent().appendingPathComponent("notifications"))
        request.httpMethod="POST"
        request.httpBody=try JSONEncoder().encode(registration)
        request.setValue("Bearer "+pairing.token,forHTTPHeaderField:"Authorization")
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue("no-store",forHTTPHeaderField:"Cache-Control")
        let data=try await send(request,kind:.legacyRead,maximumBytes:AgentNotificationRegistration.maximumBytes)
        return try JSONDecoder().decode(AgentNotificationReceipt.self,from:data)
    }
    public func registerWidgetRefresh(_ registration: WidgetRefreshRegistration,
                                      pairing: PhonePairing) async throws -> WidgetRefreshReceipt {
        guard registration.isValid else { throw FleetBridgeError.invalid }
        var request = deviceRequest("widget-refresh", pairing: pairing)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(registration)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .widgetRefresh, maximumBytes: WidgetRefreshRegistration.maximumBytes)
        return try JSONDecoder().decode(WidgetRefreshReceipt.self, from: data)
    }

    public func rexTab(for route: PhoneRoute, pairing: PhonePairing) async throws -> RexTabLink? {
        guard route.isValid else { return nil }
        var request = deviceRequest("rex-tab", pairing: pairing)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.httpBody = try JSONEncoder().encode(route)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .deviceWidgets, maximumBytes: 512)
        let link = try JSONDecoder().decode(RexTabLink?.self, from: data)
        return link?.url != nil ? link : nil
    }

    public func fetchUsage(_ pairing: PhonePairing) async throws -> UsageFeed {
        let data = try await send(deviceRequest("usage", pairing: pairing), kind: .versionedFeed,
                                  maximumBytes: UsageFeed.maximumBytes)
        return try UsageFeed.decode(data)
    }

    public func fetchGiteaIssues(_ pairing: PhonePairing) async throws -> GiteaIssueFeed {
        let data = try await send(deviceRequest("gitea-issues", pairing: pairing), kind: .versionedFeed,
                                  maximumBytes: GiteaIssueFeed.maximumBytes)
        return try GiteaIssueFeed.decode(data)
    }

    public func fetchDeviceWidgets(_ pairing: PhonePairing) async throws -> DeviceWidgetFeed {
        let request = deviceRequest("device-widgets", pairing: pairing)
        return try DeviceWidgetFeed.decode(await send(request, kind: .deviceWidgets, maximumBytes: DeviceWidgetFeed.maximumBytes))
    }

    @discardableResult
    public func performMusic(_ command: MobileMusicCommand, pairing: PhonePairing) async throws -> DeviceWidgetFeed? {
        guard command.command.isValid else { throw FleetMusicError.invalid }
        var request = deviceRequest("music-actions", pairing: pairing)
        request.httpMethod = "POST"
        let optedIn = MobileMusicCommand(publisherID: command.publisherID, command: command.command, includeObservation: true)
        request.httpBody = try JSONEncoder().encode(optedIn)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request, kind: .musicControl, maximumBytes: DeviceWidgetFeed.maximumBytes)
        if let receipt = try? JSONDecoder().decode([String: String].self, from: data), receipt["status"] == "ok" {
            return nil
        }
        guard let feed = try? DeviceWidgetFeed.decode(data), feed.publisherID == command.publisherID, feed.systems.isEmpty,
              feed.music.map(\.hostID) == [command.command.hostID] else { throw FleetMusicError.unconfirmed }
        return feed
    }

    private func deviceRequest(_ path: String, pairing: PhonePairing) -> URLRequest {
        var request = URLRequest(url: pairing.endpointURL.deletingLastPathComponent().appendingPathComponent(path))
        request.setValue("Bearer " + pairing.token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func send(_ request:URLRequest,kind:PhoneRequestKind,maximumBytes:Int=PublishedWidgetFeed.maximumBytes)async throws->Data {
        try await transport.send(request, limits: .init(maximumBytes: maximumBytes,
            invalid: PhoneFetchError.invalidResponse, oversized: PhoneFetchError.oversized,
            rejection: { kind.rejection(status: $0) }))
    }
}

private enum PhoneRequestKind {
    case legacyRead, agentControl, deviceWidgets, musicControl, widgetRefresh, versionedFeed

    func rejection(status: Int) -> Error {
        if status == 401 { return PhoneFetchError.unauthorized }
        switch self {
        case .legacyRead:
            return status == 403 ? PhoneFetchError.unauthorized : PhoneFetchError.unavailable
        case .agentControl:
            if [403, 405].contains(status) { return AgentControlError.disabled }
            if status == 409 { return AgentControlError.conflict }
            return PhoneFetchError.unavailable
        case .widgetRefresh:
            if status == 404 { return FleetBridgeError.unsupported }
            if status == 409 { return FleetBridgeError.conflict }
            return PhoneFetchError.unavailable
        case .versionedFeed:
            return status == 404 ? FleetBridgeError.unsupported : PhoneFetchError.unavailable
        case .deviceWidgets:
            return PhoneFetchError.unavailable
        case .musicControl:
            switch status {
            case 400: return FleetMusicError.invalid
            case 403, 404, 405: return FleetMusicError.disabled
            case 409: return FleetMusicError.changed
            case 429: return FleetMusicError.busy
            default: return FleetMusicError.unconfirmed
            }
        }
    }
}
