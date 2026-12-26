import Foundation

/// The parts of a repeat rule that `Recurrence` has no field for, written as iCalendar rule parts
/// (`BYDAY=2TU;BYMONTH=3`). See `Recurrence.pattern`.
public struct RepeatPattern: Equatable {
    /// `ordinal` 2 means the second such weekday, -1 the last and 0 every one. `weekday` is 1 (Sunday) to 7.
    public struct Day: Equatable {
        public var ordinal: Int
        public var weekday: Int
        public init(ordinal: Int, weekday: Int) {
            self.ordinal = ordinal
            self.weekday = weekday
        }
    }

    public var days: [Day]
    public var monthDays: [Int]
    public var months: [Int]
    public var weeks: [Int]
    public var yearDays: [Int]
    public var positions: [Int]
    /// The day weeks start on (1 is Sunday), when it is not Monday.
    public var weekStart: Int?
    private static let names = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    public init(days: [Day] = [], monthDays: [Int] = [], months: [Int] = [], weeks: [Int] = [], yearDays: [Int] = [], positions: [Int] = [],
                weekStart: Int? = nil) {
        self.days = days
        self.monthDays = monthDays
        self.months = months
        self.weeks = weeks
        self.yearDays = yearDays
        self.positions = positions
        self.weekStart = weekStart
    }

    public init(text: String) {
        self.init()
        for part in text.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            let values = pair[1].split(separator: ",").map(String.init)
            let numbers = values.compactMap { Int($0) }
            switch pair[0] {
            case "BYDAY":
                days = values.compactMap { value in
                    guard let index = Self.names.firstIndex(of: String(value.suffix(2))) else { return nil }
                    let ordinal = value.dropLast(2)
                    return ordinal.isEmpty ? Day(ordinal: 0, weekday: index + 1) : Int(ordinal).map { Day(ordinal: $0, weekday: index + 1) }
                }
            case "BYMONTHDAY": monthDays = numbers
            case "BYMONTH": months = numbers
            case "BYWEEKNO": weeks = numbers
            case "BYYEARDAY": yearDays = numbers
            case "BYSETPOS": positions = numbers
            case "WKST": weekStart = Self.names.firstIndex(of: pair[1]).flatMap { $0 == 1 ? nil : $0 + 1 }
            default: break
            }
        }
    }

    /// Nil when there is nothing to add.
    public var text: String? {
        let day = days.filter { (1...7).contains($0.weekday) }.map { ($0.ordinal == 0 ? "" : String($0.ordinal)) + Self.names[$0.weekday - 1] }
        let start = weekStart.flatMap { (1...7).contains($0) && $0 != 2 ? [Self.names[$0 - 1]] : nil } ?? []
        let parts = [("BYDAY", day)] + [("BYMONTHDAY", monthDays), ("BYMONTH", months), ("BYWEEKNO", weeks), ("BYYEARDAY", yearDays),
                                        ("BYSETPOS", positions)].map { ($0.0, $0.1.map(String.init)) } + [("WKST", start)]
        let text = parts.filter { !$0.1.isEmpty }.map { "\($0.0)=\($0.1.joined(separator: ","))" }.joined(separator: ";")
        return text.isEmpty ? nil : text
    }
}

extension Recurrence {
    /// Whether days that belong together would come apart when the series moves by `days` and its weeks then start on
    /// Monday: in a repeat that skips weeks, "Sunday and Tuesday" are in one week or in two. `first` is the weekday of the start.
    public func comesApart(first: Int, movedBy days: Int = 0) -> Bool {
        guard frequency == "weekly", interval > 1, let daysOfWeek else { return false }
        let weekStart = pattern.flatMap { RepeatPattern(text: $0).weekStart } ?? 2
        return Set((daysOfWeek + [first]).map { day in
            let monday = ((day - 2 + days) % 7 + 7) % 7
            return (day - weekStart + 7) % 7 + days - monday
        }).count > 1
    }

    /// What "monthly" and "yearly" do not say about a start on the 29th to 31st: shorter months are skipped. Nil when none is.
    public func skippedMonths(start: Date, in zone: TimeZone) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let exact = pattern.map(RepeatPattern.init(text:)) ?? RepeatPattern()
        guard exact.days.isEmpty, daysOfWeek == nil, exact.positions.isEmpty, exact.weeks.isEmpty, exact.yearDays.isEmpty,
              exact.monthDays.count < 2 else { return nil }
        let day = exact.monthDays.first ?? calendar.component(.day, from: start)
        guard day > 28 else { return nil }
        switch frequency {
        case "monthly" where exact.months.isEmpty: return "months without a day \(day) are skipped"
        case "yearly" where day == 29 && (exact.months.isEmpty ? [calendar.component(.month, from: start)] : exact.months) == [2]:
            return "years without a February 29 are skipped"
        default: return nil
        }
    }
}
