import Foundation

/// What `submit` decided for a batch of operations.
public enum SubmitOutcome: Codable, Equatable {
    case applied(RequestRecord)
    case pending(RequestRecord)
    /// `request` is the stored refusal, state `refused`.
    case refused(code: String, message: String, request: RequestRecord)
}

public enum EngineError: Error, Equatable {
    case notFound(String)
    case notPending(RequestState)
    case invalidEdit(String)
    /// Items at these positions are not as they were shown to the user, who has to look again.
    case changedSinceShown([Int])
}

public struct SearchResult: Codable, Equatable {
    public var events: [EventSnapshot]
    public var reminders: [ReminderSnapshot]
    /// What was left out and why. Empty when the answer is whole.
    public var incomplete: [String] = []
}

/// Events in a range. An object and not a plain list, so that nobody reads the list without seeing that it is not whole.
public struct EventList: Codable, Equatable {
    public var events: [EventSnapshot]
    /// What was left out and why. Empty when the answer is whole.
    public var incomplete: [String] = []
}

/// A calendar or list with its effective access level, for the human side.
public struct CalendarLevel: Codable, Equatable {
    public var calendar: CalendarInfo
    public var level: AccessLevel

    public init(calendar: CalendarInfo, level: AccessLevel) {
        self.calendar = calendar
        self.level = level
    }
}

/// Random identifiers: a prefix followed by 12 lowercase base32 characters.
enum Identifiers {
    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")

    static func random(prefix: String) -> String {
        prefix + String((0..<12).map { _ in alphabet.randomElement()! })
    }
}

/// Request engine. Every read, write, approval and wait goes through it.
///
/// State is guarded by one serial queue, and the store is only touched on that queue. Callbacks
/// (`onUpdate` and `wait` completions) are collected while the queue is held and run after it is
/// released, so a callback may call back into the engine. Re-entrant calls from the store's own
/// callbacks run inline instead of deadlocking.
public final class Engine {
    internal let store: CalendarStore
    internal let persistence: Persistence
    internal let clock: () -> Date
    /// Tests make it shorter.
    internal var checkTime = Limits.checkTime
    internal var shortTime = Limits.shortTime
    private let clicks = NSLock()
    private var clicksWaiting = 0

    /// Backs the practice calendar; also part of `store`, which routes `practice:` IDs to it.
    private let practice: MemoryStore?

    private let queue = DispatchQueue(label: "com.alldeploy.calgate.engine")
    private let queueKey = DispatchSpecificKey<Void>()
    private var pendingActions: [() -> Void] = []
    /// The app is quitting (`close`).
    private var isClosed = false
    private var updateHandler: (() -> Void)?
    private var waiters: [String: [Waiter]] = [:]
    /// Final records whose save failed. They are served in place of the stored record and saved again on each
    /// later engine operation, until a save succeeds.
    private var unsavedFinals: [String: RequestRecord] = [:]

    private struct Waiter {
        let token: UUID
        /// The connection that waits, if any.
        let owner: ObjectIdentifier?
        let timer: DispatchSourceTimer
        let fallback: RequestRecord
        let completion: (RequestRecord) -> Void
    }

    private static let day: TimeInterval = 86_400

    /// Called after any change to requests, the change log or settings. Runs off the engine queue.
    public var onUpdate: (() -> Void)? {
        get { sync { updateHandler } }
        set { sync { updateHandler = newValue } }
    }

    public init(store: CalendarStore, persistence: Persistence, practice: MemoryStore? = nil, clock: @escaping () -> Date = { Date() }) {
        self.store = store
        self.practice = practice
        self.persistence = persistence
        self.clock = clock
        queue.setSpecific(key: queueKey, value: ())
        try? refreshCalendars()
        try? failInterruptedRequests()
    }

    // MARK: Queue plumbing

    private var isOnQueue: Bool {
        DispatchQueue.getSpecific(key: queueKey) != nil
    }

    /// Runs `body` on the engine queue and returns its result. Callbacks queued by `body` run after
    /// the queue is released, on the caller's thread.
    internal func sync<T>(_ body: () -> T) -> T {
        if isOnQueue {
            return body()
        }
        var actions: [() -> Void] = []
        let value = queue.sync { () -> T in
            let value = body()
            actions = pendingActions
            pendingActions = []
            return value
        }
        actions.forEach { $0() }
        return value
    }

    /// For something the user does and waits for, in one turn, so that nothing of an agent comes in between. Changes of
    /// agents that need no approval stop early meanwhile.
    func forUser<T>(_ body: () throws -> T) throws -> T {
        clicks.withLock { clicksWaiting += 1 }
        defer { clicks.withLock { clicksWaiting -= 1 } }
        return try sync { Result(catching: body) }.get()
    }

    internal func run<T>(_ body: () throws -> T) throws -> T {
        try sync {
            Result {
                try refuseWhenClosed()
                retryUnsavedFinals()
                return try body()
            }
        }.get()
    }

    /// Must be called on the engine queue.
    internal func refuseWhenClosed() throws {
        if isClosed { throw StoreError.backend("cal-gate is quitting") }
    }

    /// Must be called on the engine queue. Saves the final records that could not be saved before.
    private func retryUnsavedFinals() {
        for (id, record) in unsavedFinals {
            do {
                try persistence.upsert(record)
                unsavedFinals[id] = nil
                notifyUpdate()
            } catch {
                continue
            }
        }
    }

    /// Must be called on the engine queue.
    internal func notifyUpdate() {
        if let handler = updateHandler {
            pendingActions.append(handler)
        }
    }

    /// Must be called on the engine queue. Persists a request and resolves any waiters on it once it has
    /// reached a final state (`applying` is not final).
    internal func save(_ record: RequestRecord) throws {
        try persistence.upsert(record)
        if record.state != .pending && record.state != .applying {
            resolveWaiters(record)
        }
        notifyUpdate()
    }

    /// Saves the final state of a request whose operations have already run. A failed save is retried once.
    /// If it still fails, the operations did run, so the computed state is kept: waiters and the caller get the
    /// record with a `notice` telling them to check the items, so `status --wait` does not return a stale
    /// `applying` and nobody resubmits the request. Crash recovery later reads the same state from the log.
    private func saveFinal(_ record: RequestRecord) -> RequestRecord {
        do {
            try save(record)
            return record
        } catch {
            do {
                try save(record)
                return record
            } catch {
                var noticed = record
                noticed.notice = record.state == .applied
                    ? "applied, but cal-gate could not save the request record; check the items before retrying"
                    : "partly applied, but cal-gate could not save the request record; check the items before retrying"
                unsavedFinals[record.id] = noticed
                resolveWaiters(noticed)
                notifyUpdate()
                return noticed
            }
        }
    }

    private func resolveWaiters(_ record: RequestRecord) {
        guard let list = waiters.removeValue(forKey: record.id) else { return }
        for waiter in list {
            waiter.timer.cancel()
            deliverToWaiter(waiter.completion, record)
        }
    }

    /// Waiter callbacks run on a background queue, never on the caller's thread: the caller may be the
    /// app's main thread, and a reply to a slow agent connection must not hold it up.
    private func deliverToWaiter(_ completion: @escaping (RequestRecord) -> Void, _ record: RequestRecord) {
        pendingActions.append {
            DispatchQueue.global().async { completion(record) }
        }
    }

