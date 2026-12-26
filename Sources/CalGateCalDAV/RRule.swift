import Foundation

/// An RFC 5545 recurrence rule with occurrence expansion.
public struct RRule: Equatable {
    public enum Frequency: String {
        case daily = "DAILY", weekly = "WEEKLY", monthly = "MONTHLY", yearly = "YEARLY"
    }

    /// BYDAY entry: `weekday` uses 1 = Sunday ... 7 = Saturday; `ordinal` is e.g. 2 for "2TU" or -1 for "-1FR".
    public struct Day: Hashable {
        public var ordinal: Int?
        public var weekday: Int

        public init(ordinal: Int? = nil, weekday: Int) {
            self.ordinal = ordinal
            self.weekday = weekday
        }
    }

    public var frequency: Frequency
    public var interval: Int = 1
    public var until: Date?
    public var untilIsDate: Bool = false
    public var count: Int?
    public var byDay: [Day] = []
    public var byMonthDay: [Int] = []
    public var byMonth: [Int] = []
    /// Parts this engine does not interpret (kept for format()). WKST is one of them.
    public var otherParts: [(String, String)] = []

    public var hasUnsupportedParts: Bool {
        otherParts.contains { $0.0 != "WKST" }
    }

    public init(frequency: Frequency, interval: Int = 1, until: Date? = nil, count: Int? = nil,
                byDay: [Day] = [], byMonthDay: [Int] = [], byMonth: [Int] = []) {
        self.frequency = frequency
        self.interval = interval
        self.until = until
        self.count = count
        self.byDay = byDay
        self.byMonthDay = byMonthDay
        self.byMonth = byMonth
    }

