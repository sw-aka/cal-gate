import Accessibility
import CalGateCore
import Foundation

/// An undo the user agreed to, and the later changes it would overwrite.
struct UndoRequest: Identifiable, Equatable {
    var id: String { entryId ?? requestId ?? "" }
    var entryId: String?
    var requestId: String?
    /// The entry that was selected.
    var shownIn: String
    /// The changes to undo, newest first.
    var entries: [LogEntry]
    var warnings: [String] = []
    /// Later changes this would overwrite.
    var conflicts: [UndoConflict] = []
}

/// What became of an undo, shown only with the entry it was started from.
struct UndoResult: Equatable {
    var text: String
    var warnings: [String] = []
    var failure: String?
    /// It has been on screen.
    var read = false

    var needsReading: Bool { !read && (failure != nil || !warnings.isEmpty) }
}

/// UI state for one cal-gate (on this Mac, or on another Mac over SSH). All published state changes on the main thread.
@MainActor
public final class GateModel: ObservableObject {
    @Published public private(set) var pending: [RequestRecord] = []
    @Published public private(set) var history: [RequestRecord] = []
    @Published public private(set) var log: [LogEntry] = []
    @Published public private(set) var calendars: [CalendarLevel] = []
    @Published public private(set) var settings: Settings?
    /// CalDAV accounts; nil when that cal-gate cannot manage them (an older version).
    @Published public private(set) var accounts: [ServerAccount]?
    /// Permissions and set-up state; nil when that cal-gate cannot report them (an older version).
    @Published public private(set) var host: HostStatus? {
        didSet { Describe.use(zone: host?.timeZone.flatMap(TimeZone.init(identifier:))) }
    }
    @Published public private(set) var connected = false
    /// The waiting requests have been read at least once over this connection, so an empty list means there are none.
    @Published public private(set) var loaded = false
    /// Items that waiting requests want to change, by item ID, so lists and menus can name them. Only for requests with
    /// one change; the others are shown as counts.
    @Published public private(set) var targets: [String: ItemSnapshot] = [:]
    /// Requests that were approved or denied here and have not left `pending` yet. They cannot be decided again.
    @Published public private(set) var deciding: Set<String> = []
    /// The last request decided here: newer ones can have pushed it out of `history`.
    @Published private var lastDecided: RequestRecord?
    /// Undos that ended in a conflict and wait for the user's answer, oldest first. Kept here, so leaving the change log
    /// does not lose them.
    @Published private(set) var undoQuestions: [UndoRequest] = []
    /// By the entry that was selected.
    @Published private(set) var undoResults: [String: UndoResult] = [:]
    /// Why the last action failed; stays until the next one or until it is dismissed.
    @Published public private(set) var lastError: String? {
        didSet { if let lastError { announce(lastError) } }
    }
    /// Why the last refresh failed.
    @Published public private(set) var loadError: String? {
        // Every refresh repeats it.
        didSet { if let loadError, loadError != oldValue { announce(loadError) } }
    }

    /// Shown as "approved by" in the log, for example "the user (Studio)".
    public let device: String
    /// Called after each refresh with the pending requests not seen before.
    public var onNewPending: (([RequestRecord]) -> Void)?
    /// Says an outcome through VoiceOver, which does not notice that the window changed.
    var announce: (String) -> Void = { text in
        var speech = AttributedString(text)
        speech.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(speech).post()
    }
    private var api: HumanAPI?
    private var seen = Set<String>()
    private var refreshing = false
    private var refreshAgain = false
    private var generation = 0
    private var targetRound = 0
    private var undoRound = 0
    /// New requests that `onNewPending` was not called for yet.
    private var unannounced: [RequestRecord] = []

