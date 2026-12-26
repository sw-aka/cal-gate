import CryptoKit
import Foundation

/// One file cal-gate can install for agents, and what is at its path now.
public struct SetupItem: Codable, Equatable, Identifiable {
    public enum Kind: String, Codable, CaseIterable { case cli, claude, codex }
    public enum State: String, Codable {
        case notInstalled
        case installed
        /// Installed by cal-gate and unchanged since, but this app has a newer copy.
        case outdated
        /// Installed by cal-gate, then changed by someone else.
        case changed
        /// Something cal-gate did not install.
        case foreign
        /// The skill folder, or a folder above it, is a link managed elsewhere. cal-gate leaves it alone.
        case linked
    }

    public var id: Kind
    public var path: String
    public var state: State

    public init(id: Kind, path: String, state: State) {
        self.id = id
        self.path = path
        self.state = state
    }
}

/// Installs the command line tool and the agent skill, only when asked, and takes them away again.
///
/// Every install is one file. A manifest records its hash, so cal-gate only updates or removes files that are still
/// exactly what it wrote. A file that was there before is kept as a backup and put back on removal.
public final class AgentSetup {
    public struct Failure: LocalizedError, Equatable {
        public var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct Entry: Codable {
        var sha256: String
        var backup: String?
    }

    private let home: URL
    private let folder: URL
    private let sources: [SetupItem.Kind: URL]
    private let fm: FileManager
    private let lock = NSRecursiveLock()

    /// `cli` and `skill` are the copies inside the app; nil when the bundle lacks them.
    public init(home: URL, dataDirectory: URL, cli: URL?, skill: URL?, fileManager: FileManager = .default) {
        fm = fileManager
        self.home = home
        folder = dataDirectory.appendingPathComponent("agent-setup", isDirectory: true)
        var sources: [SetupItem.Kind: URL] = [:]
        sources[.cli] = cli
        sources[.claude] = skill
        sources[.codex] = skill
        self.sources = sources
    }

    public func target(_ kind: SetupItem.Kind) -> URL {
        switch kind {
        case .cli: return home.appendingPathComponent(".local/bin/cal-gate")
        case .claude: return home.appendingPathComponent(".claude/skills/cal-gate/SKILL.md")
        case .codex: return home.appendingPathComponent(".agents/skills/cal-gate/SKILL.md")
        }
    }

    public func items() -> [SetupItem] {
        lock.withLock { SetupItem.Kind.allCases.map { SetupItem(id: $0, path: target($0).path, state: state($0)) } }
    }

    /// Writes the file. When something else is at the path it fails, unless `replace` is true; the old file is then
    /// kept and comes back on `remove`.
    public func install(_ kind: SetupItem.Kind, replace: Bool = false) throws -> String {
        try lock.withLock {
            guard let source = sources[kind], let data = try? Data(contentsOf: source) else {
                throw Failure("This copy of cal-gate does not contain the file to install.")
            }
            let target = target(kind)
            let before = load()
            var entries = before
            var backup: URL?
            switch state(kind) {
            case .linked:
                throw Failure("\(target.deletingLastPathComponent().path) is reached through a link, so cal-gate left it alone. Install the skill where the link points instead.")
            case .foreign, .changed:
                guard replace else { throw Failure("There is already a different file at \(target.path).") }
                backup = folder.appendingPathComponent("\(kind.rawValue)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).backup")
            case .notInstalled, .installed, .outdated:
                break
            }
            // The newest replaced file comes back on remove; earlier ones stay in the data folder.
            entries[kind.rawValue] = Entry(sha256: Self.hash(data), backup: backup?.lastPathComponent ?? entries[kind.rawValue]?.backup)
            var moved = false
            do {
                // The record comes first: after a crash at any point it names the user's file.
                try save(entries)
                if let backup {
                    try fm.moveItem(at: target, to: backup)
                    moved = true
                }
                try write(data, to: target, executable: kind == .cli)
            } catch {
                // When the file cannot go back, the record keeps naming the backup.
                if !moved || backup.map({ (try? fm.moveItem(at: $0, to: target)) != nil }) == true { try? save(before) }
                throw error
            }
            return "Installed \(target.path)."
        }
    }

