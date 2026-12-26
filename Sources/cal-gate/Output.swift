import CalGateCore
import Foundation

/// Prints command results: human lines by default, the wire JSON with `--json`.
struct Printer {
    let json: Bool
    let client: SocketClient

    private static let dateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = .current
        return formatter
    }()

    private static let dateOnly: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        return formatter
    }()

    /// Prints the result and returns the exit code.
    func render(_ command: CLICommand, _ result: JSONValue) throws -> Int32 {
        switch command.output {
        case .request:
            let record = try result.decode(RequestRecord.self)
            if json {
                let edits = (record.results ?? []).filter(\.edited).map(\.index)
                if let failure = CLIFailure.forRequest(record) {
                    print(pretty(CLIFailure.envelope(failure, request: result, edits: edits)))
                } else {
                    print(pretty(.object([
                        "request": result,
                        "edits": .array(edits.map { JSONValue.number(Double($0)) }),
                    ])))
                }
            } else {
                printRequest(record)
            }
            // A cancelled request is the outcome `cancel` asked for, so it succeeds.
            if command.method == "cancel" && record.state == .cancelled {
                return CLIExit.ok
            }
            return CLIExit.code(for: record)

        case .requests:
            let records = try result.decode([RequestRecord].self)
            if json {
                print(pretty(result))
            } else if records.isEmpty {
                print("no requests waiting for approval")
            } else {
                for record in records {
                    let summary = record.operations.map(describe).joined(separator: "; ")
                    printLine("\(record.id)  \(record.state.rawValue)  \(record.agent.label)  \(summary)")
                }
            }
            return CLIExit.ok

        case .calendars, .lists:
            let items = try result.decode([CalendarLevel].self)
            if json {
                print(pretty(result))
            } else {
                for item in items {
                    printLine("\(item.calendar.id)  \(VisibleText.show(item.calendar.title))  \(VisibleText.show(item.calendar.account))  \(item.level.rawValue)")
                }
            }
            return CLIExit.ok

        case .events:
            let found = try result.decode(EventList.self)
            if json {
                print(pretty(result))
            } else {
                let titles = try calendarTitles()
                printGaps(found.incomplete)
                for event in found.events {
                    printLine(eventLine(event, calendars: titles))
                }
            }
            return CLIExit.ok

        case .event:
            let event = try result.decode(EventSnapshot.self)
            if json { print(pretty(result)) } else { printLine(eventLine(event, calendars: try calendarTitles())) }
            return CLIExit.ok

        case .reminders:
            let reminders = try result.decode([ReminderSnapshot].self)
            if json {
                print(pretty(result))
            } else {
                let titles = try listTitles()
                for reminder in reminders {
                    printLine(reminderLine(reminder, lists: titles))
                }
            }
            return CLIExit.ok

        case .reminder:
            let reminder = try result.decode(ReminderSnapshot.self)
            if json { print(pretty(result)) } else { printLine(reminderLine(reminder, lists: try listTitles())) }
            return CLIExit.ok

        case .search:
            let found = try result.decode(SearchResult.self)
            if json {
                print(pretty(result))
            } else {
                let calendars = try calendarTitles()
                let lists = try listTitles()
                printGaps(found.incomplete)
                for event in found.events { printLine(eventLine(event, calendars: calendars)) }
                for reminder in found.reminders { printLine(reminderLine(reminder, lists: lists)) }
                if found.events.isEmpty && found.reminders.isEmpty { print(found.incomplete.isEmpty ? "no matches" : "no matches in what could be read") }
            }
            return CLIExit.ok
        }
    }

    // MARK: Lines

    /// First, so that nobody takes the list for a whole one.
    private func printGaps(_ gaps: [String]) {
        for gap in gaps { printLine("note: this list is incomplete. \(gap)") }
    }

    private func calendarTitles() throws -> [String: String] {
        let response = try client.call("calendars")
        let items = try (response.result ?? .array([])).decode([CalendarLevel].self)
        return Dictionary(items.map { ($0.calendar.id, $0.calendar.title) }, uniquingKeysWith: { first, _ in first })
    }

    private func listTitles() throws -> [String: String] {
        let response = try client.call("lists")
        let items = try (response.result ?? .array([])).decode([CalendarLevel].self)
        return Dictionary(items.map { ($0.calendar.id, $0.calendar.title) }, uniquingKeysWith: { first, _ in first })
    }

    private func eventLine(_ event: EventSnapshot, calendars: [String: String]) -> String {
        let when = event.allDay
            ? Printer.dateOnly.string(from: event.start)
            : "\(Printer.dateTime.string(from: event.start)) - \(Printer.dateTime.string(from: event.end))"
        var line = "\(event.id)  \(when)  \(VisibleText.show(event.title))  [\(VisibleText.show(calendars[event.calendarId] ?? event.calendarId))]"
        if let tags = event.tags, !tags.isEmpty { line += "  " + tags.map { "#\(VisibleText.show($0))" }.joined(separator: " ") }
        if let status = event.status, status != "confirmed" { line += "  (\(status))" }
        return line
    }

    private func reminderLine(_ reminder: ReminderSnapshot, lists: [String: String]) -> String {
        var line = "\(reminder.id)  [\(reminder.completed ? "x" : " ")] \(VisibleText.show(reminder.title))"
        if let due = reminder.due {
            line += "  due " + (due.allDay ? Printer.dateOnly.string(from: due.date) : Printer.dateTime.string(from: due.date))
        }
        return line + "  [\(VisibleText.show(lists[reminder.calendarId] ?? reminder.calendarId))]"
    }

    private func printRequest(_ record: RequestRecord) {
        let who = record.decidedBy ?? "the user"
        switch record.state {
        case .applied: printLine("applied (request \(record.id))")
        case .partiallyApplied: printLine("partly applied (request \(record.id)): some items failed")
        case .failed: printLine("failed (request \(record.id))")
        case .cancelled: printLine("cancelled (request \(record.id))")
        case .applying: printLine("applying (request \(record.id))")
        case .expired: printLine("expired before \(who) decided (request \(record.id))")
        case .pending: printLine("waiting for the user's approval (request \(record.id), state pending)")
        case .denied:
            let reason = record.denyReason.map { ": \($0)" } ?? ""
            printLine("denied by \(who) (request \(record.id))\(reason)")
        case .refused:
            printLine("refused by policy (request \(record.id)): \(record.refusalCode ?? "refused"): \(record.refusalMessage ?? "")")
        }
        if let notice = record.notice { printLine("note: \(notice)") }

        let applied = record.finalOperations ?? record.operations
        guard let results = record.results, !results.isEmpty else {
            for (index, operation) in record.operations.enumerated() {
                printLine("  [\(index)] \(describe(operation))")
            }
            if record.state == .pending {
                printLine("Run: cal-gate status \(record.id) --wait (never resubmit).")
            }
            return
        }
        for result in results where applied.indices.contains(result.index) {
            let operation = applied[result.index]
            let status = result.ok ? "ok" : (result.error == "skipped" ? "skipped" : "failed")
            var line = "  [\(result.index)] \(status)  \(describe(operation))"
            if let itemId = result.itemId { line += "  item \(itemId)" }
            if !result.ok, let error = result.error, error != "skipped" { line += "  \(error)" }
            printLine(line)
            if result.edited, record.operations.indices.contains(result.index) {
                let changes = differences(record.operations[result.index], operation)
                printLine("      edited by \(who): " + (changes.isEmpty ? "no field changes" : changes.joined(separator: "; ")))
            }
        }
    }

    // MARK: Helpers

    /// Prints one line. Text from calendars and agents is in it: raw, it could clear the terminal or add lines of its own.
    private func printLine(_ line: String) { print(VisibleText.show(line)) }

    func pretty(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? String(decoding: encoder.encode(value), as: UTF8.self)) ?? "{}"
    }
}

