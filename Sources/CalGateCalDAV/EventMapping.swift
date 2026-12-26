import CalGateCore
import Foundation

/// How a VEVENT writes its times: in UTC, in a named zone (TZID), or floating (local wherever you are).
enum DateForm: Equatable {
    case utc
    case zone(TimeZone)
    /// A TZID that is not an IANA name, kept as the event spells it. The zone is the one it stands for, or the Mac's
    /// when cal-gate does not know it; `CalDAVStore.update` then refuses to change times.
    case named(TimeZone, String)
    case floating

    /// The zone dates are computed in.
    var calendarZone: TimeZone {
        switch self {
        case .utc: return TimeZone(identifier: "UTC")!
        case .zone(let z), .named(let z, _): return z
        case .floating: return .current
        }
    }

    /// The name shown in snapshots: the IANA name, a TZID cal-gate does not know as it is, "UTC", or nil for floating times (as EventKit reports them).
    var name: String? {
        switch self {
        case .utc: return "UTC"
        case .zone(let z): return z.identifier
        case .named(_, let tzid): return ICalTimeZone.resolve(tzid)?.identifier ?? tzid
        case .floating: return nil
        }
    }

    /// From an agent's `timeZone` field: "" means floating, UTC or GMT means UTC.
    init(fieldValue: String) throws {
        if fieldValue.isEmpty { self = .floating; return }
        if ["UTC", "GMT", "Etc/UTC"].contains(fieldValue) { self = .utc; return }
        guard let zone = TimeZone(identifier: fieldValue) else { throw StoreError.invalid("unknown time zone \(fieldValue)") }
        self = .zone(zone)
    }

    /// When the clock goes back, an hour happens twice, and a time in a zone means the first one. A time in the second one is
    /// written in UTC. (A floating time has no such choice: it is what the clock shows.)
    func property(_ name: String, _ date: Date, allDay: Bool) -> ICalProperty {
        let property = plain(name, date, allDay: allDay)
        if allDay || self == .floating { return property }
        guard let read = ICal.date(property), abs(read.date.timeIntervalSince(date)) >= 1 else { return property }
        return ICal.dateProperty(name, date, allDay: false, timeZone: nil)
    }

    private func plain(_ name: String, _ date: Date, allDay: Bool) -> ICalProperty {
        if allDay { return ICal.dateProperty(name, date, allDay: true, timeZone: .current) }
        switch self {
        case .utc: return ICal.dateProperty(name, date, allDay: false, timeZone: nil)
        case .zone(let z): return ICal.dateProperty(name, date, allDay: false, timeZone: z)
        case .named(let z, let tzid):
            var p = ICal.dateProperty(name, date, allDay: false, timeZone: z)
            p.params["TZID"] = tzid
            return p
        case .floating:
            var p = ICal.dateProperty(name, date, allDay: false, timeZone: .current)
            p.params["TZID"] = nil
            return p
        }
    }
}

/// Reading and writing one VEVENT. Times follow EventKit conventions: an all-day event starts at local midnight and
/// ends one second before the following midnight (iCalendar stores the exclusive next day).
struct VEvent {
    let component: ICalComponent

