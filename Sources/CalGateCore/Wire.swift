import Foundation

/// Generic JSON value carried in wire params and results.
public enum JSONValue: Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    /// Converts any encodable value (dates in the wire format of `JSONCoding`).
    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: JSONCoding.encoder.encode(value))
    }

    /// Converts to a typed value (dates in the wire format of `JSONCoding`).
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONCoding.decoder.decode(T.self, from: JSONEncoder().encode(self))
    }
}

/// A request line: `{"id":1,"method":"calendars","params":{}}`.
public struct WireRequest: Codable, Equatable {
    public var id: Int
    public var method: String
    public var params: JSONValue

    public init(id: Int, method: String, params: JSONValue = .object([:])) {
        self.id = id
        self.method = method
        self.params = params
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        method = try container.decode(String.self, forKey: .method)
        params = try container.decodeIfPresent(JSONValue.self, forKey: .params) ?? .object([:])
    }
}

/// Error reported to a caller. Codes: forbidden, unknown_method, bad_request, not_found, not_pending,
/// invalid, read_only, no_connection, internal.
public struct WireError: Error, Codable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// A response line. Exactly one of `result` or `error` is set.
public struct WireResponse: Codable, Equatable {
    public var id: Int
    public var ok: Bool
    public var result: JSONValue?
    public var error: WireError?

    public static func success(id: Int, result: JSONValue) -> WireResponse {
        WireResponse(id: id, ok: true, result: result, error: nil)
    }

    public static func failure(id: Int, error: WireError) -> WireResponse {
        WireResponse(id: id, ok: false, result: nil, error: error)
    }
}

/// Which methods a socket may call. The agent socket never reaches human methods.
public enum Role: Equatable {
    case agent
    case human
}

public enum WireMethods {
    /// Read methods both roles may call.
    public static let read: Set<String> = [
        "ping", "calendars", "lists", "events", "event", "reminders", "reminder", "search",
    ]
    /// Methods only the agent role may call.
    public static let agentOnly: Set<String> = ["submit", "status", "pending", "cancel"]
    /// Methods only the human role may call.
    public static let human: Set<String> = [
        "requests.pending", "requests.history", "approve", "deny", "log", "undo", "undo.warnings",
        "settings.get", "settings.update", "settings.patch", "level.set", "allCalendars", "subscribe",
        "accounts.list", "accounts.add", "accounts.remove", "accounts.refresh",
        "host.status", "host.install", "host.remove",
        "practice.start", "practice.stop", "practice.request",
    ]

    /// What the user waits for after a click: changes of agents make room for it (`Engine.forUser`). Reads for the windows
    /// follow every change, also those of agents, so they do not count.
    static let clicks: Set<String> = ["approve", "deny", "undo", "undo.warnings", "settings.update", "settings.patch", "level.set", "practice.start", "practice.stop"]

    public static func allowed(_ method: String, for role: Role) -> Bool {
        if read.contains(method) { return true }
        switch role {
        case .agent: return agentOnly.contains(method)
        case .human: return human.contains(method)
        }
    }

    public static func known(_ method: String) -> Bool {
        read.contains(method) || agentOnly.contains(method) || human.contains(method)
    }
}

/// The line pushed to subscribers after an engine update.
public let changedEventLine = #"{"event":"changed"}"#

/// Fan-out for engine updates. The app sets `engine.onUpdate = hub.fire`; every consumer subscribes here.
public final class UpdateHub {
    private let lock = NSLock()
    private var handlers: [UUID: () -> Void] = [:]

    public init() {}

    @discardableResult
    public func subscribe(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        handlers[token] = handler
        lock.unlock()
        return token
    }

    public func unsubscribe(_ token: UUID) {
        lock.lock()
        handlers[token] = nil
        lock.unlock()
    }

    /// Calls every handler on the caller's thread, outside the lock.
    public func fire() {
        lock.lock()
        let current = Array(handlers.values)
        lock.unlock()
        current.forEach { $0() }
    }
}

/// One client connection. The server (or an in-process caller) supplies `send`, which writes one
/// line. Close hooks run once, when the connection ends, so subscriptions can be released.
public final class Connection {
    private let lock = NSLock()
    private let sendLine: (String) -> Void
    private var closed = false
    private var hooks: [() -> Void] = []

    public init(send: @escaping (String) -> Void) {
        sendLine = send
    }

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !closed
    }

    /// Sends one line without a trailing newline.
    public func send(_ line: String) {
        sendLine(line)
    }

    /// Runs `hook` when the connection closes; immediately if it already has.
    public func onClose(_ hook: @escaping () -> Void) {
        lock.lock()
        if closed {
            lock.unlock()
            hook()
            return
        }
        hooks.append(hook)
        lock.unlock()
    }

    public func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let pending = hooks
        hooks = []
        lock.unlock()
        pending.forEach { $0() }
    }
}

