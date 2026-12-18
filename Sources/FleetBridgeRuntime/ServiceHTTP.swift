import Foundation
import FleetBridgeCore

public struct ServiceHTTPError:Error {public let status:Int;public let message:String}

public struct ServiceHTTPRequest:Sendable {
    public let method:String
    public let path:String
    public let headers:[String:String]
    public let body:Data
    let supportsKeepAlive: Bool

    init(method: String, path: String, headers: [String: String], body: Data, supportsKeepAlive: Bool = false) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.supportsKeepAlive = supportsKeepAlive
    }
    var isMobileRexLookup: Bool {
        method == "POST" && ["/v1/rex-tab", "/wokintosh/v1/rex-tab"].contains(path)
    }
    var isMobileMusicAction: Bool {
        method == "POST" && ["/v1/music-actions", "/wokintosh/v1/music-actions"].contains(path)
    }
    public static func parse(_ bytes:Data,maximumBodyBytes:Int=16384)throws->Self? {
        guard let boundary=bytes.range(of:Data("\r\n\r\n".utf8)) else {
            if bytes.count>16384 {throw ServiceHTTPError(status:431,message:"Headers Too Large")};return nil
        }
        guard boundary.upperBound<=16384 else {throw ServiceHTTPError(status:431,message:"Headers Too Large")}
        guard let text=String(data:bytes[..<boundary.lowerBound],encoding:.ascii) else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        let lines=text.components(separatedBy:"\r\n"),first=(lines.first ?? "").split(separator:" ",omittingEmptySubsequences:false)
        guard first.count==3,["HTTP/1.1","HTTP/1.0"].contains(String(first[2])) else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        let method=String(first[0]),path=String(first[1])
        guard ["GET","HEAD","POST"].contains(method) else {throw ServiceHTTPError(status:405,message:"Method Not Allowed")}
        guard !path.isEmpty,path.utf8.count<=4096,path.rangeOfCharacter(from:.controlCharacters)==nil else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        var headers:[String:String]=[:]
        for line in lines.dropFirst() {
            guard let colon=line.firstIndex(of:":") else {throw ServiceHTTPError(status:400,message:"Bad Request")}
            let name=String(line[..<colon]).lowercased()
            guard name.range(of:"^[a-z0-9-]+$",options:.regularExpression) != nil,headers[name]==nil else {throw ServiceHTTPError(status:400,message:"Bad Request")}
            headers[name]=String(line[line.index(after:colon)...]).trimmingCharacters(in:.whitespaces)
        }
        guard headers["transfer-encoding"]==nil else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        var length=0
        if let value=headers["content-length"] {
            guard value.range(of:"^(0|[1-9][0-9]{0,9})$",options:.regularExpression) != nil,let count=Int(value) else {throw ServiceHTTPError(status:400,message:"Bad Request")}
            guard count<=maximumBodyBytes else {throw ServiceHTTPError(status:413,message:"Request Too Large")};length=count
        }
        if method=="POST" {
            guard length>0,headers["content-type"]?.lowercased()=="application/json" else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        } else if length != 0 {throw ServiceHTTPError(status:400,message:"Bad Request")}
        let body=Data(bytes[boundary.upperBound...])
        guard body.count<=length else {throw ServiceHTTPError(status:400,message:"Bad Request")}
        if body.count<length {return nil}
        let closes = headers["connection"]?.lowercased().split(separator: ",")
            .contains { $0.trimmingCharacters(in: .whitespaces) == "close" } ?? false
        return Self(method: method, path: path, headers: headers, body: body,
                    supportsKeepAlive: first[2] == "HTTP/1.1" && !closes)
    }
}

