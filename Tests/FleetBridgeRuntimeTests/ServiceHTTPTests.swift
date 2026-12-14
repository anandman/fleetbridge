import XCTest
import FleetBridgeCore
@testable import FleetBridgeRuntime

@MainActor final class ServiceHTTPTests:XCTestCase {
    let mobile=String(repeating:"A",count:43),admin=String(repeating:"B",count:43)
    func packet(_ method:String="GET",_ path:String="/wokintosh/v1/widgets",token:String?=nil,body:Data?=nil,extra:String="")->Data {
        var text="\(method) \(path) HTTP/1.1\r\n"
        if let token {text+="Authorization: Bearer \(token)\r\n"}
        if let body {text+="Content-Type: application/json\r\nContent-Length: \(body.count)\r\n"}
        return Data((text+extra+"\r\n").utf8)+(body ?? Data())
    }
    func parse(_ data:Data,limit:Int=16384)throws->ServiceHTTPRequest {
        guard let request=try ServiceHTTPRequest.parse(data,maximumBodyBytes:limit) else {throw CocoaError(.fileReadCorruptFile)}
        return request
    }
    func engine()->AgentStateEngine {
        var state=FleetBridgeState();state.configuration.publishing.enabled=true
        return AgentStateEngine(state:state)
    }
    func testPartialBodyWaitsAndAmbiguousFramingIsRejected()throws {
        let p=packet("POST","/v1/configuration",body:Data("{}".utf8))
        XCTAssertNil(try ServiceHTTPRequest.parse(p.dropLast(),maximumBodyBytes:16384))
        XCTAssertEqual(try parse(p).body,Data("{}".utf8))
        for header in ["Content-Length: 2\r\n","Transfer-Encoding: chunked\r\n","content-length: -1\r\n"] {
            XCTAssertThrowsError(try parse(packet("POST","/v1/configuration",body:Data("{}".utf8),extra:header)))
        }
        XCTAssertThrowsError(try parse(p+Data("extra".utf8)))
        XCTAssertThrowsError(try parse(packet("GET",body:Data("{}".utf8))))
    }
    func testHeadersAndBodiesHaveIndependentBounds()throws {
        XCTAssertThrowsError(try ServiceHTTPRequest.parse(Data(repeating:65,count:16385),maximumBodyBytes:16384))
        let p=packet("POST","/v1/configuration",body:Data(repeating:32,count:20000))
        XCTAssertThrowsError(try parse(p))
        XCTAssertEqual(try parse(p,limit:1024*1024).body.count,20000)
    }
    func testPhoneBearerCannotAdministerEitherInterface()throws {
        let engine=engine(),before=engine.state
        let local=ServiceRouter(engine:engine,interface:.admin,token:admin)
        let phone=ServiceRouter(engine:engine,interface:.mobile,token:mobile)
        XCTAssertEqual(local.respond(to:try parse(packet("GET","/v1/state",token:mobile))).status,401)
        XCTAssertEqual(phone.respond(to:try parse(packet("GET","/v1/state",token:mobile))).status,404)
        XCTAssertEqual(phone.respond(to:try parse(packet(token:admin))).status,401)
        XCTAssertEqual(engine.state,before)
    }
    func testOnlyAdminCanReadPairingOrRotateCredential()throws {
        let engine=engine(),local=ServiceRouter(engine:engine,interface:.admin,token:admin),phone=ServiceRouter(engine:engine,interface:.mobile,token:mobile)
        var rotations=0
        local.pairingProvider={try PhonePairing(endpoint:"https://fixture.example.ts.net:9443/wokintosh/v1/widgets",token:self.mobile)}
        local.onRotateKey={rotations+=1}
        XCTAssertEqual(local.respond(to:try parse(packet("GET","/v1/pairing",token:mobile))).status,401)
        XCTAssertEqual(phone.respond(to:try parse(packet("GET","/v1/pairing",token:mobile))).status,404)
        XCTAssertEqual(local.respond(to:try parse(packet("GET","/v1/pairing",token:admin))).status,200)
        XCTAssertEqual(local.respond(to:try parse(packet("POST","/v1/access-key",token:mobile,body:Data("{}".utf8)))).status,401)
        XCTAssertEqual(local.respond(to:try parse(packet("POST","/v1/access-key",token:admin,body:Data("{}".utf8)))).status,200)
        XCTAssertEqual(rotations,1)
    }
    func testAuthenticatedPhoneFeedKeepsProtocolOne()throws {
        let engine=engine(),phone=ServiceRouter(engine:engine,interface:.mobile,token:mobile)
        let reply=phone.respond(to:try parse(packet(token:mobile)))
        XCTAssertEqual(reply.status,200)
        let feed=try PublishedWidgetFeed.decode(reply.body)
        XCTAssertEqual(feed.version,1);XCTAssertEqual(feed.widgets.map(\.name),["Fleet"])
        XCTAssertEqual(phone.respond(to:try parse(packet())).status,401)
    }
    func testRexLookupRequiresPairedPublishedRowWithoutChangingState() async throws {
        let engine = engine()
        let before = engine.state
        let phone = ServiceRouter(engine: engine, interface: .mobile, token: mobile)
        let path = "/wokintosh/v1/rex-tab"
        let empty = try engine.feed()
        let route = PhoneRoute(publisherID: empty.publisherID, widgetID: try XCTUnwrap(empty.widgets.first?.id),
                               rowID: "absent")
        let body = try JSONEncoder().encode(route)
        let unauthorized = await phone.respondToMobileRexLookup(try parse(packet("POST", path, token: admin, body: body))) { _ in
            XCTFail("Bad bearer reached lookup")
            return nil
        }
        XCTAssertEqual(unauthorized.status, 401)
        let absent = await phone.respondToMobileRexLookup(try parse(packet("POST", path, token: mobile, body: body))) { _ in
            XCTFail("An unpublished row reached lookup")
            return nil
        }
        XCTAssertEqual(absent.status, 200)
        XCTAssertEqual(absent.body, Data("null".utf8))
        XCTAssertEqual(engine.state, before)
    }

