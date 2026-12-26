import Foundation

/// The events one read collects, within limits. The engine makes all reads and changes one after another, so a read
/// that takes long, such as one of a daily event over thousands of years, would hold up the user too. A store stops as soon
/// as `isFull`. What is left out is noted, because an agent would take a missing event for free time.
public struct EventReading {
    public private(set) var events: [EventSnapshot] = []
    /// Calendars that were not read, because their server did not answer or refused.
    public private(set) var unread: [String] = []
    /// Events that cannot be read, by calendar.
    public private(set) var unreadable: [String: Int] = [:]
    /// Series whose dates cannot all be worked out, by calendar.
    public private(set) var unclear: [String: Int] = [:]
    /// Calendars of which the server gave only a part.
    public private(set) var partial: [String] = []
    /// Matching events were left out, or not everything was looked at.
    public private(set) var isCut = false
    /// Nothing more is looked at.
    public private(set) var isFull = false

    private var room: (count: Int, bytes: Int)?
    /// Looking at an event costs time too, also when it is not wanted.
    private var looks = Limits.readLooks, bytes = Limits.readBytes, time = Limits.readTime
    private var since: ContinuousClock.Instant?
    private let wanted: (EventSnapshot, Duration) -> Bool?

    /// No limits, for cal-gate's own checks, which must see everything.
    public init() {
        room = nil
        wanted = { _, _ in true }
    }

    /// For an answer to an agent, with only the events that are `wanted`.
    public init(limitedTo wanted: @escaping (EventSnapshot) -> Bool) { self.init(searching: { event, _ in wanted(event) }) }

    /// The same when looking at one event can take long: `wanted` gets the time that is left, and gives nil when it is not enough.
    init(searching wanted: @escaping (EventSnapshot, Duration) -> Bool?) {
        room = (Limits.answerEvents, Limits.answerBytes)
        self.wanted = wanted
    }

    /// How many more events are looked at, at most.
    public var looksLeft: Int { room == nil ? .max : isFull ? 0 : looks + 1 }

    /// Whether this event belongs in the answer and fits. Counts it when it does.
    public mutating func admits(_ event: EventSnapshot) -> Bool {
        guard let room else { return true }
        guard !isFull else { return false }
        defer { tick() }
        let size = Limits.size(event)
        // One huge event must not use up everything.
        bytes -= min(size, Limits.readBytes / 4)
        looks -= 1
        guard looks >= 0, bytes >= 0 else { stop(); return false }
        // Too big for any answer. Looking for a text in it could take long.
        guard size <= Limits.answerBytes else { isCut = true; return false }
        guard let isWanted = wanted(event, time - (since?.duration(to: .now) ?? .zero)) else { stop(); return false }
        guard isWanted else { return false }
        guard room.count > 0 else { stop(); return false }
        guard size <= room.bytes else { isCut = true; return false }
        self.room = (room.count - 1, room.bytes - size)
        return true
    }

    /// Adds events that were admitted.
    public mutating func add(_ found: [EventSnapshot]) { events += found }

    public mutating func add(unread calendarIds: [String]) { unread += calendarIds }

    public mutating func add(unreadable count: Int, in calendarId: String) { if count > 0 { unreadable[calendarId, default: 0] += count } }

    public mutating func add(unclear calendarId: String) { unclear[calendarId, default: 0] += 1 }

    public mutating func add(partial calendarId: String) { partial.append(calendarId) }

    /// The work on events starts here, or goes on after waiting for a server. Its time is limited too: a file, or a text to
    /// search for, can be made so that it takes long.
    public mutating func startWork() { since = .now }

    public mutating func pauseWork() {
        tick()
        since = nil
    }

    private mutating func tick() {
        guard let since else { return }
        let now = ContinuousClock.now
        spend(since.duration(to: now))
        self.since = now
    }

    mutating func spend(_ duration: Duration) {
        time -= duration
        if room != nil, time < .zero { stop() }
    }

    /// Reads a range that is too long for EventKit in parts of less than four years, each event once. After a century it
    /// stops and notes that, so that a series that ends in thousands of years does not take minutes.
    public mutating func inSteps(from: Date, to: Date, calendarIds: [String],
                                 _ read: (Date, Date, @escaping (EventSnapshot) -> Bool, inout EventReading) throws -> Void) rethrows {
        guard to.timeIntervalSince(from) > Double(Limits.readDays) * 86_400 else { return try read(from, to, { _ in true }, &self) }
        let step = 4 * 365 * 86_400.0
        var start = from
        for _ in 0..<25 where start < to && !isFull {
            let begin = start, end = min(start + step, to)
            try read(begin, end, { (begin == from || $0.start >= begin) && (end == to || $0.start < end) }, &self)
            start = end
        }
        if start < to { calendarIds.forEach { add(partial: $0) } }
    }

    /// Leaves out the rest.
    public mutating func stop() { (isCut, isFull) = (true, true) }
}