public struct ServiceHTTPResult:Sendable {
    public let status:Int
    public let message:String
    public let body:Data
    public init(status:Int,message:String,body:Data?=nil) {
        self.status=status;self.message=message
        self.body=body ?? (try? JSONSerialization.data(withJSONObject:["error":message],options:.sortedKeys)) ?? Data()
    }
    public func encoded(head: Bool = false, keepAlive: Bool = false) -> Data {
        let mode = keepAlive ? "keep-alive" : "close"
        let header="HTTP/1.1 \(status) \(message)\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: \(mode)\r\nContent-Length: \(body.count)\r\n\r\n"
        return Data(header.utf8)+(head ? Data() : body)
    }
}

public enum ServiceInterface:Sendable {case mobile,admin}

enum MobileWidgetFeed: String, Decodable {
    case agents = "widgets"
    case deviceWidgets = "device-widgets"
    case issues = "gitea-issues"
    case usage

    init?(_ request: ServiceHTTPRequest) {
        guard request.method == "GET" || request.method == "HEAD" else { return nil }
        let path = request.path
        let prefix = path.hasPrefix("/wokintosh/") ? "/wokintosh/v1/" : "/v1/"
        guard path.hasPrefix(prefix) else { return nil }
        self.init(rawValue: String(path.dropFirst(prefix.count)))
    }
}

