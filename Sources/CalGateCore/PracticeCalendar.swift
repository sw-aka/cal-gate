import Foundation

/// The in-memory calendar used to try cal-gate safely. See `Engine.setPractice`.
public enum PracticeCalendar {
    /// Every practice calendar and item ID starts with this, so `CompositeStore` can route it.
    public static let prefix = "practice:"
    public static let id = prefix + "calendar"
    static let info = CalendarInfo(id: id, title: "Practice", account: "cal-gate (in memory)", colorHex: "#7A5CFF",
                                   kind: .event, modifiable: true)

    public static func makeStore() -> MemoryStore { MemoryStore(calendars: [], idPrefix: prefix) }
}