/// Dispatches wire requests to the engine for one role. Shared by the socket server, the bridge
/// and in-process callers, so every path enforces the same role rules.
public final class Router {
    public let engine: Engine
    public let role: Role
    public let updates: UpdateHub
    /// Server accounts (CalDAV). Nil where the app has none; the `accounts.*` methods then fail.
    public let accounts: AccountManaging?
    /// Status and set-up of this Mac. Nil where the app has none; the `host.*` methods then fail.
    public let host: HostControlling?

    public init(engine: Engine, role: Role, updates: UpdateHub, accounts: AccountManaging? = nil, host: HostControlling? = nil) {
        self.engine = engine
        self.role = role
        self.updates = updates
        self.accounts = accounts
        self.host = host
    }

    /// Handles one request. `reply` may be called later (for waits) and from any thread. It must not block on a slow
    /// client: the socket server only queues the reply (`SocketServer.Channel`).
    /// `peer` is the caller's process identity; the agent label comes from `params.label`.
    public func handle(
        _ request: WireRequest,
        peer: AgentIdentity,
        reply: @escaping (WireResponse) -> Void,
        connection: Connection? = nil
    ) {
        let id = request.id
        guard WireMethods.allowed(request.method, for: role) else {
            let code = WireMethods.known(request.method) ? "forbidden" : "unknown_method"
            reply(.failure(id: id, error: WireError(code: code, message: "\(request.method) is not available here")))
            return
        }
        do {
            switch request.method {
            case "submit": try submit(request, peer: peer, connection: connection, reply: reply)
            case "status": try status(request, connection: connection, reply: reply)
            case "subscribe": try subscribe(id: id, connection: connection, reply: reply)
            case "accounts.add":
                // Contacts the server, which can take a while; never on the caller's thread.
                let p = try request.params.decode(AccountAddParams.self)
                let manager = try accountManager()
                DispatchQueue.global(qos: .userInitiated).async {
                    do { reply(.success(id: id, result: try JSONValue.from(manager.add(p)))) }
                    catch { reply(.failure(id: id, error: Router.wireError(error))) }
                }
            default:
                let isClick = role == .human && WireMethods.clicks.contains(request.method)
                let result = try isClick ? engine.forUser { try synchronous(request) } : synchronous(request)
                reply(.success(id: id, result: result))
            }
        } catch {
            reply(.failure(id: id, error: Router.wireError(error)))
        }
    }

