import Foundation

/// Routes store calls to several backends: a primary store (EventKit) and stores that own every calendar and item
/// ID starting with their prefix (CalDAV: `caldav:`). Moving an item between backends is refused; policy refuses it
/// first with a clearer message.
public final class CompositeStore: CalendarStore {
    private let primary: CalendarStore
    private let others: [(prefix: String, store: CalendarStore)]

    public var onChange: (() -> Void)? {
        didSet {
            let forward = onChange
            primary.onChange = forward
            for other in others { other.store.onChange = forward }
        }
    }

    public init(primary: CalendarStore, others: [(prefix: String, store: CalendarStore)]) {
        self.primary = primary
        self.others = others
    }

    private func owner(_ id: String) -> CalendarStore {
        others.first { id.hasPrefix($0.prefix) }?.store ?? primary
    }

    private var stores: [CalendarStore] { [primary] + others.map(\.store) }

    /// Splits requested calendar IDs by owning store. Nil asks every store for everything.
    private func grouped(_ ids: [String]?) -> [(CalendarStore, [String]?)] {
        guard let ids else { return stores.map { ($0, nil) } }
        return stores.compactMap { store in
            let mine = ids.filter { owner($0) === store }
            return mine.isEmpty ? nil : (store, mine)
        }
    }

    private func sameOwner(_ id: String, _ calendarId: String?) throws {
        if let calendarId, owner(calendarId) !== owner(id) {
            throw StoreError.invalid("cannot move between accounts; create a copy and delete the original")
        }
    }

    public func canRead(_ kind: ItemKind) -> Bool { primary.canRead(kind) }

    public func calendars() -> [CalendarInfo] { stores.flatMap { $0.calendars() } }

    public func events(from: Date, to: Date, calendarIds: [String]?) throws -> [EventSnapshot] {
        // Several backends: one that fails (a CalDAV server down) is left out rather than failing the whole listing.
        // Asked for one backend's calendars only, its failure is the answer.
        let groups = grouped(calendarIds)
        var result: [EventSnapshot] = []
        for (store, ids) in groups {
            do { result += try store.events(from: from, to: to, calendarIds: ids) } catch {
                if groups.count == 1 || store === primary { throw error }
            }
        }
        return result.sorted { $0.start < $1.start }
    }

    public func read(from: Date, to: Date, calendarIds: [String], into reading: inout EventReading) throws {
        let groups = grouped(calendarIds)
        for (store, ids) in groups {
            do { try store.read(from: from, to: to, calendarIds: ids ?? [], into: &reading) } catch {
                if groups.count == 1 || store === primary { throw error }
                reading.add(unread: ids ?? [])
            }
        }
    }

    public func isAway(_ calendarId: String) -> Bool { owner(calendarId).isAway(calendarId) }

    public func event(id: String) throws -> EventSnapshot { try owner(id).event(id: id) }

    public func changedOccurrences(id: String) throws -> [EventSnapshot] { try owner(id).changedOccurrences(id: id) }

    public func seriesDates(id: String) throws -> [EventSnapshot] { try owner(id).seriesDates(id: id) }

    public func fetchChanges() { stores.forEach { $0.fetchChanges() } }

    public func checkReader() -> ItemReader {
        CompositeReader(store: self, primary: primary.checkReader(), others: others.map { ($0.prefix, $0.store.checkReader()) })
    }

    public func createEvent(_ fields: EventFields) throws -> EventSnapshot {
        guard let calendarId = fields.calendarId else { throw StoreError.invalid("calendar is required") }
        return try owner(calendarId).createEvent(fields)
    }

    public func updateEvent(id: String, _ fields: EventFields, span: Span) throws -> EventSnapshot {
        try sameOwner(id, fields.calendarId)
        return try owner(id).updateEvent(id: id, fields, span: span)
    }

    public func deleteEvent(id: String, span: Span) throws { try owner(id).deleteEvent(id: id, span: span) }

    public func updateEvent(id: String, _ fields: EventFields, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try sameOwner(id, fields.calendarId)
        return try owner(id).updateEvent(id: id, fields, span: span, checked: checked, dates: dates)
    }

    public func deleteEvent(id: String, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws { try owner(id).deleteEvent(id: id, span: span, checked: checked, dates: dates) }

    public func restoreEvent(_ snapshot: EventSnapshot, span: Span) throws -> EventSnapshot {
        try sameOwner(snapshot.id, snapshot.calendarId)
        return try owner(snapshot.id).restoreEvent(snapshot, span: span)
    }

    public func restoreEvent(_ snapshot: EventSnapshot, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try sameOwner(snapshot.id, snapshot.calendarId)
        return try owner(snapshot.id).restoreEvent(snapshot, span: span, checked: checked, dates: dates)
    }

    public func recreateEvent(_ snapshot: EventSnapshot) throws -> EventSnapshot {
        try owner(snapshot.calendarId).recreateEvent(snapshot)
    }

    public func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        try grouped(calendarIds).flatMap { try $0.0.reminders(calendarIds: $0.1, filter: filter) }
    }

    public func reminder(id: String) throws -> ReminderSnapshot { try owner(id).reminder(id: id) }

    public func createReminder(_ fields: ReminderFields) throws -> ReminderSnapshot {
        guard let calendarId = fields.calendarId else { throw StoreError.invalid("list is required") }
        return try owner(calendarId).createReminder(fields)
    }

    public func updateReminder(id: String, _ fields: ReminderFields) throws -> ReminderSnapshot {
        try sameOwner(id, fields.calendarId)
        return try owner(id).updateReminder(id: id, fields)
    }

    public func deleteReminder(id: String) throws { try owner(id).deleteReminder(id: id) }

    public func restoreReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot {
        try sameOwner(snapshot.id, snapshot.calendarId)
        return try owner(snapshot.id).restoreReminder(snapshot)
    }

    public func updateReminder(id: String, _ fields: ReminderFields, checked: ReminderSnapshot) throws -> ReminderSnapshot {
        try sameOwner(id, fields.calendarId)
        return try owner(id).updateReminder(id: id, fields, checked: checked)
    }

    public func deleteReminder(id: String, checked: ReminderSnapshot) throws { try owner(id).deleteReminder(id: id, checked: checked) }

    public func restoreReminder(_ snapshot: ReminderSnapshot, checked: ReminderSnapshot) throws -> ReminderSnapshot {
        try sameOwner(snapshot.id, snapshot.calendarId)
        return try owner(snapshot.id).restoreReminder(snapshot, checked: checked)
    }

    public func recreateReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot {
        try owner(snapshot.calendarId).recreateReminder(snapshot)
    }
}

private final class CompositeReader: ItemReader {
    private let store: CompositeStore
    private let primary: ItemReader
    private let others: [(prefix: String, reader: ItemReader)]

    init(store: CompositeStore, primary: ItemReader, others: [(prefix: String, reader: ItemReader)]) {
        (self.store, self.primary, self.others) = (store, primary, others)
    }

    private func owner(_ id: String) -> ItemReader { others.first { id.hasPrefix($0.prefix) }?.reader ?? primary }

    func calendars() -> [CalendarInfo] { store.calendars() }
    func event(id: String) throws -> EventSnapshot { try owner(id).event(id: id) }
    func changedOccurrences(id: String) throws -> [EventSnapshot] { try owner(id).changedOccurrences(id: id) }
    func reminder(id: String) throws -> ReminderSnapshot { try owner(id).reminder(id: id) }
}