    var uid: String? { component.text("UID") }
    var recurrenceId: ICalDate? { component.first("RECURRENCE-ID").flatMap { ICal.date($0) } }
    var startValue: ICalDate? { component.first("DTSTART").flatMap { ICal.date($0) } }
    var allDay: Bool { startValue?.allDay ?? false }
    var form: DateForm {
        guard let s = startValue, let p = component.first("DTSTART") else { return .zone(.current) }
        if s.isUTC { return .utc }
        if s.allDay { return .floating }
        guard let tzid = p.params["TZID"] else { return .floating }
        return TimeZone(identifier: tzid).map { .zone($0) } ?? .named(ICalTimeZone.resolve(tzid) ?? .current, tzid)
    }
    /// A time zone name among the event's dates that cal-gate does not know. They are read in the Mac's zone, which is
    /// a guess, so nothing may be computed from them and written back.
    var unknownZone: String? {
        ["DTSTART", "DTEND", "RECURRENCE-ID", "EXDATE", "RDATE"].flatMap(component.all).compactMap { $0.params["TZID"] }
            .first { ICalTimeZone.resolve($0) == nil }
    }
    var start: Date? { startValue?.date }
    /// The zone whose days and hours the repeat rule counts in.
    var dayZone: TimeZone { allDay ? .current : form.calendarZone }
    /// The time of day the event is written with. `start` is later when the clock skips that time on the first day.
    private var wall: DateComponents? {
        if allDay { return DateComponents(hour: 0, minute: 0, second: 0) }
        let digits = (component.first("DTSTART")?.value.trimmingCharacters(in: .whitespaces) ?? "").dropFirst(9).prefix(6).compactMap(\.wholeNumberValue)
        guard digits.count == 6 else { return nil }
        let time = DateComponents(hour: digits[0] * 10 + digits[1], minute: digits[2] * 10 + digits[3], second: digits[4] * 10 + digits[5])
        return time.hour! < 24 && time.minute! < 60 && time.second! < 60 ? time : nil
    }
    private var startIsSkipped: Bool {
        guard !allDay, let start, let wall else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = dayZone
        return calendar.dateComponents([.hour, .minute, .second], from: start) != wall
    }

    /// Exclusive end as stored (DTEND, or DTSTART + DURATION, or one day / zero length when neither is given).
    var exclusiveEnd: Date? {
        guard let start else { return nil }
        if let end = component.first("DTEND").flatMap({ ICal.date($0) }) { return end.date }
        if let d = component.first("DURATION").flatMap({ ICal.duration($0.value) }) { return start.addingTimeInterval(d) }
        return allDay ? Calendar.current.date(byAdding: .day, value: 1, to: start) : start
    }

    /// Length used to place expanded occurrences.
    var duration: TimeInterval { max(0, (exclusiveEnd ?? start ?? Date()).timeIntervalSince(start ?? Date())) }

    /// Calendar days an all-day event spans. Counted in days, not seconds, so it holds across a clock change.
    var dayCount: Int {
        guard let start, let end = exclusiveEnd else { return 1 }
        let cal = Calendar.current
        return max(1, CivilDay.number(of: end, cal) - CivilDay.number(of: start, cal))
    }

    /// How long every occurrence is.
    struct Length {
        let allDay: Bool, days: Int, duration: TimeInterval

        func exclusiveEnd(_ s: Date) -> Date {
            guard allDay, let end = Calendar.current.date(byAdding: .day, value: days, to: s) else { return s.addingTimeInterval(duration) }
            return Calendar.current.startOfDay(for: end)
        }

        /// As snapshots have it: a whole day ends with its last second.
        func end(_ s: Date) -> Date { allDay ? max(s, exclusiveEnd(s).addingTimeInterval(-1)) : exclusiveEnd(s) }
    }
    var length: Length { Length(allDay: allDay, days: allDay ? dayCount : 1, duration: duration) }

    /// Exclusive end of the occurrence starting at `s`.
    func exclusiveEnd(occurrence s: Date) -> Date { length.exclusiveEnd(s) }

    /// Writes the times of the occurrence at `at` into `other`, a copy of this event. `series`: a series goes on from there,
    /// so on a day when the clock skips its time of day it is written with that time all the same, and the later dates keep it.
    func place(_ at: Date, in other: ICalComponent, series: Bool) {
        let end = exclusiveEnd(occurrence: at)
        var first = form.property("DTSTART", at, allDay: allDay)
        var last = form.property("DTEND", end, allDay: allDay)
        var skipped = false
        if series, !allDay, !first.value.hasSuffix("Z"), let wall, let hour = wall.hour, let minute = wall.minute, let second = wall.second {
            var usual = first
            usual.value = first.value.prefix(9) + [hour, minute, second].map { ICal.pad($0, 2) }.joined()
            skipped = usual != first && Self.reads(usual, as: at)
            if skipped { first = usual }
        }
        // Next to a skipped or a repeated hour only a length says when it ends.
        if !allDay, skipped || !Self.reads(last, as: end) { last = ICalProperty("DURATION", ICal.formatDuration(end.timeIntervalSince(at))) }
        other.remove("DTEND")
        other.remove("DURATION")
        other.set(first)
        other.set(last)
    }

