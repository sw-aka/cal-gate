import AppKit
import CalGateCore
import SwiftUI
import UserNotifications

/// What only the app at this Mac's screen can do. Nil parts are hidden when another Mac is being controlled.
@MainActor
public struct LocalActions {
    public var requestAccess: () -> Void
    public var openPrivacy: () -> Void
    public var showDataFolder: () -> Void
    public var showSkill: () -> Void
    /// Returns when the user has answered.
    public var requestNotifications: () async -> Void
    public var finishSetup: () -> Void

    public init(requestAccess: @escaping () -> Void, openPrivacy: @escaping () -> Void, showDataFolder: @escaping () -> Void,
                showSkill: @escaping () -> Void, requestNotifications: @escaping () async -> Void, finishSetup: @escaping () -> Void) {
        self.requestAccess = requestAccess
        self.openPrivacy = openPrivacy
        self.showDataFolder = showDataFolder
        self.showSkill = showSkill
        self.requestNotifications = requestNotifications
        self.finishSetup = finishSetup
    }
}

/// First-run guide: permission, access per calendar, agents, and a request that touches nothing real.
struct SetupView: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let actions: LocalActions

    var body: some View {
        Form {
            Section {
                DetailHeader(title: "Set up cal-gate", symbol: "checklist", color: .accentColor) {
                    Text("AI agents ask cal-gate for your calendars and reminders. You decide what they may see and change, calendar by calendar.")
                }
            }
            Section {
                PermissionRows(model: model, actions: actions)
                NotificationRow(request: actions.requestNotifications)
            } header: {
                Text("1. Let cal-gate use your calendars")
            } footer: {
                Text("macOS asks for full access, because it has no read-only choice. Agents still see nothing until you choose it in step 2. cal-gate has no server and sends your calendars nowhere.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                let ready = model.calendars.filter { $0.level != .hidden && $0.calendar.id != PracticeCalendar.id }.count
                LabeledContent {
                    Button("Choose access") { nav.tab = .calendars }
                } label: {
                    Text(ready == 0 ? "Agents see nothing yet" : "Agents can use \(ready) calendar\(ready == 1 ? " or list" : "s and lists")")
                    Text("Every calendar starts as \"Hidden\". \"Read only\" lets agents look. With \"Ask me first\" they can also ask for changes, and you approve each one. \"Change without asking\" lets them change things on their own.")
                }
            } header: {
                Text("2. Choose access for each calendar")
            } footer: {
                Text("Agents can read every calendar that is not \"Hidden\" without asking you, and what they read becomes part of their conversation. Events with other people and changes to a whole series always ask you first.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            AgentSection(model: model, actions: actions, title: "3. Connect your agents")
            PracticeSection(model: model, nav: nav, finishSetup: actions.finishSetup)
            Section("Good to know") { BoundaryNote() }
            Section {
                HStack {
                    Text("You can come back here at any time from the sidebar.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { actions.finishSetup(); nav.tab = .pending }.buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Says plainly what the gate cannot stop.
struct BoundaryNote: View {
    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 6) {
                Text("cal-gate cannot contain an agent that runs without a sandbox.").fontWeight(.semibold)
                Text("cal-gate controls only what goes through it. An agent running without a sandbox has the same rights as you: it could read cal-gate's files, including CalDAV passwords and the change log, change its settings, or click Approve itself. If you do not trust an agent that far, run it in a sandbox that allows only cal-gate's agent socket.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.shield").foregroundStyle(.orange).accessibilityHidden(true)
        }
    }
}

/// Whether cal-gate may notify. macOS asks only once, so the button goes away after the answer.
struct NotificationRow: View {
    let request: () async -> Void
    @State private var status: UNAuthorizationStatus?

    var body: some View {
        LabeledContent {
            switch status {
            case .authorized, .provisional, .ephemeral: Notice(done: "Allowed")
            // Also what macOS says while its question is still on screen.
            case .denied: Text("Not allowed. Answer macOS, or allow it in System Settings > Notifications").foregroundStyle(.secondary)
            default: Button("Allow notifications") { Task { await request(); await read() } }
            }
        } label: {
            Text("Notifications (optional)")
            Text("Shows a notification when an agent is waiting for you.")
        }
        .task { await read() }
        // The answer can also be given in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await read() } }
    }

    private func read() async {
        status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
}

/// Calendars and Reminders access of the Mac being shown.
struct PermissionRows: View {
    @ObservedObject var model: GateModel
    let actions: LocalActions?

    var body: some View {
        if let host = model.host {
            row("Calendars", host.calendarsAccess)
            row("Reminders", host.remindersAccess)
            if let steps = AccessHelp.steps(calendars: host.calendarsAccess, reminders: host.remindersAccess) {
                if let actions {
                    HStack {
                        Text("\(steps) Then come back.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Open Privacy settings", action: actions.openPrivacy)
                    }
                } else {
                    Text("In System Settings on that Mac: \(steps)").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ name: String, _ access: HostStatus.Access) -> some View {
        LabeledContent {
            switch access {
            case .allowed: Notice(done: "Allowed")
            case .denied: Notice(error: "Not allowed")
            case .notAsked:
                if let actions { Button("Allow access", action: actions.requestAccess) } else { Text("Not asked yet") }
            }
        } label: { Text(name) }
    }
}

/// The command line tool and skills: what is installed, what installing changes, and the way back.
struct AgentSection: View {
    @ObservedObject var model: GateModel
    let actions: LocalActions?
    var title = "Agents"
    @State private var message: String?
    @State private var failed = false
    @State private var busy = false
    @State private var asking: Ask?

    private struct Ask: Identifiable {
        var id: String { item.id.rawValue + (removing ? "-remove" : "") }
        let item: SetupItem
        let removing: Bool
    }

    var body: some View {
        if let host = model.host {
            Section {
                ForEach(host.setup) { item in row(item) }
                if let message {
                    (failed ? Notice(error: message) : Notice(done: message)).font(.callout)
                }
            } header: {
                Text(title)
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Nothing is installed until you confirm. cal-gate never edits your shell or agent settings, and updates only files it installed that nobody changed.")
                        .foregroundStyle(.secondary)
                    if let actions { Button("Read the skill", action: actions.showSkill).buttonStyle(.link) }
                }
            }
            .alert(item: $asking) { ask in
                Alert(title: Text("\(ask.removing ? "Remove" : label(ask.item.state)) \(name(ask.item))?"),
                      message: Text(ask.removing ? removal(ask.item) : change(ask.item)),
                      primaryButton: ask.removing ? .destructive(Text("Remove")) { run(ask) } : .default(Text(label(ask.item.state))) { run(ask) },
                      secondaryButton: .cancel())
            }
        }
    }

    private func row(_ item: SetupItem) -> some View {
        LabeledContent {
            HStack {
                if item.state == .installed { Notice(done: "Installed") }
                if item.state == .linked { Text("Managed by a link").foregroundStyle(.secondary) }
                if [.notInstalled, .outdated, .changed, .foreign].contains(item.state) {
                    Button(label(item.state)) { asking = Ask(item: item, removing: false) }
                        .accessibilityLabel("\(label(item.state)) \(name(item))")
                }
                if [.installed, .outdated].contains(item.state) {
                    Button("Remove") { asking = Ask(item: item, removing: true) }
                        .accessibilityLabel("Remove \(name(item))")
                }
            }
            .disabled(busy)
        } label: {
            Text(name(item))
            Text(purpose(item.id))
            Text(short(item.path)).font(.caption.monospaced()).textSelection(.enabled)
        }
    }

    private func label(_ state: SetupItem.State) -> String {
        switch state {
        case .outdated: return "Update"
        case .changed, .foreign: return "Replace"
        default: return "Install"
        }
    }

    private func name(_ item: SetupItem) -> String {
        switch item.id {
        case .cli: return "Command line tool"
        case .claude: return "Skill for Claude Code"
        case .codex: return "Skill for Codex"
        }
    }

    private func purpose(_ kind: SetupItem.Kind) -> String {
        switch kind {
        case .cli: return "The cal-gate command every agent uses."
        case .claude: return "Tells Claude Code when and how to use the command."
        case .codex: return "Tells Codex when and how to use the command."
        }
    }

    private func change(_ item: SetupItem) -> String {
        let path = short(item.path)
        switch item.state {
        case .changed, .foreign:
            return "There is already a different file at \(path). cal-gate keeps it, puts its own file there, and puts it back when you choose Remove."
        case .outdated:
            return "This replaces cal-gate's older file at \(path)."
        default:
            return "This adds one file: \(path). Nothing else changes. Remove takes it away again."
        }
    }

    private func removal(_ item: SetupItem) -> String {
        "This deletes \(short(item.path)). If another file was there before cal-gate, it is put back."
    }

    private func short(_ path: String) -> String {
        // Works for the other Mac's home folder too, whatever its user name is.
        path.replacingOccurrences(of: "^/Users/[^/]+", with: "~", options: .regularExpression)
    }

    private func run(_ ask: Ask) {
        busy = true
        let replace = ask.item.state == .changed || ask.item.state == .foreign
        model.setup(ask.item.id, remove: ask.removing, replace: replace) { result in
            busy = false
            switch result {
            case .success(let text): message = text; failed = false; Describe.announce(text)
            // The model has announced it.
            case .failure(let error): message = error.message; failed = true
            }
        }
    }
}

/// A calendar that exists only in memory, and a request made the way an agent makes one.
struct PracticeSection: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    /// The test is the last step, and it leaves this page.
    let finishSetup: () -> Void
    @State private var message: String?
    @State private var busy = false

    private var running: Bool { model.calendars.contains { $0.calendar.id == PracticeCalendar.id } }

    var body: some View {
        Section {
            LabeledContent {
                Button("Send a test request") {
                    busy = true
                    message = nil
                    model.practice(.request) { error in
                        busy = false
                        message = error
                        if error == nil { finishSetup(); nav.tab = .pending }
                    }
                }
                .disabled(busy || !model.connected)
            } label: {
                Text("Try an approval")
                Text("Asks for a coffee break tomorrow in a Practice calendar. Edit it, approve it, then undo it in the Change log.")
            }
            if running {
                LabeledContent {
                    Button("Turn off Practice") { model.practice(.stop) { message = $0 } }
                } label: {
                    Text("The Practice calendar is on")
                    Text("Agents can use it too. Try asking one: \"Use cal-gate to add lunch tomorrow at 12:30 to my Practice calendar.\"").textSelection(.enabled)
                }
            }
            if let message { Notice(error: message) }
        } header: {
            Text("4. Try it safely")
        } footer: {
            Text("The Practice calendar exists only in memory. It never appears in Calendar and is gone when cal-gate quits.")
                .foregroundStyle(.secondary)
        }
    }
}
