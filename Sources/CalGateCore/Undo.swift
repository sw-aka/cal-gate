import Foundation

/// A reason an undo cannot run. Thrown before the store is changed, and reported as `.failed`.
private struct UndoRefusal: Error {
    let message: String
}

public enum UndoOutcome: Codable, Equatable {
    /// The undo entries written, in the order they were applied. `warnings` lists what was skipped or left
    /// unfinished: entries that can never be undone, and a log write that failed after the store change.
    case done([LogEntry], warnings: [String])
    /// The item changed after the agent's change. Nothing was changed. Retry with `force` to overwrite.
    /// `message` is set when a retry is not the answer, and says what to check first.
    case conflict(entryId: String, current: ItemSnapshot?, expected: ItemSnapshot?, message: String?)
    /// Several conflicts, each to be named before undoing anyway. Nothing was changed.
    case conflicts([UndoConflict])
    case failed(String)
}

/// One later change that an undo would overwrite.
public struct UndoConflict: Codable, Equatable {
    public var entryId: String
    /// The title in the change log.
    public var title: String
    public var current: ItemSnapshot?
    public var message: String?
    /// `EventSnapshot.datesKey` of the dates that a question about a series is about. Their times of change do not tell whether they
    /// are still the same: some servers send none, or a new one with every answer.
    public var dates: String?

    public init(entryId: String, title: String, current: ItemSnapshot?, message: String?, dates: String? = nil) {
        self.dates = dates
        self.entryId = entryId
        self.title = title
        self.current = current
        self.message = message
    }
}

/// Questions after an undo of a delete that was interrupted or got no clear answer.
private let interruptedDeleteMessage = "An earlier undo of this delete was interrupted and may already have brought the item back. "
    + "Check the calendar first: undoing again can make a second copy."
private let recreatedMessage = "An earlier undo of this delete was interrupted, and an item like the deleted one is there now. "
    + "Undoing again would make a second copy."

/// Changes without a clear answer that an undo could only make worse.
private let interruptedMoveMessage = "This move was interrupted or got no clear answer, so the event may be in the old calendar, in the new one or in both. "
    + "Check both by hand; the log shows what it was before."
private let interruptedSeriesMessage = "This change to a series was interrupted or got no clear answer. The series may be split or at other times now, "
    + "with old and new events side by side. Check the calendar by hand; the log shows what it was before."

private let noOldVersion = "cal-gate has no copy of the old version, so it cannot undo this. Change it back in Calendar or Reminders."

/// What the check before an undo found, which must still be there when it writes.
private struct Checked {
    /// The item of each change, by the ID of its log entry.
    var items: [String: ItemSnapshot] = [:]
    /// What `seriesDates` gave, by series. Nil when it could not be read; the user was asked then.
    /// Undo of one change of a request can move or shift the dates, so they are read again after it.
    var dates: [String: [EventSnapshot]?] = [:]
}

/// Undo of logged changes. Undo is a human action, so access levels do not apply.
extension Engine {
    /// Reverses one logged change. Each successful undo is logged as an `undo` entry.
    /// `force` overwrites the conflicts in `shown` only, or all of them when it is nil; any other is reported first.
    public func undo(entryId: String, by: String, force: Bool, shown: [UndoConflict]? = nil) -> UndoOutcome {
        sync {
            do {
                try refuseWhenClosed()
                let log = try persistence.log(since: .distantPast)
                guard let logged = log.first(where: { $0.id == entryId }) else {
                    return .failed("This change is no longer in the log.")
                }
                let entry = followed(logged, log).entry
                if refusal(for: entry) == nil, let problem = unreachable(entry) { return .failed(problem) }
                var checked = Checked()
                if refusal(for: entry) == nil, let outcome = try preflight([entry], force: force, shown: shown, &checked) {
                    return outcome
                }
                return try undoLocked(entry, by: by, checked: checked)
            } catch {
                return .failed(describe(error))
            }
        }
    }

    /// Reverses every undoable change of a request, last item first. Conflicts are checked for all
    /// items before anything changes, so a conflict leaves the request untouched. `force` as for one change.
    public func undo(requestId: String, by: String, force: Bool, shown: [UndoConflict]? = nil) -> UndoOutcome {
        sync {
            do {
                try refuseWhenClosed()
                let log = try persistence.log(since: .distantPast)
                let undone = Set(log.filter { $0.action == "undo" && $0.completed }.compactMap(\.undoes))
                let entries = log
                    .filter { $0.requestId == requestId && $0.undoneAt == nil && !undone.contains($0.id) && $0.action != "undo" }
                    .sorted { $0.batchIndex > $1.batchIndex }
                guard !entries.isEmpty else {
                    return .failed("Everything in this request was already undone.")
                }
                // Entries that can never be undone, or whose item is gone, are skipped with a warning, so they do not block the rest.
                var warnings: [String] = []
                var undoable: [LogEntry] = []
                // Older changes to an event that a newer one of the request moved: it has their ID again, or a new one, once that is undone.
                var waiting: [String: String] = [:]
                for logged in entries {
                    let (entry, movedTo) = followed(logged, log)
                    if let movedTo, refusal(for: entry) == nil, let newer = undoable.last(where: { itemKey($0) == movedTo }) {
                        waiting[entry.id] = newer.id
                        undoable.append(entry)
                    } else if let reason = neverUndoable(entry) {
                        warnings.append("Skipped \(entry.action) of \"\(VisibleText.short(entry.title))\": \(reason)")
                    } else if isGone(entry) {
                        warnings.append("Skipped \(entry.action) of \"\(VisibleText.short(entry.title))\": the item can no longer be found.")
                    } else {
                        undoable.append(entry)
                    }
                }
                guard !undoable.isEmpty else {
                    return .failed(warnings.joined(separator: "; "))
                }
                // Every conflict and interruption is checked before anything changes, so a conflict leaves the
                // request untouched.
                var checked = Checked()
                if let outcome = try preflight(undoable, waiting: Set(waiting.keys), force: force, shown: shown, &checked) {
                    return outcome
                }
                var done: [LogEntry] = [], rewritten: Set<String> = [], touched: Set<String> = [], carried: Set<String> = []
                for position in undoable.indices {
                    let entry = undoable[position], outcome: UndoOutcome
                    do {
                        let own = series(entry, checked)
                        // Undo of the whole series has changed this date, so only new guests can be told.
                        if !carried.contains(entry.id), !rewritten.isDisjoint(with: own) { checked.items[entry.id] = goesOn(entry, from: checked.items[entry.id]) }
                        outcome = try undoLocked(entry, by: by, checked: checked, ignoresCount: !touched.isDisjoint(with: own))
                        touched.formUnion(own)
                        if seriesLevel(entry) { rewritten.formUnion(own) }
                        // After undo of a whole series, a change by somebody else between the two is taken along, as for the item
                        // itself (`goesOn`). After undo of one date all others must be as they were, or the next undo stops.
                        let ahead = undoable[(position + 1)...].reduce(into: Set<String>()) { $0.formUnion(series($1, checked)) }
                        for id in own where !own.isDisjoint(with: ahead) && checked.dates[id].map({ $0 != nil }) == true {
                            guard let now = try? store.seriesDates(id: id) else { continue }
                            if let written = onlyDate(entry, checked.items[entry.id], outcome), let old = checked.dates[id] ?? nil,
                               !EventSnapshot.sameDates(old.filter { !written.contains($0.id) }, now.filter { !written.contains($0.id) }) { continue }
                            checked.dates[id] = .some(now)
                        }
                        // An older change to the same item goes on from what this undo made of it.
                        if case let .done(added, _) = outcome, let key = itemKey(entry),
                           let next = undoable[(position + 1)...].firstIndex(where: { itemKey($0) == key || waiting[$0.id] == entry.id }) {
                            let left = added.last?.after
                            var isUnread = false
                            if waiting[undoable[next].id] == entry.id {
                                undoable[next] = followed(undoable[next], (try? persistence.log(since: .distantPast)) ?? log).entry
                                if case let .event(event)? = left, event.isRecurring, checked.dates[event.seriesId] == nil {
                                    let dates = try? store.seriesDates(id: event.seriesId)
                                    checked.dates[event.seriesId] = .some(dates)
                                    // Nobody was asked about that, unless they could not be read before either.
                                    isUnread = dates == nil && !own.contains { checked.dates[$0].map { $0 == nil } ?? false }
                                }
                            }
                            let older = undoable[next]
                            // It goes to its own older one the same way.
                            for (id, newer) in waiting where newer == entry.id && id != older.id { waiting[id] = older.id }
                            checked.items[older.id] = left.map { goesOn(older, exactly: $0) } ?? goesOn(older, from: checked.items[entry.id])
                            if left != nil { carried.insert(older.id) }
                            if isUnread { checked.items[older.id] = nil }
                        }
                    } catch {
                        outcome = .failed(describe(error))
                    }
                    switch outcome {
                    case let .done(added, more):
                        done += added
                        warnings += more
                    case let .failed(message):
                        if done.isEmpty {
                            return .failed(message)
                        }
                        // Earlier items are already undone, so report this one as a warning and stop.
                        warnings.append("Not undone: \(entry.action) of \"\(VisibleText.short(entry.title))\": \(message)")
                        let remaining = undoable.count - position - 1
                        if remaining > 0 {
                            warnings.append("\(remaining) older change\(remaining == 1 ? " was" : "s were") not undone. You can undo them one by one.")
                        }
                        return .done(done, warnings: warnings)
                    case let other:
                        return other
                    }
                }
                return .done(done, warnings: warnings)
            } catch {
                return .failed(describe(error))
            }
        }
    }

