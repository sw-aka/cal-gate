import CalGateCore
import Foundation
import Security

/// A CalDAV account. The password is not part of it: it lives in a `CredentialStore`.
public struct CalDAVAccount: Codable, Equatable, Identifiable {
    /// Short random ID used in calendar IDs (`caldav:<id>:...`).
    public var id: String
    public var name: String
    public var url: URL
    public var username: String

    public init(id: String = CalDAVAccount.newId(), name: String, url: URL, username: String) {
        self.id = id
        self.name = name
        self.url = url
        self.username = username
    }

    public static func newId() -> String {
        String((0..<6).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
    }
}

public protocol CredentialStore: AnyObject {
    func password(for accountId: String) -> String?
    func setPassword(_ password: String, for accountId: String) throws
    func removePassword(for accountId: String)
}

public final class MemoryCredentialStore: CredentialStore {
    private var passwords: [String: String] = [:]
    public init() {}
    public func password(for accountId: String) -> String? { passwords[accountId] }
    public func setPassword(_ password: String, for accountId: String) throws { passwords[accountId] = password }
    public func removePassword(for accountId: String) { passwords[accountId] = nil }
}

/// Passwords as files (mode 0600) in a 0700 folder of the data directory, like the human socket token.
/// A sandboxed agent must never be granted the data directory. Not the Keychain: cal-gate is signed without an Apple Team ID,
/// so macOS ties Keychain items to the exact binary and every update would block launch on an access prompt.
public final class FileCredentialStore: CredentialStore {
    private let directory: URL

    public init(directory: URL) { self.directory = directory }

    private func file(_ accountId: String) -> URL {
        directory.appendingPathComponent(accountId.filter { $0.isLetter || $0.isNumber })
    }

    public func password(for accountId: String) -> String? {
        (try? Data(contentsOf: file(accountId))).flatMap { String(data: $0, encoding: .utf8) }
    }

    public func setPassword(_ password: String, for accountId: String) throws {
        guard accountId.contains(where: { $0.isLetter || $0.isNumber }) else { throw StoreError.invalid("account ID needs letters or digits") }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let url = file(accountId)
            // Written beside the old one and then put in its place, so a failure leaves the old password.
            let new = url.appendingPathExtension("new")
            try? fm.removeItem(at: new)
            guard fm.createFile(atPath: new.path, contents: Data(password.utf8), attributes: [.posixPermissions: 0o600]),
                  rename(new.path, url.path) == 0 else {
                try? fm.removeItem(at: new)
                throw StoreError.backend("could not write \(url.path)")
            }
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.backend("could not save the password: \(error.localizedDescription)")
        }
    }

    public func removePassword(for accountId: String) {
        guard accountId.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        try? FileManager.default.removeItem(at: file(accountId))
    }
}

/// Passwords in the login Keychain as generic passwords: service `cal-gate CalDAV`, account = account ID.
/// Not used by the app (see `FileCredentialStore`); kept for builds signed with a Team ID.
public final class KeychainCredentialStore: CredentialStore {
    private let service: String

    public init(service: String = "cal-gate CalDAV") { self.service = service }

    private func query(_ accountId: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: accountId]
    }

    public func password(for accountId: String) -> String? {
        var q = query(accountId)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setPassword(_ password: String, for accountId: String) throws {
        let data = Data(password.utf8)
        let status = SecItemUpdate(query(accountId) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(accountId)
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "cal-gate CalDAV account \(accountId)"
            let added = SecItemAdd(add as CFDictionary, nil)
            guard added == errSecSuccess else { throw StoreError.backend("could not save the password in the Keychain (\(added))") }
        } else if status != errSecSuccess {
            throw StoreError.backend("could not save the password in the Keychain (\(status))")
        }
    }

    public func removePassword(for accountId: String) { SecItemDelete(query(accountId) as CFDictionary) }
}

/// The account list, as JSON in the data folder (mode 0600). Never holds passwords.
public final class AccountFile {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> [CalDAVAccount] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CalDAVAccount].self, from: data)) ?? []
    }

    public func save(_ accounts: [CalDAVAccount]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // `load` gave an empty list for a file it could not read; saving that would lose the accounts.
        let missing: Bool
        do { _ = try FileManager.default.attributesOfItem(atPath: url.path); missing = false } catch CocoaError.fileReadNoSuchFile { missing = true }
        if !missing, (try? JSONDecoder().decode([CalDAVAccount].self, from: Data(contentsOf: url))) == nil {
            throw StoreError.backend("the account list \(url.path) cannot be read, so it was left as it is")
        }
        try encoder.encode(accounts).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
