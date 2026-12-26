import Foundation

/// Per calendar or reminder list access level, set by the user in the app.
public enum AccessLevel: String, Codable, CaseIterable {
    case hidden
    case readOnly
    case writeWithApproval
    case write
}

public enum ItemKind: String, Codable {
    case event
    case reminder
}

public struct CalendarInfo: Codable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var account: String
    public var colorHex: String
    public var kind: ItemKind
    /// False for subscribed, Holidays, Birthdays and read-only shared calendars.
    public var modifiable: Bool
    /// The store behind the calendar: nil for EventKit, `caldav:<account id>` for a CalDAV account.
    /// Events move only between calendars of the same backend.
    public var backend: String?

    /// CalDAV calendars keep the whole iCalendar object, so they take tags, status, privacy, priority and color.
    public var extendedFields: Bool { backend != nil }

    public init(id: String, title: String, account: String, colorHex: String, kind: ItemKind, modifiable: Bool, backend: String? = nil) {
        self.id = id
        self.title = title
        self.account = account
        self.colorHex = colorHex
        self.kind = kind
        self.modifiable = modifiable
        self.backend = backend
    }
}

public struct Alarm: Codable, Equatable {
    public var relativeSeconds: Double?
    public var absolute: Date?
    /// Set when the alert is for arriving at or leaving a place. Only read from a calendar; it cannot be written.
    public var place: String?
    /// True when `relativeSeconds` counts from the end of the event. Only read from a CalDAV calendar, so that undo restores it.
    public var fromEnd: Bool?

    public init(relativeSeconds: Double? = nil, absolute: Date? = nil, place: String? = nil, fromEnd: Bool? = nil) {
        self.relativeSeconds = relativeSeconds
        self.absolute = absolute
        self.place = place
        self.fromEnd = fromEnd
    }
}

public struct Recurrence: Codable, Equatable {
    /// One of: daily, weekly, monthly, yearly.
    public var frequency: String
    public var interval: Int
    public var end: Date?
    public var count: Int?
    public var daysOfWeek: [Int]?
    /// What the fields above cannot say, as iCalendar rule parts, for example `BYDAY=2TU` for the second Tuesday.
    /// Set only when read from a calendar, so that undo restores the exact rule. Agents cannot write it.
    public var pattern: String?

    public init(frequency: String, interval: Int = 1, end: Date? = nil, count: Int? = nil, daysOfWeek: [Int]? = nil, pattern: String? = nil) {
        self.pattern = pattern
        self.frequency = frequency
        self.interval = interval
        self.end = end
        self.count = count
        self.daysOfWeek = daysOfWeek
    }
}

public struct Attendee: Codable, Equatable {
    public var name: String?
    public var email: String?
    public var status: String
    public var isCurrentUser: Bool

    public init(name: String? = nil, email: String? = nil, status: String, isCurrentUser: Bool = false) {
        self.name = name
        self.email = email
        self.status = status
        self.isCurrentUser = isCurrentUser
    }
}

public struct EventSnapshot: Codable, Equatable {
    /// Occurrence ID: `<eventIdentifier>@<original start epoch seconds>` for recurring events.
    public var id: String
    public var seriesId: String
    public var calendarId: String
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var timeZone: String?
    public var location: String?
    public var notes: String?
    public var url: String?
    public var alarms: [Alarm]
    public var availability: String?
    public var recurrence: Recurrence?
    public var attendees: [Attendee]
    public var organizer: String?
    /// Whether the user is the organizer. Nil without an organizer, or when that is not known.
    public var organizerIsCurrentUser: Bool?
    public var isRecurring: Bool
    public var lastModified: Date?
    /// iCalendar CATEGORIES. Extended fields are only set on CalDAV calendars; nil elsewhere.
    public var tags: [String]?
    /// confirmed, tentative or cancelled (iCalendar STATUS).
    public var status: String?
    /// public, private or confidential (iCalendar CLASS).
    public var privacy: String?
    /// 1 (highest) to 9 (lowest); nil or 0 means none.
    public var priority: Int?
    /// RFC 7986 COLOR: `#RRGGBB` or a CSS color name.
    public var color: String?

