import CryptoKit
import Foundation

public enum StoreError: Error, Equatable {
    case notFound(String)
    case invalid(String)
    case readOnly(String)
    case backend(String)
    /// The change may have been made, or only a part of it: no clear answer came back. Its log entry must stay.
    case uncertain(String)
    /// The ID fits more than one date of a series in this calendar. Carries the calendar, so that agents get the reason only
    /// when they may see it.
    case indistinct(String, calendarId: String)

    public static let eventChanged = StoreError.backend("the event changed just now, so nothing was changed; look at it and try again")
    public static let reminderChanged = StoreError.backend("the reminder changed just now, so nothing was changed; look at it and try again")
    public static let otherDateChanged = StoreError.backend("another date of this repeating event changed just now, so nothing was changed; look at it and try again")

    /// Why a read failed, in words.
    static func reason(_ error: Error) -> String {
        switch error {
        case let StoreError.notFound(what), let StoreError.invalid(what), let StoreError.readOnly(what), let StoreError.backend(what),
             let StoreError.uncertain(what), let StoreError.indistinct(what, _): return what
        default: return "\(error)"
        }
    }

    var isUncertain: Bool { if case .uncertain = self { return true } else { return false } }
}

public enum ReminderFilter: Codable, Equatable {
    case open
    case completed(from: Date?, to: Date?)
    case dueBetween(Date, Date)
    case all
}

public extension EventSnapshot {
    /// Whether the dates of a series that were changed on their own are the same ones, in any order. What they say about the
    /// series itself does not count: the series is compared on its own.
    static func sameDates(_ a: [EventSnapshot], _ b: [EventSnapshot]) -> Bool {
        a.count == b.count && a.map(\.asDate).sorted { $0.id < $1.id } == b.map(\.asDate).sorted { $0.id < $1.id }
    }

