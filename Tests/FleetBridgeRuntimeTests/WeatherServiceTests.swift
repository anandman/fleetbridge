import FleetBridgeCore
import XCTest
@testable import FleetBridgeRuntime

@MainActor
final class WeatherServiceTests: XCTestCase {
    func testSavedWidgetsStartCollectingAfterRestartAndShareProviderRequests() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let left = location("Fixture City")
        let right = location("Fixture City Center")
        let original = WeatherService(directory: directory)
        try original.configure([left, right])
        let options = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("weather-locations.json").path)
        XCTAssertEqual(options[.posixPermissions] as? Int, 0o600)

        let fixture = WeatherFixture(responses: [14])
        let service = WeatherService(directory: directory, fetchForecast: { try await fixture.fetch($0) })
        service.start()
        try await until { try service.readings().last?.info.temperature == 14 }

        let readings = try service.readings()
        XCTAssertEqual(readings.map(\.id), [left.id, right.id])
        XCTAssertEqual(readings.map(\.options), [left.options, right.options])
        XCTAssertEqual(readings.map(\.info.place), ["Fixture City", "Fixture City Center"])
        XCTAssertEqual(readings.map(\.info.temperature), [14, 14])
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.host, "api.open-meteo.com")
        XCTAssertEqual(requests.first?.path, "/v1/forecast")
        await service.stop()
    }

    func testPeriodicRefreshRetainsLastReadingOnFailureAndRetries() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var date = Date()
        let fixture = WeatherFixture(responses: [14, nil, 21])
        let service = WeatherService(directory: directory, pollInterval: 0.01, now: { date },
                                     fetchForecast: { try await fixture.fetch($0) })
        try service.configure([location("Fixture City")])
        service.start()
        try await until { try service.readings().first?.info.temperature == 14 }

        date += 601
        try await until { try service.readings().first?.info.status.contains("showing last update") == true }
        XCTAssertEqual(try service.readings().first?.info.temperature, 14)
        let attemptsAfterFailure = await fixture.requests.count
        XCTAssertEqual(attemptsAfterFailure, 2)

        date += 61
        try await until { try service.readings().first?.info.temperature == 21 }
        await service.stop()
    }

    func testRemovedLocationDiscardsInFlightReadingEvenIfReadded() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = BlockingWeatherFixture()
        var refreshes = 0
        let service = WeatherService(directory: directory, now: {
            refreshes += 1
            return Date()
        }, fetchForecast: { await fixture.fetch($0) })
        let widget = location("Fixture City")
        service.start()
        try service.configure([widget])
        try await until { await fixture.isWaiting }

        try service.configure([])
        XCTAssertEqual(try service.readings(), [])
        try service.configure([widget])
        try await until { try service.readings().first?.info.temperature == 22 }
        let beforeLateResponse = refreshes
        await fixture.finishFirst()
        try await until { refreshes > beforeLateResponse }
        XCTAssertEqual(try service.readings().first?.info.temperature, 22)
        await service.stop()
    }

    func testInvalidReplacementKeepsPreviousSelections() throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = WeatherService(directory: directory)
        let saved = location("Fixture City")
        try service.configure([saved])
        XCTAssertThrowsError(try service.configure([saved, saved]))
        let invalid = FleetWeatherLocation(id: UUID(), options: .init(latitude: 95, longitude: 120))
        XCTAssertThrowsError(try service.configure([invalid]))
        let tooMany = (0...128).map { location("Fixture \($0)") }
        XCTAssertThrowsError(try service.configure(tooMany))
        XCTAssertEqual(try WeatherService(directory: directory).readings().map(\.id), [saved.id])
    }

    func testSearchUsesAdminCredentialAndTheOfficialProvider() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = PlaceFixture()
        let service = WeatherService(directory: directory, fetchPlaces: { await fixture.fetch($0) })
        let admin = String(repeating: "A", count: 43)
        let mobile = String(repeating: "M", count: 43)
        let router = ServiceRouter(engine: AgentStateEngine(), interface: .admin, token: admin)
        router.weatherService = service
        let phone = ServiceRouter(engine: AgentStateEngine(), interface: .mobile, token: mobile)
        phone.weatherService = service
        let query = "Fixture & place"
        func request(_ token: String) throws -> ServiceHTTPRequest {
            let body = try JSONEncoder().encode(["query": query])
            let headers = """
                POST /v1/weather/search HTTP/1.1\r
                Authorization: Bearer \(token)\r
                Content-Type: application/json\r
                Content-Length: \(body.count)\r
                \r

                """
            return try XCTUnwrap(ServiceHTTPRequest.parse(Data(headers.utf8) + body))
        }

        let unauthenticated = await router.respondToWeatherSearch(try request(mobile))
        let mobileResult = await phone.respondToWeatherSearch(try request(mobile))
        XCTAssertEqual(unauthenticated.status, 401)
        XCTAssertEqual(mobileResult.status, 404)
        let result = await router.respondToWeatherSearch(try request(admin))
        XCTAssertEqual(result.status, 200)
        let places = try JSONDecoder().decode([PlaceResult].self, from: result.body)
        XCTAssertEqual(places.first?.label, "Fixture City, Example")
        let requestedURLs = await fixture.requests
        XCTAssertEqual(requestedURLs.count, 1)
        let url = try XCTUnwrap(requestedURLs.first)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "geocoding-api.open-meteo.com")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, query)
    }

    private func location(_ place: String) -> FleetWeatherLocation {
        FleetWeatherLocation(id: UUID(), options: .init(place: place, latitude: 1.25, longitude: 2.5))
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func until(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw WeatherTestError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private enum WeatherTestError: Error { case timedOut, missingWeather }
private func weatherData(_ temperature: Int) -> Data {
    Data(#"{"current":{"time":1800000000,"temperature_2m":\#(temperature),"weather_code":0,"is_day":1}}"#.utf8)
}

private actor WeatherFixture {
    private let responses: [Int?]
    private(set) var requests: [URL] = []

    init(responses: [Int?]) { self.responses = responses }

    func fetch(_ url: URL) throws -> Data {
        requests.append(url)
        guard requests.count <= responses.count, let temperature = responses[requests.count - 1] else {
            throw WeatherTestError.missingWeather
        }
        return weatherData(temperature)
    }
}

private actor BlockingWeatherFixture {
    private var first: CheckedContinuation<Data, Never>?
    private var requestCount = 0
    var isWaiting: Bool { first != nil }

    func fetch(_ url: URL) async -> Data {
        requestCount += 1
        if requestCount > 1 { return weatherData(22) }
        return await withCheckedContinuation { first = $0 }
    }

    func finishFirst() {
        first?.resume(returning: weatherData(10))
        first = nil
    }
}

private actor PlaceFixture {
    private(set) var requests: [URL] = []
    func fetch(_ url: URL) -> Data {
        requests.append(url)
        return Data(#"{"results":[{"id":42,"name":"Fixture City","country":"Example","latitude":1.25,"longitude":2.5}]}"#.utf8)
    }
}