    /// False for a time without a zone in the second of the two hours when the clock goes back: it means the first one.
    private static func reads(_ property: ICalProperty, as date: Date) -> Bool {
        ICal.date(property).map { abs($0.date.timeIntervalSince(date)) < 1 } ?? false
    }

    var rule: RRule? { component.first("RRULE").flatMap { RRule($0.value, zone: form.calendarZone, allDay: allDay) } }

    func setRule(_ rule: RRule) {
        component.set(ICalProperty("RRULE", rule.format(zone: dayZone, floating: !allDay && form == .floating)))
    }

    /// The starts the rule makes from `from` to before `to`; with `lasting`, also earlier ones that are not over at `from`.
    func occurrences(from: Date, to: Date, lasting: Bool = false, excluding: [Date] = [], limit: Int = .max) -> [Date] {
        guard let rule, let start else { return [] }
        return rule.occurrences(start: start, duration: lasting ? duration : 0, zone: dayZone, windowStart: from, windowEnd: to,
                                exdates: excluding, wall: wall, wholeDays: lasting && allDay ? dayCount : nil, limit: limit)
    }

    /// COUNT as each occurrence reports it: the occurrences from that one on, deleted ones included. An undo restores or
    /// recreates the series from that occurrence (a future-span change splits it there), so this is the number to bring back.
    func counts(from occurrences: [Date]) -> [Int]? {
        guard let rule, let count = rule.count, let start else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = dayZone
        let wanted = occurrences.map { CivilDay.number(of: $0, calendar) }
        let days = rule.days(from: CivilDay.number(of: start, calendar), last: wanted.max() ?? 0)
        return wanted.map { day in
            // `days` is sorted: the number of days before this one.
            var low = 0, high = days.count
            while low < high {
                let middle = (low + high) / 2
                if days[middle] < day { low = middle + 1 } else { high = middle }
            }
            return max(1, count - low)
        }
    }

    var exdates: [Date] { component.all("EXDATE").flatMap { ICal.dates($0) }.map(\.date) }

    /// Extra dates (RDATE), another rule or rule parts the expansion does not honour: only whole-series changes are safe.
    var isComplexSeries: Bool { rule?.hasUnexpandableParts == true || hasRdate || hasMoreRules }
    /// Only the first RRULE is read, and would be written back alone. An EXRULE takes dates away.
    var hasMoreRules: Bool { component.all("RRULE").count > 1 || component.first("EXRULE") != nil }
    /// Extra dates. PERIOD values (`start/end` or `start/duration`) count by their start.
    var rdates: [Date] {
        component.all("RDATE").flatMap { p -> [ICalDate] in
            guard p.params["VALUE"]?.uppercased() == "PERIOD" || p.value.contains("/") else { return ICal.dates(p) }
            var plain = p
            plain.params["VALUE"] = nil
            plain.value = p.value.split(separator: ",").map { String($0.split(separator: "/").first ?? "") }.joined(separator: ",")
            return ICal.dates(plain)
        }.map(\.date)
    }

    /// A start, an end or an original date that cal-gate cannot read, or an end before the start: the event is not listed, or with a wrong time.
    var hasUnreadableTimes: Bool {
        guard let start, component.first("RECURRENCE-ID") == nil || recurrenceId != nil, unknownZone == nil else { return true }
        let isEndRead = component.first("DTEND").map { ICal.date($0) != nil } ?? component.first("DURATION").map { ICal.duration($0.value) != nil } ?? true
        return !isEndRead || exclusiveEnd.map { $0 < start } ?? true
    }