    private func synchronous(_ request: WireRequest) throws -> JSONValue {
        let params = request.params
        switch request.method {
        case "ping":
            return .string("pong")
        case "calendars":
            return try JSONValue.from(visible(kind: .event))
        case "lists":
            return try JSONValue.from(visible(kind: .reminder))
        case "events":
            let p = try params.decode(EventsParams.self)
            return try JSONValue.from(try engine.events(from: p.from, to: p.to, calendarIds: p.calendarIds, tags: p.tags))
        case "event":
            return try JSONValue.from(try engine.event(id: params.decode(IDParams.self).id))
        case "reminders":
            let p = try params.decode(RemindersParams.self)
            return try JSONValue.from(try engine.reminders(calendarIds: p.calendarIds, filter: p.filter ?? .open))
        case "reminder":
            return try JSONValue.from(try engine.reminder(id: params.decode(IDParams.self).id))
        case "search":
            let p = try params.decode(SearchParams.self)
            let result = try engine.search(text: p.text, from: p.from, to: p.to, includeReminders: p.includeReminders ?? false)
            return try JSONValue.from(result)
        case "requests.pending":
            return try JSONValue.from(try engine.pending())
        case "pending":
            // Agents never see requests that touch a calendar hidden from them.
            return try JSONValue.from(try engine.pending().filter(engine.agentVisible))
        case "requests.history":
            let limit = try params.decode(HistoryParams.self).limit ?? 200
            return try JSONValue.from(try engine.history(limit: limit))
        case "cancel":
            let id = try params.decode(IDParams.self).id
            guard engine.agentVisible(try engine.request(id: id)) else { throw EngineError.notFound(id) }
            return try JSONValue.from(try engine.cancel(id: id))
        case "approve":
            let p = try params.decode(ApproveParams.self)
            let record = try engine.approve(id: p.id, by: p.by ?? "human", editedOperations: p.edited, skip: p.skip ?? [],
                                            shown: p.shown ?? [:], zone: p.timeZone ?? "", asked: p.asked, reasons: p.reasons)
            return try JSONValue.from(record)
        case "deny":
            let p = try params.decode(DenyParams.self)
            return try JSONValue.from(try engine.deny(id: p.id, by: p.by ?? "human", reason: p.reason))
        case "log":
            return try JSONValue.from(try engine.log(since: params.decode(LogParams.self).since))
        case "undo":
            let p = try params.decode(UndoParams.self)
            let by = p.by ?? "human"
            let force = p.force ?? false
            if let entryId = p.entryId {
                return try JSONValue.from(engine.undo(entryId: entryId, by: by, force: force, shown: p.shown))
            }
            if let requestId = p.requestId {
                // Without `shown` the window named one item at most, so nothing is overwritten on its word.
                return try JSONValue.from(engine.undo(requestId: requestId, by: by, force: force, shown: p.shown ?? []))
            }
            throw WireError(code: "bad_request", message: "undo needs entryId or requestId")
        case "undo.warnings":
            let p = try params.decode(UndoWarningsParams.self)
            if let requestId = p.requestId { return try JSONValue.from(engine.undoWarnings(requestId: requestId)) }
            guard let id = p.id else { throw WireError(code: "bad_request", message: "undo.warnings needs id or requestId") }
            return try JSONValue.from(engine.undoWarnings(entryId: id))
        case "settings.get":
            return try JSONValue.from(engine.settings())
        case "settings.update":
            try engine.updateSettings(params.decode(Settings.self))
            return try JSONValue.from(engine.settings())
        case "settings.patch":
            return try JSONValue.from(try engine.patchSettings(params.decode(SettingsPatch.self)))
        case "level.set":
            let p = try params.decode(LevelParams.self)
            try engine.setLevel(p.level, for: p.calendarId)
            return try JSONValue.from(engine.calendarLevels())
        case "allCalendars":
            return try JSONValue.from(engine.calendarLevels())
        case "accounts.list":
            return try JSONValue.from(accountManager().accounts())
        case "accounts.remove":
            let manager = try accountManager()
            try manager.remove(id: params.decode(IDParams.self).id)
            return try JSONValue.from(manager.accounts())
        case "host.status":
            return try JSONValue.from(hostControls().status())
        case "host.install", "host.remove":
            let host = try hostControls()
            let p = try params.decode(SetupParams.self)
            let message = try request.method == "host.install" ? host.install(p.item, replace: p.replace ?? false) : host.remove(p.item)
            // Every open window shows what is installed; tell them to look again.
            updates.fire()
            return .string(message)
        case "practice.start", "practice.stop":
            try engine.setPractice(request.method == "practice.start")
            return .bool(request.method == "practice.start")
        case "practice.request":
            try engine.setPractice(true)
            try hostControls().sendPracticeRequest()
            return .bool(true)
        case "accounts.refresh":
            let manager = try accountManager()
            manager.refresh()
            return try JSONValue.from(manager.accounts())
        default:
            throw WireError(code: "unknown_method", message: request.method)
        }
    }

    private func hostControls() throws -> HostControlling {
        guard let host else { throw WireError(code: "unavailable", message: "This cal-gate has no host controls.") }
        return host
    }

    private func accountManager() throws -> AccountManaging {
        guard let accounts else { throw WireError(code: "unavailable", message: "This cal-gate has no server accounts.") }
        return accounts
    }

    /// Calendars or lists the caller may see, with the level it has on them.
    private func visible(kind: ItemKind) -> [CalendarLevel] {
        engine.calendarLevels().filter { $0.level != .hidden && $0.calendar.kind == kind }
    }

