import Foundation

extension RRule {
    /// BYSETPOS values (for example -1 in Outlook's "last Friday of the month").
    var setPositions: [Int] {
        otherParts.filter { $0.0.uppercased() == "BYSETPOS" }.flatMap { $0.1.split(separator: ",").compactMap { Int($0) } }
    }

    /// Parts the expansion cannot honour, so per-occurrence edits would target dates that are not real occurrences.
    var hasUnexpandableParts: Bool {
        otherParts.contains { !["WKST", "BYSETPOS"].contains($0.0.uppercased()) }
            || (!setPositions.isEmpty && frequency != .monthly && frequency != .yearly)
    }

    /// The days of a series that starts on `startDay`, up to `last` (numbers as in `CivilDay`). COUNT and BYSETPOS are
    /// applied, UNTIL is not. Without COUNT the days before `first` do not matter and are skipped, so an old series costs no
    /// more than a new one. Only whole numbers are used, and nothing is looked at after `last`, so no rule takes long.
    func days(from startDay: Int, first: Int = .min, last: Int, limit: Int = 100_000) -> [Int] {
        let start = CivilDay.parts(startDay)
        let startWeekday = CivilDay.weekday(startDay)
        let startWeek = startDay - (startWeekday - RRule.weekStart(otherParts) + 7) % 7
        let startMonth = start.year * 12 + start.month - 1
        // Looked up for every day, so that long lists cost no more than short ones.
        let positions = Set(frequency == .monthly || frequency == .yearly ? setPositions : [])
        let weekdays = Set(byDay.map(\.weekday)), entries = Set(byDay)
        // "The first Monday" counts in the year only when nothing names a month.
        let yearWide = frequency == .yearly && byMonth.isEmpty && byMonthDay.isEmpty

        /// The days of the k-th month (or day, week, year) the rule looks at.
        func period(_ k: Int) -> Range<Int> {
            switch frequency {
            case .daily: return startDay + k * interval ..< startDay + k * interval + 1
            case .weekly: return startWeek + 7 * k * interval ..< startWeek + 7 * k * interval + 7
            case .monthly:
                let (year, month) = (startMonth + k * interval).quotientAndRemainder(dividingBy: 12)
                let begin = CivilDay.number(year, month + 1, 1)
                return begin ..< begin + CivilDay.daysInMonth(year, month + 1)
            case .yearly:
                let begin = CivilDay.number(start.year + k * interval, 1, 1)
                return begin ..< begin + CivilDay.daysInYear(start.year + k * interval)
            }
        }

        func matches(_ day: Int) -> Bool {
            let c = CivilDay.parts(day)
            guard byMonth.isEmpty || byMonth.contains(c.month) else { return false }
            let weekday = CivilDay.weekday(day)
            if byDay.isEmpty, frequency == .weekly, weekday != startWeekday { return false }
            if frequency == .daily || frequency == .weekly {
                guard byDay.isEmpty || weekdays.contains(weekday) else { return false }
                if byMonthDay.isEmpty { return true }
            }
            if byDay.isEmpty, byMonthDay.isEmpty {
                return c.day == start.day && (frequency == .monthly || !byMonth.isEmpty || c.month == start.month)
            }
            let length = CivilDay.daysInMonth(c.year, c.month)
            guard byMonthDay.isEmpty || byMonthDay.contains(where: { c.day == ($0 > 0 ? $0 : length + $0 + 1) }) else { return false }
            guard !byDay.isEmpty, frequency == .monthly || frequency == .yearly else { return true }
            let before = yearWide ? day - CivilDay.number(c.year, 1, 1) : c.day - 1
            let after = (yearWide ? CivilDay.daysInYear(c.year) : length) - before - 1
            return [nil, before / 7 + 1, -(after / 7 + 1)].contains { entries.contains(Day(ordinal: $0, weekday: weekday)) }
        }

        // DTSTART is always the first occurrence, whether or not it matches the rule.
        var found = [startDay]
        let limit = min(count ?? limit, limit)
        var k = 0
        if count == nil, first > startDay {
            let c = CivilDay.parts(first)
            switch frequency {
            case .daily: k = (first - startDay) / interval
            case .weekly: k = (first - startWeek) / (7 * interval)
            case .monthly: k = (c.year * 12 + c.month - 1 - startMonth) / interval
            case .yearly: k = (c.year - start.year) / interval
            }
        }
        while found.count < limit {
            let period = period(k)
            guard period.lowerBound <= last else { break }
            k += 1
            if positions.isEmpty {
                for day in period where day > startDay && matches(day) { found.append(day) }
            } else {
                // Numbered from the beginning of the period, also when the series starts or ends in the middle of it.
                let group = period.filter(matches)
                found += group.indices.filter { positions.contains($0 + 1) || positions.contains($0 - group.count) }.map { group[$0] }.filter { $0 > startDay }
            }
        }
        return Array(found.prefix(limit))
    }
}