/// One line describing an operation.
func describe(_ operation: CalGateCore.Operation) -> String {
    switch operation {
    case let .createEvent(fields): return "create event \(fields.title ?? "")"
    case let .editEvent(id, _, _): return "edit event \(id)"
    case let .deleteEvent(id, _): return "delete event \(id)"
    case let .moveEvent(id, target, _): return "move event \(id) to \(target)"
    case let .createReminder(fields): return "create reminder \(fields.title ?? "")"
    case let .editReminder(id, _): return "edit reminder \(id)"
    case let .setReminderCompleted(id, completed): return "\(completed ? "complete" : "uncomplete") reminder \(id)"
    case let .deleteReminder(id): return "delete reminder \(id)"
    }
}

/// Field-level differences between what the agent proposed and what was applied, e.g. `title: "A" -> "B"`.
func differences(_ proposed: CalGateCore.Operation, _ applied: CalGateCore.Operation) -> [String] {
    var before: [String: String] = [:]
    var after: [String: String] = [:]
    flatten((try? JSONValue.from(proposed)) ?? .null, into: &before)
    flatten((try? JSONValue.from(applied)) ?? .null, into: &after)
    return Set(before.keys).union(after.keys).sorted().compactMap { key in
        guard before[key] != after[key] else { return nil }
        return "\(key): \(before[key] ?? "none") -> \(after[key] ?? "none")"
    }
}

/// Flattens an encoded operation to `field.path -> value`, dropping the case name and tuple labels.
private func flatten(_ value: JSONValue, path: [String] = [], into out: inout [String: String]) {
    switch value {
    case let .object(members):
        for (key, member) in members {
            // The first segment is the operation case; `_0`/`_1` are unlabelled payloads.
            let next = path.isEmpty || key.hasPrefix("_") ? path : path + [key]
            flatten(member, path: path.isEmpty ? [key] : next, into: &out)
        }
    case let .string(text):
        out[path.dropFirst().joined(separator: ".")] = "\"\(text)\""
    case .null:
        out[path.dropFirst().joined(separator: ".")] = "none"
    default:
        let encoder = JSONEncoder()
        out[path.dropFirst().joined(separator: ".")] = (try? String(decoding: encoder.encode(value), as: UTF8.self)) ?? ""
    }
}