    /// Repeats on dates that cal-gate cannot work out, or not all of them, so some may be missing.
    var hasUnclearDates: Bool {
        if hasUnreadableRule || rule?.hasUnexpandableParts == true { return true }
        if hasMoreRules { return true }
        // A whole day excludes nothing from a series with times, nor a time from one with whole days, although it was surely meant to.
        var days = Calendar(identifier: .gregorian)
        days.timeZone = dayZone
        if component.all("EXDATE").flatMap({ ICal.dates($0) }).contains(where: { $0.allDay != allDay && ($0.allDay || days.startOfDay(for: $0.date) != $0.date) }) {
            return true
        }
        func count(_ name: String) -> Int { component.all(name).reduce(0) { $0 + $1.value.split(separator: ",").count } }
        return count("RDATE") != rdates.count || count("EXDATE") != exdates.count
    }

    /// A changed date that says that all later ones changed with it, which cal-gate shows as they were.
    var changesLaterDates: Bool { component.first("RECURRENCE-ID")?.params["RANGE"] != nil }

    /// Repeats in a way cal-gate cannot read, such as every hour, so one occurrence cannot be told from the series.
    var hasUnreadableRule: Bool { rule == nil && component.first("RRULE") != nil }
    /// Any RDATE property, parsed or not: guards must not depend on parsing.
    var hasRdate: Bool { component.first("RDATE") != nil }

    /// How a series repeats, as its snapshots report it.
    struct Repeats {
        var recurrence: Recurrence?
        var hasRule: Bool
    }
    var repeats: Repeats {
        let rule = rule
        var recurrence = rule.flatMap(Self.recurrence)
        if !allDay, let rule, rule.untilIsDate, let end = rule.until {
            // The whole day counts, although a timed event should end with a moment.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = form.calendarZone
            recurrence?.end = calendar.endOfDay(end)
        }
        return Repeats(recurrence: recurrence, hasRule: component.first("RRULE") != nil)
    }

    /// The event as cal-gate reports it. `occurrence` places an expanded occurrence of a master at that start. `repeats` is
    /// that of the master, for a caller with many of its dates.
    func snapshot(id: String, seriesId: String, calendarId: String, occurrence: Date?, master: VEvent?, repeats: Repeats? = nil,
                  accountUser: String) -> EventSnapshot {
        // Without a start, a guess that stays the same, so that undo can compare the event.
        let s = occurrence ?? start ?? recurrenceId?.date ?? component.first("DTEND").flatMap { ICal.date($0)?.date } ?? Date(timeIntervalSince1970: 0)
        let exclusive = occurrence.map { exclusiveEnd(occurrence: $0) } ?? exclusiveEnd ?? s
        let end = allDay ? max(s, exclusive.addingTimeInterval(-1)) : exclusive
        let repeats = repeats ?? (master ?? self).repeats
        var snapshot = EventSnapshot(
            id: id, seriesId: seriesId, calendarId: calendarId, title: component.text("SUMMARY") ?? "", start: s, end: end,
            allDay: allDay, timeZone: allDay ? nil : form.name, location: component.text("LOCATION"), notes: component.text("DESCRIPTION"),
            url: component.first("URL")?.value, alarms: alarms,
            availability: component.first("TRANSP")?.value.uppercased() == "TRANSPARENT" ? "free" : "busy",
            recurrence: repeats.recurrence, attendees: attendees(user: accountUser), organizer: organizer,
            organizerIsCurrentUser: organizerIsUser(accountUser),
            isRecurring: repeats.hasRule || hasRdate || recurrenceId != nil || master != nil,
            lastModified: (component.first("LAST-MODIFIED") ?? component.first("DTSTAMP")).flatMap { ICal.date($0)?.date })
        let tags = component.all("CATEGORIES").flatMap { ICal.splitList($0.value) }
        snapshot.tags = tags.isEmpty ? nil : tags
        snapshot.status = component.first("STATUS")?.value.lowercased()
        snapshot.privacy = component.first("CLASS")?.value.lowercased()
        snapshot.priority = component.first("PRIORITY").flatMap { Int($0.value) }.flatMap { $0 == 0 ? nil : $0 }
        snapshot.color = component.first("COLOR")?.value
        return snapshot
    }

