import Foundation

/// Whole-day dates are kept as midnights. When the Mac moves to another time zone, a stored midnight is no longer one,
/// so whole days are converted when a request or log entry is read, and so are times without a zone, which mean the same
/// hour everywhere. Other times are moments and stay as they are.
struct ZoneChange {
    private let from: Calendar
    private let to: Calendar

    /// Nil when there is nothing to convert.
    init?(from old: String?, to new: TimeZone) {
        guard let old, old != new.identifier, let zone = TimeZone(identifier: old) else { return nil }
        var from = Calendar(identifier: .gregorian), to = from
        from.timeZone = zone
        to.timeZone = new
        self.from = from
        self.to = to
    }

    /// The same day in the new zone: its start, its last second, or the same time of day.
    func day(_ date: Date) -> Date {
        var parts = from.dateComponents([.year, .month, .day], from: date)
        parts.hour = 12
        guard let noon = to.date(from: parts) else { return date }
        if date == from.startOfDay(for: date) { return to.startOfDay(for: noon) }
        if abs(date.timeIntervalSince(from.endOfDay(date))) < 1 { return to.endOfDay(noon) }
        let time = from.dateComponents([.hour, .minute, .second], from: date)
        return to.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: time.second ?? 0, of: noon) ?? date
    }

    func days(_ recurrence: Recurrence?) -> Recurrence? {
        var out = recurrence
        out?.end = recurrence?.end.map(day)
        return out
    }

    private func day(_ value: DateComponentsValue?) -> DateComponentsValue? {
        value.map { $0.allDay ? DateComponentsValue(date: day($0.date), allDay: true) : $0 }
    }

    /// An occurrence ID ends in the moment the occurrence starts.
    private func occurrence(_ id: String) -> String {
        guard let at = id.lastIndex(of: "@"), let epoch = Double(id[id.index(after: at)...]), epoch.magnitude < 1e11 else { return id }
        return id[...at] + String(Int(day(Date(timeIntervalSince1970: epoch)).timeIntervalSince1970))
    }

    static func isLocal(_ item: ItemSnapshot) -> Bool {
        switch item {
        case let .event(event): return isLocal(event)
        case let .reminder(reminder): return (reminder.due ?? reminder.start)?.allDay == true
        }
    }

    /// Times in a zone nobody knows are read in the Mac's zone too.
    static func isLocal(_ event: EventSnapshot) -> Bool {
        event.allDay || event.timeZone.flatMap(TimeZone.init(identifier:)) == nil
    }

    func apply(_ item: ItemSnapshot) -> ItemSnapshot {
        switch item {
        case .event(var e):
            guard Self.isLocal(e) else { return item }
            e.id = occurrence(e.id)
            e.start = day(e.start)
            e.end = day(e.end)
            e.recurrence = days(e.recurrence)
            return .event(e)
        case .reminder(var r):
            let wholeDay = (r.due ?? r.start)?.allDay == true
            r.start = day(r.start)
            r.due = day(r.due)
            if wholeDay { r.recurrence = days(r.recurrence) }
            return .reminder(r)
        }
    }

    /// `local`: the item it changes counts in days or in local time.
    func apply(_ operation: Operation, local: Bool) -> Operation {
        func event(_ fields: EventFields, local: Bool = false) -> EventFields {
            let counts = local && fields.timeZone == nil && fields.allDay != false
            guard fields.allDay == true || fields.timeZone == "" || counts else { return fields }
            var f = fields
            f.start = f.start.map(day)
            f.end = f.end.map(day)
            f.recurrence = days(f.recurrence)
            return f
        }
        func reminder(_ fields: ReminderFields) -> ReminderFields {
            var f = fields
            let wholeDay = (f.due ?? f.start)?.allDay ?? local
            f.start = day(f.start)
            f.due = day(f.due)
            if wholeDay { f.recurrence = days(f.recurrence) }
            return f
        }
        switch operation {
        case let .createEvent(fields): return .createEvent(event(fields))
        case let .editEvent(id, fields, span): return .editEvent(id: local ? occurrence(id) : id, event(fields, local: local), span: span)
        case let .deleteEvent(id, span): return .deleteEvent(id: local ? occurrence(id) : id, span: span)
        case let .moveEvent(id, to, span): return .moveEvent(id: local ? occurrence(id) : id, toCalendar: to, span: span)
        case let .createReminder(fields): return .createReminder(reminder(fields))
        case let .editReminder(id, fields): return .editReminder(id: id, reminder(fields))
        default: return operation
        }
    }
}

extension RequestRecord {
    func inZone(_ zone: TimeZone) -> RequestRecord {
        var out = self
        if let change = ZoneChange(from: timeZone, to: zone) {
            func converted(_ operations: [Operation]) -> [Operation] {
                operations.enumerated().map { change.apply($1, local: localItems?.contains($0) == true) }
            }
            out.operations = converted(operations)
            out.finalOperations = finalOperations.map(converted)
        }
        out.timeZone = zone.identifier
        return out
    }
}

extension LogEntry {
    func inZone(_ zone: TimeZone) -> LogEntry {
        var out = self
        if let change = ZoneChange(from: timeZone, to: zone) {
            out.before = before.map(change.apply)
            out.after = after.map(change.apply)
            out.proposed = proposed.map { change.apply($0, local: before.map(ZoneChange.isLocal) ?? false) }
        }
        out.timeZone = zone.identifier
        return out
    }
}
