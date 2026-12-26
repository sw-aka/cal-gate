import Foundation

/// A bidirectional line pipe (the SSH bridge, or an in-memory pair in tests).
public protocol LineTransport: AnyObject {
    /// Sends one line without a newline.
    func send(_ line: String)
    var onLine: ((String) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
}

/// What the app's UI talks to. Implemented in process (`LocalHumanAPI`) or over a transport (`RemoteHumanAPI`).
/// Completions may run on any thread.
public protocol HumanAPI: AnyObject {
    func call(_ method: String, _ params: JSONValue, completion: @escaping (Result<JSONValue, WireError>) -> Void)
    /// Called after any change the app made or pushed (`subscribe`).
    var onChange: (() -> Void)? { get set }
    var connected: Bool { get }
}

/// In-process human API. Calls go straight to a human `Router`; changes come from its `UpdateHub`.
public final class LocalHumanAPI: HumanAPI {
    private let router: Router
    private let connection = Connection { _ in }
    private var token: UUID?

    public var onChange: (() -> Void)?
    public var connected: Bool { true }

    public init(router: Router) {
        self.router = router
        token = router.updates.subscribe { [weak self] in
            self?.onChange?()
        }
    }

    deinit {
        if let token { router.updates.unsubscribe(token) }
    }

    public func call(_ method: String, _ params: JSONValue, completion: @escaping (Result<JSONValue, WireError>) -> Void) {
        let request = WireRequest(id: 0, method: method, params: params)
        router.handle(request, peer: AgentIdentity(label: "human"), reply: { response in
            if response.ok {
                completion(.success(response.result ?? .null))
            } else {
                completion(.failure(response.error ?? WireError(code: "internal", message: "no result")))
            }
        }, connection: connection)
    }
}

/// Human API over a line transport to the app's human socket (through `cal-gate-human-bridge`).
/// Requests are matched to responses by id; `changed` pushes call `onChange`.
public final class RemoteHumanAPI: HumanAPI {
    private struct Incoming: Decodable {
        var id: Int?
        var ok: Bool?
        var result: JSONValue?
        var error: WireError?
        var event: String?
    }

    private let transport: LineTransport
    private let lock = NSLock()
    private var nextId = 1
    private var waiting: [Int: (Result<JSONValue, WireError>) -> Void] = [:]
    private var isConnected = true

    public var onChange: (() -> Void)?

    public var connected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isConnected
    }

    /// Subscribes at once, so pushes arrive for the life of the transport.
    public init(transport: LineTransport) {
        self.transport = transport
        transport.onLine = { [weak self] line in self?.receive(line) }
        transport.onClose = { [weak self] in self?.closed() }
        call("subscribe", .object([:])) { _ in }
    }

    public func call(_ method: String, _ params: JSONValue, completion: @escaping (Result<JSONValue, WireError>) -> Void) {
        lock.lock()
        guard isConnected else {
            lock.unlock()
            completion(.failure(WireError(code: "disconnected", message: "not connected to cal-gate")))
            return
        }
        let id = nextId
        nextId += 1
        waiting[id] = completion
        lock.unlock()

        guard let data = try? JSONCoding.encoder.encode(WireRequest(id: id, method: method, params: params)),
              let line = String(data: data, encoding: .utf8) else {
            finish(id, .failure(WireError(code: "internal", message: "could not encode \(method)")))
            return
        }
        transport.send(line)
        // A reply that never comes must not leave the window waiting for good.
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            self?.finish(id, .failure(WireError(code: "timeout", message: "The other Mac did not answer in time.")))
        }
    }

    /// Longer than a change on a slow calendar server takes.
    static var patience: TimeInterval = 120

    private func receive(_ line: String) {
        let data = Data(line.utf8)
        // Reading values nested very deep would overflow the stack, and the other Mac may not be what it was.
        guard !SocketServer.isTooDeep(data), let incoming = try? JSONCoding.decoder.decode(Incoming.self, from: data) else { return }
        if incoming.event == "changed" {
            onChange?()
            return
        }
        guard let id = incoming.id else { return }
        if incoming.ok == true {
            finish(id, .success(incoming.result ?? .null))
        } else {
            finish(id, .failure(incoming.error ?? WireError(code: "internal", message: "no result")))
        }
    }

    private func finish(_ id: Int, _ result: Result<JSONValue, WireError>) {
        lock.lock()
        let completion = waiting.removeValue(forKey: id)
        lock.unlock()
        completion?(result)
    }

    private func closed() {
        lock.lock()
        isConnected = false
        let pending = waiting
        waiting = [:]
        lock.unlock()
        for completion in pending.values {
            completion(.failure(WireError(code: "disconnected", message: "cal-gate connection closed")))
        }
    }
}

