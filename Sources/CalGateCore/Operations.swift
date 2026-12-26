import Foundation

/// Which occurrences a change applies to. Only meaningful for recurring events.
public enum Span: String, Codable {
    case this
    case future
}

/// Writable event fields. `nil` means unchanged.
public struct EventFields: Codable, Equatable {
    public var calendarId: String?
    public var title: String?
    public var start: Date?
    public var end: Date?
    public var allDay: Bool?
    public var timeZone: String?
    public var location: String?
    public var notes: String?
    public var url: String?
    public var alarms: [Alarm]?
    public var availability: String?
    public var recurrence: Recurrence?
    /// True removes repetition (`--repeat none`). Takes precedence over `recurrence`.
    public var clearRecurrence: Bool?
    /// Extended fields, CalDAV calendars only (see `CalendarInfo.extendedFields`). `[]`, `""` or 0 clears.
    public var tags: [String]?
    public var status: String?
    public var privacy: String?
    public var priority: Int?
    public var color: String?

    public static let availabilityValues = ["busy", "free", "tentative", "unavailable"]
    public static let statusValues = ["confirmed", "tentative", "cancelled"]
    public static let privacyValues = ["public", "private", "confidential"]

    /// Names of the extended fields this edit sets; empty when it sets none.
    public var extendedFieldNames: [String] {
        var names: [String] = []
        if tags != nil { names.append("tags") }
        if status != nil { names.append("status") }
        if privacy != nil { names.append("privacy") }
        if priority != nil { names.append("priority") }
        if color != nil { names.append("color") }
        return names
    }

    /// What is wrong with the availability, extended field values, repeat rule or alarms, or nil. Agents can send any JSON over the socket, and these values
    /// end up in iCalendar text, so they are checked here and not only in the CLI.
    public var valueProblem: String? {
        if let v = availability, !v.isEmpty, !Self.availabilityValues.contains(v) { return "availability must be busy, free, tentative or unavailable" }
        if let v = status, !v.isEmpty, !Self.statusValues.contains(v) { return "status must be confirmed, tentative or cancelled" }
        if let v = privacy, !v.isEmpty, !Self.privacyValues.contains(v) { return "privacy must be public, private or confidential" }
        if let v = priority, !(0...9).contains(v) { return "priority must be 0-9" }
        if let v = color, !v.isEmpty {
            let hex = v.hasPrefix("#") && v.count == 7 && v.dropFirst().allSatisfy(\.isHexDigit)
            let name = v.count <= 30 && v.allSatisfy { $0.isASCII && $0.isLetter }
            if !hex && !name { return "color must be #RRGGBB or a CSS color name" }
        }
        if let problem = Self.problem(url: url) { return problem }
        // Read as the Mac's zone here and refused or read otherwise there, it would give wrong times.
        if let v = timeZone, !v.isEmpty, TimeZone(identifier: v) == nil { return "unknown time zone \(v); use a name such as Europe/Berlin or UTC" }
        if let problem = Recurrence.problem(recurrence) ?? Alarm.problem(alarms) { return problem }
        if let tags {
            for tag in tags where tag.trimmingCharacters(in: .whitespaces).isEmpty || tag.count > 100
                || tag.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
                return "tags must be non-empty text of at most 100 characters without control characters"
            }
        }
        return nil
    }

    /// A text macOS cannot read as a URL would clear the field instead of setting it.
    static func problem(url: String?) -> String? {
        guard let url, !url.isEmpty, URL(string: url) == nil else { return nil }
        return "url is not a valid URL"
    }

    public init(
        calendarId: String? = nil,
        title: String? = nil,
        start: Date? = nil,
        end: Date? = nil,
        allDay: Bool? = nil,
        timeZone: String? = nil,
        location: String? = nil,
        notes: String? = nil,
        url: String? = nil,
        alarms: [Alarm]? = nil,
        availability: String? = nil,
        recurrence: Recurrence? = nil,
        clearRecurrence: Bool? = nil,
        tags: [String]? = nil,
        status: String? = nil,
        privacy: String? = nil,
        priority: Int? = nil,
        color: String? = nil
    ) {
        self.tags = tags
        self.status = status
        self.privacy = privacy
        self.priority = priority
        self.color = color
        self.calendarId = calendarId
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
        self.location = location
        self.notes = notes
        self.url = url
        self.alarms = alarms
        self.availability = availability
        self.recurrence = recurrence
        self.clearRecurrence = clearRecurrence
    }
}