    /// CalDAV: someone else is invited to another part of the same series. The server keeps a series as one, so a change
    /// to one occurrence can write to them too.
    public var seriesHasOtherPeople: Bool?

    /// True when anyone other than the user is invited or is the organizer (an organizer cal-gate cannot tell from the
    /// user counts as someone else). Such events always need approval to change.
    public var hasOtherAttendees: Bool {
        seriesHasOtherPeople == true || attendees.contains { !$0.isCurrentUser } || (organizer != nil && organizerIsCurrentUser != true)
    }

    public init(
        id: String,
        seriesId: String,
        calendarId: String,
        title: String,
        start: Date,
        end: Date,
        allDay: Bool = false,
        timeZone: String? = nil,
        location: String? = nil,
        notes: String? = nil,
        url: String? = nil,
        alarms: [Alarm] = [],
        availability: String? = nil,
        recurrence: Recurrence? = nil,
        attendees: [Attendee] = [],
        organizer: String? = nil,
        organizerIsCurrentUser: Bool? = nil,
        isRecurring: Bool = false,
        lastModified: Date? = nil,
        tags: [String]? = nil,
        status: String? = nil,
        privacy: String? = nil,
        priority: Int? = nil,
        color: String? = nil
    ) {
        self.id = id
        self.seriesId = seriesId
        self.calendarId = calendarId
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.timeZone = timeZone
        self.location = location
        self.notes = notes
        self.url = url
        self.alarms = alarms
        self.availability = availability
        self.recurrence = recurrence
        self.attendees = attendees
        self.organizer = organizer
        self.organizerIsCurrentUser = organizerIsCurrentUser
        self.isRecurring = isRecurring
        self.lastModified = lastModified
        self.tags = tags
        self.status = status
        self.privacy = privacy
        self.priority = priority
        self.color = color
    }

    /// Applies the extended fields of an edit: an empty list, empty string or priority 0 clears.
    public mutating func applyExtended(_ fields: EventFields) {
        if let v = fields.tags { tags = v.isEmpty ? nil : v }
        if let v = fields.status { status = v.isEmpty ? nil : v }
        if let v = fields.privacy { privacy = v.isEmpty ? nil : v }
        if let v = fields.priority { priority = v == 0 ? nil : v }
        if let v = fields.color { color = v.isEmpty ? nil : v }
    }
}

public struct DateComponentsValue: Codable, Equatable {
    public var date: Date
    public var allDay: Bool

    public init(date: Date, allDay: Bool) {
        self.date = date
        self.allDay = allDay
    }
}

public struct ReminderSnapshot: Codable, Equatable {
    public var id: String
    public var calendarId: String
    public var title: String
    public var notes: String?
    public var url: String?
    public var start: DateComponentsValue?
    public var due: DateComponentsValue?
    public var priority: Int
    public var completed: Bool
    public var completionDate: Date?
    public var alarms: [Alarm]
    public var recurrence: Recurrence?
    public var lastModified: Date?

    public init(
        id: String,
        calendarId: String,
        title: String,
        notes: String? = nil,
        url: String? = nil,
        start: DateComponentsValue? = nil,
        due: DateComponentsValue? = nil,
        priority: Int = 0,
        completed: Bool = false,
        completionDate: Date? = nil,
        alarms: [Alarm] = [],
        recurrence: Recurrence? = nil,
        lastModified: Date? = nil
    ) {
        self.id = id
        self.calendarId = calendarId
        self.title = title
        self.notes = notes
        self.url = url
        self.start = start
        self.due = due
        self.priority = priority
        self.completed = completed
        self.completionDate = completionDate
        self.alarms = alarms
        self.recurrence = recurrence
        self.lastModified = lastModified
    }
}
