import AppKit
import CalGateCore
import EventKit

/// CalendarStore over the system calendar database. Holds the only EKEventStore that reads and writes.
///
/// Field conventions shared with the CLI: in edits a nil field means unchanged, an empty
/// string clears a text field, and `clearRecurrence` removes repetition.
public final class EventKitStore: CalendarStore {
    public let store = EKEventStore()
    public var onChange: (() -> Void)?
    private var observer: NSObjectProtocol?
    private let moved = MovedOccurrences()
    private let changes = ChangeCount()

    public init() {
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: nil) { [weak self] _ in
            self?.changes.add()
            self?.moved.forget()
            self?.onChange?()
        }
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    // MARK: Access

    public struct AccessState: Equatable {
        public var events: HostStatus.Access
        public var reminders: HostStatus.Access
    }

    public static var accessState: AccessState {
        func access(_ type: EKEntityType) -> HostStatus.Access {
            switch EKEventStore.authorizationStatus(for: type) {
            case .fullAccess: return .allowed
            case .notDetermined: return .notAsked
            default: return .denied
            }
        }
        return AccessState(events: access(.event), reminders: access(.reminder))
    }

    /// Prompts for whichever permission is still undetermined.
    public func requestAccess() async {
        _ = try? await store.requestFullAccessToEvents()
        _ = try? await store.requestFullAccessToReminders()
    }

    // MARK: Calendars

    private let resetLock = NSLock()
    private var resetPending = false

    /// Asks for a store reset (needed after access is granted). It runs inside the next `calendars()` call,
    /// which the engine makes on its own queue, so it never races other store work.
    public func requestReset() { resetLock.withLock { resetPending = true } }

    public func calendars() -> [CalendarInfo] {
        if resetLock.withLock({ () -> Bool in defer { resetPending = false }; return resetPending }) { store.reset() }
        let state = Self.accessState
        var result: [CalendarInfo] = []
        if state.events == .allowed { result += store.calendars(for: .event).map { info($0, .event) } }
        if state.reminders == .allowed { result += store.calendars(for: .reminder).map { info($0, .reminder) } }
        return result
    }

    public func canRead(_ kind: ItemKind) -> Bool {
        (kind == .event ? Self.accessState.events : Self.accessState.reminders) == .allowed
    }

    private func info(_ c: EKCalendar, _ kind: ItemKind) -> CalendarInfo {
        CalendarInfo(id: c.calendarIdentifier, title: c.title, account: c.source?.title ?? "", colorHex: hex(c.cgColor),
                     kind: kind, modifiable: c.allowsContentModifications && !c.isImmutable)
    }

    private func hex(_ color: CGColor?) -> String {
        guard let color, let rgb = NSColor(cgColor: color)?.usingColorSpace(.sRGB) else { return "#888888" }
        return String(format: "#%02X%02X%02X", Int(rgb.redComponent * 255), Int(rgb.greenComponent * 255), Int(rgb.blueComponent * 255))
    }

    private func calendar(_ id: String, _ kind: ItemKind) throws -> EKCalendar {
        guard let c = store.calendar(withIdentifier: id), c.allowedEntityTypes.contains(kind == .event ? .event : .reminder) else {
            throw StoreError.notFound("calendar \(id)")
        }
        return c
    }

    // MARK: Events

