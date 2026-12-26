import Foundation

public enum PolicyDecision: Equatable {
    case allow
    case needsApproval(reasons: [String])
    case refuse(code: String, message: String)
}

/// Access levels per calendar or reminder list, and the rules that turn an operation into a decision.
/// Pure: evaluation reads the store but never changes it, so a level change only affects new requests.
public struct Policy {
    /// Stored levels by calendar or list ID. A missing ID means hidden.
    public var levels: [String: AccessLevel]

    public init(levels: [String: AccessLevel] = [:]) {
        self.levels = levels
    }

    public func level(_ calendarId: String) -> AccessLevel {
        levels[calendarId] ?? .hidden
    }

    /// Non-modifiable calendars (subscribed, Holidays, read-only shared) are capped at read only.
    public func effectiveLevel(_ calendar: CalendarInfo) -> AccessLevel {
        let stored = level(calendar.id)
        guard calendar.modifiable else {
            return stored == .hidden ? .hidden : .readOnly
        }
        return stored
    }

    public func canRead(_ calendarId: String) -> Bool {
        level(calendarId) != .hidden
    }

    public func evaluate(_ op: Operation, store: ItemReader) -> PolicyDecision {
        let calendars = store.calendars()
        if let refusal = hiddenRefusal(op, calendars) { return refusal }
        do { return try evaluate(op, calendars, store) } catch let refusal as Refusal { return refusal.decision } catch { return notFound(op.itemId ?? "") }
    }

    private func evaluate(_ op: Operation, _ calendars: [CalendarInfo], _ store: ItemReader) throws -> PolicyDecision {
        switch op {
        case let .createEvent(fields):
            guard let calendarId = fields.calendarId else {
                return calendarRequired("event")
            }
            return Policy.combine([writeDecision(calendarId, calendars), extendedDecision(fields, calendarId, calendars)])

        case let .createReminder(fields):
            guard let calendarId = fields.calendarId else {
                return calendarRequired("reminder")
            }
            if let problem = fields.valueProblem {
                return Policy.combine([writeDecision(calendarId, calendars), .refuse(code: "invalid_field", message: problem)])
            }
            return writeDecision(calendarId, calendars)

        case let .editEvent(id, fields, _):
            let item = try visible(id, calendars, \.calendarId) { try store.event(id: id) }
            let extended = extendedDecision(fields, fields.calendarId ?? item.calendarId, calendars)
            if let target = fields.calendarId, target != item.calendarId {
                return Policy.combine([seriesMove(item, op, to: target, calendars, store), extended])
            }
            let write = withAttendeeRule(writeDecision(item.calendarId, calendars), item)
            let single = Policy.singleRepeatProblem(op, item).map { PolicyDecision.refuse(code: "invalid_field", message: $0) } ?? .allow
            return Policy.combine([seriesRule(write, item, op, store), single, extended])

        case let .deleteEvent(id, _):
            let item = try visible(id, calendars, \.calendarId) { try store.event(id: id) }
            return seriesRule(withAttendeeRule(writeDecision(item.calendarId, calendars), item), item, op, store)

        case let .moveEvent(id, toCalendar, _):
            let item = try visible(id, calendars, \.calendarId) { try store.event(id: id) }
            return seriesMove(item, op, to: toCalendar, calendars, store)

        case let .editReminder(id, fields):
            let item = try visible(id, calendars, \.calendarId) { try store.reminder(id: id) }
            var decisions = [writeDecision(item.calendarId, calendars)]
            if let problem = fields.valueProblem {
                decisions.append(.refuse(code: "invalid_field", message: problem))
            }
            if let target = fields.calendarId, target != item.calendarId {
                decisions.append(writeDecision(target, calendars))
            }
            return Policy.combine(decisions)

        case let .setReminderCompleted(id, _), let .deleteReminder(id):
            let item = try visible(id, calendars, \.calendarId) { try store.reminder(id: id) }
            return writeDecision(item.calendarId, calendars)
        }
    }

