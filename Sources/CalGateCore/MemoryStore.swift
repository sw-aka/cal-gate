import Foundation

/// In-memory `CalendarStore` for the practice calendar and for tests.
///
/// Recurrence supports daily, weekly, monthly and yearly rules without `daysOfWeek`.
/// Occurrence IDs are `<seriesId>@<original start epoch>`, and span behaviour follows
/// EventKit: `.this` changes one occurrence, `.future` splits the series.
/// `restoreEvent` supports `.future` for undoing a split made by an earlier future-span edit: it
/// removes the split-off series and puts the parent's earlier state back, so undo is exact. When one of the two
/// was changed since, only the fields come back and the series stays split, as on other calendars.
public final class MemoryStore: CalendarStore {
    public static let seedCalendars: [CalendarInfo] = [
        CalendarInfo(id: "cal-work", title: "Work", account: "iCloud", colorHex: "#1E90FF", kind: .event, modifiable: true),
        CalendarInfo(id: "cal-personal", title: "Personal", account: "iCloud", colorHex: "#FF8C00", kind: .event, modifiable: true),
        CalendarInfo(id: "cal-holidays", title: "Holidays", account: "Subscribed", colorHex: "#008000", kind: .event, modifiable: false),
        CalendarInfo(id: "list-shopping", title: "Shopping", account: "iCloud", colorHex: "#800080", kind: .reminder, modifiable: true),
    ]

    private enum Exception: Equatable {
        case deleted
        case replaced(EventSnapshot)
    }

    /// One event series. Exceptions are keyed by the original occurrence start (epoch seconds).
    private final class Series {
        var template: EventSnapshot
        var exceptions: [Int64: Exception] = [:]
        /// Set on a series split off by a future-span edit: the parent's state before the split.
        var splitFrom: Split?

        init(template: EventSnapshot) {
            self.template = template
        }
    }

    private struct Split {
        let parent: Series
        let template: EventSnapshot
        let exceptions: [Int64: Exception]
        /// What the split made of the parent.
        let left: EventSnapshot
        let leftExceptions: [Int64: Exception]
        /// The repeat that the split gave to the new part, nil for none, and what was left of the old one.
        let rule: Recurrence?
        let oldRule: Recurrence
    }

    private var calendarList: [CalendarInfo]
    private var seriesList: [Series] = []
    private var reminderList: [ReminderSnapshot] = []
    private var counter = 0
    private let clock: () -> Date
    /// Put before every new item ID; a second backend in a `CompositeStore` test uses `caldav:`.
    private let idPrefix: String

    public var onChange: (() -> Void)?
    /// Called at the start of every write, before anything changes. Tests use it to inspect state mid-change.
    public var beforeWrite: (() -> Void)?
    /// For tests: Apple does not promise that an event gets another identifier in another calendar.
    var keepsIdentifiers = false

    public init(calendars: [CalendarInfo] = MemoryStore.seedCalendars, idPrefix: String = "", clock: @escaping () -> Date = { Date() }) {
        self.calendarList = calendars
        self.idPrefix = idPrefix
        self.clock = clock
    }

    /// Adds an existing event as is. Used by tests, for example for events with attendees.
    public func insertEvent(_ event: EventSnapshot) {
        var template = event
        template.id = event.seriesId
        template.isRecurring = event.recurrence != nil
        seriesList.append(Series(template: template))
        onChange?()
    }

    // MARK: Calendars

    public func calendars() -> [CalendarInfo] {
        calendarList
    }

    /// Replaces the calendars and forgets every item.
    public func reset(calendars: [CalendarInfo]) {
        calendarList = calendars
        seriesList = []
        reminderList = []
        onChange?()
    }

    // MARK: Events

    public func events(from: Date, to: Date, calendarIds: [String]?) throws -> [EventSnapshot] {
        try requireCalendars(calendarIds, kind: .event)
        return seriesList
            .flatMap { occurrences(of: $0, from: from, before: to) }
            .filter { $0.end > from && $0.start < to }
            .filter { calendarIds?.contains($0.calendarId) ?? true }
            .sorted { $0.start < $1.start }
    }

