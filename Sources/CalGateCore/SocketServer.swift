import Darwin
import Foundation

public enum SocketServerError: Error, Equatable, CustomStringConvertible {
    case pathInUse(String)
    /// A socket at the path accepts connections, so another cal-gate owns it.
    case alreadyRunning
    case system(String)

    public var description: String {
        switch self {
        case let .pathInUse(path): return "\(path) exists and is not a socket"
        case .alreadyRunning: return "another cal-gate is already running"
        case let .system(message): return message
        }
    }
}

/// Unix socket server. Each connection gets a thread that reads and one that sends; requests are answered through `Router`.
///
/// The human role requires a token: each connection must send `{"method":"auth","params":{"token":"..."}}`
/// first. The token lives in `tokenPath` (default `Paths.humanToken`), created on first start.
public final class SocketServer {
    /// Largest request line accepted. A longer line closes the connection.
    public static let maxLineBytes = 4 * 1024 * 1024
    /// Longest sending one reply to an agent may take before the connection is closed. Another Mac can be on a slow
    /// network, so on the human socket it is the longest time in which nothing at all can be sent.
    public static let sendTimeoutSeconds = 5
    /// While this much waits to be sent on a connection, no more requests are read from it.
    public static let maxUnsentBytes = 1024 * 1024
    /// After the client shuts down its write side, replies to requests already read are still sent for
    /// up to this long. Replies still outstanding after it (for example a long wait) are dropped.
    public static let drainSeconds = 5
    /// Failed `auth` attempts allowed on one human connection before it is closed.
    public static let maxAuthFailures = 3
    /// Open connections allowed per socket. Extra connections are accepted and closed at once.
    public static let maxConnections = 64
    /// Unauthenticated human connections allowed at once. Opening one more closes the oldest of them, provided
    /// that one is at least `minEvictionAge` old. A younger one is never evicted: the new connection is refused.
    public static let maxUnauthenticated = 4
    /// Youngest an unauthenticated connection may be and still be evicted, in seconds.
    public static let minEvictionAge: TimeInterval = 1
    /// Longest a human connection may take to authenticate, counted from accept. It is closed at the deadline.
    public var authTimeoutSeconds: Double = 10

    public let path: String
    private let dirMode: mode_t
    private let router: Router
    private let tokenPath: String?
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    /// Closing this end of a pipe wakes the accept thread, which then closes the listening socket itself.
    private var wakeFD: Int32 = -1
    private var openConnections = 0
    private var unauthenticated: [Session] = []
    /// How long an agent connection may say nothing while no answer is due. Set before `start`.
    var agentIdleSeconds = 60
    /// Every open connection, so `stop` can end them.
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var token: String?
    /// Requests of agents are carried out one at a time. The rest wait here and not in line for the engine, so that whatever
    /// many agents ask for, the user's next click comes after one of them and not after all.
    private let turns: DispatchSemaphore?

    /// `tokenPath` only matters for the human role; nil means `Paths.humanToken`.
    public init(path: String, dirMode: mode_t, router: Router, tokenPath: String? = nil) {
        self.path = path
        self.dirMode = dirMode
        self.router = router
        self.tokenPath = tokenPath
        turns = router.role == .agent ? DispatchSemaphore(value: 1) : nil
    }

    private var isStopped: Bool { lock.withLock { listenFD < 0 } }

