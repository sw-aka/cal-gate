import Foundation

/// A server account (CalDAV) as the human apps see it. Never carries the password.
public struct ServerAccount: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var url: String
    public var username: String
    /// Event calendars found on the last discovery.
    public var calendars: Int
    /// The last discovery error, nil when the server answered.
    public var error: String?

    public init(id: String, name: String, url: String, username: String, calendars: Int, error: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.username = username
        self.calendars = calendars
        self.error = error
    }
}

public struct AccountAddParams: Codable, Equatable {
    public var name: String
    public var url: String
    public var username: String
    public var password: String

    public init(name: String, url: String, username: String, password: String) {
        self.name = name
        self.url = url
        self.username = username
        self.password = password
    }

    /// The account these details already belong to, so that adding them only updates its password. The URL as the
    /// account keeps it: https unless it says otherwise.
    public func existing(in accounts: [ServerAccount]) -> ServerAccount? {
        let typed = url.trimmingCharacters(in: .whitespaces), user = username.trimmingCharacters(in: .whitespaces)
        let full = typed.contains("://") ? typed : "https://" + typed
        return accounts.first { $0.url == full && $0.username == user }
    }
}

/// Adds, updates and removes server accounts on the Mac that runs the engine. Reached only through the human role, so
/// Settings on this Mac and on a second one share one code path and agents have none.
public protocol AccountManaging: AnyObject {
    func accounts() -> [ServerAccount]
    /// Checks the account against its server, then saves it, or only the password when the account is there. Blocks on the network; throws `WireError` with a
    /// message for the person adding it.
    func add(_ params: AccountAddParams) throws -> ServerAccount
    func remove(id: String) throws
    /// Starts a discovery of every account in the background.
    func refresh()
}
