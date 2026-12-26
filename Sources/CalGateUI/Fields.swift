import CalGateCore
import Foundation

/// What an edit of an event can change, in the order it is shown.
enum EventField: String, CaseIterable {
    case title = "Title", start = "Start", end = "End", allDay = "All day", timeZone = "Time zone", location = "Location", notes = "Notes"
    case url = "URL", alarms = "Alerts", availability = "Availability", recurrence = "Repeat", tags = "Tags", status = "Status"
    case privacy = "Privacy", priority = "Priority", color = "Color"

    /// The fields the user can change without the agent having proposed them.
    static let editable: [EventField] = [.title, .start, .end, .location, .notes, .url]
}

/// What an edit of a reminder can change, in the order it is shown.
enum ReminderField: String, CaseIterable {
    case title = "Title", start = "Start", due = "Due", notes = "Notes", url = "URL", alarms = "Alerts", priority = "Priority"
    case completed = "Completed", recurrence = "Repeat"

    static let editable: [ReminderField] = [.title, .due, .notes, .url, .priority]
}

/// Changing, adding and taking back single fields in the approval window. `base` is the item as it is now, nil for a new one.
@MainActor
extension EventFields {
    func sets(_ field: EventField) -> Bool { Describe.value(field, self, allDay: false) != nil }

    /// Starts an edit of a field from its present value, so that this alone changes nothing.
    mutating func propose(_ field: EventField, base: EventSnapshot?) {
        switch field {
        case .title: title = base?.title ?? ""
        case .start: setStart(base?.start ?? Date(), base: base)
        case .end: end = base?.end ?? start ?? Date()
        case .location: location = base?.location ?? ""
        case .notes: notes = base?.notes ?? ""
        case .url: url = base?.url ?? ""
        default: break
        }
    }

    /// Moves the end along with the start, like Calendar, so the event keeps its length.
    mutating func setStart(_ new: Date, base: EventSnapshot?) {
        if let old = start ?? base?.start, let end = end ?? base?.end {
            if allDay ?? base?.allDay ?? false {
                self.end = Describe.calendar.date(byAdding: .day, value: Describe.calendar.days(from: old, to: new), to: end)
            } else {
                self.end = end.addingTimeInterval(new.timeIntervalSince(old))
            }
        }
        start = new
    }

    /// Whether leaving a field out really leaves it as it is. cal-gate completes the times of an edit again when it is
    /// approved, so a field it would fill in cannot be taken back on its own.
    func canTakeBack(_ field: EventField, base: EventSnapshot?, span: Span) -> Bool {
        guard let base else { return ![.title, .start, .end, .allDay, .timeZone].contains(field) }
        let switchesAllDay = allDay != nil && allDay != base.allDay
        switch field {
        case .start, .timeZone: return !switchesAllDay
        case .end: return !switchesAllDay && start == nil
        case .recurrence: return span == .this || (start == nil && allDay == nil && timeZone == nil)
        default: return true
        }
    }

    mutating func takeBack(_ field: EventField, base: EventSnapshot?) {
        switch field {
        case .title: title = nil
        case .start:
            // An end that only followed the start goes back with it.
            if let base, let start, let end, keepsLength(of: base, start, end) { self.end = nil }
            start = nil
        case .end: end = nil
        case .allDay:
            // The times were written for the other kind of event.
            if let base, allDay != base.allDay { start = nil; end = nil; timeZone = nil }
            allDay = nil
        case .timeZone: timeZone = nil
        case .location: location = nil
        case .notes: notes = nil
        case .url: url = nil
        case .alarms: alarms = nil
        case .availability: availability = nil
        case .recurrence: recurrence = nil; clearRecurrence = nil
        case .tags: tags = nil
        case .status: status = nil
        case .privacy: privacy = nil
        case .priority: priority = nil
        case .color: color = nil
        }
    }

    private func keepsLength(of base: EventSnapshot, _ start: Date, _ end: Date) -> Bool {
        guard base.allDay else { return abs(end.timeIntervalSince(start) - base.end.timeIntervalSince(base.start)) < 1 }
        func days(_ start: Date, _ end: Date) -> Int { Describe.calendar.days(from: start, to: Describe.lastDay(start, end)) }
        return days(start, end) == days(base.start, base.end)
    }
}

@MainActor
extension ReminderFields {
    func sets(_ field: ReminderField) -> Bool { Describe.value(field, self) != nil }

    /// Starts an edit of a field from its present value, so that this alone changes nothing.
    mutating func propose(_ field: ReminderField, base: ReminderSnapshot?) {
        switch field {
        case .title: title = base?.title ?? ""
        case .due: due = base?.due ?? DateComponentsValue(date: Describe.calendar.startOfDay(for: Date()), allDay: true)
        case .notes: notes = base?.notes ?? ""
        case .url: url = base?.url ?? ""
        case .priority: priority = base?.priority ?? 0
        default: break
        }
    }

    mutating func takeBack(_ field: ReminderField) {
        switch field {
        case .title: title = nil
        case .start: start = nil
        case .due: due = nil
        case .notes: notes = nil
        case .url: url = nil
        case .alarms: alarms = nil
        case .priority: priority = nil
        case .completed: completed = nil
        case .recurrence: recurrence = nil; clearRecurrence = nil
        }
    }
}

extension Operation {
    /// An edit whose every field was taken back.
    var changesNothing: Bool {
        switch self {
        case .editEvent(_, let fields, _): return fields == EventFields()
        case .editReminder(_, let fields): return fields == ReminderFields()
        default: return false
        }
    }
}
