import Foundation

/// A content line such as `DTSTART;TZID=Europe/Berlin:20261001T100000`.
public struct ICalProperty: Equatable {
    public var name: String
    public var params: [String: String]
    public var value: String

    public init(_ name: String, _ value: String, params: [String: String] = [:]) {
        self.name = name.uppercased()
        self.value = value
        var upper: [String: String] = [:]
        for (key, param) in params {
            upper[key.uppercased()] = param
        }
        self.params = upper
    }
}

/// A BEGIN/END block holding properties and nested components.
public final class ICalComponent: Equatable {
    public var name: String
    public var properties: [ICalProperty]
    public var children: [ICalComponent]

    public init(_ name: String, properties: [ICalProperty] = [], children: [ICalComponent] = []) {
        self.name = name.uppercased()
        self.properties = properties
        self.children = children
    }

    public static func == (lhs: ICalComponent, rhs: ICalComponent) -> Bool {
        lhs.name == rhs.name && lhs.properties == rhs.properties && lhs.children == rhs.children
    }

    public func first(_ name: String) -> ICalProperty? {
        let key = name.uppercased()
        return properties.first { $0.name == key }
    }

    public func all(_ name: String) -> [ICalProperty] {
        let key = name.uppercased()
        return properties.filter { $0.name == key }
    }

    /// Replaces every property with this name by `property`, keeping the position of the first one.
    public func set(_ property: ICalProperty) {
        let key = property.name.uppercased()
        guard let index = properties.firstIndex(where: { $0.name == key }) else {
            properties.append(property)
            return
        }
        properties[index] = property
        properties = properties.enumerated()
            .filter { $0.offset == index || $0.element.name != key }
            .map { $0.element }
    }

    public func remove(_ name: String) {
        let key = name.uppercased()
        properties.removeAll { $0.name == key }
    }

    public func text(_ name: String) -> String? {
        first(name).map { ICal.unescapeText($0.value) }
    }

    /// Sets a TEXT property. A nil or empty value removes the property.
    public func setText(_ name: String, _ value: String?) {
        guard let value, !value.isEmpty else {
            remove(name)
            return
        }
        set(ICalProperty(name, ICal.escapeText(value)))
    }

    public func copy() -> ICalComponent {
        ICalComponent(name, properties: properties, children: children.map { $0.copy() })
    }
}

public enum ICalError: Error, Equatable {
    case malformed(String)
}

/// A resolved DATE or DATE-TIME value.
public struct ICalDate: Equatable {
    public var date: Date
    public var allDay: Bool
    /// nil for UTC values; the zone used for TZID or floating values; the floating zone for all-day values.
    public var timeZone: TimeZone?
    public var isUTC: Bool

    public init(date: Date, allDay: Bool, timeZone: TimeZone?, isUTC: Bool) {
        self.date = date
        self.allDay = allDay
        self.timeZone = timeZone
        self.isUTC = isUTC
    }
}

public enum ICal {
    private static let utcZone = TimeZone(secondsFromGMT: 0)!

    // MARK: Parse and serialize

    public static func parse(_ text: String) throws -> ICalComponent {
        // Scalars, not Characters: a line folded before a combining scalar (U+FE0F, a skin tone) continues with a space
        // that Swift would join with it into one Character, so it would not look like a fold.
        var lines: [String.UnicodeScalarView] = []
        for raw in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw
            if line.last == "\r" { line.removeLast() }
            if let first = line.first, first == " " || first == "\t" {
                guard !lines.isEmpty else {
                    throw ICalError.malformed("folded line without a preceding line")
                }
                lines[lines.count - 1].append(contentsOf: line.dropFirst())
            } else if !line.isEmpty {
                lines.append(String.UnicodeScalarView(line))
            }
        }

