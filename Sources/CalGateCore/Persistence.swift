import Foundation
import os

public struct Settings: Codable, Equatable {
    public var levels: [String: AccessLevel]
    public var knownCalendars: [String]
    public var logRetentionDays: Int
    public var approvalWaitSeconds: Int
    public var pendingExpiryHours: Int

    public init(
        levels: [String: AccessLevel] = [:],
        knownCalendars: [String] = [],
        logRetentionDays: Int = 7,
        approvalWaitSeconds: Int = 1800,
        pendingExpiryHours: Int = 24
    ) {
        self.levels = levels
        self.knownCalendars = knownCalendars
        self.logRetentionDays = logRetentionDays
        self.approvalWaitSeconds = approvalWaitSeconds
        self.pendingExpiryHours = pendingExpiryHours
    }
}

public enum RequestState: String, Codable, CaseIterable {
    case pending
    /// Approved and being applied. Never decided again; a record left here by a crash becomes `failed`.
    case applying
    case applied
    case partiallyApplied
    case failed
    case denied
    case cancelled
    case expired
    /// Refused by policy before anything was stored or changed. Kept so history shows it.
    case refused
}

/// Changes to the settings the human side may make. Nil fields are left as they are.
public struct SettingsPatch: Codable, Equatable {
    public var logRetentionDays: Int?
    public var approvalWaitSeconds: Int?
    public var pendingExpiryHours: Int?

    public init(logRetentionDays: Int? = nil, approvalWaitSeconds: Int? = nil, pendingExpiryHours: Int? = nil) {
        self.logRetentionDays = logRetentionDays
        self.approvalWaitSeconds = approvalWaitSeconds
        self.pendingExpiryHours = pendingExpiryHours
    }
}

public struct AgentIdentity: Codable, Equatable {
    public var label: String
    public var pid: Int32?
    public var process: String?
    public var cwd: String?

    public init(label: String, pid: Int32? = nil, process: String? = nil, cwd: String? = nil) {
        self.label = label
        self.pid = pid
        self.process = process
        self.cwd = cwd
    }
}

public struct RequestRecord: Codable, Equatable, Identifiable {
    /// Random, "r_" followed by 12 base32 characters.
    public var id: String
    public var created: Date
    public var agent: AgentIdentity
    public var operations: [Operation]
    public var reasons: [String]
    public var state: RequestState
    public var decidedBy: String?
    public var decidedAt: Date?
    public var denyReason: String?
    /// What was actually applied when the user edited the request before approving.
    public var finalOperations: [Operation]?
    public var skipped: [Int]
    public var results: [OperationResult]?
    /// Policy refusal code and message, set only when `state` is `refused`.
    public var refusalCode: String?
    public var refusalMessage: String?
    /// Set when the outcome is known but the record could not be saved as final, so the caller must check the items.
    public var notice: String?
    /// The time zone whose midnights the whole-day dates here are; see `ZoneChange`. Nil in records of older versions.
    public var timeZone: String?
    /// The operations, by index, on items that count in days or in local time.
    var localItems: [Int]?
    /// The calendars of the items when the request was made, so that it stays hidden with them after an item is deleted.
    /// Nil in refused requests: agents can read this.
    var itemCalendars: [String]?
    /// The items whose repeat cal-gate wrote, so that it follows the start; any other repeat is the agent's own.
    public internal(set) var movedRepeats: [Int]?
    /// The operations, by index, that take along dates of their series that were changed on their own, with these dates as
    /// they were when the request was checked, or shown again.
    var changedDates: [Int: ChangedDates]?

    struct ChangedDates: Codable, Equatable {
        /// `EventSnapshot.datesKey`, nil when there are none.
        var key: String?
        /// What `reasons` says about them since they changed while the request waited.
        var reason: String?
    }

    mutating func note(_ dates: ChangedDates, at index: Int) {
        changedDates = changedDates ?? [:]
        changedDates?[index] = dates
    }