    /// In steps, so that a series that ends in thousands of years does not take long. It says when it stops.
    public func read(from: Date, to: Date, calendarIds: [String], into reading: inout EventReading) throws {
        try reading.inSteps(from: from, to: to, calendarIds: calendarIds) { from, to, belongs, reading in
            let found = try events(from: from, to: to, calendarIds: calendarIds)
            reading.startWork()
            for event in found where !reading.isFull && belongs(event) && reading.admits(event) { reading.add([event]) }
            reading.pauseWork()
        }
    }

    public func event(id: String) throws -> EventSnapshot {
        let (series, epoch) = try locate(id)
        return try materialize(series, epoch: epoch)
    }

    public func createEvent(_ fields: EventFields) throws -> EventSnapshot {
        beforeWrite?()
        guard let calendarId = fields.calendarId else {
            throw StoreError.invalid("calendarId is required")
        }
        try requireWritable(calendarId, kind: .event)
        guard let title = fields.title, let start = fields.start, let end = fields.end else {
            throw StoreError.invalid("title, start and end are required")
        }
        let seriesId = nextIdentifier("ev")
        let base = EventSnapshot(
            id: seriesId, seriesId: seriesId, calendarId: calendarId,
            title: title, start: start, end: end)
        let template = try merged(base, fields)
        let series = Series(template: template)
        seriesList.append(series)
        onChange?()
        return try materialize(series, epoch: template.recurrence == nil ? nil : epochOf(template.start))
    }

    public func updateEvent(id: String, _ fields: EventFields, span: Span) throws -> EventSnapshot {
        beforeWrite?()
        let (series, epoch) = try locate(id)
        let current = try materialize(series, epoch: epoch)
        try requireWritable(current.calendarId, kind: .event)
        if let target = fields.calendarId {
            try requireWritable(target, kind: .event)
        }
        let updated = try merged(current, fields)

        guard let epoch, series.template.recurrence != nil else {
            var result = updated
            if updated.calendarId != current.calendarId, !keepsIdentifiers {
                // Like EventKit, an event that changes calendar gets a new identifier.
                let newId = nextIdentifier("ev")
                result.id = newId
                result.seriesId = newId
            }
            series.template = result
            onChange?()
            // A series that now recurs is identified by occurrence, so the snapshot must carry that ID.
            return result.recurrence == nil ? result : try materialize(series, epoch: epochOf(series.template.start))
        }

        switch span {
        case .this:
            series.exceptions[epoch] = .replaced(updated)
            onChange?()
            return updated
        case .future where epoch == firstEpoch(series) && fields == EventFields(calendarId: fields.calendarId):
            // Like CalDAV: from the first date that is left, all of the series moves.
            series.template = try merged(series.template, fields)
            series.exceptions = series.exceptions.mapValues { exception in
                guard case var .replaced(event) = exception else { return exception }
                event.calendarId = series.template.calendarId
                return .replaced(event)
            }
            onChange?()
            return try materialize(series, epoch: epoch)
        case .future where epoch == epochOf(series.template.start):
            let old = series.template
            series.template = try merged(old, fields)
            if series.template.recurrence == nil { series.exceptions = [:] } else { moveExceptions(of: series, from: old) }
            onChange?()
            return try materialize(series, epoch: epochOf(series.template.start))
        case .future:
            guard let oldRule = series.template.recurrence else {
                throw StoreError.invalid("event does not recur")
            }
            let (template, exceptions) = (series.template, series.exceptions)
            truncate(series, at: current.start)
            var rest = oldRule
            rest.count = oldRule.count.map { $0 - starts(template).prefix { $0 < current.start }.count }
            let newRule = fields.recurrence != nil || fields.clearRecurrence == true ? updated.recurrence : rest
            let saved = Split(parent: series, template: template, exceptions: exceptions, left: series.template, leftExceptions: series.exceptions,
                              rule: newRule, oldRule: rest)

            let newSeriesId = nextIdentifier("ev")
            var newTemplate = updated
            newTemplate.id = newSeriesId
            newTemplate.seriesId = newSeriesId
            newTemplate.recurrence = newRule
            newTemplate.isRecurring = newRule != nil
            let newSeries = Series(template: newTemplate)
            newSeries.splitFrom = saved
            seriesList.append(newSeries)
            onChange?()
            return newRule == nil ? newTemplate : try materialize(newSeries, epoch: epochOf(newTemplate.start))
        }
    }

