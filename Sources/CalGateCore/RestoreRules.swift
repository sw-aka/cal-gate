import Foundation

/// Decisions of the EventKit store, kept here so that they can be tested without EventKit.
public enum OccurrenceSearch {
    /// The original date in "<series>/RID=<seconds since 2001>", which macOS names an occurrence that was changed on its own.
    /// For an event without a time zone it is the time on the clock, written as if in GMT; so it is for a whole day, unless
    /// it is midnight here already.
    public static func original(identifier: String?, allDay: Bool, floating: Bool, zone: TimeZone = .current) -> Date? {
        guard let parts = identifier?.components(separatedBy: "/RID="), parts.count == 2, let seconds = Int64(parts[1]),
              (-99_999_999_999...99_999_999_999).contains(seconds) else { return nil }
        let date = Date(timeIntervalSinceReferenceDate: Double(seconds))
        guard allDay ? seconds % 86_400 == 0 : floating else { return date }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let clock = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        calendar.timeZone = zone
        return calendar.date(from: clock)
    }

    /// Where to look for an occurrence with this original date: near it first, then outward, since it may have been moved
    /// far away. EventKit answers for at most four years at a time. Covers what `changedOccurrences` covers.
    public static func windows(around date: Date) -> [DateInterval] {
        let near = 40 * 86_400.0, step = 4 * 365 * 86_400.0
        let far = ([0, -1, 1, -2, 2, -3] + Array(3..<25)).map { DateInterval(start: date.addingTimeInterval(Double($0) * step), duration: step) }
        return [DateInterval(start: date.addingTimeInterval(-near), duration: 2 * near)] + far
    }
}

/// Where the occurrences of a series are that were moved away from their date. Only a look through all years tells, so one look
/// finds all of a series and is remembered for a minute, or until the calendar changes: a request can name many dates
/// that do not exist.
public final class MovedOccurrences {
    private let lock = NSLock()
    private let clock: () -> Date
    private var known: [String: (read: Date, places: [Int64: Date])] = [:]
    private var changes = 0

    public init(clock: @escaping () -> Date = { Date() }) { self.clock = clock }

    /// Where the occurrence with this original date is now, nil when it was not moved or there is none. `search` gives the
    /// original date and the present start of every occurrence of `series` that is in the window now; `first` is its start.
    public func place(of original: Date, in series: String, first: Date, search: (DateInterval) -> [(original: Date, start: Date)]) -> Date? {
        func key(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded()) }
        let now = clock()
        let (found, before) = lock.withLock { (known[series], changes) }
        if let found, abs(now.timeIntervalSince(found.read)) < 60 { return found.places[key(original)] }
        var places: [Int64: Date] = [:]
        for window in OccurrenceSearch.windows(around: first).dropFirst() {
            for occurrence in search(window) where key(occurrence.original) != key(occurrence.start) {
                places[key(occurrence.original)] = occurrence.start
            }
        }
        lock.withLock { if changes == before { known[series] = (now, places) } }
        return places[key(original)]
    }

    public func forget() {
        lock.withLock {
            changes += 1
            known = [:]
        }
    }
}

/// What undo has to write of a reminder's dates and completion. The rest is left alone: a date in EventKit has a time
/// zone of its own, or none, which a snapshot does not hold.
public struct ReminderRestore: Equatable {
    public var start: Bool
    public var due: Bool
    public var completed: Bool
    /// Nil when there is nothing to write. Writing nil would mark the reminder open, and one completed in another app can
    /// have no date.
    public var completionDate: Date?

    public init(_ s: ReminderSnapshot, start: DateComponentsValue?, due: DateComponentsValue?, completed: Bool, completionDate: Date?) {
        self.start = start != s.start
        self.due = due != s.due
        self.completed = completed != s.completed
        self.completionDate = s.completed && completionDate != s.completionDate ? s.completionDate : nil
    }
}
