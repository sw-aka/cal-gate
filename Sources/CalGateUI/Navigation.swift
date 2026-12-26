import AppKit
import CalGateCore
import Combine

public enum GateTab: Hashable { case setup, pending, history, log, calendars, settings }

extension GateTab {
    var title: String {
        switch self {
        case .setup: return "Get started"
        case .pending: return "Waiting"
        case .history: return "History"
        case .log: return "Change log"
        case .calendars: return "Calendars & Lists"
        case .settings: return "Settings"
        }
    }
}

/// Window navigation shared by the menu bar, notifications and the window itself.
@MainActor
public final class Navigation: ObservableObject {
    @Published public var tab: GateTab = .pending
    @Published public var request: String?
    /// The request that VoiceOver should go to when it appears, because its button was in the view before it.
    var takesFocus: String?
    /// False after the window was closed. Its views live on, and must not ask anything then.
    @Published var windowOpen = true
    /// True while the window is in the Dock or the app is hidden. A new question would bring the window back.
    @Published private(set) var away = false
    var onScreen: Bool { windowOpen && !away }
    /// The selected entry of the change log.
    @Published var logEntry: String?
    /// What the user did with waiting requests so far, by request ID. Kept here, so another tab or request, or a short
    /// loss of the connection, does not lose it.
    @Published private var reviews: [String: Review] = [:]
    public init() {}

    /// The window is being shown. macOS does not say so for one that was closed while in the Dock.
    func opened() {
        windowOpen = true
        away = false
    }

    /// Keeps `away` as it is for `window`.
    func watch(_ window: NSWindow) -> AnyCancellable {
        let center = NotificationCenter.default
        // Before the window goes, so that nothing is asked while it does.
        let leaves = center.publisher(for: NSWindow.willMiniaturizeNotification, object: window).map { _ in true }
        let changes = Publishers.MergeMany([center.publisher(for: NSWindow.didMiniaturizeNotification, object: window),
                                            center.publisher(for: NSWindow.didDeminiaturizeNotification, object: window),
                                            center.publisher(for: NSApplication.didHideNotification), center.publisher(for: NSApplication.didUnhideNotification)])
            .map { [weak window] _ in window?.isMiniaturized == true || NSApplication.shared.isHidden }
        return leaves.merge(with: changes).sink { [weak self] in self?.away = $0 }
    }

    /// Selects the first waiting request when nothing is selected.
    func selectFirst(of waiting: [RequestRecord]) {
        if request == nil { request = waiting.first?.id }
    }

    func showNext(_ next: RequestRecord) {
        takesFocus = next.id
        request = next.id
    }

    func review(_ request: RequestRecord) -> Review { (reviews[request.id] ?? Review(request)).current(for: request) }

    func update(_ request: RequestRecord, _ change: (inout Review) -> Void) {
        var review = review(request)
        change(&review)
        if reviews[request.id] != review { reviews[request.id] = review }
    }

    /// The user changed something about this request, so approving it as the agent asked is not what they want.
    func isEdited(_ request: RequestRecord) -> Bool {
        let review = review(request)
        return review.edited || review.changed
    }

    /// Forgets requests that were decided. Call only with a list that was really read.
    func keepReviews(of waiting: [RequestRecord]) {
        let ids = Set(waiting.map(\.id))
        if reviews.keys.contains(where: { !ids.contains($0) }) { reviews = reviews.filter { ids.contains($0.key) } }
    }
}

/// One waiting request as the user is about to decide it.
struct Review: Equatable {
    var operations: [Operation]
    var included: [Bool]
    var denyReason = ""
    /// Something was different from what was on screen, so nothing was applied.
    private(set) var changed = false
    /// The user's edits were made for something that is no longer there, and were dropped.
    private(set) var dropped = false
    /// Approve stays off for a moment after a change, so a second click cannot approve the new version unread.
    private(set) var settling = false
    /// Counts the changes, so that each one starts that moment again.
    private(set) var round = 0
    /// The items as they were on screen when approving was refused, until they are compared with how they are now.
    private var refused: [Int: ItemSnapshot]?
    private var asked: [Operation]
    private var timeZone: String?
    private var reasons: [String]

    init(_ request: RequestRecord) {
        asked = request.operations
        operations = asked
        included = Array(repeating: true, count: asked.count)
        timeZone = request.timeZone
        reasons = request.reasons
    }

    var edited: Bool { operations != asked }

    /// Back to what the agent asked for.
    mutating func reset() {
        operations = asked
        included = Array(repeating: true, count: asked.count)
    }

    /// In another zone the same moments are other days or hours, so earlier edits no longer say what they said. The
    /// request itself changes only when its item did and cal-gate completed it again.
    fileprivate func current(for request: RequestRecord) -> Review {
        guard timeZone != request.timeZone || asked != request.operations || reasons != request.reasons else { return self }
        var new = self
        new.reasons = request.reasons
        guard timeZone != request.timeZone || asked != request.operations else {
            // Something more to look at, such as other dates of the series. The edits still say what they said.
            new.changed = true
            new.settle()
            return new
        }
        new.startOver()
        new.refused = nil
        new.asked = request.operations
        new.timeZone = request.timeZone
        new.reset()
        return new
    }

    /// cal-gate applied nothing because an item was not as shown.
    mutating func refuse(shown: [Int: ItemSnapshot]) {
        changed = true
        dropped = false
        settle()
        refused = shown
    }

    /// Drops the edits when the items really are different from those the user saw when making them.
    mutating func compare(with now: [Int: ItemSnapshot]) {
        guard let refused else { return }
        self.refused = nil
        if refused.contains(where: { Self.content($1) != now[$0].map(Self.content) }) { startOver() }
    }

    private mutating func startOver() {
        dropped = edited || included.contains(false)
        reset()
        changed = true
        settle()
    }

    private mutating func settle() {
        settling = true
        round += 1
    }

    /// The version of `round` was on screen long enough. Another one can have come since.
    mutating func settled(_ round: Int) { if round == self.round { settling = false } }

    private static func content(_ item: ItemSnapshot) -> ItemSnapshot {
        switch item {
        case .event(var event): event.lastModified = nil; return .event(event)
        case .reminder(var reminder): reminder.lastModified = nil; return .reminder(reminder)
        }
    }
}