    /// Submits a batch. Waits (when asked) and replies with the current record: applied, refused,
    /// denied, expired, or still pending when the wait runs out.
    /// Before a wait, a pending request sends an interim line `{"id":N,"pending":true,"request":"ID"}` so the
    /// client knows the ID if the connection drops (for example when the app quits).
    private func submit(
        _ request: WireRequest, peer: AgentIdentity, connection: Connection?, reply: @escaping (WireResponse) -> Void
    ) throws {
        let p = try request.params.decode(SubmitParams.self)
        let identity = AgentIdentity(
            label: Limits.label(p.label ?? peer.process ?? "unknown"), pid: peer.pid, process: peer.process, cwd: peer.cwd)
        let outcome = try engine.submit(p.operations, agent: identity)
        switch outcome {
        case let .applied(record), let .refused(_, _, record):
            reply(try .success(id: request.id, result: JSONValue.from(record)))
        case let .pending(record):
            let seconds = min(p.wait ?? engine.settings().approvalWaitSeconds, Router.longestWait)
            if seconds > 0 {
                connection?.send(#"{"id":\#(request.id),"pending":true,"request":"\#(record.id)"}"#)
            }
            try replyAfterWait(id: request.id, record: record, seconds: seconds, connection: connection, reply: reply)
        }
    }

    /// `wait` absent means no wait; -1 means the approval wait from settings; otherwise seconds.
    private func status(_ request: WireRequest, connection: Connection?, reply: @escaping (WireResponse) -> Void) throws {
        let p = try request.params.decode(StatusParams.self)
        let record = try engine.request(id: p.id)
        // A request touching a calendar hidden from agents is reported as not found, as if it did not exist.
        guard engine.agentVisible(record) else {
            throw WireError(code: "not_found", message: "not found: \(p.id)")
        }
        guard let wait = p.wait else {
            return reply(try .success(id: request.id, result: JSONValue.from(record)))
        }
        let seconds = min(wait < 0 ? engine.settings().approvalWaitSeconds : wait, Router.longestWait)
        try replyAfterWait(id: request.id, record: record, seconds: seconds, connection: connection, reply: reply)
    }

    /// One week, longer than any request may wait. Also keeps the arithmetic for the deadline in range.
    private static let longestWait = 7 * 86_400

    private func replyAfterWait(
        id: Int, record: RequestRecord, seconds: Int, connection: Connection?, reply: @escaping (WireResponse) -> Void
    ) throws {
        guard record.state == .pending, seconds > 0 else {
            return reply(try .success(id: id, result: JSONValue.from(record)))
        }
        try engine.wait(id: record.id, timeout: TimeInterval(seconds), owner: connection) { current in
            reply((try? JSONValue.from(current)).map { .success(id: id, result: $0) }
                ?? .failure(id: id, error: WireError(code: "internal", message: "could not encode request")))
        }
    }

    private func subscribe(id: Int, connection: Connection?, reply: @escaping (WireResponse) -> Void) throws {
        guard let connection else {
            throw WireError(code: "no_connection", message: "subscribe needs a socket connection")
        }
        let token = updates.subscribe { [weak connection] in
            connection?.send(changedEventLine)
        }
        connection.onClose { [updates] in updates.unsubscribe(token) }
        reply(.success(id: id, result: .object(["subscribed": .bool(true)])))
    }

    /// Maps engine and store errors to wire codes.
    public static func wireError(_ error: Error) -> WireError {
        switch error {
        case let wire as WireError:
            return wire
        case let EngineError.notFound(what), let StoreError.notFound(what):
            return WireError(code: "not_found", message: "not found: \(what)")
        case let EngineError.notPending(state):
            return WireError(code: "not_pending", message: "request is \(state.rawValue)")
        case EngineError.changedSinceShown:
            return WireError(code: "changed", message: "The item changed after it was shown, so nothing was applied. Check it again.")
        case let EngineError.invalidEdit(what), let StoreError.invalid(what), let StoreError.indistinct(what, _):
            return WireError(code: "invalid", message: what)
        case let StoreError.readOnly(what):
            return WireError(code: "read_only", message: "read only: \(what)")
        case let StoreError.backend(what):
            return WireError(code: "internal", message: what)
        case let failure as AgentSetup.Failure:
            return WireError(code: "setup", message: failure.errorDescription ?? "setup failed")
        case is DecodingError:
            return WireError(code: "bad_request", message: "\(error)")
        default:
            return WireError(code: "internal", message: "\(error)")
        }
    }
}

// MARK: Params

/// `tags`: keep events carrying any of these tags (case-insensitive).
struct EventsParams: Codable { var from: Date; var to: Date; var calendarIds: [String]?; var tags: [String]? = nil }
struct IDParams: Codable { var id: String }
struct RemindersParams: Codable { var calendarIds: [String]?; var filter: ReminderFilter? }
struct SearchParams: Codable { var text: String; var from: Date; var to: Date; var includeReminders: Bool? }
struct SubmitParams: Codable { var operations: [Operation]; var label: String?; var wait: Int? }
struct StatusParams: Codable { var id: String; var wait: Int? }
struct HistoryParams: Codable { var limit: Int? }
struct ApproveParams: Codable { var id: String; var by: String?; var edited: [Operation]?; var skip: [Int]?
    /// The items as the approving window showed them, by operation index.
    var shown: [Int: ItemSnapshot]? = nil
    /// The time zone its dates were shown in.
    var timeZone: String? = nil
    /// The operations of the request as it was shown, before edits.
    var asked: [Operation]? = nil
    /// The reasons that were shown with it.
    var reasons: [String]? = nil
}
struct DenyParams: Codable { var id: String; var by: String?; var reason: String? }
struct LogParams: Codable { var since: Date }
struct UndoParams: Codable { var entryId: String?; var requestId: String?; var by: String?; var force: Bool?
    /// The conflicts the user saw before choosing to undo anyway; only these are overwritten.
    var shown: [UndoConflict]? = nil
}
struct UndoWarningsParams: Codable { var id: String?; var requestId: String? }
struct SetupParams: Codable { var item: SetupItem.Kind; var replace: Bool? }
struct LevelParams: Codable { var calendarId: String; var level: AccessLevel }