extension Recurrence {
    /// Out-of-range repeat values would overflow date arithmetic or index out of range downstream.
    public static func problem(_ r: Recurrence?) -> String? {
        guard let r else { return nil }
        // Any other field would be shown to the user although it does nothing, and the pattern is free text.
        if r.frequency == "none" { return r == Recurrence(frequency: "none") ? nil : "repeat none takes no other repeat fields" }
        if !["daily", "weekly", "monthly", "yearly"].contains(r.frequency) { return "repeat must be daily, weekly, monthly or yearly" }
        if !(1...1000).contains(r.interval) { return "repeat interval must be 1-1000" }
        if let c = r.count, !(1...10_000).contains(c) { return "repeat count must be 1-10000" }
        if r.count != nil, r.end != nil { return "repeat takes an end date or a count, not both" }
        if let days = r.daysOfWeek, !days.allSatisfy({ (1...7).contains($0) }) { return "repeat days must be 1 (Sunday) to 7 (Saturday)" }
        // A monthly rule with weekdays means every such weekday of the month, which nobody expects.
        if r.daysOfWeek != nil, r.frequency != "weekly" { return "repeat days need a weekly repeat" }
        if r.pattern != nil { return "the repeat pattern cannot be written; use the other repeat fields" }
        return nil
    }
}

extension Alarm {
    public static func problem(_ alarms: [Alarm]?) -> String? {
        guard let alarms else { return nil }
        if alarms.contains(where: { $0.place != nil }) { return "alerts for a place cannot be set" }
        if alarms.contains(where: { $0.fromEnd != nil }) { return "alerts that count from the end cannot be set" }
        let bad = alarms.contains { a in a.relativeSeconds.map { !$0.isFinite || abs($0) > 366 * 86_400 } ?? false }
        return bad ? "alarms must be within a year of the event" : nil
    }
}

/// Writable reminder fields. `nil` means unchanged.
/// `completed` is how completion is written (EventKit sets the completion date from it).
public struct ReminderFields: Codable, Equatable {
    public var calendarId: String?
    public var title: String?
    public var notes: String?
    public var url: String?
    public var start: DateComponentsValue?
    public var due: DateComponentsValue?
    public var priority: Int?
    public var completed: Bool?
    public var alarms: [Alarm]?
    public var recurrence: Recurrence?
    public var clearRecurrence: Bool?

    /// What is wrong with the values, or nil. Reminders would save another priority than the one the user saw.
    var valueProblem: String? {
        if let v = priority, !(0...9).contains(v) { return "priority must be 0-9" }
        return Recurrence.problem(recurrence) ?? Alarm.problem(alarms) ?? EventFields.problem(url: url)
    }

    public init(
        calendarId: String? = nil,
        title: String? = nil,
        notes: String? = nil,
        url: String? = nil,
        start: DateComponentsValue? = nil,
        due: DateComponentsValue? = nil,
        priority: Int? = nil,
        completed: Bool? = nil,
        alarms: [Alarm]? = nil,
        recurrence: Recurrence? = nil,
        clearRecurrence: Bool? = nil
    ) {
        self.calendarId = calendarId
        self.title = title
        self.notes = notes
        self.url = url
        self.start = start
        self.due = due
        self.priority = priority
        self.completed = completed
        self.alarms = alarms
        self.recurrence = recurrence
        self.clearRecurrence = clearRecurrence
    }
}

/// One change an agent asks for. Moves are expressed as an event operation.
public enum Operation: Equatable {
    case createEvent(EventFields)
    case editEvent(id: String, EventFields, span: Span)
    case deleteEvent(id: String, span: Span)
    case moveEvent(id: String, toCalendar: String, span: Span)
    case createReminder(ReminderFields)
    case editReminder(id: String, ReminderFields)
    case setReminderCompleted(id: String, Bool)
    case deleteReminder(id: String)

    /// The event or reminder it changes; nil when it creates one.
    var itemId: String? {
        switch self {
        case .createEvent, .createReminder: return nil
        case let .editEvent(id, _, _), let .deleteEvent(id, _), let .moveEvent(id, _, _): return id
        case let .editReminder(id, _), let .setReminderCompleted(id, _), let .deleteReminder(id): return id
        }
    }

    /// True for a change to an event that exists.
    var isEventChange: Bool {
        switch self {
        case .editEvent, .deleteEvent, .moveEvent: return true
        default: return false
        }
    }