    public func deleteEvent(id: String, span: Span) throws {
        beforeWrite?()
        let (series, epoch) = try locate(id)
        let current = try materialize(series, epoch: epoch)
        try requireWritable(current.calendarId, kind: .event)

        // A plain series ID of a repeating event names its first occurrence, as in EventKit.
        guard series.template.recurrence != nil, let epoch = epoch ?? epochOf(series.template.start) as Int64? else {
            seriesList.removeAll { $0 === series }
            onChange?()
            return
        }

        switch span {
        case .this:
            series.exceptions[epoch] = .deleted
        case .future where epoch == firstEpoch(series):
            seriesList.removeAll { $0 === series }
        case .future:
            truncate(series, at: current.start)
        }
        onChange?()
    }

    public func restoreEvent(_ snapshot: EventSnapshot, span: Span) throws -> EventSnapshot {
        let series: Series
        let epoch: Int64?
        var joined: Series?
        if span == .future {
            let named = try? locate(snapshot.id)
            if let named, let split = named.0.splitFrom, split.parent.template.seriesId == snapshot.seriesId, !canJoin(named.0) {
                (series, epoch) = named
            } else {
                // The before snapshot's occurrence may already sit past the split, so find the series by ID.
                series = try seriesNamed(snapshot.seriesId)
                if let named, named.0 === series { epoch = named.1 } else {
                    epoch = snapshot.recurrence == nil && series.template.recurrence == nil ? nil : epochOf(snapshot.start)
                    // Without a named occurrence, the last part that was split off.
                    joined = named?.0 ?? seriesList.last { $0.splitFrom?.parent === series && canJoin($0) }
                }
            }
        } else {
            (series, epoch) = try locate(snapshot.id)
        }
        let current = try materialize(series, epoch: epoch)
        try requireWritable(current.calendarId, kind: .event)
        try requireWritable(snapshot.calendarId, kind: .event)

        var restored = snapshot
        restored.id = current.id
        restored.seriesId = current.seriesId
        restored.attendees = current.attendees
        restored.organizer = current.organizer
        restored.organizerIsCurrentUser = current.organizerIsCurrentUser
        restored.isRecurring = restored.recurrence != nil
        restored.lastModified = clock()

        if span == .future {
            // A part that was split off keeps its own repeat, which has fewer dates than the whole. When it ends earlier since, its end moves along.
            if series.template.seriesId != snapshot.seriesId, let epoch, let split = series.splitFrom {
                let isAsSplit = series.template.recurrence == split.rule
                restored.recurrence = isAsSplit ? split.oldRule : series.template.recurrence
                if !isAsSplit { restored.recurrence?.end? += snapshot.start.timeIntervalSince(Date(timeIntervalSince1970: Double(epoch))) }
                restored.isRecurring = restored.recurrence != nil
            }
            return try restoreFuture(restored, series: series, epoch: epoch, joining: joined)
        }
        // Like the store, a single occurrence cannot change the series' recurrence rule: that is a series-level change.
        if series.template.recurrence != nil {
            restored.recurrence = current.recurrence
            restored.isRecurring = current.isRecurring
        }
        if series.template.recurrence == nil && restored.recurrence == nil {
            series.template = restored
            onChange?()
            return restored
        }
        guard let epoch, series.template.recurrence != nil else {
            throw StoreError.invalid("This calendar cannot change whether an event repeats")
        }
        series.exceptions[epoch] = .replaced(restored)
        onChange?()
        return restored
    }

