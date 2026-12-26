import AppKit
@preconcurrency import CalGateCalDAV
@preconcurrency import CalGateCore
import CalGateEventKit
import CalGateUI
import SwiftUI

/// Choices kept in the app's preferences.
enum Preferences {
    private static let defaults = UserDefaults.standard
    /// Controls the cal-gate on another Mac instead of using this Mac's calendars.
    static var usesOtherMac: Bool {
        get { defaults.bool(forKey: "usesOtherMac") }
        set { defaults.set(newValue, forKey: "usesOtherMac") }
    }
    /// Opens the human socket, so another Mac can approve and configure over SSH. Off unless asked for.
    static var allowsControl: Bool {
        get { defaults.bool(forKey: "allowsControlFromOtherMac") }
        set { defaults.set(newValue, forKey: "allowsControlFromOtherMac") }
    }
    static var setupDone: Bool {
        get { defaults.bool(forKey: "setupDone") }
        set { defaults.set(newValue, forKey: "setupDone") }
    }
    /// Where the user chose to run cal-gate although it is not in an Applications folder.
    static var acceptedLocation: String? {
        get { defaults.string(forKey: "acceptedLocation") }
        set { defaults.set(newValue, forKey: "acceptedLocation") }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let startup = StartupSettings()
    private let updates = Updates()
    private var controller: AppController!
    private var gate: LocalGate?
    private var connection: PeerLink?
    private var quitting = false
    private var atLogin = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // First: the event that says so is gone after an alert.
        atLogin = !startup.shouldShowWindow()
        // A second copy would compete for the sockets and the data; hand over to the running one instead.
        let me = ProcessInfo.processInfo.processIdentifier
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first(where: { $0.processIdentifier != me }) {
            handOver(to: other)
            return
        }
        guard atLogin || acceptsLocation() else {
            NSApp.terminate(nil)
            return
        }
        let model = GateModel(device: "the user (\(Host.current().localizedName ?? "this Mac"))")
        if Preferences.usesOtherMac { showOtherMac(model) } else { showThisMac(model) }
        installAppMenus(name: "cal-gate", controller: controller!,
                        updates: updates.enabled ? updates : nil, checkForUpdates: #selector(Updates.check))
    }

    /// Shows the window of the copy that is running, then quits this one.
    private func handOver(to other: NSRunningApplication) {
        guard !atLogin, let url = other.bundleURL else { return NSApp.terminate(nil) }
        let path = { (url: URL) in (url.resolvingSymlinksInPath().path as NSString).abbreviatingWithTildeInPath }
        if let why = Launch.otherCopy(path: path(url), mine: path(Bundle.main.bundleURL), version: Updates.version) {
            let version = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            _ = ask("cal-gate \(version.map { "\($0) " } ?? "")is already running", why, buttons: ["OK"])
        }
        // Opening it again makes it show its window; activating it alone does not.
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// False when the user would rather move the app first. Copies without updates, such as ones built here, may be anywhere.
    private func acceptsLocation() -> Bool {
        let path = Bundle.main.bundlePath
        guard updates.enabled, path != Preferences.acceptedLocation, Launch.isMisplaced(path, home: NSHomeDirectory()) else { return true }
        let answer = ask("Move cal-gate to your Applications folder first",
                         "From where it is now, updates and launch at login may not work. Quit, move cal-gate to Applications in Finder, then open it again.",
                         buttons: ["Quit", "Continue anyway"])
        guard answer == .alertSecondButtonReturn else { return false }
        Preferences.acceptedLocation = path
        return true
    }

    private func ask(_ title: String, _ text: String, buttons: [String]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }

    private func showWindow(ready: Bool, setup: GateTab) {
        let start = Launch.window(atLogin: atLogin, ready: ready, setup: setup)
        controller.nav.tab = start.tab
        if start.opens { controller.showWindow() }
    }

    private func showThisMac(_ model: GateModel) {
        let gate = LocalGate(model: model)
        self.gate = gate
        let actions = LocalActions(
            requestAccess: { Task { await gate.requestAccess() } },
            openPrivacy: {
                let access = EventKitStore.accessState
                let page = AccessHelp.settingsPage(calendars: access.events, reminders: access.reminders)
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)")!)
            },
            showDataFolder: { NSWorkspace.shared.open(Paths.dataDirectory) },
            showSkill: { [weak self] in self?.showSkill() },
            requestNotifications: { [weak self] in await self?.controller.requestNotifications() },
            finishSetup: { Preferences.setupDone = true })
        controller = AppController(name: "cal-gate", model: model, actions: actions,
                                   settingsExtra: ThisMacSettings(model: model, gate: gate, startup: startup, updates: updates,
                                                                  actions: actions, useOtherMac: { [weak self] in self?.use(otherMac: true) }),
                                   banner: { gate.host.problem }, extraMenu: { [weak self] in self?.updateItem() ?? [] })
        gate.start()
        showWindow(ready: Preferences.setupDone, setup: .setup)
    }

    private func showOtherMac(_ model: GateModel) {
        let link = PeerLink(model: model)
        connection = link
        controller = AppController(name: "cal-gate", model: model, actions: nil,
                                   settingsExtra: OtherMacSettings(model: model, connection: link, startup: startup, updates: updates,
                                                                   useThisMac: { [weak self] in self?.use(otherMac: false) }),
                                   banner: { link.model.connected ? link.model.host?.problem : link.state },
                                   extraMenu: { [weak self] in
                                       guard let self else { return [] }
                                       let item = NSMenuItem(title: link.wanted ? "Disconnect" : "Connect", action: #selector(self.toggleConnection), keyEquivalent: "")
                                       item.target = self
                                       return [NSMenuItem(title: link.state, action: nil, keyEquivalent: ""), item] + self.updateItem()
                                   })
        Task { await controller.requestNotifications() }
        let configured = !link.settings.host.isEmpty
        if configured { link.connect() }
        showWindow(ready: configured, setup: .settings)
    }

    private func updateItem() -> [NSMenuItem] {
        guard let version = updates.available else { return [] }
        let item = NSMenuItem(title: "Update to \(version)…", action: #selector(Updates.check), keyEquivalent: "")
        item.target = updates
        return [item]
    }

    @objc private func toggleConnection() {
        guard let connection else { return }
        if connection.wanted { connection.disconnect() } else { connection.connect() }
    }

    private func showSkill() {
        guard let url = Bundle.main.url(forResource: "SKILL", withExtension: "md") else { return }
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                configuration: NSWorkspace.OpenConfiguration())
    }

    /// Switches between this Mac's calendars and another Mac's by reopening the app, so nothing of the old mode stays.
    private func use(otherMac: Bool) {
        Preferences.usesOtherMac = otherMac
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "sh",
                             "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundlePath]
        guard (try? process.run()) != nil else { return }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showWindow()
        return true
    }
    /// Access is often turned on in System Settings, and macOS does not reliably tell.
    func applicationDidBecomeActive(_ notification: Notification) { gate?.checkAccess() }
    /// A change that was approved is finished before the app quits, also when an update restarts it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let gate else { return .terminateNow }
        if quitting { return .terminateLater }
        quitting = true
        var answered = false
        let quit = { if !answered { answered = true; sender.reply(toApplicationShouldTerminate: true) } }
        gate.finish { DispatchQueue.main.async(execute: quit) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: quit)
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        gate?.stop()
        connection?.disconnect()
    }
}

/// The engine, stores and sockets of this Mac.
@MainActor
final class LocalGate: ObservableObject {
    let host = ThisMac()
    @Published private(set) var allowsControl = false
    @Published private(set) var controlError: String?
    private let model: GateModel
    private let hub = UpdateHub()
    private let calDAV: CalDAVAccountManager
    private var store: EventKitStore?
    private var engine: Engine?
    private var agentServer: SocketServer?
    private var humanServer: SocketServer?
    private var timers: [Timer] = []
    private var access = LastSeen(EventKitStore.accessState)