    /// The same for two dates, or lists of them, that are not read at the same time: equal keys mean `sameDates`. A series can have
    /// thousands of dates, too many to keep with a request or to send along with a question.
    internal static func datesKey(_ dates: [EventSnapshot]) -> String? {
        guard let parts = try? dates.map({ try JSONCoding.encoder.encode($0.asDate) }) else { return nil }
        var hash = SHA256()
        for part in parts.sorted(by: { $0.lexicographicallyPrecedes($1) }) { hash.update(data: Data(SHA256.hash(data: part))) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Without what it says about the series, unless it is the series itself (`seriesDates`): then its repeat counts.
    private var asDate: EventSnapshot {
        var date = self
        // Some servers make a new time of change for every answer.
        (date.lastModified, date.seriesHasOtherPeople) = (nil, false)
        if id != seriesId { date.recurrence = nil }
        return date
    }

    /// Whether both are the same event with the same values. Both go through the persisted JSON form first, so sub-millisecond
    /// date precision in live store values does not read as a change.
    static func sameValues(_ a: EventSnapshot, _ b: EventSnapshot) -> Bool {
        var (a, b) = (a, b)
        (a.lastModified, b.lastModified) = (nil, nil)
        // Follows from the other occurrences, so it can change without this one. Who may be written to is checked apart.
        (a.seriesHasOtherPeople, b.seriesHasOtherPeople) = (nil, nil)
        // Requests and log entries from before this was recorded do not have it.
        if a.organizerIsCurrentUser == nil || b.organizerIsCurrentUser == nil { (a.organizerIsCurrentUser, b.organizerIsCurrentUser) = (nil, nil) }
        guard let first = JSONCoding.normalized(a) else { return false }
        return first == JSONCoding.normalized(b)
    }
}

public extension ReminderSnapshot {
    /// Whether nothing the user or an agent can see or write is different.
    static func sameValues(_ a: ReminderSnapshot, _ b: ReminderSnapshot) -> Bool {
        var (a, b) = (a, b)
        (a.lastModified, b.lastModified) = (nil, nil)
        guard let first = JSONCoding.normalized(a) else { return false }
        return first == JSONCoding.normalized(b)
    }
}

/// The EventKit-shaped surface the engine uses. `EventKitStore` implements it for real;
/// `MemoryStore` implements it in memory for the practice calendar and tests.
public protocol CalendarStore: ItemReader {
    /// For one check: a store that asks a server may answer several questions about one event from the same answer.
    func checkReader() -> ItemReader

    func events(from: Date, to: Date, calendarIds: [String]?) throws -> [EventSnapshot]
    /// Like `events`, for an answer that says what it leaves out: stops when `reading` is full and notes what cannot be read.
    /// `calendarIds` are calendars of this store.
    func read(from: Date, to: Date, calendarIds: [String], into reading: inout EventReading) throws
    /// True for a calendar this store had, whose server has not answered since cal-gate started.
    func isAway(_ calendarId: String) -> Bool
    func createEvent(_ fields: EventFields) throws -> EventSnapshot
    func updateEvent(id: String, _ fields: EventFields, span: Span) throws -> EventSnapshot
    func deleteEvent(id: String, span: Span) throws
    /// These, and `restoreEvent` with `checked`, are like the ones without, but only when the event is still `checked`, as it was read last. Whoever else can
    /// change the calendar has to be kept from coming between that comparison and the write, as far as the calendar allows.
    ///
    /// `dates` is what `seriesDates` gave for the series. When given, it must still be the same: a change to the whole
    /// series takes these dates along.
    func updateEvent(id: String, _ fields: EventFields, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot
    func deleteEvent(id: String, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws
    /// Writes every writable field of `snapshot` onto the existing item.
    func restoreEvent(_ snapshot: EventSnapshot, span: Span) throws -> EventSnapshot
    func restoreEvent(_ snapshot: EventSnapshot, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot
    /// Creates a new item from `snapshot`. The result has a new identifier.
    func recreateEvent(_ snapshot: EventSnapshot) throws -> EventSnapshot

    func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot]
    func createReminder(_ fields: ReminderFields) throws -> ReminderSnapshot
    func updateReminder(id: String, _ fields: ReminderFields) throws -> ReminderSnapshot
    func deleteReminder(id: String) throws
    func restoreReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot
    /// These write only when the reminder is still `checked`, as for events. A store that nobody else writes to need not look again.
    func updateReminder(id: String, _ fields: ReminderFields, checked: ReminderSnapshot) throws -> ReminderSnapshot
    func deleteReminder(id: String, checked: ReminderSnapshot) throws
    func restoreReminder(_ snapshot: ReminderSnapshot, checked: ReminderSnapshot) throws -> ReminderSnapshot
    func recreateReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot

    /// What a write to a whole series can overwrite: its dates that were changed on their own, and, where the store can tell,
    /// the series as all other dates have it, under the plain series ID. An event read by its ID does not show that when its
    /// first date was changed on its own.
    func seriesDates(id: String) throws -> [EventSnapshot]

    /// Asks for changes made on other devices that have not arrived yet. Returns at once; they come in later, or not.
    func fetchChanges()

    var onChange: (() -> Void)? { get set }

    /// False when the Mac does not let cal-gate read this kind of item at all.
    func canRead(_ kind: ItemKind) -> Bool
}

public extension CalendarStore {
    func canRead(_ kind: ItemKind) -> Bool { true }
    func isAway(_ calendarId: String) -> Bool { false }
    func checkReader() -> ItemReader { self }
    func seriesDates(id: String) throws -> [EventSnapshot] { try changedOccurrences(id: id) }
    func fetchChanges() {}
    func restoreEvent(_ snapshot: EventSnapshot, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try compare(checked, dates)
        return try restoreEvent(snapshot, span: span)
    }
    func updateEvent(id: String, _ fields: EventFields, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try compare(checked, dates)
        return try updateEvent(id: id, fields, span: span)
    }
    func deleteEvent(id: String, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws {
        try compare(checked, dates)
        try deleteEvent(id: id, span: span)
    }
    func updateReminder(id: String, _ fields: ReminderFields, checked: ReminderSnapshot) throws -> ReminderSnapshot { try updateReminder(id: id, fields) }
    func deleteReminder(id: String, checked: ReminderSnapshot) throws { try deleteReminder(id: id) }
    func restoreReminder(_ snapshot: ReminderSnapshot, checked: ReminderSnapshot) throws -> ReminderSnapshot { try restoreReminder(snapshot) }

    private func compare(_ checked: EventSnapshot, _ dates: [EventSnapshot]?) throws {
        guard let dates else { return }
        guard try EventSnapshot.sameDates(seriesDates(id: checked.seriesId), dates) else { throw StoreError.otherDateChanged }
    }
    func read(from: Date, to: Date, calendarIds: [String], into reading: inout EventReading) throws {
        let found = try events(from: from, to: to, calendarIds: calendarIds)
        reading.startWork()
        for event in found where !reading.isFull && reading.admits(event) { reading.add([event]) }
        reading.pauseWork()
    }
}
