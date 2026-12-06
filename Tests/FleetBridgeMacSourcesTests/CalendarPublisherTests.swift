import FleetBridgeCore
import Foundation
import XCTest
@testable import FleetBridgeMacSources

final class CalendarPublisherTests: XCTestCase {
    func testMissingSettingsDoesNotClaimCalendarAndExplicitConnectionImportsLegacySelection() throws {
        let files = makeFiles()
        let legacy = makeFiles()
        try legacy.write(Data(#"{"shareMusic":true,"shareCalendar":true,"calendarIDs":["selected"]}"#.utf8),
                         named: "sharing-settings.json", limit: 1024)
        XCTAssertNil(try files.calendarSettings())

        let connected = CalendarSettings.connecting(previous: try files.calendarSettings(), legacyFiles: legacy)
        try files.save(connected)
        XCTAssertEqual(try files.calendarSettings(),
                       CalendarSettings(enabled: true, shareCalendar: true, calendarIDs: ["selected"]))
        let path = files.directory.appendingPathComponent("calendar-settings.json").path
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testLegacySharingImportAcceptsReadOnlyDirectoryAccessAndRejectsUnsafeFiles() throws {
        let legacy = makeFiles()
        let sharing = legacy.directory.appendingPathComponent("sharing-settings.json")
        let legacyData = Data(#"{"shareMusic":true,"shareCalendar":true,"calendarIDs":["selected"]}"#.utf8)
        try legacy.write(legacyData, named: "sharing-settings.json", limit: 1024)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacy.directory.path)
        let imported = try XCTUnwrap(legacy.legacySharingOptions())
        XCTAssertTrue(imported.shareMusic)
        XCTAssertTrue(imported.shareCalendar)
        XCTAssertEqual(imported.calendarIDs, ["selected"])

        try manager.setAttributes([.posixPermissions: 0o775], ofItemAtPath: legacy.directory.path)
        XCTAssertNil(legacy.legacySharingOptions())
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacy.directory.path)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sharing.path)
        XCTAssertNil(legacy.legacySharingOptions())
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sharing.path)
        let link = makeFiles()
        try manager.createSymbolicLink(at: link.directory, withDestinationURL: legacy.directory)
        XCTAssertNil(link.legacySharingOptions())

        let target = legacy.directory.appendingPathComponent("copy.json")
        try manager.moveItem(at: sharing, to: target)
        try manager.createSymbolicLink(at: sharing, withDestinationURL: target)
        XCTAssertNil(legacy.legacySharingOptions())
    }

    @MainActor
    func testSelectedCalendarsAreSharedAndLocalEventsRemainUntruncated() async throws {
        let files = makeFiles()
        try files.save(CalendarSettings(enabled: true, shareCalendar: true, calendarIDs: ["selected"]))
        let info = CalendarInfo(events: (0..<270).map { event(id: String($0), calendarID: "selected") }
                                + [event(id: "private", calendarID: "private")],
                                authorized: true, calendars: descriptors)
        let source = CalendarFixture(info: info)
        let publisher = CalendarPublisher(files: files, source: source)
        _ = await publisher.refresh(startup: .manual)

        let shared = try read("calendar.json", in: files)
        let local = try read("calendar-local.json", in: files)
        XCTAssertEqual(shared.calendar?.calendars.map(\.id), ["selected"])
        XCTAssertEqual(shared.calendar?.events.count, 256)
        XCTAssertEqual(Set(shared.calendar?.events.map(\.calendarID) ?? []), ["selected"])
        XCTAssertEqual(local.calendar?.calendars.map(\.id), ["selected", "private"])
        XCTAssertEqual(local.calendar?.events.count, 271)
        XCTAssertEqual(local.calendarStartup, .manual)
    }

    @MainActor
    func testUnselectedEventsDoNotAffectSharedStatusAndSharingCanBeTurnedOffIndependently() async throws {
        let files = makeFiles()
        let source = CalendarFixture(info: CalendarInfo(events: [event(id: "private", calendarID: "private")],
                                                        authorized: true, calendars: descriptors))
        let publisher = CalendarPublisher(files: files, source: source)
        try files.save(CalendarSettings(enabled: true, shareCalendar: true, calendarIDs: ["selected"]))
        _ = await publisher.refresh(startup: .manual)
        let shared = try read("calendar.json", in: files)
        XCTAssertEqual(shared.calendar?.events, [])
        XCTAssertEqual(shared.calendar?.status, "No events in the next 7 days")

        try files.save(CalendarSettings(enabled: true, shareCalendar: false, calendarIDs: ["selected"]))
        _ = await publisher.refresh(startup: .manual)
        XCTAssertNil(try files.read("calendar.json", limit: 1024 * 1024))
        XCTAssertEqual(try read("calendar-local.json", in: files).calendar?.events.count, 1)
    }

    @MainActor
    func testPermissionLossPublishesNoPrivateEventsAndDisconnectRemovesBothSnapshots() async throws {
        let files = makeFiles()
        try files.save(CalendarSettings(enabled: true, shareCalendar: true, calendarIDs: ["private"]))
        let source = CalendarFixture(info: CalendarInfo(events: [event(id: "private", calendarID: "private")],
                                                        authorized: true, calendars: descriptors))
        let publisher = CalendarPublisher(files: files, source: source)
        _ = await publisher.refresh(startup: .manual)

        await source.revoke()
        _ = await publisher.refresh(startup: .manual)
        for name in ["calendar.json", "calendar-local.json"] {
            let snapshot = try read(name, in: files)
            XCTAssertEqual(snapshot.calendar?.available, false)
            XCTAssertEqual(snapshot.calendar?.calendars, [])
            XCTAssertEqual(snapshot.calendar?.events, [])
        }

        try files.save(CalendarSettings(enabled: false, shareCalendar: true, calendarIDs: ["private"]))
        _ = await publisher.refresh(startup: .manual)
        XCTAssertEqual(try files.calendarSettings()?.shareCalendar, false)
        XCTAssertNil(try files.read("calendar.json", limit: 1024 * 1024))
        XCTAssertNil(try files.read("calendar-local.json", limit: 8 * 1024 * 1024))
    }

    private var descriptors: [CalendarDescriptor] {
        [
            .init(id: "selected", title: "Selected", sourceTitle: "Test"),
            .init(id: "private", title: "Private", sourceTitle: "Test")
        ]
    }

    private func event(id: String, calendarID: String) -> CalendarEntry {
        .init(id: id, title: id, startDate: Date().addingTimeInterval(60), endDate: Date().addingTimeInterval(3600),
              isAllDay: false, calendarID: calendarID, calendarTitle: calendarID.capitalized)
    }

    private func makeFiles() -> SourceFiles {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return SourceFiles(directory: directory)
    }

    private func read(_ name: String, in files: SourceFiles) throws -> SharedSourcesSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let (data, _) = try XCTUnwrap(files.read(name, limit: 8 * 1024 * 1024))
        return try decoder.decode(SharedSourcesSnapshot.self, from: data)
    }
}

private actor CalendarFixture: CalendarReading {
    private var info: CalendarInfo
    init(info: CalendarInfo) { self.info = info }
    func read() -> CalendarInfo { info }
    func hasFullAccess() -> Bool { info.authorized }
    func revoke() { info.authorized = false }
}