    init(model: GateModel) {
        self.model = model
        calDAV = CalDAVAccountManager(file: AccountFile(url: Paths.dataDirectory.appendingPathComponent("caldav-accounts.json")),
                                      credentials: FileCredentialStore(directory: Paths.dataDirectory.appendingPathComponent("caldav")))
        calDAV.onChange = { [hub] in hub.fire() }
    }

    func start() {
        do { try open() } catch {
            host.setStartError("cal-gate could not start: \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            model.objectWillChange.send()
        }
    }

    private func open() throws {
        // Before the database is opened: another cal-gate (an older copy) must not share it.
        try SocketServer.refuseIfRunning(Paths.agentSocket)
        try FileManager.default.createDirectory(at: Paths.dataDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Also when the folder already existed with wider permissions: passwords and the change log live here.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Paths.dataDirectory.path)
        let store = EventKitStore()
        let practice = PracticeCalendar.makeStore()
        let combined = CompositeStore(primary: store, others: [(prefix: CalDAVStore.prefix, store: calDAV.store),
                                                               (prefix: PracticeCalendar.prefix, store: practice)])
        let engine = Engine(store: combined, persistence: try Persistence(db: try Database(path: Paths.database)), practice: practice)
        engine.onUpdate = { [hub] in hub.fire() }
        combined.onChange = { [weak self] in self?.calendarsChanged() }
        try engine.refreshCalendars()
        let agent = SocketServer(path: Paths.agentSocket, dirMode: 0o700, router: Router(engine: engine, role: .agent, updates: hub))
        try agent.start()
        self.store = store
        self.engine = engine
        agentServer = agent
        model.attach(LocalHumanAPI(router: Router(engine: engine, role: .human, updates: hub, accounts: calDAV, host: host)))
        let manager = calDAV, setup = host.setup, hub = self.hub
        timers = [
            Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in DispatchQueue.global().async { try? engine.expireAndPrune() } },
            Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in manager.refresh() },
        ]
        timers.forEach { $0.tolerance = $0.timeInterval / 4 }
        DispatchQueue.global().async {
            try? engine.expireAndPrune()
            // After an app update, the tool and skills the user installed follow it.
            setup.updateInstalled()
            hub.fire()
        }
        manager.refresh()
        if Preferences.allowsControl { setAllowsControl(true) } else { try? FileManager.default.removeItem(atPath: Paths.humanToken) }
    }

