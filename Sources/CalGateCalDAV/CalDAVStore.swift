import CalGateCore
import CryptoKit
import Foundation

/// `CalendarStore` over the event calendars of the configured CalDAV accounts. Reminder calls find nothing.
///
/// Calendars come from discovery (`refresh`) and are cached, because the engine asks for them on every policy check.
/// Events are always read from the server. IDs: calendars `caldav:<account>:<hash>`, series `<calendar id>:<base64url UID>`,
/// occurrences of repeating events add `@<original start epoch>` like EventKit IDs.
public final class CalDAVStore: CalendarStore {
    public static let prefix = "caldav:"

    struct Collection {
        var info: CalendarInfo
        var url: URL
        var accountId: String
    }

    struct Resource {
        var url: URL
        var etag: String?
        var calendar: ICalComponent
        var collection: Collection
        /// For an edit that moves the event: the calendar data as read, and whether anything but the calendar changes.
        var move: (original: ICalComponent, edits: Bool)?
        /// The calendar data as read, when the server gave no ETag for it.
        var read: ICalComponent?

        var events: [ICalComponent] { calendar.children.filter { $0.name == "VEVENT" } }
        var master: ICalComponent? { events.first { $0.first("RECURRENCE-ID") == nil } }
        var overrides: [ICalComponent] { events.filter { $0.first("RECURRENCE-ID") != nil } }
        var changesLaterDates: Bool { overrides.contains { VEvent(component: $0).changesLaterDates } }
    }

    private struct Connection {
        var account: CalDAVAccount
        var client: DAVClient
    }

    private let lock = NSLock()
    private var connections: [String: Connection] = [:]
    private var collections: [String: Collection] = [:]
    private var order: [String] = []
    private var hrefs: [String: URL] = [:]
    private var lastErrors: [String: String] = [:]
    /// Accounts whose server just failed a read, until when they are skipped in listings (no repeated timeouts).
    private var downUntil: [String: Date] = [:]
    /// Server files that could not be read as events, with their calendar ID and the listing window that found them.
    private var unreadable: [URL: (calendarId: String, from: Date, to: Date)] = [:]
    private let credentials: CredentialStore
    private let transport: HTTPTransport
    private let clock: () -> Date

    public var onChange: (() -> Void)?

    public init(accounts: [CalDAVAccount], credentials: CredentialStore, transport: HTTPTransport = URLSessionTransport(),
                clock: @escaping () -> Date = { Date() }) {
        self.credentials = credentials
        self.transport = transport
        self.clock = clock
        setAccounts(accounts)
    }

    // MARK: Accounts and calendars

    /// Replaces the account list. Calendars of removed accounts disappear at once; new ones appear on `refresh`.
    public func setAccounts(_ accounts: [CalDAVAccount]) {
        lock.withLock {
            connections = Dictionary(uniqueKeysWithValues: accounts.map {
                ($0.id, Connection(account: $0, client: DAVClient(username: $0.username, password: credentials.password(for: $0.id) ?? "",
                                                                  transport: transport, allowHTTP: $0.url.scheme == "http")))
            })
            collections = collections.filter { connections[$0.value.accountId] != nil }
            order = order.filter { collections[$0] != nil }
            lastErrors = lastErrors.filter { connections[$0.key] != nil }
            unreadable = unreadable.filter { collections[$0.value.calendarId] != nil }
        }
    }

    /// What is wrong per account ID: the last discovery error, else events that could not be read. Empty when all is well.
    public var errors: [String: String] {
        lock.withLock {
            var out: [String: String] = [:]
            for (url, found) in unreadable.sorted(by: { $0.key.path > $1.key.path }) {
                guard let c = collections[found.calendarId] else { continue }
                let count = unreadable.values.filter { collections[$0.calendarId]?.accountId == c.accountId }.count
                out[c.accountId] = "cal-gate cannot read \(count == 1 ? "1 event" : "\(count) events") of this account and leaves "
                    + "\(count == 1 ? "it" : "them") out, for example \(url.lastPathComponent) in \(c.info.title)"
            }
            return out.merging(lastErrors) { $1 }
        }
    }

    /// Discovers the calendars of every account. An account that fails keeps its previous calendars, so access levels
    /// and the calendar list stay put while a server is down. Calls `onChange` when the list changed.
    @discardableResult
    public func refresh() -> [String: String] {
        let current = lock.withLock { Array(connections.values) }
        var found: [String: [Collection]] = [:]
        var errors: [String: String] = [:]
        for connection in current {
            do {
                found[connection.account.id] = try discover(connection)
            } catch {
                errors[connection.account.id] = Self.message(error)
            }
        }
        let changed: Bool = lock.withLock {
            let before = order.compactMap { collections[$0]?.info }
            // An account removed while discovery ran must not come back.
            for (accountId, list) in found where connections[accountId] != nil {
                collections = collections.filter { $0.value.accountId != accountId }
                for c in list { collections[c.info.id] = c }
            }
            order = collections.values.sorted { ($0.info.account, $0.info.title) < ($1.info.account, $1.info.title) }.map(\.info.id)
            lastErrors = errors
            return before != order.compactMap { collections[$0]?.info }
        }
        if changed { onChange?() }
        return errors
    }

    /// Checks an account before it is saved: discovers its calendars with the given password. Returns their names.
    public static func test(_ account: CalDAVAccount, password: String, transport: HTTPTransport = URLSessionTransport()) throws -> [String] {
        let client = DAVClient(username: account.username, password: password, transport: transport,
                               allowHTTP: account.url.scheme == "http")
        return try client.discoverCalendars(start: account.url).map(\.name)
    }

    private func discover(_ connection: Connection) throws -> [Collection] {
        try connection.client.discoverCalendars(start: connection.account.url).map { c in
            let id = "\(Self.prefix)\(connection.account.id):\(Self.hash(c.url.path))"
            let info = CalendarInfo(id: id, title: c.name, account: connection.account.name, colorHex: c.color ?? "#888888",
                                    kind: .event, modifiable: c.modifiable, backend: "\(Self.prefix)\(connection.account.id)")
            return Collection(info: info, url: c.url, accountId: connection.account.id)
        }
    }

