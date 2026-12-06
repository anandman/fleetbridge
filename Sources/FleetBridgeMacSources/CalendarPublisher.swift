import FleetBridgeCore
import Foundation

struct CalendarSettings: Codable, Equatable {
    var enabled: Bool
    var shareCalendar: Bool
    var calendarIDs: [String]

    static let disconnected = Self(enabled: false, shareCalendar: false, calendarIDs: [])

    static func connecting(previous: Self?, legacyFiles: SourceFiles) -> Self {
        if var previous {
            previous.enabled = true
            return previous
        }
        let legacy = legacyFiles.legacySharingOptions()
        return .init(enabled: true, shareCalendar: legacy?.shareCalendar ?? false,
                     calendarIDs: legacy?.calendarIDs ?? []).normalized
    }

    var normalized: Self {
        var seen = Set<String>()
        var selected: [String] = []
        for id in calendarIDs where !id.isEmpty && id.utf8.count <= 512 && seen.insert(id).inserted {
            selected.append(id)
            if selected.count == 128 { break }
        }
        return .init(enabled: enabled, shareCalendar: enabled && shareCalendar, calendarIDs: selected)
    }
}

extension SourceFiles {
    func calendarSettings() throws -> CalendarSettings? { try calendarSettingsSnapshot()?.settings }

    func calendarSettingsSnapshot() throws -> (settings: CalendarSettings, revision: String)? {
        guard let (data, revision) = try read("calendar-settings.json", limit: 128 * 1024) else { return nil }
        return (try JSONDecoder().decode(CalendarSettings.self, from: data).normalized, revision)
    }

    func save(_ settings: CalendarSettings) throws {
        try write(JSONEncoder().encode(settings.normalized), named: "calendar-settings.json", limit: 128 * 1024)
    }
}

protocol CalendarReading: Sendable {
    func read() async -> CalendarInfo
    func hasFullAccess() async -> Bool
}

// Settings edits and writes run on the main actor. The check after the EventKit read
// prevents an in-progress refresh from republishing a revoked or deselected calendar.
@MainActor
struct CalendarPublisher {
    let files: SourceFiles
    let source: any CalendarReading

    func refresh(startup: MusicStartup) async -> CalendarInfo {
        guard let settings = try? files.calendarSettingsSnapshot(), settings.settings.enabled else {
            clear()
            return CalendarInfo(status: "Calendar is disconnected")
        }

        var info = await source.read()
        if info.authorized, !(await source.hasFullAccess()) {
            info = CalendarInfo(status: "Allow full Calendar access in System Settings → Privacy & Security → Calendars")
        }
        guard !Task.isCancelled else { return info }
        guard let latest = try? files.calendarSettingsSnapshot(),
              latest.settings.enabled, latest.revision == settings.revision else {
            return CalendarInfo(status: "Calendar settings changed")
        }

        let now = Date()
        var local = SharedCalendar(info: info, available: info.authorized, calendarIDs: [], at: now)
        if info.authorized {
            local.calendars = Array(info.calendars.prefix(512))
            let visibleCalendars = Set(local.calendars.map(\.id))
            local.events = Array(info.events.lazy.filter {
                visibleCalendars.contains($0.calendarID) &&
                    $0.startDate.timeIntervalSince1970.isFinite && $0.endDate.timeIntervalSince1970.isFinite &&
                    $0.startDate < $0.endDate && $0.endDate > now
            }.prefix(8192))
            local.status = Self.status(for: local.events)
        }

        let localSaved = publish(local, named: "calendar-local.json", limit: 8 * 1024 * 1024, at: now, startup: startup)
        var sharedSaved = true
        if latest.settings.shareCalendar {
            let knownIDs = Set(info.calendars.map(\.id))
            let selection = latest.settings.calendarIDs.filter { knownIDs.contains($0) }
            var shared = SharedCalendar(info: info, available: info.authorized, calendarIDs: selection, at: now)
            if info.authorized { shared.status = Self.status(for: shared.events) }
            sharedSaved = publish(shared, named: "calendar.json", limit: 1024 * 1024, at: now, startup: startup)
        } else {
            files.remove("calendar.json")
        }

        var result = local.info
        if !localSaved || !sharedSaved { result.status = "Unable to publish Calendar for FleetBridge" }
        return result
    }

    func clear() {
        files.remove("calendar.json")
        files.remove("calendar-local.json")
    }

    private static func status(for events: [CalendarEntry]) -> String {
        events.isEmpty ? "No events in the next 7 days" : "Upcoming · next 7 days"
    }

    @discardableResult
    private func publish(_ calendar: SharedCalendar, named name: String, limit: Int, at now: Date,
                         startup: MusicStartup) -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let snapshot = SharedSourcesSnapshot(generatedAt: now, calendar: calendar, calendarStartup: startup)
            try files.write(encoder.encode(snapshot), named: name, limit: limit)
            return true
        } catch {
            files.remove(name)
            return false
        }
    }
}
