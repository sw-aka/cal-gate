import Foundation

/// When a series starts at another time, its weekdays and its end have to move with it. Calendars do not do that, and the
/// window shows only what a request says, so the moved repeat becomes part of the request.
enum RepeatShift: Equatable {
    case unchanged
    case moved(Recurrence)
    /// The rule says more than cal-gate can write, such as the second Tuesday.
    case impossible

    static let problem = "this changes the days or the end of a repeat cal-gate cannot rewrite; say how the event repeats too"

    /// `fields` are complete: a start that changes, whole days as midnights.
    /// `local` is the zone of the Mac that has the calendars.
    init(_ item: EventSnapshot, _ fields: EventFields, local: TimeZone = .current) {
        self = .unchanged
        guard var repeats = item.recurrence, fields.recurrence == nil, fields.clearRecurrence != true else { return }
        let allDay = fields.allDay ?? item.allDay
        let oldZone = item.allDay ? local : item.timeZone.flatMap(TimeZone.init(identifier:)) ?? local
        let newZone = allDay ? local : fields.timeZone.map { TimeZone(identifier: $0) ?? local } ?? oldZone
        var old = Calendar(identifier: .gregorian), new = old, wall = old
        old.timeZone = oldZone
        new.timeZone = newZone
        wall.timeZone = TimeZone(secondsFromGMT: 0)!
        /// What a clock in one zone shows, as a date that can be compared and moved.
        func clock(_ date: Date, _ calendar: Calendar) -> Date {
            wall.date(from: calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)) ?? date
        }
        func moment(_ clock: Date) -> Date {
            new.date(from: wall.dateComponents([.year, .month, .day, .hour, .minute, .second], from: clock)) ?? clock
        }
        let from = clock(item.start, old), to = clock(fields.start ?? item.start, new)
        let days = wall.days(from: from, to: to)
        guard from != to || allDay != item.allDay || oldZone.identifier != newZone.identifier else { return }

        if let end = repeats.end {
            if item.allDay || abs(end.timeIntervalSince(old.endOfDay(end))) < 1 {
                // The end is a day.
                let day = wall.date(byAdding: .day, value: days, to: wall.startOfDay(for: clock(end, old))) ?? end
                repeats.end = new.endOfDay(moment(day + 43_200))
            } else {
                // The end is a moment, often the last start or just before the first one that is left out.
                let shown = clock(end, old) + to.timeIntervalSince(from)
                // Where the clock skips an hour, an end just before an occurrence must not move past it.
                let next = wall.startOfDay(for: shown) + to.timeIntervalSince(wall.startOfDay(for: to))
                repeats.end = shown < next ? min(moment(shown), moment(next) - 1) : moment(shown)
                if allDay { repeats.end = repeats.end.map(new.endOfDay) }
            }
            if let moved = repeats.end, abs(moved.timeIntervalSince(end)) < 1 { repeats.end = end }
        }
        // In a repeat that skips weeks, weekdays that end up in different weeks would come loose from each other.
        let torn = repeats.comesApart(first: wall.component(.weekday, from: from), movedBy: days)
        if let weekdays = repeats.daysOfWeek, days % 7 != 0 {
            repeats.daysOfWeek = weekdays.map { ((($0 - 1 + days) % 7) + 7) % 7 + 1 }.sorted()
        }
        // The new rule has weeks that start on Monday. When that would change its days, they are torn.
        let pattern = (repeats.pattern ?? "").split(separator: ";").filter { !$0.hasPrefix("WKST=") }
        let writable = !torn && pattern.isEmpty && (repeats.daysOfWeek == nil || repeats.frequency == "weekly")
        guard repeats != item.recurrence || (allDay != item.allDay && repeats.end != nil) || (days != 0 && !writable) else { return }
        repeats.pattern = nil
        self = writable ? .moved(repeats) : .impossible
    }
}

extension EventFields {
    /// Lets the repeat of a series follow times that were edited after `old`, unless the request says itself how the
    /// event repeats: `moved` when cal-gate wrote the repeat. What cannot be rewritten is left out, and approving it is refused.
    public mutating func moveRepeat(of item: EventSnapshot, after old: EventFields, moved: Bool = false, local: TimeZone = .current) {
        guard clearRecurrence != true, moved || old.recurrence == Self.movedRepeat(of: item, old, local) else { return }
        recurrence = Self.movedRepeat(of: item, self, local)
    }

    /// Whether the repeat in these fields is the one that belonged to the times in `old`, and no longer fits.
    func keepsRepeat(of item: EventSnapshot, after old: EventFields, moved: Bool) -> Bool {
        var new = self
        new.moveRepeat(of: item, after: old, moved: moved)
        return new.recurrence != recurrence
    }

    private static func movedRepeat(of item: EventSnapshot, _ fields: EventFields, _ local: TimeZone) -> Recurrence? {
        var fields = fields
        fields.recurrence = nil
        guard case let .moved(repeats) = RepeatShift(item, fields, local: local) else { return nil }
        return repeats
    }
}