    /// Creates the parent directory, removes a stale socket file, binds and listens. The socket is 0600.
    /// Throws `alreadyRunning` when a live cal-gate already listens on the path; that socket is left alone.
    public func start() throws {
        signal(SIGPIPE, SIG_IGN)
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try prepareDirectory(directory)
        if router.role == .human {
            let file = humanTokenFile
            try prepareDirectory(URL(fileURLWithPath: file).deletingLastPathComponent().path)
            token = try loadOrCreateToken(file)
        }
        try refuseIfRunning()
        try removeStaleSocket()

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketServerError.system("socket: \(String(cString: strerror(errno)))") }
        UnixSocket.setNoSigPipe(fd)
        var address = try UnixSocket.address(path)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw SocketServerError.system("bind \(path): \(message)")
        }
        guard chmod(path, 0o600) == 0, listen(fd, 64) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw SocketServerError.system("listen \(path): \(message)")
        }
        var wake: [Int32] = [-1, -1]
        guard pipe(&wake) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            wake.filter { $0 >= 0 }.forEach { close($0) }
            unlink(path)
            throw SocketServerError.system("listen \(path): \(message)")
        }
        // A program started by the app must not keep the pipe open.
        wake.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        let stopped = wake[0]
        lock.lock()
        listenFD = fd
        wakeFD = wake[1]
        lock.unlock()

        let thread = Thread { [self] in acceptLoop(fd, stopped: stopped) }
        thread.name = "cal-gate.accept"
        thread.start()
    }

    /// Stops accepting, removes the socket file and ends every open connection.
    public func stop() {
        lock.lock()
        let fd = listenFD, wake = wakeFD
        listenFD = -1
        wakeFD = -1
        let open = Array(sessions.values)
        lock.unlock()
        guard fd >= 0 else { return }
        unlink(path)
        close(wake)
        open.forEach { $0.end() }
    }

    // MARK: Setup

    /// Creates the directory with `dirMode`. An existing directory is only re-moded when this user owns it.
    private func prepareDirectory(_ directory: String) throws {
        var status = stat()
        if stat(directory, &status) == 0 {
            if status.st_uid == getuid() {
                chmod(directory, dirMode)
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: dirMode])
        } catch {
            throw SocketServerError.system("create \(directory): \(error.localizedDescription)")
        }
        chmod(directory, dirMode)
    }

    private var humanTokenFile: String {
        tokenPath ?? Paths.humanToken
    }

    /// Reuses the saved token, or writes a new one (32 random bytes as hex) with mode 0600.
    private func loadOrCreateToken(_ file: String) throws -> String {
        if let saved = try? String(contentsOfFile: file, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            chmod(file, 0o600)
            return saved
        }
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: UInt8.min...UInt8.max)) }.joined()
        let fd = open(file, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            throw SocketServerError.system("create \(file): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        fchmod(fd, 0o600)
        guard write(fd, token, token.utf8.count) == token.utf8.count else {
            throw SocketServerError.system("write \(file)")
        }
        return token
    }

    /// Fails when something accepts connections on the path. Connecting does not change the server.
    private func refuseIfRunning() throws { try SocketServer.refuseIfRunning(path) }

    /// Also called by the app before it opens the database, so a second cal-gate never touches the first one's data.
    public static func refuseIfRunning(_ path: String) throws {
        guard let probe = try? UnixSocket.connectTo(path: path) else { return }
        close(probe)
        throw SocketServerError.alreadyRunning
    }

    /// Removes a leftover socket from an earlier run. Anything else at the path is left alone.
    private func removeStaleSocket() throws {
        var status = stat()
        guard lstat(path, &status) == 0 else { return }
        guard (status.st_mode & S_IFMT) == S_IFSOCK else {
            throw SocketServerError.pathInUse(path)
        }
        unlink(path)
    }

    // MARK: Accept and read

    /// Runs until `stopped` closes. Only this thread closes the listener: closed elsewhere, its number could already
    /// belong to another socket when `accept` is called again.
    private func acceptLoop(_ listener: Int32, stopped: Int32) {
        defer {
            close(listener)
            close(stopped)
        }
        while true {
            var ready = [pollfd(fd: listener, events: Int16(POLLIN), revents: 0), pollfd(fd: stopped, events: Int16(POLLIN), revents: 0)]
            let count = poll(&ready, 2, -1)
            if count > 0, ready[1].revents != 0 { return }
            let client = count > 0 ? accept(listener, nil, nil) : -1
            if client < 0 {
                // Out of descriptors or memory, or the peer gave up: that passes, and agents must not stay locked out.
                if errno != EINTR { usleep(50_000) }
                continue
            }
            // Both threads of a connection wait in `poll`, because only that keeps to a time limit whatever the client does.
            _ = fcntl(client, F_SETFL, O_NONBLOCK)
            UnixSocket.setNoSigPipe(client)
            guard admit() else {
                close(client)
                continue
            }
            let session = Session(fd: client, needsToken: router.role == .human)
            if session.needsToken, !registerUnauthenticated(session) {
                // Every unauthenticated slot belongs to a young connection: refuse this one.
                close(client)
                release(session)
                continue
            }
            guard track(session) else {
                close(client)
                unregister(session)
                release(session)
                continue
            }
            let thread = Thread { [self] in
                serve(session)
                release(session)
            }
            thread.name = "cal-gate.connection"
            thread.start()
        }
    }

    /// Remembers an open connection. Returns false when the server was stopped in the meantime.
    private func track(_ session: Session) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard listenFD >= 0 else { return false }
        sessions[ObjectIdentifier(session)] = session
        return true
    }

    /// Reserves a connection slot. Returns false when the socket is at `maxConnections`.
    private func admit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard openConnections < SocketServer.maxConnections else { return false }
        openConnections += 1
        return true
    }

    /// Tracks an unauthenticated human connection. Returns false when it must be refused: the slots are full
    /// and the oldest connection is younger than `minEvictionAge`. Otherwise, at `maxUnauthenticated` the oldest
    /// one is closed to make room, so a silent connection cannot hold the socket past its deadline. An evicted
    /// connection gives up its slot under `maxConnections` at once, not when its thread exits.
    private func registerUnauthenticated(_ session: Session) -> Bool {
        lock.lock()
        var evicted: Session?
        if unauthenticated.count >= SocketServer.maxUnauthenticated {
            let oldest = unauthenticated[0]
            guard Date().timeIntervalSince(oldest.accepted) >= SocketServer.minEvictionAge else {
                lock.unlock()
                return false
            }
            unauthenticated.removeFirst()
            if oldest.slotHeld {
                oldest.slotHeld = false
                openConnections -= 1
            }
            evicted = oldest
        }
        unauthenticated.append(session)
        lock.unlock()
        evicted?.expire()
        return true
    }

    private func unregister(_ session: Session) {
        lock.lock()
        unauthenticated.removeAll { $0 === session }
        lock.unlock()
    }

    /// Gives back the connection's slot under `maxConnections`, unless an eviction already gave it back.
    private func release(_ session: Session) {
        lock.lock()
        sessions[ObjectIdentifier(session)] = nil
        if session.slotHeld {
            session.slotHeld = false
            openConnections -= 1
        }
        lock.unlock()
    }

    private func serve(_ session: Session) {
        let fd = session.fd
        let channel = Channel(fd: fd, wholeLine: router.role == .agent)
        let connection = Connection { channel.write($0) }
        if router.role == .agent {
            connection.onClose { [engine = router.engine, unowned connection] in engine.dropWaits(of: connection) }
        }
        let peer = SocketServer.peerIdentity(fd)
        var buffer = LineBuffer()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        // An unauthenticated human connection is closed at the deadline, counted from accept, however its
        // bytes arrive. Authenticated human connections may idle.
        if session.needsToken {
            DispatchQueue.global().asyncAfter(deadline: .now() + authTimeoutSeconds) {
                session.expire()
            }
        }

        readLoop: while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && errno == EAGAIN {
                var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                // An agent connection that sends nothing and waits for nothing would hold one of the slots for good.
                if poll(&ready, 1, router.role == .agent ? Int32(agentIdleSeconds * 1000) : -1) != 0 || channel.owesReplies { continue }
                break
            }
            if count == 0 {
                // Clean end of input: the client may still be waiting for replies to requests already read.
                channel.waitForReplies()
                break
            }
            if count < 0 { break }
            for line in buffer.add(Data(chunk[..<count])) where !line.isEmpty {
                channel.waitForRoom()
                // Nobody gets the reply any more, so nothing more is started.
                if channel.hasEnded || isStopped { break readLoop }
                if !handle(line, peer: peer, channel: channel, connection: connection, session: session) { break readLoop }
            }
            if buffer.rest.count > SocketServer.maxLineBytes {
                channel.writeError(id: 0, code: "bad_request", message: "request line exceeds 4 MiB")
                break readLoop
            }
        }
        connection.close()
        channel.finish()
        // Finished before the descriptor closes, so a late deadline cannot shut down a reused descriptor.
        session.finish()
        unregister(session)
        close(fd)
    }

    /// Values are read recursively on a small thread stack, so nesting is bounded first. Only UTF-8 can be counted here,
    /// but the decoder also reads UTF-16 and UTF-32, so those are refused.
    static func isTooDeep(_ line: Data) -> Bool {
        guard !line.contains(0), String(data: line, encoding: .utf8) != nil else { return true }
        var depth = 0, inText = false, escaped = false
        for byte in line {
            if inText {
                if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inText = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): inText = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += 1
                if depth > 64 { return true }
            case UInt8(ascii: "]"), UInt8(ascii: "}"): depth -= 1
            default: break
            }
        }
        return false
    }

    /// Handles one line. Returns false when the connection must close.
    private func handle(
        _ line: Data, peer: AgentIdentity, channel: Channel, connection: Connection, session: Session
    ) -> Bool {
        guard !Self.isTooDeep(line), let request = try? JSONCoding.decoder.decode(WireRequest.self, from: line) else {
            if session.needsToken && !session.isAuthenticated {
                return failedAttempt(id: 0, message: "not a valid request line", channel: channel, session: session)
            }
            channel.writeError(id: 0, code: "bad_request", message: "not a valid request line")
            return true
        }
        if session.needsToken && !session.isAuthenticated {
            return authenticate(request, channel: channel, session: session)
        }
        // Taken before the request counts, and given back before a wait for the user begins.
        turns?.wait()
        defer { turns?.signal() }
        if channel.hasEnded || isStopped { return false }
        channel.owe()
        let finished = NSLock()
        var replied = false
        let reply: (WireResponse) -> Void = { response in
            finished.lock()
            let first = !replied
            replied = true
            finished.unlock()
            channel.writeResponse(response, answers: first)
        }
        router.handle(request, peer: peer, reply: reply, connection: connection)
        return true
    }

    /// The only request a human connection may make before it authenticates is a correct `auth`. Anything
    /// else, and a wrong token, is a failed attempt.
    private func authenticate(_ request: WireRequest, channel: Channel, session: Session) -> Bool {
        guard request.method == "auth" else {
            return failedAttempt(
                id: request.id, message: "authenticate first: send the human token with auth", channel: channel,
                session: session)
        }
        if let token, let offered = SocketServer.token(in: request.params),
           SocketServer.constantTimeEquals(token, offered) {
            session.markAuthenticated()
            unregister(session)
            channel.writeResponse(.success(id: request.id, result: .object(["authenticated": .bool(true)])))
            return true
        }
        return failedAttempt(id: request.id, message: "wrong token", channel: channel, session: session)
    }

    /// Counts a failed pre-auth attempt. The connection closes at `maxAuthFailures`.
    private func failedAttempt(id: Int, message: String, channel: Channel, session: Session) -> Bool {
        session.failedAttempts += 1
        if session.failedAttempts >= SocketServer.maxAuthFailures {
            channel.writeError(id: id, code: "unauthorized", message: "too many failed attempts; connection closed")
            return false
        }
        channel.writeError(id: id, code: "unauthorized", message: message)
        return true
    }

    private static func token(in params: JSONValue) -> String? {
        guard case let .object(fields) = params, case let .string(value)? = fields["token"] else { return nil }
        return value
    }

    /// Compares every byte, so the time taken does not reveal how much of a guess matched.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = left.count ^ right.count
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= Int(a ^ b)
        }
        return difference == 0
    }

    /// Per-connection state. Authentication state and the socket descriptor are guarded by one lock, so the
    /// deadline timer never shuts down a connection that has authenticated or finished.
    private final class Session {
        let fd: Int32
        let needsToken: Bool
        let accepted = Date()
        /// True until the connection gives up its slot under `maxConnections`. Only read and written under the
        /// server's lock, so an eviction and the thread's exit never both give it back.
        var slotHeld = true
        private let lock = NSLock()
        private var authenticated: Bool
        private var finished = false
        /// Failed pre-auth attempts. Only the connection's own thread touches it.
        var failedAttempts = 0

        init(fd: Int32, needsToken: Bool) {
            self.fd = fd
            self.needsToken = needsToken
            authenticated = !needsToken
        }

        var isAuthenticated: Bool {
            lock.lock()
            defer { lock.unlock() }
            return authenticated
        }

        func markAuthenticated() {
            lock.lock()
            authenticated = true
            lock.unlock()
        }

        /// Shuts an unauthenticated connection down, which ends its reader. Does nothing once it has
        /// authenticated or finished.
        func expire() {
            lock.lock()
            defer { lock.unlock() }
            guard !authenticated && !finished else { return }
            shutdown(fd, SHUT_RDWR)
        }

        /// Shuts the connection down whatever its state, which ends its reader.
        func end() {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            shutdown(fd, SHUT_RDWR)
        }

        func finish() {
            lock.lock()
            finished = true
            lock.unlock()
        }
    }

    // MARK: Peer identity

    /// Who is on the other end: pid from LOCAL_PEERPID, name from proc_name, cwd from proc_pidinfo.
    static func peerIdentity(_ fd: Int32) -> AgentIdentity {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid > 0 else {
            return AgentIdentity(label: "unknown")
        }
        return AgentIdentity(label: "unknown", pid: pid, process: processName(pid), cwd: workingDirectory(pid))
    }

    static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// `proc_vnodepathinfo` holds two `vnode_info_path` (152-byte vnode_info, then a 1024-byte path). The
    /// current directory is the first one; its path starts at offset 152.
    static func workingDirectory(_ pid: pid_t) -> String? {
        let size = 2 * (152 + 1024)
        var buffer = [UInt8](repeating: 0, count: size)
        let result = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, raw.baseAddress, Int32(size))
        }
        guard result == Int32(size) else { return nil }
        let path = buffer[152..<(152 + 1024)].prefix { $0 != 0 }
        return path.isEmpty ? nil : String(decoding: path, as: UTF8.self)
    }

    // MARK: Writes

    /// Sends the lines of one connection, in the order they were given, from a thread of its own. A client that reads slowly
    /// or not at all then holds up only its own connection, never the threads the window and other agents need.
    private final class Channel {
        private let fd: Int32
        /// Whether `sendTimeoutSeconds` is for a whole line, or starts again whenever the client reads some of it.
        private let wholeLine: Bool
        private let state = NSCondition()
        private var lines: [(data: Data, answers: Bool)] = []
        /// Bytes given to `write` and not sent, including the line being sent.
        private var unsent = 0
        /// Requests read whose reply has not been sent, including waits for the user.
        private var owed = 0
        /// No more lines are taken: the connection ends, or a line could not be sent.
        private var ended = false
        private var failed = false
        private var stopped = false

        init(fd: Int32, wholeLine: Bool) {
            self.fd = fd
            self.wholeLine = wholeLine
            let thread = Thread { [self] in run() }
            thread.name = "cal-gate.replies"
            thread.start()
        }

        /// Queues one line and returns at once. Dropped once the connection has ended, so a late reply cannot reach a
        /// reused descriptor. `answers`: the line is the reply to a request counted with `owe`.
        func write(_ line: String, answers: Bool = false) {
            let data = Data((line + "\n").utf8)
            state.withLock {
                guard !ended else { return }
                lines.append((data, answers))
                unsent += data.count
                state.broadcast()
            }
        }

        func writeResponse(_ response: WireResponse, answers: Bool = false) {
            guard let data = try? JSONCoding.encoder.encode(response), let text = String(data: data, encoding: .utf8) else {
                if answers { state.withLock { owed -= 1; state.broadcast() } }
                return
            }
            write(text, answers: answers)
        }

        func writeError(id: Int, code: String, message: String) {
            writeResponse(.failure(id: id, error: WireError(code: code, message: message)))
        }

        /// Counts a request that will get a reply.
        func owe() { state.withLock { owed += 1 } }

        var hasEnded: Bool { state.withLock { ended } }

        var owesReplies: Bool { state.withLock { owed > 0 && !failed } }

        /// Blocks while the client is far behind with reading its replies. A wait for the user has no reply yet, so it does
        /// not count, and the connection is still read for a `cancel`.
        func waitForRoom() {
            state.withLock { while unsent >= SocketServer.maxUnsentBytes, !ended { state.wait() } }
        }

        /// Blocks until every request has its reply, for at most `drainSeconds`.
        func waitForReplies() {
            let limit = Date().addingTimeInterval(TimeInterval(SocketServer.drainSeconds))
            state.withLock { while owed > 0, !failed, state.wait(until: limit) {} }
        }

        /// Takes no more lines, sends the ones there are for at most `sendTimeoutSeconds`, and ends the thread. The
        /// descriptor may be closed after this.
        func finish() {
            let limit = Date().addingTimeInterval(TimeInterval(SocketServer.sendTimeoutSeconds))
            state.withLock {
                ended = true
                state.broadcast()
                while !stopped, state.wait(until: limit) {}
                guard !stopped else { return }
                shutdown(fd, SHUT_RDWR) // Fails the send in progress, which drops the rest.
                while !stopped { state.wait() }
            }
        }

        private func run() {
            while let line = next() {
                let sent = send(line.data)
                state.withLock {
                    unsent -= line.data.count
                    if line.answers { owed -= 1 }
                    if !sent {
                        ended = true
                        failed = true
                        lines = []
                        unsent = 0
                        shutdown(fd, SHUT_RDWR) // Ends the reader and the connection.
                    }
                    state.broadcast()
                }
            }
            state.withLock {
                stopped = true
                state.broadcast()
            }
        }

        private func next() -> (data: Data, answers: Bool)? {
            state.withLock {
                while lines.isEmpty, !ended { state.wait() }
                return lines.isEmpty ? nil : lines.removeFirst()
            }
        }

        /// Returns false when the client is gone or too slow. The time limit does not count the Mac's sleep.
        private func send(_ data: Data) -> Bool {
            var limit = DispatchTime.now() + .seconds(SocketServer.sendTimeoutSeconds)
            return data.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.send(fd, raw.baseAddress! + offset, raw.count - offset, 0)
                    if count > 0 {
                        offset += count
                        if !wholeLine { limit = .now() + .seconds(SocketServer.sendTimeoutSeconds) }
                    } else if count < 0, errno == EAGAIN {
                        let now = DispatchTime.now()
                        guard now < limit else { return false }
                        var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        poll(&ready, 1, Int32((limit.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000) + 1)
                    } else if count == 0 || errno != EINTR {
                        return false
                    }
                }
                return true
            }
        }
    }
}
