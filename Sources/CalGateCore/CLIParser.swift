import Foundation

/// Bad command line. The CLI prints the message and exits 2.
public struct CLIUsageError: Error, Equatable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }
}

/// One parsed command: the wire call to make and how to print its result.
public struct CLICommand: Equatable {
    /// How the result is printed.
    public enum Output: Equatable {
        case events, event, reminders, reminder, calendars, lists, search, request, requests
    }

    public var method: String
    public var params: JSONValue
    public var output: Output
    public var json: Bool
    /// Socket path from the hidden `--socket` flag; nil means the agent socket.
    public var socket: String?
    /// Set for `batch FILE|-`: the caller reads the file and calls `applyBatch`.
    public var batchSource: String?

    public init(method: String, params: JSONValue, output: Output, json: Bool, socket: String? = nil, batchSource: String? = nil) {
        self.method = method
        self.params = params
        self.output = output
        self.json = json
        self.socket = socket
        self.batchSource = batchSource
    }
}

/// Exit codes of the agent CLI. Documented in SKILL.md.
public enum CLIExit {
    public static let ok: Int32 = 0
    public static let error: Int32 = 1
    public static let usage: Int32 = 2
    public static let denied: Int32 = 3
    public static let refused: Int32 = 4
    public static let notFound: Int32 = 5
    public static let expired: Int32 = 6
    public static let notRunning: Int32 = 7
    public static let pending: Int32 = 8

    /// The exit code for a request outcome.
    public static func code(for state: RequestState) -> Int32 {
        switch state {
        case .applied: return ok
        case .partiallyApplied, .failed, .cancelled, .applying: return error
        case .denied: return denied
        case .refused: return refused
        case .expired: return expired
        case .pending: return pending
        }
    }

    /// The exit code for a stored request. A refusal for a hidden calendar or an unknown item is "not found" (5),
    /// the same answer as a missing request, so the caller cannot tell a hidden calendar from a missing one.
    public static func code(for record: RequestRecord) -> Int32 {
        if record.state == .refused, record.refusalCode == "hidden_or_not_found" {
            return notFound
        }
        return code(for: record.state)
    }

    /// The exit code for an error the app reported.
    public static func code(forWireError code: String) -> Int32 {
        switch code {
        case "not_found": return notFound
        case "bad_request": return usage
        default: return error
        }
    }
}

/// Parses `cal-gate` arguments. `env` supplies `CAL_GATE_AGENT`; `now` anchors default ranges.
public func parseCLI(_ args: [String], env: [String: String] = [:], now: Date = Date()) throws -> CLICommand {
    var parser = ArgumentParser(args: args, env: env, now: now)
    return try parser.parse()
}

/// Reads the operations of `batch` (a JSON array in the wire form). Returns them for `applyBatch`.
public func batchOperations(_ data: Data) throws -> [Operation] {
    do {
        return try JSONCoding.decoder.decode([Operation].self, from: data)
    } catch {
        throw CLIUsageError("batch input must be a JSON array of operations: \(error)")
    }
}

/// Puts the operations read from a batch file into the submit command.
public func applyBatch(_ command: CLICommand, operations: [Operation]) throws -> CLICommand {
    var submit = try command.params.decode(SubmitParams.self)
    submit.operations = operations
    var updated = command
    updated.params = try JSONValue.from(submit)
    updated.batchSource = nil
    return updated
}

// MARK: Parsing

private struct ArgumentParser {
    let args: [String]
    let env: [String: String]
    let now: Date
    private var positional: [String] = []
    private var values: [String: [String]] = [:]
    private var flags: Set<String> = []

    init(args: [String], env: [String: String], now: Date) {
        self.args = args
        self.env = env
        self.now = now
    }

    static let flagNames: Set<String> = [
        "json", "all-day", "open", "completed", "reminders", "no-wait", "wait",
    ]
    static let valueNames: Set<String> = [
        "from", "to", "calendar", "list", "title", "start", "end", "time-zone", "location", "notes", "url",
        "alarm", "availability", "repeat", "interval", "until", "count", "span", "due", "due-from", "due-to",
        "priority", "agent", "wait-seconds", "socket", "tag", "status", "privacy", "color",
    ]

