import EventKit
import FleetBridgeCore
import Foundation

actor EventKitCalendarSource: CalendarReading {
    private lazy var store = EKEventStore()
    private var cached: (info: CalendarInfo, fetchedAt: Date)?
    private var changeObserver: NSObjectProtocol?

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    nonisolated func hasFullAccess() -> Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    func connect() async -> String? {
        do {
            if !hasFullAccess() {
                guard try await store.requestFullAccessToEvents() else { return permissionInfo().status }
            }
            cached = nil
            return nil
        } catch {
            return "Allow full Calendar access in System Settings → Privacy & Security → Calendars"
        }
    }

    func read() -> CalendarInfo {
        guard hasFullAccess() else {
            cached = nil
            return permissionInfo()
        }
        let now = Date()
        if let cached, (0..<30).contains(now.timeIntervalSince(cached.fetchedAt)) { return cached.info }
        observeChanges()

        let calendars = store.calendars(for: .event).map { calendar in
            CalendarDescriptor(id: calendar.calendarIdentifier, title: calendar.title, sourceTitle: calendar.source.title)
        }.sorted { ($0.sourceTitle, $0.title, $0.id) < ($1.sourceTitle, $1.title, $1.id) }
        let end = Calendar.current.date(byAdding: .day, value: 7, to: now) ?? now.addingTimeInterval(7 * 86400)
        let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
        let events: [CalendarEntry] = store.events(matching: predicate).compactMap { event in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate,
                  start < end, end > now, let calendar = event.calendar else { return nil }
            let identifier = event.eventIdentifier ?? event.calendarItemIdentifier
            let title = event.title.flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled event"
            return CalendarEntry(id: "\(identifier):\(start.timeIntervalSince1970)", title: title,
                                 startDate: start, endDate: end, isAllDay: event.isAllDay,
                                 calendarID: calendar.calendarIdentifier, calendarTitle: calendar.title)
        }.sorted { ($0.startDate, $0.title, $0.id) < ($1.startDate, $1.title, $1.id) }

        let info = CalendarInfo(events: events, authorized: true, calendars: calendars)
        cached = (info, now)
        return info
    }

    private func observeChanges() {
        guard changeObserver == nil else { return }
        changeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store,
                                                                 queue: nil) { [weak self] _ in
            Task { await self?.invalidate() }
        }
    }

    private func invalidate() { cached = nil }

    private func permissionInfo() -> CalendarInfo {
        let status: String
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: status = "Calendar is connected"
        case .notDetermined: status = "Connect Calendar in FleetBridge Sources to allow access"
        case .restricted: status = "Calendar access is restricted on this Mac"
        case .denied, .writeOnly: status = "Allow full Calendar access in System Settings → Privacy & Security → Calendars"
        @unknown default: status = "Calendar access is unavailable"
        }
        return CalendarInfo(status: status)
    }
}