    /// Undoes a future-span change: a split series is removed and its parent put back as it was.
    private func restoreFuture(_ restored: EventSnapshot, series: Series, epoch: Int64?, joining child: Series?) throws -> EventSnapshot {
        if let child, let split = child.splitFrom, split.parent === series {
            seriesList.removeAll { $0 === child }
            series.template = split.template
            series.exceptions = split.exceptions
        } else {
            guard epoch == nil || epoch == firstEpoch(series) else {
                throw StoreError.invalid("only the whole series can be put back; name its first date that is left")
            }
            var template = restored
            template.id = series.template.id
            template.seriesId = series.template.seriesId
            template.isRecurring = restored.recurrence != nil
            if let epoch, series.template.recurrence != nil {
                series.exceptions[epoch] = nil
                if template.recurrence == nil { series.exceptions = [:] } else {
                    // The series still begins where it did, moved as far as this date moves, and so do its exceptions.
                    let moved = restored.start.timeIntervalSince(Date(timeIntervalSince1970: Double(epoch)))
                    template.start = series.template.start + moved
                    template.end = template.start + restored.end.timeIntervalSince(restored.start)
                }
            }
            let old = series.template
            series.template = template
            if template.recurrence != nil { moveExceptions(of: series, from: old) }
            onChange?()
            return try event(id: template.seriesId)
        }
        onChange?()
        return try materialize(series, epoch: epoch)
    }

