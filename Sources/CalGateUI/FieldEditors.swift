import CalGateCore
import SwiftUI

/// Read-only label and value rows for a form section.
struct FieldRows: View {
    let rows: [(String, String)]
    var body: some View {
        ForEach(rows.indices, id: \.self) { i in
            LabeledContent(rows[i].0) { FieldValue(text: rows[i].1).multilineTextAlignment(.trailing) }
        }
    }
}

/// A value that cannot be edited here, with anything invisible in it spelled out. In full colour, not the grey a form
/// gives values: it is what the user has to check.
struct FieldValue: View {
    let text: String
    var body: some View {
        let shown = VisibleText.show(text, lines: true)
        if LongText.isLong(shown) {
            LongText(count: text.count) { Text(shown).foregroundStyle(Color.primary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .trailing) }
        } else {
            Text(shown).foregroundStyle(Color.primary).textSelection(.enabled)
        }
    }
}

/// A long text in a limited height that scrolls on its own, so that it cannot push the fields after it out of reach.
struct LongText<Content: View>: View {
    let count: Int
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            ScrollView { content.padding(.trailing, 12) }.frame(height: 180)
            Text("\(count.formatted()) characters. Scroll to read all of it.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension LongText where Content == EmptyView {
    static func isLong(_ text: String) -> Bool {
        text.unicodeScalars.count > 800 || text.unicodeScalars.filter(CharacterSet.newlines.contains).count > 10 || height(text) > 260
    }

    /// As drawn in a narrow window: a few characters can be very wide.
    private static func height(_ text: String) -> CGFloat {
        (text as NSString).boundingRect(with: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading],
                                        attributes: [.font: NSFont.preferredFont(forTextStyle: .body)]).height
    }
}

/// An editable text that shows all of itself: it grows with its content up to a limit, then scrolls. Anything invisible in
/// it is spelled out above it.
struct ProposedText: View {
    let label: String
    @Binding var text: String
    @State private var long: Bool
    @FocusState private var focused: Bool

    init(label: String, text: Binding<String>) {
        self.label = label
        _text = text
        _long = State(initialValue: LongText.isLong(text.wrappedValue))
    }

    var body: some View {
        HiddenTextWarning(text: text)
        Group {
            if long { LongText(count: text.count) { field } } else { field }
        }
        // Not while the user types: the field would be replaced and lose the cursor.
        .onChange(of: text) { if !focused { long = LongText.isLong(text) } }
        .onChange(of: focused) { if !focused { long = LongText.isLong(text) } }
    }

    private var field: some View { TextField(label, text: $text, axis: .vertical).focused($focused) }
}

struct HiddenTextWarning: View {
    let text: String

    var body: some View {
        if VisibleText.hides(text, lines: true) {
            VStack(alignment: .leading, spacing: 4) {
                Notice("This text has hidden characters. They are marked here:", symbol: "eye.trianglebadge.exclamationmark", color: .orange)
                FieldValue(text: text).font(.callout.monospaced())
            }
        }
    }
}

/// One proposed field: its value, what it was before, and the way back to that.
struct ProposedField<Content: View>: View {
    let label: String
    /// Nil for a new item.
    var was: String?
    /// Nil when the field cannot be left out on its own.
    var takeBack: (() -> Void)?
    var isNew = false
    /// What else the change does.
    var note: String?
    @ViewBuilder var content: Content

