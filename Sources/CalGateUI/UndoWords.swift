import CalGateCore

/// The words around an undo. What cal-gate says comes before any title, so that a long one cannot push it away.
@MainActor
extension Describe {
    static func undoQuestion(_ entries: [LogEntry]) -> String {
        guard entries.count == 1, let entry = entries.first else { return "Undo \(entries.count) changes?" }
        let item = entry.kind == .event ? "event" : "reminder"
        switch entry.action {
        case "create": return "Delete the \(item) the agent added?"
        case "delete": return "Add the deleted \(item) again?"
        case "move": return "Move the \(item) back?"
        case "complete": return "Mark the reminder as not completed?"
        case "uncomplete": return "Mark the reminder as completed?"
        default: return "Put the old version of the \(item) back?"
        }
    }

    static func undoText(_ entries: [LogEntry], warnings: [String]) -> String {
        guard entries.count == 1, let entry = entries.first else { return ([undoCounts(entries)] + warnings.map(visible)).joined(separator: "\n\n") }
        var what = goesBack(entry).map { $0 + "\n\n" } ?? ""
        what += quoted(entry.title)
        if case .event(let e)? = entry.after ?? entry.before { what += "\n\(range(e.start, e.end, allDay: e.allDay))" }
        return (warnings.map(visible) + [what]).joined(separator: "\n\n")
    }

    /// What the undo of an edit puts back. Before the title, so that a title cannot be taken for it.
    private static func goesBack(_ entry: LogEntry) -> String? {
        guard entry.action == "edit", var before = entry.before, let after = entry.after else { return nil }
        // An undo never changes who is invited.
        if case .event(var old) = before, case .event(let new) = after {
            (old.organizer, old.attendees) = (new.organizer, new.attendees)
            before = .event(old)
        }
        guard let names = changed(before, after) else { return nil }
        guard case .event(let old) = before, case .event(let new) = after, (old.start, old.end, old.allDay) != (new.start, new.end, new.allDay)
        else { return "Goes back: \(names)" }
        return "Goes back: \(names)\nOld time: \(range(old.start, old.end, allDay: old.allDay))"
    }

    /// "1 added item is deleted, 2 changed items get their old version back."
    private static func undoCounts(_ entries: [LogEntry]) -> String {
        func part(_ actions: Set<String>, _ one: String, _ many: String) -> String? {
            let count = entries.filter { actions.contains($0.action) }.count
            return count == 0 ? nil : "\(count) \(count == 1 ? one : many)"
        }
        return [part(["create"], "added item is deleted", "added items are deleted"),
                part(["delete"], "deleted item is added again", "deleted items are added again"),
                part(["move"], "moved item goes back", "moved items go back"),
                part(["edit", "complete", "uncomplete"], "changed item gets its old version back", "changed items get their old version back")]
            .compactMap { $0 }.joined(separator: ", ") + "."
    }

    static func undone(_ count: Int, of total: Int) -> String {
        count == total ? "Undone (\(count) change\(count == 1 ? "" : "s"))." : "\(count) of \(total) changes were undone."
    }

    static func undoFailed(_ why: String) -> String {
        guard why.hasPrefix("check the item") else { return "Not undone. \(plain(why))" }
        return "The undo was not confirmed. Look at the item in Calendar or Reminders before you try again." + detail(why)
    }

    /// Read for the change log in the sidebar, which shows only a number.
    static func undosWaiting(questions: Int, results: Int) -> String {
        [questions == 0 ? nil : "\(questions) undo question\(questions == 1 ? "" : "s") to answer",
         results == 0 ? nil : "\(results) undo result\(results == 1 ? "" : "s") to read"].compactMap { $0 }.joined(separator: ", ")
    }

    static func conflictHeading(_ conflicts: [UndoConflict]) -> String {
        let count = Set(conflicts.map(\.entryId)).count
        return count > 1 ? "\(count) items are not as the agent left them" : "This item is not as the agent left it"
    }

    static func conflictText(_ conflict: UndoConflict, entry: LogEntry?) -> String {
        if let message = conflict.message { return visible(message) }
        if entry?.completed == false { return "cal-gate does not know if this change was made. Look in Calendar or Reminders first." }
        if conflict.current == nil { return "This item can no longer be found." }
        return "This changed after the agent's change. Undoing \(entry?.action == "create" ? "deletes it" : "removes the later changes")."
    }
}