    func testDisabledPublicationIsUnavailableWithoutRevokingThePairing()throws {
        let engine=AgentStateEngine(),phone=ServiceRouter(engine:engine,interface:.mobile,token:mobile)
        XCTAssertEqual(phone.respond(to:try parse(packet(token:mobile))).status,503)
    }
    func testLocalConfigurationRequiresCurrentRevision()throws {
        let engine=engine(),local=ServiceRouter(engine:engine,interface:.admin,token:admin)
        let original=engine.state.configuration
        var next=original;next.machines=[RemoteHost(name:"Fixture",destination:"fixture-host")]
        let body=try JSONEncoder().encode(ServiceConfigurationChange(configuration:next,expectedRevision:original.revision))
        let request=try parse(packet("POST","/v1/configuration",token:admin,body:body))
        XCTAssertEqual(local.respond(to:request).status,200)
        XCTAssertEqual(local.respond(to:request).status,409)
        XCTAssertEqual(engine.state.configuration.machines.map(\.destination),["fixture-host"])
    }
    func testWeatherIsAvailableOnlyOnTheAuthenticatedAdminInterface() throws {
        let local = ServiceRouter(engine: engine(), interface: .admin, token: admin)
        let phone = ServiceRouter(engine: engine(), interface: .mobile, token: mobile)
        XCTAssertEqual(local.respond(to: try parse(packet("GET", "/v1/weather", token: mobile))).status, 401)
        XCTAssertEqual(phone.respond(to: try parse(packet("GET", "/v1/weather", token: mobile))).status, 404)
        XCTAssertEqual(phone.respond(to: try parse(packet("POST", "/v1/weather", token: mobile, body: Data("[]".utf8)))).status, 404)
        XCTAssertEqual(local.respond(to: try parse(packet("GET", "/v1/weather", token: admin))).status, 503)
    }
    func testWeatherConfigurationRejectsAnInvalidPayload() throws {
        let local = ServiceRouter(engine: engine(), interface: .admin, token: admin)
        let request = try parse(packet("POST", "/v1/weather", token: admin, body: Data("{}".utf8)))
        XCTAssertEqual(local.respond(to: request).status, 400)
    }
    func testStatusOutputContainsNoCredentials()throws {
        let local=ServiceRouter(engine:engine(),interface:.admin,token:admin)
        let reply=local.respond(to:try parse(packet("GET","/v1/status",token:admin)))
        XCTAssertEqual(reply.status,200)
        let body=String(decoding:reply.body,as:UTF8.self)
        XCTAssertFalse(body.contains(admin));XCTAssertFalse(body.contains(mobile))
        XCTAssertTrue(body.contains("protocolVersion"))
    }
    func testHeadResponseHasLengthButOmitsPayload()throws {
        let phone=ServiceRouter(engine:engine(),interface:.mobile,token:mobile)
        let reply=phone.respond(to:try parse(packet("HEAD",token:mobile)))
        let encoded=String(decoding:reply.encoded(head:true),as:UTF8.self)
        XCTAssertTrue(encoded.contains("Content-Length: \(reply.body.count)"))
        XCTAssertTrue(encoded.hasSuffix("\r\n\r\n"))
        XCTAssertFalse(encoded.contains("dev.wokintosh.widgets"))
    }
}