    public init(
        id: String,
        created: Date,
        agent: AgentIdentity,
        operations: [Operation],
        reasons: [String] = [],
        state: RequestState = .pending,
        decidedBy: String? = nil,
        decidedAt: Date? = nil,
        denyReason: String? = nil,
        finalOperations: [Operation]? = nil,
        skipped: [Int] = [],
        results: [OperationResult]? = nil,
        refusalCode: String? = nil,
        refusalMessage: String? = nil,
        notice: String? = nil
    ) {
        self.id = id
        self.created = created
        self.agent = agent
        self.operations = operations
        self.reasons = reasons
        self.state = state
        self.decidedBy = decidedBy
        self.decidedAt = decidedAt
        self.denyReason = denyReason
        self.finalOperations = finalOperations
        self.skipped = skipped
        self.results = results
        self.refusalCode = refusalCode
        self.refusalMessage = refusalMessage
        self.notice = notice
        timeZone = TimeZone.current.identifier
    }
}

public enum ItemSnapshot: Codable, Equatable {
    case event(EventSnapshot)
    case reminder(ReminderSnapshot)

    var id: String {
        switch self {
        case let .event(e): return e.id
        case let .reminder(r): return r.id
        }
    }

    var calendarId: String {
        switch self {
        case let .event(e): return e.calendarId
        case let .reminder(r): return r.calendarId
        }
    }

    var alarms: [Alarm] {
        switch self {
        case let .event(e): return e.alarms
        case let .reminder(r): return r.alarms
        }
    }
}

public struct LogEntry: Codable, Equatable, Identifiable {
    public var id: String
    public var time: Date
    public var agent: AgentIdentity
    public var requestId: String
    public var batchIndex: Int
    /// One of: create, edit, delete, move, complete, uncomplete, undo.
    public var action: String
    public var kind: ItemKind
    public var calendarId: String
    public var title: String
    public var span: Span?
    public var before: ItemSnapshot?
    public var after: ItemSnapshot?
    /// The agent's original operation when the user edited it before approving.
    public var proposed: Operation?
    public var approvedBy: String?
    public var undoneBy: String?
    public var undoneAt: Date?
    /// False while the change is being made: the entry is written first, with `after` nil, and set to
    /// true once the store change has finished. An incomplete entry after a crash means the item must be checked.
    public var completed: Bool = false
    /// For an `undo` entry: the ID of the entry it reverses. Nil for every other action.
    public var undoes: String?
    /// The time zone whose midnights the whole-day dates here are; see `ZoneChange`. Nil in records of older versions.
    public var timeZone: String?

    public init(
        id: String,
        time: Date,
        agent: AgentIdentity,
        requestId: String,
        batchIndex: Int,
        action: String,
        kind: ItemKind,
        calendarId: String,
        title: String,
        span: Span? = nil,
        before: ItemSnapshot? = nil,
        after: ItemSnapshot? = nil,
        proposed: Operation? = nil,
        approvedBy: String? = nil,
        undoneBy: String? = nil,
        undoneAt: Date? = nil,
        completed: Bool = false,
        undoes: String? = nil
    ) {
        self.id = id
        self.time = time
        self.agent = agent
        self.requestId = requestId
        self.batchIndex = batchIndex
        self.action = action
        self.kind = kind
        self.calendarId = calendarId
        self.title = title
        self.span = span
        self.before = before
        self.after = after
        self.proposed = proposed
        self.approvedBy = approvedBy
        self.undoneBy = undoneBy
        self.undoneAt = undoneAt
        self.completed = completed
        self.undoes = undoes
        timeZone = TimeZone.current.identifier
    }

    /// Entries written before `completed` existed have no key. Every such entry was written after its change
    /// had been made, so a missing key decodes as complete.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        time = try c.decode(Date.self, forKey: .time)
        agent = try c.decode(AgentIdentity.self, forKey: .agent)
        requestId = try c.decode(String.self, forKey: .requestId)
        batchIndex = try c.decode(Int.self, forKey: .batchIndex)
        action = try c.decode(String.self, forKey: .action)
        kind = try c.decode(ItemKind.self, forKey: .kind)
        calendarId = try c.decode(String.self, forKey: .calendarId)
        title = try c.decode(String.self, forKey: .title)
        span = try c.decodeIfPresent(Span.self, forKey: .span)
        before = try c.decodeIfPresent(ItemSnapshot.self, forKey: .before)
        after = try c.decodeIfPresent(ItemSnapshot.self, forKey: .after)
        proposed = try c.decodeIfPresent(Operation.self, forKey: .proposed)
        approvedBy = try c.decodeIfPresent(String.self, forKey: .approvedBy)
        undoneBy = try c.decodeIfPresent(String.self, forKey: .undoneBy)
        undoneAt = try c.decodeIfPresent(Date.self, forKey: .undoneAt)
        undoes = try c.decodeIfPresent(String.self, forKey: .undoes)
        completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? true
        timeZone = try c.decodeIfPresent(String.self, forKey: .timeZone)
    }
}