    /// Requests left in `applying` by an interrupted run (crash or quit mid-apply) are classified from the
    /// change log. A completed entry means the item changed. An incomplete entry means the change may or may
    /// not have happened, so the item must be checked and the entry is kept. No entry means it was not applied.
    private func failInterruptedRequests() throws {
        for var record in try persistence.requests(states: [.applying], limit: Int.max) {
            let entries = try persistence.log(since: .distantPast).filter {
                $0.requestId == record.id && $0.action != "undo"
            }
            let skipped = Set(record.skipped)
            let unreadable = try persistence.hasDamagedLog()
            let results = record.operations.indices.map { index -> OperationResult in
                if skipped.contains(index) {
                    return OperationResult(index: index, ok: false, error: "skipped")
                }
                guard let entry = entries.first(where: { $0.batchIndex == index }) else {
                    return OperationResult(index: index, ok: false, error: unreadable ? OperationResult.interrupted : "not applied")
                }
                guard entry.completed else {
                    return OperationResult(index: index, ok: false, error: OperationResult.interrupted, logEntryId: entry.id)
                }
                let snapshot = entry.after ?? entry.before
                return OperationResult(
                    index: index, ok: true, itemId: snapshot.map(Engine.itemId), logEntryId: entry.id,
                    edited: entry.proposed != nil)
            }
            record.results = results
            record.state = Engine.outcomeState(results, skipped: skipped)
            try persistence.upsert(record)
        }
    }

    static func itemId(_ snapshot: ItemSnapshot) -> String {
        switch snapshot {
        case let .event(event): return event.id
        case let .reminder(reminder): return reminder.id
        }
    }

    /// Must be called on the engine queue. Timer callbacks cannot rely on `sync`, so they hand their
    /// callbacks to a global queue instead.
    private func deliverOffQueue() {
        let actions = pendingActions
        pendingActions = []
        guard !actions.isEmpty else { return }
        DispatchQueue.global().async {
            actions.forEach { $0() }
        }
    }

    /// Calls `done` once every change that was started or queued before has finished.
    public func finishWork(_ done: @escaping () -> Void) { queue.async(execute: done) }

    /// Like `finishWork`, but nothing that comes later is started: the app quits after `done`, and a change could be cut off.
    public func close(_ done: @escaping () -> Void) {
        queue.async { [self] in
            isClosed = true
            done()
        }
    }

    // MARK: Calendars and settings

    /// Calendars an agent can see (any level above hidden).
    public func visibleCalendars() -> [CalendarInfo] {
        sync {
            let policy = currentPolicy()
            return store.calendars().filter { policy.effectiveLevel($0) != .hidden }
        }
    }

    /// Every calendar and list with its effective level, hidden ones included.
    public func calendarLevels() -> [CalendarLevel] {
        sync {
            let policy = currentPolicy()
            return store.calendars().map { CalendarLevel(calendar: $0, level: policy.effectiveLevel($0)) }
        }
    }

    public func settings() -> Settings {
        sync { (try? persistence.loadSettings()) ?? Settings() }
    }

    public func setLevel(_ level: AccessLevel, for calendarId: String) throws {
        try run {
            var settings = try persistence.loadSettings()
            settings.levels[calendarId] = level
            if !settings.knownCalendars.contains(calendarId) {
                settings.knownCalendars.append(calendarId)
            }
            try persistence.save(settings)
            notifyUpdate()
        }
    }

    public func updateSettings(_ settings: Settings) throws {
        try run {
            // Settings that cannot be read are never replaced.
            _ = try persistence.loadSettings()
            try persistence.save(settings)
            notifyUpdate()
        }
    }

    /// Changes only the fields named in `patch`, read and written on the engine queue, so settings
    /// changed concurrently elsewhere are not overwritten.
    public func patchSettings(_ patch: SettingsPatch) throws -> Settings {
        try run {
            var settings = try persistence.loadSettings()
            if let days = patch.logRetentionDays { settings.logRetentionDays = days }
            if let seconds = patch.approvalWaitSeconds { settings.approvalWaitSeconds = seconds }
            if let hours = patch.pendingExpiryHours { settings.pendingExpiryHours = hours }
            try persistence.save(settings)
            notifyUpdate()
            return settings
        }
    }

    /// Records calendars the store reports that Settings has not seen yet. They start hidden.
    public func refreshCalendars() throws {
        try run {
            var settings = try persistence.loadSettings()
            let added = store.calendars().map(\.id).filter { !settings.knownCalendars.contains($0) }
            guard !added.isEmpty else { return }
            settings.knownCalendars += added
            try persistence.save(settings)
            notifyUpdate()
        }
    }

    // MARK: Practice calendar

    /// Turns the practice calendar on or off. It lives in memory only, needs approval for every change and is
    /// emptied when it is turned off, so agents and people can try cal-gate without touching a real calendar.
    /// Requests still waiting for it are cancelled when it goes away.
    public func setPractice(_ on: Bool) throws {
        try run {
            guard let practice else { throw EngineError.notFound("practice calendar") }
            if on {
                guard practice.calendars().isEmpty else { return }
                practice.reset(calendars: [PracticeCalendar.info])
                try setLevel(.writeWithApproval, for: PracticeCalendar.id)
            } else {
                let known = store.calendars().map(\.id) + currentPolicy().levels.keys
                for var record in try persistence.requests(states: [.pending], limit: Int.max)
                where record.operations.contains(where: { referencedCalendarIds($0, known, store).contains(PracticeCalendar.id) }) {
                    record.state = .cancelled
                    record.decidedAt = clock()
                    try save(record)
                }
                practice.reset(calendars: [])
            }
            notifyUpdate()
        }
    }

    /// Settings that cannot be read hide everything.
    internal func currentPolicy() -> Policy {
        Policy(levels: (try? persistence.loadSettings())?.levels ?? [:])
    }

    // MARK: Reads

    /// `tags`: only events with any of these tags (case-insensitive).
    public func events(from: Date, to: Date, calendarIds: [String]?, tags: [String]? = nil) throws -> EventList {
        let tags = Set((tags ?? []).map { $0.lowercased() })
        return try run {
            try readableEvents(from: from, to: to, calendarIds: calendarIds) { event, _ in
                tags.isEmpty || (event.tags ?? []).contains { tags.contains($0.lowercased()) }
            }
        }
    }

    public func event(id: String) throws -> EventSnapshot {
        try run {
            let item = try readable(id) { try store.event(id: id) }
            guard currentPolicy().canRead(item.calendarId) else { throw StoreError.notFound(id) }
            return item
        }
    }

