import Foundation

/// Bounds on what one agent request may contain and how many may wait, so an agent cannot flood the user or the disk.
enum Limits {
    static let operations = 100
    static let longText = 20_000
    static let shortText = 2_000
    static let requestBytes = 300_000
    static let pending = 50
    /// All waiting requests together. Each look at the waiting list reads them all.
    static let pendingBytes = 2_000_000
    /// Waits for the user on one connection. One more is answered at once with the request as it is.
    static let waits = 16
    /// Refused requests, and as many cancelled ones: an agent can make both without the user.
    static let finishedKept = 100

    /// The longest range of one read. EventKit answers for four years at most and drops the rest without a word.
    static let readDays = 1461
    static let answerEvents = 5_000
    static let answerBytes = 4_000_000
    /// What one event takes in an answer besides its texts, about.
    static let eventBytes = 500
    /// How many events one read looks at, and their size, also those that are not in the answer.
    static let readLooks = 20_000
    static let readBytes = 40_000_000
    /// The longest text to search for: it is compared with every place of every text.
    static let searchText = 200
    /// How long one read may work on events, and a search on reminders.
    static let readTime = Duration.seconds(5)

    /// How long the check of a request may read, and how long changes that need no approval may go on, before no other item
    /// is started.
    static let checkTime = Duration.seconds(10)
    /// The same for such changes while the user waits for something they clicked.
    static let shortTime = Duration.seconds(2)

    /// About how many bytes an event takes in an answer.
    static func size(_ e: EventSnapshot) -> Int {
        func bytes(_ text: String?) -> Int {
            let text = (text ?? "").utf8
            // Too long in any case.
            guard text.count <= answerBytes else { return text.count }
            // As JSON writes them.
            return text.reduce(0) { $0 + ($1 < 0x20 ? 6 : $1 == 0x22 || $1 == 0x5C || $1 == 0x2F ? 2 : 1) }
        }
        let texts = [e.id, e.seriesId, e.calendarId, e.title, e.timeZone, e.location, e.notes, e.url, e.organizer, e.color, e.status, e.privacy, e.recurrence?.pattern]
        return eventBytes + texts.reduce(0) { $0 + bytes($1) } + (e.tags ?? []).reduce(0) { $0 + bytes($1) + 3 }
            + e.attendees.reduce(0) { $0 + bytes($1.name) + bytes($1.email) + 100 } + e.alarms.count * 200
            + (e.recurrence?.daysOfWeek?.count ?? 0) * 4
    }

    /// The name an agent gives itself, cut to what a menu can show. One character can hold endless accents, so bytes count too.
    static func label(_ text: String) -> String {
        let cut = String(text.prefix(60))
        return cut.utf8.count <= 240 ? cut : String(cut.unicodeScalars.prefix(60))
    }

    /// Why a batch is too large to accept, or nil.
    static func problem(_ operations: [Operation]) -> String? {
        if operations.count > self.operations { return "at most \(self.operations) operations fit in one request" }
        for operation in operations {
            for (name, text, limit) in texts(operation) where text.unicodeScalars.count > limit {
                return "\(name) is longer than \(limit) characters"
            }
        }
        guard let size = try? JSONCoding.encoder.encode(operations).count, size <= requestBytes else {
            return "the request is larger than \(requestBytes / 1000) KB"
        }
        return nil
    }

    private static func texts(_ operation: Operation) -> [(String, String, Int)] {
        let all: [(String, String?, Int)]
        switch operation {
        case let .createEvent(f), let .editEvent(_, f, _):
            all = [("title", f.title, shortText), ("location", f.location, shortText), ("notes", f.notes, longText), ("url", f.url, shortText)]
        case let .createReminder(f), let .editReminder(_, f):
            all = [("title", f.title, shortText), ("notes", f.notes, longText), ("url", f.url, shortText)]
        default: all = []
        }
        return all.compactMap { name, text, limit in text.map { (name, $0, limit) } }
    }
}