/// Interface selection belongs to the listener, never to an incoming request.
@MainActor public final class ServiceRouter {
    private let engine:AgentStateEngine
    private let interface:ServiceInterface
    private let token:String
    private let startedAt=Date()
    public var statusProvider:(()->ServiceStatus?)?
    public var pairingProvider:(()throws->PhonePairing?)?
    public var onRotateKey:(()throws->Void)?
    var onWidgetRefreshRegistration: ((WidgetRefreshRegistration, Date) throws -> WidgetRefreshReceipt)?
    var onNotificationRegistration: ((AgentNotificationRegistration, Date) throws -> AgentNotificationReceipt)?
    public var onMigration:((ServiceMigrationRequest)throws->Void)?
    var weatherService: WeatherService?
    var usageFeed: (() throws -> Data)?
    var giteaFeed: (() throws -> Data)?
    var tokenFreeWidgetFeeds: Set<MobileWidgetFeed> = []
    public init(engine:AgentStateEngine,interface:ServiceInterface,token:String) {self.engine=engine;self.interface=interface;self.token=token}
    public func respond(to request:ServiceHTTPRequest,at now:Date=Date())->ServiceHTTPResult {
        let widgetFeed = interface == .mobile ? MobileWidgetFeed(request) : nil
        guard widgetFeed.map(tokenFreeWidgetFeeds.contains) == true || authorized(request) else {
            return reply(401,"Unauthorized")
        }
        do {
            switch interface {
            case .mobile:
                if let widgetFeed {
                    switch widgetFeed {
                    case .agents:
                        guard engine.state.configuration.publishing.enabled else { return reply(503, "Publishing Unavailable") }
                        return reply(200, "OK", try engine.encodedFeed(at: now))
                    case .deviceWidgets:
                        return reply(200, "OK", try DeviceWidgetRouting.feed(in: engine.state, at: now).encoded())
                    case .issues:
                        guard engine.state.configuration.publishing.enabled, let giteaFeed else {
                            return reply(503, "Publishing Unavailable")
                        }
                        return reply(200, "OK", try giteaFeed())
                    case .usage:
                        guard engine.state.configuration.publishing.enabled, let usageFeed else {
                            return reply(503, "Publishing Unavailable")
                        }
                        return reply(200, "OK", try usageFeed())
                    }
                }
                if request.method == "POST", ["/v1/widget-refresh", "/wokintosh/v1/widget-refresh"].contains(request.path) {
                    guard request.body.count <= WidgetRefreshRegistration.maximumBytes else { return reply(413, "Request Too Large") }
                    let registration = try JSONDecoder().decode(WidgetRefreshRegistration.self, from: request.body)
                    guard registration.isValid else { return reply(400, "Bad Request") }
                    let publishing = engine.state.configuration.publishing
                    guard publishing.enabled, registration.publisherID == publishing.publisherID else {
                        return reply(403, "Widget Refresh Unavailable")
                    }
                    guard let onWidgetRefreshRegistration else { throw FleetBridgeError.unavailable }
                    let receipt = try onWidgetRefreshRegistration(registration, now)
                    return reply(200, "OK", try JSONEncoder().encode(receipt))
                }
                if request.method=="POST",["/v1/notifications","/wokintosh/v1/notifications"].contains(request.path) {
                    guard request.body.count <= AgentNotificationRegistration.maximumBytes else { return reply(413, "Request Too Large") }
                    let registration = try JSONDecoder().decode(AgentNotificationRegistration.self, from: request.body)
                    guard registration.valid else { return reply(400, "Bad Request") }
                    let configuration = engine.state.configuration
                    guard configuration.publishing.enabled, registration.publisherID == configuration.publishing.publisherID else {
                        return reply(403, "Notifications Unavailable")
                    }
                    if let options = registration.options,
                       !configuration.views.contains(where: { $0.id == options.viewID && $0.published }) {
                        return reply(409, "Published List Changed")
                    }
                    guard let onNotificationRegistration else { throw FleetBridgeError.unavailable }
                    let receipt = try onNotificationRegistration(registration, now)
                    return reply(200, "OK", try JSONEncoder().encode(receipt))
                }
                if request.method=="POST",["/v1/agent-actions","/wokintosh/v1/agent-actions"].contains(request.path) {
                    guard request.body.count<=16384 else {return reply(413,"Request Too Large")}
                    try engine.apply(AgentControlCommand.decode(request.body),at:now)
                    return reply(200,"OK",try engine.encodedFeed(at: now))
                }
            case .admin:
                if ["GET", "HEAD"].contains(request.method), request.path == "/v1/usage" {
                    guard let usageFeed else { throw FleetBridgeError.unavailable }
                    return reply(200, "OK", try usageFeed())
                }
                if ["GET", "HEAD"].contains(request.method), request.path == "/v1/weather" {
                    guard let weatherService else { throw FleetBridgeError.unavailable }
                    return reply(200, "OK", try JSONEncoder().encode(weatherService.readings()))
                }
                if request.method == "POST", request.path == "/v1/weather" {
                    guard request.body.count <= WeatherService.maximumConfigurationBytes else {
                        return reply(413, "Request Too Large")
                    }
                    let locations = try JSONDecoder().decode([FleetWeatherLocation].self, from: request.body)
                    guard let weatherService else { throw FleetBridgeError.unavailable }
                    try weatherService.configure(locations)
                    return reply(200, "OK", Data("{\"status\":\"ok\"}".utf8))
                }
                if ["GET","HEAD"].contains(request.method),["/v1/now-playing","/v1/shared-now-playing"].contains(request.path) {
                    let sharedOnly=request.path=="/v1/shared-now-playing"
                    return reply(200,"OK",try JSONEncoder().encode(FleetMusicRouting.listing(in:engine.state,at:now,sharedOnly:sharedOnly)))
                }
                if ["GET","HEAD"].contains(request.method),request.path=="/v1/status" {
                    let status=statusProvider?() ?? ServiceStatus(instanceID:engine.snapshot.epoch,processID:ProcessInfo.processInfo.processIdentifier,startedAt:startedAt,lastPollAt:engine.state.feeds.values.compactMap(\.refreshedAt).max(),sourceCount:engine.state.feeds.count,publishingEnabled:engine.state.configuration.publishing.enabled)
                    return reply(200,"OK",try JSONEncoder().encode(status))
                }
                if ["GET","HEAD"].contains(request.method),request.path=="/v1/state" {return reply(200,"OK",try JSONEncoder().encode(engine.snapshot))}
                if request.method=="GET",request.path=="/v1/pairing" {
                    guard let pairingProvider else {throw FleetBridgeError.unavailable}
                    return reply(200,"OK",try JSONEncoder().encode(pairingProvider()))
                }
                if request.method=="POST",request.path=="/v1/access-key" {
                    guard let onRotateKey else {throw FleetBridgeError.unavailable}
                    try onRotateKey();return reply(200,"OK")
                }
                if request.method=="POST",request.path=="/v1/migration" {
                    guard let onMigration else {throw FleetBridgeError.unavailable}
                    try onMigration(JSONDecoder().decode(ServiceMigrationRequest.self,from:request.body))
                    return reply(200,"OK",try JSONEncoder().encode(engine.snapshot))
                }
                if request.method=="POST",request.path=="/v1/configuration" {
                    let change=try JSONDecoder().decode(ServiceConfigurationChange.self,from:request.body)
                    try engine.updateConfiguration(change.configuration,expectedRevision:change.expectedRevision)
                    return reply(200,"OK",try JSONEncoder().encode(engine.snapshot))
                }
                if request.method=="POST",request.path=="/v1/agent-actions" {
                    let action=try JSONDecoder().decode(LocalAgentAction.self,from:request.body)
                    try engine.apply(action.command,origin:.local(action.view),at:now)
                    return reply(200,"OK",try JSONEncoder().encode(engine.snapshot))
                }
            }
            return reply(404,"Not Found")
        } catch let error as AgentControlError {
            switch error {
            case .conflict:return reply(409,"Session Changed")
            case .disabled:return reply(403,"Controls Disabled")
            case .invalid:return reply(400,"Bad Request")
            case .busy:return reply(429,"Action Busy")
            case .unconfirmed:return reply(503,"Action Unconfirmed")
            }
        } catch let error as FleetBridgeError {
            switch error {
            case .conflict:return reply(409,"Settings Changed")
            case .invalid:return reply(400,"Bad Request")
            case .unsupported:return reply(409,"Unsupported Version")
            case .oversized:return reply(413,"Response Too Large")
            case .unavailable:return reply(503,"Unavailable")
            }
        } catch is DecodingError {return reply(400,"Bad Request")}
        catch {return reply(503,request.method=="POST" ? "Action Unconfirmed" : "Unavailable")}
    }
    func respondToMobileRexLookup(_ request: ServiceHTTPRequest,
                                  resolve: (PhoneRoute) async -> RexTabLink?) async -> ServiceHTTPResult {
        guard authorized(request) else { return reply(401, "Unauthorized") }
        guard interface == .mobile, request.isMobileRexLookup else { return reply(404, "Not Found") }
        guard request.body.count <= 8192 else { return reply(413, "Request Too Large") }
        guard let route = try? JSONDecoder().decode(PhoneRoute.self, from: request.body),
              route.isValid else { return reply(400, "Bad Request") }
        guard engine.state.configuration.publishing.enabled,
              engine.state.configuration.publishing.publisherID == route.publisherID else {
            return reply(403, "Publishing Unavailable")
        }
        guard let feed = try? engine.feed(), let row = route.resolve(in: feed),
              row.freshness(at: Date()) == .current else { return reply(200, "OK", Data("null".utf8)) }
        let target = await resolve(route)
        guard let data = try? JSONEncoder().encode(target) else { return reply(503, "Unavailable") }
        return reply(200, "OK", data)
    }