    static func recurrence(_ r: RRule) -> Recurrence {
        Recurrence(frequency: r.frequency.rawValue.lowercased(), interval: r.interval, end: r.until, count: r.count,
                   daysOfWeek: r.byDay.isEmpty ? nil : r.byDay.map(\.weekday), pattern: r.pattern)
    }

    private var alarms: [Alarm] {
        component.children.filter { $0.name == "VALARM" }.compactMap { alarm in
            guard let trigger = alarm.first("TRIGGER") else { return nil }
            if trigger.params["VALUE"]?.uppercased() == "DATE-TIME" { return ICal.date(trigger).map { Alarm(absolute: $0.date) } }
            let fromEnd = trigger.params["RELATED"]?.uppercased() == "END" ? true : nil
            return ICal.duration(trigger.value).map { Alarm(relativeSeconds: $0, fromEnd: fromEnd) }
        }
    }

    private func attendees(user: String) -> [Attendee] {
        component.all("ATTENDEE").map { p in
            let email = Self.email(p.value)
            let status: String
            switch p.params["PARTSTAT"]?.uppercased() ?? "NEEDS-ACTION" {
            case "ACCEPTED": status = "accepted"
            case "DECLINED": status = "declined"
            case "TENTATIVE": status = "tentative"
            case "DELEGATED": status = "delegated"
            case "COMPLETED": status = "completed"
            case "IN-PROCESS": status = "in-process"
            case "NEEDS-ACTION": status = "pending"
            default: status = "unknown"
            }
            return Attendee(name: p.params["CN"], email: email, status: status,
                            isCurrentUser: email != nil && email?.lowercased() == user.lowercased())
        }
    }

    private var organizer: String? {
        component.first("ORGANIZER").map { $0.params["CN"] ?? Self.email($0.value) ?? $0.value }
    }

    /// Nil without an organizer. One that is not a mail address, or not the account's user name, counts as someone else.
    private func organizerIsUser(_ user: String) -> Bool? {
        component.first("ORGANIZER").map { Self.email($0.value)?.lowercased() == user.lowercased() }
    }

    /// Someone else is invited, or invited the user.
    func hasOtherPeople(user: String) -> Bool { attendees(user: user).contains { !$0.isCurrentUser } || organizerIsUser(user) == false }

    static func email(_ value: String) -> String? {
        value.lowercased().hasPrefix("mailto:") ? String(value.dropFirst(7)) : nil
    }

    // MARK: Writing