    /// The warnings of every change that undoing a whole request would undo, each once.
    public func undoWarnings(requestId: String) -> [String] {
        store.fetchChanges()
        let ids = sync {
            ((try? persistence.log(since: .distantPast)) ?? []).filter { $0.requestId == requestId && $0.undoneAt == nil && $0.action != "undo" }.map(\.id)
        }
        var seen: Set<String> = []
        return ids.flatMap { warnings(entryId: $0) }.filter { seen.insert($0).inserted }
    }

    /// Warnings to show before undoing a change, such as a recreated item losing attendees. While the user reads them,
    /// changes from other devices can arrive, so that undo finds them.
    public func undoWarnings(entryId: String) -> [String] {
        store.fetchChanges()
        return warnings(entryId: entryId)
    }

    private func warnings(entryId: String) -> [String] {
        sync {
            guard let entries = try? persistence.log(since: .distantPast),
                  let entry = entries.first(where: { $0.id == entryId })
            else { return [] }

            var warnings: [String] = []
            if !entry.completed {
                warnings.append("This change was interrupted; check the item before undoing.")
            }
            if entry.action == "delete" {
                warnings.append("Undo recreates the item with a new identifier.")
                // cal-gate cannot see whether the item had these, only that it had the field they belong to.
                if case .reminder? = entry.before {
                    warnings.append("If the reminder had subtasks, tags, a flag or images, they are not restored.")
                }
                if case let .event(event)? = entry.before {
                    var lost = ["attachments", "travel time"]
                    if event.location != nil { lost.append("a place on the map") }
                    if event.notes != nil { lost.append("formatted notes") }
                    if event.alarms.contains(where: { $0.place == nil }) { lost.append("alerts with their own sound or by email") }
                    warnings.append("Only what cal-gate can read is restored. Not restored, if the event had them: \(lost.joined(separator: ", ")).")
                    if event.hasOtherAttendees {
                        warnings.append("Attendees are not restored.")
                    }
                    if event.isRecurring && event.recurrence == nil && entry.span == .future {
                        warnings.append("cal-gate cannot read how this event repeats, so it comes back as a single event.")
                    } else if event.recurrence != nil && entry.span == .this {
                        warnings.append("Only this occurrence is recreated, as a single event.")
                    } else if event.recurrence != nil {
                        warnings.append("The series is recreated from its repeat rule. Occurrences that were changed or removed on their own are not restored.")
                    }
                }
            }
            if ["edit", "move", "delete"].contains(entry.action), [entry.before, entry.after].contains(where: {
                if case let .event(event)? = $0 { return event.hasOtherAttendees } else { return false }
            }) {
                warnings.append("The server may email the other people invited.")
            }
            if entry.action == "complete", case let .reminder(before)? = entry.before, before.recurrence != nil {
                // macOS moves a repeating reminder to its next date and adds a completed copy, whose ID it does not tell.
                warnings.append("The reminder goes back to its earlier date. The completed copy that Reminders made of it may stay in the list.")
            }
            if entry.action == "edit", case let .event(before)? = entry.before, case let .event(after)? = entry.after {
                // The change removed what is kept beside the text (`VEvent.apply`, and EventKit for a location), if there was any.
                if before.location != nil, before.location != after.location {
                    warnings.append("The location comes back as text. If it was linked to a place on the map, the link is not restored.")
                }
                if before.alarms != after.alarms, before.alarms.contains(where: { $0.place == nil }) {
                    warnings.append("Alerts come back without their own sound or email, if they had one.")
                }
                if before.id.hasPrefix("caldav:"), before.notes != nil, before.notes != after.notes {
                    warnings.append("The notes come back as plain text. If they had formatting, it is not restored.")
                }
            }
            if entry.action == "delete", case let .event(before)? = entry.before, !before.allDay, let zone = before.timeZone, !zone.isEmpty,
               TimeZone(identifier: zone) == nil {
                warnings.append("cal-gate does not know the time zone \(zone), so the event comes back in this Mac's time zone. Check its time.")
            }
            if entry.action == "delete", entry.span == .future, case let .event(before)? = entry.before, before.recurrence != nil, !before.allDay,
               Self.followsSkippedHour(before) {
                warnings.append("The clock skips an hour just before the first date that comes back. If the event usually starts in that hour, "
                    + "its later dates come back later than they were. Check their times.")
            }
            if entry.action == "edit", entry.span == .future, case let .event(before)? = entry.before, case let .event(after)? = entry.after,
               before.recurrence != nil, !before.allDay, before.start != after.start, Self.followsSkippedHour(before) {
                warnings.append("The clock skips an hour just before the first date that gets its old time back. If the event usually starts in "
                    + "that hour, its later dates come back later than they were. Check their times.")
            }
            if let before = entry.before, entry.action == "delete" || (entry.after.map { $0.alarms != before.alarms } ?? false),
               before.alarms.contains(where: { $0.place != nil }) {
                warnings.append("Alerts for a place are not restored.")
            }
            if entry.span == .future, case let .event(before)? = entry.before, before.recurrence?.count != nil, !before.id.hasPrefix("caldav:") {
                warnings.append("This series ends after a number of times. If occurrences were removed on their own before, it may end later than it did.")
            }
            if entry.action == "edit", case let .event(before)? = entry.before, case let .event(after)? = entry.after,
               before.recurrence != nil, after.recurrence != before.recurrence {
                warnings.append("The repeat rule comes back, but occurrences that were changed or removed on their own may not be restored.")
            }
            if entry.action == "edit", entry.span == .future, case let .event(before)? = entry.before, before.recurrence != nil {
                warnings.append("The series was split by this change; undo restores the fields but the series stays split.")
            }
            return warnings
        }
    }

