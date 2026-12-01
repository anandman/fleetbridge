import Foundation

/// The canonical collector packaged by SwiftPM for desktop consumers.
public enum CollectorResources {
    public static func sourceURL() throws -> URL {
        guard let url = Bundle.module.url(forResource: "wokintosh_agent", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return url
    }
}