    func respondToWeatherSearch(_ request: ServiceHTTPRequest) async -> ServiceHTTPResult {
        guard authorized(request) else { return reply(401, "Unauthorized") }
        guard interface == .admin, request.method == "POST", request.path == "/v1/weather/search" else {
            return reply(404, "Not Found")
        }
        guard request.body.count <= 8 * 1024 else { return reply(413, "Request Too Large") }
        guard let search = try? JSONDecoder().decode(FleetWeatherSearch.self, from: request.body) else {
            return reply(400, "Bad Request")
        }
        guard let weatherService else { return reply(503, "Unavailable") }
        do {
            let matches = try await weatherService.search(search.query)
            return reply(200, "OK", try JSONEncoder().encode(matches))
        } catch FleetBridgeError.invalid {
            return reply(400, "Bad Request")
        } catch {
            return reply(503, "Location Search Unavailable")
        }
    }

    func respondToNowPlayingControl(_ request:ServiceHTTPRequest,
                                    perform:(FleetMusicCommand)async throws->Void)async->ServiceHTTPResult {
        guard authorized(request) else {return reply(401,"Unauthorized")}
        guard interface == .admin,request.method=="POST",["/v1/now-playing","/v1/shared-now-playing"].contains(request.path) else {return reply(404,"Not Found")}
        guard request.body.count<=4096 else {return reply(413,"Request Too Large")}
        guard let command=try? JSONDecoder().decode(FleetMusicCommand.self,from:request.body),command.isValid else {
            return reply(400,"Bad Request")
        }
        return await musicResult {
            try await perform(command)
            return nil
        }
    }

