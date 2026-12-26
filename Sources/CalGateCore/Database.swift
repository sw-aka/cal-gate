import Foundation
import SQLite3

public enum SQLValue: Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
}

public enum DatabaseError: Error, Equatable {
    case open(String)
    case prepare(String)
    case step(String)
    case corrupt(String)
}

extension DatabaseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .corrupt(message): return message
        case let .open(message), let .prepare(message), let .step(message): return "the database reported: \(message)"
        }
    }
}

/// Thin wrapper over the system `libsqlite3`. Not shared across threads without the caller's own locking.
public final class Database {
    private var handle: OpaquePointer?

    /// Opens (creating if needed) the database at `path`. Use ":memory:" for tests.
    public init(path: String) throws {
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            sqlite3_close(handle)
            throw DatabaseError.open(message)
        }
        try execute("PRAGMA journal_mode = WAL", [])
    }

    deinit {
        sqlite3_close(handle)
    }

    public func execute(_ sql: String, _ args: [SQLValue]) throws {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw DatabaseError.step(errorMessage())
        }
    }

    public func query(_ sql: String, _ args: [SQLValue]) throws -> [[String: SQLValue]] {
        let statement = try prepare(sql, args)
        defer { sqlite3_finalize(statement) }

        var rows: [[String: SQLValue]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE {
                break
            }
            guard code == SQLITE_ROW else {
                throw DatabaseError.step(errorMessage())
            }
            var row: [String: SQLValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER:
                    row[name] = .int(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT:
                    row[name] = .double(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    row[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                default:
                    row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func prepare(_ sql: String, _ args: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DatabaseError.prepare(errorMessage())
        }
        // SQLITE_TRANSIENT: SQLite copies the bound text, so the Swift string need not outlive the call.
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, arg) in args.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch arg {
            case .null:
                code = sqlite3_bind_null(statement, index)
            case let .int(value):
                code = sqlite3_bind_int64(statement, index, value)
            case let .double(value):
                code = sqlite3_bind_double(statement, index, value)
            case let .text(value):
                code = sqlite3_bind_text(statement, index, value, -1, transient)
            }
            guard code == SQLITE_OK else {
                let message = errorMessage()
                sqlite3_finalize(statement)
                throw DatabaseError.prepare(message)
            }
        }
        return statement
    }

    private func errorMessage() -> String {
        handle.map { String(cString: sqlite3_errmsg($0)) } ?? "database is closed"
    }
}