    static let common: Set<String> = ["json", "agent", "socket"]
    static let write: Set<String> = common.union(["no-wait", "wait-seconds"])
    static let eventFieldNames: Set<String> = [
        "calendar", "title", "start", "end", "all-day", "time-zone", "location", "notes", "url", "alarm",
        "availability", "repeat", "interval", "until", "count", "tag", "status", "privacy", "priority", "color",
    ]
    static let reminderFieldNames: Set<String> = [
        "list", "title", "notes", "url", "start", "due", "priority", "alarm", "repeat", "interval", "until", "count",
    ]

    /// Options each command accepts. Anything else is a usage error rather than silently ignored.
    static func allowed(_ command: String) -> Set<String>? {
        switch command {
        case "calendars", "lists", "event", "reminder", "pending", "complete", "uncomplete", "delete-reminder", "cancel":
            return common
        case "events": return common.union(["from", "to", "calendar", "tag"])
        case "search": return common.union(["from", "to", "reminders"])
        case "reminders": return common.union(["list", "open", "completed", "due-from", "due-to"])
        case "create-event": return write.union(eventFieldNames)
        case "edit-event": return write.union(eventFieldNames).subtracting(["calendar"]).union(["span"])
        case "delete-event": return write.union(["span"])
        case "move-event": return write.union(["to", "span"])
        case "create-reminder": return write.union(reminderFieldNames)
        case "edit-reminder": return write.union(reminderFieldNames).subtracting(["list"])
        case "batch": return write
        case "status": return common.union(["wait", "wait-seconds"])
        default: return nil
        }
    }

