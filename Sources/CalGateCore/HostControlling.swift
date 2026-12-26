import Foundation

/// The state and set-up of the Mac whose calendars cal-gate serves. The same controls work on that Mac and from
/// another Mac over SSH.
public struct HostStatus: Codable, Equatable {
    public enum Access: String, Codable { case notAsked, allowed, denied }

    public var calendarsAccess: Access
    public var remindersAccess: Access
    /// A start-up or permission problem, shown as a banner; nil when all is well.
    public var problem: String?
    /// The only socket agents use; a sandbox has to allow connecting to it.
    public var agentSocket: String
    public var dataFolder: String
    public var setup: [SetupItem]
    /// Where all-day dates and times are meant: another Mac showing them must use this zone, not its own.
    public var timeZone: String?

    public init(calendarsAccess: Access, remindersAccess: Access, problem: String?, agentSocket: String, dataFolder: String,
                setup: [SetupItem], timeZone: String? = TimeZone.current.identifier) {
        self.calendarsAccess = calendarsAccess
        self.remindersAccess = remindersAccess
        self.problem = problem
        self.agentSocket = agentSocket
        self.dataFolder = dataFolder
        self.setup = setup
        self.timeZone = timeZone
    }
}

/// Reached only through the human role (`host.*`, `practice.*`); agents have no path to it.
public protocol HostControlling: AnyObject {
    func status() -> HostStatus
    /// Installs one file for agents and returns a message for the person. See `AgentSetup`.
    func install(_ item: SetupItem.Kind, replace: Bool) throws -> String
    func remove(_ item: SetupItem.Kind) throws -> String
    /// Runs the bundled command line tool, as an agent would, to ask for an event in the practice calendar.
    func sendPracticeRequest() throws
}
