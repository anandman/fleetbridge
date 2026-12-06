import Foundation

public struct FleetWeatherLocation: Codable, Equatable, Identifiable, Sendable {
    public static let maximumCount = 128

    public let id: UUID
    public let options: WeatherWidgetOptions

    public init(id: UUID, options: WeatherWidgetOptions) {
        self.id = id
        self.options = options
    }

    public var isValid: Bool {
        options.place.utf8.count <= 512 &&
        ((options.latitude == nil && options.longitude == nil) || WeatherWidgetState.requestURL(options) != nil)
    }
}

public struct FleetWeatherReading: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let options: WeatherWidgetOptions
    public let info: WeatherInfo

    public init(id: UUID, options: WeatherWidgetOptions, info: WeatherInfo) {
        self.id = id
        self.options = options
        self.info = info
    }
}

package struct FleetWeatherSearch: Codable, Sendable {
    package let query: String
    package init(query: String) { self.query = query }
}