    public func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        try run { try readableReminders(calendarIds: calendarIds, filter: filter) }
    }

    public func reminder(id: String) throws -> ReminderSnapshot {
        try run {
            let item = try readable(id) { try store.reminder(id: id) }
            guard currentPolicy().canRead(item.calendarId) else { throw StoreError.notFound(id) }
            return item
        }
    }

    /// Reads one item so that a hidden one and a missing one give the same error. An ID that names a hidden calendar
    /// is refused before its server is asked, so server errors tell nothing about it either.
    private func readable<T>(_ id: String, _ read: () throws -> T) throws -> T {
        let policy = currentPolicy(), calendars = store.calendars()
        if calendars.contains(where: { id.hasPrefix($0.id + ":") && policy.effectiveLevel($0) == .hidden }) { throw StoreError.notFound(id) }
        do { return try read() } catch { throw policy.mayExplain(error, of: id, calendars) ? error : StoreError.notFound(id) }
    }

    /// Case-insensitive substring search over titles, notes, locations and tags (reminders: titles and notes).
    public func search(text: String, from: Date, to: Date, includeReminders: Bool) throws -> SearchResult {
        try run {
            guard text.unicodeScalars.count <= Limits.searchText else {
                throw StoreError.invalid("the text to search for is longer than \(Limits.searchText) characters")
            }
            let search = TextSearch(text: text)
            let policy = currentPolicy()
            // Only one of the two may be open to agents.
            let onlyReminders = includeReminders && visibleIds(of: .event, policy: policy).isEmpty && !visibleIds(of: .reminder, policy: policy).isEmpty
            let found = try onlyReminders ? EventList(events: [], incomplete: missingCalendars()) : readableEvents(from: from, to: to, calendarIds: nil) {
                search.isIn([$0.title, $0.notes, $0.location] + ($0.tags ?? []), within: $1)
            }
            var reminders: [ReminderSnapshot] = [], incomplete = found.incomplete
            if includeReminders, !visibleIds(of: .reminder, policy: policy).isEmpty {
                let all = try readableReminders(calendarIds: nil, filter: .all), end = ContinuousClock.now + Limits.readTime
                for reminder in all {
                    guard let isFound = search.isIn([reminder.title, reminder.notes], within: ContinuousClock.now.duration(to: end)) else {
                        incomplete.append("The search took too long, so not all reminders were looked at. Search for a shorter text.")
                        break
                    }
                    if isFound { reminders.append(reminder) }
                }
            }
            if includeReminders, !store.canRead(.reminder) {
                incomplete.append("cal-gate has no permission to read reminders, so they are missing.")
            }
            return SearchResult(events: found.events, reminders: reminders, incomplete: incomplete)
        }
    }

    /// Change log entries at or after `date`, oldest first.
    public func log(since date: Date) throws -> [LogEntry] {
        try run { try persistence.log(since: date) }
    }

    private func readableEvents(from: Date, to: Date, calendarIds: [String]?, wanted: @escaping (EventSnapshot, Duration) -> Bool?) throws -> EventList {
        guard from <= to else { throw StoreError.invalid("the end of the range is before its start") }
        // An hour more, because the clock can change in between.
        guard to.timeIntervalSince(from) <= Double(Limits.readDays) * 86_400 + 3_600 else {
            throw StoreError.invalid("one read covers at most four years; ask for a shorter range")
        }
        let ids = try readableIds(.event, asked: calendarIds)
        var reading = EventReading(searching: wanted)
        try store.read(from: from, to: to, calendarIds: ids, into: &reading)
        let missing = calendarIds?.isEmpty != false ? missingCalendars() : []
        return EventList(events: reading.events.sorted { $0.start < $1.start }, incomplete: gaps(reading) + missing)
    }

    /// Calendars that are open to agents and cannot even be listed now. A read of all calendars does not know of them.
    private func missingCalendars() -> [String] {
        let known = Set(store.calendars().map(\.id))
        let gone = currentPolicy().levels.filter { $0.value != .hidden && !known.contains($0.key) }.map(\.key).sorted()
        let away = gone.filter(store.isAway)
        var missing: [String] = []
        if !away.isEmpty { missing.append(Engine.unread(away)) }
        if !store.canRead(.event), gone.contains(where: { !$0.hasPrefix("caldav:") }) {
            missing.append("cal-gate has no permission to read the calendars of this Mac, so their events are missing.")
        }
        return missing
    }

    private static func unread(_ names: [String]) -> String {
        "Not read, because the server did not answer or refused: " + names.joined(separator: ", ") + ". Its events are missing."
    }

    /// What a read left out, in words for agents.
    private func gaps(_ reading: EventReading) -> [String] {
        let titles = Dictionary(store.calendars().map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        func name(_ id: String) -> String { titles[id].map { "\"\(VisibleText.short($0))\" (\(id))" } ?? id }
        var gaps: [String] = []
        if reading.isCut {
            gaps.append("There are more events than fit in one answer, or reading them took too long. Some are missing, on any day of the range. Ask for a shorter range or fewer calendars.")
        }
        if !reading.unread.isEmpty { gaps.append(Engine.unread(reading.unread.map(name))) }
        for id in reading.partial { gaps.append("The server gave only a part of the events of \(name(id)). Ask for a shorter range.") }
        for (id, count) in reading.unreadable.sorted(by: { $0.key < $1.key }) {
            gaps.append("cal-gate cannot read \(count == 1 ? "1 event" : "\(count) events") of \(name(id)), so \(count == 1 ? "it is" : "they are") missing or shown with a wrong time.")
        }
        for (id, count) in reading.unclear.sorted(by: { $0.key < $1.key }) {
            gaps.append("\(count == 1 ? "1 event" : "\(count) events") of \(name(id)) \(count == 1 ? "repeats" : "repeat") in a way that cal-gate cannot work out, "
                + "so dates can be missing or wrong.")
        }
        return gaps
    }

    private func readableReminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        try store.reminders(calendarIds: readableIds(.reminder, asked: calendarIds), filter: filter)
    }

    /// The calendars to read. Never empty: "no events" would tell an agent that the user is free.
    private func readableIds(_ kind: ItemKind, asked: [String]?) throws -> [String] {
        let visible = visibleIds(of: kind, policy: currentPolicy())
        if let asked {
            // The same answer for a hidden calendar and one that does not exist.
            if let missing = asked.first(where: { !visible.contains($0) }) { throw StoreError.notFound(missing) }
            // Never the caller's list: an ID repeated in it would be read from the server again each time.
            if !asked.isEmpty { return visible.filter(Set(asked).contains) }
        }
        guard visible.isEmpty else { return visible }
        let what = kind == .event ? "calendar" : "reminder list"
        throw WireError(code: "unavailable", message: store.canRead(kind)
            ? "no \(what) is open to agents right now; the user can choose access in cal-gate"
            : "cal-gate has no permission to read \(what)s; the user can allow it in System Settings > Privacy & Security")
    }

    /// IDs of visible calendars of one kind. The store rejects calendars of the other kind in a query.
    private func visibleIds(of kind: ItemKind, policy: Policy) -> [String] {
        store.calendars().filter { $0.kind == kind && policy.effectiveLevel($0) != .hidden }.map(\.id)
    }

    // MARK: Requests

    /// Evaluates a batch. Refused batches are not stored; allowed batches apply at once; batches that
    /// need approval are stored as pending.
    public func submit(_ operations: [Operation], agent: AgentIdentity) throws -> SubmitOutcome {
        try run {
            guard !operations.isEmpty else {
                return try refuse(operations, agent: agent, code: "empty_request", message: "no operations")
            }
            if let problem = Limits.problem(operations) {
                return try refuse([], agent: agent, code: "too_large", message: problem)
            }
            // What is applied, or shown to the user, is compared with what was read here, so it is what was checked.
            let policy = currentPolicy()
            let reads = CheckReads(store.checkReader(), limit: checkTime)
            let decision = policy.evaluate(batch: operations, store: reads).decision
            let asked = operations
            var targets: [ItemSnapshot?] = [], operations = asked
            if case .refuse = decision {} else {
                targets = asked.map { targetItem($0, reads) }
                operations = zip(asked, targets).map { withTimes($0, $1, reads) }
            }
            let problem = targets.isEmpty ? nil : zip(operations, targets).lazy.compactMap { self.repeatProblem($0, $1, reads) }.first
            if reads.isOutOfTime {
                return try refuse(asked, agent: agent, code: "unavailable", message: "reading these items took too long, so nothing was changed; "
                    + "try again later\(asked.count > 1 ? ", or send fewer changes in one request" : "")")
            }
            if let problem { return try refuse(asked, agent: agent, code: "invalid_field", message: problem) }
            switch decision {
            case let .refuse(code, message):
                return try refuse(asked, agent: agent, code: code, message: message)

            case .allow:
                var record = RequestRecord(
                    id: Identifiers.random(prefix: "r_"), created: clock(), agent: agent, operations: operations)
                // Saved as `applying` before anything changes, like an approval, so an interrupted run is recovered.
                record.state = .applying
                record.itemCalendars = targets.compactMap { $0?.calendarId }
                try save(record)
                let results = applyOperations(record, operations: operations, skipped: [], approvedBy: nil, expected: targets)
                record.results = results
                record.state = Engine.outcomeState(results, skipped: [])
                return .applied(saveFinal(record))

            case let .needsApproval(reasons):
                try sweepExpired()
                let waiting = try persistence.size(of: .pending)
                guard waiting.count < Limits.pending, waiting.bytes < Limits.pendingBytes else {
                    return try refuse([], agent: agent, code: "too_many_requests",
                                      message: waiting.count < Limits.pending ? "the requests that are waiting for the user are too large together"
                                          : "\(Limits.pending) requests are already waiting for the user")
                }
                var record = RequestRecord(
                    id: Identifiers.random(prefix: "r_"), created: clock(), agent: agent,
                    operations: operations, reasons: reasons)
                record.localItems = Engine.localItems(targets)
                record.itemCalendars = targets.compactMap { $0?.calendarId }
                record.movedRepeats = operations.indices.filter { Engine.repeats(asked[$0]) == nil && Engine.repeats(operations[$0]) != nil }
                for index in operations.indices {
                    guard case let .event(item)? = targets[index], Policy.takesDatesAlong(operations[index], item), let key = reads.changedKeys[item.id] else { continue }
                    record.note(.init(key: key), at: index)
                }
                try save(record)
                return .pending(record)
            }
        }
    }

    private func refuse(_ operations: [Operation], agent: AgentIdentity, code: String, message: String) throws -> SubmitOutcome {
        let record = RequestRecord(
            id: Identifiers.random(prefix: "r_"), created: clock(), agent: agent, operations: operations,
            state: .refused, refusalCode: code, refusalMessage: message)
        try save(record)
        try persistence.keepNewestRequests(Limits.finishedKept, state: .refused)
        return .refused(code: code, message: message, request: record)
    }

    /// Applies a pending request. `editedOperations` replaces the agent's operations (same count);
    /// `skip` lists indexes the user declines. Access levels are not checked again, except for calendars hidden since.
    ///
    /// `shown` has the item each operation changes, by index, as the user saw it. When any of them is missing or
    /// different now, nothing is applied: the agent, or anyone else, could have changed it after the user looked.
    /// `zone` is the time zone the dates were shown in; in another one, the same moments are other days and hours.
    /// `asked` is the request as the user saw it, before edits, and `reasons` what it said to look at. The app always passes
    /// all four; nil skips the check.
    public func approve(id: String, by: String, editedOperations: [Operation]? = nil, skip: [Int] = [],
                        shown: [Int: ItemSnapshot]? = nil, zone: String? = nil, asked: [Operation]? = nil, reasons: [String]? = nil) throws -> RequestRecord {
        try run {
            var record = try pendingRecord(id)
            if let zone, zone != TimeZone.current.identifier { throw EngineError.changedSinceShown(Array(record.operations.indices)) }
            if let reasons, reasons != record.reasons { throw EngineError.changedSinceShown(Array(record.operations.indices)) }
            if let asked, asked != record.operations { throw EngineError.changedSinceShown(Array(record.operations.indices)) }
            let given = editedOperations ?? record.operations
            let reads = CheckReads(store.checkReader(), limit: nil)
            let final = given.map { withTimes($0, targetItem($0, reads), reads) }
            guard final.count == record.operations.count else {
                throw EngineError.invalidEdit("expected \(record.operations.count) operations, got \(final.count)")
            }
            guard skip.allSatisfy({ final.indices.contains($0) }) else {
                throw EngineError.invalidEdit("skip index out of range")
            }
            let skipped = Set(skip)
            if let problem = hiddenSince(final.indices.filter { !skipped.contains($0) }.map { final[$0] }, reads) { throw EngineError.invalidEdit(problem) }
            if let shown {
                let changed = final.indices.filter { index in
                    guard !skipped.contains(index), let now = targetItem(final[index], reads) else {
                        return !skipped.contains(index) && final[index].itemId != nil
                    }
                    return shown[index].map { !sameWritableState($0, now) || Engine.hasNewGuests(now, since: $0) } ?? true
                }
                guard changed.isEmpty else { throw EngineError.changedSinceShown(changed) }
                try completeAgain(&record, skipped, reads)
                // The repeat that would be saved is always one the user saw.
                if final.indices.contains(where: { !skipped.contains($0) && Engine.repeats(final[$0]) != Engine.repeats(given[$0]) }) {
                    throw EngineError.invalidEdit(Engine.staleRepeatProblem)
                }
            }
            let moved = Set(record.movedRepeats ?? [])
            let calendars = Set(store.calendars().map(\.id))
            for index in final.indices where !skipped.contains(index) {
                if let target = final[index].targetCalendarId, !calendars.contains(target) {
                    throw EngineError.invalidEdit("the calendar is not available right now; try again when its account is connected")
                }
                if let problem = try Engine.timeProblem(final[index], targetItem(final[index], reads))
                    ?? repeatProblem(final[index], targetItem(final[index], reads), reads)
                    ?? staleRepeat(given[index], asked: record.operations[index], moved: moved.contains(index), targetItem(final[index], reads), reads)
                    ?? seriesProblem(final[index], reads) { throw EngineError.invalidEdit(problem) }
            }
            let kept = final.indices.filter { !skipped.contains($0) }.map { final[$0] }
            if let problem = Policy.batchProblem(kept, try Policy.events(of: kept, reads)) {
                throw EngineError.invalidEdit(problem)
            }
            let dates = try datesTakenAlong(&record, final, skipped, isShown: shown != nil, reads)
            // Persist `applying` first, so a failed save after the operations ran cannot leave the request
            // pending: a second approve would apply the operations again. `skipped` is saved with it, so crash
            // recovery reports those items as skipped.
            // So do the user's own changes and name.
            record.state = .applying
            record.skipped = skipped.sorted()
            record.finalOperations = final != record.operations ? final : nil
            record.decidedBy = by
            record.decidedAt = clock()
            try save(record)
            let results = applyOperations(record, operations: final, skipped: skipped, approvedBy: by,
                                          expected: final.indices.map { skipped.contains($0) ? nil : shown?[$0] ?? targetItem(final[$0], reads) }, dates: dates)

            record.results = results
            record.state = Engine.outcomeState(results, skipped: skipped)
            return saveFinal(record)
        }
    }

    /// Why operations are not applied when one of their calendars is hidden from agents by now, or nil. The window can still
    /// have the item on screen, and the agent would get to know what became of it.
    private func hiddenSince(_ operations: [Operation], _ reads: ItemReader) -> String? {
        let policy = currentPolicy(), calendars = store.calendars(), known = calendars.map(\.id) + policy.levels.keys
        for id in operations.lazy.flatMap({ self.referencedCalendarIds($0, known, reads) }).compactMap({ $0 }) where !policy.canRead(id) {
            let name = calendars.first { $0.id == id }.map { "\"\(VisibleText.short($0.title))\"" } ?? "a calendar of this request"
            return "\(name) is hidden from agents now, so nothing was applied; deny the request, or let agents see the calendar again"
        }
        return nil
    }

    /// An item can become another one while its request waits, and completing the request then says something else, such
    /// as another repeat. That was not on screen, so the request is kept as it is now and the user looks at it first.
    private func completeAgain(_ record: inout RequestRecord, _ skipped: Set<Int>, _ reads: ItemReader) throws {
        let old = record.operations
        var moved = Set(record.movedRepeats ?? []), local = Set(record.localItems ?? []), changed: [Int] = []
        for index in old.indices where !skipped.contains(index) {
            let target = targetItem(old[index], reads)
            let new = withTimes(moved.contains(index) ? Engine.withoutRepeat(old[index]) : old[index], target, reads)
            guard new != old[index] else { continue }
            changed.append(index)
            record.operations[index] = new
            if Engine.repeats(new) == nil { moved.remove(index) } else if Engine.repeats(old[index]) == nil { moved.insert(index) }
            if target.map(ZoneChange.isLocal) == true { local.insert(index) } else { local.remove(index) }
        }
        guard !changed.isEmpty else { return }
        record.movedRepeats = moved.sorted()
        record.localItems = local.sorted()
        try save(record)
        throw EngineError.changedSinceShown(changed)
    }

    /// The dates of each series that `operations` change as a whole, by series, which must still be the same when it is written.
    /// The window shows one date of a series, so when others were changed on their own since the request was checked, its reasons
    /// name them and the user looks at it again.
    private func datesTakenAlong(_ record: inout RequestRecord, _ operations: [Operation], _ skipped: Set<Int>, isShown: Bool,
                                 _ reads: ItemReader) throws -> [String: [EventSnapshot]] {
        var dates: [String: [EventSnapshot]] = [:], changed: [Int] = []
        for index in operations.indices where !skipped.contains(index) {
            guard case let .event(item)? = targetItem(operations[index], reads), Policy.takesDatesAlong(operations[index], item) else { continue }
            let all: [EventSnapshot]
            do { all = try store.seriesDates(id: item.seriesId) } catch StoreError.notFound { continue }
            dates[item.seriesId] = all
            // Without the series, and without the date the window shows.
            let own = all.filter { $0.id != $0.seriesId && $0.id != item.id }
            let key = own.isEmpty ? nil : EventSnapshot.datesKey(own), old = record.changedDates?[index]
            guard key != old?.key else { continue }
            changed.append(index)
            if let reason = old?.reason, let place = record.reasons.firstIndex(of: reason) { record.reasons.remove(at: place) }
            let reason = own.isEmpty ? nil : "dates of \"\(VisibleText.short(item.title))\" were changed on their own: "
                + describeDates(own.sorted { $0.start < $1.start }) + Policy.invites(in: own)
            if let reason { record.reasons.append(reason) }
            record.note(.init(key: key, reason: reason), at: index)
        }
        guard isShown, !changed.isEmpty else { return dates }
        try save(record)
        throw EngineError.changedSinceShown(changed)
    }

    /// A failed read refuses the request: nothing is applied without this check.
    private func seriesProblem(_ operation: Operation, _ reads: ItemReader) throws -> String? {
        switch operation {
        case let .editEvent(id, _, _), let .deleteEvent(id, _), let .moveEvent(id, _, _):
            let item: EventSnapshot
            // A deleted event fails on its own when the operation is applied.
            do { item = try reads.event(id: id) } catch StoreError.notFound { return nil }
            return try Policy.seriesProblem(operation, item, reads)
        default: return nil
        }
    }

    /// Makes the times of an operation complete, so the user sees them and every calendar does the same:
    /// - an event keeps its length when only its start changes;
    /// - an all-day event runs from the start of its first day to the last second of the day its end falls on, and has
    ///   no time zone; switching all-day on or off writes both times;
    /// - a repeat that ends on a day includes that day;
    /// - a series that starts at another time takes the weekdays and the end of its repeat along;
    /// - switching all-day off gives the event this Mac's time zone.
    private func withTimes(_ operation: Operation, _ target: ItemSnapshot?, _ reads: ItemReader) -> Operation {
        let calendar = Calendar.current
        func wholeDays(_ fields: inout EventFields) {
            fields.start = fields.start.map(calendar.startOfDay)
            fields.end = fields.end.map(calendar.endOfDay)
            fields.timeZone = nil
        }
        func lastDay(_ recurrence: inout Recurrence?) {
            if let end = recurrence?.end, end == calendar.startOfDay(for: end) { recurrence?.end = calendar.endOfDay(end) }
        }
        switch operation {
        case .createEvent(var fields):
            if fields.allDay == true { wholeDays(&fields) }
            lastDay(&fields.recurrence)
            return .createEvent(fields)
        case .editEvent(let id, var fields, let span):
            guard case let .event(item)? = target else {
                lastDay(&fields.recurrence)
                return .editEvent(id: id, fields, span: span)
            }
            let allDay = fields.allDay ?? item.allDay
            lastDay(&fields.recurrence)
            // A timed event until midnight does not reach into the next day.
            let itemEnd = allDay && !item.allDay && item.end > item.start ? item.end.addingTimeInterval(-1) : item.end
            if let start = fields.start, fields.end == nil {
                fields.end = allDay ? calendar.date(byAdding: .day, value: calendar.days(from: item.start, to: itemEnd), to: start)
                    : start.addingTimeInterval(item.end.timeIntervalSince(item.start))
            }
            if allDay != item.allDay {
                fields.start = fields.start ?? item.start
                fields.end = fields.end ?? itemEnd
                if !allDay { fields.timeZone = fields.timeZone ?? TimeZone.current.identifier }
            }
            if allDay {
                wholeDays(&fields)
                // Says that these dates are days, also when the event was all-day before.
                if fields.start != nil || fields.end != nil || fields.recurrence?.end != nil { fields.allDay = true }
            } else if !item.allDay {
                fields.allDay = nil
            }
            if span == .future, case let .moved(repeats) = repeatShift(item, fields, reads) { fields.recurrence = repeats }
            return .editEvent(id: id, fields, span: span)
        case .createReminder(var fields):
            lastDay(&fields.recurrence)
            return .createReminder(fields)
        case .editReminder(let id, var fields):
            lastDay(&fields.recurrence)
            return .editReminder(id: id, fields)
        default: return operation
        }
    }

    private static func repeats(_ operation: Operation) -> Recurrence? {
        if case let .editEvent(_, fields, _) = operation { return fields.recurrence }
        return nil
    }

    private static func withoutRepeat(_ operation: Operation) -> Operation {
        guard case .editEvent(let id, var fields, let span) = operation else { return operation }
        fields.recurrence = nil
        return .editEvent(id: id, fields, span: span)
    }

    /// The items of a batch that count in days or in local time, so their dates change zone with the Mac.
    private static func localItems(_ targets: [ItemSnapshot?]) -> [Int] {
        targets.indices.filter { targets[$0].map(ZoneChange.isLocal) ?? false }
    }

    /// A repeat without a single occurrence, or a series whose repeat cannot follow its new start.
    private func repeatProblem(_ operation: Operation, _ target: ItemSnapshot?, _ reads: ItemReader) -> String? {
        if let end = Engine.repeatEnd(operation), let start = Engine.start(operation, target), end < start { return "the repeat ends before the start" }
        guard case let .editEvent(_, fields, .future) = operation, case let .event(item)? = target else { return nil }
        return repeatShift(item, fields, reads) == .impossible ? RepeatShift.problem : nil
    }

    private static func repeatEnd(_ operation: Operation) -> Date? {
        switch operation {
        case let .createEvent(fields), let .editEvent(_, fields, _): return fields.recurrence?.end
        case let .createReminder(fields), let .editReminder(_, fields): return fields.recurrence?.end
        default: return nil
        }
    }

    /// When the item starts once the operation is applied. A reminder repeats from the day it is due.
    private static func start(_ operation: Operation, _ target: ItemSnapshot?) -> Date? {
        switch (operation, target) {
        case let (.createEvent(fields), _): return fields.start
        case let (.editEvent(_, fields, _), .event(item)?): return fields.start ?? item.start
        case let (.createReminder(fields), _): return fields.due?.date
        case let (.editReminder(_, fields), .reminder(item)?): return (fields.due ?? item.due)?.date
        default: return nil
        }
    }

    /// How often a series still repeats is known only from its first occurrence on: later, some may have been deleted.
    private func repeatShift(_ item: EventSnapshot, _ fields: EventFields, _ reads: ItemReader) -> RepeatShift {
        let shift = RepeatShift(item, fields)
        guard case let .moved(repeats) = shift, repeats.count != nil else { return shift }
        guard let first = try? reads.event(id: item.seriesId), first.start == item.start else { return .impossible }
        return shift
    }

    private static let staleRepeatProblem = "the repeat does not fit the new start; change the start again"

    /// The user changed the times, but the repeat still belongs to the times the agent asked for.
    private func staleRepeat(_ given: Operation, asked: Operation, moved: Bool, _ target: ItemSnapshot?, _ reads: ItemReader) -> String? {
        guard given != asked, case let .editEvent(_, fields, .future) = given, case let .editEvent(_, old, _) = asked,
              case let .event(item)? = target else { return nil }
        if fields.keepsRepeat(of: item, after: old, moved: moved) { return Engine.staleRepeatProblem }
        var times = fields
        times.recurrence = nil
        return fields.recurrence != old.recurrence && repeatShift(item, times, reads) == .impossible ? RepeatShift.problem : nil
    }

    /// An end before the start, found before anything is applied, so the user can correct it.
    private static func timeProblem(_ operation: Operation, _ target: ItemSnapshot?) -> String? {
        var item: EventSnapshot?
        if case let .event(event)? = target { item = event }
        switch operation {
        case let .createEvent(fields), let .editEvent(_, fields, _):
            guard fields.start != nil || fields.end != nil, let start = fields.start ?? item?.start, let end = fields.end ?? item?.end
            else { return nil }
            return end < start ? "the end is before the start" : nil
        default: return nil
        }
    }

    /// The item an operation changes, as it is now; nil when it creates one or the item is gone.
    private func targetItem(_ operation: Operation, _ reads: ItemReader) -> ItemSnapshot? {
        switch operation {
        case .createEvent, .createReminder: return nil
        case let .editEvent(id, _, _), let .deleteEvent(id, _), let .moveEvent(id, _, _):
            return (try? reads.event(id: id)).map { .event($0) }
        case let .editReminder(id, _), let .deleteReminder(id), let .setReminderCompleted(id, _):
            return (try? reads.reminder(id: id)).map { .reminder($0) }
        }
    }

    public func deny(id: String, by: String, reason: String?) throws -> RequestRecord {
        try run {
            var record = try pendingRecord(id)
            record.state = .denied
            record.decidedBy = by
            record.decidedAt = clock()
            record.denyReason = reason
            try save(record)
            return record
        }
    }

    public func cancel(id: String) throws -> RequestRecord {
        try run {
            var record = try pendingRecord(id)
            record.state = .cancelled
            record.decidedAt = clock()
            try save(record)
            // The agent decides how many it sends and cancels.
            try persistence.keepNewestRequests(Limits.finishedKept, state: .cancelled)
            return record
        }
    }

    public func request(id: String) throws -> RequestRecord {
        try run {
            try sweepExpired()
            return try loadRecord(id)
        }
    }

    /// False when an operation of `record` touches a calendar that is hidden for agents now, or one nobody ever chose a
    /// level for. Agents must not see such requests, so `pending` and `status` leave them out. A calendar that is away,
    /// because its server has not answered yet, keeps the level it was given.
    ///
    /// A refused request that names an item which cannot be found counts as hidden too: otherwise the answer would tell
    /// whether the item exists in a hidden calendar.
    public func agentVisible(_ record: RequestRecord) -> Bool {
        sync {
            let policy = currentPolicy()
            let calendars = store.calendars()
            func isVisible(_ id: String?) -> Bool {
                guard let id else { return record.state != .refused }
                guard let calendar = calendars.first(where: { $0.id == id }) else { return (policy.levels[id] ?? .hidden) != .hidden }
                return policy.effectiveLevel(calendar) != .hidden
            }
            // One by one and with a time limit, like the check of a request: the user waits for these reads too.
            let reads = CheckReads(store.checkReader(), limit: checkTime), known = calendars.map(\.id) + policy.levels.keys
            return (record.itemCalendars ?? []).allSatisfy(isVisible)
                && record.operations.allSatisfy { referencedCalendarIds($0, known, reads).allSatisfy(isVisible) && !reads.isOutOfTime }
        }
    }

    /// Calendars or lists an operation touches: the one it targets now, and any it moves to or creates in.
    /// Nil stands for an item that cannot be found.
    private func referencedCalendarIds(_ operation: Operation, _ known: [String], _ reads: ItemReader) -> [String?] {
        func current(_ id: String) -> [String?] {
            // CalDAV and practice IDs start with their calendar's ID, which saves asking a server.
            if let calendar = known.first(where: { id.hasPrefix($0 + ":") }) { return [calendar] }
            do { return [try reads.event(id: id).calendarId] } catch let StoreError.indistinct(_, calendarId) { return [calendarId] } catch {}
            if let reminder = try? reads.reminder(id: id) { return [reminder.calendarId] }
            return [nil]
        }
        switch operation {
        case let .createEvent(fields): return fields.calendarId.map { [$0] } ?? []
        case let .createReminder(fields): return fields.calendarId.map { [$0] } ?? []
        case let .editEvent(id, fields, _): return current(id) + (fields.calendarId.map { [$0] } ?? [])
        case let .editReminder(id, fields): return current(id) + (fields.calendarId.map { [$0] } ?? [])
        case let .moveEvent(id, toCalendar, _): return current(id) + [toCalendar]
        case let .deleteEvent(id, _), let .deleteReminder(id), let .setReminderCompleted(id, _): return current(id)
        }
    }

    public func pending() throws -> [RequestRecord] {
        try run {
            try sweepExpired()
            return try persistence.requests(states: [.pending], limit: Int.max)
        }
    }

    /// The newest requests that are not waiting. Refused and cancelled ones, which an agent makes without the user, have
    /// their own limit of a quarter as many, so that they cannot push out what the user decided.
    public func history(limit: Int) throws -> [RequestRecord] {
        try run {
            try sweepExpired()
            // Records whose final save failed are served from memory, as in `request(id:)`.
            let unasked: [RequestState] = [.refused, .cancelled]
            let decided = RequestState.allCases.filter { $0 != .pending && !unasked.contains($0) }
            return try (persistence.requests(states: decided, limit: limit) + persistence.requests(states: unasked, limit: max(1, limit / 4)))
                .sorted { $0.created > $1.created }.map { unsavedFinals[$0.id] ?? $0 }
        }
    }

    /// Calls `completion` exactly once: with the resolved record when the request leaves `pending`, or
    /// with the still pending record after `timeout` seconds. Throws if the request does not exist.
    /// An `owner` (a connection) with `Limits.waits` waits gets the pending record at once, as if the time were up, and
    /// `dropWaits` ends its waits without an answer.
    public func wait(id: String, timeout: TimeInterval, owner: AnyObject? = nil, completion: @escaping (RequestRecord) -> Void) throws {
        try run {
            try sweepExpired()
            let record = try loadRecord(id)
            let owner = owner.map(ObjectIdentifier.init)
            let full = owner != nil && waiters.values.joined().filter { $0.owner == owner }.count >= Limits.waits
            guard record.state == .pending, !full else {
                deliverToWaiter(completion, record)
                return
            }
            let token = UUID()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                self?.timeOut(id: id, token: token)
                self?.deliverOffQueue()
            }
            timer.schedule(deadline: .now() + timeout)
            // One copy of the request serves all its waits: it can be 300 KB.
            let fallback = waiters[id]?.first?.fallback ?? record
            waiters[id, default: []].append(Waiter(token: token, owner: owner, timer: timer, fallback: fallback, completion: completion))
            timer.resume()
        }
    }

    /// Forgets the waits of a connection that has ended. Returns at once, also while a change is being made.
    func dropWaits(of owner: AnyObject) {
        let owner = ObjectIdentifier(owner)
        queue.async { [self] in
            for (id, list) in waiters {
                let left = list.filter { $0.owner != owner }
                list.filter { $0.owner == owner }.forEach { $0.timer.cancel() }
                waiters[id] = left.isEmpty ? nil : left
            }
        }
    }

    /// How many waits there are, for tests.
    var waitCount: Int { sync { waiters.values.joined().count } }

    /// Marks overdue pending requests expired and prunes log entries and finished requests past retention.
    public func expireAndPrune() throws {
        try run {
            try sweepExpired()
            let settings = try persistence.loadSettings()
            let cutoff = clock().addingTimeInterval(-Double(settings.logRetentionDays) * Engine.day)
            if try persistence.prune(before: cutoff) + persistence.pruneRequests(before: cutoff) > 0 { notifyUpdate() }
        }
    }

    // MARK: Helpers (on the engine queue)

    private func timeOut(id: String, token: UUID) {
        guard var list = waiters[id], let index = list.firstIndex(where: { $0.token == token }) else { return }
        let waiter = list.remove(at: index)
        waiter.timer.cancel()
        waiters[id] = list.isEmpty ? nil : list
        let current = (try? currentRecord(id)) ?? waiter.fallback
        deliverToWaiter(waiter.completion, current)
    }

    /// The record served for `id`: an unsaved final record in memory takes precedence over the stored one.
    private func currentRecord(_ id: String) throws -> RequestRecord? {
        if let unsaved = unsavedFinals[id] {
            return unsaved
        }
        return try persistence.request(id)
    }

    private func loadRecord(_ id: String) throws -> RequestRecord {
        guard let record = try currentRecord(id) else {
            throw EngineError.notFound(id)
        }
        return record
    }

    /// Loads a request that must still be pending. Expires it first when it is overdue.
    private func pendingRecord(_ id: String) throws -> RequestRecord {
        try sweepExpired()
        let record = try loadRecord(id)
        guard record.state == .pending else {
            throw EngineError.notPending(record.state)
        }
        return record
    }

    @discardableResult
    private func sweepExpired() throws -> Bool {
        let settings = try persistence.loadSettings()
        let cutoff = clock().addingTimeInterval(-Double(settings.pendingExpiryHours) * 3600)
        var changed = false
        for var record in try persistence.requests(states: [.pending], limit: Int.max, createdBefore: cutoff) {
            record.state = .expired
            try save(record)
            changed = true
        }
        return changed
    }

    /// Performs each item in order. Items succeed or fail on their own; skipped items are not attempted.
    private func applyOperations(
        _ record: RequestRecord, operations: [Operation], skipped: Set<Int>, approvedBy: String?, expected targets: [ItemSnapshot?],
        dates noted: [String: [EventSnapshot]] = [:]
    ) -> [OperationResult] {
        var results: [OperationResult] = []
        // What was checked and shown: an earlier operation can make the same ID name something else.
        var expected = targets, dates = noted
        var changedSeries: Set<String> = []
        let begin = ContinuousClock.now
        for (index, operation) in operations.enumerated() {
            if skipped.contains(index) {
                results.append(OperationResult(index: index, ok: false, error: "skipped"))
                continue
            }
            // Nobody waits for these, but they hold up the user.
            if approvedBy == nil, index > 0, .now >= begin + (clicks.withLock { clicksWaiting > 0 } ? shortTime : checkTime) {
                results.append(OperationResult(index: index, ok: false, error: "not applied: the changes before it took too long; send it again in a new request"))
                continue
            }
            let original = record.operations[index]
            var ignoresCount = false
            var along: [EventSnapshot]?
            if case let .event(event)? = expected[index] {
                ignoresCount = changedSeries.contains(event.seriesId)
                if Policy.takesDatesAlong(operation, event) { along = dates[event.seriesId] }
            }
            let result = applyOne(operation, index: index, record: record, original: original, approvedBy: approvedBy,
                                  expected: expected[index], ignoresCount: ignoresCount, dates: along)
            results.append(result)
            guard result.ok, let changed = expected[index]?.id else { continue }
            // Somebody can change the item again right after that. Then what comes next must stop, not go on from there.
            let left = result.logEntryId.flatMap { try? persistence.logEntry($0) }?.after
            if case let .event(event)? = expected[index] {
                changedSeries.insert(event.seriesId)
                // A later operation takes this date along as it is now. All others must be as they were, or that one stops.
                let comes = operations.indices.contains {
                    guard $0 > index, !skipped.contains($0), case let .event(item)? = expected[$0] else { return false }
                    return item.seriesId == event.seriesId && Policy.takesDatesAlong(operations[$0], item)
                }
                if comes, along == nil, let old = dates[event.seriesId], let now = try? store.seriesDates(id: event.seriesId) {
                    func others(_ dates: [EventSnapshot]) -> [EventSnapshot] { dates.filter { $0.id != changed && $0.id != result.itemId } }
                    var isOurs = true
                    if case let .event(date)? = left {
                        isOurs = (now.first { $0.id == date.id } ?? (try? store.event(id: date.id)))
                            .map { Engine.isAsLeft(.event($0), .event(date), before: expected[index], ignoring: ["recurrence"]) } ?? false
                    }
                    if isOurs, EventSnapshot.sameDates(others(old), others(now)) { dates[event.seriesId] = now }
                }
            }
            // Later operations on the same item go on from what this one made of it.
            let later = operations.indices.filter { $0 > index && expected[$0]?.id == changed }
            guard let next = later.first, let now = targetItem(operations[next], store), now.id == changed else { continue }
            // Unless people were invited since. Then the next one is compared with the item before this change, and stops.
            if let before = expected[index], Engine.hasNewGuests(now, since: before) { continue }
            if let left, left.id == now.id, !Engine.isAsLeft(now, left, before: expected[index]) { continue }
            for other in later { expected[other] = now }
        }
        return results
    }

    /// Whether an item still is as an operation `left` it. Some servers keep a field in another form or not at all, so a field that
    /// the operation itself changed may differ: the user approved a change of that one. Any other was changed by somebody else.
    static func isAsLeft(_ now: ItemSnapshot, _ left: ItemSnapshot, before: ItemSnapshot?, ignoring: Set<String> = []) -> Bool {
        func fields(_ item: ItemSnapshot) -> [String: JSONValue]? {
            guard case let .event(event) = item, case let .object(fields)? = try? JSONValue.from(event) else { return nil }
            return fields.filter { !["lastModified", "seriesHasOtherPeople", "organizerIsCurrentUser"].contains($0.key) && !ignoring.contains($0.key) }
        }
        // Only macOS has reminders, and shows them as it keeps them. One request can set the same field twice.
        if case let .reminder(now) = now, case let .reminder(left) = left { return ReminderSnapshot.sameValues(now, left) }
        guard let now = fields(now), let left = fields(left), let before = before.flatMap(fields) else { return false }
        return Set(now.keys).union(left.keys).allSatisfy { now[$0] == left[$0] || $0 != "calendarId" && left[$0] != before[$0] }
    }

    /// The item an operation names, nil for a new one. Throws when it is not the one that was checked and shown.
    ///
    /// `ignoresCount`: EventKit counts what is left of "10 times", so an occurrence deleted by this request changes the
    /// number on the later ones.
    private func checkedItem(_ operation: Operation, _ expected: ItemSnapshot?, approved: Bool, ignoresCount: Bool) throws -> ItemSnapshot? {
        guard operation.itemId != nil else { return nil }
        let now: ItemSnapshot
        switch operation {
        case let .editReminder(id, _), let .deleteReminder(id), let .setReminderCompleted(id, _): now = .reminder(try store.reminder(id: id))
        case let .editEvent(id, _, _), let .deleteEvent(id, _), let .moveEvent(id, _, _): now = .event(try store.event(id: id))
        case .createEvent, .createReminder: return nil
        }
        guard let expected, now.id == expected.id, sameWritableState(Engine.comparable(now, ignoresCount), Engine.comparable(expected, ignoresCount)) else {
            throw StoreError.invalid("the item changed while the request was applied; read it again and send a new request")
        }
        if case let .event(event) = now, event.hasOtherAttendees, !approved || Engine.hasNewGuests(now, since: expected) {
            throw StoreError.invalid("the event has attendees now, so this change needs approval")
        }
        return now
    }

    static func comparable(_ item: ItemSnapshot, _ ignoresCount: Bool) -> ItemSnapshot {
        guard ignoresCount, case var .event(event) = item, event.recurrence?.count != nil else { return item }
        event.recurrence?.count = 1
        return .event(event)
    }

    /// Other people are part of the event or its series now, and were not when the user saw it.
    static func hasNewGuests(_ now: ItemSnapshot, since shown: ItemSnapshot) -> Bool {
        guard case let .event(new) = now, case let .event(old) = shown else { return false }
        return new.hasOtherAttendees && !old.hasOtherAttendees
    }

    /// Logs the change before making it, so a change that was applied is never missing from the log. The
    /// entry is withdrawn if the store change fails, and completed once it has happened.
    private func applyOne(
        _ operation: Operation, index: Int, record: RequestRecord, original: Operation, approvedBy: String?, expected: ItemSnapshot?, ignoresCount: Bool,
        dates: [EventSnapshot]?
    ) -> OperationResult {
        let edited = operation != original
        let prepared: Prepared
        do {
            let checked = try checkedItem(operation, expected, approved: approvedBy != nil, ignoresCount: ignoresCount)
            if let problem = try seriesProblem(operation, store) { throw StoreError.invalid(problem) }
            prepared = try prepare(operation, checked, dates)
        } catch {
            return OperationResult(index: index, ok: false, error: describe(error), edited: edited)
        }

        var entry = LogEntry(
            id: Identifiers.random(prefix: "l_"),
            time: clock(),
            agent: record.agent,
            requestId: record.id,
            batchIndex: index,
            action: prepared.action,
            kind: prepared.kind,
            calendarId: prepared.calendarId,
            title: prepared.title,
            span: prepared.span,
            before: prepared.before,
            after: nil,
            proposed: edited ? original : nil,
            approvedBy: approvedBy,
            completed: false)
        do {
            try persistence.append(entry)
        } catch {
            return OperationResult(
                index: index, ok: false, error: "not applied: the change log write failed: \(describe(error))", edited: edited)
        }

        let applied: Applied
        do {
            applied = try prepared.commit()
        } catch let error as StoreError where error.isUncertain {
            // The entry stays, incomplete, so what was there before is kept and can be put back.
            return OperationResult(index: index, ok: false, error: describe(error), logEntryId: entry.id, edited: edited)
        } catch {
            // The store did not change, so the entry announcing the change is withdrawn.
            try? persistence.delete(entry.id)
            return OperationResult(index: index, ok: false, error: describe(error), edited: edited)
        }

        entry.calendarId = applied.calendarId
        entry.title = applied.title
        entry.after = applied.after
        entry.completed = true
        var result = OperationResult(index: index, ok: true, itemId: applied.itemId, logEntryId: entry.id, edited: edited)
        do {
            try persistence.update(entry)
        } catch {
            // The entry stays, incomplete, and shows the item as it was before the change.
            result.error = "applied, but the change log write failed: \(describe(error))"
        }
        return result
    }

    /// What an operation will do, read from the store before anything changes. `commit` makes the change.
    private struct Prepared {
        var action: String
        var kind: ItemKind
        var calendarId: String
        var title: String
        var span: Span?
        var before: ItemSnapshot?
        var commit: () throws -> Applied
    }

    private struct Applied {
        var action: String
        var kind: ItemKind
        var calendarId: String
        var title: String
        var itemId: String
        var span: Span?
        var before: ItemSnapshot?
        var after: ItemSnapshot?
    }

    /// Describes the change to `checked`, the item as it is now. `dates`: see `datesTakenAlong`.
    private func prepare(_ operation: Operation, _ checked: ItemSnapshot?, _ dates: [EventSnapshot]?) throws -> Prepared {
        func event(_ id: String) throws -> EventSnapshot {
            guard case let .event(event)? = checked else { throw StoreError.notFound(id) }
            return event
        }
        func reminder(_ id: String) throws -> ReminderSnapshot {
            guard case let .reminder(reminder)? = checked else { throw StoreError.notFound(id) }
            return reminder
        }
        switch operation {
        case let .createEvent(fields):
            return Prepared(
                action: "create", kind: .event, calendarId: fields.calendarId ?? "", title: fields.title ?? "",
                span: nil, before: nil
            ) {
                let after = try self.store.createEvent(fields)
                return self.eventApplied("create", span: nil, before: nil, after: after)
            }

        case let .editEvent(id, fields, span):
            let before = try event(id)
            // Only a change of calendar and nothing else is a move. Undo of a move only moves back.
            var otherFields = fields
            otherFields.calendarId = nil
            let movedOnly = fields.calendarId != nil && fields.calendarId != before.calendarId && otherFields == EventFields()
            let action = movedOnly ? "move" : "edit"
            return Prepared(
                action: action, kind: .event, calendarId: fields.calendarId ?? before.calendarId,
                title: fields.title ?? before.title, span: span, before: .event(before)
            ) {
                let after = try self.store.updateEvent(id: id, fields, span: span, checked: before, dates: dates)
                return self.eventApplied(action, span: span, before: before, after: after)
            }

        case let .deleteEvent(id, span):
            let before = try event(id)
            return Prepared(
                action: "delete", kind: .event, calendarId: before.calendarId, title: before.title,
                span: span, before: .event(before)
            ) {
                try self.store.deleteEvent(id: id, span: span, checked: before, dates: dates)
                return Applied(
                    action: "delete", kind: .event, calendarId: before.calendarId, title: before.title,
                    itemId: id, span: span, before: .event(before), after: nil)
            }

        case let .moveEvent(id, toCalendar, span):
            let before = try event(id)
            return Prepared(
                action: "move", kind: .event, calendarId: toCalendar, title: before.title,
                span: span, before: .event(before)
            ) {
                let after = try self.store.updateEvent(id: id, EventFields(calendarId: toCalendar), span: span, checked: before, dates: dates)
                return self.eventApplied("move", span: span, before: before, after: after)
            }

        case let .createReminder(fields):
            return Prepared(
                action: "create", kind: .reminder, calendarId: fields.calendarId ?? "", title: fields.title ?? "",
                span: nil, before: nil
            ) {
                let after = try self.store.createReminder(fields)
                return self.reminderApplied("create", before: nil, after: after)
            }

        case let .editReminder(id, fields):
            let before = try reminder(id)
            return Prepared(
                action: "edit", kind: .reminder, calendarId: fields.calendarId ?? before.calendarId,
                title: fields.title ?? before.title, span: nil, before: .reminder(before)
            ) {
                let after = try self.store.updateReminder(id: id, fields, checked: before)
                return self.reminderApplied("edit", before: before, after: after)
            }

        case let .setReminderCompleted(id, completed):
            let before = try reminder(id)
            let action = completed ? "complete" : "uncomplete"
            return Prepared(
                action: action, kind: .reminder, calendarId: before.calendarId, title: before.title,
                span: nil, before: .reminder(before)
            ) {
                let after = try self.store.updateReminder(id: id, ReminderFields(completed: completed), checked: before)
                return self.reminderApplied(action, before: before, after: after)
            }

        case let .deleteReminder(id):
            let before = try reminder(id)
            return Prepared(
                action: "delete", kind: .reminder, calendarId: before.calendarId, title: before.title,
                span: nil, before: .reminder(before)
            ) {
                try self.store.deleteReminder(id: id, checked: before)
                return Applied(
                    action: "delete", kind: .reminder, calendarId: before.calendarId, title: before.title,
                    itemId: id, span: nil, before: .reminder(before), after: nil)
            }
        }
    }

    private func eventApplied(_ action: String, span: Span?, before: EventSnapshot?, after: EventSnapshot) -> Applied {
        Applied(
            action: action, kind: .event, calendarId: after.calendarId, title: after.title,
            itemId: after.id, span: span, before: before.map { .event($0) }, after: .event(after))
    }

    private func reminderApplied(_ action: String, before: ReminderSnapshot?, after: ReminderSnapshot) -> Applied {
        Applied(
            action: action, kind: .reminder, calendarId: after.calendarId, title: after.title,
            itemId: after.id, span: nil, before: before.map { .reminder($0) }, after: .reminder(after))
    }

    private static func outcomeState(_ results: [OperationResult], skipped: Set<Int>) -> RequestState {
        let attempted = results.filter { !skipped.contains($0.index) }
        let succeeded = attempted.filter(\.ok).count
        if succeeded == 0 { return .failed }
        return succeeded == attempted.count ? .applied : .partiallyApplied
    }

    internal func describe(_ error: Error) -> String {
        switch error {
        case let StoreError.notFound(what): return "not found: \(what)"
        case let StoreError.readOnly(what): return "read only: \(what)"
        case let StoreError.invalid(what), let StoreError.indistinct(what, _): return "invalid: \(what)"
        case let StoreError.backend(what): return "backend: \(what)"
        case let StoreError.uncertain(what): return "check the item: \(what)"
        case let EngineError.notFound(what): return "not found: \(what)"
        case EngineError.changedSinceShown: return "changed since it was shown"
        default: return "\(error)"
        }
    }
}