    /// When a series starts at another time, its deleted and changed dates stay the same ones of it.
    /// Counted by their place in it: across a clock change not all of them move as far as the first one.
    /// Very late ones do, or a date far away would take long.
    private func moveExceptions(of series: Series, from template: EventSnapshot) {
        guard let last = series.exceptions.keys.max(), series.template.start != template.start else { return }
        var places: [Int64: Int64] = [:]
        if template.recurrence?.frequency == series.template.recurrence?.frequency, template.recurrence?.interval == series.template.recurrence?.interval {
            // Their end does not matter here.
            var (from, to) = (template, series.template)
            from.recurrence?.end = nil
            from.recurrence?.count = nil
            to.recurrence?.end = nil
            to.recurrence?.count = nil
            places = Dictionary(zip(starts(from).prefix(10_000).lazy.map(epochOf).prefix { $0 <= last }, starts(to).lazy.map(epochOf)), uniquingKeysWith: { first, _ in first })
        }
        series.exceptions = Dictionary(series.exceptions.map { old, exception in
            let new = places[old] ?? old + Int64(series.template.start.timeIntervalSince(template.start).rounded()), moved = TimeInterval(new - old)
            guard case var .replaced(event) = exception else { return (new, exception) }
            event.id = "\(event.seriesId)@\(new)"
            // One with a time of its own keeps it.
            if epochOf(event.start) == old { event.start += moved; event.end += moved }
            return (new, .replaced(event))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether a part that was split off can become one with its series again: only while the series is as the split left it and
    /// nothing was split off from the part. Otherwise later changes would be lost, or dates would be there twice.
    private func canJoin(_ part: Series) -> Bool {
        guard let split = part.splitFrom, seriesList.contains(where: { $0 === split.parent }), !seriesList.contains(where: { $0.splitFrom?.parent === part })
        else { return false }
        return EventSnapshot.sameValues(split.parent.template, split.left) && split.parent.exceptions == split.leftExceptions
    }

    private func seriesNamed(_ seriesId: String) throws -> Series {
        guard let series = seriesList.first(where: { $0.template.seriesId == seriesId }) else {
            throw StoreError.notFound(seriesId)
        }
        return series
    }

    public func recreateEvent(_ snapshot: EventSnapshot) throws -> EventSnapshot {
        try requireWritable(snapshot.calendarId, kind: .event)
        let seriesId = nextIdentifier("ev")
        var template = snapshot
        template.id = seriesId
        template.seriesId = seriesId
        template.attendees = []
        template.organizer = nil
        template.organizerIsCurrentUser = nil
        template.isRecurring = template.recurrence != nil
        template.lastModified = clock()
        let series = Series(template: template)
        seriesList.append(series)
        onChange?()
        return try materialize(series, epoch: template.recurrence == nil ? nil : epochOf(template.start))
    }

    // MARK: Reminders

    public func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        try requireCalendars(calendarIds, kind: .reminder)
        return reminderList.filter { reminder in
            (calendarIds?.contains(reminder.calendarId) ?? true) && matches(reminder, filter)
        }
    }

    public func reminder(id: String) throws -> ReminderSnapshot {
        reminderList[try reminderIndex(id)]
    }

    public func createReminder(_ fields: ReminderFields) throws -> ReminderSnapshot {
        beforeWrite?()
        guard let calendarId = fields.calendarId else {
            throw StoreError.invalid("calendarId is required")
        }
        try requireWritable(calendarId, kind: .reminder)
        guard let title = fields.title else {
            throw StoreError.invalid("title is required")
        }
        let base = ReminderSnapshot(id: nextIdentifier("rem"), calendarId: calendarId, title: title)
        let created = mergedReminder(base, fields)
        reminderList.append(created)
        onChange?()
        return created
    }

    public func updateReminder(id: String, _ fields: ReminderFields) throws -> ReminderSnapshot {
        beforeWrite?()
        let index = try reminderIndex(id)
        try requireWritable(reminderList[index].calendarId, kind: .reminder)
        if let target = fields.calendarId {
            try requireWritable(target, kind: .reminder)
        }
        let updated = mergedReminder(reminderList[index], fields)
        reminderList[index] = updated
        onChange?()
        return updated
    }

    public func deleteReminder(id: String) throws {
        beforeWrite?()
        let index = try reminderIndex(id)
        try requireWritable(reminderList[index].calendarId, kind: .reminder)
        reminderList.remove(at: index)
        onChange?()
    }

    public func restoreReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot {
        let index = try reminderIndex(snapshot.id)
        try requireWritable(reminderList[index].calendarId, kind: .reminder)
        try requireWritable(snapshot.calendarId, kind: .reminder)
        var restored = snapshot
        restored.lastModified = clock()
        reminderList[index] = restored
        onChange?()
        return restored
    }

    public func recreateReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot {
        try requireWritable(snapshot.calendarId, kind: .reminder)
        var created = snapshot
        created.id = nextIdentifier("rem")
        created.lastModified = clock()
        reminderList.append(created)
        onChange?()
        return created
    }

    // MARK: Helpers

    private func nextIdentifier(_ prefix: String) -> String {
        counter += 1
        return "\(idPrefix)\(prefix)-\(counter)"
    }

    private func epochOf(_ date: Date) -> Int64 {
        Int64(date.timeIntervalSince1970.rounded())
    }

    /// Like EventKit, a query naming a calendar of the other kind (or an unknown calendar) fails.
    private func requireCalendars(_ calendarIds: [String]?, kind: ItemKind) throws {
        for id in calendarIds ?? [] {
            guard let calendar = calendarList.first(where: { $0.id == id }), calendar.kind == kind else {
                throw StoreError.notFound(id)
            }
        }
    }

    private func requireWritable(_ calendarId: String, kind: ItemKind) throws {
        guard let calendar = calendarList.first(where: { $0.id == calendarId }) else {
            throw StoreError.notFound("calendar \(calendarId)")
        }
        guard calendar.kind == kind else {
            throw StoreError.invalid("\(calendar.title) is not a \(kind.rawValue) list")
        }
        guard calendar.modifiable else {
            throw StoreError.readOnly("\(calendar.title) is read only")
        }
    }

    /// Resolves an ID to its series and, for recurring events, the occurrence epoch.
    private func locate(_ id: String) throws -> (Series, Int64?) {
        let parts = id.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let series = seriesList.first(where: { $0.template.seriesId == parts[0] }) else {
            throw StoreError.notFound(id)
        }
        guard parts.count == 2 else {
            guard series.template.recurrence != nil else { return (series, nil) }
            // Like EventKit and CalDAV: the first occurrence that is left.
            guard let first = firstEpoch(series) else { throw StoreError.notFound(id) }
            return (series, first)
        }
        // Up to the year 9999. An agent can name any number, and the calendar does not count that far.
        guard let epoch = Int64(parts[1]), (-62_135_596_800..<253_402_300_800).contains(epoch), series.template.recurrence != nil else {
            throw StoreError.notFound(id)
        }
        guard isStart(epoch, of: series.template) else {
            throw StoreError.notFound(id)
        }
        return (series, epoch)
    }

    private func firstEpoch(_ series: Series) -> Int64? {
        starts(series.template).lazy.map(epochOf).first {
            if case .deleted? = series.exceptions[$0] { return false }
            return true
        }
    }

    public func changedOccurrences(id: String) throws -> [EventSnapshot] {
        let series = try locate(id).0
        return series.exceptions.values.compactMap { exception -> EventSnapshot? in
            if case let .replaced(event) = exception { return event }
            return nil
        }
    }

    public func seriesDates(id: String) throws -> [EventSnapshot] {
        var itself = try locate(id).0.template
        guard itself.recurrence != nil else { return try changedOccurrences(id: id) }
        itself.id = itself.seriesId
        return try changedOccurrences(id: id) + [itself]
    }

    private func materialize(_ series: Series, epoch: Int64?) throws -> EventSnapshot {
        guard let epoch, series.template.recurrence != nil else {
            return series.template
        }
        switch series.exceptions[epoch] {
        case .deleted?:
            throw StoreError.notFound("\(series.template.seriesId)@\(epoch)")
        case .replaced(let event)?:
            return event
        case nil:
            return shifted(series.template, start: Date(timeIntervalSince1970: Double(epoch)))
        }
    }

    /// All that can overlap the time, and dates changed on their own wherever they are now.
    private func occurrences(of series: Series, from: Date, before limit: Date) -> [EventSnapshot] {
        let template = series.template, length = max(0, template.end.timeIntervalSince(template.start))
        let regular = starts(template, from: from - length).prefix { $0 < limit }.filter { series.exceptions[epochOf($0)] == nil }
        return regular.map { shifted(template, start: $0) } + series.exceptions.compactMap { epoch, exception in
            guard case let .replaced(event) = exception, isStart(epoch, of: template) else { return nil }
            return event
        }
    }

    private func shifted(_ template: EventSnapshot, start: Date) -> EventSnapshot {
        var event = template
        let duration = template.end.timeIntervalSince(template.start)
        event.start = start
        event.end = start.addingTimeInterval(duration)
        event.id = template.recurrence == nil ? template.seriesId : "\(template.seriesId)@\(epochOf(start))"
        event.isRecurring = template.recurrence != nil
        return event
    }

    /// When a template's occurrences start, in order, from the first one at or after `from`. Worked out one by one: a series
    /// can go on for ever.
    private func starts(_ template: EventSnapshot, from: Date? = nil) -> UnfoldSequence<Date, Int> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let rule = template.recurrence, (component, multiplier) = frequencyStep(rule?.frequency ?? ""), step = max(1, rule?.interval ?? 1) * multiplier
        var first = 0
        if let from, rule != nil, from > template.start {
            // One less, because a month can be shorter than the day the series starts on.
            first = max(0, (calendar.dateComponents([component], from: template.start, to: from).value(for: component) ?? 0) / step - 1)
        }
        return sequence(state: first) { n in
            while n < rule?.count ?? (rule == nil ? 1 : .max), let start = calendar.date(byAdding: component, value: step * n, to: template.start),
                  rule?.end.map({ start <= $0 }) ?? true {
                n += 1
                if from.map({ start >= $0 }) ?? true { return start }
                // The first one is at most a few steps too early. Never count on from far away.
                if n - first > 10 { return nil }
            }
            return nil
        }
    }

    private func isStart(_ epoch: Int64, of template: EventSnapshot) -> Bool {
        starts(template, from: Date(timeIntervalSince1970: Double(epoch) - 1)).lazy.map(epochOf).first { $0 >= epoch } == epoch
    }

    private func frequencyStep(_ frequency: String) -> (Calendar.Component, Int) {
        switch frequency {
        case "weekly": return (.day, 7)
        case "monthly": return (.month, 1)
        case "yearly": return (.year, 1)
        default: return (.day, 1)
        }
    }

    /// Ends a series just before `start`, dropping exceptions at or after it.
    private func truncate(_ series: Series, at start: Date) {
        guard var rule = series.template.recurrence else { return }
        rule.count = nil
        rule.end = start.addingTimeInterval(-1)
        series.template.recurrence = rule
        let cutoff = epochOf(start)
        series.exceptions = series.exceptions.filter { $0.key < cutoff }
    }

    private func merged(_ base: EventSnapshot, _ fields: EventFields) throws -> EventSnapshot {
        var event = base
        if let value = fields.calendarId { event.calendarId = value }
        if let value = fields.title { event.title = value }
        if let value = fields.start { event.start = value }
        if let value = fields.end { event.end = value }
        if let value = fields.allDay { event.allDay = value }
        if let value = fields.timeZone { event.timeZone = value.isEmpty ? nil : value }
        if let value = fields.location { event.location = value.isEmpty ? nil : value }
        if let value = fields.notes { event.notes = value.isEmpty ? nil : value }
        if let value = fields.url { event.url = value.isEmpty ? nil : value }
        if let value = fields.alarms { event.alarms = value }
        if let value = fields.availability { event.availability = value.isEmpty ? nil : value }
        event.applyExtended(fields)
        if fields.clearRecurrence == true {
            event.recurrence = nil
        } else if let value = fields.recurrence {
            event.recurrence = value
        }
        if event.end < event.start {
            throw StoreError.invalid("end is before start")
        }
        event.isRecurring = event.recurrence != nil
        event.lastModified = clock()
        return event
    }

    private func mergedReminder(_ base: ReminderSnapshot, _ fields: ReminderFields) -> ReminderSnapshot {
        var reminder = base
        if let value = fields.calendarId { reminder.calendarId = value }
        if let value = fields.title { reminder.title = value }
        if let value = fields.notes { reminder.notes = value.isEmpty ? nil : value }
        if let value = fields.url { reminder.url = value.isEmpty ? nil : value }
        if let value = fields.start { reminder.start = value }
        if let value = fields.due { reminder.due = value }
        if let value = fields.priority { reminder.priority = value }
        if let value = fields.alarms { reminder.alarms = value }
        if fields.clearRecurrence == true {
            reminder.recurrence = nil
        } else if let value = fields.recurrence {
            reminder.recurrence = value
        }
        if let completed = fields.completed, completed != reminder.completed {
            reminder.completed = completed
            reminder.completionDate = completed ? clock() : nil
        }
        reminder.lastModified = clock()
        return reminder
    }

    private func reminderIndex(_ id: String) throws -> Int {
        guard let index = reminderList.firstIndex(where: { $0.id == id }) else {
            throw StoreError.notFound(id)
        }
        return index
    }

    private func matches(_ reminder: ReminderSnapshot, _ filter: ReminderFilter) -> Bool {
        switch filter {
        case .all:
            return true
        case .open:
            return !reminder.completed
        case let .completed(from, to):
            guard reminder.completed else { return false }
            if let from {
                guard let date = reminder.completionDate, date >= from else { return false }
            }
            if let to {
                guard let date = reminder.completionDate, date <= to else { return false }
            }
            return true
        case let .dueBetween(from, to):
            guard let due = reminder.due?.date else { return false }
            return due >= from && due <= to
        }
    }
}