    /// Whether the time of day can be one that the clock skipped on this day: 02:30 is shown as 03:30 then. A snapshot has
    /// only the moment.
    private static func followsSkippedHour(_ event: EventSnapshot) -> Bool {
        let zone = event.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        let earlier = event.start - 3 * 3600
        guard let change = zone.nextDaylightSavingTimeTransition(after: earlier), change <= event.start else { return false }
        return event.start.timeIntervalSince(change) < Double(zone.secondsFromGMT(for: event.start) - zone.secondsFromGMT(for: earlier))
    }

    // MARK: Helpers (on the engine queue)

    /// What stands in the way of undoing `entries` (newest first) together, nil when undo may go ahead: every later
    /// change it would overwrite, unless `force` and all of them are in `shown` as they are now.
    /// `checked` gets the item each entry was compared with. The `waiting` ones have no item yet: a newer entry, which is compared, moved it.
    private func preflight(_ entries: [LogEntry], waiting: Set<String> = [], force: Bool, shown: [UndoConflict]?, _ checked: inout Checked) throws -> UndoOutcome? {
        var found: [(outcome: UndoOutcome, conflict: UndoConflict)] = []
        /// Returns an outcome that is not a conflict, which ends the undo.
        func note(_ outcome: UndoOutcome?, _ entry: LogEntry, dates: [EventSnapshot]? = nil) -> UndoOutcome? {
            guard case let .conflict(id, current, _, message)? = outcome else { return outcome }
            // This is what the user saw, or sees now.
            if entry.action != "delete", checked.items[entry.id] == nil { checked.items[entry.id] = current }
            let known = found.contains { $0.conflict.entryId == id && $0.conflict.message == message }
            let conflict = UndoConflict(entryId: id, title: entry.title, current: current, message: message, dates: dates.flatMap(EventSnapshot.datesKey))
            // Only the list has room for the dates.
            if let outcome, !known { found.append((conflict.dates == nil ? outcome : .conflicts([conflict]), conflict)) }
            return nil
        }
        for entry in entries {
            if let end = note(interruptionOutcome(entry, force: false), entry) ?? note(interruptedUndoOutcome(entry, force: false), entry) { return end }
        }
        // Only the newest change to each item can conflict: older changes to the same item
        // were made before the newer one, so they never match the item as it is now.
        var seen = Set<String>()
        for entry in entries where !waiting.contains(entry.id) && itemKey(entry).map({ seen.insert($0).inserted }) ?? true {
            guard entry.action != "delete" else { continue } // Nothing to compare with.
            let current = checked.items[entry.id] ?? itemNow(entry)
            checked.items[entry.id] = current
            guard let expected = entry.after else { continue }
            if let end = note(conflictOutcome(entry, current, expected), entry) { return end }
        }
        // Every series-level change is checked from its own start: an earlier change anchored at an
        // earlier occurrence can cover edits that a later change's scan never reaches.
        // Its changed dates are noted before that, so that a change is either found there or stops the undo.
        for entry in entries where entry.action != "delete" {
            guard case let .event(event)? = checked.items[entry.id] ?? itemNow(entry), rewritesSeries(entry, event),
                  !checked.dates.keys.contains(event.seriesId) else { continue }
            do { checked.dates[event.seriesId] = .some(try store.seriesDates(id: event.seriesId)) } catch StoreError.notFound {} catch {
                checked.dates[event.seriesId] = .some(nil)
            }
        }
        let together = entries.count > 1 ? Set(entries.map(\.id)) : []
        for entry in entries where seriesLevel(entry) {
            let question = try seriesConflict(entry, undoneTogether: together, checked)
            if let end = note(question?.conflict, entry, dates: question?.dates) { return end }
        }
        for entry in entries where entry.action != "delete" {
            let question = ownDatesQuestion(entry, checked)
            if let end = note(question?.conflict, entry, dates: question?.dates) { return end }
        }
        let covered = force && found.allSatisfy { item in shown?.contains { same($0, item.conflict) } ?? true }
        guard found.isEmpty || covered else { return found.count == 1 ? found[0].outcome : .conflicts(found.map(\.conflict)) }
        guard force else { return nil }
        for entry in entries {
            if let outcome = interruptionOutcome(entry, force: true) ?? interruptedUndoOutcome(entry, force: true) { return outcome }
        }
        return nil
    }

    private func same(_ shown: UndoConflict, _ now: UndoConflict) -> Bool {
        guard shown.entryId == now.entryId, shown.message == now.message else { return false }
        if let old = shown.dates, let new = now.dates, old != new { return false }
        guard let old = shown.current, let new = now.current else { return shown.current == nil && now.current == nil }
        // A message is about more than the item shown with it, so any later change counts (`seriesConflict`). Only without the dates
        // (they could not be read, or an older window did not send them back) their newest time of change has to tell.
        if now.message != nil, shown.dates == nil || now.dates == nil, lastModified(old).map(persisted) != lastModified(new).map(persisted) { return false }
        return sameWritableState(old, new)
    }

    private func lastModified(_ item: ItemSnapshot) -> Date? {
        switch item {
        case let .event(event): return event.lastModified
        case let .reminder(reminder): return reminder.lastModified
        }
    }

    // MARK: What a change left behind, as it is now

    /// The event of a change as it is now, nil when it is gone. A change to a series is undone on the series, so when the
    /// occurrence it named was moved or deleted since, this is the first one that is left.
    private func eventNow(_ entry: LogEntry) throws -> EventSnapshot? {
        guard case let .event(left)? = entry.after ?? entry.before else { return nil }
        func read(_ id: String) throws -> EventSnapshot? {
            do { return try store.event(id: id) } catch StoreError.notFound { return nil }
        }
        let named = try read(left.id)
        guard entry.after != nil, left.isRecurring, seriesLevel(entry) else { return named }
        guard let first = try read(left.seriesId) else { return named }
        guard let named else { return first }
        // The occurrence was the first one of its series then. A series that begins earlier now was moved. (Whether
        // EventKit gives the later part of a split series an ID of its own is not certain, so only a new one tells.)
        var wasFirst = entry.action == "create" || left.id.hasPrefix("caldav:")
        if case let .event(before)? = entry.before, before.seriesId != left.seriesId { wasFirst = true }
        return wasFirst && first.start < named.start ? first : named
    }

    private func itemNow(_ entry: LogEntry) -> ItemSnapshot? {
        if case .event? = entry.after ?? entry.before { return (try? eventNow(entry)).map { .event($0) } }
        return (entry.after ?? entry.before).flatMap(currentItem(matching:))
    }

