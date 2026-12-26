import Foundation

/// Locations shared by the app, the CLI and the bridge.
public enum Paths {
    public static var dataDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/cal-gate", isDirectory: true)
    }
    public static var agentSocket: String { dataDirectory.appendingPathComponent("agent/agent.sock").path }
    public static var humanSocket: String { dataDirectory.appendingPathComponent("human/human.sock").path }
    /// Only exists while control from another Mac is allowed. Shared secret the human socket requires (32 random bytes, hex). Mode 0600 in a 0700 directory.
    public static var humanToken: String { dataDirectory.appendingPathComponent("human/token").path }
    public static var database: String { dataDirectory.appendingPathComponent("cal-gate.sqlite").path }
}
