import AppKit
import CalGateCore
import SwiftUI

/// Short human text for requests, operations and items, shared by menus, notifications and windows.
@MainActor
public enum Describe {
    /// With the weekday, which is how people check a date.
    static let dateTime = formatter("EEEdMMMyjmm")
    static let dateOnly = formatter("EEEdMMMy")
    static let timeOnly: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f
    }()

    private static func formatter(_ template: String) -> DateFormatter {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate(template); return f
    }

    /// The time zone of the Mac whose calendars are shown, and whether that Mac has said so.
    private(set) static var calendar = Calendar.current
    private(set) static var knowsZone = true

    /// VoiceOver says this, for a result that appears away from the button that was pressed.
    static func announce(_ text: String) { AccessibilityNotification.Announcement(visible(text)).post() }

    static func use(zone: TimeZone?) {
        knowsZone = zone != nil
        calendar.timeZone = zone ?? .current
        for formatter in [dateTime, dateOnly, timeOnly] { formatter.timeZone = calendar.timeZone }
    }

    /// Said next to dates when they are not in this Mac's time zone.
    static var zoneNote: String? {
        guard knowsZone else { return "The other Mac has not said which time zone it uses. Dates may be off." }
        guard calendar.timeZone.identifier != TimeZone.current.identifier else { return nil }
        return "Dates and times are in the other Mac's time zone, \(calendar.timeZone.identifier)."
    }

    /// Text from agents and calendars on one line, with anything invisible marked.
    static func visible(_ text: String) -> String { isolated(VisibleText.show(text)) }

    /// `visible`, cut with "…". For titles on a line with other text; the full title is in its own field.
    static func short(_ text: String, _ limit: Int = 80) -> String { isolated(VisibleText.short(text, limit)) }

    /// A title set apart from the words of cal-gate, so that a date written in it is not taken for the date of the event.
    static func quoted(_ title: String) -> String { "\u{201C}\(short(title))\u{201D}" }

    /// Keeps Hebrew or Arabic text from reordering the date or calendar written after it.
    private static func isolated(_ text: String) -> String {
        let ranges: [ClosedRange<UInt32>] = [0x590...0x8FF, 0xFB1D...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF]
        return text.unicodeScalars.contains { scalar in ranges.contains { $0.contains(scalar.value) } } ? "\u{2068}\(text)\u{2069}" : text
    }

    public static func when(_ date: Date, allDay: Bool = false) -> String {
        allDay ? dateOnly.string(from: date) : dateTime.string(from: date)
    }

    public static func range(_ start: Date, _ end: Date, allDay: Bool) -> String {
        if allDay {
            let last = lastDay(start, end)
            return calendar.isDate(start, inSameDayAs: last) ? dateOnly.string(from: start)
                : "\(dateOnly.string(from: start)) to \(dateOnly.string(from: last))"
        }
        if calendar.isDate(start, inSameDayAs: end) { return "\(dateTime.string(from: start)) to \(timeOnly.string(from: end))" }
        return "\(dateTime.string(from: start)) to \(dateTime.string(from: end))"
    }

    /// An all-day end is either the last day or the midnight after it; both name the same last day.
    static func lastDay(_ start: Date, _ end: Date) -> Date { end > start ? max(start, end.addingTimeInterval(-1)) : start }

    public static func verb(_ op: Operation) -> String {
        switch op {
        case .createEvent: return "Create event"
        case .editEvent: return "Edit event"
        case .deleteEvent: return "Delete event"
        case .moveEvent: return "Move event"
        case .createReminder: return "Create reminder"
        case .editReminder: return "Edit reminder"
        case .setReminderCompleted(_, let done): return done ? "Complete reminder" : "Reopen reminder"
        case .deleteReminder: return "Delete reminder"
        }
    }

    /// The item ID an operation targets, if it changes an existing item.
    public static func target(_ op: Operation) -> (id: String, kind: ItemKind)? {
        switch op {
        case .createEvent, .createReminder: return nil
        case .editEvent(let id, _, _), .deleteEvent(let id, _), .moveEvent(let id, _, _): return (id, .event)
        case .editReminder(let id, _), .setReminderCompleted(let id, _), .deleteReminder(let id): return (id, .reminder)
        }
    }

    public static func span(_ op: Operation) -> Span? {
        switch op {
        case .editEvent(_, _, let s), .deleteEvent(_, let s), .moveEvent(_, _, let s): return s
        default: return nil
        }
    }

    /// One-line summary used in the menu bar and notifications. `title` names the item of a change that was made.
    public static func line(_ op: Operation, model: GateModel?, title: String? = nil) -> String {
        switch op {
        case .createEvent(let f):
            var when = f.start.map { Self.when($0, allDay: f.allDay ?? false) } ?? ""
            if let start = f.start, let end = f.end { when = range(start, end, allDay: f.allDay ?? false) }
            return "\(verb(op)): \(quoted(f.title ?? "untitled")), \(when)\(place(f.calendarId, model))"
        case .createReminder(let f):
            let due = f.due.map { ", due \(when($0.date, allDay: $0.allDay))" } ?? ""
            return "\(verb(op)): \(quoted(f.title ?? "untitled"))\(due)\(place(f.calendarId, model))"
        case .moveEvent(let id, let to, _): return "\(verb(op))\(named(id, model, title)) to \(model?.calendarTitle(to) ?? to)"
        default: return verb(op) + (target(op).map { named($0.id, model, title) } ?? "")
        }
    }

    private static func place(_ calendarId: String?, _ model: GateModel?) -> String {
        calendarId.map { " in \(model?.calendarTitle($0) ?? $0)" } ?? ""
    }

    /// The title of the item a request is about, when it is known.
    private static func named(_ id: String, _ model: GateModel?, _ title: String?) -> String {
        if let title { return ": \(quoted(title))" }
        switch model?.targets[id] {
        case .event(let e)?: return ": \(quoted(e.title))"
        case .reminder(let r)?: return ": \(quoted(r.title))"
        case nil: return ""
        }
    }

    /// True when `line` says everything the request does, so it can be approved without opening it: one new event
    /// with only a title, times and a calendar, in this Mac's time zone.
    static func fullyDescribed(_ r: RequestRecord) -> Bool {
        guard r.operations.count == 1, case .createEvent(let f)? = r.operations.first, let title = f.title, fits(title),
              isPlain(title), knowsZone, zoneNote == nil else { return false }
        return f == EventFields(calendarId: f.calendarId, title: title, start: f.start, end: f.end, allDay: f.allDay)
    }

    /// Only letters, digits, emoji and common punctuation, so that nothing in a title can look like the quote that ends it and
    /// be followed by another date.
    static func isPlain(_ title: String) -> Bool {
        guard !VisibleText.hides(title) else { return false }
        let apostrophes: Set<Unicode.Scalar> = ["'", "\u{2019}"]
        var last: Unicode.Scalar?
        for scalar in title.unicodeScalars {
            defer { last = scalar }
            if apostrophes.contains(scalar) {
                if last.map(apostrophes.contains) == true { return false }
                continue
            }
            if " .,:;!?-()/&+#@%\u{2013}\u{20AC}\u{A3}\u{30FC}".unicodeScalars.contains(scalar) { continue }
            let kind = scalar.properties
            // The last two join and colour emoji.
            if scalar.value > 0xFF, kind.isEmoji || scalar == "\u{200D}" || scalar == "\u{FE0F}" { continue }
            switch kind.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .otherLetter, .decimalNumber: continue
            // Accents and vowel signs belong to a letter. On their own some look like a quote.
            case .nonspacingMark, .spacingMark:
                guard let before = last?.properties, before.isAlphabetic || before.generalCategory == .nonspacingMark else { return false }
            default: return false
            }
        }
        return true
    }

    /// Short enough as counted and as drawn for the text after it to stay on screen. One character can be a long run of
    /// joined emoji or very wide.
    static func fits(_ name: String) -> Bool {
        name.unicodeScalars.count <= 40 && (name as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width <= 300
    }

    /// The fields an operation sets, without those its line already gives for a new item.
    static func changedNames(_ op: Operation) -> [String] {
        switch op {
        case .createEvent(let f):
            return EventField.allCases.filter { f.sets($0) && ![.title, .start, .end].contains($0) }.map(\.rawValue)
        case .editEvent(_, let f, _):
            return (f.calendarId == nil ? [] : ["Calendar"]) + EventField.allCases.filter(f.sets).map(\.rawValue)
        case .createReminder(let f):
            return ReminderField.allCases.filter { f.sets($0) && ![.title, .due].contains($0) }.map(\.rawValue)
        case .editReminder(_, let f):
            return (f.calendarId == nil ? [] : ["List"]) + ReminderField.allCases.filter(f.sets).map(\.rawValue)
        default: return []
        }
    }

    /// Every field the operations set, such as "Notes (3), Repeat", nil when there is none to name.
    static func changes(_ ops: [Operation]) -> String? {
        var names: [String] = [], counts: [String: Int] = [:]
        for name in ops.flatMap(changedNames) {
            if counts[name] == nil { names.append(name) }
            counts[name, default: 0] += 1
        }
        return names.isEmpty ? nil : names.map { counts[$0] == 1 ? $0 : "\($0) (\(counts[$0]!))" }.joined(separator: ", ")
    }

    /// The small line of a request in a list. An edit names its fields first, or two edits of one event look the same.
    static func caption(_ r: RequestRecord, at time: Date) -> String {
        var parts = [agent(r.agent), when(time)]
        let ops = approved(r)
        if ops.count == 1, let names = editedNames(ops[0].operation) { parts.insert(few(names), at: 0) }
        return parts.joined(separator: " \u{B7} ")
    }

    /// The changes as the user approved them, which can be less or more than what was asked for, with their places in the
    /// request. Before a decision, and when nothing was approved, everything that was asked for.
    nonisolated static func approved(_ r: RequestRecord) -> [(index: Int, operation: Operation)] {
        let all = (r.finalOperations ?? r.operations).enumerated().map { (index: $0.offset, operation: $0.element) }
        let kept = all.filter { !r.skipped.contains($0.index) }
        return kept.isEmpty ? all : kept
    }

    /// The fields an edit sets, nil for any other operation.
    static func editedNames(_ op: Operation) -> String? {
        switch op {
        case .editEvent, .editReminder: return changes([op])
        default: return nil
        }
    }

    /// At most three names, so that an edit of many fields cannot push who made it off the line.
    private static func few(_ names: String) -> String {
        let all = names.components(separatedBy: ", ")
        return all.count > 4 ? "\(all.prefix(3).joined(separator: ", ")) and \(all.count - 3) more" : names
    }

    /// The same for a change in the log.
    static func caption(_ e: LogEntry, calendar: String) -> String {
        let names = e.action == "edit" ? changed(e.before, e.after) : nil
        return ([names.map(few), when(e.time), agent(e.agent), calendar].compactMap { $0 }).joined(separator: " \u{B7} ")
    }

    /// True when a text the operation sets has characters that do not show normally.
    static func hidesText(_ op: Operation) -> Bool {
        let values: [String?]
        switch op {
        case .createEvent(let f), .editEvent(_, let f, _): values = [f.title, f.location, f.notes, f.url] + (f.tags ?? [])
        case .createReminder(let f), .editReminder(_, let f): values = [f.title, f.notes, f.url]
        default: values = []
        }
        return values.contains { $0.map { VisibleText.hides($0, lines: true) } ?? false }
    }

    /// Which dates of a repeating event an operation reaches, nil when `event` does not repeat or is not known yet.
    static func scope(_ op: Operation, _ event: EventSnapshot?) -> String? {
        let repeats = event.map { $0.isRecurring || $0.recurrence != nil } ?? false
        switch op {
        case .editEvent(_, _, .future): return "Changes this date and all later ones."
        case .editEvent(_, let f, .this) where repeats:
            return f.sets(.recurrence) ? "Changes how the whole series repeats." : "Changes only this date. The other dates stay."
        case .deleteEvent(_, .future): return "Deletes this date and all later ones."
        case .deleteEvent(_, .this) where repeats: return "Deletes only this date. The other dates stay."
        case .moveEvent(_, _, .future): return "Moves the whole series, every date."
        default: return nil
        }
    }

    /// One change in full, or several as counts: naming only the first would leave the others unmentioned.
    /// `shown` has the items as they were on screen, by operation index, for a change that is not in the log yet.
    public static func request(_ r: RequestRecord, model: GateModel?, shown: [Int: ItemSnapshot] = [:]) -> String {
        let ops = approved(r)
        guard ops.count < 2 else { return batch(ops.map(\.operation)) }
        return ops.first.map { line($0.operation, model: model, title: model?.loggedTitle(r, $0.index) ?? shown[$0.index].map(title)) } ?? "Empty request"
    }

    /// "6 changes: 5 deletions, 1 new event", with what cannot be taken back lightly first.
    private static func batch(_ ops: [Operation]) -> String {
        let kinds = ops.map(countName)
        let counts = [("deletion", "deletions"), ("move", "moves"), ("edit", "edits"), ("completed reminder", "completed reminders"),
                      ("reopened reminder", "reopened reminders"), ("new event", "new events"), ("new reminder", "new reminders")]
            .compactMap { one, many -> String? in
                let count = kinds.filter { $0 == one }.count
                return count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
            }
        return "\(ops.count) changes: \(counts.joined(separator: ", "))"
    }

    private static func countName(_ op: Operation) -> String {
        switch op {
        case .createEvent: return "new event"
        case .createReminder: return "new reminder"
        case .editEvent(_, let f, _) where f.calendarId != nil: return "move"
        case .editReminder(_, let f) where f.calendarId != nil: return "move"
        case .editEvent, .editReminder: return "edit"
        case .deleteEvent, .deleteReminder: return "deletion"
        case .moveEvent: return "move"
        case .setReminderCompleted(_, let done): return done ? "completed reminder" : "reopened reminder"
        }
    }

    /// Why an approval did not end as applied, nil when it did.
    static func problem(_ result: Result<RequestRecord, WireError>) -> String? {
        switch result {
        case .failure(let error): return visible(error.message)
        case .success(let record) where record.state == .applied: return nil
        case .success(let record):
            guard let result = record.results?.first(where: { !$0.ok && !record.skipped.contains($0.index) }) else { return state(record.state) }
            return error(result) ?? state(record.state)
        }
    }

    /// True when it is not known whether the change was made. The log keeps an entry for these, and for no other failure.
    /// After a crash with a damaged log the entry can be missing.
    static func unclear(_ result: OperationResult) -> Bool { !result.ok && (result.logEntryId != nil || result.error == OperationResult.interrupted) }
    static func unclear(_ record: RequestRecord) -> Bool { record.state == .failed && record.results?.contains(where: unclear) == true }

    static func error(_ result: OperationResult) -> String? {
        guard let error = result.error else { return nil }
        guard unclear(result) else { return plain(error) }
        return "This change was not confirmed, so it may or may not have been made. Look in Calendar or Reminders before you ask for it again."
            + detail(error)
    }

    /// The technical part of an unclear answer.
    static func detail(_ error: String) -> String {
        let text = error.replacingOccurrences(of: "check the item: ", with: "")
        return text.hasPrefix("interrupted") ? "" : " (Detail: \(short(text, 300)))"
    }

    static func outcome(_ record: RequestRecord) -> String {
        if record.state == .refused, isAgainstSettings(record) { return "Not allowed by your settings" }
        if record.state == .refused, isHidden(record) { return "Hidden from agents, not found or not readable" }
        return unclear(record) ? "Not confirmed" : state(record.state)
    }

    /// The same in one or two words, for a list.
    static func badge(_ record: RequestRecord) -> String {
        record.state == .refused ? (isAgainstSettings(record) ? "Not allowed" : isHidden(record) ? "Not visible" : "Refused") : outcome(record)
    }

    /// Other requests are refused because they are not valid or something could not be read.
    private static func isAgainstSettings(_ record: RequestRecord) -> Bool {
        ["read_only", "calendar_not_modifiable"].contains(record.refusalCode)
    }

    /// Agents get one answer for all three, and the record does not tell more.
    private static func isHidden(_ record: RequestRecord) -> Bool { record.refusalCode == "hidden_or_not_found" }

    /// An error in the user's words: without the kind of error that agents get before it.
    static func plain(_ error: String) -> String {
        if error.hasPrefix("not found: ") { return "This item, its calendar or its list can no longer be found." }
        guard let kind = ["backend: ", "invalid: "].first(where: error.hasPrefix) else { return visible(error) }
        let text = error.dropFirst(kind.count)
        return visible(text.prefix(1).uppercased() + text.dropFirst() + (text.last?.isPunctuation == true ? "" : "."))
    }

    /// Reasons to look twice. That the user chose to be asked is none.
    static func warnings(_ r: RequestRecord) -> [String] { r.reasons.filter { Policy.levelCalendar($0) == nil }.map(sentence) }

    /// A reason of cal-gate as the user reads it.
    static func sentence(_ reason: String) -> String { visible(reason.prefix(1).uppercased() + reason.dropFirst()) + "." }

    static func askedFirst(_ calendar: String) -> String { "You chose \u{201C}\(level(.writeWithApproval))\u{201D} for \(quoted(calendar))." }

    /// What a change in the log did, before the title of its item.
    static func did(_ e: LogEntry) -> String {
        let done = ["create": "added", "edit": "changed", "delete": "deleted", "move": "moved", "complete": "completed", "uncomplete": "reopened"][e.action]
        guard let done else { return e.action == "undo" ? "Undo" : e.action.capitalized }
        return e.completed ? done.capitalized : "May have \(done)"
    }

    private static func title(_ item: ItemSnapshot) -> String {
        switch item {
        case .event(let e): return e.title
        case .reminder(let r): return r.title
        }
    }

    private static func home(_ item: ItemSnapshot) -> String {
        switch item {
        case .event(let e): return e.calendarId
        case .reminder(let r): return r.calendarId
        }
    }

    /// `fields` with exact values where those leave something out: seconds, and a time zone that is the one of this Mac.
    private static func compared(_ item: ItemSnapshot) -> [(String, String)] {
        let alarms: [Alarm]
        switch item {
        case .event(let e): alarms = e.alarms
        case .reminder(let r): alarms = r.alarms
        }
        let shown = fields(item).map { $0.0 == EventField.alarms.rawValue ? ($0.0, "\(alarms)") : $0 }
        guard case .event(let e) = item else { return shown }
        return shown.filter { !["When", EventField.timeZone.rawValue].contains($0.0) }
            + [("When", "\(e.start.timeIntervalSince1970) \(e.end.timeIntervalSince1970) \(e.allDay)"),
               (EventField.timeZone.rawValue, e.allDay ? "" : e.timeZone ?? "")]
    }

    private static let order = ["Title", "When"] + EventField.allCases.map(\.rawValue)

    /// The fields that are different after a change, nil when there is nothing to compare.
    static func changed(_ before: ItemSnapshot?, _ after: ItemSnapshot?) -> String? {
        guard let before, let after else { return nil }
        let old = compared(before), new = compared(after)
        var names = (old + new).map(\.0).filter { name in old.first { $0.0 == name }?.1 != new.first { $0.0 == name }?.1 }
        if home(before) != home(after) { names.insert({ if case .reminder = after { return "List" } else { return "Calendar" } }(), at: 0) }
        var seen: Set<String> = []
        names = names.filter { seen.insert($0).inserted }
        if case .event = after {
            func place(_ name: String) -> Int { name == "Calendar" ? -1 : order.firstIndex(of: name) ?? order.count }
            names.sort { place($0) < place($1) }
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    public static func agent(_ a: AgentIdentity) -> String {
        // A slash in the name must not look like the one that separates it from the process.
        let label = short(a.label, 60)
        var parts = [a.label.contains(where: "/\u{2044}\u{2215}\u{FF0F}".contains) ? "\u{201C}\(label)\u{201D}" : label]
        // The label is what the agent calls itself; the process name comes from macOS.
        if let p = a.process, p != a.label { parts.append(short(p, 60)) }
        return parts.joined(separator: " / ")
    }

    public static func state(_ s: RequestState) -> String {
        switch s {
        case .pending: return "Waiting"
        case .applying: return "Applying"
        case .applied: return "Applied"
        case .partiallyApplied: return "Partly applied"
        case .failed: return "Failed"
        case .denied: return "Denied"
        case .cancelled: return "Cancelled"
        case .expired: return "Expired"
        case .refused: return "Refused by cal-gate"
        }
    }

    public static func level(_ l: AccessLevel) -> String {
        switch l {
        case .hidden: return "Hidden"
        case .readOnly: return "Read only"
        case .writeWithApproval: return "Ask me first"
        case .write: return "Change without asking"
        }
    }

    /// The words Reminders uses. Other values are kept as numbers, because the words would not say which one it is.
    public static func priority(_ value: Int) -> String {
        switch value {
        case 0: return "None"
        case 1: return "High"
        case 5: return "Medium"
        case 9: return "Low"
        case 2...4: return "\(value) (high)"
        case 6...8: return "\(value) (low)"
        default: return "\(value)"
        }
    }

    /// The proposed value of a field, nil when the edit leaves it as it is.
    static func value(_ field: EventField, _ f: EventFields, allDay: Bool) -> String? {
        switch field {
        case .title: return f.title
        case .start: return f.start.map { when($0, allDay: allDay) }
        case .end: return f.end.map { when($0, allDay: allDay) }
        case .allDay: return f.allDay.map(yesNo)
        case .timeZone: return f.timeZone.map { $0.isEmpty ? "(none)" : $0 }
        case .location: return f.location.map(orCleared)
        case .notes: return f.notes.map(orCleared)
        case .url: return f.url.map(orCleared)
        case .alarms: return f.alarms.map(alarms)
        case .availability: return f.availability
        case .recurrence: return f.clearRecurrence == true ? "(removed)" : f.recurrence.map(recurrence)
        case .tags: return f.tags.map { orCleared(tags($0)) }
        case .status: return f.status.map(orCleared)
        case .privacy: return f.privacy.map(orCleared)
        case .priority: return f.priority.map { $0 == 0 ? "(cleared)" : "\($0)" }
        case .color: return f.color.map(orCleared)
        }
    }

    /// The present value of a field, nil when the event has none.
    static func value(_ field: EventField, _ e: EventSnapshot) -> String? {
        switch field {
        case .title: return e.title
        case .start: return when(e.start, allDay: e.allDay)
        case .end: return when(e.allDay ? lastDay(e.start, e.end) : e.end, allDay: e.allDay)
        case .allDay: return yesNo(e.allDay)
        case .timeZone: return e.allDay ? nil : e.timeZone
        case .location: return filled(e.location)
        case .notes: return filled(e.notes)
        case .url: return filled(e.url)
        case .alarms: return e.alarms.isEmpty ? nil : alarms(e.alarms)
        case .availability: return e.availability
        case .recurrence: return e.recurrence.map(recurrence) ?? (e.isRecurring ? "part of a repeating event" : nil)
        case .tags: return filled(e.tags.map(tags))
        case .status: return e.status
        case .privacy: return e.privacy
        case .priority: return e.priority.flatMap { $0 > 0 ? "\($0)" : nil }
        case .color: return e.color
        }
    }

    static func value(_ field: ReminderField, _ f: ReminderFields) -> String? {
        switch field {
        case .title: return f.title
        case .start: return f.start.map { when($0.date, allDay: $0.allDay) }
        case .due: return f.due.map { when($0.date, allDay: $0.allDay) }
        case .notes: return f.notes.map(orCleared)
        case .url: return f.url.map(orCleared)
        case .alarms: return f.alarms.map(alarms)
        case .priority: return f.priority.map(priority)
        case .completed: return f.completed.map(yesNo)
        case .recurrence: return f.clearRecurrence == true ? "(removed)" : f.recurrence.map(recurrence)
        }
    }

    static func value(_ field: ReminderField, _ r: ReminderSnapshot) -> String? {
        switch field {
        case .title: return r.title
        case .start: return r.start.map { when($0.date, allDay: $0.allDay) }
        case .due: return r.due.map { when($0.date, allDay: $0.allDay) }
        case .notes: return filled(r.notes)
        case .url: return filled(r.url)
        case .alarms: return r.alarms.isEmpty ? nil : alarms(r.alarms)
        case .priority: return r.priority == 0 ? nil : priority(r.priority)
        case .completed: return yesNo(r.completed)
        case .recurrence: return r.recurrence.map(recurrence)
        }
    }

    /// What stands below a proposed value.
    static func was(_ old: String?) -> String { "Was: \(old.map { VisibleText.show($0, lines: true) } ?? "(none)")" }

    /// A tag with a comma in it must not look like two.
    private static func tags(_ tags: [String]) -> String { tags.map { $0.contains(",") ? "\u{201C}\($0)\u{201D}" : $0 }.joined(separator: ", ") }
    private static func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }
    private static func orCleared(_ text: String) -> String { text.isEmpty ? "(cleared)" : text }
    private static func filled(_ text: String?) -> String? { text.flatMap { $0.isEmpty ? nil : $0 } }

    public static func fields(_ e: EventSnapshot) -> [(String, String)] {
        var out: [(String, String)] = [("Title", e.title), ("When", range(e.start, e.end, allDay: e.allDay))]
        for field in EventField.allCases where ![.title, .start, .end, .allDay].contains(field) {
            guard let value = value(field, e) else { continue }
            // Only what is out of the ordinary.
            if field == .timeZone, value == calendar.timeZone.identifier { continue }
            if field == .availability, value == "busy" { continue }
            out.append((field.rawValue, value))
        }
        if let v = e.organizer, !v.isEmpty { out.append(("Organizer", v)) }
        let others = e.attendees.filter { !$0.isCurrentUser }
        if !others.isEmpty { out.append(("Attendees", others.map(guest).joined(separator: "\n"))) }
        return out
    }

    /// A name is what the guest or the sender chose, so the address stands beside it.
    private static func guest(_ a: Attendee) -> String {
        let address = a.email.map { VisibleText.show($0) }
        guard let name = filled(a.name).map({ VisibleText.show($0) }), name != address else { return address ?? "?" }
        return address.map { "\(name) <\($0)>" } ?? name
    }

    public static func fields(_ r: ReminderSnapshot) -> [(String, String)] {
        ReminderField.allCases.compactMap { field in value(field, r).map { (field.rawValue, $0) } }
    }

    public static func fields(_ s: ItemSnapshot) -> [(String, String)] {
        switch s {
        case .event(let e): return fields(e)
        case .reminder(let r): return fields(r)
        }
    }

    static func alarms(_ a: [Alarm]) -> String {
        if a.isEmpty { return "(none)" }
        return a.map { alarm in
            if let place = alarm.place { return place.isEmpty ? "at a place" : "at \(place)" }
            if let d = alarm.absolute { return when(d) }
            let minutes = Int(-(alarm.relativeSeconds ?? 0) / 60)
            return "\(length(abs(minutes))) \(minutes >= 0 ? "before" : "after")\(alarm.fromEnd == true ? " the end" : "")"
        }.joined(separator: ", ")
    }

    private static func length(_ minutes: Int) -> String {
        for (unit, size) in [("day", 1440), ("hour", 60)] where minutes > 0 && minutes % size == 0 {
            return "\(minutes / size) \(unit)\(minutes == size ? "" : "s")"
        }
        return "\(minutes) min"
    }

    /// What a new or changed repeat leaves out, such as "Months without a day 31 are skipped". Also when only the day the
    /// series starts on changes. Nil when that is nothing, or no more than before.
    static func skipped(_ f: EventFields, base: EventSnapshot?) -> String? {
        guard f.clearRecurrence != true, f.recurrence != nil || f.start != nil, let repeats = f.recurrence ?? base?.recurrence,
              let start = f.start ?? base?.start else { return nil }
        let text = skipped(repeats, start, zone: f.allDay ?? base?.allDay ?? false ? nil : f.timeZone ?? base?.timeZone)
        let before = base.flatMap { base in base.recurrence.flatMap { skipped($0, base.start, zone: base.allDay ? nil : base.timeZone) } }
        return f.recurrence == nil && text == before ? nil : text
    }

    static func skipped(_ f: ReminderFields, base: ReminderSnapshot?) -> String? {
        guard f.clearRecurrence != true, let repeats = f.recurrence, let due = f.due ?? base?.due else { return nil }
        return skipped(repeats, due.date, zone: nil)
    }

    private static func skipped(_ r: Recurrence, _ start: Date, zone: String?) -> String? {
        r.skippedMonths(start: start, in: zone.flatMap(TimeZone.init(identifier:)) ?? calendar.timeZone).map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }
    }

    static func recurrence(_ r: Recurrence) -> String {
        if r.frequency == "none" { return "(removed)" }
        let units = ["daily": "days", "weekly": "weeks", "monthly": "months", "yearly": "years"]
        var s = r.interval > 1 ? "every \(r.interval) \(units[r.frequency] ?? r.frequency)" : r.frequency
        // WKST only says which day a week starts on.
        let pattern = (r.pattern ?? "").split(separator: ";").filter { !$0.hasPrefix("WKST=") }.joined(separator: ";")
        if !pattern.isEmpty, let words = RepeatWords.say(r, pattern: pattern) {
            s += " \(words)"
        } else {
            if let days = r.daysOfWeek, !days.isEmpty {
                let names = Calendar.current.shortWeekdaySymbols
                // Without a pattern, a monthly or yearly rule means every such day in it, not one of them.
                s += (r.frequency == "weekly" || !pattern.isEmpty ? " on " : ", every ")
                    + days.filter { (1...7).contains($0) }.map { names[$0 - 1] }.joined(separator: ", ")
            }
            if !pattern.isEmpty { s += " (\(visible(pattern)))" }
        }
        // An end that is not the end of a day can leave out the occurrence of that day.
        if let end = r.end {
            let wholeDay = abs(calendar.endOfDay(end).timeIntervalSince(end)) < 1 || calendar.startOfDay(for: end) == end
            s += " until \(when(end, allDay: wholeDay))"
        }
        if let count = r.count { s += ", \(count) time\(count == 1 ? "" : "s")" }
        return s
    }
}