/// SQLite storage for settings, requests and the change log. Records are JSON, with the columns
/// used for lookup and pruning stored alongside.
public final class Persistence {
    private let db: Database
    private static let settingsKey = "settings"
    /// Raise when an older cal-gate could not read, or would damage, what this one writes.
    private static let version: Int64 = 1

    public init(db: Database) throws {
        self.db = db
        guard case let .int(version)? = try db.query("PRAGMA user_version", []).first?["user_version"], version <= Self.version else {
            throw DatabaseError.corrupt("cal-gate's data was written by a newer version. Install the latest cal-gate.")
        }
        try db.execute("PRAGMA user_version = \(Self.version)", [])
        try db.execute("""
            CREATE TABLE IF NOT EXISTS settings (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            )
            """, [])
        try db.execute("""
            CREATE TABLE IF NOT EXISTS requests (
                id TEXT PRIMARY KEY,
                state TEXT NOT NULL,
                created REAL NOT NULL,
                json TEXT NOT NULL
            )
            """, [])
        try db.execute("CREATE INDEX IF NOT EXISTS requests_state ON requests (state, created)", [])
        try db.execute("""
            CREATE TABLE IF NOT EXISTS log (
                id TEXT PRIMARY KEY,
                time REAL NOT NULL,
                json TEXT NOT NULL
            )
            """, [])
        try db.execute("CREATE INDEX IF NOT EXISTS log_time ON log (time)", [])
    }

    // MARK: Settings

    /// Returns the saved settings, or the defaults when none are saved yet. Throws when they cannot be read: taking the
    /// defaults then would forget every access level and delete old log entries.
    public func loadSettings() throws -> Settings {
        guard let row = try db.query("SELECT value FROM settings WHERE key = ?", [.text(Self.settingsKey)]).first else { return Settings() }
        guard case let .text(json)? = row["value"], let settings = try? JSONCoding.decoder.decode(Settings.self, from: Data(json.utf8)) else {
            throw DatabaseError.corrupt("cal-gate's settings cannot be read. Nothing was changed. A newer version may have written them: install the latest cal-gate.")
        }
        return settings
    }

    public func save(_ settings: Settings) throws {
        try db.execute(
            "INSERT OR REPLACE INTO settings (key, value) VALUES (?, ?)",
            [.text(Self.settingsKey), .text(try encode(settings))])
    }

    // MARK: Requests

    public func upsert(_ record: RequestRecord) throws {
        try db.execute(
            "INSERT OR REPLACE INTO requests (id, state, created, json) VALUES (?, ?, ?, ?)",
            [.text(record.id), .text(record.state.rawValue), .double(record.created.timeIntervalSince1970), .text(try encode(record))])
    }

    public func request(_ id: String) throws -> RequestRecord? {
        let rows = try db.query("SELECT json FROM requests WHERE id = ?", [.text(id)])
        return try decodeRows(rows, as: RequestRecord.self).first?.inZone(.current)
    }

    /// Newest first. A nil `states` returns requests in every state.
    public func requests(states: [RequestState]?, limit: Int, createdBefore date: Date? = nil) throws -> [RequestRecord] {
        var sql = "SELECT json FROM requests"
        var conditions: [String] = []
        var args: [SQLValue] = []
        if let states, !states.isEmpty {
            conditions.append("state IN (" + states.map { _ in "?" }.joined(separator: ", ") + ")")
            args = states.map { .text($0.rawValue) }
        }
        if let date {
            conditions.append("created < ?")
            args.append(.double(date.timeIntervalSince1970))
        }
        if !conditions.isEmpty { sql += " WHERE " + conditions.joined(separator: " AND ") }
        sql += " ORDER BY created DESC LIMIT ?"
        args.append(.int(Int64(limit)))
        return try decodeRows(try db.query(sql, args), as: RequestRecord.self).map { $0.inZone(.current) }
    }