    /// Evaluates each item up to the first refusal, which refuses the batch; any approval needed makes the whole batch wait.
    public func evaluate(batch: [Operation], store: ItemReader) -> (decision: PolicyDecision, perItem: [PolicyDecision]) {
        var perItem: [PolicyDecision] = []
        for operation in batch {
            perItem.append(evaluate(operation, store: store))
            // Nothing else can change the answer, and reading the other items could take long.
            if case .refuse = perItem.last { break }
        }
        var decisions = perItem
        if case .refuse = perItem.last {} else {
            do {
                let items = try Policy.events(of: batch, store)
                if let problem = Policy.batchProblem(batch, items) { decisions.append(.refuse(code: "conflicting_operations", message: problem)) }
                if Policy.changesSeveralOccurrences(batch, items) { decisions.append(.needsApproval(reasons: [Policy.severalOccurrences])) }
            } catch { decisions.append(Policy.unreadableSeries(error)) }
        }
        return (Policy.combine(decisions), perItem)
    }

    // MARK: Rules

    private struct Refusal: Error { let decision: PolicyDecision }

    /// The item an operation names. A failed read is refused with its reason, but only when agents may see the calendar.
    private func visible<T>(_ id: String, _ calendars: [CalendarInfo], _ calendarId: KeyPath<T, String>, _ read: () throws -> T) throws -> T {
        do {
            let item = try read()
            if !isHidden(item[keyPath: calendarId], calendars) { return item }
        } catch {
            if mayExplain(error, of: id, calendars) {
                if case let StoreError.indistinct(what, _) = error { throw Refusal(decision: .refuse(code: "series_has_changes", message: what)) }
                throw Refusal(decision: .refuse(code: "unavailable", message: "could not read \(id), so nothing was changed: \(StoreError.reason(error))"))
            }
        }
        throw Refusal(decision: notFound(id))
    }

    /// Whether agents may get the reason why an item could not be read. In a calendar that is hidden or not known it would
    /// tell that the item exists.
    func mayExplain(_ error: Error, of id: String, _ calendars: [CalendarInfo]) -> Bool {
        if case StoreError.notFound = error { return false }
        var owner = calendars.first { id.hasPrefix($0.id + ":") }
        if case let StoreError.indistinct(_, calendarId) = error { owner = calendars.first { $0.id == calendarId } }
        return owner.map { effectiveLevel($0) != .hidden } ?? false
    }

    /// The refusal of an operation that names a hidden or unknown calendar, in the ID of its item or as its target. Nil for
    /// any other. Made before the item is read: how long a server takes to answer would tell that there is something.
    func hiddenRefusal(_ op: Operation, _ calendars: [CalendarInfo]) -> PolicyDecision? {
        // The target first: with the item first, only a hidden item would hide what is wrong with the target.
        if let target = op.targetCalendarId, isHidden(target, calendars) { return notFound(target) }
        if let id = op.itemId, calendars.contains(where: { id.hasPrefix($0.id + ":") && effectiveLevel($0) == .hidden }) { return notFound(id) }
        // An unknown one too, or the answer would differ when the time for reading is over: `caldav:<account>:<calendar>:<event>`.
        if let id = op.itemId, id.hasPrefix("caldav:"), id.filter({ $0 == ":" }).count > 2, !calendars.contains(where: { id.hasPrefix($0.id + ":") }) { return notFound(id) }
        return nil
    }

    /// True when the calendar or list is hidden (or unknown). Refusals for items in such a calendar use the
    /// operation's own item ID, so they read the same as an ID that does not exist.
    private func isHidden(_ calendarId: String, _ calendars: [CalendarInfo]) -> Bool {
        guard let calendar = calendars.first(where: { $0.id == calendarId }) else { return true }
        return effectiveLevel(calendar) == .hidden
    }

    private func writeDecision(_ calendarId: String, _ calendars: [CalendarInfo]) -> PolicyDecision {
        guard let calendar = calendars.first(where: { $0.id == calendarId }) else {
            return notFound(calendarId)
        }
        let stored = level(calendarId)
        if stored == .hidden {
            return notFound(calendarId)
        }
        if !calendar.modifiable && (stored == .write || stored == .writeWithApproval) {
            return .refuse(code: "calendar_not_modifiable", message: "\(calendar.title) cannot be changed")
        }
        switch effectiveLevel(calendar) {
        case .hidden:
            return notFound(calendarId)
        case .readOnly:
            return .refuse(code: "read_only", message: "\(calendar.title) is read only")
        case .writeWithApproval:
            return .needsApproval(reasons: [calendar.title + Policy.levelSuffix])
        case .write:
            return .allow
        }
    }

