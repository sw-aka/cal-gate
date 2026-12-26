import CalGateCore
import SwiftUI

/// Every change agents made within the retention period, with undo.
struct LogView: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    @State private var confirm: UndoRequest?
    /// The question on screen: a copy, so it keeps its text and its button. The model has all that wait.
    @State private var conflict: UndoRequest?
    @State private var sheetIsUp = false

    var body: some View {
        ListDetail(showsList: !model.log.isEmpty, listWidth: (300, 360, 480)) {
            List(selection: $nav.logEntry) {
                ForEach(model.log) { e in
                    ItemRow(symbol: Look.symbol(action: e.action), color: Look.color(action: e.action),
                            title: "\(Describe.did(e)): \(Describe.short(e.title))",
                            caption: Describe.caption(e, calendar: model.calendarTitle(e.calendarId)),
                            strikethrough: e.undoneAt != nil) {
                        if model.undoResults[e.id]?.needsReading == true { StatusBadge(text: "See result", color: .orange) }
                        else if !e.completed { StatusBadge(text: "Not confirmed", color: .orange) }
                        else if e.undoneAt != nil { StatusBadge(text: "Undone", color: .secondary) }
                    }.tag(e.id)
                }
            }
            .listStyle(.inset)
        } detail: {
            if let id = nav.logEntry, let e = model.log.first(where: { $0.id == id }) {
                entryDetail(e)
            } else {
                ContentUnavailableView("Select a change", systemImage: "list.bullet.rectangle")
            }
        } empty: {
            EmptyList(model: model, name: "changes") {
                ContentUnavailableView("No agent changes", systemImage: "list.bullet.rectangle",
                                       description: Text("Changes agents made in the last \(model.settings?.logRetentionDays ?? 7) days appear here, with undo."))
            }
        }
        .onChange(of: nav.logEntry) { old, _ in if let old { model.forgetUndoResult(of: old) } }
        .onChange(of: model.undoQuestions.map(\.id), initial: true) { showQuestion() }
        .onChange(of: nav.windowOpen) {
            if !nav.windowOpen { confirm = nil }
            showQuestion()
        }
        .onChange(of: nav.away) { showQuestion() }
        .alert(item: $confirm) { u in
            Alert(title: Text(Describe.undoQuestion(u.entries)), message: Text(Describe.undoText(u.entries, warnings: u.warnings)),
                  primaryButton: .default(Text("Undo")) { model.undo(u) }, secondaryButton: .cancel())
        }
        // Only the two buttons answer. SwiftUI also writes nil when the view goes away; the question then stays in the model.
        .sheet(item: $conflict, onDismiss: { sheetIsUp = false; showQuestion() }) { u in
            ConflictSheet(request: u, nav: nav, cancel: {
                guard let open = conflict else { return }
                conflict = nil
                model.answerUndoQuestion(open.id)
            }, undo: {
                conflict = nil
                // Not twice, and not when it can no longer be right.
                if model.answerUndoQuestion(u.id) { model.undo(u, overwriting: u.conflicts) }
            })
            .onAppear { sheetIsUp = true }
        }
    }

    @ViewBuilder private func entryDetail(_ e: LogEntry) -> some View {
        let batch = model.log.filter { $0.requestId == e.requestId && $0.undoneAt == nil && $0.action != "undo" }
        let outcome = model.undoResults[e.id]
        Form {
            if let outcome, outcome.failure != nil || !outcome.warnings.isEmpty {
                Section("Result of undo") {
                    if let failure = outcome.failure { Notice(error: failure) }
                    ForEach(outcome.warnings.indices, id: \.self) { Notice(warning: Describe.visible(outcome.warnings[$0])) }
                }
            }
            Section {
                DetailHeader(title: "\(Describe.did(e)): \(Describe.short(e.title))", symbol: Look.symbol(action: e.action),
                             color: Look.color(action: e.action)) {
                    Label("\(Describe.agent(e.agent)), \(Describe.when(e.time))", systemImage: "person.crop.circle")
                    Label(model.calendarTitle(e.calendarId), systemImage: "calendar")
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if !e.completed {
                    Notice(warning: "cal-gate does not know if this change was made. Look for it in Calendar or Reminders. If it is not there, there is nothing to undo.")
                }
                if let names = Describe.changed(e.before, e.after) { LabeledContent("Changed") { Text(names).foregroundStyle(Color.primary) } }
                if let by = e.approvedBy { LabeledContent("Approved by") { Text(by) } }
                if let proposed = e.proposed {
                    LabeledContent("Agent proposed") { Text(Describe.line(proposed, model: model)) }
                }
                if let by = e.undoneBy, let at = e.undoneAt { LabeledContent("Undone") { Text("by \(by), \(Describe.when(at))") } }
            }
            if let b = e.before { Section("Before") { FieldRows(rows: Describe.fields(b)) } }
            if let a = e.after { Section("After") { FieldRows(rows: Describe.fields(a)) } }
        }
        .formStyle(.grouped)
        .onChange(of: outcome?.needsReading == true && nav.onScreen ? e.id : nil, initial: true) { _, id in if let id { model.readUndoResult(of: id) } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ActionBar {
                if let outcome { Text(outcome.text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                Spacer()
                if batch.count > 1 {
                    Button("Undo all \(batch.count) in this request") {
                        ask(UndoRequest(requestId: e.requestId, shownIn: e.id, entries: batch))
                    }
                    // The text beside the buttons wraps instead.
                    .fixedSize()
                }
                Button("Undo this change") {
                    // Not `e`: the shortcut runs an earlier copy of this action, for the entry selected then.
                    guard let e = model.log.first(where: { $0.id == nav.logEntry }), e.undoneAt == nil, e.action != "undo" else { return }
                    ask(UndoRequest(entryId: e.id, shownIn: e.id, entries: [e]))
                }
                    .fixedSize()
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("z", modifiers: [.command, .option])
                    .help("Undo this change (Option-Command-Z). cal-gate asks first.")
                    .disabled(e.undoneAt != nil || e.action == "undo")
            }
        }
    }

    private func ask(_ request: UndoRequest) {
        // A mouse press that began before the question opened can end after it. The open question keeps its text and its button.
        guard confirm == nil else { return }
        model.forgetUndoResult(of: request.shownIn)
        model.undoWarnings(entryId: request.entryId, requestId: request.requestId) { warnings in
            // The user has gone on to something else and has not agreed to anything yet.
            // Nor while a question about an earlier undo is open: the two would lie on top of each other.
            guard nav.logEntry == request.shownIn, nav.onScreen, conflict == nil, !sheetIsUp else { return }
            var request = request
            request.warnings = warnings
            confirm = request
        }
    }

    /// Shows the next question once the last one is gone. An open question is not replaced: the next click may be meant for it.
    private func showQuestion() {
        guard nav.windowOpen else { conflict = nil; return }
        if let open = conflict, !model.undoQuestions.contains(where: { $0.id == open.id }) { conflict = nil }
        // An open one stays when the window goes to the Dock or the app is hidden; a new one waits until it is back.
        if conflict == nil, !sheetIsUp, !nav.away { conflict = model.undoQuestions.first }
    }
}

/// Names every later change an undo would overwrite. The list scrolls; the buttons stay in place.
private struct ConflictSheet: View {
    let request: UndoRequest
    @ObservedObject var nav: Navigation
    /// The button stays off until the question was on screen for a moment, so a click meant for the one before does nothing.
    @State private var settles = true
    let cancel: () -> Void
    let undo: () -> Void

    var body: some View {
        let conflicts = request.conflicts
        VStack(alignment: .leading, spacing: 0) {
            Notice(warning: Describe.conflictHeading(conflicts)).font(.headline).padding([.horizontal, .top], 20)
                .accessibilityAddTraits(.isHeader)
            Form {
                if conflicts.count > 1 {
                    // All names first: the fields of one item can be long.
                    Section("Changed since") { ForEach(conflicts.indices, id: \.self) { Text("\($0 + 1). \(Describe.quoted(conflicts[$0].title))") } }
                }
                ForEach(conflicts.indices, id: \.self) { i in
                    Section("\(conflicts.count > 1 ? "\(i + 1). " : "")\(Describe.quoted(conflicts[i].title))") {
                        Text(Describe.conflictText(conflicts[i], entry: request.entries.first { $0.id == conflicts[i].entryId }))
                        if let current = conflicts[i].current {
                            Text("Now").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                            FieldRows(rows: Describe.fields(current))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(button, role: .destructive, action: undo).disabled(settles)
            }
            .padding([.horizontal, .bottom], 20).padding(.top, 8)
        }
        .frame(width: 480, height: 460)
        .task(id: nav.onScreen) {
            guard nav.onScreen else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { settles = false }
        }
    }

    private var button: String {
        if request.requestId != nil { return "Undo all \(request.entries.count) anyway" }
        return request.entries.first?.action == "create" ? "Delete it anyway" : "Undo anyway"
    }
}

/// Access level per calendar and reminder list, grouped by kind and account.
struct CalendarsView: View {
    @ObservedObject var model: GateModel

    /// One form section per kind and account. Calendars and lists can share an account name,
    /// so the ID includes the kind; a form flattens its sections and needs unique IDs.
    private struct Group: Identifiable {
        var id: String { "\(kind)-\(account)" }
        let kind: ItemKind
        let account: String
        let items: [CalendarLevel]
    }

    private var groups: [Group] {
        [ItemKind.event, .reminder].flatMap { kind -> [Group] in
            let items = model.calendars.filter { $0.calendar.kind == kind }
            return Set(items.map(\.calendar.account)).sorted().map { account in
                Group(kind: kind, account: account,
                      items: items.filter { $0.calendar.account == account }.sorted { $0.calendar.title < $1.calendar.title })
            }
        }
    }

    var body: some View {
        if model.calendars.isEmpty, model.unknown != nil {
            EmptyList(model: model, name: "calendars") { EmptyView() }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            Section {
                Text("What agents may do with each calendar and list. \"Ask me first\" changes nothing until you approve.")
            }
            if !model.calendars.contains(where: { $0.calendar.kind == .event }) { missing("No calendars. Check the Calendars permission in Settings.") }
            if !model.calendars.contains(where: { $0.calendar.kind == .reminder }) { missing("No lists. Check the Reminders permission in Settings.") }
            ForEach(groups) { group in
                Section("\(group.kind == .event ? "Calendars" : "Reminder lists") · \(group.account.isEmpty ? "Other" : Describe.visible(group.account))") {
                    ForEach(group.items, id: \.calendar.id) { item in row(item) }
                }
            }
            Section {} footer: {
                Text("New calendars and lists start hidden. Read-only calendars (subscribed, Holidays, Birthdays) can only be hidden or read only. Events with other guests, and changes to several dates of a repeating event, always ask you first.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func missing(_ text: String) -> some View {
        Section { Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary) }
    }

    private func row(_ item: CalendarLevel) -> some View {
        Picker(selection: Binding(get: { item.level }, set: { model.setLevel($0, for: item.calendar.id) })) {
            ForEach(item.calendar.modifiable ? AccessLevel.allCases : [.hidden, .readOnly], id: \.self) {
                Text(Describe.level($0)).tag($0)
            }
        } label: {
            HStack(spacing: 8) {
                // The line shows a dot in the color of the background.
                Circle().fill(Color(hex: item.calendar.colorHex)).overlay(Circle().strokeBorder(.primary.opacity(0.3), lineWidth: 1))
                    .frame(width: 10, height: 10).accessibilityHidden(true)
                Text(Describe.visible(item.calendar.title))
                if !item.calendar.modifiable { StatusBadge(text: "Read-only", color: .secondary) }
            }
        }
    }
}

extension Color {
    init(hex: String) {
        let v = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x888888
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Retention, waiting and expiry settings shared by both apps, plus app-specific content.
struct GateSettingsView<Extra: View>: View {
    @ObservedObject var model: GateModel
    let extra: Extra
    @State private var retention = 7
    @State private var waitMinutes = 30
    @State private var expiryHours = 24
    @State private var loaded: CalGateCore.Settings?
    @State private var saving = false

    var body: some View {
        Form {
            Section("Approvals and log") {
                Stepper("Keep change log for \(retention) day\(retention == 1 ? "" : "s")", value: $retention, in: 1...365)
                Stepper("Agents wait up to \(waitMinutes) minute\(waitMinutes == 1 ? "" : "s") for approval", value: $waitMinutes, in: 1...720)
                Stepper("Unanswered requests expire after \(expiryHours) hour\(expiryHours == 1 ? "" : "s")", value: $expiryHours, in: 1...720)
                HStack {
                    Spacer()
                    Button("Save") {
                        saving = true
                        model.saveSettings(retentionDays: retention, approvalWaitMinutes: waitMinutes, expiryHours: expiryHours) { saved in
                            saving = false
                            // After a failure the values stay unsaved, and Save stays on.
                            if let saved { loaded = saved }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.settings == nil || !dirty || saving)
                }
            }
            AccountsSettingsView(model: model)
            extra
        }
        .formStyle(.grouped)
        .onAppear(perform: load)
        .onChange(of: model.settings) { _ in if !dirty { load() } }
    }

    /// True while the steppers hold values not yet saved; refreshes then leave them alone.
    private var dirty: Bool {
        guard let s = loaded else { return false }
        return retention != s.logRetentionDays || waitMinutes != max(1, s.approvalWaitSeconds / 60) || expiryHours != s.pendingExpiryHours
    }

    private func load() {
        guard let s = model.settings else { return }
        loaded = s
        retention = s.logRetentionDays
        waitMinutes = max(1, s.approvalWaitSeconds / 60)
        expiryHours = s.pendingExpiryHours
    }
}