    var body: some View {
        LabeledContent(label) {
            VStack(alignment: .trailing, spacing: 4) {
                content.labelsHidden()
                footer.font(.caption)
            }
            .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder private var footer: some View {
        if let note { Text(note).fixedSize(horizontal: false, vertical: true) }
        // The whole present value is shown below the changes.
        if let was { Text(was).foregroundStyle(.secondary).lineLimit(3).help(was) }
        if let takeBack {
            let title = isNew ? "Remove" : "Don't change"
            Button(title, action: takeBack).buttonStyle(.link).accessibilityLabel("\(title) \(label.lowercased())")
        }
    }
}

/// Fields the agent left alone, each with a button to change it too. For a new item they are empty and can be added.
struct OtherFields<Field: RawRepresentable & Hashable>: View where Field.RawValue == String {
    let fields: [Field]
    let isNew: Bool
    let propose: (Field) -> Void

    var body: some View {
        if fields.isEmpty {
            EmptyView()
        } else if isNew {
            rows
        } else {
            DisclosureGroup("Change something else") { rows }
        }
    }

    private var rows: some View {
        ForEach(fields, id: \.self) { field in
            LabeledContent(field.rawValue) {
                Button(isNew ? "Add" : "Change") { propose(field) }
                    .buttonStyle(.link)
                    .accessibilityLabel("\(isNew ? "Add" : "Change") \(field.rawValue.lowercased())")
            }
        }
    }
}

struct ZoneNotice: View {
    var body: some View {
        if let note = Describe.zoneNote { Notice(note, symbol: "globe", color: .orange) }
    }
}

/// A date in the time zone of the Mac that has the calendars.
struct ProposedDate: View {
    let label: String
    @Binding var date: Date
    let allDay: Bool

    var body: some View {
        DatePicker(label, selection: $date, displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            .environment(\.timeZone, Describe.calendar.timeZone).environment(\.calendar, Describe.calendar)
        // The picker does not name the weekday.
        Text(Describe.when(date, allDay: true)).font(.caption).foregroundStyle(.secondary)
    }
}

/// Edits the fields an agent proposed. Every one of them is shown; for an edit, the other fields stay as they are.
struct EventFieldsEditor: View {
    @Binding var fields: EventFields
    let isNew: Bool
    /// The event as it is now. Nil for a new one, or until it is known; then nothing else can be changed.
    let base: EventSnapshot?
    let span: Span
    /// cal-gate wrote the repeat, not the agent.
    var movedRepeat = false

    private var allDay: Bool { fields.allDay ?? base?.allDay ?? false }

    var body: some View {
        ZoneNotice()
        ForEach(EventField.allCases.filter(fields.sets), id: \.self) { field in
            ProposedField(label: field.rawValue, was: was(field), takeBack: takeBack(field), isNew: isNew, note: note(field)) { control(field) }
        }
        if span == .future || fields.sets(.recurrence), let skipped = Describe.skipped(fields, base: base) { Notice(warning: skipped) }
        if isNew || base != nil {
            OtherFields(fields: EventField.editable.filter { !fields.sets($0) }, isNew: isNew) { field in change { $0.propose(field, base: base) } }
        }
    }

    /// Other times can move a series to other weekdays or another end. The repeat shown is the one that will be saved.
    private func change(_ edit: (inout EventFields) -> Void) {
        var new = fields
        edit(&new)
        if span == .future, let base { new.moveRepeat(of: base, after: fields, moved: movedRepeat, local: Describe.calendar.timeZone) }
        fields = new
    }

    private func was(_ field: EventField) -> String? {
        guard let base else { return nil }
        // An edit of a whole-day event says again that it is one.
        if field == .allDay, fields.allDay == base.allDay { return "Not changed" }
        return Describe.was(Describe.value(field, base))
    }

    /// Writing the text of these on a CalDAV calendar drops what other apps keep beside it (see `VEvent.apply`).
    private func note(_ field: EventField) -> String? {
        guard let base, base.id.hasPrefix("caldav:") else { return nil }
        switch field {
        case .location where !(base.location ?? "").isEmpty && fields.location != base.location: return "A link to a place on the map is removed."
        case .notes where !(base.notes ?? "").isEmpty && fields.notes != base.notes: return "Formatting in the notes is removed."
        default: return nil
        }
    }

    private func takeBack(_ field: EventField) -> (() -> Void)? {
        guard isNew || base != nil, fields.canTakeBack(field, base: base, span: span) else { return nil }
        return { change { $0.takeBack(field, base: base) } }
    }

    @ViewBuilder private func control(_ field: EventField) -> some View {
        switch field {
        case .title: text(field, \.title)
        case .location: text(field, \.location)
        case .notes: text(field, \.notes)
        case .url: text(field, \.url)
        case .start:
            ProposedDate(label: "Start", date: Binding(get: { fields.start ?? Date() }, set: { date in change { $0.setStart(date, base: base) } }), allDay: allDay)
        case .end:
            ProposedDate(label: "End", date: Binding(get: { fields.end ?? Date() }, set: { fields.end = $0 }), allDay: allDay)
        // Typing separates tags by commas, which would split one that has a comma in it.
        case .tags where fields.tags?.contains { $0.contains(",") } != true:
            ProposedText(label: "Tags", text: Binding(get: { (fields.tags ?? []).joined(separator: ", ") }, set: {
                fields.tags = $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }))
        default: FieldValue(text: Describe.value(field, fields, allDay: allDay) ?? "")
        }
    }

    private func text(_ field: EventField, _ key: WritableKeyPath<EventFields, String?>) -> some View {
        ProposedText(label: field.rawValue, text: Binding(get: { fields[keyPath: key] ?? "" }, set: { fields[keyPath: key] = $0 }))
    }
}

struct ReminderFieldsEditor: View {
    @Binding var fields: ReminderFields
    let isNew: Bool
    /// The reminder as it is now. Nil for a new one, or until it is known; then nothing else can be changed.
    let base: ReminderSnapshot?

    var body: some View {
        ZoneNotice()
        ForEach(ReminderField.allCases.filter(fields.sets), id: \.self) { field in
            ProposedField(label: field.rawValue, was: base.map { Describe.was(Describe.value(field, $0)) },
                          takeBack: isNew ? (field == .title ? nil : { fields.takeBack(field) }) : base.map { _ in { fields.takeBack(field) } },
                          isNew: isNew) { control(field) }
        }
        if let skipped = Describe.skipped(fields, base: base) { Notice(warning: skipped) }
        if isNew || base != nil {
            OtherFields(fields: ReminderField.editable.filter { !fields.sets($0) }, isNew: isNew) { fields.propose($0, base: base) }
        }
    }

    @ViewBuilder private func control(_ field: ReminderField) -> some View {
        switch field {
        case .title: text(field, \.title)
        case .notes: text(field, \.notes)
        case .url: text(field, \.url)
        case .due:
            let allDay = fields.due?.allDay ?? true
            ProposedDate(label: "Due", date: Binding(get: { fields.due?.date ?? Date() },
                                                     set: { fields.due = DateComponentsValue(date: $0, allDay: allDay) }), allDay: allDay)
        case .priority: PriorityPicker(priority: Binding(get: { fields.priority ?? 0 }, set: { fields.priority = $0 }), current: base?.priority)
        default: FieldValue(text: Describe.value(field, fields) ?? "")
        }
    }

    private func text(_ field: ReminderField, _ key: WritableKeyPath<ReminderFields, String?>) -> some View {
        ProposedText(label: field.rawValue, text: Binding(get: { fields[keyPath: key] ?? "" }, set: { fields[keyPath: key] = $0 }))
    }
}

/// The priorities Reminders offers. Another value the agent asked for, or the reminder has, stays its own choice.
struct PriorityPicker: View {
    @Binding var priority: Int
    let current: Int?

    var body: some View {
        Picker("Priority", selection: $priority) {
            ForEach(Self.choices([priority, current].compactMap { $0 }), id: \.self) { Text(Describe.priority($0)).tag($0) }
        }
        .fixedSize()
    }

    static func choices(_ used: [Int]) -> [Int] {
        let usual = [0, 1, 5, 9]
        return usual + Set(used).subtracting(usual).sorted()
    }
}