// MARK: Typed convenience

public extension HumanAPI {
    func pending(completion: @escaping (Result<[RequestRecord], WireError>) -> Void) {
        call("requests.pending", .object([:])) { completion(decodeResult($0)) }
    }

    func history(limit: Int = 200, completion: @escaping (Result<[RequestRecord], WireError>) -> Void) {
        call("requests.history", params(HistoryParams(limit: limit))) { completion(decodeResult($0)) }
    }

    /// Approves a pending request. `edited` replaces the agent's operations (same count); `skip` declines items.
    func approve(
        id: String,
        by: String = "the user",
        edited: [Operation]? = nil,
        skip: [Int] = [],
        shown: [Int: ItemSnapshot] = [:],
        timeZone: String = TimeZone.current.identifier,
        asked: [Operation]? = nil,
        reasons: [String]? = nil,
        completion: @escaping (Result<RequestRecord, WireError>) -> Void
    ) {
        call("approve", params(ApproveParams(id: id, by: by, edited: edited, skip: skip, shown: shown, timeZone: timeZone, asked: asked, reasons: reasons))) { completion(decodeResult($0)) }
    }

    func deny(
        id: String,
        reason: String? = nil,
        by: String = "the user",
        completion: @escaping (Result<RequestRecord, WireError>) -> Void
    ) {
        call("deny", params(DenyParams(id: id, by: by, reason: reason))) { completion(decodeResult($0)) }
    }

    func log(since: Date, completion: @escaping (Result<[LogEntry], WireError>) -> Void) {
        call("log", params(LogParams(since: since))) { completion(decodeResult($0)) }
    }

    func undo(
        entryId: String,
        force: Bool = false,
        by: String = "the user",
        completion: @escaping (Result<UndoOutcome, WireError>) -> Void
    ) {
        call("undo", params(UndoParams(entryId: entryId, requestId: nil, by: by, force: force))) { completion(decodeResult($0)) }
    }

    func allCalendars(completion: @escaping (Result<[CalendarLevel], WireError>) -> Void) {
        call("allCalendars", .object([:])) { completion(decodeResult($0)) }
    }

    func setLevel(
        _ level: AccessLevel,
        for calendarId: String,
        completion: @escaping (Result<[CalendarLevel], WireError>) -> Void
    ) {
        call("level.set", params(LevelParams(calendarId: calendarId, level: level))) { completion(decodeResult($0)) }
    }

    func settings(completion: @escaping (Result<Settings, WireError>) -> Void) {
        call("settings.get", .object([:])) { completion(decodeResult($0)) }
    }

    func updateSettings(_ settings: Settings, completion: @escaping (Result<Settings, WireError>) -> Void) {
        call("settings.update", params(settings)) { completion(decodeResult($0)) }
    }

    /// Changes only the settings given (nil leaves a setting as it is), so concurrent edits are not overwritten.
    func patchSettings(
        retentionDays: Int? = nil,
        approvalWaitSeconds: Int? = nil,
        expiryHours: Int? = nil,
        completion: @escaping (Result<Settings, WireError>) -> Void
    ) {
        let patch = SettingsPatch(
            logRetentionDays: retentionDays, approvalWaitSeconds: approvalWaitSeconds, pendingExpiryHours: expiryHours)
        call("settings.patch", params(patch)) { completion(decodeResult($0)) }
    }
}

private func params<T: Encodable>(_ value: T) -> JSONValue {
    (try? JSONValue.from(value)) ?? .object([:])
}

private func decodeResult<T: Decodable>(_ result: Result<JSONValue, WireError>) -> Result<T, WireError> {
    switch result {
    case let .success(value):
        do {
            return .success(try value.decode(T.self))
        } catch {
            return .failure(WireError(code: "bad_response", message: "\(error)"))
        }
    case let .failure(error):
        return .failure(error)
    }
}