    /// Moving needs write access on both calendars; approval if either needs it.
    private func moveDecision(_ item: EventSnapshot, to target: String, _ calendars: [CalendarInfo]) -> PolicyDecision {
        var decisions = [
            writeDecision(item.calendarId, calendars),
            writeDecision(target, calendars),
        ]
        if let from = calendars.first(where: { $0.id == item.calendarId }), let to = calendars.first(where: { $0.id == target }),
           from.backend != to.backend {
            decisions.append(.refuse(code: "cross_account_move",
                                     message: "cannot move between \(from.title) (\(from.account)) and \(to.title) (\(to.account)): different accounts; create a copy and delete the original"))
        }
        return withAttendeeRule(Policy.combine(decisions), item)
    }

    /// Tags, status, privacy, priority and color exist only on calendars that keep the whole iCalendar object (CalDAV).
    /// Refused rather than dropped, so an agent never believes a tag was saved.
    private func extendedDecision(_ fields: EventFields, _ calendarId: String, _ calendars: [CalendarInfo]) -> PolicyDecision {
        let names = fields.extendedFieldNames
        if let problem = fields.valueProblem { return .refuse(code: "invalid_field", message: problem) }
        guard !names.isEmpty, let calendar = calendars.first(where: { $0.id == calendarId }), !calendar.extendedFields else { return .allow }
        return .refuse(code: "unsupported_field",
                       message: "\(names.joined(separator: ", ")) need a CalDAV calendar; \(calendar.title) is not one")
    }

    private static let invites = "the server may email the other people invited"
    private static let laterInvites = ", some with other people invited, whom the server may email"

    /// Ends a reason about `dates` that were changed on their own.
    static func invites(in dates: [EventSnapshot]) -> String { dates.contains(where: \.hasOtherAttendees) ? laterInvites : "" }

    private static let levelSuffix = " requires approval"
    /// The calendar a reason names when it only says that the user chose to be asked, nil for a reason to look twice.
    public static func levelCalendar(_ reason: String) -> String? {
        reason.hasSuffix(levelSuffix) && !namesInvites(reason) ? String(reason.dropLast(levelSuffix.count)) : nil
    }

    /// Whether a reason already says that other people are invited. A calendar's name can hold any word, so not by a word.
    public static func namesInvites(_ reason: String) -> Bool { reason == invites || reason.hasSuffix(laterInvites) }

    /// Events with other people invited always need approval to change, even on a write calendar.
    private func withAttendeeRule(_ decision: PolicyDecision, _ item: EventSnapshot) -> PolicyDecision {
        item.hasOtherAttendees ? Policy.requiring(Policy.invites, decision) : decision
    }

    /// A change to a whole series needs approval even on a write calendar: later occurrences, which nobody has looked
    /// at, can have other people invited.
    private func seriesRule(_ decision: PolicyDecision, _ item: EventSnapshot, _ operation: Operation, _ store: ItemReader) -> PolicyDecision {
        guard item.isRecurring, Policy.reachesSeries(operation) else { return decision }
        if case .refuse = decision { return decision }
        let result = Policy.requiring(Policy.severalOccurrences, decision)
        do {
            let changed = try store.changedOccurrences(id: item.id)
            if let problem = Policy.seriesProblem(item, changed, moves: false) { return .refuse(code: "series_has_changes", message: problem) }
            guard !changed.isEmpty else { return result }
            return Policy.requiring("the series has occurrences that were changed on their own" + Policy.invites(in: changed), result)
        } catch { return Policy.unreadableSeries(error) }
    }

    /// Moving a repeating event always moves all of it (EventKit does so whichever occurrence is named), so it needs approval.
    private func seriesMove(_ item: EventSnapshot, _ operation: Operation, to target: String, _ calendars: [CalendarInfo],
                            _ store: ItemReader) -> PolicyDecision {
        let decision = moveDecision(item, to: target, calendars)
        if case .refuse = decision { return decision }
        do {
            if let problem = try Policy.wholeSeriesProblem(operation, item, store) { return .refuse(code: "whole_series_only", message: problem) }
            if let problem = try Policy.seriesProblem(operation, item, store) { return .refuse(code: "series_has_changes", message: problem) }
        } catch { return Policy.unreadableSeries(error) }
        return item.isRecurring ? Policy.requiring("moves the whole repeating event", decision) : decision
    }

    /// Only for a series whose event was read, so agents may see its calendar.
    private static func unreadableSeries(_ error: Error) -> PolicyDecision {
        // Trying again does not help here.
        if case let StoreError.indistinct(what, _) = error { return .refuse(code: "series_has_changes", message: what) }
        return .refuse(code: "series_unavailable", message: "the series could not be read completely; try again later")
    }

