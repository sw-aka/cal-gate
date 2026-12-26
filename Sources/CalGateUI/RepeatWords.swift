import CalGateCore
import Foundation

/// Puts the common repeat patterns into words, such as "on the second Tuesday". Nil when words would not say exactly
/// the same as the rule, which is then shown as it is.
enum RepeatWords {
    private static let ordinals = [1: "first", 2: "second", 3: "third", 4: "fourth", 5: "fifth", -1: "last", -2: "second to last"]
    /// The names of the calendar that repeat rules count in, whichever calendar this Mac shows.
    private static let names: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        return calendar
    }()

    /// `pattern` is that of `r` without WKST.
    static func say(_ r: Recurrence, pattern: String) -> String? {
        let p = RepeatPattern(text: pattern)
        // Parsing leaves out what it does not know, and that must not go missing here.
        guard let text = p.text, text.split(separator: ";").sorted() == pattern.split(separator: ";").sorted(),
              p.weeks.isEmpty, p.yearDays.isEmpty, p.months.allSatisfy({ (1...12).contains($0) }) else { return nil }
        let weekdays = (r.daysOfWeek ?? []).sorted()
        let days: [String]
        if !p.days.isEmpty {
            guard p.positions.isEmpty, p.monthDays.isEmpty, weekdays.isEmpty || weekdays == p.days.map(\.weekday).sorted() else { return nil }
            days = p.days.compactMap { day in ordinals[day.ordinal].map { "the \($0) \(names.weekdaySymbols[day.weekday - 1])" } }
            guard days.count == p.days.count else { return nil }
        } else if !p.positions.isEmpty {
            // The position counts through all months of a yearly rule, not through each of them.
            guard p.positions.count == 1, p.monthDays.isEmpty, p.months.count < 2, let ordinal = ordinals[p.positions[0]],
                  let kind = kind(weekdays) else { return nil }
            days = ["the \(ordinal) \(kind)"]
        } else {
            guard weekdays.isEmpty else { return nil }
            if p.monthDays == [-1] { days = ["the last day"] } else {
                guard p.monthDays.allSatisfy({ (1...31).contains($0) }) else { return nil }
                days = p.monthDays.isEmpty ? [] : ["day\(p.monthDays.count == 1 ? "" : "s") \(list(p.monthDays.map(String.init)))"]
            }
        }
        let months = list(p.months.map { names.monthSymbols[$0 - 1] })
        switch r.frequency {
        case "monthly" where p.months.isEmpty: return "on \(list(days))"
        case "yearly" where days.isEmpty: return "in \(months)"
        // A day of the month without a month means that day of every month.
        case "yearly" where p.months.isEmpty: return p.monthDays.isEmpty ? "on \(list(days)) of the year" : nil
        case "yearly" where days.count == 1 || p.months.count == 1: return "on \(list(days)) of \(months)"
        default: return nil
        }
    }

    /// What a set of weekdays is called when a position picks one day out of it.
    private static func kind(_ weekdays: [Int]) -> String? {
        switch weekdays {
        case [1, 2, 3, 4, 5, 6, 7]: return "day"
        case [2, 3, 4, 5, 6]: return "weekday"
        case [1, 7]: return "weekend day"
        default: return weekdays.count == 1 && (1...7).contains(weekdays[0]) ? names.weekdaySymbols[weekdays[0] - 1] : nil
        }
    }

    private static func list(_ parts: [String]) -> String {
        parts.count < 2 ? parts.joined() : "\(parts.dropLast().joined(separator: ", ")) and \(parts[parts.count - 1])"
    }
}