    public func events(from: Date, to: Date, calendarIds: [String]?) throws -> [EventSnapshot] {
        let cals = try calendarIds?.map { try calendar($0, .event) }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: cals)
        return store.events(matching: predicate).sorted { $0.startDate < $1.startDate }.map(snapshot)
    }

    public func read(from: Date, to: Date, calendarIds: [String], into reading: inout EventReading) throws {
        let calendars = try calendarIds.map { try calendar($0, .event) }
        reading.inSteps(from: from, to: to, calendarIds: calendarIds) { from, to, belongs, reading in
            let predicate = store.predicateForEvents(withStart: from, end: to, calendars: calendars)
            // EventKit calls the block before it returns, but does not declare that.
            var now = reading
            now.startWork()
            store.enumerateEvents(matching: predicate) { [self] event, stop in
                let found = snapshot(event)
                if belongs(found), now.admits(found) { now.add([found]) }
                if now.isFull { stop.pointee = true }
            }
            now.pauseWork()
            reading = now
        }
    }

    public func event(id: String) throws -> EventSnapshot { exact(try ekEvent(id)) }

    /// EventKit answers for at most four years at a time, so this asks in steps, from before the first occurrence to a
    /// century after the named one. The years around today come last: between them and the write that follows, a change
    /// goes unseen, and that is where people make changes.
    public func changedOccurrences(id: String) throws -> [EventSnapshot] {
        let e = try ekEvent(id)
        guard e.hasRecurrenceRules || e.isDetached else { return [] }
        guard let start = e.startDate, let calendar = e.calendar else { throw StoreError.backend("the series cannot be read") }
        let names = Self.seriesNames(e)
        let step = 4 * 365 * 86_400.0
        let first = min(start, store.event(withIdentifier: seriesId(e))?.startDate ?? start)
        var found: [String: EventSnapshot] = [:]
        var hasSeries = false
        for from in SeriesSteps.starts(from: first.addingTimeInterval(-3 * step), to: start.addingTimeInterval(25 * step), step: step, near: Date()) {
            let predicate = store.predicateForEvents(withStart: from, end: from.addingTimeInterval(step), calendars: [calendar])
            for other in store.events(matching: predicate) where !Self.seriesNames(other).isDisjoint(with: names) {
                guard other.isDetached else { hasSeries = true; continue }
                let s = snapshot(other)
                found[s.id] = s
            }
        }
        // An invitation to a single occurrence has no series for it to differ from.
        if !hasSeries { found[occurrenceId(e)] = nil }
        return Array(found.values)
    }

    /// The series itself comes last, so that nothing but the write follows it. macOS gives it by its plain ID with its
    /// original first date, also when that was deleted or changed on its own.
    public func seriesDates(id: String) throws -> [EventSnapshot] {
        let e = try ekEvent(id)
        let changed = try changedOccurrences(id: id)
        guard let base = Self.base(e.eventIdentifier), let series = store.event(withIdentifier: base), !series.isDetached,
              series.hasRecurrenceRules else { return changed }
        // Without its first date macOS can call the series invalid, although it is there.
        if let start = series.startDate, abs(original(try ekEvent(series.eventIdentifier)).timeIntervalSince(start)) < 1 { _ = series.refresh() }
        // Deleted meanwhile.
        guard series.startDate != nil, series.endDate != nil, series.calendar != nil else { throw StoreError.eventChanged }
        var itself = snapshot(series)
        itself.id = itself.seriesId
        return changed + [itself]
    }

    private let fetching = DispatchQueue(label: "cal-gate.eventkit.fetch", qos: .utility)
    private let fetchLock = NSLock()
    private var isFetching = false

    /// Not on the engine's queue: macOS does not say how long the call takes. One at a time is enough. It has a store of its
    /// own, because macOS does not say either that one store may do this while the engine reads or saves with it.
    public func fetchChanges() {
        guard fetchLock.withLock({ () -> Bool in defer { isFetching = true }; return !isFetching }) else { return }
        fetching.async { [self] in
            if Self.accessState.events == .allowed || Self.accessState.reminders == .allowed { EKEventStore().refreshSourcesIfNecessary() }
            fetchLock.withLock { isFetching = false }
        }
    }

    /// The identifiers a series and its changed occurrences share. Servers can add "/RID=..." for one occurrence.
    private static func seriesNames(_ e: EKEvent) -> Set<String> {
        Set([e.eventIdentifier, e.calendarItemExternalIdentifier].compactMap { $0?.components(separatedBy: "/RID=").first }.filter { !$0.isEmpty })
    }

    /// The part of an identifier that a series and its changed occurrences share.
    private static func base(_ identifier: String?) -> String? { identifier?.components(separatedBy: "/RID=").first }

    /// macOS gives an occurrence that was changed on its own an ID of its own and no repeat. This is its series, nil for any
    /// other event and for an invitation to one occurrence only. With it, IDs and repeat stay those of the series, as on CalDAV.
    private func series(of e: EKEvent) -> EKEvent? {
        guard e.isDetached, let base = Self.base(e.eventIdentifier), let found = store.event(withIdentifier: base),
              !found.isDetached, found.hasRecurrenceRules else { return nil }
        return found
    }

    private func seriesId(_ e: EKEvent) -> String { series(of: e)?.eventIdentifier ?? e.eventIdentifier ?? e.calendarItemIdentifier }

    /// The date this occurrence had in its series. macOS moves `occurrenceDate` along with an occurrence that got another
    /// time on its own, which would give it another ID, or that of the date it moved to; its identifier keeps the old one.
    private func original(_ e: EKEvent) -> Date {
        (e.isDetached ? original(e.eventIdentifier, in: series(of: e) ?? e) : nil) ?? e.occurrenceDate ?? e.startDate
    }

    private func original(_ identifier: String?, in series: EKEvent) -> Date? {
        OccurrenceSearch.original(identifier: identifier, allDay: series.isAllDay, floating: series.timeZone == nil)
    }

    private func occurrences(of base: String, in calendar: EKCalendar, _ window: DateInterval) -> [EKEvent] {
        store.events(matching: store.predicateForEvents(withStart: window.start, end: window.end, calendars: [calendar]))
            .filter { Self.base($0.eventIdentifier) == base }
    }

    /// The first occurrence of a series that is left. macOS answers with the original first date, also when that was deleted.
    private func firstLeft(_ master: EKEvent) -> EKEvent {
        guard master.hasRecurrenceRules, !master.isDetached, let start = master.startDate, let base = Self.base(master.eventIdentifier) else { return master }
        func first(_ window: DateInterval) -> EKEvent? {
            occurrences(of: base, in: master.calendar, window).min { original($0) < original($1) }
        }
        func isStart(_ e: EKEvent) -> Bool { abs(original(e).timeIntervalSince(start)) < 1 }
        let day = 86_400.0, year = 365 * day
        if let near = first(DateInterval(start: start.addingTimeInterval(-day), duration: 2 * day)), isStart(near) { return near.isDetached ? near : master }
        for step in 0..<25 {
            if let found = first(DateInterval(start: start.addingTimeInterval((Double(step) * 4 - 1) * year), duration: 4 * year)) { return found }
        }
        return master
    }

    /// A snapshot that undo can restore from. For "10 times" EventKit reports 10 on every occurrence; undo of a change
    /// from the fifth one on needs 6, so the count is what remains from this occurrence. Too slow for whole listings.
    private func exact(_ e: EKEvent) -> EventSnapshot {
        var s = snapshot(e)
        guard let count = s.recurrence?.count, e.occurrenceDate != nil, case let at = original(e), let id = Self.base(s.seriesId),
              let first = store.event(withIdentifier: id)?.startDate, at > first else { return s }
        var before = 0
        var from = first
        // EventKit looks at most four years ahead per query.
        while from < at {
            let to = min(at, from.addingTimeInterval(3 * 365 * 86_400))
            let found = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: [e.calendar]))
            before += found.filter { Self.base($0.eventIdentifier) == id && original($0) >= from && original($0) < to }.count
            from = to
        }
        s.recurrence?.count = max(1, count - before)
        return s
    }

    /// Occurrence IDs are `<eventIdentifier>@<epoch seconds of the original date>`; plain IDs name the
    /// event itself (for recurring events, the first occurrence that is left; with `whole`, all of it).
    private func ekEvent(_ id: String, whole: Bool = false) throws -> EKEvent {
        if let at = id.lastIndex(of: "@"), let whole = Int64(id[id.index(after: at)...]), (-99_999_999_999...99_999_999_999).contains(whole) {
            let named = String(id[..<at]), base = Self.base(named) ?? named
            guard let master = store.event(withIdentifier: base) ?? store.event(withIdentifier: named) else { throw StoreError.notFound("event \(id)") }
            // Older versions wrote "<series>/RID=<original date>@<present start>" for an occurrence that was changed on its own.
            let date = original(named, in: master) ?? Date(timeIntervalSince1970: Double(whole))
            let epoch = date.timeIntervalSince1970
            // Moved occurrences keep their original date, but a search finds them where they are now.
            func occurrences(_ window: DateInterval) -> [EKEvent] { self.occurrences(of: base, in: master.calendar, window) }
            func near(_ place: Date) throws -> EKEvent? {
                let found = OccurrenceSearch.windows(around: place).first.map(occurrences)?.filter { abs(original($0).timeIntervalSince1970 - epoch) < 1 } ?? []
                // A date that was changed on its own keeps its original date when the whole series moves, and another date can take that.
                guard found.count < 2 else {
                    throw StoreError.indistinct("this series was moved after one of its dates was changed on its own, and two of its dates cannot be told "
                        + "apart now, so cal-gate changes neither; use the Calendar app", calendarId: master.calendar.calendarIdentifier)
                }
                return found.first
            }
            if let match = try near(date) { return match }
            let place = moved.place(of: date, in: base, first: master.startDate ?? date) { window in
                occurrences(window).map { (original($0), $0.startDate) }
            }
            guard let match = try place.flatMap(near) else { throw StoreError.notFound("event \(id)") }
            return match
        }
        guard let e = store.event(withIdentifier: id) else { throw StoreError.notFound("event \(id)") }
        return whole ? e : firstLeft(e)
    }

    private func occurrenceId(_ e: EKEvent) -> String {
        let base = seriesId(e)
        guard e.hasRecurrenceRules || e.isDetached else { return base }
        return "\(base)@\(Int(original(e).timeIntervalSince1970))"
    }

    private func snapshot(_ e: EKEvent) -> EventSnapshot {
        EventSnapshot(
            id: occurrenceId(e), seriesId: seriesId(e), calendarId: e.calendar.calendarIdentifier,
            title: e.title ?? "", start: e.startDate, end: e.endDate, allDay: e.isAllDay, timeZone: e.timeZone?.identifier,
            location: e.location, notes: e.notes, url: e.url?.absoluteString,
            alarms: (e.alarms ?? []).map(alarm), availability: availabilityName(e.availability),
            recurrence: (series(of: e) ?? e).recurrenceRules?.first.map(recurrence),
            attendees: (e.attendees ?? []).map { p in
                Attendee(name: p.name, email: email(p), status: statusName(p.participantStatus), isCurrentUser: p.isCurrentUser)
            },
            organizer: e.organizer.map { $0.name ?? email($0) ?? "" }, organizerIsCurrentUser: e.organizer?.isCurrentUser,
            isRecurring: e.hasRecurrenceRules || e.isDetached, lastModified: e.lastModifiedDate)
    }

    public func createEvent(_ f: EventFields) throws -> EventSnapshot {
        guard let calId = f.calendarId else { throw StoreError.invalid("calendar is required") }
        guard f.title?.isEmpty == false, f.start != nil, f.end != nil else { throw StoreError.invalid("title, start and end are required") }
        try validate(f, against: nil)
        let cal = try calendar(calId, .event)
        return try discardingOnError {
            let e = EKEvent(eventStore: store)
            e.calendar = cal
            try apply(f, to: e)
            try save(e, span: .futureEvents)
            return exact(e)
        }
    }

    // Each of these writes has two steps: everything that is looked up or refused, and then a `Write`, which only assigns
    // and saves, so that little time passes between the last check and the save.

    /// Is given what it has to call right before it saves.
    private typealias Write<T> = (_ ifUnchanged: () throws -> Void) throws -> T

    public func updateEvent(id: String, _ f: EventFields, span: Span) throws -> EventSnapshot {
        let write = try update(id, f, span)
        return try discardingOnError { try write {} }
    }

    public func updateEvent(id: String, _ f: EventFields, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try whileUnchanged(id, checked, dates) { try update(id, f, span) }
    }

    private func update(_ id: String, _ f: EventFields, _ span: Span) throws -> Write<EventSnapshot> {
        let e = try ekEvent(id)
        try validate(f, against: e)
        let target = try f.calendarId.flatMap { $0 == e.calendar.calendarIdentifier ? nil : try calendar($0, .event) }
        return { [self] ifUnchanged in
            if let target { e.calendar = target }
            try apply(f, to: e)
            try save(e, span: ekSpan(span), ifUnchanged)
            return exact(e)
        }
    }

    private var guarded: UnchangedWrite {
        UnchangedWrite(changes: { [changes] in changes.now }, discard: { [self] in forget() })
    }

    /// Everything is read anew after this. `refresh()` says "gone" also for dates that are there: a later one of a series of
    /// whole days, or one that shares its start with another. So a no is no answer, and the next read tells.
    private func forget() {
        moved.forget()
        store.reset()
    }

    /// Makes a write only when the event is still `checked`, its series still has `dates` and nothing changed since that was
    /// read. EventKit has no "save only if unchanged", so this counts the changes that macOS reports (`UnchangedWrite`).
    private func whileUnchanged<T>(_ id: String, _ checked: EventSnapshot, _ dates: [EventSnapshot]?, _ prepare: () throws -> Write<T>) throws -> T {
        try guarded.run { ifUnchanged in
            // What EventKit still holds from before can be older than the calendar.
            if try !ekEvent(id).refresh() { forget() }
            guard EventSnapshot.sameValues(try event(id: id), checked) else { throw StoreError.eventChanged }
            let write = try prepare()
            // Last, because it takes the longest: it asks for more than a century.
            if let dates, !EventSnapshot.sameDates(try seriesDates(id: checked.seriesId), dates) { throw StoreError.otherDateChanged }
            return try write(ifUnchanged)
        }
    }

    /// Checks an edit before any field is assigned, so a refused edit never leaves a modified event in memory.
    private func validate(_ f: EventFields, against e: EKEvent?) throws {
        if let v = f.timeZone, !v.isEmpty, TimeZone(identifier: v) == nil { throw StoreError.invalid("unknown time zone \(v)") }
        if let start = f.start ?? e?.startDate, let end = f.end ?? e?.endDate, end < start { throw StoreError.invalid("end is before start") }
    }

    /// Any failure after fields were assigned discards uncommitted changes, so a later save cannot commit them unlogged.
    private func discardingOnError<T>(_ work: () throws -> T) throws -> T {
        do { return try work() } catch { store.reset(); throw error }
    }

    public func deleteEvent(id: String, span: Span) throws { try delete(id, span)({}) }

    public func deleteEvent(id: String, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws {
        try whileUnchanged(id, checked, dates) { try delete(id, span) }
    }

    private func delete(_ id: String, _ span: Span) throws -> Write<Void> {
        let e = try ekEvent(id, whole: span == .future)
        return { [self] ifUnchanged in
            moved.forget()
            try ifUnchanged()
            do { try store.remove(e, span: ekSpan(span), commit: true) } catch { throw StoreError.backend(error.localizedDescription) }
        }
    }

    public func restoreEvent(_ s: EventSnapshot, span: Span) throws -> EventSnapshot {
        let write = try restore(s, span)
        return try discardingOnError { try write {} }
    }

    public func restoreEvent(_ s: EventSnapshot, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try whileUnchanged(s.id, checked, dates) { try restore(s, span) }
    }

    private func restore(_ s: EventSnapshot, _ span: Span) throws -> Write<EventSnapshot> {
        let e = try ekEvent(s.id)
        // The other dates would not get what this one already has, or never lost.
        if span == .future, e.isDetached {
            throw StoreError.invalid("the first date of this series was changed on its own since, so cal-gate cannot tell whether the other dates "
                + "would change too; change the series back in the Calendar app")
        }
        let target = e.calendar.calendarIdentifier == s.calendarId ? nil : try calendar(s.calendarId, .event)
        let newRule = try needsRule(s, e, includeRecurrence: span == .future || !(e.hasRecurrenceRules || e.isDetached))
        return { [self] ifUnchanged in
            if let target { e.calendar = target }
            write(s, to: e, newRule: newRule)
            try save(e, span: ekSpan(span), ifUnchanged)
            return exact(e)
        }
    }

    public func recreateEvent(_ s: EventSnapshot) throws -> EventSnapshot {
        let e = EKEvent(eventStore: store)
        e.calendar = try calendar(s.calendarId, .event)
        write(s, to: e, newRule: try needsRule(s, e, includeRecurrence: true))
        try save(e, span: .futureEvents)
        return exact(e)
    }

    /// Whether the rule has to be written. A single occurrence (span this) keeps the series rule: rewriting it there would
    /// change or detach the series.
    private func needsRule(_ s: EventSnapshot, _ e: EKEvent, includeRecurrence: Bool) throws -> Bool {
        let newRule = includeRecurrence && e.recurrenceRules?.first.map(recurrence) != s.recurrence
        if newRule, s.recurrence?.comesApart(first: Self.weekday(s)) == true {
            store.reset()
            throw StoreError.invalid("this event repeats in weeks that do not start on Monday, and macOS lets no app write that, so some of its "
                + "days would be a week off; restore it in the Calendar app")
        }
        return newRule
    }

    private func write(_ s: EventSnapshot, to e: EKEvent, newRule: Bool) {
        e.title = s.title
        // First, so the times are not rounded to whole days.
        e.isAllDay = s.allDay; e.startDate = s.start; e.endDate = s.end
        e.timeZone = s.timeZone.flatMap(TimeZone.init(identifier:))
        // Setting the location, also to the same text, drops its place on the map.
        if e.location != s.location { e.location = s.location }
        e.notes = s.notes; e.url = s.url.flatMap(URL.init(string:))
        // Unchanged alarms and rules are left alone: EventKit can hold more (a place, for example) than a snapshot.
        if (e.alarms ?? []).map(alarm) != s.alarms { e.alarms = s.alarms.compactMap(ekAlarm) }
        if let a = s.availability { e.availability = availability(a) }
        if newRule { e.recurrenceRules = s.recurrence.map { [ekRule($0)] } }
    }

    private static func weekday(_ s: EventSnapshot) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = s.allDay ? .current : s.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        return calendar.component(.weekday, from: s.start)
    }

    private func apply(_ f: EventFields, to e: EKEvent) throws {
        if let v = f.title { e.title = v }
        // Before the times, so they are not rounded to whole days.
        if let v = f.allDay { e.isAllDay = v }
        if let v = f.start { e.startDate = v }
        if let v = f.end { e.endDate = v }
        if let v = f.timeZone {
            guard v.isEmpty || TimeZone(identifier: v) != nil else { throw StoreError.invalid("unknown time zone \(v)") }
            e.timeZone = v.isEmpty ? nil : TimeZone(identifier: v)
        }
        if let v = f.location, v != e.location ?? "" { e.location = v.isEmpty ? nil : v }
        if let v = f.notes { e.notes = v.isEmpty ? nil : v }
        if let v = f.url {
            guard v.isEmpty || URL(string: v) != nil else { throw StoreError.invalid("url is not a valid URL") }
            e.url = v.isEmpty ? nil : URL(string: v)
        }
        if let v = f.alarms { e.alarms = v.compactMap(ekAlarm) }
        if let v = f.availability { e.availability = availability(v) }
        if f.clearRecurrence == true { e.recurrenceRules = nil }
        else if let v = f.recurrence { e.recurrenceRules = v.frequency == "none" ? nil : [ekRule(v)] }
        if let start = e.startDate, let end = e.endDate, end < start { throw StoreError.invalid("end is before start") }
    }

    private func save(_ e: EKEvent, span: EKSpan, _ ifUnchanged: () throws -> Void = {}) throws {
        moved.forget()
        try ifUnchanged()
        do { try store.save(e, span: span, commit: true) } catch {
            store.reset()
            throw StoreError.backend(error.localizedDescription)
        }
    }

    private func ekSpan(_ s: Span) -> EKSpan { s == .future ? .futureEvents : .thisEvent }

    // MARK: Reminders

    public func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        let cals = try calendarIds?.map { try calendar($0, .reminder) }
        let predicate: NSPredicate
        switch filter {
        case .open: predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: cals)
        case .completed(let from, let to): predicate = store.predicateForCompletedReminders(withCompletionDateStarting: from, ending: to, calendars: cals)
        case .dueBetween(let from, let to): predicate = store.predicateForIncompleteReminders(withDueDateStarting: from, ending: to, calendars: cals)
        case .all: predicate = store.predicateForReminders(in: cals)
        }
        return fetch(predicate).map(snapshot)
    }

    /// EventKit only offers an asynchronous reminder fetch. Never call this on the main thread.
    private func fetch(_ predicate: NSPredicate) -> [EKReminder] {
        let done = DispatchSemaphore(value: 0)
        var found: [EKReminder] = []
        store.fetchReminders(matching: predicate) { found = $0 ?? []; done.signal() }
        done.wait()
        return found
    }

    public func reminder(id: String) throws -> ReminderSnapshot { snapshot(try ekReminder(id)) }

    private func ekReminder(_ id: String) throws -> EKReminder {
        guard let r = store.calendarItem(withIdentifier: id) as? EKReminder else { throw StoreError.notFound("reminder \(id)") }
        return r
    }

    private func snapshot(_ r: EKReminder) -> ReminderSnapshot {
        ReminderSnapshot(
            id: r.calendarItemIdentifier, calendarId: r.calendar.calendarIdentifier, title: r.title ?? "", notes: r.notes,
            url: r.url?.absoluteString, start: r.startDateComponents.flatMap(componentsValue), due: r.dueDateComponents.flatMap(componentsValue),
            priority: r.priority, completed: r.isCompleted, completionDate: r.completionDate,
            alarms: (r.alarms ?? []).map(alarm), recurrence: r.recurrenceRules?.first.map(recurrence), lastModified: r.lastModifiedDate)
    }

    public func createReminder(_ f: ReminderFields) throws -> ReminderSnapshot {
        guard let calId = f.calendarId else { throw StoreError.invalid("list is required") }
        guard f.title?.isEmpty == false else { throw StoreError.invalid("title is required") }
        let r = EKReminder(eventStore: store)
        r.calendar = try calendar(calId, .reminder)
        apply(f, to: r)
        try save(r)
        return snapshot(r)
    }

    public func updateReminder(id: String, _ f: ReminderFields) throws -> ReminderSnapshot {
        let write = try update(id, f)
        return try discardingOnError { try write {} }
    }

    public func updateReminder(id: String, _ f: ReminderFields, checked: ReminderSnapshot) throws -> ReminderSnapshot {
        try whileUnchanged(id, checked) { try update(id, f) }
    }

    private func update(_ id: String, _ f: ReminderFields) throws -> Write<ReminderSnapshot> {
        let r = try ekReminder(id)
        let target = try f.calendarId.flatMap { $0 == r.calendar.calendarIdentifier ? nil : try calendar($0, .reminder) }
        return { [self] ifUnchanged in
            if let target { r.calendar = target }
            apply(f, to: r)
            try ifUnchanged()
            try save(r)
            return snapshot(r)
        }
    }

    public func deleteReminder(id: String) throws { try deleteReminder(try ekReminder(id))({}) }

    public func deleteReminder(id: String, checked: ReminderSnapshot) throws {
        try whileUnchanged(id, checked) { deleteReminder(try ekReminder(id)) }
    }

    private func deleteReminder(_ r: EKReminder) -> Write<Void> {
        { [store] ifUnchanged in
            try ifUnchanged()
            do { try store.remove(r, commit: true) } catch { throw StoreError.backend(error.localizedDescription) }
        }
    }

    public func restoreReminder(_ s: ReminderSnapshot) throws -> ReminderSnapshot {
        let write = try restore(s)
        return try discardingOnError { try write {} }
    }

    public func restoreReminder(_ s: ReminderSnapshot, checked: ReminderSnapshot) throws -> ReminderSnapshot {
        try whileUnchanged(s.id, checked) { try restore(s) }
    }

    private func restore(_ s: ReminderSnapshot) throws -> Write<ReminderSnapshot> {
        let r = try ekReminder(s.id)
        let target = r.calendar.calendarIdentifier == s.calendarId ? nil : try calendar(s.calendarId, .reminder)
        return { [self] ifUnchanged in
            if let target { r.calendar = target }
            write(s, to: r)
            try ifUnchanged()
            try save(r)
            return snapshot(r)
        }
    }

    /// The same as for events, for a reminder.
    private func whileUnchanged<T>(_ id: String, _ checked: ReminderSnapshot, _ prepare: () throws -> Write<T>) throws -> T {
        try guarded.run { ifUnchanged in
            if try !ekReminder(id).refresh() { forget() }
            guard ReminderSnapshot.sameValues(try reminder(id: id), checked) else { throw StoreError.reminderChanged }
            return try prepare()(ifUnchanged)
        }
    }

    public func recreateReminder(_ s: ReminderSnapshot) throws -> ReminderSnapshot {
        let r = EKReminder(eventStore: store)
        r.calendar = try calendar(s.calendarId, .reminder)
        write(s, to: r)
        try save(r)
        return snapshot(r)
    }

    private func write(_ s: ReminderSnapshot, to r: EKReminder) {
        r.title = s.title; r.notes = s.notes; r.url = s.url.flatMap(URL.init(string:))
        let restore = ReminderRestore(s, start: r.startDateComponents.flatMap(componentsValue), due: r.dueDateComponents.flatMap(componentsValue),
                                      completed: r.isCompleted, completionDate: r.completionDate)
        if restore.start { r.startDateComponents = s.start.map(components) }
        if restore.due { r.dueDateComponents = s.due.map(components) }
        r.priority = s.priority
        if restore.completed { r.isCompleted = s.completed }
        if let date = restore.completionDate { r.completionDate = date }
        if (r.alarms ?? []).map(alarm) != s.alarms { r.alarms = s.alarms.compactMap(ekAlarm) }
        if r.recurrenceRules?.first.map(recurrence) != s.recurrence { r.recurrenceRules = s.recurrence.map { [ekRule($0)] } }
    }

    private func apply(_ f: ReminderFields, to r: EKReminder) {
        if let v = f.title { r.title = v }
        if let v = f.notes { r.notes = v.isEmpty ? nil : v }
        if let v = f.url { r.url = v.isEmpty ? nil : URL(string: v) }
        if let v = f.start { r.startDateComponents = components(v) }
        if let v = f.due { r.dueDateComponents = components(v) }
        if let v = f.priority { r.priority = max(0, min(9, v)) }
        if let v = f.completed { r.isCompleted = v }
        if let v = f.alarms { r.alarms = v.compactMap(ekAlarm) }
        if f.clearRecurrence == true { r.recurrenceRules = nil }
        else if let v = f.recurrence { r.recurrenceRules = v.frequency == "none" ? nil : [ekRule(v)] }
    }

    private func save(_ r: EKReminder) throws {
        do { try store.save(r, commit: true) } catch {
            store.reset()
            throw StoreError.backend(error.localizedDescription)
        }
    }

    private func componentsValue(_ c: DateComponents) -> DateComponentsValue? {
        guard let date = Calendar.current.date(from: c) else { return nil }
        return DateComponentsValue(date: date, allDay: c.hour == nil)
    }

    private func components(_ v: DateComponentsValue) -> DateComponents {
        let units: Set<Calendar.Component> = v.allDay ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute, .timeZone]
        return Calendar.current.dateComponents(units, from: v.date)
    }

    // MARK: Shared mapping

    private func alarm(_ a: EKAlarm) -> Alarm {
        if let place = a.structuredLocation, a.proximity != .none { return Alarm(place: place.title ?? "") }
        return a.absoluteDate.map { Alarm(absolute: $0) } ?? Alarm(relativeSeconds: a.relativeOffset)
    }

    /// Nil for an alert for a place, which a snapshot cannot bring back.
    private func ekAlarm(_ a: Alarm) -> EKAlarm? {
        if a.place != nil { return nil }
        return a.absolute.map { EKAlarm(absoluteDate: $0) } ?? EKAlarm(relativeOffset: a.relativeSeconds ?? 0)
    }

    private func recurrence(_ r: EKRecurrenceRule) -> Recurrence {
        let names: [EKRecurrenceFrequency: String] = [.daily: "daily", .weekly: "weekly", .monthly: "monthly", .yearly: "yearly"]
        return Recurrence(frequency: names[r.frequency] ?? "daily", interval: r.interval, end: r.recurrenceEnd?.endDate,
                          count: r.recurrenceEnd.flatMap { $0.occurrenceCount > 0 ? $0.occurrenceCount : nil },
                          daysOfWeek: r.daysOfTheWeek?.map { $0.dayOfTheWeek.rawValue }, pattern: pattern(r).text)
    }

    private func ekRule(_ r: Recurrence) -> EKRecurrenceRule {
        let freq: [String: EKRecurrenceFrequency] = ["daily": .daily, "weekly": .weekly, "monthly": .monthly, "yearly": .yearly]
        let end = r.end.map { EKRecurrenceEnd(end: $0) } ?? r.count.map { EKRecurrenceEnd(occurrenceCount: $0) }
        let p = r.pattern.map(RepeatPattern.init(text:)) ?? RepeatPattern()
        let days = p.days.isEmpty ? r.daysOfWeek?.compactMap { EKWeekday(rawValue: $0) }.map { EKRecurrenceDayOfWeek($0) }
            : p.days.compactMap { day in EKWeekday(rawValue: day.weekday).map { EKRecurrenceDayOfWeek($0, weekNumber: day.ordinal) } }
        func numbers(_ values: [Int]) -> [NSNumber]? { values.isEmpty ? nil : values.map { NSNumber(value: $0) } }
        return EKRecurrenceRule(recurrenceWith: freq[r.frequency] ?? .daily, interval: max(1, r.interval), daysOfTheWeek: days,
                                daysOfTheMonth: numbers(p.monthDays), monthsOfTheYear: numbers(p.months), weeksOfTheYear: numbers(p.weeks),
                                daysOfTheYear: numbers(p.yearDays), setPositions: numbers(p.positions), end: end)
    }

    /// The parts of a rule that `Recurrence` has no field for.
    private func pattern(_ r: EKRecurrenceRule) -> RepeatPattern {
        func numbers(_ values: [NSNumber]?) -> [Int] { (values ?? []).map(\.intValue) }
        let days = (r.daysOfTheWeek ?? []).map { RepeatPattern.Day(ordinal: $0.weekNumber, weekday: $0.dayOfTheWeek.rawValue) }
        return RepeatPattern(days: days.contains { $0.ordinal != 0 } ? days : [], monthDays: numbers(r.daysOfTheMonth),
                             months: numbers(r.monthsOfTheYear), weeks: numbers(r.weeksOfTheYear),
                             yearDays: numbers(r.daysOfTheYear), positions: numbers(r.setPositions),
                             // 0 is not set. It matters only for weekdays in a repeat that skips weeks.
                             weekStart: r.frequency == .weekly && r.interval > 1 && !days.isEmpty && r.firstDayOfTheWeek != 0 ? r.firstDayOfTheWeek : nil)
    }

    private func availabilityName(_ a: EKEventAvailability) -> String? {
        switch a {
        case .busy: return "busy"
        case .free: return "free"
        case .tentative: return "tentative"
        case .unavailable: return "unavailable"
        default: return nil
        }
    }

    private func availability(_ s: String) -> EKEventAvailability {
        ["busy": .busy, "free": .free, "tentative": .tentative, "unavailable": .unavailable][s] ?? .notSupported
    }

    private func statusName(_ s: EKParticipantStatus) -> String {
        switch s {
        case .accepted: return "accepted"
        case .declined: return "declined"
        case .tentative: return "tentative"
        case .pending: return "pending"
        case .delegated: return "delegated"
        case .completed: return "completed"
        case .inProcess: return "in-process"
        default: return "unknown"
        }
    }

    private func email(_ p: EKParticipant) -> String? {
        let s = p.url.absoluteString
        return s.lowercased().hasPrefix("mailto:") ? String(s.dropFirst(7)) : nil
    }
}