    private static let severalOccurrences = "changes more than one date of a repeating event"

    /// Whether an operation also changes dates of the series that were changed on their own, which the window does not show.
    static func takesDatesAlong(_ operation: Operation, _ item: EventSnapshot) -> Bool { item.isRecurring && reachesSeries(operation) }

    private static func reachesSeries(_ operation: Operation) -> Bool {
        switch operation {
        case let .editEvent(_, fields, span): return span == .future || fields.recurrence != nil || fields.clearRecurrence == true
        case let .deleteEvent(_, span), let .moveEvent(_, _, span): return span == .future
        default: return false
        }
    }

    /// Why an operation must not reach a series that has occurrences changed on their own, or nil. The user, and the
    /// change log, see one occurrence only. Checked again before an approved request is applied, and for each operation
    /// just before it runs, so earlier operations of the same request count.
    ///
    /// - A move would bring the text of the others into the new calendar unseen.
    /// - Any other change must not start from a changed occurrence: undo would give the whole series its text.
    static func seriesProblem(_ operation: Operation, _ item: EventSnapshot, _ store: ItemReader) throws -> String? {
        if let problem = singleRepeatProblem(operation, item) { return problem }
        let moves = changesCalendar(operation, item)
        guard moves || (item.isRecurring && reachesSeries(operation)) else { return nil }
        if let problem = try wholeSeriesProblem(operation, item, store) { return problem }
        return seriesProblem(item, try store.changedOccurrences(id: item.id), moves: moves)
    }

    /// The repeat belongs to the series, so an edit of one occurrence cannot change it: the window would say "Only this
    /// occurrence".
    private static func singleRepeatProblem(_ operation: Operation, _ item: EventSnapshot) -> String? {
        guard item.isRecurring, case let .editEvent(_, fields, .this) = operation,
              fields.recurrence != nil || fields.clearRecurrence == true else { return nil }
        return "one occurrence cannot have another repeat; change the repeat of the series with span future"
    }

    /// A repeating event moves to another calendar only as a whole, so the request must say so: from its first
    /// occurrence on. Then the window shows what happens. Nil for anything that is not such a move.
    private static func wholeSeriesProblem(_ operation: Operation, _ item: EventSnapshot, _ store: ItemReader) throws -> String? {
        guard item.isRecurring, changesCalendar(operation, item) else { return nil }
        let span: Span
        switch operation {
        case let .moveEvent(_, _, named), let .editEvent(_, _, named): span = named
        default: return nil
        }
        let first: EventSnapshot
        // The plain series ID names the first occurrence that is left.
        do { first = try store.event(id: item.seriesId) } catch StoreError.notFound {
            // An invitation to single occurrences: there is no series in this calendar.
            return try store.changedOccurrences(id: item.id).isEmpty ? nil
                : "this calendar has only some occurrences of the series, so it can only be moved in the calendar app"
        }
        return span == .future && isSame(first, item) ? nil : "a repeating event can only move as a whole: name its series ID with span future"
    }

    /// Why a batch must not change a repeating event in this order, or nil. IDs and occurrences are resolved before the
    /// batch runs, and a series ID names the first occurrence that is left, so after some changes the same ID names
    /// another occurrence than the one that was checked and shown. Changing an item and then deleting it is refused for
    /// all items: undo recreates it with a new ID, so the first change could not be undone.
    ///
    /// `items` are the events the operations name, from `events(of:)`.
    static func batchProblem(_ operations: [Operation], _ items: [EventSnapshot?]) -> String? {
        var changedSeries: Set<String> = []
        var alone: [EventSnapshot] = []
        var deleted: [EventSnapshot] = []
        var touched: Set<String> = []
        var completed: Set<String> = []
        var edited: [EventSnapshot] = []
        for (operation, item) in zip(operations, items) {
            switch operation {
            case let .editReminder(id, _), let .setReminderCompleted(id, _), let .deleteReminder(id):
                if completed.contains(id) {
                    return "one request cannot complete a reminder and then change it; a repeating reminder has moved on to its next date by then"
                }
                if case .deleteReminder = operation, touched.contains(id) {
                    return "one request cannot change a reminder and then delete it; delete it only"
                }
                touched.insert(id)
                if case .setReminderCompleted = operation { completed.insert(id) }
                if case let .editReminder(_, fields) = operation, fields.completed != nil { completed.insert(id) }
            default: break
            }
            guard let item else { continue }
            if case .deleteEvent = operation {
                if touched.contains(item.id) { return "one request cannot change an event and then delete it; delete it only" }
            } else {
                if case .editEvent = operation, edited.contains(where: { isSame($0, item) }) {
                    // The second would not know the times the first one set, and a changed occurrence can get a new ID.
                    return "one request cannot edit the same event twice; put its changes into one edit"
                }
                if case .editEvent = operation { edited.append(item) }
                touched.insert(item.id)
            }
            guard item.isRecurring else { continue }
            let moves = changesCalendar(operation, item)
            let wholeSeries = moves || reachesSeries(operation)
            if changedSeries.contains(item.seriesId) {
                return "one request cannot change a whole series and then the same series again; read it again and send a second request"
            }
            if deleted.contains(where: { isSame($0, item) }) {
                return "one request cannot delete an occurrence and then change it, or its series from there; name another occurrence"
            }
            if wholeSeries, alone.contains(where: { $0.seriesId == item.seriesId && (moves || isSame($0, item)) }) {
                return "one request cannot change an occurrence on its own and then \(moves ? "move its series" : "the series from that occurrence"); "
                    + "change the series first, then the occurrence in a second request"
            }
            if wholeSeries {
                changedSeries.insert(item.seriesId)
            } else if case .deleteEvent = operation {
                deleted.append(item)
            } else {
                alone.append(item)
            }
        }
        return nil
    }