    /// The calendar or list it creates in or moves to.
    var targetCalendarId: String? {
        switch self {
        case let .createEvent(fields), let .editEvent(_, fields, _): return fields.calendarId
        case let .createReminder(fields), let .editReminder(_, fields): return fields.calendarId
        case let .moveEvent(_, to, _): return to
        case .deleteEvent, .setReminderCompleted, .deleteReminder: return nil
        }
    }
}

/// Per-item outcome of a request. Each item succeeds or fails on its own.
public struct OperationResult: Codable, Equatable {
    /// The app ended during this change, so nobody knows whether it was made.
    public static let interrupted = "interrupted: check the item"

    public var index: Int
    public var ok: Bool
    public var error: String?
    public var itemId: String?
    public var logEntryId: String?
    /// True when the user changed this item before approving; the agent's original is in the request.
    public var edited: Bool

    public init(index: Int, ok: Bool, error: String? = nil, itemId: String? = nil, logEntryId: String? = nil, edited: Bool = false) {
        self.index = index
        self.ok = ok
        self.error = error
        self.itemId = itemId
        self.logEntryId = logEntryId
        self.edited = edited
    }
}

/// Agent-friendly JSON: `{"op":"createEvent","fields":{...}}`, `{"op":"editEvent","id":"...","fields":{...},"span":"this"}`,
/// `{"op":"deleteEvent","id":"..."}`, `{"op":"moveEvent","id":"...","to":"CAL","span":"future"}`,
/// `{"op":"createReminder","fields":{...}}`, `{"op":"editReminder","id":"...","fields":{...}}`,
/// `{"op":"completeReminder","id":"..."}`, `{"op":"uncompleteReminder","id":"..."}`, `{"op":"deleteReminder","id":"..."}`.
/// `span` defaults to `this`.
extension Operation: Codable {
    private enum Key: String, CodingKey { case op, id, fields, span, to }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let op = try c.decode(String.self, forKey: .op)
        func id() throws -> String { try c.decode(String.self, forKey: .id) }
        let span = try c.decodeIfPresent(Span.self, forKey: .span) ?? .this
        switch op {
        case "createEvent": self = .createEvent(try c.decode(EventFields.self, forKey: .fields))
        case "editEvent": self = .editEvent(id: try id(), try c.decode(EventFields.self, forKey: .fields), span: span)
        case "deleteEvent": self = .deleteEvent(id: try id(), span: span)
        case "moveEvent": self = .moveEvent(id: try id(), toCalendar: try c.decode(String.self, forKey: .to), span: span)
        case "createReminder": self = .createReminder(try c.decode(ReminderFields.self, forKey: .fields))
        case "editReminder": self = .editReminder(id: try id(), try c.decode(ReminderFields.self, forKey: .fields))
        case "completeReminder": self = .setReminderCompleted(id: try id(), true)
        case "uncompleteReminder": self = .setReminderCompleted(id: try id(), false)
        case "deleteReminder": self = .deleteReminder(id: try id())
        default:
            throw DecodingError.dataCorruptedError(forKey: .op, in: c, debugDescription: "unknown op \(op)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .createEvent(let f): try c.encode("createEvent", forKey: .op); try c.encode(f, forKey: .fields)
        case .editEvent(let id, let f, let span):
            try c.encode("editEvent", forKey: .op); try c.encode(id, forKey: .id); try c.encode(f, forKey: .fields); try c.encode(span, forKey: .span)
        case .deleteEvent(let id, let span): try c.encode("deleteEvent", forKey: .op); try c.encode(id, forKey: .id); try c.encode(span, forKey: .span)
        case .moveEvent(let id, let to, let span):
            try c.encode("moveEvent", forKey: .op); try c.encode(id, forKey: .id); try c.encode(to, forKey: .to); try c.encode(span, forKey: .span)
        case .createReminder(let f): try c.encode("createReminder", forKey: .op); try c.encode(f, forKey: .fields)
        case .editReminder(let id, let f): try c.encode("editReminder", forKey: .op); try c.encode(id, forKey: .id); try c.encode(f, forKey: .fields)
        case .setReminderCompleted(let id, let done): try c.encode(done ? "completeReminder" : "uncompleteReminder", forKey: .op); try c.encode(id, forKey: .id)
        case .deleteReminder(let id): try c.encode("deleteReminder", forKey: .op); try c.encode(id, forKey: .id)
        }
    }
}