    /// Deletes a file cal-gate installed and puts back what was there before. A file changed since is left alone.
    public func remove(_ kind: SetupItem.Kind) throws -> String {
        try lock.withLock {
            let target = target(kind)
            var entries = load()
            switch state(kind) {
            case .notInstalled where entries[kind.rawValue]?.backup == nil:
                entries[kind.rawValue] = nil
                try save(entries)
                return "\(target.path) is not installed."
            case .foreign, .linked:
                throw Failure("cal-gate did not install \(target.path), so it left it alone.")
            case .changed:
                throw Failure("\(target.path) was changed after cal-gate installed it, so cal-gate left it alone. Delete it yourself if you do not need it.")
            case .installed, .outdated:
                guard entries[kind.rawValue] != nil else {
                    throw Failure("cal-gate has no record of installing \(target.path), so it left it alone. Delete it yourself if you do not need it.")
                }
                try fm.removeItem(at: target)
            case .notInstalled:
                break // An interrupted install, or a deleted file: the earlier file is still in the data folder.
            }
            var message = "Removed \(target.path)."
            if let name = entries[kind.rawValue]?.backup {
                let backup = folder.appendingPathComponent((name as NSString).lastPathComponent)
                if exists(backup) {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: backup, to: target)
                    message = "Removed cal-gate's file and put back the earlier \(target.path)."
                } else {
                    message = "Removed \(target.path). The earlier file is no longer in \(folder.path), so it could not be put back."
                }
            } else if kind != .cli {
                removeIfEmpty(target.deletingLastPathComponent())
            }
            entries[kind.rawValue] = nil
            try save(entries)
            return message
        }
    }

    /// Brings files cal-gate installed up to date after the app itself was updated. Never installs anything new and
    /// never touches a file that was changed.
    public func updateInstalled() {
        for item in items() where item.state == .outdated { _ = try? install(item.id) }
    }

    // MARK: Helpers

    private func state(_ kind: SetupItem.Kind) -> SetupItem.State {
        let target = target(kind)
        if kind != .cli, throughLink(target) { return .linked }
        guard exists(target) else { return .notInstalled }
        let entry = load()[kind.rawValue]
        guard !isLink(target), let data = try? Data(contentsOf: target) else { return entry == nil ? .foreign : .changed }
        let current = Self.hash(data)
        let bundled = sources[kind].flatMap { try? Data(contentsOf: $0) }.map(Self.hash)
        if current == bundled { return .installed }
        guard let entry else { return .foreign }
        return entry.sha256 == current ? .outdated : .changed
    }

    private func isLink(_ url: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil }

    /// True also for a link that leads nowhere.
    private func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) || isLink(url) }

    /// Whether a folder between the home folder and the file is a link. The two skill folders can then be the same one.
    private func throughLink(_ target: URL) -> Bool {
        var folder = target.deletingLastPathComponent()
        while folder.path.count > home.path.count {
            if isLink(folder) { return true }
            folder.deleteLastPathComponent()
        }
        return false
    }

    private func write(_ data: Data, to target: URL, executable: Bool) throws {
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".cal-gate-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: executable ? 0o755 : 0o644]) else {
            throw Failure("Could not write in \(parent.path).")
        }
        // rename() replaces the name itself, so a link placed at the target is never written through.
        guard rename(temporary.path, target.path) == 0 else {
            throw Failure("Could not write \(target.path): \(String(cString: strerror(errno)))")
        }
    }

    private func removeIfEmpty(_ directory: URL) {
        let left = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? ["?"]
        if left.allSatisfy({ $0 == ".DS_Store" }) { try? fm.removeItem(at: directory) }
    }

    private var manifest: URL { folder.appendingPathComponent("installed.json") }

    private func makePrivateFolder() throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func load() -> [String: Entry] {
        (try? Data(contentsOf: manifest)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    private func save(_ entries: [String: Entry]) throws {
        try makePrivateFolder()
        try JSONEncoder().encode(entries).write(to: manifest, options: .atomic)
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