    /// The event each operation names, nil when there is none. An operation on its own needs no comparison and no read.
    static func events(of operations: [Operation], _ store: ItemReader) throws -> [EventSnapshot?] {
        guard operations.count > 1 else { return operations.map { _ in nil } }
        return try operations.map { operation in
            guard operation.isEventChange, let id = operation.itemId else { return nil }
            do { return try store.event(id: id) } catch StoreError.notFound { return nil }
        }
    }

    /// True when a batch names one series more than once. Each operation may be fine on its own, but together they can
    /// change or delete all of it. Servers can add "/RID=..." to the series ID of an occurrence that was changed on its own.
    private static func changesSeveralOccurrences(_ operations: [Operation], _ items: [EventSnapshot?]) -> Bool {
        var seen: Set<String> = []
        return zip(operations, items).contains { operation, item in
            // An operation on the whole series asks already.
            guard let item, item.isRecurring, !reachesSeries(operation) else { return false }
            return !seen.insert(item.seriesId.components(separatedBy: "/RID=")[0]).inserted
        }
    }

    private static func changesCalendar(_ operation: Operation, _ item: EventSnapshot) -> Bool {
        switch operation {
        case let .moveEvent(_, target, _): return target != item.calendarId
        case let .editEvent(_, fields, _): return fields.calendarId.map { $0 != item.calendarId } ?? false
        default: return false
        }
    }

    private static func isSame(_ a: EventSnapshot, _ b: EventSnapshot) -> Bool {
        a.id == b.id || (a.seriesId == b.seriesId && a.start == b.start)
    }

    private static func seriesProblem(_ item: EventSnapshot, _ changed: [EventSnapshot], moves: Bool) -> String? {
        if moves, !changed.isEmpty {
            return "occurrences of this series were changed on their own, so it can only be moved in the calendar app"
        }
        if changed.contains(where: { isSame($0, item) }) {
            return "this occurrence was changed on its own, so it cannot stand for the series; use another occurrence of it"
        }
        return nil
    }

    private static func requiring(_ reason: String, _ decision: PolicyDecision) -> PolicyDecision {
        switch decision {
        case .allow: return .needsApproval(reasons: [reason])
        case let .needsApproval(reasons): return .needsApproval(reasons: reasons + [reason])
        case .refuse: return decision
        }
    }

    private static func combine(_ decisions: [PolicyDecision]) -> PolicyDecision {
        if let refusal = decisions.first(where: { if case .refuse = $0 { return true } else { return false } }) {
            return refusal
        }
        var reasons: [String] = []
        var needsApproval = false
        for decision in decisions {
            if case let .needsApproval(found) = decision {
                needsApproval = true
                reasons += found
            }
        }
        return needsApproval ? .needsApproval(reasons: reasons) : .allow
    }

    private func calendarRequired(_ kind: String) -> PolicyDecision {
        .refuse(code: "calendar_required", message: "a \(kind) needs a calendar or list ID")
    }

    private func notFound(_ what: String) -> PolicyDecision {
        .refuse(code: "hidden_or_not_found", message: "not found: \(what)")
    }
}