        var stack: [ICalComponent] = []
        var root: ICalComponent?
        for line in lines {
            let parts = try splitContentLine(line)
            switch parts.name {
            case "BEGIN":
                guard !parts.value.isEmpty else { throw ICalError.malformed("BEGIN without a name") }
                // Real calendars nest three or four levels; deep nesting would overflow the stack in copy and deinit.
                guard stack.count < 16 else { throw ICalError.malformed("components nested too deeply") }
                let component = ICalComponent(parts.value)
                if let parent = stack.last {
                    parent.children.append(component)
                } else if root == nil {
                    root = component
                } else {
                    throw ICalError.malformed("more than one top-level component")
                }
                stack.append(component)
            case "END":
                guard let open = stack.popLast() else {
                    throw ICalError.malformed("END:\(parts.value) without BEGIN")
                }
                guard open.name == parts.value.uppercased() else {
                    throw ICalError.malformed("END:\(parts.value) closes \(open.name)")
                }
            default:
                guard let current = stack.last else {
                    throw ICalError.malformed("property \(parts.name) outside a component")
                }
                current.properties.append(ICalProperty(parts.name, parts.value, params: parts.params))
            }
        }

        guard let result = root, stack.isEmpty else {
            throw ICalError.malformed("unbalanced BEGIN/END")
        }
        return result
    }

    public static func serialize(_ component: ICalComponent) -> String {
        var out = ""
        write(component, into: &out)
        return out
    }

    private static func write(_ component: ICalComponent, into out: inout String) {
        appendFolded("BEGIN:\(component.name)", into: &out)
        for property in component.properties {
            appendFolded(render(property), into: &out)
        }
        for child in component.children {
            write(child, into: &out)
        }
        appendFolded("END:\(component.name)", into: &out)
    }

    /// Writes one content line, folded so that no physical line exceeds 75 octets. Folds between whole characters, which
    /// other readers get wrong otherwise; only a character longer than a line is split between its scalars.
    private static func appendFolded(_ line: String, into out: inout String) {
        var buffer = ""
        var bytes = 0
        func add(_ piece: String.UnicodeScalarView) {
            let size = String(piece).utf8.count
            if bytes + size > 75 {
                out += buffer + "\r\n"
                buffer = " "
                bytes = 1
            }
            buffer.unicodeScalars.append(contentsOf: piece)
            bytes += size
        }
        for character in line {
            if character.utf8.count <= 74 {
                add(String(character).unicodeScalars)
            } else {
                for scalar in character.unicodeScalars { add(String(scalar).unicodeScalars) }
            }
        }
        out += buffer + "\r\n"
    }

    /// Line breaks in a value or parameter would start a new property, so they never reach the output.
    private static func flat(_ s: String) -> String {
        // Other control characters may not be in iCalendar text or in the XML a server puts it in: one of them can
        // make a whole calendar unreadable.
        guard s.unicodeScalars.contains(where: isControl) else { return s }
        let spaced = String(s.map { $0 == "\r" || $0 == "\n" || $0 == "\r\n" || $0.unicodeScalars.allSatisfy(isSeparator) ? " " : $0 })
        return String(String.UnicodeScalarView(spaced.unicodeScalars.filter { !isControl($0) }))
    }

    private static func isControl(_ s: Unicode.Scalar) -> Bool {
        (s.value < 0x20 && s != "\t") || s.value == 0x7F || s.value == 0xFFFE || s.value == 0xFFFF || isSeparator(s)
    }

    /// Next line, line separator and paragraph separator: text to iCalendar, but some readers end a line there.
    private static func isSeparator(_ s: Unicode.Scalar) -> Bool { s == "\u{85}" || s == "\u{2028}" || s == "\u{2029}" }

    private static func render(_ property: ICalProperty) -> String {
        var text = property.name
        for key in property.params.keys.sorted() {
            guard let raw = property.params[key] else { continue }
            // Several quoted values, as in MEMBER="mailto:a","mailto:b", are read without the outer quotes.
            let parts = flat(raw).components(separatedBy: "\",\"")
            text += ";" + key + "=" + parts.map { part in
                var value = ""
                for scalar in part.unicodeScalars { value.unicodeScalars.append(scalar == "\"" ? "'" : scalar) }
                let quote = parts.count > 1 || value.unicodeScalars.contains { $0 == ":" || $0 == ";" || $0 == "," }
                return quote ? "\"\(value)\"" : value
            }.joined(separator: ",")
        }
        return text + ":" + flat(property.value)
    }

    /// Splits `NAME;P=V;Q="a:b":value` at the first ':' or ';' outside quotes. By scalars, like `parse`: a value may
    /// start with a combining one.
    private static func splitContentLine(_ line: String.UnicodeScalarView) throws -> (name: String, params: [String: String], value: String) {
        var segments: [String.UnicodeScalarView] = []
        var current = String.UnicodeScalarView()
        var inQuotes = false
        var value: String?
        for index in line.indices {
            let scalar = line[index]
            if scalar == "\"" { inQuotes.toggle() }
            if !inQuotes && scalar == ";" {
                segments.append(current)
                current = String.UnicodeScalarView()
            } else if !inQuotes && scalar == ":" {
                value = String(line[line.index(after: index)...])
                break
            } else {
                current.append(scalar)
            }
        }
        guard let rawValue = value else {
            throw ICalError.malformed("missing ':' in content line")
        }
        segments.append(current)

        let name = String(segments[0]).uppercased()
        guard !name.isEmpty else { throw ICalError.malformed("content line without a name") }
        var params: [String: String] = [:]
        for segment in segments.dropFirst() {
            guard let equals = segment.firstIndex(of: "=") else {
                throw ICalError.malformed("parameter without '=' in \(name)")
            }
            var param = segment[segment.index(after: equals)...]
            if param.count >= 2 && param.first == "\"" && param.last == "\"" {
                param = param.dropFirst().dropLast()
            }
            params[String(segment[..<equals]).uppercased()] = String(param)
        }
        return (name, params, rawValue)
    }

    // MARK: TEXT values

    public static func escapeText(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var afterReturn = false
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\", ";", ",": out.append(contentsOf: ["\\", scalar])
            case "\n" where afterReturn: break // the second half of a line break already written
            case "\n", "\r", "\u{85}", "\u{2028}", "\u{2029}": out.append(contentsOf: ["\\", "n"])
            default: out.append(scalar)
            }
            afterReturn = scalar == "\r"
        }
        return String(out)
    }

    public static func unescapeText(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var escaping = false
        for scalar in s.unicodeScalars {
            if escaping {
                out.append(scalar == "n" || scalar == "N" ? "\n" : scalar)
                escaping = false
            } else if scalar == "\\" {
                escaping = true
            } else {
                out.append(scalar)
            }
        }
        if escaping { out.append("\\") }
        return String(out)
    }

    /// Splits on unescaped commas, unescapes each part, trims spaces and drops empty parts.
    public static func splitList(_ value: String) -> [String] {
        var parts: [String] = []
        var current = String.UnicodeScalarView()
        var escaping = false
        for scalar in value.unicodeScalars {
            if !escaping && scalar == "," {
                parts.append(String(current))
                current = String.UnicodeScalarView()
                continue
            }
            current.append(scalar)
            escaping = !escaping && scalar == "\\"
        }
        parts.append(String(current))
        return parts
            .map { unescapeText($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public static func joinList(_ values: [String]) -> String {
        values.map(escapeText).joined(separator: ",")
    }

    // MARK: Dates

    public static func date(_ property: ICalProperty, floatingZone: TimeZone = .current) -> ICalDate? {
        let raw = property.value.trimmingCharacters(in: .whitespaces)
        if param(property, "VALUE")?.uppercased() == "DATE" || raw.count == 8 {
            guard let day = parseCompact(String(raw.prefix(8)), zone: floatingZone) else { return nil }
            return ICalDate(date: day, allDay: true, timeZone: floatingZone, isUTC: false)
        }
        if raw.hasSuffix("Z") {
            guard let instant = parseCompact(String(raw.dropLast()), zone: utcZone) else { return nil }
            return ICalDate(date: instant, allDay: false, timeZone: nil, isUTC: true)
        }
        let zone = param(property, "TZID").flatMap(ICalTimeZone.resolve) ?? floatingZone
        guard let local = parseCompact(raw, zone: zone) else { return nil }
        return ICalDate(date: local, allDay: false, timeZone: zone, isUTC: false)
    }

    /// EXDATE and RDATE may hold several comma-separated values.
    public static func dates(_ property: ICalProperty, floatingZone: TimeZone = .current) -> [ICalDate] {
        property.value.split(separator: ",").compactMap { piece in
            date(ICalProperty(property.name, String(piece), params: property.params), floatingZone: floatingZone)
        }
    }

    public static func dateProperty(_ name: String, _ date: Date, allDay: Bool, timeZone: TimeZone?) -> ICalProperty {
        if allDay {
            let text = compact(date, zone: timeZone ?? .current, time: false, utc: false)
            return ICalProperty(name, text, params: ["VALUE": "DATE"])
        }
        guard let zone = timeZone else {
            return ICalProperty(name, compact(date, zone: utcZone, time: true, utc: true))
        }
        return ICalProperty(name, compact(date, zone: zone, time: true, utc: false), params: ["TZID": zone.identifier])
    }

    /// Parses `PT1H`, `-PT15M`, `P1D`, `P1W`, `P1DT2H30M` into seconds.
    public static func duration(_ value: String) -> TimeInterval? {
        var text = Substring(value.trimmingCharacters(in: .whitespaces))
        var sign: Double = 1
        if text.hasPrefix("-") {
            sign = -1
            text = text.dropFirst()
        } else if text.hasPrefix("+") {
            text = text.dropFirst()
        }
        guard text.hasPrefix("P") else { return nil }
        text = text.dropFirst()

        var total: Double = 0
        var number = ""
        var inTime = false
        var sawComponent = false
        for character in text {
            if ("0"..."9").contains(character) {
                number.append(character)
                continue
            }
            if character == "T" {
                guard number.isEmpty, !inTime else { return nil }
                inTime = true
                continue
            }
            guard let amount = Double(number) else { return nil }
            number = ""
            sawComponent = true
            switch (character, inTime) {
            case ("W", false): total += amount * 604_800
            case ("D", false): total += amount * 86_400
            case ("H", true): total += amount * 3_600
            case ("M", true): total += amount * 60
            case ("S", true): total += amount
            default: return nil
            }
        }
        // A non-finite or absurd value (a hostile server) would break JSON encoding downstream.
        guard number.isEmpty, sawComponent, total.isFinite, total <= 315_360_000 else { return nil }
        return sign * total
    }

    public static func formatDuration(_ seconds: TimeInterval) -> String {
        // Clamped to ten years so a hostile value cannot trap the conversion.
        let total = Int(min(abs(seconds), 315_360_000).rounded())
        guard total > 0 else { return "PT0S" }
        var out = (seconds < 0 ? "-" : "") + "P"
        let days = total / 86_400
        var rest = total % 86_400
        if days > 0 { out += "\(days)D" }
        if rest > 0 {
            out += "T"
            let hours = rest / 3_600
            rest %= 3_600
            let minutes = rest / 60
            let secs = rest % 60
            if hours > 0 { out += "\(hours)H" }
            if minutes > 0 { out += "\(minutes)M" }
            if secs > 0 { out += "\(secs)S" }
        }
        return out
    }

    public static func utcStamp(_ date: Date) -> String {
        compact(date, zone: utcZone, time: true, utc: true)
    }

    // MARK: Helpers shared with RRule and ICalTimeZone

    /// yyyyMMdd, optionally followed by THHmmss and Z, in `zone`.
    static func compact(_ date: Date, zone: TimeZone, time: Bool, utc: Bool) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        var text = pad(parts.year ?? 0, 4) + pad(parts.month ?? 0, 2) + pad(parts.day ?? 0, 2)
        if time {
            text += "T" + pad(parts.hour ?? 0, 2) + pad(parts.minute ?? 0, 2) + pad(parts.second ?? 0, 2)
            if utc { text += "Z" }
        }
        return text
    }

    /// Parses yyyyMMdd or yyyyMMddTHHmmss as wall-clock time in `zone`.
    static func parseCompact(_ text: String, zone: TimeZone) -> Date? {
        let characters = Array(text)
        let hasTime = characters.count == 15 && characters[8] == "T"
        guard characters.count == 8 || hasTime else { return nil }

        func number(_ range: Range<Int>) -> Int? {
            let slice = String(characters[range])
            guard slice.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
            return Int(slice)
        }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8) else {
            return nil
        }
        var hour = 0
        var minute = 0
        var second = 0
        if hasTime {
            guard let h = number(9..<11), let mi = number(11..<13), let s = number(13..<15) else {
                return nil
            }
            hour = h
            minute = mi
            second = s
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }

    static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func param(_ property: ICalProperty, _ key: String) -> String? {
        property.params.first { $0.key.uppercased() == key }?.value
    }
}
