import CalGateCore
import SwiftUI

/// Reads the items a request changes, as they are now. An object, so that a late answer to an earlier round is recognised.
@MainActor
final class ItemLoader: ObservableObject {
    /// By operation index, like the others.
    @Published private(set) var current: [Int: ItemSnapshot] = [:]
    /// Not answered yet.
    @Published private(set) var loading: Set<Int> = []
    /// Answered, but gone, hidden or unreadable.
    @Published private(set) var missing: Set<Int> = []
    private var round = 0

    /// `done` runs once every item was answered for, unless another round has begun.
    func load(_ operations: [Operation], from model: GateModel, done: @escaping ([Int: ItemSnapshot]) -> Void) {
        round += 1
        let round = round
        let targets = operations.enumerated().compactMap { index, op in Describe.target(op).map { (index, $0) } }
        current = [:]
        missing = []
        loading = Set(targets.map(\.0))
        for (index, target) in targets {
            model.item(target) { [weak self] item in
                guard let self, round == self.round else { return }
                if let item { self.current[index] = item } else { self.missing.insert(index) }
                self.loading.remove(index)
                if self.loading.isEmpty { done(self.current) }
            }
        }
    }
}

/// A pending request: each item can be unticked or edited, then approved or denied.
struct RequestDetail: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let request: RequestRecord
    @StateObject private var items = ItemLoader()
    @AccessibilityFocusState private var focused: Bool

    private var review: Review { nav.review(request) }

    var body: some View {
        let review = review
        Form {
            Section {
                DetailHeader(title: Describe.request(request, model: model), symbol: Look.symbol(request), color: Look.color(request)) {
                    Label("\(Describe.agent(request.agent)), \(Describe.when(request.created))", systemImage: "person.crop.circle")
                    if let cwd = request.agent.cwd {
                        Label(Describe.short(cwd, 200), systemImage: "folder").font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focused)
                ForEach(unique(request.reasons), id: \.self) { reason in
                    if let calendar = Policy.levelCalendar(reason) {
                        Notice(Describe.askedFirst(calendar), symbol: "hand.raised", color: .secondary)
                    } else {
                        Notice(warning: Describe.sentence(reason))
                    }
                }
                if invitesUnsaid { Notice(warning: "Other people are invited. They may get an email about this change.") }
                overview(review)
                if review.changed {
                    Notice("This changed while you were looking, so nothing was done. \(review.dropped ? "Your own edits were removed. " : "")Check it below and approve again.",
                           symbol: "arrow.triangle.2.circlepath", color: .orange)
                }
            }
            ForEach(review.operations.indices, id: \.self) { i in
                let op = review.operations[i]
                Section {
                    if review.operations.count > 1, let names = Describe.changes([op]) { changesRow(names, [op]) }
                    OperationEditor(model: model, op: operation(i), current: items.current[i], missing: items.missing.contains(i),
                                    movedRepeat: request.movedRepeats?.contains(i) == true, retry: load)
                        .disabled(!review.included[i])
                        .opacity(review.included[i] ? 1 : 0.4)
                } header: {
                    HStack {
                        Notice(review.operations.count == 1 ? Describe.verb(op) : "\(i + 1). \(Describe.verb(op))", symbol: Look.symbol(op), color: Look.color(op))
                        Spacer()
                        if review.operations.count > 1 {
                            Toggle("Include", isOn: included(i))
                                .toggleStyle(.switch).controlSize(.mini)
                                .accessibilityLabel("Include \(i + 1), \(Describe.verb(op))")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) { bar(review) }
        .onAppear(perform: load)
        .task {
            guard nav.takesFocus == request.id else { return }
            nav.takesFocus = nil
            // After the view that had the focus is gone.
            try? await Task.sleep(for: .milliseconds(100))
            focused = true
        }
        // The same request now falls on other days or hours, and names occurrences by other IDs.
        .onChange(of: request.timeZone, load)
        .onChange(of: request.operations, load)
        .onChange(of: request.reasons, load)
        // Counts from when the new version is on screen, however slow the server is.
        .task(id: review.settling && allShown && nav.onScreen ? review.round : nil) {
            guard review.settling, allShown, nav.onScreen else { return }
            let round = review.round
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { update { $0.settled(round) } }
        }
    }

    /// What the request sets, before any of its text: a long one must not hide that there is more after it.
    @ViewBuilder private func overview(_ review: Review) -> some View {
        let ops = review.operations.indices.filter { review.included[$0] }.map { review.operations[$0] }
        if let names = Describe.changes(ops) { changesRow(names, ops) }
        let hiding = review.operations.indices.filter { Describe.hidesText(review.operations[$0]) }.map { "\($0 + 1)" }
        if !hiding.isEmpty {
            let place = review.operations.count == 1 ? "" : " in item\(hiding.count == 1 ? "" : "s") \(hiding.prefix(10).joined(separator: ", "))\(hiding.count > 10 ? " and more" : "")"
            Notice("There are hidden characters\(place). They are marked below.", symbol: "eye.trianglebadge.exclamationmark", color: .orange)
        }
    }

    private func changesRow(_ names: String, _ ops: [Operation]) -> some View {
        LabeledContent(ops.allSatisfy { Describe.target($0) == nil } ? "Also sets" : "Changes") { Text(names).multilineTextAlignment(.trailing) }
    }

    /// Guests who were added while the request waited: its reasons were written when it arrived.
    private var invitesUnsaid: Bool {
        !request.reasons.contains(where: Policy.namesInvites) && items.current.values.contains {
            if case .event(let event) = $0 { return event.hasOtherAttendees } else { return false }
        }
    }

    private func bar(_ review: Review) -> some View {
        let blocker = blocker(review)
        let deciding = model.deciding.contains(request.id)
        return ActionBar {
            VStack(spacing: 6) {
                if review.edited || blocker != nil {
                    HStack(spacing: 8) {
                        if review.edited {
                            StatusBadge(text: "Edited", color: .orange)
                            Button("Reset") { update { $0.reset() } }
                                .buttonStyle(.link)
                                .help("Back to what the agent asked for")
                                .accessibilityLabel("Reset to what the agent asked for")
                        }
                        Spacer(minLength: 0)
                        if let blocker { Text(blocker).font(.callout).foregroundStyle(.secondary) }
                    }
                }
                HStack(spacing: 8) {
                    TextField("Reason for denying (optional)", text: Binding(get: { review.denyReason }, set: { reason in update { $0.denyReason = reason } }))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 240)
                    Button("Deny", role: .destructive) { deny() }
                        // What the Delete key sends. SwiftUI's own `.delete` is another character and never matched it.
                        .keyboardShortcut("\u{7F}", modifiers: [.command, .shift])
                        .help("Deny (Shift-Command-Delete)")
                        .disabled(deciding)
                    Spacer()
                    if deciding { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                    Button(approveTitle(review)) { approve() }
                        .buttonStyle(.borderedProminent)
                        // Not Return: that key also ends typing in the fields above and must never approve by accident.
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("Approve (Command-Return)")
                        .accessibilityHint(blocker ?? "")
                        .disabled(blocker != nil || deciding)
                }
            }
        }
    }

    /// A batch repeats the same reason per item; show each once.
    private func unique(_ reasons: [String]) -> [String] {
        var seen = Set<String>()
        return reasons.filter { seen.insert($0).inserted }
    }

    private func approveTitle(_ review: Review) -> String {
        let count = review.included.filter { $0 }.count
        return count < review.included.count ? "Approve \(count) of \(review.included.count)" : "Approve"
    }

    /// Nothing is approved before the item it changes is on screen.
    private var allShown: Bool { waitsFor(review).isEmpty }
    private func waitsFor(_ review: Review) -> [Int] {
        review.operations.indices.filter { review.included[$0] && Describe.target(review.operations[$0]) != nil && items.current[$0] == nil }
    }

    /// Why this cannot be approved now, nil when it can.
    private func blocker(_ review: Review) -> String? {
        guard review.included.contains(true) else { return "Nothing is included" }
        let waitsFor = waitsFor(review)
        if let missing = waitsFor.first(where: items.missing.contains) {
            return review.included.count > 1 ? "Item \(missing + 1) can no longer be found. Turn it off to approve the rest." : "The item can no longer be found"
        }
        if !waitsFor.isEmpty { return waitsFor.count > 1 ? "Loading the current items" : "Loading the current item" }
        if review.settling { return "This changed. Read it again; Approve turns on in 2 seconds." }
        if let empty = review.operations.indices.first(where: { review.included[$0] && review.operations[$0].changesNothing }) {
            return review.included.count > 1 ? "Item \(empty + 1) no longer changes anything" : "No changes left"
        }
        return nil
    }

    private func operation(_ i: Int) -> Binding<Operation> {
        Binding(get: { review.operations[i] }, set: { op in update { $0.operations[i] = op } })
    }

    private func included(_ i: Int) -> Binding<Bool> {
        Binding(get: { review.included[i] }, set: { on in update { $0.included[i] = on } })
    }

    /// Always for the request as it is now: an answer can arrive after it was read in another time zone, or decided.
    private func update(_ change: (inout Review) -> Void) {
        if let now = model.pending.first(where: { $0.id == request.id }) { nav.update(now, change) }
    }

    /// The request and the user's edits as they are now. SwiftUI runs a shortcut with an earlier copy of this view, from
    /// before the edits, so an action must not use what its button was made with.
    private var now: (request: RequestRecord, review: Review)? {
        model.pending.first { $0.id == request.id }.map { ($0, nav.review($0)) }
    }

    private func deny() {
        let reason = now?.review.denyReason ?? ""
        model.deny(request.id, reason: reason.isEmpty ? nil : reason)
    }

    private func approve() {
        guard let (request, review) = now, blocker(review) == nil else { return }
        let shown = items.current
        let skip = review.included.indices.filter { !review.included[$0] }
        model.approve(request.id, asked: request.operations, reasons: request.reasons, edited: review.edited ? review.operations : nil, skip: skip, shown: shown) { result in
            guard case .failure(let error) = result, error.code == "changed" else { return }
            update { $0.refuse(shown: shown) }
            load()
        }
    }

    private func load() {
        // Remembered from the first look on, so that a change of the time zone is noticed later.
        update { _ in }
        // Not `request`: after a refusal this runs in the copy of the view that Approve was clicked in.
        items.load(now?.request.operations ?? request.operations, from: model) { now in update { $0.compare(with: now) } }
    }
}

/// Shows one operation with its current item, and lets the user change the proposed fields.
/// Its rows sit inside the caller's form section.
struct OperationEditor: View {
    @ObservedObject var model: GateModel
    @Binding var op: Operation
    let current: ItemSnapshot?
    /// The current item was asked for and is not there.
    let missing: Bool
    let movedRepeat: Bool
    let retry: () -> Void

    var body: some View {
        switch op {
        case .createEvent(let fields):
            calendarLine(fields.calendarId)
            EventFieldsEditor(fields: eventFields, isNew: true, base: nil, span: .this)
        case .editEvent(_, let fields, let span):
            scope(color: span == .future || eventFields.wrappedValue.sets(.recurrence) ? .orange : .blue)
            moveLine(fields.calendarId) { eventFields.wrappedValue.calendarId = nil }
            EventFieldsEditor(fields: eventFields, isNew: false, base: currentEvent, span: span, movedRepeat: movedRepeat)
            currentBlock
        case .deleteEvent:
            if Describe.scope(op, currentEvent) == nil, currentEvent != nil { Notice(error: "Deletes this event.") } else { scope(color: .red) }
            currentBlock
        case .moveEvent(_, let to, _):
            moveLine(to)
            scope(color: .orange)
            currentBlock
        case .createReminder(let fields):
            calendarLine(fields.calendarId)
            ReminderFieldsEditor(fields: reminderFields, isNew: true, base: nil)
        case .editReminder(_, let fields):
            moveLine(fields.calendarId) { reminderFields.wrappedValue.calendarId = nil }
            ReminderFieldsEditor(fields: reminderFields, isNew: false, base: currentReminder)
            currentBlock
        case .setReminderCompleted(_, let done):
            Text(done ? "Marks it completed." : "Marks it not completed.")
            currentBlock
        case .deleteReminder:
            Notice(error: currentReminder?.recurrence == nil ? "Deletes this reminder." : "Deletes this reminder and all its repeats.")
            currentBlock
        }
    }

    private var currentEvent: EventSnapshot? { if case .event(let e) = current { return e }; return nil }
    private var currentReminder: ReminderSnapshot? { if case .reminder(let r) = current { return r }; return nil }
    private var currentCalendar: String {
        switch current {
        case .event(let e): return model.calendarTitle(e.calendarId)
        case .reminder(let r): return model.calendarTitle(r.calendarId)
        case nil: return "its calendar"
        }
    }

    /// Which dates of a repeating event are meant.
    @ViewBuilder private func scope(color: Color) -> some View {
        if let text = Describe.scope(op, currentEvent) {
            Notice(text, symbol: Describe.span(op) == .this && !eventFields.wrappedValue.sets(.recurrence) ? "repeat.1" : "repeat", color: color)
        }
    }

    @ViewBuilder private var currentBlock: some View {
        if let current {
            Text("Now, in \(currentCalendar)").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            FieldRows(rows: Describe.fields(current))
        } else if missing {
            HStack(alignment: .firstTextBaseline) {
                Text("The item is not available. It may have been deleted, or its calendar is hidden. This cannot be approved.").foregroundStyle(.secondary)
                Spacer()
                Button("Try again", action: retry)
            }
        } else {
            ProgressView("Loading the current \(Describe.target(op)?.kind == .reminder ? "reminder" : "event")").controlSize(.small)
        }
    }

    private func calendarLine(_ id: String?) -> some View {
        LabeledContent("Calendar") { Text(id.map { model.calendarTitle($0) } ?? "No calendar").foregroundStyle(Color.primary) }
    }

    /// An edit can also move the item. That must be as visible as a separate move.
    @ViewBuilder private func moveLine(_ target: String?, takeBack: (() -> Void)? = nil) -> some View {
        if let target {
            ProposedField(label: "Move to", takeBack: current == nil ? nil : takeBack) {
                Notice("\(currentCalendar) → \(model.calendarTitle(target))", symbol: "arrow.right", color: .orange)
            }
        }
    }

    private var eventFields: Binding<EventFields> {
        Binding(get: {
            switch op {
            case .createEvent(let f), .editEvent(_, let f, _): return f
            default: return EventFields()
            }
        }, set: { f in
            switch op {
            case .createEvent: op = .createEvent(f)
            case .editEvent(let id, _, let span): op = .editEvent(id: id, f, span: span)
            default: break
            }
        })
    }

    private var reminderFields: Binding<ReminderFields> {
        Binding(get: {
            switch op {
            case .createReminder(let f), .editReminder(_, let f): return f
            default: return ReminderFields()
            }
        }, set: { f in
            switch op {
            case .createReminder: op = .createReminder(f)
            case .editReminder(let id, _): op = .editReminder(id: id, f)
            default: break
            }
        })
    }
}