    static func hash(_ s: String) -> String {
        Insecure.SHA1.hash(data: Data(s.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    public static func message(_ error: Error) -> String {
        switch error {
        case StoreError.backend(let m), StoreError.uncertain(let m), StoreError.invalid(let m), StoreError.notFound(let m), StoreError.readOnly(let m): return m
        default: return error.localizedDescription
        }
    }

    public func calendars() -> [CalendarInfo] { lock.withLock { order.compactMap { collections[$0]?.info } } }

    private func collection(_ id: String) throws -> Collection {
        guard let c = lock.withLock({ collections[id] }) else { throw StoreError.notFound("calendar \(id)") }
        return c
    }

    private func client(_ c: Collection) throws -> DAVClient {
        guard let connection = lock.withLock({ connections[c.accountId] }) else { throw StoreError.notFound("calendar \(c.info.id)") }
        return connection.client
    }

    private func user(_ c: Collection) -> String { lock.withLock { connections[c.accountId]?.account.username ?? "" } }

    // MARK: IDs

    static func seriesId(_ calendarId: String, _ uid: String) -> String {
        let b64 = Data(uid.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(calendarId):\(b64)"
    }

    static func occurrenceId(_ seriesId: String, _ date: Date) -> String { "\(seriesId)@\(Int(date.timeIntervalSince1970.rounded()))" }

    /// Splits an event ID into calendar ID, UID and the original start of an occurrence.
    static func parse(_ id: String) -> (calendarId: String, uid: String, occurrence: Date?)? {
        var base = id
        var occurrence: Date?
        // Whole seconds only: "nan" or "inf" would later trap converting back to an integer.
        if let at = id.lastIndex(of: "@"), let epoch = Int64(id[id.index(after: at)...]), (-99_999_999_999...99_999_999_999).contains(epoch) {
            base = String(id[..<at])
            occurrence = Date(timeIntervalSince1970: TimeInterval(epoch))
        }
        guard base.hasPrefix(prefix), let colon = base.lastIndex(of: ":") else { return nil }
        var b64 = String(base[base.index(after: colon)...]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let uid = String(data: data, encoding: .utf8) else { return nil }
        return (String(base[..<colon]), uid, occurrence)
    }

    // MARK: Server access

    private static func calendarQuery(_ filter: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:prop><d:getetag/><c:calendar-data/></d:prop>
        <c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT">\(filter)</c:comp-filter></c:comp-filter></c:filter>
        </c:calendar-query>
        """
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    private struct Answer {
        var readable: [Resource] = []
        /// Files that match and cannot be read, or that the server did not give.
        var unreadable: [URL] = []
        /// Answers that name no file on this server.
        var lost = 0
        /// The server left files out, for example because there are too many.
        var isCut = false
    }

    private func query(_ c: Collection, filter: String) throws -> Answer {
        let (resources, lost) = try client(c).report(c.url, body: Self.calendarQuery(filter))
        func path(_ url: URL) -> String { url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path }
        var answer = Answer(lost: lost)
        let own = path(c.url)
        answer.readable = resources.compactMap { r -> Resource? in
            let failed = r.status.map { !(200..<300).contains($0) } ?? false
            guard !failed, let text = r.prop(NS.caldav, "calendar-data")?.text else {
                // The calendar itself has no event data. A failure of it, or 507, means that the list ends here.
                let isCalendar = path(r.url) == own
                if failed, isCalendar || r.status == 507 { answer.isCut = true } else if !isCalendar { answer.unreadable.append(r.url) }
                return nil
            }
            guard let parsed = try? ICal.parse(text) else { answer.unreadable.append(r.url); return nil }
            lock.withLock { unreadable[r.url] = nil }
            let resource = Self.read(r.url, etag: r.prop(NS.dav, "getetag")?.trimmedText, parsed, in: c)
            if let uid = resource.events.first.flatMap({ VEvent(component: $0).uid }) { remember(c, uid, r.url) }
            return resource
        }
        return answer
    }

    /// Notes what a listing could not read, for `errors`, in place of what earlier listings within this window found.
    private func note(_ urls: [URL], in c: Collection, from: Date, to: Date) {
        lock.withLock {
            unreadable = unreadable.filter { $0.value.calendarId != c.info.id || $0.value.from < from || $0.value.to > to }
            for url in urls { unreadable[url] = (c.info.id, from, to) }
        }
    }

    private func remember(_ c: Collection, _ uid: String, _ url: URL?) {
        lock.withLock { hrefs["\(c.info.id)\n\(uid)"] = url }
    }

    /// The resource holding `uid`: from the href cache when it is still there, else by a UID query.
    private func resource(_ c: Collection, uid: String) throws -> Resource {
        // Reads run one after another, so waiting again for a server that does not answer would hold up everyone.
        if let until = lock.withLock({ downUntil[c.accountId] }), until > clock() {
            throw StoreError.backend("the CalDAV server did not answer a moment ago; try again in a minute")
        }
        do { return try findResource(c, uid: uid) } catch {
            if DAVClient.isUnreachable(error) { lock.withLock { downUntil[c.accountId] = clock().addingTimeInterval(60) } }
            throw error
        }
    }

    private func findResource(_ c: Collection, uid: String) throws -> Resource {
        if let url = lock.withLock({ hrefs["\(c.info.id)\n\(uid)"] }) {
            let response = try client(c).send("GET", url, headers: DAVClient.uncompressed)
            if response.ok, let parsed = try? ICal.parse(String(decoding: response.body, as: UTF8.self)),
               parsed.children.contains(where: { $0.name == "VEVENT" && VEvent(component: $0).uid == uid }) {
                return Self.read(url, etag: response.headers["etag"], parsed, in: c)
            }
        }
        let filter = "<c:prop-filter name=\"UID\"><c:text-match collation=\"i;octet\">\(Self.xmlEscape(uid))</c:text-match></c:prop-filter>"
        let answer = try query(c, filter: filter)
        guard let found = answer.readable.first(where: { $0.events.contains { VEvent(component: $0).uid == uid } }) else {
            if !answer.unreadable.isEmpty { throw StoreError.backend("cal-gate cannot read this event as the server stores it") }
            if answer.isCut || answer.lost > 0 { throw StoreError.backend("the CalDAV server did not give its whole answer; try again") }
            throw StoreError.notFound("event \(uid)")
        }
        return found
    }

    private static func read(_ url: URL, etag: String?, _ calendar: ICalComponent, in c: Collection) -> Resource {
        Resource(url: url, etag: etag, calendar: calendar, collection: c, read: etag == nil ? calendar.copy() : nil)
    }

    /// The header that keeps a write from overwriting somebody else's change. A server or proxy that gives no ETag cannot
    /// check that, so the event is read once more just before and compared; only a change in that moment goes unseen.
    private func condition(_ r: Resource) throws -> [String: String] {
        if let etag = r.etag { return ["If-Match": etag] }
        guard let read = r.read else { return [:] }
        let now = try stored(r)
        guard Self.content(now.calendar) == Self.content(read) else { throw StoreError.backend(Self.changedMessage) }
        return now.etag.map { ["If-Match": $0] } ?? [:]
    }

    /// Everything but DTSTAMP, which some servers make anew for every answer.
    private static func content(_ calendar: ICalComponent) -> String {
        let copy = calendar.copy()
        for event in copy.children { event.remove("DTSTAMP") }
        return ICal.serialize(copy)
    }

    private func put(_ r: Resource, _ condition: [String: String]) throws {
        let headers = condition.merging(["Content-Type": "text/calendar; charset=utf-8"]) { $1 }
        let response = try client(r.collection).send("PUT", r.url, headers: headers, body: ICal.serialize(r.calendar))
        try check(response, "save")
        if let uid = r.events.first.flatMap({ VEvent(component: $0).uid }) { remember(r.collection, uid, r.url) }
    }

    private func delete(_ r: Resource, _ condition: [String: String]) throws {
        let response = try client(r.collection).send("DELETE", r.url, headers: condition)
        if response.status != 404 { try check(response, "delete") }
        if let uid = r.events.first.flatMap({ VEvent(component: $0).uid }) { remember(r.collection, uid, nil) }
    }

    private static let changedMessage = "the event changed on the server since it was read; try again"

    private func check(_ response: HTTPResponse, _ action: String) throws {
        if response.status == 412 { throw action == "read" ? StoreError.backend(Self.changedMessage) : Unclear(message: Self.changedMessage, outcome: .refused) }
        guard response.ok else {
            let detail = String(decoding: response.body.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let message = "CalDAV \(action) failed: HTTP \(response.status)\(detail.isEmpty ? "" : " \(detail)")"
            if action != "read", response.status == 408 || response.status >= 500, response.status != 501 {
                throw Unclear(message: message, outcome: response.status == 500 || response.status == 507 ? .failed : .mayStillRun)
            }
            // The file was there a moment ago.
            if action == "move", response.status == 404 { throw Unclear(message: message, outcome: .refused) }
            throw StoreError.backend(message)
        }
    }

    /// A write whose outcome the answer does not tell: a server or a proxy before it failed on the way.
    private struct Unclear: Error {
        enum Outcome {
            /// The server refused, but a proxy that lost the first answer may have sent the write twice, and then this is
            /// the answer to the second one.
            case refused
            case failed
            /// A proxy can give up while the server behind it still works on the write.
            case mayStillRun
        }
        let message: String
        let outcome: Outcome
    }

    /// Sends a write. Without a clear answer the server is asked what happened: a write that is `done` counts, one that
    /// certainly was not made is an ordinary failure, and everything else is `StoreError.uncertain`, after which nothing
    /// may be taken back. A refusal stands unless the server holds exactly this write; `done` throws when it cannot tell.
    private func settle(_ write: () throws -> Void, done: () throws -> Bool, unchanged: () -> Bool) throws {
        let unclear: Unclear
        do { return try write() } catch let error as Unclear {
            unclear = error
        } catch {
            guard DAVClient.mayHaveArrived(error) else { throw error }
            unclear = Unclear(message: Self.message(error), outcome: .mayStillRun)
        }
        let made = try? done()
        if made == true { return }
        if (unclear.outcome == .refused && made == false) || (unclear.outcome == .failed && unchanged()) { throw StoreError.backend(unclear.message) }
        // Not "try again": that is for a change that certainly was not made.
        let message = unclear.outcome == .refused ? "the server refused the change and could then not be read" : unclear.message
        throw StoreError.uncertain("\(message). The change may have been made anyway")
    }

    private static func isUncertain(_ error: Error) -> Bool {
        if case StoreError.uncertain = error { return true } else { return false }
    }

    /// True when the server still has the version `r` was read from.
    private func unchanged(_ r: Resource) -> Bool {
        guard let etag = r.etag, let now = try? stored(r) else { return false }
        return now.etag == etag
    }

    // MARK: Reading

    public func events(from: Date, to: Date, calendarIds: [String]?) throws -> [EventSnapshot] {
        var reading = EventReading()
        try read(from: from, to: to, calendarIds: calendarIds ?? calendars().map(\.id), into: &reading)
        return reading.events.sorted { $0.start < $1.start }
    }

    public func isAway(_ calendarId: String) -> Bool {
        lock.withLock {
            connections.keys.contains { account in
                calendarId.hasPrefix("\(Self.prefix)\(account):") && !collections.values.contains { $0.accountId == account }
            }
        }
    }

    public func read(from: Date, to: Date, calendarIds ids: [String], into reading: inout EventReading) throws {
        // Servers take the hours of all-day and floating events for UTC, which is up to 14 hours off. `expand` keeps only
        // what is really in the window.
        let slack: TimeInterval = 14 * 3600
        let filter = "<c:time-range start=\"\(ICal.utcStamp(from - slack))\" end=\"\(ICal.utcStamp(to + slack))\"/>"
        // Asked for one calendar, a failure is the answer. In a listing of several (every agent read across
        // calendars), an unreachable server is skipped and noted, so it cannot take Apple Calendar and other accounts down with it.
        let single = ids.count == 1
        for id in ids {
            guard !reading.isFull else { return }
            let c = try collection(id)
            if let until = lock.withLock({ downUntil[c.accountId] }), until > clock() {
                // Reads run one after another, so waiting again for a server that does not answer would hold up everyone.
                if single { throw StoreError.backend("the CalDAV server did not answer a moment ago; try again in a minute") }
                reading.add(unread: [id])
                continue
            }
            do {
                let found = try query(c, filter: filter)
                note(found.unreadable, in: c, from: from, to: to)
                reading.add(unreadable: found.unreadable.count + found.lost, in: id)
                if found.isCut { reading.add(partial: id) }
                for r in found.readable where !reading.isFull {
                    reading.startWork()
                    reading.add(expand(r, from: from, to: to, for: &reading))
                    reading.pauseWork()
                }
            } catch {
                if single, !DAVClient.isUnreachable(error) { throw error }
                // One calendar that is refused says nothing about the others.
                if DAVClient.isUnreachable(error) { lock.withLock { downUntil[c.accountId] = clock().addingTimeInterval(60) } }
                if single { throw error }
                reading.add(unread: [id])
            }
        }
    }

    /// Every occurrence of the resource's events overlapping [from, to) that `reading` admits.
    private func expand(_ r: Resource, from: Date, to: Date, for reading: inout EventReading) -> [EventSnapshot] {
        let user = self.user(r.collection)
        let calendarId = r.collection.info.id
        let master = r.master.map(VEvent.init)
        var out: [EventSnapshot] = []
        func overlaps(_ s: EventSnapshot) -> Bool { s.start < to && (s.end > from || (s.start >= from && s.end == s.start)) }
        let events = r.events
        guard let uid = (master ?? events.first.map(VEvent.init))?.uid else {
            // Some servers also give the tasks.
            let isOther = events.isEmpty && r.calendar.children.contains { ["VTODO", "VJOURNAL"].contains($0.name) }
            reading.add(unreadable: isOther ? 0 : max(1, events.count), in: calendarId)
            return []
        }
        let series = Self.seriesId(calendarId, uid)
        let overrides = r.overrides.map(VEvent.init), overrideIds = overrides.compactMap { $0.recurrenceId?.date }
        // A file holds one event and its changed dates. Any other event in it is not read.
        reading.add(unreadable: events.filter { VEvent(component: $0).hasUnreadableTimes }.count + max(0, events.count - overrides.count - 1), in: calendarId)
        // Without the series, a date that stands for all later ones says nothing about when they are.
        if master?.hasUnclearDates == true || r.changesLaterDates, events.compactMap({ VEvent(component: $0).start }).contains(where: { $0 < to }) {
            reading.add(unclear: calendarId)
        }
        // Worked out once: a file can be long, and a series has thousands of dates.
        let repeats = master?.repeats, length = master?.length
        func addDates(_ starts: [Date]) {
            guard let master, let length else { return }
            var last: EventSnapshot?
            for s in Set(starts).sorted() where !reading.isFull {
                var found = last ?? master.snapshot(id: "", seriesId: series, calendarId: calendarId, occurrence: s, master: nil, accountUser: user)
                (found.id, found.start, found.end) = (Self.occurrenceId(series, s), s, length.end(s))
                last = found
                if reading.admits(found) { out.append(found) }
            }
        }
        func isInRange(_ d: Date) -> Bool { d < to && length.map { $0.exclusiveEnd(d) > from } ?? false }
        if let master, let start = master.start {
            if master.rule != nil {
                let excluded = master.exdates + overrideIds, skipped = DateSet(excluded)
                var starts = master.occurrences(from: from, to: to, lasting: true, excluding: excluded, limit: reading.looksLeft)
                starts += master.rdates.filter { isInRange($0) && !skipped.contains($0) }
                addDates(starts)
            } else if master.hasRdate {
                // Extra dates without a rule: every date is an occurrence (read only for agents, see `update`).
                let skipped = DateSet(master.exdates + overrideIds)
                addDates(([start] + master.rdates).filter { isInRange($0) && !skipped.contains($0) })
            } else {
                let s = master.snapshot(id: series, seriesId: series, calendarId: calendarId, occurrence: nil, master: nil, accountUser: user)
                if overlaps(s), reading.admits(s) { out.append(s) }
            }
        }
        for o in overrides where !reading.isFull {
            guard let rid = o.recurrenceId?.date, o.start != nil else { continue }
            let s = o.snapshot(id: Self.occurrenceId(series, rid), seriesId: series, calendarId: calendarId, occurrence: nil,
                               master: master, repeats: repeats, accountUser: user)
            if overlaps(s), reading.admits(s) { out.append(s) }
        }
        // Asked once: a file can hold thousands of changed occurrences.
        if !out.isEmpty, hasOthers(r) { for i in out.indices where !out[i].hasOtherAttendees { out[i].seriesHasOtherPeople = true } }
        if let counts = master?.counts(from: out.map { Self.parse($0.id)?.occurrence ?? $0.start }) {
            for i in out.indices { out[i].recurrence?.count = counts[i] }
        }
        return out
    }

    public func event(id: String) throws -> EventSnapshot { try event(id: id, resource) }

    private func event(id: String, _ resource: (Collection, String) throws -> Resource) throws -> EventSnapshot {
        guard let parsed = Self.parse(id) else { throw StoreError.notFound("event \(id)") }
        let r = try resource(try collection(parsed.calendarId), parsed.uid)
        guard let snapshot = snapshot(r, occurrence: parsed.occurrence) else { throw StoreError.notFound("event \(id)") }
        return snapshot
    }

    public func changedOccurrences(id: String) throws -> [EventSnapshot] { try changedOccurrences(id: id, resource) }

    private func changedOccurrences(id: String, _ resource: (Collection, String) throws -> Resource) throws -> [EventSnapshot] {
        guard let parsed = Self.parse(id) else { throw StoreError.notFound("event \(id)") }
        let r = try resource(try collection(parsed.calendarId), parsed.uid)
        let overrides = r.overrides.map(VEvent.init), dates = overrides.compactMap { $0.recurrenceId?.date }
        let master = r.master.map(VEvent.init), repeats = master?.repeats, user = self.user(r.collection)
        guard dates.count == overrides.count, overrides.isEmpty || (master ?? overrides[0]).uid != nil else {
            throw StoreError.invalid("an occurrence of this series cannot be read")
        }
        // Everything about the series only once: thousands of its dates can be changed.
        let others = hasOthers(r), counts = master?.counts(from: dates), series = Self.seriesId(parsed.calendarId, parsed.uid)
        var first: [String: EventSnapshot] = [:]
        let changed = overrides.indices.map { i -> EventSnapshot in
            let id = Self.occurrenceId(series, dates[i])
            if let same = first[id] { return same }
            var s = overrides[i].snapshot(id: id, seriesId: series, calendarId: parsed.calendarId, occurrence: nil, master: master, repeats: repeats,
                                          accountUser: user)
            if let counts { s.recurrence?.count = counts[i] }
            if others, !s.hasOtherAttendees { s.seriesHasOtherPeople = true }
            first[id] = s
            return s
        }
        // An invitation to single occurrences has no series for this one to differ from.
        return r.master == nil ? changed.filter { $0.id != id } : changed
    }

    public func seriesDates(id: String) throws -> [EventSnapshot] { try seriesDates(id: id, resource) }

    private func seriesDates(id: String, _ resource: (Collection, String) throws -> Resource) throws -> [EventSnapshot] {
        guard let parsed = Self.parse(id) else { throw StoreError.notFound("event \(id)") }
        let r = try resource(try collection(parsed.calendarId), parsed.uid)
        let changed = try changedOccurrences(id: id) { _, _ in r }
        guard let master = r.master.map(VEvent.init), master.start != nil, master.rule != nil || master.hasRdate || !changed.isEmpty else { return changed }
        let series = Self.seriesId(parsed.calendarId, parsed.uid)
        return changed + [master.snapshot(id: series, seriesId: series, calendarId: parsed.calendarId, occurrence: nil, master: nil,
                                          accountUser: user(r.collection))]
    }

    /// The event, or one occurrence of it: an override if there is one, else the master placed at that start.
    /// A plain series ID of a repeating event names its first occurrence, like EventKit.
    func snapshot(_ r: Resource, occurrence: Date?) -> EventSnapshot? {
        guard var s = rawSnapshot(r, occurrence: occurrence) else { return nil }
        if let counts = r.master.map(VEvent.init)?.counts(from: [Self.parse(s.id)?.occurrence ?? s.start]) { s.recurrence?.count = counts[0] }
        markOthers(&s, in: r)
        return s
    }

    /// Notes when someone is invited to another part of this series only.
    private func markOthers(_ s: inout EventSnapshot, in r: Resource) {
        if !s.hasOtherAttendees, hasOthers(r) { s.seriesHasOtherPeople = true }
    }

    private func hasOthers(_ r: Resource) -> Bool {
        let user = self.user(r.collection)
        return r.events.count > 1 && r.events.contains { VEvent(component: $0).hasOtherPeople(user: user) }
    }

    private func rawSnapshot(_ r: Resource, occurrence: Date?) -> EventSnapshot? {
        let calendarId = r.collection.info.id
        let user = self.user(r.collection)
        let master = r.master.map(VEvent.init)
        guard let uid = (master ?? r.events.first.map(VEvent.init))?.uid else { return nil }
        let series = Self.seriesId(calendarId, uid)
        if let master, master.rule == nil, !master.hasRdate, occurrence == nil {
            return master.snapshot(id: series, seriesId: series, calendarId: calendarId, occurrence: nil, master: nil, accountUser: user)
        }
        guard let at = occurrence ?? master.flatMap(firstOccurrence) else { return nil }
        if let o = r.overrides.map(VEvent.init).first(where: { $0.recurrenceId.map { abs($0.date.timeIntervalSince(at)) < 1 } ?? false }) {
            return o.snapshot(id: Self.occurrenceId(series, at), seriesId: series, calendarId: calendarId, occurrence: nil, master: master,
                              accountUser: user)
        }
        guard let master, let start = master.start else { return nil }
        if master.rule != nil {
            let hits = master.occurrences(from: at.addingTimeInterval(-1), to: at.addingTimeInterval(1), excluding: master.exdates)
            guard hits.contains(where: { abs($0.timeIntervalSince(at)) < 1 }) || master.rdates.contains(where: { abs($0.timeIntervalSince(at)) < 1 })
            else { return nil }
        } else if abs(start.timeIntervalSince(at)) >= 1, !master.rdates.contains(where: { abs($0.timeIntervalSince(at)) < 1 }) {
            return nil
        }
        return master.snapshot(id: Self.occurrenceId(series, at), seriesId: series, calendarId: calendarId, occurrence: at, master: nil,
                               accountUser: user)
    }

    /// The first occurrence that still exists (the series start may have been deleted on its own).
    func firstOccurrence(_ master: VEvent) -> Date? {
        guard let start = master.start else { return nil }
        guard master.rule != nil else { return start }
        let excluded = master.exdates
        // Five years find almost every rule quickly; a sparse one needs more.
        let ruled = [5.0, 200].lazy.compactMap { years in
            master.occurrences(from: start.addingTimeInterval(-1), to: start.addingTimeInterval(years * 366 * 86_400), excluding: excluded).first
        }.first
        let skipped = DateSet(excluded)
        let extra = master.rdates.filter { !skipped.contains($0) }.min()
        return [ruled, extra].compactMap { $0 }.min()
    }

    // MARK: Writing

    private func newCalendar(_ events: [ICalComponent]) -> ICalComponent {
        let cal = ICalComponent("VCALENDAR", properties: [ICalProperty("VERSION", "2.0"), ICalProperty("PRODID", "-//cal-gate//CalDAV//EN"),
                                                         ICalProperty("CALSCALE", "GREGORIAN")])
        cal.children = events
        return cal
    }

    /// Adds a VTIMEZONE for every TZID the events use and drops ones no longer used. A definition's name is escaped text,
    /// a parameter is not.
    private func fixTimeZones(_ cal: ICalComponent) {
        var used: [String] = []
        func scan(_ c: ICalComponent) {
            for p in c.properties { if let tz = p.params["TZID"], !used.contains(tz) { used.append(tz) } }
            c.children.forEach(scan)
        }
        cal.children.filter { $0.name != "VTIMEZONE" }.forEach(scan)
        let existing = cal.children.filter { $0.name == "VTIMEZONE" }.compactMap { $0.text("TZID") }
        cal.children.removeAll { $0.name == "VTIMEZONE" && !used.contains($0.text("TZID") ?? "") }
        let missing = used.filter { !existing.contains($0) }.compactMap { name in ICalTimeZone.resolve(name).map { ICalTimeZone.component(for: $0, tzid: name) } }
        cal.children.insert(contentsOf: missing, at: 0)
    }

    private func newResource(_ c: Collection, events: [ICalComponent]) -> Resource {
        let cal = newCalendar(events)
        fixTimeZones(cal)
        return Resource(url: c.url.appendingPathComponent(UUID().uuidString + ".ics"), etag: nil, calendar: cal, collection: c)
    }

    private func writable(_ c: Collection) throws {
        guard c.info.modifiable else { throw StoreError.readOnly("\(c.info.title) cannot be changed") }
    }

    public func createEvent(_ f: EventFields) throws -> EventSnapshot { try create(f, validate: true) }

    private func create(_ f: EventFields, validate: Bool) throws -> EventSnapshot {
        guard let calendarId = f.calendarId else { throw StoreError.invalid("calendar is required") }
        guard f.title?.isEmpty == false, f.start != nil, f.end != nil else { throw StoreError.invalid("title, start and end are required") }
        let c = try collection(calendarId)
        try writable(c)
        let now = clock()
        let event = ICalComponent("VEVENT", properties: [ICalProperty("UID", UUID().uuidString), ICalProperty("CREATED", ICal.utcStamp(now))])
        var fields = f
        if fields.timeZone == nil, fields.allDay != true { fields.timeZone = TimeZone.current.identifier }
        try VEvent(component: event).apply(fields, now: now, allowRecurrence: true, validate: validate, isNew: true)
        event.set(ICalProperty("SEQUENCE", "0"))
        let r = newResource(c, events: [event])
        try putChecked(r, create: true)
        return try snapshotOrFail(r, occurrence: nil)
    }

    private func snapshotOrFail(_ r: Resource, occurrence: Date?) throws -> EventSnapshot {
        guard let s = snapshot(r, occurrence: occurrence) ?? snapshot(r, occurrence: nil) else {
            // It was written, so its log entry must stay.
            throw StoreError.uncertain("the event was saved but cal-gate cannot read it back")
        }
        return s
    }

    public func updateEvent(id: String, _ f: EventFields, span: Span) throws -> EventSnapshot {
        try update(id: id, f, span: span, validate: true)
    }

    public func updateEvent(id: String, _ f: EventFields, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try update(id: id, f, span: span, validate: true, checked: checked, dates: dates)
    }

    /// Throws when the event in `r` is not the one that was checked, for example because somebody was invited since. The write
    /// that follows only goes through while the server still has `r`.
    private func compare(_ r: Resource, _ occurrence: Date?, _ checked: EventSnapshot?, _ dates: [EventSnapshot]?) throws {
        guard var checked, var now = snapshot(r, occurrence: occurrence) else {
            if checked == nil { return }
            throw StoreError.backend(Self.changedMessage)
        }
        // Without LAST-MODIFIED this is DTSTAMP, which some servers make anew for every answer.
        (checked.lastModified, now.lastModified) = (nil, nil)
        guard now == checked else { throw StoreError.backend(Self.changedMessage) }
        guard let dates else { return }
        guard try EventSnapshot.sameDates(seriesDates(id: checked.seriesId, { _, _ in r }), dates) else { throw StoreError.otherDateChanged }
    }

    /// `validate` is false only for undo, which writes back values read from the server earlier (a server may hold
    /// values cal-gate would not accept from an agent, such as CLASS:X-SECRET).
    private func update(id: String, _ f: EventFields, span: Span, validate: Bool, checked: EventSnapshot? = nil,
                        dates: [EventSnapshot]? = nil) throws -> EventSnapshot {
        guard let parsed = Self.parse(id) else { throw StoreError.notFound("event \(id)") }
        let source = try collection(parsed.calendarId)
        try writable(source)
        let target = try f.calendarId.map { try collection($0) } ?? source
        guard target.accountId == source.accountId else {
            throw StoreError.invalid("cannot move between accounts; create a copy and delete the original")
        }
        try writable(target)
        var r = try resource(source, uid: parsed.uid)
        try compare(r, parsed.occurrence, checked, dates)
        if target.info.id != source.info.id {
            var others = f
            others.calendarId = nil
            r.move = (r.calendar.copy(), others != EventFields())
        }
        let unknownZone = self.unknownZone(r)
        if let unknownZone, f.recurrence != nil || f.clearRecurrence == true || f.start != nil || f.end != nil || f.allDay != nil
            || f.timeZone != nil || (r.master == nil && r.overrides.count > 1) {
            throw StoreError.invalid(Self.zoneMessage(unknownZone))
        }
        let now = clock()
        guard let masterComponent = r.master else {
            // Only overrides on the server (invitations to single occurrences): edit the one the ID names.
            if r.changesLaterDates { throw StoreError.invalid(Self.laterDatesMessage) }
            let named = parsed.occurrence.flatMap { override(in: r, at: $0) }
            guard parsed.occurrence == nil || named != nil, let only = named ?? r.events.first else { throw StoreError.notFound("event \(id)") }
            try VEvent(component: only).apply(f, now: now, allowRecurrence: false, validate: validate)
            return try save(r, to: target, occurrence: VEvent(component: only).recurrenceId?.date)
        }
        let master = VEvent(component: masterComponent)
        let isComplex = master.isComplexSeries || r.changesLaterDates
        // Extra dates without a rule: no agent change can keep every date intact, so such events are read only here.
        if master.rule == nil, master.hasRdate || (master.hasUnreadableRule && span == .this) { throw StoreError.invalid(Self.complexMessage) }
        // A date that was changed on its own has everything in a part of its own, which can be changed whatever the series is.
        if isComplex || master.start == nil, span == .this, target.info.id == source.info.id, unknownZone == nil, let at = parsed.occurrence,
           let own = override(in: r, at: at).map(VEvent.init), !own.changesLaterDates {
            try own.apply(f, now: now, allowRecurrence: false, validate: validate)
            master.touch(now)
            return try save(r, to: target, occurrence: at)
        }
        try checkStart(master, r, parsed.occurrence)
        // A complex series keeps its rule and times: rewriting either could drop or misplace extra dates and rule parts
        // that cal-gate does not model, and undo could not bring them back.
        if isComplex, f.recurrence != nil || f.clearRecurrence == true || f.start != nil || f.end != nil || f.allDay != nil
            || f.timeZone != nil {
            throw StoreError.invalid(Self.complexMessage)
        }
        guard master.rule != nil || !r.overrides.isEmpty, var originalStart = master.start else {
            try master.apply(f, now: now, allowRecurrence: true, validate: validate)
            return try save(r, to: target, occurrence: nil)
        }
        let first = firstOccurrence(master) ?? originalStart
        let at = parsed.occurrence ?? first
        // From the first remaining occurrence (or by series ID) with span future, the edit covers the whole series,
        // even when the series start itself was deleted before; no earlier occurrence is left to keep.
        let isFirst = abs(at.timeIntervalSince(originalStart)) < 1
            || (span == .future && (parsed.occurrence == nil || abs(at.timeIntervalSince(first)) < 1))
        if let unknownZone, span == .this || abs(at.timeIntervalSince(originalStart)) >= 1 { throw StoreError.invalid(Self.zoneMessage(unknownZone)) }
        // Series with extra dates (RDATE) or rule parts cal-gate does not expand can only be changed as a whole, from
        // their own start: per-occurrence edits, splits and rebases could move or lose occurrences there.
        if isComplex, span == .this || abs(at.timeIntervalSince(originalStart)) >= 1 || !isRuleInstance(master, originalStart)
            || master.exdates.contains(where: { abs($0.timeIntervalSince(originalStart)) < 1 }) {
            throw StoreError.invalid(span == .future && isFirst ? Self.complexFirstDateMessage : Self.complexMessage)
        }

        if span == .this {
            guard target.info.id == source.info.id else {
                throw StoreError.invalid("one occurrence of a repeating event cannot move calendar; use span future")
            }
            let override = try overrideComponent(r, master: master, at: at)
            try VEvent(component: override).apply(f, now: now, allowRecurrence: false, validate: validate)
            master.touch(now)
            return try save(r, to: target, occurrence: at)
        }

        // Changed occurrences without a rule cal-gate can read: a change to the whole event would remove them.
        if master.rule == nil { throw StoreError.invalid(Self.complexMessage) }

        // Without another start the later dates keep the time of day, also when `at` is a day on which the clock skips it.
        let keepsTime = f.start == nil || f.start == at
        if isFirst {
            // The whole series. When its start was deleted on its own, the series first starts at the occurrence the
            // agent named (the first remaining one), so the agent's times and a cleared rule refer to that date.
            let zone = master.dayZone
            var seriesFields = f
            if abs(at.timeIntervalSince(originalStart)) >= 1 {
                if isRuleInstance(master, at) {
                    rebase(r, master: master, to: at, keepsTime: keepsTime)
                    originalStart = at
                } else {
                    // An extra date (RDATE) off the rule's pattern: keep the series start and carry the agent's times
                    // over to it, so the rule keeps its weekdays.
                    seriesFields.start = f.start.map { Self.wallShift($0, from: at, to: originalStart, zone: zone) }
                    seriesFields.end = f.end.map { Self.wallShift($0, from: at, to: originalStart, zone: zone) }
                }
            }
            let before = VEvent(component: master.component.copy())
            try master.apply(seriesFields, now: now, allowRecurrence: true, validate: validate)
            let namedNow = Self.wallShift(at, from: originalStart, to: master.start ?? originalStart, zone: zone, newZone: master.dayZone,
                                          wholeDays: (before.allDay, master.allDay))
            if master.rule == nil {
                r.calendar.children.removeAll { $0.name == "VEVENT" && $0.first("RECURRENCE-ID") != nil }
            } else {
                try carryExceptions(r, from: originalStart, of: before, to: master)
                // The occurrence the agent named was edited on its own before: it takes the change too.
                if let named = override(in: r, at: namedNow) {
                    try VEvent(component: named).apply(Self.singleOccurrence(f), now: now, allowRecurrence: false, validate: validate)
                }
            }
            return try save(r, to: target, occurrence: master.rule == nil ? nil : namedNow)
        }

        // A later occurrence onward: end the series before it and start a new one there, like Calendar does.
        // The new series starts from that occurrence as it is now, including changes made to it alone.
        let tail = r.overrides.filter { (VEvent(component: $0).recurrenceId?.date ?? .distantPast) >= at.addingTimeInterval(-0.5) }
        let occurrenceEvent = override(in: r, at: at)
        let originalRule = master.rule
        let originalExdates = master.exdates
        let newMaster: ICalComponent
        if let occurrenceEvent {
            newMaster = occurrenceEvent.copy()
            newMaster.remove("RECURRENCE-ID")
            if let rrule = masterComponent.first("RRULE") { newMaster.set(rrule) }
        } else {
            newMaster = masterComponent.copy()
            master.place(at, in: newMaster, series: keepsTime)
            newMaster.remove("RDATE")
        }
        let before = VEvent(component: masterComponent.copy())
        try truncate(r, master: master, at: at)
        master.touch(now)
        let newUID = UUID().uuidString
        newMaster.set(ICalProperty("UID", newUID))
        newMaster.set(ICalProperty("CREATED", ICal.utcStamp(now)))
        newMaster.set(ICalProperty("SEQUENCE", "0"))
        let tailMaster = VEvent(component: newMaster)
        if var rule = originalRule, let counts = before.counts(from: [at]) {
            rule.count = counts[0]
            tailMaster.setRule(rule)
        }
        newMaster.remove("EXDATE")
        for d in originalExdates where d > at {
            newMaster.properties.append(master.form.property("EXDATE", d, allDay: master.allDay))
        }
        try tailMaster.apply(f, now: now, allowRecurrence: true, validate: validate)
        var tailOverrides: [ICalComponent] = []
        if tailMaster.rule != nil {
            for o in tail where o !== occurrenceEvent {
                let copy = o.copy()
                copy.set(ICalProperty("UID", newUID))
                tailOverrides.append(copy)
            }
        }
        let fresh = newResource(target, events: [newMaster] + tailOverrides)
        // The new series may start at another time than the occurrence's original one; later exceptions follow it.
        try carryExceptions(fresh, from: at, of: before, to: tailMaster)
        fixTimeZones(fresh.calendar)
        fixTimeZones(r.calendar)
        try putChecked(fresh, create: true)
        do {
            try putChecked(r, create: false)
        } catch {
            // When the old series may already be truncated, the new one stays.
            throw takeBack(fresh, after: error)
        }
        return try snapshotOrFail(fresh, occurrence: tailMaster.rule == nil ? nil : tailMaster.start)
    }

    /// An edit for one occurrence: the agent's fields without repeat rule or calendar.
    static func singleOccurrence(_ f: EventFields) -> EventFields {
        var single = f
        single.recurrence = nil
        single.clearRecurrence = nil
        single.calendarId = nil
        return single
    }

    private func override(in r: Resource, at: Date) -> ICalComponent? {
        r.overrides.first { abs((VEvent(component: $0).recurrenceId?.date ?? .distantPast).timeIntervalSince(at)) < 1 }
    }

    /// The first of two writes is taken back when the second was certainly not made. Otherwise it stays (a possible
    /// duplicate) rather than risk losing the event. Returns the error to throw.
    private func takeBack(_ r: Resource, after error: Error) -> Error {
        if Self.isUncertain(error) { return StoreError.uncertain(Self.message(error) + ", so events may now be there twice") }
        do { try deleteChecked(r) } catch let failure {
            return StoreError.uncertain("events may now be there twice: cal-gate could not take back the copy it had written to "
                + "\(r.collection.info.title) (\(Self.message(failure))) after the change failed (\(Self.message(error)))")
        }
        return error
    }

    /// After a failed PUT: true when the server holds exactly what was sent (the reply was lost, not the write). Throws
    /// when the server does not say what it holds.
    private func landed(_ r: Resource) throws -> Bool {
        let stored: Resource
        do { stored = try self.stored(r) } catch {
            if try gone(r) { return false }
            throw error
        }
        return Self.same(stored.calendar, r.calendar, by: ["UID", "RRULE", "RECURRENCE-ID", "SEQUENCE", "DTSTART", "DTEND", "EXDATE", "LAST-MODIFIED", "DTSTAMP", "SUMMARY",
                                                         "LOCATION", "DESCRIPTION", "URL", "STATUS", "CLASS", "PRIORITY", "CATEGORIES"])
    }

    /// The resource as the server has it now.
    private func stored(_ r: Resource) throws -> Resource {
        let response = try client(r.collection).send("GET", r.url, headers: DAVClient.uncompressed)
        try check(response, "read")
        guard let calendar = try? ICal.parse(String(decoding: response.body, as: UTF8.self)) else {
            throw StoreError.backend("cal-gate cannot read this event as the server stores it")
        }
        return Resource(url: r.url, etag: response.headers["etag"], calendar: calendar, collection: r.collection)
    }

    private static func same(_ a: ICalComponent, _ b: ICalComponent, by names: [String], with parameters: [String] = []) -> Bool {
        func key(_ c: ICalComponent) -> [String] {
            c.children.filter { $0.name == "VEVENT" }.map { e in
                names.map { n in
                    // Time zones and answers of guests are part of a value, but stand beside it.
                    let values = e.all(n).map { p in ([p.value] + parameters.compactMap { p.params[$0] }).joined(separator: ";") }
                    // Addresses, in any order and any case.
                    return (["ATTENDEE", "ORGANIZER"].contains(n) ? values.map { $0.lowercased() }.sorted() : values).joined(separator: ",")
                }.joined(separator: "|")
            }.sorted()
        }
        return key(a) == key(b)
    }

    /// When the alerts of each event go off.
    private static func alarms(_ calendar: ICalComponent) -> [String] {
        calendar.children.filter { $0.name == "VEVENT" }.map { event in
            let alerts = event.children.filter { $0.name == "VALARM" }.compactMap { $0.first("TRIGGER")?.value }.sorted()
            return ([event.first("RECURRENCE-ID")?.value ?? ""] + alerts).joined(separator: "|")
        }.sorted()
    }

    /// A PUT that counts as done when the server holds what was sent, whatever the reply said.
    private func putChecked(_ r: Resource, create: Bool) throws {
        let condition = try create ? ["If-None-Match": "*"] : self.condition(r)
        try settle({ try put(r, condition) }, done: {
            guard try landed(r) else { return false }
            if let uid = r.events.first.flatMap({ VEvent(component: $0).uid }) { remember(r.collection, uid, r.url) }
            return true
        }, unchanged: { create ? (try? gone(r)) == true : unchanged(r) })
    }

    /// A DELETE that counts as done when the resource is gone, whatever the reply said.
    private func deleteChecked(_ r: Resource) throws {
        let condition = try self.condition(r)
        try settle({ try delete(r, condition) }, done: {
            guard try gone(r) else { return false }
            if let uid = r.events.first.flatMap({ VEvent(component: $0).uid }) { remember(r.collection, uid, nil) }
            return true
        }, unchanged: { unchanged(r) })
    }

    /// True when the server says that there is no such file, false when it sends one. Any other answer tells nothing.
    private func gone(_ r: Resource) throws -> Bool {
        let response = try client(r.collection).send("GET", r.url)
        if response.status == 404 { return true }
        try check(response, "read")
        return false
    }

    /// Writes the edited resource, moving it to `target` if that is another calendar of the same account.
    private func save(_ r: Resource, to target: Collection, occurrence: Date?) throws -> EventSnapshot {
        fixTimeZones(r.calendar)
        guard target.info.id != r.collection.info.id else {
            try putChecked(r, create: false)
            return try snapshotOrFail(r, occurrence: occurrence)
        }
        var moved = Resource(url: target.url.appendingPathComponent(UUID().uuidString + ".ics"), etag: nil, calendar: r.calendar,
                             collection: target)
        let original = r.move?.original ?? r.calendar
        if try move(r, to: moved) {
            let uid = r.events.first.flatMap { VEvent(component: $0).uid }
            if let uid { remember(r.collection, uid, nil); remember(target, uid, moved.url) }
            guard r.move?.edits != false else {
                moved.calendar = original
                return try snapshotOrFail(moved, occurrence: occurrence)
            }
            do {
                // The moved file has an ETag of its own. Its content must still be what the edit was made from.
                let now = try stored(moved)
                guard Self.same(now.calendar, original, by: ["UID", "RECURRENCE-ID", "DTSTART", "DTEND", "DURATION", "RRULE", "EXDATE", "RDATE", "SUMMARY",
                                                             "LOCATION", "DESCRIPTION", "URL", "STATUS", "CLASS", "PRIORITY", "CATEGORIES", "TRANSP", "COLOR",
                                                             "ATTENDEE", "ORGANIZER"], with: ["TZID", "PARTSTAT"]), Self.alarms(now.calendar) == Self.alarms(original) else {
                    throw StoreError.backend(Self.changedMessage)
                }
                moved.etag = now.etag
                // Without an ETag it is read once more just before the write, as any other file.
                if now.etag == nil { moved.read = now.calendar }
                try putChecked(moved, create: false)
            } catch {
                // All or nothing: back to where it was, under its old name.
                if !Self.isUncertain(error), let back = try? stored(moved), (try? move(back, to: r)) == true {
                    if let uid { remember(target, uid, nil); remember(r.collection, uid, r.url) }
                    throw error
                }
                throw StoreError.uncertain("the event was moved to \(target.info.title), but its other changes may not have been saved: \(Self.message(error))")
            }
            return try snapshotOrFail(moved, occurrence: occurrence)
        }
        // A copy and a delete look like a cancelled meeting to a server that writes to the people invited.
        let user = self.user(r.collection)
        guard !original.children.contains(where: { $0.name == "VEVENT" && VEvent(component: $0).hasOtherPeople(user: user) }) else {
            throw StoreError.invalid("this CalDAV server cannot move events, and a copy could cancel the event for the other people invited; "
                + "move it in your calendar app")
        }
        try putChecked(moved, create: true)
        do {
            try deleteChecked(r)
        } catch {
            // A refusal leaves the original in place, so the copy goes. When the original may be gone, the copy stays.
            throw takeBack(moved, after: error)
        }
        return try snapshotOrFail(moved, occurrence: occurrence)
    }

    /// Moves the server's file with WebDAV MOVE, which keeps a meeting as it is for everyone invited. False when the
    /// server has no MOVE (405, 501); every other failure is thrown.
    private func move(_ r: Resource, to destination: Resource) throws -> Bool {
        let folder = destination.collection.url.path
        guard DAVClient.sameOrigin(destination.url, r.url), destination.url.deletingLastPathComponent().path == folder else {
            throw StoreError.invalid("cannot move an event to another server")
        }
        let headers = try condition(r).merging(["Destination": destination.url.absoluteString, "Overwrite": "F"]) { $1 }
        var supported = true
        try settle({
            let response = try client(r.collection).send("MOVE", r.url, headers: headers)
            if [405, 501].contains(response.status) { supported = false; return }
            // 207 lists what could not be moved.
            guard response.status != 207 else { throw StoreError.backend("CalDAV move failed: HTTP 207") }
            // Radicale says this before it touches anything, when a proxy hides the address it is reached at. Any other
            // 502 can come from the proxy itself.
            if response.status == 502, String(decoding: response.body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "Remote destination not supported." {
                throw StoreError.backend("CalDAV move failed: the server does not know the address it is reached at (HTTP 502, remote destination "
                    + "not supported); its proxy has to pass on the host and port")
            }
            try check(response, "move")
        }, done: {
            // The new name is unused before, so a file there is the moved one.
            try !gone(destination) && gone(r)
        }, unchanged: { unchanged(r) && (try? gone(destination)) == true })
        return supported
    }

    /// The override VEVENT for the occurrence at `at`, made from the master when there is none yet.
    private func overrideComponent(_ r: Resource, master: VEvent, at: Date) throws -> ICalComponent {
        if let existing = override(in: r, at: at) { return existing }
        guard snapshot(r, occurrence: at) != nil else { throw StoreError.notFound("occurrence at \(ICal.utcStamp(at))") }
        let o = master.component.copy()
        for name in ["RRULE", "EXDATE", "RDATE", "CREATED"] { o.remove(name) }
        o.set(master.form.property("RECURRENCE-ID", at, allDay: master.allDay))
        master.place(at, in: o, series: false)
        r.calendar.children.append(o)
        return o
    }

    /// Starts the series at `at`, a later occurrence, when every occurrence before it was deleted: COUNT keeps its end,
    /// and EXDATEs and RDATEs before `at` go.
    private func rebase(_ r: Resource, master: VEvent, to at: Date, keepsTime: Bool) {
        guard var rule = master.rule else { return }
        if let counts = master.counts(from: [at]) {
            rule.count = counts[0]
            master.setRule(rule)
        }
        VEvent(component: master.component.copy()).place(at, in: master.component, series: keepsTime)
        let exdates = master.exdates.filter { $0 > at }
        let rdates = master.rdates.filter { $0 > at }
        master.component.remove("EXDATE")
        master.component.remove("RDATE")
        for d in exdates { master.component.properties.append(master.form.property("EXDATE", d, allDay: master.allDay)) }
        for d in rdates { master.component.properties.append(master.form.property("RDATE", d, allDay: master.allDay)) }
    }

    static let complexMessage = "this event has extra dates or a repeat rule cal-gate cannot change safely; for the whole "
        + "series (series ID, span future) you can change title, notes, location, URL, alarms, availability, tags, status, "
        + "privacy, priority and color, or delete it; change its dates, times or repetition in your calendar app"

    static let complexFirstDateMessage = "this event has extra dates or a repeat rule cal-gate cannot change safely, and its first date was "
        + "deleted or does not follow the rule, so cal-gate can only delete the whole series; change it in your calendar app"

    static let laterDatesMessage = "this date also stands for all later dates of its series, so cal-gate cannot change or delete it; do that in your calendar app"

    static let unreadStartMessage = "cal-gate cannot read when this event starts, so it cannot change or delete it; do that in your calendar app"

    /// Whether the part a write with this ID and span is about has a start. The ID of a series names its first date with span this.
    private func isStartRead(_ r: Resource, _ occurrence: Date?, _ span: Span) -> Bool {
        let at = occurrence ?? (span == .this ? r.master.flatMap { firstOccurrence(VEvent(component: $0)) } : nil)
        return (at.flatMap { override(in: r, at: $0) } ?? r.master ?? r.events.first).map { VEvent(component: $0).start != nil } ?? true
    }

    /// Refuses a repeating event whose own start cannot be read: its dates are unknown, and a write meant for one of them would reach all.
    private func checkStart(_ master: VEvent, _ r: Resource, _ occurrence: Date?) throws {
        guard master.start == nil, occurrence != nil || master.component.first("RRULE") != nil || master.hasRdate || !r.overrides.isEmpty else { return }
        throw StoreError.invalid(Self.unreadStartMessage)
    }

    private func unknownZone(_ r: Resource) -> String? { r.events.lazy.compactMap { VEvent(component: $0).unknownZone }.first }

    static func zoneMessage(_ name: String) -> String {
        "cal-gate does not know this event's time zone, \(name), so it cannot tell its exact times; you can change its other fields "
            + "(for a repeating event only for the whole series: series ID, span future), move it or delete it; change its times, "
            + "repetition or single occurrences in your calendar app"
    }

    /// True when `at` is generated by the rule (not only an RDATE).
    func isRuleInstance(_ master: VEvent, _ at: Date) -> Bool {
        master.occurrences(from: at.addingTimeInterval(-1), to: at.addingTimeInterval(1)).contains { abs($0.timeIntervalSince(at)) < 1 }
    }

    /// Ends the series just before `at` and drops overrides and exclusions from there on.
    private func truncate(_ r: Resource, master: VEvent, at: Date) throws {
        guard var rule = master.rule else { return }
        rule.count = nil
        if master.allDay {
            rule.until = Calendar.current.date(byAdding: .day, value: -1, to: Calendar.current.startOfDay(for: at))
            rule.untilIsDate = true
        } else {
            rule.until = at.addingTimeInterval(-1)
            rule.untilIsDate = false
        }
        master.setRule(rule)
        let keep = master.exdates.filter { $0 < at }
        let keepRdates = master.rdates.filter { $0 < at }
        master.component.remove("EXDATE")
        master.component.remove("RDATE")
        for d in keep { master.component.properties.append(master.form.property("EXDATE", d, allDay: master.allDay)) }
        for d in keepRdates { master.component.properties.append(master.form.property("RDATE", d, allDay: master.allDay)) }
        r.calendar.children.removeAll {
            $0.name == "VEVENT" && (VEvent(component: $0).recurrenceId?.date).map { $0 >= at.addingTimeInterval(-0.5) } == true
        }
    }

    /// Moves EXDATEs and overrides along when the series changes its start, zone or all-day, as `before` with the start
    /// `from` became `master`. Refuses when one that named an occurrence would name none of the new rule, as when a
    /// monthly series moves to another day: that occurrence would come back, or show twice. When only the rule changed, a
    /// deleted occurrence stays away in any case, but a changed one would stay although the event no longer repeats then.
    private func carryExceptions(_ r: Resource, from: Date, of before: VEvent, to master: VEvent) throws {
        guard master.rule != nil, let to = master.start else { return }
        let old = before.dayZone, new = master.dayZone
        let moves = abs(to.timeIntervalSince(from)) >= 1 || old.identifier != new.identifier || before.allDay != master.allDay
        guard moves || before.rule != master.rule else { return }
        func moved(_ d: Date) -> Date { Self.wallShift(d, from: from, to: to, zone: old, newZone: new, wholeDays: (before.allDay, master.allDay)) }
        let changed = r.overrides.compactMap { VEvent(component: $0).recurrenceId?.date }
        if let lost = (changed + (moves ? master.exdates : [])).first(where: { isRuleInstance(before, $0) && !isRuleInstance(master, moved($0)) }) {
            let c = CivilDay.parts(CivilDay.number(of: lost, Self.calendar(old)))
            let day = "\(ICal.pad(c.year, 4))-\(ICal.pad(c.month, 2))-\(ICal.pad(c.day, 2))"
            throw StoreError.invalid(moves
                ? "this would bring back occurrences that were deleted or changed on their own, such as the one on \(day); change the event in Calendar instead"
                : "the occurrence on \(day) was changed on its own and is not part of the new repeat; delete that occurrence first, or keep it in the repeat")
        }
        if moves { shift(r, from: before, to: master, moved: moved) }
    }

    private static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    private func shift(_ r: Resource, from before: VEvent, to master: VEvent, moved: (Date) -> Date) {
        let exdates = master.exdates.map(moved)
        let rdates = master.rdates.map(moved)
        master.component.remove("EXDATE")
        master.component.remove("RDATE")
        for d in exdates { master.component.properties.append(master.form.property("EXDATE", d, allDay: master.allDay)) }
        for d in rdates { master.component.properties.append(master.form.property("RDATE", d, allDay: master.allDay)) }
        for o in r.overrides {
            let event = VEvent(component: o)
            guard let rid = event.recurrenceId?.date else { continue }
            // An occurrence whose time was never changed on its own moves with the series, and becomes all-day or timed with it.
            if let start = event.start, abs(start.timeIntervalSince(rid)) < 1, before.allDay != master.allDay {
                let at = moved(rid)
                if event.allDay == before.allDay, event.allDay ? event.dayCount == before.dayCount : event.duration == before.duration {
                    o.set(master.form.property("DTSTART", at, allDay: master.allDay))
                    o.set(master.form.property("DTEND", master.exclusiveEnd(occurrence: at), allDay: master.allDay))
                    o.remove("DURATION")
                }
            } else if let start = event.start, abs(start.timeIntervalSince(rid)) < 1, let end = event.exclusiveEnd {
                o.set(event.form.property("DTSTART", moved(start), allDay: event.allDay))
                o.set(event.form.property("DTEND", moved(end), allDay: event.allDay))
                o.remove("DURATION")
            }
            o.set(master.form.property("RECURRENCE-ID", moved(rid), allDay: master.allDay))
        }
    }

    /// `d` moved the way `from` became `to`: by whole days and wall-clock time, read in `zone` and written in `newZone`, so
    /// dates across a clock change keep naming the same occurrences. `wholeDays`: whether the series was and is all-day,
    /// because a day can start later than midnight.
    static func wallShift(_ d: Date, from: Date, to: Date, zone: TimeZone, newZone: TimeZone? = nil,
                          wholeDays: (old: Bool, new: Bool) = (false, false)) -> Date {
        let old = calendar(zone), new = calendar(newZone ?? zone), wall = calendar(TimeZone(secondsFromGMT: 0)!)
        let units: Set<Calendar.Component> = [.year, .month, .day, .hour, .minute, .second]
        /// What a clock shows, as a date that can be compared and moved.
        func clock(_ date: Date, _ calendar: Calendar, _ wholeDay: Bool) -> Date {
            wall.date(from: calendar.dateComponents(wholeDay ? [.year, .month, .day] : units, from: date)) ?? date
        }
        let shown = clock(d, old, wholeDays.old).addingTimeInterval(clock(to, new, wholeDays.new).timeIntervalSince(clock(from, old, wholeDays.old)))
        return new.date(from: wall.dateComponents(units, from: shown)) ?? d.addingTimeInterval(to.timeIntervalSince(from))
    }

    public func deleteEvent(id: String, span: Span) throws { try delete(id: id, span: span, checked: nil, dates: nil) }

    public func deleteEvent(id: String, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws {
        try delete(id: id, span: span, checked: checked, dates: dates)
    }

    private func delete(id: String, span: Span, checked: EventSnapshot?, dates: [EventSnapshot]?) throws {
        guard let parsed = Self.parse(id) else { throw StoreError.notFound("event \(id)") }
        let c = try collection(parsed.calendarId)
        try writable(c)
        let r = try resource(c, uid: parsed.uid)
        try compare(r, parsed.occurrence, checked, dates)
        // Undo could not bring its times back.
        if !isStartRead(r, parsed.occurrence, span) {
            throw StoreError.invalid(Self.unreadStartMessage)
        }
        guard let masterComponent = r.master else {
            // Only overrides on the server: an occurrence ID names one of them, a series ID all of them.
            if r.changesLaterDates { throw StoreError.invalid(Self.laterDatesMessage) }
            guard let at = parsed.occurrence, r.overrides.count > 1 else { try deleteChecked(r); return }
            if let zone = unknownZone(r) { throw StoreError.invalid(Self.zoneMessage(zone)) }
            r.calendar.children.removeAll {
                $0.name == "VEVENT" && (VEvent(component: $0).recurrenceId?.date).map { abs($0.timeIntervalSince(at)) < 1 } == true
            }
            try putChecked(r, create: false)
            return
        }
        let master = VEvent(component: masterComponent)
        try checkStart(master, r, parsed.occurrence)
        let isComplex = master.isComplexSeries || r.changesLaterDates
        if master.rule == nil, master.hasRdate || (master.hasUnreadableRule && span == .this) { throw StoreError.invalid(Self.complexMessage) }
        // Changed occurrences without a rule: deleting the event would take them along.
        if master.component.first("RRULE") == nil, !r.overrides.isEmpty { throw StoreError.invalid(Self.complexMessage) }
        guard master.rule != nil, let start = master.start else {
            try deleteChecked(r)
            return
        }
        // A plain series ID of a repeating event names its first occurrence, as in EventKit, so span this deletes one;
        // with span future it removes the whole series, even when the first occurrence was deleted before.
        if parsed.occurrence == nil, span == .future {
            try deleteChecked(r)
            return
        }
        let at = parsed.occurrence ?? firstOccurrence(master) ?? start
        guard snapshot(r, occurrence: at) != nil else { throw StoreError.notFound("event \(id)") }
        // From the series start or the first remaining occurrence, "this and future" is the whole series.
        // With another rule, or one it reads only in part, there can be earlier dates that cal-gate does not see.
        let seesAll = !master.hasMoreRules && master.rule?.hasUnexpandableParts != true
        if span == .future && (abs(at.timeIntervalSince(start)) < 1 || seesAll && firstOccurrence(master).map({ abs(at.timeIntervalSince($0)) < 1 }) == true) {
            try deleteChecked(r)
            return
        }
        if isComplex { throw StoreError.invalid(Self.complexMessage) }
        if let zone = unknownZone(r) { throw StoreError.invalid(Self.zoneMessage(zone)) }
        let now = clock()
        if span == .future {
            try truncate(r, master: master, at: at)
        } else {
            r.calendar.children.removeAll {
                $0.name == "VEVENT" && (VEvent(component: $0).recurrenceId?.date).map { abs($0.timeIntervalSince(at)) < 1 } == true
            }
            masterComponent.properties.append(master.form.property("EXDATE", at, allDay: master.allDay))
        }
        master.touch(now)
        fixTimeZones(r.calendar)
        try putChecked(r, create: false)
    }

    public func restoreEvent(_ s: EventSnapshot, span: Span) throws -> EventSnapshot { try restore(s, span: span, checked: nil, dates: nil) }

    public func restoreEvent(_ s: EventSnapshot, span: Span, checked: EventSnapshot, dates: [EventSnapshot]?) throws -> EventSnapshot {
        try restore(s, span: span, checked: checked, dates: dates)
    }

    private func restore(_ s: EventSnapshot, span: Span, checked: EventSnapshot?, dates: [EventSnapshot]?) throws -> EventSnapshot {
        guard let parsed = Self.parse(s.id) else { throw StoreError.notFound("event \(s.id)") }
        let r = try resource(try collection(parsed.calendarId), uid: parsed.uid)
        try compare(r, parsed.occurrence, checked, dates)
        guard let current = snapshot(r, occurrence: parsed.occurrence) else { throw StoreError.notFound("event \(s.id)") }
        // With span future the series is written too, and its first occurrence can have been changed on its own. So a value
        // counts as unchanged only when both have it.
        var now = [current]
        if span == .future, let master = r.master.map(VEvent.init), master.rule != nil, let at = parsed.occurrence ?? firstOccurrence(master) {
            now.append(master.snapshot(id: s.id, seriesId: s.seriesId, calendarId: s.calendarId, occurrence: at, master: nil, accountUser: ""))
        }
        func unchanged<T: Equatable>(_ value: KeyPath<EventSnapshot, T>) -> Bool { now.allSatisfy { $0[keyPath: value] == s[keyPath: value] } }
        // A single occurrence keeps the series rule; an unchanged rule is not rewritten, so parts cal-gate does not model survive.
        let includeRecurrence = (span == .future || !current.isRecurring || parsed.occurrence == nil) && current.recurrence != s.recurrence
        var fields = VEvent.fields(from: s, includeRecurrence: includeRecurrence)
        if s.calendarId != current.calendarId { fields.calendarId = s.calendarId }
        if unchanged(\.timeZone) { fields.timeZone = nil }
        // Times go together: a start without an end keeps the length, so they are dropped only when all are unchanged
        // (a complex series refuses any time field, and then they are no-ops anyway).
        // The start of an event that cal-gate cannot read is a guess (`VEvent.snapshot`), so its times are always written back.
        if isStartRead(r, parsed.occurrence, span), unchanged(\.start), unchanged(\.end), unchanged(\.allDay) {
            fields.start = nil
            fields.end = nil
            fields.allDay = nil
        }
        // Unchanged extended values are left alone, so values cal-gate would not accept from an agent (a server's
        // CLASS:X-SECRET, say) do not block undo of an unrelated change.
        if unchanged(\.tags) { fields.tags = nil }
        if unchanged(\.status) { fields.status = nil }
        if unchanged(\.privacy) { fields.privacy = nil }
        if unchanged(\.priority) { fields.priority = nil }
        if unchanged(\.color) { fields.color = nil }
        if unchanged(\.alarms) { fields.alarms = nil }
        return try update(id: s.id, fields, span: span, validate: false, checked: checked, dates: dates)
    }

    public func recreateEvent(_ s: EventSnapshot) throws -> EventSnapshot {
        var fields = VEvent.fields(from: s, includeRecurrence: true)
        fields.calendarId = s.calendarId
        if fields.clearRecurrence == true { fields.clearRecurrence = nil }
        // Also a zone cal-gate does not know: its times were read in this Mac's zone (undo warns about it).
        if let zone = fields.timeZone, !zone.isEmpty, TimeZone(identifier: zone) == nil { fields.timeZone = nil }
        return try create(fields, validate: false)
    }

    // MARK: Reminders (EventKit only)

    public func reminders(calendarIds: [String]?, filter: ReminderFilter) throws -> [ReminderSnapshot] {
        if let id = calendarIds?.first { throw StoreError.notFound("list \(id)") }
        return []
    }
    public func reminder(id: String) throws -> ReminderSnapshot { throw StoreError.notFound("reminder \(id)") }
    public func createReminder(_ fields: ReminderFields) throws -> ReminderSnapshot { throw StoreError.notFound("list \(fields.calendarId ?? "")") }
    public func updateReminder(id: String, _ fields: ReminderFields) throws -> ReminderSnapshot { throw StoreError.notFound("reminder \(id)") }
    public func deleteReminder(id: String) throws { throw StoreError.notFound("reminder \(id)") }
    public func restoreReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot { throw StoreError.notFound("reminder \(snapshot.id)") }
    public func recreateReminder(_ snapshot: ReminderSnapshot) throws -> ReminderSnapshot { throw StoreError.notFound("reminder \(snapshot.id)") }
}

/// Shared state is behind `lock`; discovery runs off the engine queue while the engine reads and writes.
extension CalDAVStore: @unchecked Sendable {}

extension CalDAVStore {
    public func checkReader() -> ItemReader { Reader(self) }

    /// Keeps the last file, so that all a check asks about one event is asked once. Writes never use it.
    private final class Reader: ItemReader {
        private let store: CalDAVStore
        private var last: (id: String, file: Resource)?

        init(_ store: CalDAVStore) { self.store = store }

        private func resource(_ c: Collection, uid: String) throws -> Resource {
            let id = CalDAVStore.seriesId(c.info.id, uid)
            if let last, last.id == id { return last.file }
            let file = try store.resource(c, uid: uid)
            last = (id, file)
            return file
        }

        func calendars() -> [CalendarInfo] { store.calendars() }
        func event(id: String) throws -> EventSnapshot { try store.event(id: id, resource) }
        func changedOccurrences(id: String) throws -> [EventSnapshot] { try store.changedOccurrences(id: id, resource) }
        func reminder(id: String) throws -> ReminderSnapshot { try store.reminder(id: id) }
    }
}