    public init(device: String) {
        self.device = device
        NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// Connects the model to an API (or disconnects with nil) and loads everything.
    public func attach(_ api: HumanAPI?) {
        self.api?.onChange = nil
        self.api = api
        // A refresh still in flight on the old connection may never finish; forget it.
        generation += 1
        refreshing = false
        refreshAgain = false
        api?.onChange = { [weak self] in Task { @MainActor in self?.refresh() } }
        connected = api?.connected ?? false
        loaded = false
        deciding = []
        lastDecided = nil
        // Another Mac can be behind the new connection.
        undoRound += 1
        if !undoQuestions.isEmpty { undoQuestions = []; lastError = Self.unanswered }
        undoResults = [:]
        if api == nil { pending = []; accounts = nil; host = nil }
        refresh()
    }

    public func calendar(_ id: String) -> CalendarInfo? { calendars.first { $0.calendar.id == id }?.calendar }
    /// The title, with the account when another calendar has the same title.
    public func calendarTitle(_ id: String) -> String {
        guard let found = calendar(id) else { return "unknown calendar" }
        let title = Describe.visible(found.title)
        let twins = calendars.filter { $0.calendar.kind == found.kind && Describe.visible($0.calendar.title) == title }
        return twins.count > 1 ? "\(title) (\(Describe.visible(found.account)))" : title
    }
    /// A request that is no longer waiting.
    func outcome(_ id: String) -> RequestRecord? {
        history.first { $0.id == id } ?? (lastDecided?.id == id ? lastDecided : nil)
    }
    /// The title of the item that one change of a decided request was about, when the change log has it.
    func loggedTitle(_ r: RequestRecord, _ index: Int) -> String? {
        guard let entry = r.results?.first(where: { $0.index == index })?.logEntryId else { return nil }
        return log.first { $0.id == entry }?.title
    }
    /// True when a request may be approved from a menu or notification, because its one line says everything.
    func canApproveFromLine(_ r: RequestRecord) -> Bool {
        guard Describe.fullyDescribed(r), case .createEvent(let f)? = r.operations.first, let id = f.calendarId else { return false }
        return calendar(id) != nil && Describe.fits(calendarTitle(id))
    }
    /// What to say instead of "nothing", nil when an empty list is known to be empty.
    enum Unknown { case loading, unavailable }
    var unknown: Unknown? {
        if connected && loaded { return nil }
        return connected && loadError == nil ? .loading : .unavailable
    }
    public func dismissError() {
        lastError = nil
        loadError = nil
        if !loaded { refresh() }
    }

    public func refresh() {
        guard let api else { return }
        if refreshing { refreshAgain = true; return }
        refreshing = true
        let gen = generation
        let group = DispatchGroup()
        var errors: [String] = []
        var newPending: [RequestRecord]?, newHistory: [RequestRecord]?, newLog: [LogEntry]?
        var newCalendars: [CalendarLevel]?, newSettings: Settings?
        var newAccounts: [ServerAccount]?, accountsSupported = true
        var newHost: HostStatus?, hostSupported = true
        let lock = NSLock()
        func collect<T>(_ result: Result<T, WireError>, _ store: (T) -> Void) {
            lock.lock(); defer { lock.unlock() }
            switch result {
            case .success(let value): store(value)
            case .failure(let error): errors.append(error.message)
            }
        }
        group.enter(); group.enter(); group.enter(); group.enter(); group.enter(); group.enter()
        background {
            api.call("host.status", .object([:])) { r in
                let host: Result<HostStatus, WireError> = decode(r)
                lock.lock()
                switch host {
                case .success(let value): newHost = value
                case .failure(let error) where Self.unsupported.contains(error.code): hostSupported = false
                case .failure(let error): errors.append(error.message)
                }
                lock.unlock()
                group.leave()
            }
            api.call("accounts.list", .object([:])) { r in
                let accounts: Result<[ServerAccount], WireError> = decode(r)
                lock.lock()
                switch accounts {
                case .success(let value): newAccounts = value
                case .failure(let error) where Self.unsupported.contains(error.code): accountsSupported = false
                case .failure(let error): errors.append(error.message)
                }
                lock.unlock()
                group.leave()
            }
            api.pending { r in collect(r) { newPending = $0 }; group.leave() }
            api.history(limit: 100) { r in collect(r) { newHistory = $0 }; group.leave() }
            api.allCalendars { r in collect(r) { newCalendars = $0 }; group.leave() }
            api.settings { r in
                collect(r) { newSettings = $0 }
                let days = (try? r.get().logRetentionDays) ?? 7
                api.log(since: Date().addingTimeInterval(-Double(days) * 86400)) { r in collect(r) { newLog = $0 }; group.leave() }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self, gen == self.generation else { return }
            self.refreshing = false
            self.connected = api.connected
            // Before the requests, whose descriptions name their calendars.
            if let c = newCalendars { self.calendars = c }
            if let p = newPending {
                let fresh = p.filter { !self.seen.contains($0.id) }
                self.seen.formUnion(p.map(\.id))
                self.loaded = true
                self.pending = p
                let decided = self.deciding.subtracting(p.map(\.id))
                if !decided.isEmpty { self.deciding.subtract(decided) }
                self.unannounced += fresh
                self.loadTargets(p) { [weak self] in
                    guard let self, gen == self.generation else { return }
                    let new = self.unannounced.filter { r in self.pending.contains { $0.id == r.id } }
                    self.unannounced = []
                    self.onNewPending?(new)
                }
            }
            if let h = newHistory { self.history = h.filter { $0.state != .pending } }
            if let l = newLog { self.log = l.sorted { $0.time > $1.time }; self.dropOutdatedUndos() }
            if let s = newSettings { self.settings = s }
            if let a = newAccounts { self.accounts = a } else if !accountsSupported { self.accounts = nil }
            if let h = newHost { self.host = h } else if !hostSupported { self.host = nil }
            self.loadError = errors.first
            if self.refreshAgain { self.refreshAgain = false; self.refresh() }
        }
    }

    /// Reads the items that `requests` with one change want to change, then calls `done`, at the latest after 5 seconds.
    /// Answers to an earlier round are ignored, and `done` is then left to the later one.
    private func loadTargets(_ requests: [RequestRecord], done: @escaping () -> Void) {
        let wanted = Dictionary(requests.filter { $0.operations.count == 1 }.flatMap(\.operations).compactMap(Describe.target).map { ($0.id, $0.kind) },
                                uniquingKeysWith: { first, _ in first })
        targetRound += 1
        let round = targetRound
        if targets.keys.contains(where: { wanted[$0] == nil }) { targets = targets.filter { wanted[$0.key] != nil } }
        guard !wanted.isEmpty else { done(); return }
        var finished = false
        var answers: [(String, ItemSnapshot?)] = []
        let publish = { [weak self] in
            guard let self, round == self.targetRound else { return }
            var new = self.targets
            for (id, item) in answers { new[id] = item }
            // Every view observes this, so it changes once per round, and only when something is different.
            if new != self.targets { self.targets = new }
        }
        // One after the other: reads of an earlier round would stand before the user's next click.
        func read(_ rest: ArraySlice<(id: String, kind: ItemKind)>) {
            guard round == targetRound else { return }
            guard let target = rest.first else {
                publish()
                if !finished { finished = true; done() }
                return
            }
            item(target) { [weak self] in
                answers.append((target.id, $0))
                if self != nil { read(rest.dropFirst()) }
            }
        }
        read(wanted.map { (id: $0.key, kind: $0.value) }[...])
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if !finished { finished = true; publish(); done() }
        }
    }

    // MARK: Actions. Completions run on the main thread.

    private func finish<T>(_ result: Result<T, WireError>, _ done: ((Result<T, WireError>) -> Void)?) {
        DispatchQueue.main.async {
            switch result {
            case .success: self.lastError = nil
            case .failure(let error): self.lastError = error.message
            }
            done?(result)
            self.refresh()
        }
    }

    /// Error codes from a cal-gate that predates a method; the matching controls are hidden instead of reported.
    private static let unsupported: Set<String> = ["unknown_method", "forbidden", "unavailable"]

    private var notConnected: WireError { WireError(code: "disconnected", message: "Not connected to cal-gate.") }

    /// `shown` has the items the request changes as they are on screen, by operation index; cal-gate applies nothing
    /// when one of them, or the request itself (`asked` and its `reasons`), is different by now, and answers with the error `changed`.
    public func approve(_ id: String, asked: [Operation]? = nil, reasons: [String]? = nil, edited: [Operation]? = nil, skip: [Int] = [], shown: [Int: ItemSnapshot] = [:],
                        done: ((Result<RequestRecord, WireError>) -> Void)? = nil) {
        guard let api else { lastError = notConnected.message; done?(.failure(notConnected)); return }
        guard deciding.insert(id).inserted else { return }
        let device = self.device
        // What is on screen was read in one zone and may be written out in another for a moment after a change.
        let zone = Describe.calendar.timeZone.identifier
        let request = pending.first { $0.id == id }
        let read = request?.timeZone, asked = asked ?? request?.operations, reasons = reasons ?? request?.reasons
        background {
            api.approve(id: id, by: device, edited: edited, skip: skip, shown: shown, timeZone: read == zone ? zone : "", asked: asked, reasons: reasons) { result in
                self.finish(result) { self.decided(id, $0, shown: shown); done?($0) }
            }
        }
    }

    public func deny(_ id: String, reason: String? = nil) {
        guard let api else { lastError = notConnected.message; return }
        guard deciding.insert(id).inserted else { return }
        let device = self.device; background { api.deny(id: id, reason: reason, by: device) { r in self.finish(r) { self.decided(id, $0) } } }
    }

    /// Errors are announced where they are set.
    private func decided(_ id: String, _ result: Result<RequestRecord, WireError>, shown: [Int: ItemSnapshot] = [:]) {
        // After a success it stays in `deciding` until the refresh that follows has taken it off the list.
        guard case .success(let record) = result else { deciding.remove(id); return }
        lastDecided = record
        announce("\(Describe.outcome(record)): \(Describe.request(record, model: self, shown: shown))")
    }

    /// `shown` has the conflicts the user saw and chose to overwrite; nil asks first.
    public func undo(entryId: String? = nil, requestId: String? = nil, overwriting shown: [UndoConflict]? = nil, done: @escaping (UndoOutcome) -> Void) {
        guard let api else { lastError = notConnected.message; return }
        var p: [String: JSONValue] = ["by": .string(device), "force": .bool(shown != nil)]
        if let shown { p["shown"] = try? JSONValue.from(shown) }
        if let entryId { p["entryId"] = .string(entryId) }
        if let requestId { p["requestId"] = .string(requestId) }
        background { api.call("undo", .object(p)) { r in
            self.finish(decode(r)) { (result: Result<UndoOutcome, WireError>) in
                guard case .success(let outcome) = result else { return }
                switch outcome {
                case .done(let entries, let warnings):
                    self.announce((["Undone, \(entries.count) change\(entries.count == 1 ? "" : "s")"] + warnings.map(Describe.visible)).joined(separator: ". "))
                case .failed(let why): self.announce(Describe.undoFailed(why))
                case .conflict, .conflicts: break // The question about it is read by itself.
                }
                done(outcome)
            }
        } }
    }

    private static let unanswered = "The connection to cal-gate ended before you answered a question about an undo. Nothing was undone."

    /// Undoes what the user agreed to, and keeps the question or the result that comes back.
    func undo(_ request: UndoRequest, overwriting shown: [UndoConflict]? = nil) {
        let gen = generation
        undo(entryId: request.entryId, requestId: request.requestId, overwriting: shown) { outcome in
            var request = request
            switch outcome {
            case .done(let entries, let warnings):
                guard gen == self.generation else { return }
                let details = warnings.isEmpty ? "" : " Details are at the top."
                self.undoResults[request.shownIn] = UndoResult(text: Describe.undone(entries.count, of: request.entries.count) + details, warnings: warnings)
                if entries.count < request.entries.count { self.announce(Describe.undone(entries.count, of: request.entries.count)) }
                return
            case .failed(let why):
                guard gen == self.generation else { return }
                self.undoResults[request.shownIn] = UndoResult(text: "Not undone. The reason is at the top.", failure: Describe.undoFailed(why))
                return
            case .conflict(let id, let current, _, let note):
                let title = request.entries.first { $0.id == id }?.title ?? ""
                request.conflicts = [UndoConflict(entryId: id, title: title, current: current, message: note)]
            case .conflicts(let all):
                request.conflicts = all
            }
            guard gen == self.generation else { self.lastError = Self.unanswered; return }
            // Asked for twice: one answer is enough. The first one stays as it is, because it can be on screen.
            guard self.undoQuestions.first?.id != request.id else { return }
            guard self.canStillUndo(request) else {
                // Agreed to, but a part is undone already. Asking again would name changes that are gone.
                let failure = Describe.undoFailed("Something here was undone or removed in the meantime. Look at the change log and try again.")
                self.undoResults[request.shownIn] = UndoResult(text: "Not undone. The reason is at the top.", failure: failure)
                self.dropOutdatedUndos()
                self.announce(failure)
                return
            }
            self.undoQuestions.removeAll { $0.id == request.id }
            self.undoQuestions.append(request)
        }
    }

    /// The user answered this question. False when it was answered before or can no longer be asked.
    @discardableResult func answerUndoQuestion(_ id: String) -> Bool {
        guard let index = undoQuestions.firstIndex(where: { $0.id == id }) else { return false }
        undoQuestions.remove(at: index)
        return true
    }

    func readUndoResult(of entry: String) {
        if undoResults[entry]?.read == false { undoResults[entry]?.read = true }
    }

    func forgetUndoResult(of entry: String) {
        if undoResults[entry] != nil { undoResults[entry] = nil }
    }

    /// Every change is in the log and not undone.
    private func canStillUndo(_ request: UndoRequest) -> Bool {
        request.entries.allSatisfy { asked in log.contains { $0.id == asked.id && $0.undoneAt == nil } }
    }

    private func dropOutdatedUndos() {
        let questions = undoQuestions.filter(canStillUndo)
        if questions != undoQuestions { undoQuestions = questions }
        let results = undoResults.filter { id, result in log.contains { $0.id == id && (result.failure == nil || $0.undoneAt == nil) } }
        if results != undoResults { undoResults = results }
    }

    /// Only the last call gets an answer: an open question that is replaced would show one change and undo the other.
    public func undoWarnings(entryId: String?, requestId: String?, done: @escaping ([String]) -> Void) {
        undoRound += 1
        let round = undoRound
        guard let api else { done([]); return }
        let params = entryId.map { ["id": JSONValue.string($0)] } ?? requestId.map { ["requestId": JSONValue.string($0)] } ?? [:]
        background { api.call("undo.warnings", .object(params)) { r in
            let warnings: Result<[String], WireError> = decode(r)
            DispatchQueue.main.async {
                guard round == self.undoRound else { return }
                done((try? warnings.get()) ?? ["cal-gate could not check what undoing will not restore."])
            }
        } }
    }

    public func setLevel(_ level: AccessLevel, for calendarId: String) {
        guard let api else { lastError = notConnected.message; return }
        background { api.setLevel(level, for: calendarId) { self.finish($0, nil) } }
    }

    /// Patches only the numeric settings, so access levels changed elsewhere in the meantime survive.
    /// `done` gets the saved settings, or nil when saving failed.
    public func saveSettings(retentionDays: Int, approvalWaitMinutes: Int, expiryHours: Int, done: @escaping (Settings?) -> Void) {
        guard let api else { lastError = notConnected.message; done(nil); return }
        background {
            api.patchSettings(retentionDays: max(1, retentionDays), approvalWaitSeconds: max(1, approvalWaitMinutes) * 60,
                              expiryHours: max(1, expiryHours)) { self.finish($0) { done(try? $0.get()) } }
        }
    }

    /// Checks the account on the Mac being controlled and adds it. `done` gets an error message, or nil when it was added.
    public func addAccount(_ params: AccountAddParams, done: @escaping (String?) -> Void) {
        guard let api else { done(notConnected.message); return }
        background { api.call("accounts.add", (try? JSONValue.from(params)) ?? .null) { r in
            DispatchQueue.main.async {
                switch r {
                case .success: done(nil)
                case .failure(let error): self.announce(error.message); done(error.message)
                }
                self.refresh()
            }
        } }
    }

    /// Installs or removes one file for agents. `done` gets the message to show.
    public func setup(_ item: SetupItem.Kind, remove: Bool, replace: Bool, done: @escaping (Result<String, WireError>) -> Void) {
        guard let api else { done(.failure(notConnected)); return }
        let params: JSONValue = .object(["item": .string(item.rawValue), "replace": .bool(replace)])
        background { api.call(remove ? "host.remove" : "host.install", params) { r in
            let result: Result<String, WireError> = decode(r)
            DispatchQueue.main.async {
                if case .failure(let error) = result { self.announce(error.message) }
                done(result)
                self.refresh()
            }
        } }
    }

    public enum Practice: String { case request = "practice.request", stop = "practice.stop" }

    /// Sends a test request to the practice calendar, or turns that calendar off. `done` gets an error message or nil.
    public func practice(_ what: Practice, done: @escaping (String?) -> Void) {
        guard let api else { done(notConnected.message); return }
        background { api.call(what.rawValue, .object([:])) { r in
            DispatchQueue.main.async {
                if case .failure(let error) = r { self.announce(error.message); done(error.message) } else { done(nil) }
                self.refresh()
            }
        } }
    }

    public func removeAccount(_ id: String) {
        guard let api else { lastError = notConnected.message; return }
        background { api.call("accounts.remove", .object(["id": .string(id)])) { self.finish($0, nil) } }
    }

    public func refreshAccounts() {
        guard let api else { lastError = notConnected.message; return }
        background { api.call("accounts.refresh", .object([:])) { self.finish($0, nil) } }
    }

    /// Reads one item; nil when it is gone, hidden or could not be read.
    func item(_ target: (id: String, kind: ItemKind), done: @escaping (ItemSnapshot?) -> Void) {
        switch target.kind {
        case .event: event(target.id) { done($0.map(ItemSnapshot.event)) }
        case .reminder: reminder(target.id) { done($0.map(ItemSnapshot.reminder)) }
        }
    }

    public func event(_ id: String, done: @escaping (EventSnapshot?) -> Void) {
        guard let api else { done(nil); return }
        background { api.call("event", .object(["id": .string(id)])) { r in
            let e: Result<EventSnapshot, WireError> = decode(r)
            DispatchQueue.main.async { done(try? e.get()) }
        } }
    }

    public func reminder(_ id: String, done: @escaping (ReminderSnapshot?) -> Void) {
        guard let api else { done(nil); return }
        background { api.call("reminder", .object(["id": .string(id)])) { r in
            let e: Result<ReminderSnapshot, WireError> = decode(r)
            DispatchQueue.main.async { done(try? e.get()) }
        } }
    }
}

/// The in-process API runs engine work synchronously; keep it off the main thread so the menu bar never stalls.
private func background(_ work: @escaping () -> Void) { DispatchQueue.global(qos: .userInitiated).async(execute: work) }

func decode<T: Decodable>(_ result: Result<JSONValue, WireError>) -> Result<T, WireError> {
    result.flatMap { value in
        do {
            let data = try JSONCoding.encoder.encode(value)
            return .success(try JSONCoding.decoder.decode(T.self, from: data))
        } catch {
            return .failure(WireError(code: "decode", message: "Unexpected reply: \(error.localizedDescription)"))
        }
    }
}