    /// Applies an agent's fields. `allowRecurrence` is false for a single occurrence, where a rule makes no sense.
    /// `validate` is false for undo, `isNew` true for an event that has no times yet.
    func apply(_ f: EventFields, now: Date, allowRecurrence: Bool, validate: Bool = true, isNew: Bool = false) throws {
        if validate, let problem = f.valueProblem { throw StoreError.invalid(problem) }
        if validate, let v = f.url, !v.isEmpty,
           v.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) || URL(string: v) == nil {
            throw StoreError.invalid("url is not a valid URL")
        }
        // The start cal-gate shows for such an event is a guess, which no write or later undo may save. Undo knows the times from before.
        guard start != nil || isNew || (!validate && f.start != nil && f.end != nil) else { throw StoreError.invalid(CalDAVStore.unreadStartMessage) }
        let c = component
        let wasAllDay = allDay
        let allDay = f.allDay ?? wasAllDay
        let oldRule = rule
        let oldZone = self.form.calendarZone
        let wasFloating = self.form == .floating
        let form = try f.timeZone.map { try DateForm(fieldValue: $0) } ?? self.form
        let oldStart = start ?? now
        let oldEnd = exclusiveEnd.map { wasAllDay ? $0.addingTimeInterval(-1) : $0 } ?? oldStart
        let newStart = f.start ?? oldStart
        var newEnd = f.end ?? (f.start != nil ? newStart.addingTimeInterval(oldEnd.timeIntervalSince(oldStart)) : oldEnd)
        if f.end == nil, f.start != nil, allDay, wasAllDay {
            // Keep the number of days, not seconds: a clock change inside the span must not add or drop a day.
            let cal = Calendar.current
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: oldStart), to: cal.startOfDay(for: oldEnd)).day ?? 0
            newEnd = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: newStart)) ?? newEnd
        }
        guard newEnd >= newStart else { throw StoreError.invalid("end is before start") }
        if oldRule != nil, startIsSkipped, f.start != nil || f.end != nil || f.allDay != nil || f.timeZone != nil {
            throw StoreError.invalid("this series starts at a time that the clock skips on its first day, so its other occurrences are "
                + "at another hour; change its times in your calendar app")
        }
        if f.start != nil || f.end != nil || f.allDay != nil || f.timeZone != nil || c.first("DTSTART") == nil {
            var length: ICalProperty?
            if allDay {
                let cal = Calendar.current
                let first = cal.startOfDay(for: newStart)
                let last = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: newEnd))!
                c.set(form.property("DTSTART", first, allDay: true))
                c.set(form.property("DTEND", max(last, cal.date(byAdding: .day, value: 1, to: first)!), allDay: true))
            } else {
                let first = form.property("DTSTART", newStart, allDay: false), last = form.property("DTEND", newEnd, allDay: false)
                // Undo writes back an end that was read, so there a length can say it.
                guard Self.reads(first, as: newStart), Self.reads(last, as: newEnd) || !validate else {
                    throw StoreError.invalid("an event without a time zone cannot start or end in the second of the two hours when the clock goes "
                        + "back; give it a time zone or choose another time")
                }
                c.set(first)
                c.set(last)
                if !Self.reads(last, as: newEnd) { length = ICalProperty("DURATION", ICal.formatDuration(newEnd.timeIntervalSince(newStart))) }
            }
            c.remove("DURATION")
            if let length {
                c.remove("DTEND")
                c.set(length)
            }
        }
        if let v = f.title { c.setText("SUMMARY", v) }
        // Other apps show these copies instead of the plain text, so an outdated one would hide the change.
        for (value, name, copy) in [(f.location, "LOCATION", "X-APPLE-STRUCTURED-LOCATION"), (f.notes, "DESCRIPTION", "X-ALT-DESC")] {
            guard let value else { continue }
            if ICal.escapeText(value) != ICal.escapeText(c.text(name) ?? "") { c.remove(copy) }
            c.setText(name, value)
        }
        if let v = f.url { if v.isEmpty { c.remove("URL") } else { c.set(ICalProperty("URL", v, params: ["VALUE": "URI"])) } }
        if let v = f.alarms {
            c.children.removeAll { $0.name == "VALARM" }
            for a in v {
                let trigger = a.absolute.map { ICalProperty("TRIGGER", ICal.utcStamp($0), params: ["VALUE": "DATE-TIME"]) }
                    ?? ICalProperty("TRIGGER", ICal.formatDuration(a.relativeSeconds ?? 0), params: a.fromEnd == true ? ["RELATED": "END"] : [:])
                c.children.append(ICalComponent("VALARM", properties: [
                    ICalProperty("ACTION", "DISPLAY"), ICalProperty("DESCRIPTION", "Reminder"), trigger,
                ]))
            }
        }
        if let v = f.availability { c.set(ICalProperty("TRANSP", v == "free" ? "TRANSPARENT" : "OPAQUE")) }
        if f.clearRecurrence == true || f.recurrence?.frequency == "none" {
            guard allowRecurrence else { throw StoreError.invalid("change the repeat rule of the series with span future") }
            for name in ["RRULE", "EXDATE", "RDATE"] { c.remove(name) }
        } else if let r = f.recurrence {
            guard allowRecurrence else { throw StoreError.invalid("change the repeat rule of the series with span future") }
            guard let freq = RRule.Frequency(rawValue: r.frequency.uppercased()) else { throw StoreError.invalid("unknown repeat \(r.frequency)") }
            var rule = RRule(frequency: freq, interval: max(1, r.interval), until: r.end, count: r.count,
                             byDay: (r.daysOfWeek ?? []).map { RRule.Day(weekday: $0) })
            if let exact = r.pattern.flatMap({ RRule("FREQ=\(r.frequency.uppercased());\($0)") }) { rule.takePattern(of: exact) }
            rule.untilIsDate = allDay && r.end != nil
            // A whole day is this Mac's, like DTSTART.
            setRule(rule)
        } else if allDay != wasAllDay, let oldRule {
            // The end is a day for one kind of event and a moment for the other, and the weekdays of the rule are those
            // of its own time zone. cal-gate fills in the repeat where it can; it never guesses here.
            func days(_ zone: TimeZone) -> DateComponents {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = zone
                return calendar.dateComponents([.year, .month, .day], from: oldStart)
            }
            guard oldRule.until == nil, days(oldZone) == days(.current) || (oldRule.byDay.isEmpty && oldRule.pattern == nil) else {
                throw StoreError.invalid("say how the event repeats too when switching all-day on or off")
            }
        } else if let oldRule, oldRule.until != nil, !oldRule.untilIsDate, wasFloating != (self.form == .floating) {
            // The end is written the way the start is.
            setRule(oldRule)
        }
        if !allDay, form != .utc, self.form == .utc, c.first("RRULE") != nil {
            throw StoreError.invalid("a repeating event cannot start in the second of the two hours when the clock goes back; "
                + "choose another start or the time zone UTC")
        }
        if let v = f.tags {
            c.remove("CATEGORIES")
            if !v.isEmpty { c.set(ICalProperty("CATEGORIES", ICal.joinList(v))) }
        }
        if let v = f.status { if v.isEmpty { c.remove("STATUS") } else { c.set(ICalProperty("STATUS", v.uppercased())) } }
        if let v = f.privacy { if v.isEmpty { c.remove("CLASS") } else { c.set(ICalProperty("CLASS", v.uppercased())) } }
        if let v = f.priority { if v == 0 { c.remove("PRIORITY") } else { c.set(ICalProperty("PRIORITY", String(max(0, min(9, v))))) } }
        if let v = f.color { if v.isEmpty { c.remove("COLOR") } else { c.set(ICalProperty("COLOR", v)) } }
        touch(now)
    }

    func touch(_ now: Date) {
        component.set(ICalProperty("DTSTAMP", ICal.utcStamp(now)))
        component.set(ICalProperty("LAST-MODIFIED", ICal.utcStamp(now)))
        let sequence = component.first("SEQUENCE").flatMap { Int($0.value) } ?? 0
        component.set(ICalProperty("SEQUENCE", String(min(max(sequence, 0), 1_000_000_000) + 1)))
    }

    /// Every writable field of a snapshot, as an edit. Recurrence only when `includeRecurrence`.
    static func fields(from s: EventSnapshot, includeRecurrence: Bool) -> EventFields {
        var f = EventFields(title: s.title, start: s.start, end: s.end, allDay: s.allDay, timeZone: s.allDay ? nil : (s.timeZone ?? ""),
                            location: s.location ?? "", notes: s.notes ?? "", url: s.url ?? "", alarms: s.alarms,
                            availability: s.availability, tags: s.tags ?? [], status: s.status ?? "", privacy: s.privacy ?? "",
                            priority: s.priority ?? 0, color: s.color ?? "")
        if includeRecurrence {
            if let r = s.recurrence { f.recurrence = r } else { f.clearRecurrence = true }
        }
        return f
    }
}