    /// Why undo cannot reach what a change left behind although its series is there, or nil.
    private func unreachable(_ entry: LogEntry) -> String? {
        guard ["create", "edit", "move"].contains(entry.action), case .event? = entry.after ?? entry.before else { return nil }
        let found: EventSnapshot?
        do { found = try eventNow(entry) } catch let StoreError.indistinct(what, _) { return "cal-gate cannot undo this: \(what)." } catch { return nil }
        guard case let .event(after)? = entry.after else { return nil }
        guard let now = found else {
            guard after.id != after.seriesId, let series = try? store.event(id: after.seriesId) else { return nil }
            return "This date can no longer be found, but its series is still in \(calendarName(series)). A later change may have moved the date "
                + "or made it part of another series. Change it there."
        }
        guard entry.action == "edit", case let .event(before)? = entry.before else { return nil }
        do { _ = try oldVersion(before, after: after, now: now, span: entry.span) } catch let refusal as UndoRefusal { return refusal.message } catch { return nil }
        return nil
    }

    private func calendarName(_ event: EventSnapshot) -> String {
        store.calendars().first { $0.id == event.calendarId }.map { "\"\(VisibleText.short($0.title))\"" } ?? "the calendar"
    }

    /// `before`, as it goes onto the event that is there now. When that is another occurrence than the change left behind,
    /// or an event that did not repeat then, the days and the repeat stay as they are now: the old version moves to them.
    private func oldVersion(_ before: EventSnapshot, after: EventSnapshot, now: EventSnapshot, span: Span?) throws -> EventSnapshot {
        var old = before
        old.id = now.id
        // One date of a series is still that date, also when its identifier is another one now.
        guard now.id != after.id, !(span == .this && before.isRecurring && after.isRecurring) else { return old }
        old.seriesId = now.seriesId
        // The change added the repeat, or somebody took it away since: then the old version has everything.
        guard now.isRecurring, before.recurrence != nil || after.recurrence == nil else { return old }

        func calendar(_ event: EventSnapshot) -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = event.allDay ? .current : event.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
            return calendar
        }
        func date(_ event: EventSnapshot) -> DateComponents { calendar(event).dateComponents([.year, .month, .day], from: event.start) }
        var plain = Calendar(identifier: .gregorian)
        plain.timeZone = TimeZone(secondsFromGMT: 0)! // No clock change here can make a day shorter.
        let days = plain.dateComponents([.day], from: date(after), to: date(now)).day ?? 0
        if days == 0, before.recurrence != nil { return old }
        // The change moved the date too. Only repeats in days or weeks keep the distance between the old and the new date.
        if days != 0, date(before) != date(after), let repeats = now.recurrence {
            let step = repeats.frequency == "daily" ? repeats.interval : repeats.frequency == "weekly" ? 7 * repeats.interval : 0
            guard step > 0, days % step == 0 else {
                throw UndoRefusal(message: "The change moved this series to another day, and it begins on yet another one now, so cal-gate cannot tell "
                    + "its old dates. The series is still in \(calendarName(now)); change it there.")
            }
        }
        old.start = calendar(before).date(byAdding: .day, value: days, to: before.start) ?? before.start
        old.end = calendar(before).date(byAdding: .day, value: days, to: before.end) ?? before.end
        old.recurrence = now.recurrence