    /// Opens or closes the socket another Mac uses. Closing ends open connections and forgets the token.
    func setAllowsControl(_ on: Bool) {
        controlError = nil
        if on, humanServer == nil, let engine {
            let server = SocketServer(path: Paths.humanSocket, dirMode: 0o700,
                                      router: Router(engine: engine, role: .human, updates: hub, accounts: calDAV, host: host),
                                      tokenPath: Paths.humanToken)
            do {
                try server.start()
                humanServer = server
            } catch { controlError = "Could not allow control from another Mac: \(error)" }
        } else if !on {
            humanServer?.stop()
            humanServer = nil
            try? FileManager.default.removeItem(atPath: Paths.humanToken)
        }
        allowsControl = humanServer != nil
        Preferences.allowsControl = on
    }

    func requestAccess() async {
        guard let store else { return }
        // Privacy prompts attach to the active app; an accessory app in the background can leave them hidden.
        NSApp.activate(ignoringOtherApps: true)
        await store.requestAccess()
        _ = access.differs(EventKitStore.accessState)
        accessChanged()
    }

    /// Reads the calendars again when access is not what it was; otherwise does nothing.
    func checkAccess() {
        if access.differs(EventKitStore.accessState) { accessChanged() }
    }

    /// A store created before access was granted does not see calendars until reset. The reset is one piece of work on
    /// the engine's queue, so it waits for a change that is being made and no other work comes between.
    private func accessChanged() {
        guard let store, let engine else { return }
        engine.finishWork { [weak self] in
            store.requestReset()
            _ = store.calendars()
            self?.calendarsChanged()
        }
    }

    /// Calendars were added, removed or edited outside cal-gate: refresh levels and tell every window.
    private nonisolated func calendarsChanged() {
        Task { @MainActor [weak self] in
            guard let self, let engine = self.engine else { return }
            let hub = self.hub
            DispatchQueue.global().async {
                try? engine.refreshCalendars()
                hub.fire()
            }
        }
    }

    /// Takes no more requests, then calls `done` when the change being made is finished.
    func finish(_ done: @escaping () -> Void) {
        stop()
        guard let engine else { return done() }
        engine.close(done)
    }

    func stop() {
        timers.forEach { $0.invalidate() }
        agentServer?.stop()
        humanServer?.stop()
    }
}

struct ThisMacSettings: View {
    @ObservedObject var model: GateModel
    @ObservedObject var gate: LocalGate
    @ObservedObject var startup: StartupSettings
    @ObservedObject var updates: Updates
    let actions: LocalActions
    let useOtherMac: () -> Void

    var body: some View {
        HostSettingsView(model: model, actions: actions)
        Section("This Mac") { StartupSettingsView(settings: startup) }
        UpdatesSection(updates: updates)
        Section {
            Toggle(isOn: Binding(get: { gate.allowsControl }, set: { gate.setAllowsControl($0) })) {
                Text("Allow control from another Mac")
                Text("Lets cal-gate on another Mac approve and change settings here, over your own SSH login. Leave it off if you have one Mac.")
            }
            if let error = gate.controlError { Notice(error: error) }
            LabeledContent {
                Button("Control another Mac", action: useOtherMac)
            } label: {
                Text("Calendars on another Mac")
                Text("Shows that Mac's requests here instead. Agents on this Mac then have no calendar access. Reopens the app.")
            }
        } header: {
            Text("Second Mac (optional)")
        }
    }
}

struct OtherMacSettings: View {
    @ObservedObject var model: GateModel
    @ObservedObject var connection: PeerLink
    @ObservedObject var startup: StartupSettings
    @ObservedObject var updates: Updates
    let useThisMac: () -> Void

    var body: some View {
        ConnectionSettingsView(connection: connection, useThisMac: useThisMac)
        HostSettingsView(model: model, actions: nil)
        Section("This Mac") { StartupSettingsView(settings: startup) }
        UpdatesSection(updates: updates)
    }
}

// Writing to an ssh process or socket that just closed must not kill the app.
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
