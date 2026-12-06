import AppKit
import Carbon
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
    private var worker: Task<Void, Never>?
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
        worker = Task { [model] in
            let clock = ContinuousClock()
            var nextRead = clock.now
            while !Task.isCancelled {
                // Run together in one loop so a slow poll can't overlap a playback request.
                if clock.now >= nextRead {
                    model.refreshLoginStatus()
                    let startup = model.startup
                    model.sourceStatus = await model.publisher.refresh(startup: startup)
                    nextRead = clock.now.advanced(by: .seconds(3))
                }
                await model.publisher.drainRequests()
                try? await Task.sleep(for: .milliseconds(500))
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
        worker?.cancel()
        if lock != nil { model.files.remove("music.json") }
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
    let files = MusicFiles.live
    private let source = AppleMusicSource()
    lazy var publisher = MusicPublisher(files: files, source: source)
    @Published private(set) var settings = MusicSettings(enabled: false, allowControls: false)
    @Published private(set) var connecting = false
    @Published private(set) var startup: MusicStartup = .manual
    @Published var sourceStatus = "Apple Music sharing is off"
    @Published var failure: String?

    func reloadSettings() {
        refreshLoginStatus()
        do {
            settings = try files.settings() ?? .init(enabled: false, allowControls: false)
        } catch {
            failure = "Unable to read Apple Music sharing settings"
        }
    }

    func connect() {
        guard !connecting else { return }
        failure = nil
        connecting = true
        let previousRevision = (try? files.settingsSnapshot())?.revision
        Task {
            defer { connecting = false }
            let reason = await source.connect()
            guard (try? files.settingsSnapshot())?.revision == previousRevision else { return }
            if let reason {
                failure = reason
                return
            }
            if !settings.enabled, save(.init(enabled: true, allowControls: false)) {
                setLaunchAtLogin(true)
            }
        }
    }

    func disconnect() {
        guard save(.init(enabled: false, allowControls: false)) else { return }
        files.remove("music.json")
        sourceStatus = "Apple Music sharing is off"
        if startup == .atLogin || startup == .approvalRequired { setLaunchAtLogin(false) }
    }

    func setControls(_ allow: Bool) {
        guard settings.enabled else { return }
        if save(.init(enabled: true, allowControls: allow)) { files.remove("music.json") }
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

    private func save(_ new: MusicSettings) -> Bool {
        failure = nil
        do {
            try files.save(new)
            settings = new
            return true
        } catch {
            failure = "Unable to save Apple Music sharing settings"
            return false
        }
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
            Text("Apple Music").font(.title2.weight(.semibold))
            Text("Share Now Playing from this Mac with FleetBridge.")
                .foregroundStyle(.secondary)

            HStack {
                Text(model.sourceStatus)
                Spacer()
                if model.settings.enabled {
                    Button("Disconnect", action: model.disconnect)
                    Button("Reconnect", action: model.connect).disabled(model.connecting)
                } else {
                    Button("Connect Apple Music", action: model.connect)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.connecting)
                }
            }

            Divider()
            Toggle("Allow remote playback control", isOn: Binding(
                get: { model.settings.allowControls }, set: model.setControls
            ))
            .disabled(!model.settings.enabled)
            Text("Trusted FleetBridge desktop clients using your SSH account can play, pause, or skip Apple Music on this Mac.")
                .foregroundStyle(.secondary)

            Toggle("Open at login", isOn: Binding(
                get: { model.startup == .atLogin || model.startup == .approvalRequired },
                set: model.setLaunchAtLogin
            ))
            .disabled(!model.settings.enabled)
            if model.startup == .approvalRequired {
                Button("Approve in Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
            if let failure = model.failure {
                Text(failure).foregroundStyle(.red)
            }
        }
        .padding(24)
        .frame(width: 475)
    }
}
