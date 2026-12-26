import Foundation

public enum ICalTimeZone {
    /// A VTIMEZONE for `zone`. Transitions in the year of `around` become STANDARD or DAYLIGHT
    /// subcomponents with a yearly RRULE. A zone without transitions gets one STANDARD with a fixed offset.
    /// `tzid` is the name the events use for it.
    public static func component(for zone: TimeZone, tzid: String? = nil, around: Date = Date()) -> ICalComponent {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let year = calendar.component(.year, from: around)
        let yearStart = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? around

        var transitions: [Date] = []
        var cursor = yearStart.addingTimeInterval(-1)
        while transitions.count < 4, let next = zone.nextDaylightSavingTimeTransition(after: cursor),
              calendar.component(.year, from: next) == year {
            transitions.append(next)
            cursor = next
        }

        let tzid = ICalProperty("TZID", ICal.escapeText(tzid ?? zone.identifier))
        if transitions.isEmpty {
            let offset = zone.secondsFromGMT(for: around)
            let standard = subcomponent("STANDARD", from: offset, to: offset, dtstart: "19700101T000000", rule: nil)
            return ICalComponent("VTIMEZONE", properties: [tzid], children: [standard])
        }

        var children: [ICalComponent] = []
        for transition in transitions {
            let before = zone.secondsFromGMT(for: transition.addingTimeInterval(-1))
            let after = zone.secondsFromGMT(for: transition.addingTimeInterval(1))
            let kind = after > before ? "DAYLIGHT" : "STANDARD"

            // Wall-clock time of the transition as read before it happens.
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(secondsFromGMT: 0)!
            let local = utc.dateComponents(
                [.year, .month, .day, .hour, .minute, .second, .weekday],
                from: transition.addingTimeInterval(TimeInterval(before)))
            let month = local.month ?? 1
            let day = local.day ?? 1
            let weekday = local.weekday ?? 1
            let daysInMonth = CivilDay.daysInMonth(local.year ?? year, month)
            let nth = day + 7 > daysInMonth ? -1 : (day - 1) / 7 + 1

            let dtstart = "1970" + ICal.pad(month, 2) + ICal.pad(dayOfWeek(in1970Month: month, weekday: weekday, nth: nth), 2)
                + "T" + ICal.pad(local.hour ?? 0, 2) + ICal.pad(local.minute ?? 0, 2) + ICal.pad(local.second ?? 0, 2)
            let rule = "FREQ=YEARLY;BYMONTH=\(month);BYDAY=\(nth)\(weekdayCode(weekday))"
            children.append(subcomponent(kind, from: before, to: after, dtstart: dtstart, rule: rule))
        }
        return ICalComponent("VTIMEZONE", properties: [tzid], children: children)
    }

    private static func subcomponent(_ kind: String, from: Int, to: Int, dtstart: String, rule: String?) -> ICalComponent {
        var properties = [
            ICalProperty("DTSTART", dtstart),
            ICalProperty("TZOFFSETFROM", offsetText(from)),
            ICalProperty("TZOFFSETTO", offsetText(to)),
        ]
        if let rule {
            properties.append(ICalProperty("RRULE", rule))
        }
        return ICalComponent(kind, properties: properties)
    }

    /// Day of month in 1970 for the nth (or last, when nth is -1) given weekday of `month`.
    private static func dayOfWeek(in1970Month month: Int, weekday: Int, nth: Int) -> Int {
        let matches = (1...CivilDay.daysInMonth(1970, month)).filter {
            CivilDay.weekday(CivilDay.number(1970, month, $0)) == weekday
        }
        if nth < 0 { return matches.last ?? 1 }
        return matches[min(nth, matches.count) - 1]
    }

    private static func weekdayCode(_ weekday: Int) -> String {
        ["SU", "MO", "TU", "WE", "TH", "FR", "SA"][(weekday - 1 + 7) % 7]
    }

    private static func offsetText(_ seconds: Int) -> String {
        let magnitude = abs(seconds)
        return (seconds < 0 ? "-" : "+") + ICal.pad(magnitude / 3600, 2) + ICal.pad((magnitude % 3600) / 60, 2)
    }
}