        let refusal = UndoRefusal(message: "The repeat was changed, and then this series was moved or its first date was deleted, so cal-gate cannot "
            + "tell its old dates. The series is still in \(calendarName(now)); change it there.")
        guard before.recurrence == after.recurrence else {
            // An end moves along when a series gets other times; any other change of the rule would need the old first date.
            var rule = before.recurrence, changed = after.recurrence
            rule?.end = nil
            changed?.end = nil
            guard rule == changed else { throw refusal }
            old.recurrence?.end = before.recurrence?.end
            return old
        }
        switch RepeatShift(now, EventFields(start: old.start, end: old.end, allDay: old.allDay, timeZone: old.allDay ? nil : old.timeZone ?? "")) {
        case .unchanged: break
        case let .moved(repeats):
            // The same weekdays before and after the change, but the first date is on another one: which it was is not known.
            // An event that did not repeat then had none: when only its own weekday was added since, that moves along.
            guard repeats.daysOfWeek == now.recurrence?.daysOfWeek
                || before.recurrence == nil && now.recurrence?.daysOfWeek == [calendar(now).component(.weekday, from: now.start)] else { throw refusal }
            old.recurrence = repeats
        case .impossible: throw refusal
        }
        return old
    }

    /// The question when a change is undone on more, or on other dates, than it left behind.
    private func seriesQuestion(_ entry: LogEntry, _ now: ItemSnapshot) -> String? {
        guard case let .event(after)? = entry.after, case let .event(now) = now, now.id != after.id else { return nil }
        // Only that one date is written; see `oldVersion`.
        if entry.span == .this, after.isRecurring, case let .event(before)? = entry.before, before.isRecurring { return nil }
        let what = !after.isRecurring ? "This event repeats now." : now.isRecurring
            ? "This repeating event was moved, or its first date was deleted." : "This event was moved and does not repeat any more."
        guard now.isRecurring else { return "\(what) Undoing \(entry.action == "create" ? "deletes it" : "removes the later changes")." }
        switch entry.action {
        case "create": return "\(what) Undoing deletes all its dates."
        case "move": return "\(what) Undoing moves all its dates back."
        default:
            if case let .event(before)? = entry.before, before.recurrence == nil, after.recurrence != nil {
                return "\(what) Undoing removes the repeat, so only one date stays."
            }
            if case let .event(before)? = entry.before, before.recurrence != nil, !after.isRecurring {
                return "\(what) Undoing brings back the old repeat in place of the present one."
            }
            return "\(what) Undoing puts the old version back on all dates that are there now; \(after.isRecurring ? "deleted dates stay deleted" : "the repeat stays")."
        }
    }

    /// Says which dates that were changed on their own still have a part of a change that was undone on their series, or nil.
    private func leftBehind(_ entry: LogEntry, _ restored: ItemSnapshot?) -> String? {
        guard entry.action == "edit", case let .event(before)? = entry.before, case let .event(after)? = entry.after,
              case let .event(restored)? = restored, restored.isRecurring, seriesLevel(entry) || !after.isRecurring,
              let changed = try? store.changedOccurrences(id: restored.id) else { return nil }
        let left = changed.filter { date in
            func has<T: Equatable>(_ value: KeyPath<EventSnapshot, T>) -> Bool {
                before[keyPath: value] != after[keyPath: value] && date[keyPath: value] == after[keyPath: value]
            }
            return date.id != restored.id && (has(\.title) || has(\.location) || has(\.notes) || has(\.url) || has(\.alarms) || has(\.availability)
                || has(\.tags) || has(\.status) || has(\.privacy) || has(\.priority) || has(\.color))
        }
        guard !left.isEmpty else { return nil }
        return "Dates that were changed on their own keep their version, which can still have a part of the undone change. Check them: "
            + describeDates(left.sorted { $0.start < $1.start }) + "."
    }

    /// Undo of a create deletes its series, but not a later part that another change made a series of its own. Says where
    /// that part is, or nil.
    private func splitOff(_ entry: LogEntry) -> String? {
        guard entry.action == "create", case let .event(created)? = entry.after, created.isRecurring else { return nil }
        let parts = ((try? persistence.log(since: entry.time)) ?? []).compactMap { later -> EventSnapshot? in
            guard later.action != "undo", case let .event(before)? = later.before, before.seriesId == created.seriesId,
                  case let .event(after)? = later.after, after.seriesId != created.seriesId else { return nil }
            return try? store.event(id: after.seriesId)
        }
        guard let part = parts.min(by: { $0.start < $1.start }) else { return nil }
        return "A later change made the dates from \(describeWhen(part.start)) on a series of its own. They are still in \(calendarName(part)); "
            + "delete them there if you do not want them."
    }

    func describeDates(_ events: [EventSnapshot]) -> String {
        events.prefix(10).map { describeWhen($0.start) }.joined(separator: "; ") + (events.count > 10 ? "; and \(events.count - 10) more" : "")
    }

    /// True when the store says that the item a change left behind does not exist. An item that cannot be read is not gone.
    private func isGone(_ entry: LogEntry) -> Bool {
        guard entry.action != "delete", let after = entry.after else { return false }
        func missing(_ read: () throws -> Void) -> Bool {
            do { try read() } catch StoreError.notFound { return true } catch { return false }
            return false
        }
        switch after {
        case let .event(event):
            return missing { if try eventNow(entry) == nil { throw StoreError.notFound(event.id) } }
        case let .reminder(reminder): return missing { _ = try store.reminder(id: reminder.id) }
        }
    }

    /// After `preflight`. `checked` is what it found, which must still be the same.
    private func undoLocked(_ entry: LogEntry, by: String, checked: Checked, ignoresCount: Bool = false) throws -> UndoOutcome {
        if let message = refusal(for: entry) {
            return .failed(message)
        }
        if let outcome = interruptionOutcome(entry, force: true) ?? interruptedUndoOutcome(entry, force: true) {
            return outcome
        }

        // Logged before the store write, like a change: a crash mid-undo leaves an incomplete entry.
        var undoEntry = LogEntry(
            id: Identifiers.random(prefix: "l_"),
            time: clock(),
            agent: AgentIdentity(label: "human"),
            requestId: entry.requestId,
            batchIndex: entry.batchIndex,
            action: "undo",
            kind: entry.kind,
            calendarId: entry.calendarId,
            title: entry.title,
            span: entry.span,
            // As it is now, so that later changes overwritten by this undo stay in the log.
            before: entry.after.map { itemNow(entry) ?? $0 },
            after: nil,
            undoneBy: by,
            completed: false,
            undoes: entry.id)
        try persistence.append(undoEntry)

        let restored: ItemSnapshot?
        do {
            restored = try restoreItem(for: entry, checked.items[entry.id], checked.dates, ignoresCount: ignoresCount)
        } catch let refusal as UndoRefusal {
            try? persistence.delete(undoEntry.id)
            return .failed(refusal.message)
        } catch let error as StoreError where error.isUncertain {
            throw error // The undo entry stays, incomplete: the undo may have happened.
        } catch {
            try? persistence.delete(undoEntry.id)
            throw error
        }

        // The store change has happened, so failed log writes are reported as warnings, never as a failed undo.
        undoEntry.after = restored
        undoEntry.completed = true
        var warnings = [leftBehind(entry, restored), splitOff(entry)].compactMap { $0 }
        do {
            try persistence.update(undoEntry)
        } catch {
            warnings.append("The undo was made, but its log entry could not be completed: \(describe(error)). Check the item before undoing again.")
        }
        do {
            // Not `entry`, which can have the ID that its item got since.
            if var original = try persistence.logEntry(entry.id) {
                original.undoneBy = by
                original.undoneAt = clock()
                try persistence.update(original)
            }
        } catch {
            warnings.append("The undo was made, but the original change could not be marked undone: \(describe(error)). Do not undo it again.")
        }
        notifyUpdate()
        return .done([undoEntry], warnings: warnings)
    }

    /// Why `entry` cannot be undone at all, judged from the log alone. Checked before anything changes.
    private func refusal(for entry: LogEntry) -> String? {
        if isUndone(entry) { return "This change was already undone." }
        if entry.action == "undo" { return "An undo cannot be undone." }
        switch entry.action {
        case "create":
            guard entry.after == nil else { return nil }
            return entry.completed
                ? noOldVersion
                : "cal-gate does not know if this item was added, so it cannot undo this. Look for it in Calendar or Reminders and delete it there."
        case "edit", "complete", "uncomplete":
            if case let .event(before)? = entry.before, unclear(entry), before.calendarId != entry.calendarId { return interruptedMoveMessage }
            return entry.before == nil ? noOldVersion : nil
        case "move":
            guard entry.before != nil else { return noOldVersion }
            if unclear(entry) { return interruptedMoveMessage }
            if case .event? = entry.after { return nil }
            return noOldVersion
        case "delete":
            return entry.before == nil ? noOldVersion : nil
        default:
            return "cal-gate cannot undo this kind of change."
        }
    }

    /// True when nobody knows what the change left behind.
    private func unclear(_ entry: LogEntry) -> Bool { !entry.completed && entry.after == nil }

    /// Outcome for an entry whose store change may not have happened, or nil when undo may go ahead.
    private func interruptionOutcome(_ entry: LogEntry, force: Bool) -> UndoOutcome? {
        guard !entry.completed else { return nil }
        if let problem = interruptionProblem(entry) { return .failed(problem) }
        // The question about an interrupted undo of a delete says more.
        return force || (entry.action == "delete" && interruptedUndo(of: entry)) ? nil : conflictOutcome(for: entry)
    }

    /// Why an incomplete change cannot be undone, judged from the item as it is now, or nil.
    /// - A delete whose item still exists never happened. One that cannot be read may exist, so it is not recreated.
    /// - A change to a series from some occurrence on may have split it. Only while that occurrence is the first one of its
    ///   series is there one series, which can be put back as a whole.
    private func interruptionProblem(_ entry: LogEntry) -> String? {
        guard !entry.completed, let before = entry.before else { return nil }
        do {
            switch before {
            case let .event(event) where entry.action == "delete": _ = try store.event(id: event.id)
            case let .reminder(reminder) where entry.action == "delete": _ = try store.reminder(id: reminder.id)
            case let .event(event) where entry.after == nil && event.isRecurring && entry.span == .future:
                return try store.event(id: event.id).start == store.event(id: event.seriesId).start ? nil : interruptedSeriesMessage
            default: return nil
            }
            return "The delete never happened; nothing to undo."
        } catch StoreError.notFound {
            return entry.action == "delete" ? nil : interruptedSeriesMessage
        } catch {
            return "cal-gate cannot read the item now, so it cannot tell whether the change was made; try again (\(describe(error)))"
        }
    }

    /// Why `entry` can never be undone, even by force, or nil. Used by batch undo to skip such entries.
    private func neverUndoable(_ entry: LogEntry) -> String? {
        if let message = refusal(for: entry) {
            return message
        }
        // Force answers the question that was shown, which may have been about another item of the request.
        if entry.action == "delete", interruptedUndo(of: entry) {
            return "an earlier undo may already have brought it back; undo this change on its own"
        }
        return interruptionProblem(entry) ?? unreachable(entry)
    }

    /// True when an undo of `entry` was completed. The original entry may not show it when marking it failed.
    private func isUndone(_ entry: LogEntry) -> Bool {
        if entry.undoneAt != nil { return true }
        let log = (try? persistence.log(since: .distantPast)) ?? []
        return log.contains { $0.undoes == entry.id && $0.completed }
    }

    /// True when a crash interrupted an undo of `entry`: its undo entry was written but never completed.
    private func interruptedUndo(of entry: LogEntry) -> Bool {
        let log = (try? persistence.log(since: .distantPast)) ?? []
        return log.contains { $0.undoes == entry.id && !$0.completed }
    }

    /// Outcome when an earlier undo of `entry` was interrupted, or nil when undo may go ahead. An interrupted
    /// undo of a delete may already have recreated the item, so the question says that a second copy is possible.
    /// Force is the user's answer to it: an item that is there twice is better than one that is lost.
    private func interruptedUndoOutcome(_ entry: LogEntry, force: Bool) -> UndoOutcome? {
        guard !force, interruptedUndo(of: entry) else { return nil }
        guard entry.action == "delete" else { return conflictOutcome(for: entry, message: nil) }
        let found = entry.before.flatMap(itemLike)
        return .conflict(entryId: entry.id, current: found, expected: nil, message: found == nil ? interruptedDeleteMessage : recreatedMessage)
    }

    /// An item with the same title and times. A recreated one has a new identifier, so nothing else tells.
    private func itemLike(_ snapshot: ItemSnapshot) -> ItemSnapshot? {
        switch snapshot {
        case let .event(old):
            let near = try? store.events(from: old.start, to: max(old.end, old.start + 1), calendarIds: [old.calendarId])
            return near?.first { $0.title == old.title && persisted($0.start) == persisted(old.start) && persisted($0.end) == persisted(old.end) }
                .map { .event($0) }
        case let .reminder(old):
            let list = try? store.reminders(calendarIds: [old.calendarId], filter: .all)
            return list?.first { $0.title == old.title && $0.due.map { persisted($0.date) } == old.due.map { persisted($0.date) } }.map { .reminder($0) }
        }
    }

    /// A conflict for `entry`, showing the item as it is now and as the agent's change left it.
    private func conflictOutcome(for entry: LogEntry, message: String? = nil) -> UndoOutcome {
        .conflict(entryId: entry.id, current: itemNow(entry), expected: entry.after, message: message)
    }

    /// Undoing the creation of a recurring series, or a change made with span future, rewrites the series from
    /// the change's occurrence onward. Returns a conflict when an occurrence was modified after the logged change
    /// by something other than cal-gate's own logged writes: undo would silently overwrite that edit.
    ///
    /// Deliberately conservative: an occurrence conflicts when its `lastModified` is later than the entry's own
    /// `after.lastModified`, whoever changed it. The only exception is a change from the same set of entries being
    /// undone together (one request, reverted newest first). Later agent changes therefore also ask for
    /// confirmation; a timestamp cannot tell an agent's edit from the user's edit made before it.
    ///
    /// `dates`: these, and all that were changed on their own, also the ones that have no time of change. Nil when those could not be read.
    private func seriesConflict(_ entry: LogEntry, undoneTogether: Set<String>, _ checked: Checked) throws -> (conflict: UndoOutcome, dates: [EventSnapshot]?)? {
        guard entry.kind == .event, seriesLevel(entry),
              case let .event(after)? = entry.after, after.recurrence != nil
        else { return nil }
        let log = (try? persistence.log(since: .distantPast)) ?? []
        let logged = Set(log.filter { undoneTogether.contains($0.id) }.compactMap { other -> Date? in
            guard case let .event(snapshot)? = other.after, snapshot.seriesId == after.seriesId,
                  let stamp = snapshot.lastModified
            else { return nil }
            return persisted(stamp)
        })
        let entryStamp = persisted(after.lastModified ?? entry.time)
        let anchor = after.start
        // The scan runs to the rule's end date, or five years ahead when the series has no end.
        let horizon = after.recurrence?.end ?? anchor.addingTimeInterval(5 * 365 * 86_400)
        // Occurrences can be dragged far from their slot, so query a year either side and judge each one by its
        // original slot (the `@epoch` in its id), not by where it sits now.
        let year: TimeInterval = 366 * 86_400
        var later = EventReading()
        try store.read(from: anchor - year, to: max(horizon, anchor) + year, calendarIds: [after.calendarId], into: &later)
        let hasGaps = series(entry).contains { checked.dates[$0].map { $0 == nil } ?? false } || !(later.unread.isEmpty && later.partial.isEmpty && later.unreadable.isEmpty && later.unclear.isEmpty)
        let own = checked.items[entry.id].flatMap { item -> [EventSnapshot]? in
            guard case let .event(now) = item else { return nil }
            return checked.dates[now.seriesId] ?? nil
        }
        var modified = later.events.filter { occurrence in
            guard occurrence.seriesId == after.seriesId, occurrence.id != after.id, originalStart(occurrence) >= anchor,
                  let stamp = occurrence.lastModified
            else { return false }
            let key = persisted(stamp)
            return key > entryStamp && !logged.contains(key)
        }
        // A new series has no dates changed on their own, so each one changed later, also when the other app saved a wrong time of change or none.
        if entry.action == "create" {
            let known = Set(modified.map(\.id))
            modified += (own ?? []).filter { $0.id != $0.seriesId && $0.id != after.id && !known.contains($0.id) }
        }
        modified.sort { ($0.start, $0.id) < ($1.start, $1.id) }
        guard var first = modified.first else {
            guard hasGaps else { return nil }
            return (conflictOutcome(for: entry, message: "cal-gate could not read everything in this calendar, so it cannot tell whether other dates of this "
                + "repeating event changed later. Undoing overwrites such changes."), own)
        }
        // Stands for all of them, so that another change to any of them asks again (`same`).
        first.lastModified = modified.compactMap(\.lastModified).max()
        let dates = describeDates(modified)
        return (.conflict(
            entryId: entry.id, current: .event(first), expected: entry.after,
            message: "\(modified.count) date\(modified.count == 1 ? "" : "s") of this repeating event changed later, by you or by an agent: \(dates). Undoing overwrites \(modified.count == 1 ? "that change" : "those changes")."
                + (hasGaps ? " cal-gate could not read everything in this calendar, so there may be more." : "")), own.map { $0 + modified })
    }

    /// The question about dates changed on their own when the series is only there by a change that got no clear answer, or
    /// by a later one. `seriesConflict` compares with the series that the change left behind, and there is none then.
    private func ownDatesQuestion(_ entry: LogEntry, _ checked: Checked) -> (conflict: UndoOutcome, dates: [EventSnapshot]?)? {
        if seriesLevel(entry), case let .event(after)? = entry.after, after.recurrence != nil { return nil }
        guard case let .event(now)? = checked.items[entry.id], rewritesSeries(entry, now), let noted = checked.dates[now.seriesId] else { return nil }
        // Without the series itself, which only the store compares.
        guard let dates = noted?.filter({ $0.id != $0.seriesId }) else {
            return (conflictOutcome(for: entry, message: "cal-gate could not read which dates of this repeating event were changed on their own. "
                + "Undoing can change or remove them."), nil)
        }
        guard var first = dates.min(by: { ($0.start, $0.id) < ($1.start, $1.id) }) else { return nil }
        first.lastModified = dates.compactMap(\.lastModified).max() // As in `seriesConflict`.
        return (.conflict(entryId: entry.id, current: .event(first), expected: entry.after,
                         message: "\(dates.count) date\(dates.count == 1 ? " of this repeating event was changed on its" : "s of this repeating event were changed on their") own: "
                             + "\(describeDates(dates.sorted { $0.start < $1.start })). Undoing can change or remove \(dates.count == 1 ? "it" : "them")."), noted)
    }

    /// The occurrence's original slot from its `<id>@<epoch>` identifier, or its start when the id has none.
    private func originalStart(_ e: EventSnapshot) -> Date {
        if let at = e.id.lastIndex(of: "@"), let epoch = Double(e.id[e.id.index(after: at)...]) {
            return Date(timeIntervalSince1970: epoch)
        }
        return e.start
    }

    func describeWhen(_ date: Date) -> String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short
        return f.string(from: date)
    }

    /// `date` as it reads back from the persisted JSON form, so log values and live store values compare equal.
    private func persisted(_ date: Date) -> Date {
        JSONCoding.normalized(PersistedDate(date: date))?.date ?? date
    }

    /// True when undoing `entry` rewrites the series rather than one occurrence: a create, a span-future change,
    /// or a change to the recurrence rule (restored at series level, see `restoreItem`).
    private func seriesLevel(_ entry: LogEntry) -> Bool {
        if entry.action == "create" || entry.span == .future { return true }
        guard case let .event(before)? = entry.before, case let .event(after)? = entry.after else { return false }
        // One date of a series cannot change the repeat. Entries of older versions have none for a date changed on its own.
        return before.recurrence != after.recurrence && !(before.isRecurring && after.isRecurring)
    }

    /// True when undoing `entry` writes more than one date of what is there `now`, which can also repeat only since the change.
    private func rewritesSeries(_ entry: LogEntry, _ now: EventSnapshot) -> Bool {
        if seriesLevel(entry) { return true }
        // Without a clear answer nobody knows what the change left behind, but it can have added the repeat.
        guard now.isRecurring, case let .event(left)? = entry.after ?? entry.before else { return false }
        return !left.isRecurring
    }

    /// The IDs of the date that an undo wrote, when it wrote that one only and no other date of the series; else nil.
    private func onlyDate(_ entry: LogEntry, _ checked: ItemSnapshot?, _ outcome: UndoOutcome) -> Set<String>? {
        // Undo of a delete adds an event of its own.
        if entry.action != "delete" { guard case let .event(now)? = checked, !rewritesSeries(entry, now) else { return nil } }
        guard case let .done(added, _) = outcome else { return nil }
        return Set(([entry.before, entry.after] + added.map(\.after)).compactMap { if case let .event(event)? = $0 { return event.id } else { return nil } })
    }

    /// What an undo is compared with after an earlier one of the same request changed its item: the item as it is now,
    /// or `last` when people were invited since, which then stops it. So does nil: nobody could compare the item before.
    private func goesOn(_ entry: LogEntry, from last: ItemSnapshot?) -> ItemSnapshot? {
        guard let last, let now = itemNow(entry) else { return last }
        return Engine.hasNewGuests(now, since: last) ? last : now
    }

    /// The same right after an undo that left `last`: the item must still be that, or what the older change left. Anything else was
    /// changed by somebody in between, and stops the older undo.
    private func goesOn(_ entry: LogEntry, exactly last: ItemSnapshot) -> ItemSnapshot? {
        guard let now = itemNow(entry), !Engine.hasNewGuests(now, since: last) else { return last }
        // Another date of the series stands for it now. Its dates are compared apart.
        guard key(now) == key(last) else { return now }
        return sameWritableState(now, last) || entry.after.map({ sameWritableState(now, $0) }) == true ? now : last
    }

    /// `entry` with the ID that its item has now, when cal-gate gave it another one since: an event moved to another calendar and
    /// back, or an item that was deleted and brought back. When it is still in another calendar, `movedTo` is its key there.
    private func followed(_ entry: LogEntry, _ log: [LogEntry]) -> (entry: LogEntry, movedTo: String?) {
        guard entry.action != "undo", let left = entry.after, let position = log.firstIndex(where: { $0.id == entry.id }) else { return (entry, nil) }
        func calendar(_ item: ItemSnapshot) -> String {
            switch item { case let .event(event): return event.calendarId; case let .reminder(reminder): return reminder.calendarId }
        }
        /// An event that did not repeat then can since: its first date stands for it.
        func series(_ item: ItemSnapshot) -> String? {
            guard case let .event(event) = item, event.isRecurring else { return nil }
            return "event:\(event.seriesId)"
        }
        var isDate = false
        if case let .event(event) = left { isDate = event.isRecurring }
        var now = left
        lazy var deletes = Dictionary(log.filter { $0.action == "delete" }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for later in log[(position + 1)...] where later.completed {
            guard let to = later.after else { continue }
            guard key(to) != key(now) else { now = to; continue }
            if let from = later.before {
                // For an event that did not repeat then, any date stands for all of it: the first one can be deleted since.
                guard key(from) == key(now) || series(from) == key(now) || !isDate && series(from) ?? key(from) == series(now) ?? key(now), calendar(from) != calendar(to) else { continue }
            } else {
                // Dates of a series get no ID of their own back.
                guard let undoes = later.undoes, let deleted = deletes[undoes]?.before, key(deleted) == key(now) else { continue }
                if case let .event(event) = deleted, event.isRecurring { continue }
            }
            now = to
        }
        guard key(now) != key(left) else { return (entry, nil) }
        guard calendar(now) == calendar(left) else {
            // As the entry of the change that moved it has its ID: see below.
            return (entry, isDate ? key(now) : series(now) ?? key(now))
        }
        var entry = entry
        switch (left, now) {
        case (.event(var after), let .event(now)):
            if case .event(var before)? = entry.before, before.seriesId == after.seriesId {
                (before.id, before.seriesId) = (before.isRecurring ? now.id : now.seriesId, now.seriesId)
                entry.before = .event(before)
            }
            // Without a repeat then, the ID stays that of all of it, so that undo sees that it repeats only since.
            (after.id, after.seriesId) = (after.isRecurring ? now.id : now.seriesId, now.seriesId)
            entry.after = .event(after)
        case (.reminder(var after), let .reminder(now)):
            if case .reminder(var before)? = entry.before {
                before.id = now.id
                entry.before = .reminder(before)
            }
            after.id = now.id
            entry.after = .reminder(after)
        default: break
        }
        return (entry, nil)
    }

    /// The series an entry belongs to, or its reminder. With `checked` also by the ID it has now, which can be another one than in the log.
    private func series(_ entry: LogEntry, _ checked: Checked? = nil) -> Set<String> {
        Set([entry.before, entry.after, checked?.items[entry.id]].compactMap { item in
            switch item {
            case let .event(event)?: return event.seriesId
            case let .reminder(reminder)?: return reminder.id
            case nil: return nil
            }
        })
    }

    /// Makes the store change that reverses `entry`. Refusals are thrown before anything changes.
    ///
    /// `checked` is the item the conflict check found. Somebody can change it on the server meanwhile, or invite people,
    /// and undo would overwrite that, or write to them, without a question.
    ///
    /// `ignoresCount` as for `checkedItem`: another date of the series was undone before.
    private func restoreItem(for entry: LogEntry, _ checked: ItemSnapshot?, _ dates: [String: [EventSnapshot]?], ignoresCount: Bool) throws -> ItemSnapshot? {
        let isEvent: Bool
        if case .reminder? = entry.after ?? entry.before { isEvent = false } else { isEvent = true }
        let changed = UndoRefusal(message: "The \(isEvent ? "event" : "reminder") changed just now, so it was left as it is. Look at it and try again.")
        func isStill(_ now: EventSnapshot, _ checked: ItemSnapshot) -> Bool {
            sameWritableState(Engine.comparable(.event(now), ignoresCount), Engine.comparable(checked, ignoresCount))
                && !Engine.hasNewGuests(.event(now), since: checked)
        }
        /// The event as it is now, compared with the one that was checked.
        func current() throws -> EventSnapshot? {
            let now = try eventNow(entry)
            // Without `checked` it could not be found or read then, so nobody compared it.
            guard let checked else { if now == nil { return nil } else { throw changed } }
            guard let now, isStill(now, checked) else { throw changed }
            return now
        }
        /// The same for a reminder. The store compares it once more with what it is about to write.
        func currentReminder(_ id: String) throws -> ReminderSnapshot {
            let now = try store.reminder(id: id)
            guard let checked, sameWritableState(.reminder(now), checked) else { throw changed }
            return now
        }
        /// What a write to `id` is based on. The store compares it once more.
        func base(_ id: String, _ now: EventSnapshot?) throws -> EventSnapshot {
            if let now, now.id == id, case let .event(left)? = entry.after ?? entry.before, left.id == id { return now }
            let item = try store.event(id: id)
            if let now, Engine.hasNewGuests(.event(item), since: .event(now)) || item.id == now.id && !isStill(item, .event(now)) { throw changed }
            return item
        }
        /// The dates changed on their own that this undo would take along.
        func others(_ now: EventSnapshot?) -> [EventSnapshot]? {
            // An event that does not repeat (any more) has none. Undo of a newer change can have taken the repeat away.
            guard let now, now.isRecurring, rewritesSeries(entry, now) else { return nil }
            return dates[now.seriesId] ?? nil
        }
        switch entry.action {
        case "create":
            guard let after = entry.after else { throw UndoRefusal(message: "no snapshot to undo from") }
            switch after {
            case let .event(event):
                let now = try current()
                guard event.recurrence != nil || now?.isRecurring == true else {
                    try store.deleteEvent(id: event.id, span: .this, checked: base(event.id, now), dates: nil)
                    return nil
                }
                try store.deleteEvent(id: event.seriesId, span: .future, checked: base(event.seriesId, now), dates: others(now))
                if let rest = try? store.event(id: event.seriesId) {
                    throw StoreError.uncertain("some dates of this repeating event are still in \(calendarName(rest)); delete them there")
                }
            case let .reminder(reminder):
                try store.deleteReminder(id: reminder.id, checked: currentReminder(reminder.id))
            }
            return nil

        case "edit", "move", "complete", "uncomplete":
            guard let before = entry.before else { throw UndoRefusal(message: "no snapshot to restore") }
            switch before {
            case let .event(event):
                let now = try current()
                if entry.action == "move" {
                    guard case let .event(after)? = entry.after else { throw EngineError.notFound(entry.id) }
                    // A repeating event moves as a whole, also one that did not repeat when it was moved.
                    let span = now?.isRecurring == true && !after.isRecurring ? .future : entry.span ?? .this
                    let id = now?.id ?? after.id
                    return .event(try store.updateEvent(id: id, EventFields(calendarId: event.calendarId), span: span, checked: base(id, now), dates: others(now)))
                }
                // The item may have a new identifier now (calendar change, or a future-span split), so
                // restore onto the ID the agent's change left behind.
                var target = event
                var span = entry.span ?? .this
                // Without `after`, a repeat the change may have added shows on the event as it is now.
                if case let .event(after)? = entry.after ?? (event.isRecurring ? nil : now.map { .event($0) }) {
                    target.id = after.id
                    if let now { target = try oldVersion(event, after: after, now: now, span: entry.span) }
                    if entry.span == .this, event.isRecurring, after.isRecurring {
                        span = .this
                        // Somebody took the repeat away since. Undo of one date does not bring it back.
                        if now?.isRecurring == false {
                            target.recurrence = nil
                            target.isRecurring = false
                        }
                    } else if event.recurrence != after.recurrence || target.id != after.id {
                        // The recurrence rule belongs to the series, so it is restored at series level. So is everything
                        // when the series is there by another occurrence, or when the event repeats only since then.
                        span = .future
                    } else if event.recurrence == nil && after.recurrence == nil {
                        span = .this
                    }
                }
                return .event(try store.restoreEvent(target, span: span, checked: base(target.id, now), dates: others(now)))
            case let .reminder(reminder):
                var target = reminder
                if case let .reminder(after)? = entry.after {
                    target.id = after.id
                }
                return .reminder(try store.restoreReminder(target, checked: currentReminder(target.id)))
            }

        case "delete":
            guard let before = entry.before else { throw UndoRefusal(message: "no snapshot to recreate from") }
            switch before {
            case var .event(event):
                if entry.span == .this {
                    event.recurrence = nil
                    event.isRecurring = false
                }
                return .event(try store.recreateEvent(event))
            case let .reminder(reminder):
                return .reminder(try store.recreateReminder(reminder))
            }

        default:
            throw UndoRefusal(message: "cannot undo action \(entry.action)")
        }
    }

    /// Returns a conflict when the item no longer matches what the agent's change left behind.
    private func conflictOutcome(_ entry: LogEntry, _ current: ItemSnapshot?, _ expected: ItemSnapshot) -> UndoOutcome? {
        guard let current, sameWritableState(current, expected) else {
            return .conflict(entryId: entry.id, current: current, expected: expected, message: current.flatMap { seriesQuestion(entry, $0) })
        }
        return nil
    }

    /// Kind and ID of the item a change touched, taken from its snapshots.
    private func itemKey(_ entry: LogEntry) -> String? {
        (entry.after ?? entry.before).map(key)
    }

    private func key(_ snapshot: ItemSnapshot) -> String {
        switch snapshot {
        case let .event(event): return "event:\(event.id)"
        case let .reminder(reminder): return "reminder:\(reminder.id)"
        }
    }

    private func currentItem(matching snapshot: ItemSnapshot) -> ItemSnapshot? {
        switch snapshot {
        case let .event(event):
            return (try? store.event(id: event.id)).map { .event($0) }
        case let .reminder(reminder):
            return (try? store.reminder(id: reminder.id)).map { .reminder($0) }
        }
    }

    /// Compares snapshots ignoring `lastModified`. Both sides go through the persisted JSON form first,
    /// so sub-millisecond date precision in live store values does not read as a change.
    func sameWritableState(_ lhs: ItemSnapshot, _ rhs: ItemSnapshot) -> Bool {
        switch (lhs, rhs) {
        case let (.event(left), .event(right)):
            return EventSnapshot.sameValues(left, right)
        case let (.reminder(left), .reminder(right)):
            return ReminderSnapshot.sameValues(left, right)
        default:
            return false
        }
    }
}

/// Wraps a date so it can go through the persisted JSON form on its own.
private struct PersistedDate: Codable {
    let date: Date
}