    public static func == (lhs: RRule, rhs: RRule) -> Bool {
        lhs.frequency == rhs.frequency
            && lhs.interval == rhs.interval
            && lhs.until == rhs.until
            && lhs.untilIsDate == rhs.untilIsDate
            && lhs.count == rhs.count
            && lhs.byDay == rhs.byDay
            && lhs.byMonthDay == rhs.byMonthDay
            && lhs.byMonth == rhs.byMonth
            && lhs.otherParts.count == rhs.otherParts.count
            && zip(lhs.otherParts, rhs.otherParts).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    /// Returns nil when FREQ is missing or not DAILY, WEEKLY, MONTHLY or YEARLY.
    /// Malformed optional parts are kept in `otherParts` so they survive format(). An `allDay` series ends on a day: some
    /// apps write its first or last second in UTC, which is another day elsewhere.
    public init?(_ text: String, zone: TimeZone = .current, allDay: Bool = false) {
        var frequency: Frequency?
        var interval = 1
        var until: Date?
        var untilIsDate = false
        var count: Int?
        var byDay: [Day] = []
        var byMonthDay: [Int] = []
        var byMonth: [Int] = []
        var others: [(String, String)] = []

        for part in text.split(separator: ";") {
            guard let equals = part.firstIndex(of: "=") else { return nil }
            let key = part[..<equals].uppercased()
            var value = String(part[part.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
            switch key {
            case "FREQ":
                guard let parsed = Frequency(rawValue: value.uppercased()) else { return nil }
                frequency = parsed
            case "INTERVAL":
                // Bounded so expansion arithmetic cannot overflow on hostile or broken server data.
                guard let n = Int(value), (1...10_000).contains(n) else { return nil }
                interval = n
            case "COUNT":
                guard let n = Int(value), (1...100_000).contains(n) else { return nil }
                count = n
            case "UNTIL":
                if allDay, ["T000000", "T235959"].contains(value.dropFirst(8).prefix(7)) { value = String(value.prefix(8)) }
                if value.hasSuffix("Z"), let instant = ICal.parseCompact(String(value.dropLast()), zone: TimeZone(secondsFromGMT: 0)!) {
                    until = instant
                    untilIsDate = false
                } else if value.count == 8, let day = ICal.parseCompact(value, zone: zone) {
                    until = day
                    untilIsDate = true
                } else if let local = ICal.parseCompact(value, zone: zone) {
                    until = local
                    untilIsDate = false
                } else {
                    others.append((key, value))
                }
            case "BYDAY":
                let pieces = value.split(separator: ",").map(String.init)
                let days = pieces.compactMap(RRule.parseDay)
                if !pieces.isEmpty && days.count == pieces.count {
                    byDay = RRule.once(days)
                } else {
                    others.append((key, value))
                }
            case "BYMONTHDAY":
                if let ints = RRule.parseInts(value), ints.allSatisfy({ $0 != 0 && (-31...31).contains($0) }) { byMonthDay = RRule.once(ints) }
                else { others.append((key, value)) }
            case "BYMONTH":
                if let ints = RRule.parseInts(value), ints.allSatisfy({ (1...12).contains($0) }) { byMonth = RRule.once(ints) }
                else { others.append((key, value)) }
            default:
                others.append((key, value))
            }
        }

        guard let frequency else { return nil }
        self.frequency = frequency
        self.interval = interval
        self.until = until
        self.untilIsDate = untilIsDate
        self.count = count
        self.byDay = byDay
        self.byMonthDay = byMonthDay
        self.byMonth = byMonth
        self.otherParts = others
    }

    /// FREQ first, then INTERVAL, COUNT or UNTIL, BYDAY, BYMONTHDAY, BYMONTH, then otherParts. The end of a `floating`
    /// event is a local time, like its start, so it moves along when the Mac changes its zone.
    public func format(zone: TimeZone = .current, floating: Bool = false) -> String {
        var parts = ["FREQ=\(frequency.rawValue)"]
        if interval > 1 { parts.append("INTERVAL=\(interval)") }
        if let count { parts.append("COUNT=\(count)") }
        if let until {
            let text = untilIsDate
                ? ICal.compact(until, zone: zone, time: false, utc: false)
                : ICal.compact(until, zone: floating ? zone : TimeZone(secondsFromGMT: 0)!, time: true, utc: !floating)
            parts.append("UNTIL=" + text)
        }
        if !byDay.isEmpty {
            parts.append("BYDAY=" + byDay.map(RRule.formatDay).joined(separator: ","))
        }
        if !byMonthDay.isEmpty {
            parts.append("BYMONTHDAY=" + byMonthDay.map(String.init).joined(separator: ","))
        }
        if !byMonth.isEmpty {
            parts.append("BYMONTH=" + byMonth.map(String.init).joined(separator: ","))
        }
        parts += otherParts.map { "\($0.0)=\($0.1)" }
        return parts.joined(separator: ";")
    }

    /// Every part except frequency, interval, end and plain weekdays; nil when there is none. See `Recurrence.pattern`.
    var pattern: String? {
        var rest = self
        rest.interval = 1
        rest.until = nil
        rest.count = nil
        if byDay.allSatisfy({ $0.ordinal == nil }) { rest.byDay = [] }
        let parts = rest.format().split(separator: ";").dropFirst()
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }

    /// Takes over what `pattern` describes from a rule parsed from one.
    mutating func takePattern(of exact: RRule) {
        if !exact.byDay.isEmpty { byDay = exact.byDay }
        byMonthDay = exact.byMonthDay
        byMonth = exact.byMonth
        otherParts = exact.otherParts
    }

    /// Occurrence starts of the series whose first start is `start`, in the Gregorian calendar of `zone`: those that overlap
    /// the window and are not listed in `exdates` (1 s tolerance; EXDATE does not give back COUNT). `wall` is the time of day
    /// the event was written with, when the clock skips it on the first day. An all-day event lasts `wholeDays` instead of
    /// `duration`, because not every day has 24 hours. At most `limit` are worked out, the earliest.
    public func occurrences(start: Date, duration: TimeInterval, zone: TimeZone, windowStart: Date, windowEnd: Date,
                            exdates: [Date] = [], wall: DateComponents? = nil, wholeDays: Int? = nil, limit: Int = .max) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let wall = wall ?? calendar.dateComponents([.hour, .minute, .second], from: start)
        let startDay = CivilDay.number(of: start, calendar)
        func moment(_ day: Int) -> Date? {
            let c = CivilDay.parts(day)
            return calendar.date(from: DateComponents(year: c.year, month: c.month, day: c.day, hour: wall.hour, minute: wall.minute, second: wall.second))
        }
        /// A day number that is right to within two days in every zone, for dates of any size.
        func roughly(_ date: Date) -> Int { Int(min(max(date.timeIntervalSince1970 / 86_400, -4e6), 4e6).rounded(.down)) }
        let first = roughly(windowStart) - 2 - (wholeDays ?? Int(min(duration / 86_400, 4e6)) + 1)
        let last = min(roughly(windowEnd), until.map(roughly) ?? .max) + 2
        let untilDay = until.map { CivilDay.number(of: $0, calendar) }

        let skipped = DateSet(exdates)
        return Array(days(from: startDay, first: first, last: last).lazy.compactMap { day -> Date? in
            guard day >= first, let date = day == startDay ? start : moment(day) else { return nil }
            if let until, let untilDay, untilIsDate ? day > untilDay : date > until { return nil }
            let end = wholeDays.flatMap { moment(day + $0) } ?? date.addingTimeInterval(duration)
            guard date < windowEnd, end > windowStart, !skipped.contains(date) else { return nil }
            return date
        }.prefix(limit))
    }

    // MARK: Parsing helpers

    /// Without repetitions, which mean nothing but take time for every date.
    private static func once<T: Hashable>(_ values: [T]) -> [T] {
        var seen: Set<T> = []
        return values.filter { seen.insert($0).inserted }
    }

    private static let weekdayCodes = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]

    private static func parseDay(_ text: String) -> Day? {
        let upper = text.uppercased()
        guard upper.count >= 2, let weekday = weekdayCodes[String(upper.suffix(2))] else { return nil }
        let prefix = String(upper.dropLast(2))
        if prefix.isEmpty { return Day(weekday: weekday) }
        guard let n = Int(prefix), n != 0, (-53...53).contains(n) else { return nil }
        return Day(ordinal: n, weekday: weekday)
    }

    private static func formatDay(_ day: Day) -> String {
        let codes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
        let code = codes[((day.weekday - 1) % 7 + 7) % 7]
        return (day.ordinal.map { String($0) } ?? "") + code
    }

    private static func parseInts(_ value: String) -> [Int]? {
        let pieces = value.split(separator: ",").map(String.init)
        let ints = pieces.compactMap { Int($0) }
        return !pieces.isEmpty && ints.count == pieces.count ? ints : nil
    }

    /// WKST as a weekday number (1 = Sunday), Monday when absent or unreadable.
    static func weekStart(_ otherParts: [(String, String)]) -> Int {
        guard let value = otherParts.first(where: { $0.0 == "WKST" })?.1.uppercased(),
              let weekday = weekdayCodes[value] else { return 2 }
        return weekday
    }
}

/// Dates to look up by the second, within one second. A file can list very many of them.
struct DateSet {
    private let seconds: Set<Int64>
    init(_ dates: [Date]) { seconds = Set(dates.map(Self.key)) }
    func contains(_ date: Date) -> Bool { (-1...1).contains { seconds.contains(Self.key(date) + $0) } }
    private static func key(_ date: Date) -> Int64 { Int64(min(max(date.timeIntervalSince1970, -1e12), 1e12).rounded()) }
}

/// Day arithmetic on proleptic Gregorian dates, counted in days from 1970-01-01.
enum CivilDay {
    static func number(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let shiftedMonth = (month + 9) % 12
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    static func number(of date: Date, _ calendar: Calendar) -> Int {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return number(c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    static func parts(_ number: Int) -> (year: Int, month: Int, day: Int) {
        let z = number + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shifted + 2) / 5 + 1
        let month = shifted < 10 ? shifted + 3 : shifted - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }

    /// 1 = Sunday ... 7 = Saturday (1970-01-01 was a Thursday).
    static func weekday(_ number: Int) -> Int {
        ((number + 4) % 7 + 7) % 7 + 1
    }

    static func daysInMonth(_ year: Int, _ month: Int) -> Int {
        let next = month == 12 ? number(year + 1, 1, 1) : number(year, month + 1, 1)
        return next - number(year, month, 1)
    }

    static func daysInYear(_ year: Int) -> Int {
        number(year + 1, 1, 1) - number(year, 1, 1)
    }
}
