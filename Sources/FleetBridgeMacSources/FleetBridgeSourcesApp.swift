import AppKit
import Carbon
import CoreFoundation
import FleetBridgeCore
import FleetBridgeMacTransport
import ServiceManagement
import SwiftUI

@main
enum FleetBridgeSourcesApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = SourcesDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class SourcesDelegate: NSObject, NSApplicationDelegate {
    private var lock: ServiceInstanceLock?
    private var window: NSWindow?
    private var musicWorker: Task<Void, Never>?
    private var calendarWorker: Task<Void, Never>?
    private let model = SourcesSettingsModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let startupEvent = NSAppleEventManager.shared().currentAppleEvent
        let loginEvent = startupEvent?.eventID == kAEOpenApplication &&
            startupEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let registration = SMAppService.mainApp.status
        let launchedAtLogin = loginEvent || (startupEvent == nil && registration == .enabled)

        do {
            lock = try ServiceInstanceLock(directory: model.files.directory)
        } catch ServiceLockError.busy {
            NSApp.terminate(nil)
            return
        } catch {
            model.failure = "Unable to open the private FleetBridge Sources folder"
        }

        model.reloadSettings()
        if ProcessInfo.processInfo.arguments.contains("--configure") || !launchedAtLogin {
            showWindow()
        }
        guard lock != nil else { return }
        musicWorker = Task { [model] in
            let clock = ContinuousClock()
            var nextRead = clock.now
            while !Task.isCancelled {
                // Run together in one loop so a slow poll can't overlap a playback request.
                if clock.now >= nextRead {
                    model.refreshLoginStatus()
                    let startup = model.startup
                    model.sourceStatus = await model.musicPublisher.refresh(startup: startup)
                    nextRead = clock.now.advanced(by: .seconds(3))
                }
                await model.musicPublisher.drainRequests(startup: model.startup)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        calendarWorker = Task { [model] in
            while !Task.isCancelled {
                await model.refreshCalendar()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.reloadSettings()
    }

    func applicationWillTerminate(_ notification: Notification) {
        musicWorker?.cancel()
        calendarWorker?.cancel()
        if lock != nil {
            model.files.clearMusicPublications()
            model.calendarPublisher.clear()
        }
    }

    private func showWindow() {
        if window == nil {
            let newWindow = NSWindow(contentViewController: NSHostingController(rootView: SourcesSettingsView(model: model)))
            newWindow.title = "FleetBridge Sources"
            newWindow.styleMask = [.titled, .closable]
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            window = newWindow
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

@MainActor
private final class SourcesSettingsModel: ObservableObject {
    let files = SourceFiles.live
    private let musicSource = AppleMusicSource()
    private let calendarSource = EventKitCalendarSource()
    lazy var musicPublisher = MusicPublisher(files: files, source: musicSource)
    lazy var calendarPublisher = CalendarPublisher(files: files, source: calendarSource)
    @Published private(set) var musicSettings = MusicSettings(enabled: false, allowControls: false, shareMusic: false)
    @Published private(set) var calendarSettings = CalendarSettings.disconnected
    @Published private(set) var musicConnecting = false
    @Published private(set) var calendarConnecting = false
    @Published private(set) var startup: MusicStartup = .manual
    @Published private(set) var calendar = CalendarInfo(status: "Calendar is disconnected")
    @Published var sourceStatus = "Apple Music is disconnected"
    @Published var failure: String?

    var hasConnectedSource: Bool { musicSettings.enabled || calendarSettings.enabled }

    func reloadSettings() {
        refreshLoginStatus()
        do {
            musicSettings = try files.settings() ?? .init(enabled: false, allowControls: false, shareMusic: false)
            if musicSettings.enabled, musicSettings.lookupArtwork == nil,
               let legacyChoice = Self.legacyArtworkChoice {
                var migrated = musicSettings
                migrated.lookupArtwork = legacyChoice
                _ = saveMusic(migrated)
            }
        } catch {
            failure = "Unable to read Apple Music settings"
        }
        do {
            calendarSettings = try files.calendarSettings() ?? .disconnected
        } catch {
            failure = "Unable to read Calendar settings"
        }
    }

    func connectMusic() {
        guard !musicConnecting else { return }
        failure = nil
        musicConnecting = true
        let previous = try? files.settingsSnapshot()
        Task {
            defer { musicConnecting = false }
            let reason = await musicSource.connect()
            guard (try? files.settingsSnapshot())?.revision == previous?.revision else { return }
            if let reason {
                failure = reason
                return
            }
            let firstConnection = !hasConnectedSource
            if !musicSettings.enabled, saveMusic(.connecting(previous: previous?.settings, legacyFiles: .legacy,
                                                        legacyArtworkChoice: Self.legacyArtworkChoice)),
               firstConnection {
                setLaunchAtLogin(true)
            }
        }
    }

    func disconnectMusic() {
        var next = musicSettings
        next.enabled = false
        next.allowControls = false
        guard saveMusic(next) else { return }
        sourceStatus = "Apple Music is disconnected"
        unregisterIfDisconnected()
    }

    func setMusicSharing(_ share: Bool) {
        guard musicSettings.enabled else { return }
        var next = musicSettings
        next.shareMusic = share
        if !share { next.allowControls = false }
        _ = saveMusic(next)
    }

    func setArtworkLookup(_ enabled: Bool) {
        guard musicSettings.enabled else { return }
        var next = musicSettings
        next.lookupArtwork = enabled
        _ = saveMusic(next)
    }

    func setControls(_ allow: Bool) {
        guard musicSettings.enabled, musicSettings.shareMusic else { return }
        var next = musicSettings
        next.allowControls = allow
        _ = saveMusic(next)
    }

    func connectCalendar() {
        guard !calendarConnecting else { return }
        failure = nil
        calendarConnecting = true
        let previous = try? files.calendarSettingsSnapshot()
        Task {
            defer { calendarConnecting = false }
            let reason = await calendarSource.connect()
            guard (try? files.calendarSettingsSnapshot())?.revision == previous?.revision else { return }
            if let reason {
                failure = reason
                return
            }
            let firstConnection = !hasConnectedSource
            if !calendarSettings.enabled {
                guard saveCalendar(.connecting(previous: previous?.settings, legacyFiles: .legacy)) else { return }
                if firstConnection { setLaunchAtLogin(true) }
            }
            await refreshCalendar()
        }
    }

    func disconnectCalendar() {
        var next = calendarSettings
        next.enabled = false
        next.shareCalendar = false
        guard saveCalendar(next) else { return }
        calendarPublisher.clear()
        calendar = CalendarInfo(status: "Calendar is disconnected")
        unregisterIfDisconnected()
    }

    func setCalendarSharing(_ share: Bool) {
        guard calendarSettings.enabled else { return }
        var next = calendarSettings
        next.shareCalendar = share
        _ = saveCalendar(next)
    }

    func setCalendarSelected(_ id: String, selected: Bool) {
        guard calendarSettings.enabled, calendarSettings.shareCalendar else { return }
        var next = calendarSettings
        if selected {
            guard !next.calendarIDs.contains(id), next.calendarIDs.count < 128 else { return }
            next.calendarIDs.append(id)
        } else {
            next.calendarIDs.removeAll { $0 == id }
        }
        _ = saveCalendar(next)
    }

    func refreshCalendar() async {
        calendar = await calendarPublisher.refresh(startup: startup)
    }

    private func unregisterIfDisconnected() {
        if !hasConnectedSource { setLaunchAtLogin(false) }
    }

    func setLaunchAtLogin(_ enable: Bool) {
        failure = nil
        defer { refreshLoginStatus() }
        let service = SMAppService.mainApp
        do {
            if enable {
                if service.status == .notRegistered || service.status == .notFound {
                    try service.register()
                }
            } else if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            }
        } catch {
            if service.status != .requiresApproval {
                failure = "Unable to change the login item. Check System Settings or move FleetBridge Sources to Applications and reopen it."
            }
        }
    }

    private func saveMusic(_ new: MusicSettings) -> Bool {
        failure = nil
        do {
            try files.save(new)
            musicSettings = new
            if !new.enabled || new.lookupArtwork != true {
                musicPublisher.discardCatalogArtwork()
            }
            return true
        } catch {
            failure = "Unable to save Apple Music settings"
            return false
        }
    }

    private func saveCalendar(_ new: CalendarSettings) -> Bool {
        failure = nil
        // Withdraw the old selection before applying the new one.
        files.remove("calendar.json")
        do {
            try files.save(new)
            calendarSettings = new.normalized
            return true
        } catch {
            failure = "Unable to save Calendar settings"
            return false
        }
    }

    private static var legacyArtworkChoice: Bool? {
        let old = UserDefaults.standard.persistentDomain(forName: "dev.wokintosh.dashboard")
        guard let value = old?["wokintosh.catalogArtworkEnabled"] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    func refreshLoginStatus() {
        switch SMAppService.mainApp.status {
        case .enabled: startup = .atLogin
        case .requiresApproval: startup = .approvalRequired
        default: startup = .manual
        }
    }
}

private struct SourcesSettingsView: View {
    @ObservedObject var model: SourcesSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            music
            Divider()
            calendars
            Divider()
            Toggle("Open at login", isOn: Binding(
                get: { model.startup == .atLogin || model.startup == .approvalRequired },
                set: model.setLaunchAtLogin
            ))
            .disabled(!model.hasConnectedSource)
            if model.startup == .approvalRequired {
                Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let failure = model.failure {
                Text(failure).foregroundStyle(.red)
            }
        }
        .padding(24)
        .frame(width: 500)
    }

    private var music: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Apple Music").font(.title2.weight(.semibold))
            HStack {
                Text(model.sourceStatus).foregroundStyle(.secondary)
                Spacer()
                if model.musicSettings.enabled {
                    Button("Disconnect", action: model.disconnectMusic)
                    Button("Reconnect", action: model.connectMusic).disabled(model.musicConnecting)
                } else {
                    Button("Connect Apple Music", action: model.connectMusic).disabled(model.musicConnecting)
                }
            }
            Toggle("Share Now Playing with connected FleetBridge clients", isOn: Binding(
                get: { model.musicSettings.shareMusic }, set: model.setMusicSharing
            ))
            .disabled(!model.musicSettings.enabled)
            Toggle("Allow remote playback control", isOn: Binding(
                get: { model.musicSettings.allowControls }, set: model.setControls
            ))
            .disabled(!model.musicSettings.enabled || !model.musicSettings.shareMusic)
            .help("Allows connected FleetBridge clients to play, pause, or skip Apple Music on this Mac.")
            Toggle("Look up missing artwork in Apple’s catalog", isOn: Binding(
                get: { model.musicSettings.lookupArtwork == true }, set: model.setArtworkLookup
            ))
            .disabled(!model.musicSettings.enabled)
            .help("Sends the current song, artist, and album names to Apple when Music has no cover.")
        }
    }

    private var calendars: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Calendar").font(.title2.weight(.semibold))
            HStack {
                Text(model.calendar.status).foregroundStyle(.secondary)
                Spacer()
                if model.calendarSettings.enabled {
                    Button("Disconnect", action: model.disconnectCalendar)
                    if !model.calendar.authorized {
                        Button("Reconnect", action: model.connectCalendar).disabled(model.calendarConnecting)
                    }
                } else {
                    Button("Connect Calendar", action: model.connectCalendar).disabled(model.calendarConnecting)
                }
            }
            Toggle("Share selected calendars with connected FleetBridge clients", isOn: Binding(
                get: { model.calendarSettings.shareCalendar }, set: model.setCalendarSharing
            ))
            .disabled(!model.calendarSettings.enabled || !model.calendar.authorized)
            if model.calendarSettings.enabled && model.calendarSettings.shareCalendar && model.calendar.authorized {
                if model.calendar.calendars.isEmpty {
                    Text("No calendars are available to share.").foregroundStyle(.secondary)
                } else {
                    calendarSelection
                }
            }
        }
    }

    private var calendarSelection: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.calendar.calendars) { calendar in
                    Toggle(isOn: Binding(
                        get: { model.calendarSettings.calendarIDs.contains(calendar.id) },
                        set: { model.setCalendarSelected(calendar.id, selected: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(calendar.title)
                            Text(calendar.sourceTitle).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(model.calendarSettings.calendarIDs.count >= 128 &&
                              !model.calendarSettings.calendarIDs.contains(calendar.id))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(150, Double(model.calendar.calendars.count) * 35))
    }
}
