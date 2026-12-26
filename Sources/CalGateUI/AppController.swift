import AppKit
import CalGateCore
import Combine
import SwiftUI
import UserNotifications

/// Sidebar of the main window. It sits in an AppKit split view item so the toolbar separator lines up with its edge.
struct SidebarView: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let showsSetup: Bool

    var body: some View {
        List(selection: Binding(get: { nav.tab }, set: { if let t = $0 { nav.tab = t } })) {
            Section("Requests") {
                Label(GateTab.pending.title, systemImage: "tray").badge(model.pending.count).tag(GateTab.pending)
                Label(GateTab.history.title, systemImage: "clock").tag(GateTab.history)
            }
            Section("Agent changes") {
                let questions = model.undoQuestions.count, results = model.undoResults.values.filter(\.needsReading).count
                Label(GateTab.log.title, systemImage: "list.bullet.rectangle").badge(questions + results)
                    .accessibilityLabel([GateTab.log.title, Describe.undosWaiting(questions: questions, results: results)].filter { !$0.isEmpty }.joined(separator: ", "))
                    .tag(GateTab.log)
            }
            Section("Setup") {
                if showsSetup { Label(GateTab.setup.title, systemImage: "checklist").tag(GateTab.setup) }
                Label(GateTab.calendars.title, systemImage: "calendar").tag(GateTab.calendars)
                Label(GateTab.settings.title, systemImage: "gearshape").tag(GateTab.settings)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            if !model.connected {
                Notice("Not connected", symbol: "bolt.horizontal.circle", color: .orange)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
    }
}

/// Content of the selected sidebar item, with warning and error strips above it.
struct DetailView<Extra: View>: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let banner: String?
    let actions: LocalActions?
    let extra: Extra

    var body: some View {
        VStack(spacing: 0) {
            if let banner {
                NoticeBar(text: banner, symbol: "exclamationmark.triangle.fill", color: .orange) { EmptyView() }
            }
            if let error = model.lastError ?? model.loadError {
                NoticeBar(text: error, symbol: "xmark.octagon.fill", color: .red) {
                    Button("Dismiss") { model.dismissError() }.buttonStyle(.link)
                }
            }
            switch nav.tab {
            case .setup: if let actions { SetupView(model: model, nav: nav, actions: actions) }
            case .pending: RequestsView(model: model, nav: nav)
            case .history: HistoryView(model: model, nav: nav)
            case .log: LogView(model: model, nav: nav)
            case .calendars: CalendarsView(model: model)
            case .settings: GateSettingsView(model: model, extra: extra)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Menu bar item, main window and notifications for one GateModel, on this Mac or on another one.
/// No Dock icon, closing the window keeps running, reopening shows the window.
/// While the window is open the app becomes a regular app (Dock icon, app menu with Quit at the top left);
/// closing it returns to menu bar only.
@MainActor
public final class AppController: NSObject, NSMenuDelegate, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
    public let model: GateModel
    public let nav = Navigation()
    /// In the order of the sidebar.
    let tabs: [GateTab]
    private let name: String
    private var window: NSWindow!
    private let split = NSSplitViewController()
    private var item: NSStatusItem!
    private var bag = Set<AnyCancellable>()
    private var notified = Set<String>()
    private let extraMenu: () -> [NSMenuItem]

    public init<Extra: View>(name: String, model: GateModel, actions: LocalActions?, settingsExtra: Extra, banner: @escaping () -> String? = { nil },
                             extraMenu: @escaping () -> [NSMenuItem] = { [] }) {
        self.name = name
        tabs = [.pending, .history, .log] + (actions == nil ? [] : [.setup]) + [.calendars, .settings]
        self.model = model
        self.extraMenu = extraMenu
        super.init()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 680),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = name
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .line
        // The sidebar starts below one full-width toolbar. A full-height sidebar with a tracking separator
        // leaves AppKit's titlebar split about 3 points left of the divider, a visible step at the corner.
        let sidebar = NSHostingController(rootView: SidebarView(model: model, nav: nav, showsSetup: actions != nil))
        sidebar.sizingOptions = []
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = 180
        sidebarItem.maximumThickness = 280
        sidebarItem.allowsFullHeightLayout = false
        let detail = NSHostingController(rootView: BannerHost(model: model, nav: nav, banner: banner, actions: actions, extra: settingsExtra))
        detail.sizingOptions = []
        let detailItem = NSSplitViewItem(viewController: detail)
        detailItem.minimumThickness = 720
        split.splitView.dividerStyle = .thin
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(detailItem)
        window.contentViewController = split
        let toolbar = NSToolbar(identifier: "\(name) main toolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.contentMinSize = NSSize(width: 920, height: 540)
        window.setContentSize(NSSize(width: 1100, height: 680))
        split.view.layoutSubtreeIfNeeded()
        split.splitView.setPosition(210, ofDividerAt: 0)
        split.splitView.autosaveName = "\(name) sidebar"
        window.center()
        window.setFrameAutosaveName("\(name) main window")
        nav.$tab.receive(on: RunLoop.main).sink { [weak self] tab in self?.window.title = tab.title }.store(in: &bag)
        window.delegate = self
        nav.watch(window).store(in: &bag)

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusIcon(description: name)
        item.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        menu.closesWhenTheZoneChanges(in: model).store(in: &bag)
        model.$pending.receive(on: RunLoop.main).sink { [weak self] p in
            guard let self else { return }
            self.updateCount(p.count)
            // Losing the connection empties the list too, but decides nothing.
            if self.model.loaded { self.nav.keepReviews(of: self.model.pending) }
        }.store(in: &bag)

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let approve = UNNotificationAction(identifier: "APPROVE", title: "Approve")
        let deny = UNNotificationAction(identifier: "DENY", title: "Deny", options: [.destructive])
        let review = UNNotificationAction(identifier: "REVIEW", title: "Review", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "REQUEST", actions: [approve, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: "REQUEST_REVIEW", actions: [review, deny], intentIdentifiers: []),
        ])
        model.onNewPending = { [weak self] fresh in self?.notify(fresh) }
    }

    /// Asks macOS for permission to notify and waits for the answer; asking again after an answer does nothing.
    public func requestNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    public func showWindow(tab: GateTab? = nil, request: String? = nil) {
        if let tab { nav.tab = tab }
        if let request { nav.request = request }
        if nav.tab == .pending { nav.selectFirst(of: model.pending) }
        nav.opened()
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        nav.windowOpen = false
        // The outcome of an old request is not where the next look should start.
        if let id = nav.request, !model.pending.contains(where: { $0.id == id }) { nav.request = nil }
    }

    private func updateCount(_ count: Int) {
        item.button?.title = count > 0 ? " \(count)" : ""
        item.button?.setAccessibilityLabel(count > 0 ? "\(name), \(count) waiting" : name)
    }

    // MARK: Toolbar

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarButton, .flexibleSpace]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    private static let sidebarButton = NSToolbarItem.Identifier("sidebar")

    /// AppKit's own toggle-sidebar item is not shown when the sidebar starts below the toolbar.
    public func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                        willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard id == Self.sidebarButton else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Show or hide the sidebar")
        item.label = "Sidebar"
        item.toolTip = "Show or hide the sidebar"
        item.isBordered = true
        item.target = split
        item.action = #selector(NSSplitViewController.toggleSidebar(_:))
        return item
    }

    // MARK: Menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if model.pending.isEmpty {
            let title: String
            switch model.unknown {
            case nil: title = "No requests waiting"
            case .loading: title = "Checking for requests…"
            case .unavailable: title = "Can't check for requests"
            }
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        } else {
            menu.addItem(withTitle: "Waiting for approval", action: nil, keyEquivalent: "")
            for r in model.pending {
                let row = NSMenuItem(title: "\(Describe.request(r, model: model))  (\(Describe.agent(r.agent)))", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                // Approving straight from the menu is offered only when the row above says everything the request does.
                let direct = offersApproval(r) ? [("Approve", #selector(approveItem(_:)))] : []
                for (title, action) in direct + [("Deny", #selector(denyItem(_:))), ("Show details", #selector(showItem(_:)))] {
                    let a = sub.addItem(withTitle: title, action: action, keyEquivalent: "")
                    a.target = self; a.representedObject = ShownLine(id: r.id)
                }
                row.submenu = sub
                menu.addItem(row)
            }
        }
        menu.addItem(.separator())
        let show = menu.addItem(withTitle: "Show \(name)", action: #selector(showFromMenu), keyEquivalent: "")
        show.target = self
        for extra in extraMenu() { menu.addItem(extra) }
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
    }

    @objc private func approveItem(_ sender: NSMenuItem) { if let line = sender.representedObject as? ShownLine { approveFromLine(line) } }
    @objc private func denyItem(_ sender: NSMenuItem) { if let line = sender.representedObject as? ShownLine { model.deny(line.id) } }
    @objc private func showItem(_ sender: NSMenuItem) { showWindow(tab: .pending, request: (sender.representedObject as? ShownLine)?.id) }
    @objc public func showFromMenu() { showWindow() }
    @objc func showSettings() { showWindow(tab: .settings) }
    @objc func showTab(_ sender: NSMenuItem) { showWindow(tab: tabs[sender.tag]) }

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(showTab(_:)) { item.state = tabs[item.tag] == nav.tab ? .on : .off }
        return true
    }

    /// The line says everything, and the user has not started to change the request in the window.
    private func offersApproval(_ r: RequestRecord) -> Bool { model.canApproveFromLine(r) && !nav.isEdited(r) }

    /// Approves a request whose one line was on screen. Opens it instead when that line no longer says everything.
    private func approveFromLine(_ line: ShownLine) {
        let id = line.id
        guard let r = model.approvable(line), offersApproval(r), case .createEvent(let fields)? = r.operations.first else {
            showWindow(tab: .pending, request: id)
            return
        }
        model.approve(id) { [weak self] result in
            guard let problem = Describe.problem(result) else { return }
            let title = Describe.quoted(fields.title ?? "untitled")
            let unclear = (try? result.get()).map(Describe.unclear) ?? false
            self?.notifyNotAdded(id, title: unclear ? "\(title) may have been added" : "Not added: \(title)", problem)
        }
    }

    // MARK: Notifications

    /// Without the window nobody would see that an approval changed nothing, or that nobody knows. The window opens when macOS shows no notifications.
    private func notifyNotAdded(_ id: String, title: String, _ problem: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = problem
        content.userInfo = ["request": id]
        content.sound = .default
        let request = UNNotificationRequest(identifier: "failed-\(id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if error != nil { Task { @MainActor in self?.showWindow(tab: .pending, request: id) } }
        }
    }

    private func notify(_ fresh: [RequestRecord]) {
        let center = UNUserNotificationCenter.current()
        // Requests resolved elsewhere leave the notification centre.
        let open = Set(model.pending.map(\.id))
        let gone = notified.subtracting(open)
        if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: Array(gone)); notified.subtract(gone) }
        let new = fresh.filter { !notified.contains($0.id) }
        if new.count > 5 {
            let content = UNMutableNotificationContent()
            content.title = "\(new.count) cal-gate requests waiting"
            content.body = "Open \(name) to review them."
            center.add(UNNotificationRequest(identifier: "batch-\(UUID().uuidString)", content: content, trigger: nil))
            notified.formUnion(new.map(\.id))
            return
        }
        for r in new {
            let content = UNMutableNotificationContent()
            let warnings = Describe.warnings(r)
            content.title = "\(Describe.agent(r.agent)) wants to change your calendar"
            content.body = Describe.request(r, model: model) + (warnings.isEmpty ? "" : "\n" + warnings.joined(separator: " "))
            // A notification must not approve something it does not show.
            content.categoryIdentifier = offersApproval(r) ? "REQUEST" : "REQUEST_REVIEW"
            content.userInfo = ["request": r.id, "zone": Describe.calendar.timeZone.identifier]
            content.sound = .default
            center.add(UNNotificationRequest(identifier: r.id, content: content, trigger: nil))
            notified.insert(r.id)
        }
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                                   withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                                   withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["request"] as? String
        // The dates in the notification were written in this zone.
        let zone = response.notification.request.content.userInfo["zone"] as? String
        let action = response.actionIdentifier
        Task { @MainActor in
            switch (action, id) {
            case ("APPROVE", let id?): self.approveFromLine(ShownLine(id: id, zone: zone ?? ""))
            case ("DENY", let id?): self.model.deny(id)
            default: self.showWindow(tab: .pending, request: id)
            }
            completionHandler()
        }
    }
}

/// Re-evaluates the banner closure whenever the model publishes.
private struct BannerHost<Extra: View>: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let banner: () -> String?
    let actions: LocalActions?
    let extra: Extra
    var body: some View { DetailView(model: model, nav: nav, banner: banner(), actions: actions, extra: extra) }
}