    mutating func parse() throws -> CLICommand {
        try scan()
        guard let command = positional.first else {
            throw CLIUsageError("missing command")
        }
        let rest = Array(positional.dropFirst())
        guard let allowed = ArgumentParser.allowed(command) else {
            throw CLIUsageError("unknown command \(command)")
        }
        for name in flags.union(values.keys) where !allowed.contains(name) {
            throw CLIUsageError("--\(name) is not valid for \(command)")
        }
        let json = flags.contains("json")
        let socket = value("socket")
        // The hidden --socket flag is for tests. It must never point at the human socket.
        if let socket, URL(fileURLWithPath: socket).lastPathComponent == "human.sock" {
            throw CLIUsageError("--socket cannot be the human socket")
        }
        let label = value("agent") ?? env["CAL_GATE_AGENT"] ?? "unknown"

        func output(_ method: String, _ params: JSONValue, _ kind: CLICommand.Output, batch: String? = nil) -> CLICommand {
            CLICommand(method: method, params: params, output: kind, json: json, socket: socket, batchSource: batch)
        }
        func positionals(_ count: Int, _ usage: String) throws {
            guard rest.count == count else { throw CLIUsageError("usage: cal-gate \(usage)") }
        }
        func id(_ usage: String) throws -> String {
            try positionals(1, usage)
            return rest[0]
        }
        func submit(_ operations: [Operation]) throws -> CLICommand {
            var wait: Int?
            if flags.contains("no-wait") {
                wait = 0
            } else if let seconds = value("wait-seconds") {
                wait = try nonNegative(seconds, "--wait-seconds")
            }
            let params = SubmitParams(operations: operations, label: label, wait: wait)
            return output("submit", try JSONValue.from(params), .request)
        }

        switch command {
        case "calendars":
            try positionals(0, "calendars")
            return output("calendars", .object([:]), .calendars)
        case "lists":
            try positionals(0, "lists")
            return output("lists", .object([:]), .lists)
        case "events":
            try positionals(0, "events --from DATE --to DATE [--calendar ID]... [--tag TAG]...")
            let from = try requiredDate("from")
            let to = try requiredDate("to", endOfDay: true)
            let params = EventsParams(from: from.date, to: to.date, calendarIds: values["calendar"], tags: values["tag"])
            return output("events", try JSONValue.from(params), .events)
        case "event":
            return output("event", try JSONValue.from(IDParams(id: id("event ID"))), .event)
        case "search":
            try positionals(1, "search TEXT [--from DATE --to DATE] [--reminders]")
            let from = try value("from").map { try date($0, endOfDay: false).date } ?? now.addingTimeInterval(-365 * 86_400)
            let to = try value("to").map { try date($0, endOfDay: true).date } ?? now.addingTimeInterval(365 * 86_400)
            let params = SearchParams(text: rest[0], from: from, to: to, includeReminders: flags.contains("reminders"))
            return output("search", try JSONValue.from(params), .search)
        case "reminders":
            try positionals(0, "reminders [--list ID]... [--open | --completed | --due-from DATE --due-to DATE]")
            let filter = try reminderFilter()
            let params = RemindersParams(calendarIds: values["list"], filter: filter)
            return output("reminders", try JSONValue.from(params), .reminders)
        case "reminder":
            return output("reminder", try JSONValue.from(IDParams(id: id("reminder ID"))), .reminder)
        case "create-event":
            try positionals(0, "create-event --calendar ID --title T --start S --end E [...]")
            guard let calendar = value("calendar") else { throw CLIUsageError("create-event needs --calendar") }
            guard let title = value("title") else { throw CLIUsageError("create-event needs --title") }
            guard value("start") != nil, value("end") != nil else {
                throw CLIUsageError("create-event needs --start and --end")
            }
            var fields = try eventFields(forCreate: true)
            fields.calendarId = calendar
            fields.title = title
            return try submit([.createEvent(fields)])
        case "edit-event":
            let eventId = try id("edit-event ID [fields] [--span this|future]")
            let fields = try eventFields(forCreate: false)
            guard fields != EventFields() else { throw CLIUsageError("edit-event has nothing to change") }
            return try submit([.editEvent(id: eventId, fields, span: try span())])
        case "delete-event":
            return try submit([.deleteEvent(id: id("delete-event ID [--span this|future]"), span: try span())])
        case "move-event":
            try positionals(1, "move-event ID --to CALENDAR_ID [--span this|future]")
            guard let target = value("to") else { throw CLIUsageError("move-event needs --to") }
            return try submit([.moveEvent(id: rest[0], toCalendar: target, span: try span())])
        case "create-reminder":
            try positionals(0, "create-reminder --list ID --title T [...]")
            guard let list = value("list") else { throw CLIUsageError("create-reminder needs --list") }
            guard let title = value("title") else { throw CLIUsageError("create-reminder needs --title") }
            var fields = try reminderFields()
            fields.calendarId = list
            fields.title = title
            return try submit([.createReminder(fields)])
        case "edit-reminder":
            let reminderId = try id("edit-reminder ID [fields]")
            let fields = try reminderFields()
            guard fields != ReminderFields() else { throw CLIUsageError("edit-reminder has nothing to change") }
            return try submit([.editReminder(id: reminderId, fields)])
        case "complete":
            return try submit([.setReminderCompleted(id: id("complete ID"), true)])
        case "uncomplete":
            return try submit([.setReminderCompleted(id: id("uncomplete ID"), false)])
        case "delete-reminder":
            return try submit([.deleteReminder(id: id("delete-reminder ID"))])
        case "batch":
            try positionals(1, "batch FILE|-")
            let placeholder = try submit([])
            return output("submit", placeholder.params, .request, batch: rest[0])
        case "status":
            let statusId = try id("status ID [--wait] [--wait-seconds N]")
            var wait: Int?
            if let seconds = value("wait-seconds") {
                wait = try nonNegative(seconds, "--wait-seconds")
            } else if flags.contains("wait") {
                wait = -1
            }
            return output("status", try JSONValue.from(StatusParams(id: statusId, wait: wait)), .request)
        case "pending":
            try positionals(0, "pending")
            return output("pending", .object([:]), .requests)
        case "cancel":
            return output("cancel", try JSONValue.from(IDParams(id: id("cancel ID"))), .request)
        default:
            throw CLIUsageError("unknown command \(command)")
        }
    }

    private mutating func scan() throws {
        var index = 0
        while index < args.count {
            let argument = args[index]
            index += 1
            guard argument.hasPrefix("--"), argument.count > 2 else {
                positional.append(argument)
                continue
            }
            var name = String(argument.dropFirst(2))
            var inline: String?
            if let equals = name.firstIndex(of: "=") {
                inline = String(name[name.index(after: equals)...])
                name = String(name[..<equals])
            }
            if ArgumentParser.flagNames.contains(name) {
                guard inline == nil else { throw CLIUsageError("--\(name) takes no value") }
                flags.insert(name)
            } else if ArgumentParser.valueNames.contains(name) {
                if let inline {
                    values[name, default: []].append(inline)
                } else {
                    guard index < args.count else { throw CLIUsageError("--\(name) needs a value") }
                    values[name, default: []].append(args[index])
                    index += 1
                }
            } else {
                throw CLIUsageError("unknown option --\(name)")
            }
        }
    }

    private func value(_ name: String) -> String? {
        values[name]?.last
    }