    func respondToMobileMusicControl(_ request: ServiceHTTPRequest, at now: Date = Date(),
                                     perform: (MobileMusicCommand, String) async throws -> Bool) async -> ServiceHTTPResult {
        guard authorized(request) else { return reply(401, "Unauthorized") }
        guard interface == .mobile, request.isMobileMusicAction else { return reply(404, "Not Found") }
        guard request.body.count <= 4096 else { return reply(413, "Request Too Large") }
        guard let command = try? JSONDecoder().decode(MobileMusicCommand.self, from: request.body), command.command.isValid else {
            return reply(400, "Bad Request")
        }
        return await musicResult {
            let state = engine.state
            try DeviceWidgetRouting.authorize(command, in: state)
            let target = try FleetMusicRouting.target(for: command.command, in: state, at: now, sharedOnly: true)
            let hasObservation = try await perform(command, target)
            try DeviceWidgetRouting.authorize(command, in: engine.state)
            guard command.includeObservation == true, hasObservation else { return nil }
            let feed = try DeviceWidgetRouting.feed(in: engine.state, at: Date())
            guard let updated = feed.music.first(where: { $0.hostID == command.command.hostID }) else { return nil }
            return DeviceWidgetFeed(publisherID: feed.publisherID, generatedAt: feed.generatedAt, music: [updated])
        }
    }

    private func musicResult(perform: () async throws -> DeviceWidgetFeed?) async -> ServiceHTTPResult {
        do {
            if let feed = try await perform() { return reply(200, "OK", try feed.encoded()) }
            return reply(200, "OK", Data("{\"status\":\"ok\"}".utf8))
        } catch let error as FleetMusicError {
            switch error {
            case .invalid: return reply(400, "Bad Request")
            case .changed: return reply(409, "Source Changed")
            case .disabled: return reply(403, "Playback Control Disabled")
            case .busy: return reply(429, "Playback Busy")
            case .unconfirmed: return reply(503, "Playback Unconfirmed")
            }
        } catch MobileMusicAccessError.unauthorized {
            return reply(401, "Unauthorized")
        } catch {
            return reply(503, "Playback Unconfirmed")
        }
    }

    private func reply(_ status:Int,_ message:String,_ body:Data?=nil)->ServiceHTTPResult {ServiceHTTPResult(status:status,message:message,body:body)}
    private func authorized(_ request:ServiceHTTPRequest)->Bool {
        let supplied=request.headers["authorization"] ?? ""
        guard supplied.prefix(7).lowercased()=="bearer " else {return false}
        let a=Array(supplied.dropFirst(7).utf8),b=Array(token.utf8)
        var difference=a.count ^ b.count
        for i in 0..<max(a.count,b.count) {difference |= Int((i<a.count ? a[i] : 0) ^ (i<b.count ? b[i] : 0))}
        return !b.isEmpty && difference==0
    }
}
