import Foundation

/// How often a calendar database said that something in it changed. It says so on any thread.
public final class ChangeCount {
    private let lock = NSLock()
    private var count = 0

    public init() {}

    public var now: Int { lock.withLock { count } }
    public func add() { lock.withLock { count += 1 } }
}

/// A write for a database that cannot save "only if unchanged" (EventKit): it is made only when no change was reported since
/// the check before it began. Otherwise all is dropped, and check and write begin again. The database does not say what
/// changed, and it reports cal-gate's own last write late, so a report alone must not end in a refusal.
///
/// macOS reports a change about a second late, so a report is only the second net. The first is that the attempt reads
/// everything anew, and last what most likely changes (`SeriesSteps`).
///
/// What is left: a change that is made after its item was read, and not reported yet when the save begins.
public struct UnchangedWrite {
    static let refusal = StoreError.backend("this Mac's calendars kept changing just now, so nothing was changed; try again in a moment")
    /// Always this many attempts, also when each takes long: the first can meet the late report of cal-gate's own last write.
    static let leastAttempts = 2
    static let mostAttempts = 10
    /// After this time no attempt begins, except the least ones. The engine does nothing else meanwhile.
    static let longest: TimeInterval = 10
    /// Before another attempt: until nothing was reported for `quiet`, but at most `longestWait`.
    static let quiet: TimeInterval = 0.1
    static let longestWait: TimeInterval = 1
    private static let step: TimeInterval = 0.02

    private struct Disturbed: Error {}

    private let changes: () -> Int
    private let discard: () -> Void
    private let uptime: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void

    /// `discard` drops everything that was read or assigned and not saved.
    public init(changes: @escaping () -> Int, discard: @escaping () -> Void, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        (self.changes, self.discard, self.uptime, self.sleep) = (changes, discard, uptime, sleep)
    }

    /// `attempt` checks, assigns, calls `ifUnchanged` and saves at once. `ifUnchanged` throws when the save must not be made;
    /// let that error through. Any other error ends it.
    public func run<T>(_ attempt: (_ ifUnchanged: () throws -> Void) throws -> T) throws -> T {
        let start = uptime()
        var attempts = 0
        while true {
            attempts += 1
            let before = changes()
            do {
                return try attempt { if changes() != before { throw Disturbed() } }
            } catch {
                discard()
                guard error is Disturbed else { throw error }
            }
            guard attempts < Self.leastAttempts || (attempts < Self.mostAttempts && uptime() - start < Self.longest) else { throw Self.refusal }
            waitForQuiet()
        }
    }

    private func waitForQuiet() {
        var seen = changes(), quiet = 0.0, waited = 0.0
        while quiet < Self.quiet, waited < Self.longestWait {
            sleep(Self.step)
            waited += Self.step
            let now = changes()
            quiet = now == seen ? quiet + Self.step : 0
            seen = now
        }
    }
}

/// The parts in which a long time is searched.
public enum SeriesSteps {
    /// Where each part begins: the ones furthest from `near` first and the one with `near` last.
    public static func starts(from: Date, to: Date, step: TimeInterval, near: Date) -> [Date] {
        stride(from: from.timeIntervalSinceReferenceDate, to: to.timeIntervalSinceReferenceDate, by: step).map(Date.init(timeIntervalSinceReferenceDate:))
            .sorted { abs($0.addingTimeInterval(step / 2).timeIntervalSince(near)) > abs($1.addingTimeInterval(step / 2).timeIntervalSince(near)) }
    }
}