    private func requiredDate(_ name: String, endOfDay: Bool = false) throws -> (date: Date, allDay: Bool) {
        guard let text = value(name) else { throw CLIUsageError("events needs --\(name)") }
        return try date(text, endOfDay: endOfDay)
    }

    /// Parses a date. A date-only `--to` means the end of that day, so the day is included.
    private func date(_ text: String, endOfDay: Bool, timeZone: TimeZone = .current) throws -> (date: Date, allDay: Bool) {
        let parsed: (date: Date, allDay: Bool)
        do {
            parsed = try DateParsing.parse(text, timeZone: timeZone)
        } catch {
            throw CLIUsageError("cannot read date \"\(text)\": use YYYY-MM-DD or ISO 8601 such as 2026-11-05T14:30")
        }
        guard endOfDay, parsed.allDay else { return parsed }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return (calendar.date(byAdding: .day, value: 1, to: parsed.date) ?? parsed.date, parsed.allDay)
    }

    private func timeZone() throws -> TimeZone {
        guard let name = value("time-zone") else { return .current }
        guard let zone = TimeZone(identifier: name) else { throw CLIUsageError("unknown time zone \(name)") }
        return zone
    }

    private func nonNegative(_ text: String, _ option: String) throws -> Int {
        guard let number = Int(text), number >= 0 else {
            throw CLIUsageError("\(option) needs a whole number of 0 or more")
        }
        return number
    }

    private func span() throws -> Span {
        guard let text = value("span") else { return .this }
        guard let span = Span(rawValue: text) else { throw CLIUsageError("--span must be this or future") }
        return span
    }

    private func reminderFilter() throws -> ReminderFilter? {
        let chosen = [flags.contains("open"), flags.contains("completed"), value("due-from") != nil || value("due-to") != nil]
            .filter { $0 }.count
        guard chosen <= 1 else { throw CLIUsageError("choose one of --open, --completed, --due-from/--due-to") }
        if flags.contains("completed") { return .completed(from: nil, to: nil) }
        if value("due-from") != nil || value("due-to") != nil {
            guard let from = value("due-from"), let to = value("due-to") else {
                throw CLIUsageError("--due-from and --due-to go together")
            }
            return .dueBetween(try date(from, endOfDay: false).date, try date(to, endOfDay: true).date)
        }
        return flags.contains("open") ? .open : nil
    }

    /// Fields shared by create and edit. Only options given are set; `nil` means unchanged on edit.
    private func eventFields(forCreate: Bool) throws -> EventFields {
        let zone = try timeZone()
        var fields = EventFields()
        var allDay: Bool? = flags.contains("all-day") ? true : nil
        // A date without a time is that day here, whatever --time-zone says.
        if let text = value("start") {
            var parsed = try date(text, endOfDay: false, timeZone: zone)
            if parsed.allDay { parsed = try date(text, endOfDay: false) }
            fields.start = parsed.date
            if parsed.allDay { allDay = true } else if !forCreate, allDay == nil { allDay = false }
        }
        if let text = value("end") {
            var parsed = try date(text, endOfDay: false, timeZone: zone)
            if parsed.allDay { parsed = try date(text, endOfDay: false) }
            fields.end = parsed.date
            if parsed.allDay { allDay = true } else if !forCreate, allDay == nil { allDay = false }
        }
        fields.allDay = allDay
        fields.timeZone = value("time-zone")
        fields.title = forCreate ? nil : value("title")
        fields.location = value("location")
        fields.notes = value("notes")
        fields.url = value("url")
        fields.alarms = try alarms()
        if let availability = value("availability") {
            guard EventFields.availabilityValues.contains(availability) else {
                throw CLIUsageError("--availability must be busy, free, tentative or unavailable")
            }
            fields.availability = availability
        }
        let repeats = try recurrence(forCreate: forCreate)
        fields.recurrence = repeats.recurrence
        fields.clearRecurrence = repeats.clear
        try extendedFields(&fields, forCreate: forCreate)
        return fields
    }

