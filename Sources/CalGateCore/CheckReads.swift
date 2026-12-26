import Foundation

/// What a check needs to know about items. It cannot change any.
public protocol ItemReader: AnyObject {
    func calendars() -> [CalendarInfo]
    func event(id: String) throws -> EventSnapshot
    /// The occurrences of this event's series, itself included, that were changed on their own, so they do not follow
    /// the series. Throws rather than leaving any out.
    func changedOccurrences(id: String) throws -> [EventSnapshot]
    func reminder(id: String) throws -> ReminderSnapshot
}

/// Reads each item once for one check, and starts no read when the time is over: the engine does one thing after another,
/// so a request with many items on a slow server would hold up the user too.
///
/// Only for the check. What a change is based on is always read anew, or a guest invited in between would be missed.
final class CheckReads: ItemReader {
    struct OutOfTime: Error {}

    private let source: ItemReader
    private let end: ContinuousClock.Instant?
    private var events: [String: Result<EventSnapshot, Error>] = [:]
    private var reminders: [String: Result<ReminderSnapshot, Error>] = [:]
    /// Only the last one: a series can have thousands.
    private var changed: (id: String, result: Result<[EventSnapshot], Error>)?
    /// `EventSnapshot.datesKey` of all others, by event ID. None for a series without any.
    private(set) var changedKeys: [String: String] = [:]
    /// A read was left out, so what the check found out does not count.
    private(set) var isOutOfTime = false

    /// No limit for a check that the user started.
    init(_ source: ItemReader, limit: Duration?) {
        self.source = source
        end = limit.map { .now + $0 }
    }

    func calendars() -> [CalendarInfo] { source.calendars() }

    func event(id: String) throws -> EventSnapshot {
        if let known = events[id] { return try known.get() }
        try checkTime()
        let result = Result { try source.event(id: id) }
        events[id] = result
        return try result.get()
    }

    func reminder(id: String) throws -> ReminderSnapshot {
        if let known = reminders[id] { return try known.get() }
        try checkTime()
        let result = Result { try source.reminder(id: id) }
        reminders[id] = result
        return try result.get()
    }

    func changedOccurrences(id: String) throws -> [EventSnapshot] {
        if let changed, changed.id == id { return try changed.result.get() }
        try checkTime()
        let result = Result { try source.changedOccurrences(id: id) }
        changed = (id, result)
        // Not the date that was asked for: the window shows that one.
        if case let dates = ((try? result.get()) ?? []).filter({ $0.id != id }), !dates.isEmpty { changedKeys[id] = EventSnapshot.datesKey(dates) }
        return try result.get()
    }

    private func checkTime() throws {
        guard let end, .now >= end else { return }
        isOutOfTime = true
        throw OutOfTime()
    }
}
