import AppKit
@preconcurrency import CalGateCore
import CalGateUI
import SwiftUI

// Controlling the cal-gate on another Mac over SSH. This Mac then runs no engine, opens no sockets and asks for no
// calendar access.

/// Line transport over `ssh host cal-gate-human-bridge`. The bridge relays to the other Mac's human socket.
final class SSHTransport: LineTransport {
    var onLine: ((String) -> Void)?
    var onClose: (() -> Void)?
    private let process = Process()
    private let input = Pipe()
    private var buffer = LineBuffer()
    private let lock = NSLock()
    private(set) var lastError = ""

    init(settings: ConnectionSettings) throws {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = try settings.sshArguments()
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in self?.receive(h.availableData) }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let text = String(decoding: h.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { self?.lock.withLock { self?.lastError = String(text.suffix(500)) } }
        }
        process.terminationHandler = { [weak self] _ in
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            self?.onClose?()
        }
    }

    /// Call after setting `onLine` and `onClose`: ssh can fail at once.
    func start() throws { try process.run() }

    func send(_ line: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
    }

    private func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        let lines = lock.withLock { buffer.add(data) }
        lines.forEach { onLine?(String(decoding: $0, as: UTF8.self)) }
        guard lock.withLock({ buffer.rest.count > 64 * 1024 * 1024 }) else { return }
        lock.withLock {
            buffer = LineBuffer()
            lastError = "the other Mac sent more than 64 MB at once; keep the change log for fewer days there"
        }
        stop()
    }

    func stop() {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in if process.isRunning { kill(pid, SIGKILL) } }
    }
}

struct ConnectionSettings: Equatable {
    var host = UserDefaults.standard.string(forKey: "host") ?? ""
    var bridge = UserDefaults.standard.string(forKey: "bridge") ?? ""
    var sshConfig = UserDefaults.standard.string(forKey: "sshConfig") ?? ""

    func save() {
        let d = UserDefaults.standard
        d.set(host, forKey: "host"); d.set(bridge, forKey: "bridge"); d.set(sshConfig, forKey: "sshConfig")
    }

    struct Invalid: LocalizedError { var errorDescription: String? }

    /// Batch mode only: host keys and logins are set up in Terminal first. No agent, X11 or port forwarding,
    /// and no shared control master, so this connection cannot reuse or open anything else.
    func sshArguments() throws -> [String] {
        let host = host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, !host.hasPrefix("-"), host.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw Invalid(errorDescription: "Enter the other Mac's SSH host name in Settings.")
        }
        var args = ["-T", "-o", "BatchMode=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
                    "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
                    "-o", "ConnectTimeout=10"]
        let config = sshConfig.trimmingCharacters(in: .whitespaces)
        if !config.isEmpty {
            guard config.hasPrefix("/") else { throw Invalid(errorDescription: "The SSH config path must be absolute.") }
            args += ["-F", config]
        }
        return args + ["--", host, remoteCommand()]
    }

    /// The command for the remote shell. Without a path it looks in both Applications folders. In a path, `~/`
    /// becomes `$HOME/` and everything else is quoted literally.
    func remoteCommand() -> String {
        var path = bridge.trimmingCharacters(in: .whitespaces)
        if path.isEmpty {
            let inside = "cal-gate.app/Contents/MacOS/cal-gate-human-bridge"
            return "/bin/sh -c 'for d in /Applications \"$HOME/Applications\"; do [ -x \"$d/\(inside)\" ] && exec \"$d/\(inside)\"; done; "
                + "echo \"cal-gate is not in an Applications folder on that Mac\" >&2; exit 127'"
        }
        var prefix = ""
        if path.hasPrefix("~/") { prefix = "$HOME/"; path.removeFirst(2) }
        let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`")
        return "\"\(prefix)\(escaped)\""
    }
}

/// Keeps one SSH connection alive and attaches it to the model, reconnecting with backoff up to 30 seconds.
@MainActor
final class PeerLink: ObservableObject {
    @Published var state = "Not connected"
    @Published var settings = ConnectionSettings()
    @Published private(set) var wanted = false
    let model: GateModel
    private var transport: SSHTransport?
    private var api: RemoteHumanAPI?
    private var backoff: TimeInterval = 1
    private var retry: DispatchWorkItem?
    private var generation = 0

    init(model: GateModel) { self.model = model }

    func connect() {
        wanted = true
        backoff = 1
        open()
    }

    func disconnect() {
        wanted = false
        close()
        state = "Not connected"
    }

    private func close() {
        generation += 1
        retry?.cancel()
        transport?.onClose = nil
        transport?.stop()
        transport = nil
        api = nil
        model.attach(nil)
    }

    private func open() {
        close()
        let gen = generation
        state = "Connecting to \(settings.host)…"
        do {
            let t = try SSHTransport(settings: settings)
            let a = RemoteHumanAPI(transport: t)
            transport = t
            api = a
            let previousClose = t.onClose
            t.onClose = { [weak self] in
                previousClose?()
                Task { @MainActor in self?.lost(gen, reason: t.lastError) }
            }
            try t.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, gen == self.generation, !self.model.connected else { return }
                self.lost(gen, reason: "no answer from cal-gate on \(self.settings.host) within 20 s; check that it is running and allows control from another Mac")
            }
            a.call("ping", .object([:])) { [weak self] result in
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success:
                        self.backoff = 1
                        self.state = "Connected to \(self.settings.host)"
                        self.model.attach(a)
                    case .failure(let e):
                        self.lost(gen, reason: e.message)
                    }
                }
            }
        } catch {
            state = error.localizedDescription
            wanted = false
        }
    }

    private var lostGeneration = -1

    private func lost(_ gen: Int, reason: String) {
        // A failed ping and the closing SSH process both report the same loss; handle it once.
        guard gen == generation, wanted, gen != lostGeneration else { return }
        lostGeneration = gen
        transport?.onClose = nil
        transport?.stop()
        model.attach(nil)
        let detail = reason.isEmpty ? "connection closed" : reason
        state = "Disconnected (\(detail)). Retrying in \(Int(backoff)) s."
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in if self?.wanted == true { self?.open() } } }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff, execute: work)
        backoff = min(backoff * 2, 30)
    }
}

struct ConnectionSettingsView: View {
    @ObservedObject var connection: PeerLink
    let useThisMac: () -> Void

    var body: some View {
        Section {
            TextField("SSH host", text: $connection.settings.host, prompt: Text("other-mac.local"))
            TextField("SSH config (optional)", text: $connection.settings.sshConfig, prompt: Text("/Users/you/.ssh/config"))
            TextField("Bridge path (optional)", text: $connection.settings.bridge, prompt: Text("Found automatically"))
            HStack {
                Text(connection.state).textSelection(.enabled)
                Spacer()
                if connection.wanted {
                    Button("Disconnect") { connection.disconnect() }
                } else {
                    Button("Connect") { connection.settings.save(); connection.connect() }
                }
            }
            LabeledContent {
                Button("Use this Mac's calendars", action: useThisMac)
            } label: {
                Text("Calendars")
                Text("cal-gate is controlling another Mac. Switching back reopens the app.")
            }
        } header: {
            Text("Other Mac")
        } footer: {
            Text("On the other Mac, turn on Remote Login in System Settings and \"Allow control from another Mac\" in cal-gate. Connecting with ssh in Terminal must already work without a password prompt.")
                .foregroundStyle(.secondary)
        }
    }
}