    /// Tags, status, privacy, priority and color (CalDAV calendars only; the app refuses them elsewhere).
    /// `--tag` repeats; `--tag ""` clears the tags, and an empty value clears the others on edit.
    private func extendedFields(_ fields: inout EventFields, forCreate: Bool) throws {
        if let tags = values["tag"] {
            if tags.contains("") {
                guard tags.count == 1 else { throw CLIUsageError("--tag \"\" clears the tags and cannot be combined with other tags") }
                fields.tags = forCreate ? nil : []
            } else {
                var seen: [String] = []
                for tag in tags.map({ $0.trimmingCharacters(in: .whitespaces) }) where !tag.isEmpty && !seen.contains(tag) { seen.append(tag) }
                fields.tags = seen
            }
        }
        func choice(_ name: String, _ allowed: [String]) throws -> String? {
            guard let text = value(name) else { return nil }
            if text.isEmpty { return forCreate ? nil : "" }
            guard allowed.contains(text.lowercased()) else {
                throw CLIUsageError("--\(name) must be \(allowed.dropLast().joined(separator: ", ")) or \(allowed.last!)")
            }
            return text.lowercased()
        }
        fields.status = try choice("status", EventFields.statusValues)
        fields.privacy = try choice("privacy", EventFields.privacyValues)
        if let text = value("priority") {
            guard let priority = Int(text), (0...9).contains(priority) else { throw CLIUsageError("--priority must be 0-9") }
            fields.priority = forCreate && priority == 0 ? nil : priority
        }
        if let color = value("color") {
            if color.isEmpty {
                fields.color = forCreate ? nil : ""
            } else {
                let hex = color.hasPrefix("#") && color.count == 7 && color.dropFirst().allSatisfy(\.isHexDigit)
                guard hex || color.allSatisfy(\.isLetter) else { throw CLIUsageError("--color must be #RRGGBB or a CSS color name") }
                fields.color = hex ? color.uppercased() : color.lowercased()
            }
        }
    }

    private func reminderFields() throws -> ReminderFields {
        var fields = ReminderFields()
        fields.title = value("title")
        fields.notes = value("notes")
        fields.url = value("url")
        if let text = value("start") {
            fields.start = try reminderDate(text)
        }
        if let text = value("due") {
            fields.due = try reminderDate(text)
        }
        if let text = value("priority") {
            guard let priority = Int(text), (0...9).contains(priority) else {
                throw CLIUsageError("--priority must be 0-9")
            }
            fields.priority = priority
        }
        fields.alarms = try alarms()
        let repeats = try recurrence(forCreate: false)
        fields.recurrence = repeats.recurrence
        fields.clearRecurrence = repeats.clear
        return fields
    }

    private func reminderDate(_ text: String) throws -> DateComponentsValue {
        guard !text.isEmpty else {
            throw CLIUsageError("reminder dates cannot be cleared yet; give a date")
        }
        let parsed = try date(text, endOfDay: false)
        return DateComponentsValue(date: parsed.date, allDay: parsed.allDay)
    }

    /// `--alarm MINUTES` (repeatable) becomes an alarm that many minutes before. `--alarm ""` clears them.
    private func alarms() throws -> [Alarm]? {
        guard let texts = values["alarm"] else { return nil }
        if texts.contains("") { return [] }
        return try texts.map { text in
            Alarm(relativeSeconds: -Double(try nonNegative(text, "--alarm")) * 60)
        }
    }

    private func recurrence(forCreate: Bool) throws -> (recurrence: Recurrence?, clear: Bool?) {
        let hasDetail = value("interval") != nil || value("until") != nil || value("count") != nil
        guard let repeats = value("repeat") else {
            if hasDetail { throw CLIUsageError("--interval, --until and --count need --repeat") }
            return (nil, nil)
        }
        if repeats == "none" {
            if hasDetail { throw CLIUsageError("--repeat none takes no --interval, --until or --count") }
            return (nil, forCreate ? nil : true)
        }
        guard ["daily", "weekly", "monthly", "yearly"].contains(repeats) else {
            throw CLIUsageError("--repeat must be daily, weekly, monthly, yearly or none")
        }
        let interval = try value("interval").map { try positive($0, "--interval") } ?? 1
        if value("until") != nil && value("count") != nil {
            throw CLIUsageError("use --until or --count, not both")
        }
        let until = try value("until").map { text -> Date in
            let parsed = try date(text, endOfDay: false)
            return parsed.allDay ? Calendar.current.endOfDay(parsed.date) : parsed.date
        }
        let count = try value("count").map { try positive($0, "--count") }
        return (Recurrence(frequency: repeats, interval: interval, end: until, count: count), nil)
    }

    private func positive(_ text: String, _ option: String) throws -> Int {
        guard let number = Int(text), number >= 1 else {
            throw CLIUsageError("\(option) needs a whole number of 1 or more")
        }
        return number
    }
}
