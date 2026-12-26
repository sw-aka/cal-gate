import AppKit
import CalGateCore
import Combine

/// The one line of a request in the menu or a notification, and the time zone its dates were written in.
@MainActor
struct ShownLine {
    let id: String
    let zone: String

    init(id: String, zone: String) {
        self.id = id
        self.zone = zone
    }

    /// A line written now.
    init(id: String) { self.init(id: id, zone: Describe.calendar.timeZone.identifier) }
}

extension GateModel {
    /// The request that a click on Approve beside `line` approves, nil when that line no longer says everything.
    func approvable(_ line: ShownLine) -> RequestRecord? {
        guard line.zone == Describe.calendar.timeZone.identifier, let request = pending.first(where: { $0.id == line.id }) else { return nil }
        return canApproveFromLine(request) ? request : nil
    }
}

extension NSMenu {
    /// An open menu keeps the dates it was opened with, so it closes when they are written for another time zone. Not
    /// rebuilt: another row could come under the mouse. Without a run loop scheduler, which waits until the menu is closed.
    @MainActor func closesWhenTheZoneChanges(in model: GateModel) -> AnyCancellable {
        model.$host.map { $0?.timeZone }.removeDuplicates().dropFirst().sink { [weak self] _ in self?.cancelTracking() }
    }
}

// NSApplication without a storyboard needs an explicit main menu for Cmd-Q,
// text editing, About, Hide and the standard Window menu.
@MainActor
public func installAppMenus(name: String, controller: AppController, updates: AnyObject? = nil,
                            checkForUpdates: Selector? = nil) {
    let main = NSMenu()
    let appItem = NSMenuItem(); main.addItem(appItem)
    let app = NSMenu(); appItem.submenu = app
    app.addItem(withTitle: "About \(name)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
    app.addItem(.separator())
    if let updates {
        app.addItem(withTitle: "Check for Updates…", action: checkForUpdates, keyEquivalent: "").target = updates
        app.addItem(.separator())
    }
    app.addItem(withTitle: "Settings…", action: #selector(AppController.showSettings), keyEquivalent: ",").target = controller
    app.addItem(withTitle: "Show \(name)", action: #selector(AppController.showFromMenu), keyEquivalent: "").target = controller
    app.addItem(.separator())
    app.addItem(withTitle: "Hide \(name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    let hideOthers = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
    hideOthers.keyEquivalentModifierMask = [.command, .option]
    app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
    app.addItem(.separator())
    app.addItem(withTitle: "Quit \(name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    let editItem = NSMenuItem(); main.addItem(editItem)
    let edit = NSMenu(title: "Edit"); editItem.submenu = edit
    for (title, action, key) in [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
        edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
    }
    let viewItem = NSMenuItem(); main.addItem(viewItem)
    let view = NSMenu(title: "View"); viewItem.submenu = view
    for (index, tab) in controller.tabs.enumerated() {
        let item = view.addItem(withTitle: tab.title, action: #selector(AppController.showTab(_:)), keyEquivalent: "\(index + 1)")
        item.target = controller
        item.tag = index
    }
    let windowItem = NSMenuItem(); main.addItem(windowItem)
    let window = NSMenu(title: "Window"); windowItem.submenu = window
    window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    NSApp.windowsMenu = window
    NSApp.mainMenu = main
}
