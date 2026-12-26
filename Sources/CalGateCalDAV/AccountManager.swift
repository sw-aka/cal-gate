import CalGateCore
import Foundation

/// CalDAV accounts on this Mac: the list in the data folder, passwords in the credential store, calendars in `store`.
/// The human role reaches it through the router (`accounts.*`), from Settings on this Mac or on a second one;
/// agents have no path to it.
public final class CalDAVAccountManager: AccountManaging {
    public let store: CalDAVStore
    /// Called after the account list or its discovery results changed. Set it before the router serves requests.
    public var onChange: (() -> Void)?
    private let file: AccountFile
    private let credentials: CredentialStore
    private let transport: HTTPTransport
    private let lock = NSLock()
    /// Serialises adds and removes, so two at once cannot drop each other's account from the file.
    private let writeLock = NSLock()
    private var list: [CalDAVAccount]
    /// One discovery at a time; requests made while one waits to start are merged into it.
    private let refreshQueue = DispatchQueue(label: "cal-gate.caldav.refresh")
    private var refreshQueued = false

    public init(file: AccountFile, credentials: CredentialStore, transport: HTTPTransport = URLSessionTransport()) {
        self.file = file
        self.credentials = credentials
        self.transport = transport
        let loaded = file.load()
        list = loaded
        store = CalDAVStore(accounts: loaded, credentials: credentials, transport: transport)
    }

    public func accounts() -> [ServerAccount] {
        let current = lock.withLock { list }
        let errors = store.errors
        let counts = Dictionary(grouping: store.calendars(), by: { $0.backend ?? "" }).mapValues(\.count)
        return current.map {
            ServerAccount(id: $0.id, name: $0.name, url: $0.url.absoluteString, username: $0.username,
                          calendars: counts[CalDAVStore.prefix + $0.id] ?? 0, error: errors[$0.id])
        }
    }

    /// For an account that is already there (same URL and user name), a new password replaces the old one. Its ID stays,
    /// so calendar IDs, access levels and undo keep working.
    public func add(_ params: AccountAddParams) throws -> ServerAccount {
        var account = try Self.account(params)
        let names: [String]
        do {
            names = try CalDAVStore.test(account, password: params.password, transport: transport)
        } catch {
            throw Self.invalid(CalDAVStore.message(error))
        }
        guard !names.isEmpty else { throw Self.invalid("The account has no event calendars.") }
        try writeLock.withLock {
            let current = lock.withLock { list }
            if let existing = current.first(where: { $0.url == account.url && $0.username == account.username }) {
                guard credentials.password(for: existing.id) != params.password else { throw Self.invalid("This account is already added.") }
                do { try credentials.setPassword(params.password, for: existing.id) } catch { throw Self.invalid(CalDAVStore.message(error)) }
                account = existing
                store.setAccounts(current)
                return
            }
            do {
                try credentials.setPassword(params.password, for: account.id)
                try file.save(current + [account])
            } catch {
                credentials.removePassword(for: account.id)
                throw Self.invalid(CalDAVStore.message(error))
            }
            lock.withLock { list = current + [account] }
            store.setAccounts(current + [account])
        }
        onChange?()
        refresh()
        return ServerAccount(id: account.id, name: account.name, url: account.url.absoluteString, username: account.username,
                             calendars: 0)
    }

    public func remove(id: String) throws {
        try writeLock.withLock {
            let current = lock.withLock { list }
            guard current.contains(where: { $0.id == id }) else { throw StoreError.notFound("account \(id)") }
            let remaining = current.filter { $0.id != id }
            do { try file.save(remaining) } catch { throw Self.invalid(CalDAVStore.message(error)) }
            credentials.removePassword(for: id)
            lock.withLock { list = remaining }
            store.setAccounts(remaining)
        }
        store.onChange?()
        onChange?()
    }

    public func refresh() {
        let start: Bool = lock.withLock {
            if refreshQueued { return false }
            refreshQueued = true
            return true
        }
        guard start else { return }
        refreshQueue.async { [self] in
            lock.withLock { refreshQueued = false }
            let before = accounts()
            store.refresh()
            if accounts() != before { onChange?() }
        }
    }

    /// The account for the entered details. Plain http only for this Mac and the local network, because it sends the
    /// password unencrypted.
    static func account(_ p: AccountAddParams) throws -> CalDAVAccount {
        let trimmed = p.url.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: trimmed.contains("://") ? trimmed : "https://" + trimmed), let host = url.host, !host.isEmpty else {
            throw invalid("The server URL is not valid.")
        }
        // A password in the URL would be stored and shown with the account; it belongs in the password field.
        guard url.user == nil, url.password == nil else {
            throw invalid("Leave the user name and password out of the server URL; enter them in their own fields.")
        }
        guard url.scheme == "https" || (url.scheme == "http" && isLocal(host)) else {
            throw invalid("Use an https:// URL. Plain http is only allowed on this Mac or the local network, "
                + "because it sends the password unencrypted.")
        }
        let username = p.username.trimmingCharacters(in: .whitespaces)
        guard !username.isEmpty, !p.password.isEmpty else { throw invalid("Enter a user name and a password.") }
        let name = p.name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return CalDAVAccount(name: name.isEmpty ? host : name, url: url, username: username)
    }

    /// Loopback, `.local` names and private IPv4 addresses. A name that merely starts like one
    /// (`10.0.0.1.example.com`) is not local.
    public static func isLocal(_ host: String) -> Bool {
        if ["localhost", "127.0.0.1", "::1"].contains(host) || host.hasSuffix(".local") { return true }
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { f in f.allSatisfy(\.isASCII) && f.allSatisfy(\.isNumber) && f.count <= 3 ? Int(f) : nil }
        guard fields.count == 4, parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
    }

    private static func invalid(_ message: String) -> WireError { WireError(code: "invalid_account", message: message) }
}
