import FleetBridgeCore
import FleetBridgeMacTransport
import Foundation

@MainActor
final class WeatherService {
    static let maximumConfigurationBytes = 256 * 1024

    private struct Forecast {
        var info: WeatherInfo?
        var nextRequestAt = Date.distantPast
        var requestID: UUID?
    }

    private let selectionsFile: URL
    private let pollInterval: TimeInterval
    private let now: () -> Date
    private let fetchForecast: @Sendable (URL) async throws -> Data
    private let fetchPlaces: @Sendable (URL) async throws -> Data
    private var locations: [FleetWeatherLocation] = []
    private var unreadableSelections = false
    private var forecasts: [URL: Forecast] = [:]
    private var requests: [UUID: Task<Void, Never>] = [:]
    private var activeSearches = 0
    private var timer: Task<Void, Never>?

    init(directory: URL, pollInterval: TimeInterval = 60, now: @escaping () -> Date = { Date() },
         fetchForecast: @escaping @Sendable (URL) async throws -> Data = { try await WeatherProvider.forecasts.fetch($0) },
         fetchPlaces: @escaping @Sendable (URL) async throws -> Data = { try await WeatherProvider.geocoding.fetch($0) }) {
        selectionsFile = directory.appendingPathComponent("weather-locations.json")
        self.pollInterval = pollInterval
        self.now = now
        self.fetchForecast = fetchForecast
        self.fetchPlaces = fetchPlaces
        do {
            if let saved = try ServicePrivateFiles.read(selectionsFile, maximumBytes: Self.maximumConfigurationBytes) {
                let locations = try JSONDecoder().decode([FleetWeatherLocation].self, from: saved)
                try Self.validate(locations)
                updateLocations(locations)
            }
        } catch {
            unreadableSelections = true
        }
    }

    func start() {
        guard timer == nil else { return }
        timer = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(pollInterval)) } catch { return }
                guard let self else { return }
                self.refresh()
            }
        }
        refresh()
    }

    func stop() async {
        let timer = self.timer
        self.timer = nil
        timer?.cancel()
        let running = Array(requests.values)
        for request in running { request.cancel() }
        await timer?.value
        for request in running { await request.value }
    }

    func configure(_ locations: [FleetWeatherLocation]) throws {
        try Self.validate(locations)
        guard unreadableSelections || locations != self.locations else { return }
        let data = try JSONEncoder().encode(locations)
        try ServicePrivateFiles.write(data, to: selectionsFile, maximumBytes: Self.maximumConfigurationBytes)
        unreadableSelections = false
        updateLocations(locations)
        refresh()
    }

    func readings() throws -> [FleetWeatherReading] {
        guard !unreadableSelections else { throw FleetBridgeError.unavailable }
        return locations.map { location in
            let place = WeatherWidgetState.displayPlace(location.options)
            var info = WeatherInfo(place: place)
            if let url = WeatherWidgetState.requestURL(location.options) {
                info = forecasts[url]?.info ?? WeatherInfo(status: "Loading weather", place: place)
                info.place = place
            }
            return FleetWeatherReading(id: location.id, options: location.options, info: info)
        }
    }

    func search(_ query: String) async throws -> [PlaceResult] {
        guard query.utf8.count <= 1_024 else { throw FleetBridgeError.invalid }
        guard let url = NativeSourceRequest.geocodingURL(query: query) else { return [] }
        guard activeSearches < 3 else { throw FleetBridgeError.unavailable }
        activeSearches += 1
        defer { activeSearches -= 1 }
        return Array(try NativeSourceParser.places(from: await fetchPlaces(url)).prefix(8))
    }

    private static func validate(_ locations: [FleetWeatherLocation]) throws {
        guard locations.count <= FleetWeatherLocation.maximumCount,
              Set(locations.map(\.id)).count == locations.count,
              locations.allSatisfy(\.isValid) else {
            throw FleetBridgeError.invalid
        }
    }

    private func updateLocations(_ locations: [FleetWeatherLocation]) {
        self.locations = locations
        let activeURLs = Set(locations.compactMap { WeatherWidgetState.requestURL($0.options) })
        for url in Set(forecasts.keys).subtracting(activeURLs) {
            if let id = forecasts.removeValue(forKey: url)?.requestID { requests[id]?.cancel() }
        }
        for url in activeURLs where forecasts[url] == nil { forecasts[url] = Forecast() }
    }

    private func refresh() {
        guard timer != nil else { return }
        let currentDate = now()
        let due = forecasts.filter { $0.value.requestID == nil && $0.value.nextRequestAt <= currentDate }
            .sorted { $0.value.nextRequestAt < $1.value.nextRequestAt }
        for (url, _) in due.prefix(max(0, 4 - requests.count)) {
            let id = UUID()
            forecasts[url]?.requestID = id
            requests[id] = Task(priority: .utility) { [weak self, fetchForecast] in
                let info: WeatherInfo?
                do {
                    info = try NativeSourceParser.weather(from: await fetchForecast(url), place: "")
                } catch {
                    info = nil
                }
                self?.completed(url: url, id: id, info: info)
            }
        }
    }

    private func completed(url: URL, id: UUID, info: WeatherInfo?) {
        requests.removeValue(forKey: id)
        defer { refresh() }
        guard var forecast = forecasts[url], forecast.requestID == id else { return }
        forecast.requestID = nil
        if timer != nil {
            var current = info ?? forecast.info ?? WeatherInfo()
            if info == nil {
                current.status = current.temperature == nil
                    ? "Weather unavailable. Check the network; retrying shortly"
                    : "Weather unavailable · showing last update"
            }
            forecast.info = current
            forecast.nextRequestAt = now().addingTimeInterval(info == nil ? 60 : 600)
        }
        forecasts[url] = forecast
    }
}

private struct WeatherProvider: Sendable {
    static let forecasts = Self(requestTimeout: 12, resourceTimeout: 20)
    // The local HTTP listener closes requests after five seconds.
    static let geocoding = Self(requestTimeout: 3, resourceTimeout: 4)
    private let session: URLSession

    init(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: WeatherRedirectPolicy(), delegateQueue: nil)
    }

    func fetch(_ url: URL) async throws -> Data {
        let limit = 512 * 1024
        let (bytes, response) = try await session.bytes(from: url)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw FleetBridgeError.unavailable
        }
        guard response.expectedContentLength <= limit else { throw FleetBridgeError.oversized }
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw FleetBridgeError.oversized }
            result.append(byte)
        }
        return result
    }
}

private final class WeatherRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