    /// How many requests are in a state and how large they are together, without reading any.
    func size(of state: RequestState) throws -> (count: Int, bytes: Int) {
        let row = try db.query("SELECT count(*) AS n, coalesce(sum(length(CAST(json AS BLOB))), 0) AS bytes FROM requests WHERE state = ?",
                               [.text(state.rawValue)]).first
        guard case let .int(count)? = row?["n"], case let .int(bytes)? = row?["bytes"] else { return (0, 0) }
        return (Int(count), Int(bytes))
    }

    /// Deletes finished requests created before `date` and returns how many. They hold the text an agent sent, so
    /// they are kept no longer than the change log.
    public func pruneRequests(before date: Date) throws -> Int {
        let old = "created < ? AND state NOT IN ('pending', 'applying')"
        let count = try db.query("SELECT id FROM requests WHERE \(old)", [.double(date.timeIntervalSince1970)]).count
        if count > 0 { try db.execute("DELETE FROM requests WHERE \(old)", [.double(date.timeIntervalSince1970)]) }
        return count
    }

    /// Deletes all but the newest `count` requests in one state.
    func keepNewestRequests(_ count: Int, state: RequestState) throws {
        try db.execute("""
            DELETE FROM requests WHERE state = ? AND id NOT IN (
                SELECT id FROM requests WHERE state = ? ORDER BY created DESC, rowid DESC LIMIT ?
            )
            """, [.text(state.rawValue), .text(state.rawValue), .int(Int64(count))])
    }

    // MARK: Log

    public func append(_ entry: LogEntry) throws {
        try db.execute(
            "INSERT INTO log (id, time, json) VALUES (?, ?, ?)",
            [.text(entry.id), .double(entry.time.timeIntervalSince1970), .text(try encode(entry))])
    }

    public func update(_ entry: LogEntry) throws {
        try db.execute("UPDATE log SET json = ? WHERE id = ?", [.text(try encode(entry)), .text(entry.id)])
    }

    /// Removes one entry. Used only to withdraw an entry whose change never happened.
    public func delete(_ id: String) throws {
        try db.execute("DELETE FROM log WHERE id = ?", [.text(id)])
    }

    /// Entries at or after `date`, oldest first.
    public func log(since date: Date) throws -> [LogEntry] {
        let rows = try db.query(
            "SELECT json FROM log WHERE time >= ? ORDER BY time ASC, rowid ASC",
            [.double(date.timeIntervalSince1970)])
        return try decodeRows(rows, as: LogEntry.self).map { $0.inZone(.current) }
    }

    public func logEntry(_ id: String) throws -> LogEntry? {
        try decodeRows(db.query("SELECT json FROM log WHERE id = ?", [.text(id)]), as: LogEntry.self).first?.inZone(.current)
    }

    /// Deletes log entries older than `date` and returns how many.
    @discardableResult
    public func prune(before date: Date) throws -> Int {
        let old: [SQLValue] = [.double(date.timeIntervalSince1970)]
        guard case let .int(count)? = try db.query("SELECT COUNT(*) AS n FROM log WHERE time < ?", old).first?["n"], count > 0 else { return 0 }
        try db.execute("DELETE FROM log WHERE time < ?", old)
        return Int(count)
    }

    // MARK: Helpers

    private func encode<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONCoding.encoder.encode(value), as: UTF8.self)
    }

    /// One damaged row must not hide the others or block every approval, so it is left out and reported.
    private func decodeRows<T: Decodable>(_ rows: [[String: SQLValue]], as type: T.Type) throws -> [T] {
        rows.compactMap { row in
            guard case let .text(json)? = row["json"] else { return nil }
            do { return try JSONCoding.decoder.decode(type, from: Data(json.utf8)) } catch {
                Self.log.error("A stored \(String(describing: type), privacy: .public) cannot be read and was left out")
                return nil
            }
        }
    }

    /// True when some entry of the change log cannot be read, so a missing entry does not mean that nothing was changed.
    func hasDamagedLog() throws -> Bool {
        let rows = try db.query("SELECT json FROM log", [])
        return try decodeRows(rows, as: LogEntry.self).count < rows.count
    }

    private static let log = Logger(subsystem: "com.alldeploy.calgate", category: "storage")
}
