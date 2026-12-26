import Darwin
import Foundation

public enum ClientError: Error, Equatable {
    /// No socket file, nothing listening on it (ENOENT or ECONNREFUSED), or a sandbox that denies it (EPERM or EACCES).
    case notRunning(String)
    case timeout
    case io(String)
    case badResponse(String)
}

/// Unix domain socket helpers shared by the client, the bridge and the server.
public enum UnixSocket {
    /// Longest path `sun_path` holds, including the terminating NUL.
    public static let maxPathBytes = 104

    public static func address(_ path: String) throws -> sockaddr_un {
        guard path.utf8.count < maxPathBytes else {
            throw ClientError.io("socket path is longer than \(maxPathBytes - 1) bytes: \(path)")
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { destination in
                destination.withMemoryRebound(to: CChar.self, capacity: maxPathBytes) { strncpy($0, source, maxPathBytes - 1) }
            }
        }
        return address
    }

    /// Opens a connected stream socket. Throws `ClientError.notRunning` when the socket is missing or refuses.
    public static func connectTo(path: String) throws -> Int32 {
        let address = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.io("socket: \(String(cString: strerror(errno)))") }
        setNoSigPipe(fd)
        var addressCopy = address
        let result = withUnsafePointer(to: &addressCopy) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let code = errno
            close(fd)
            if isUnreachable(errno: code) {
                throw ClientError.notRunning(path)
            }
            throw ClientError.io("connect \(path): \(String(cString: strerror(code)))")
        }
        return fd
    }

    /// True for connect errors that mean the client cannot reach the app: no socket, nothing listening,
    /// or a sandbox that denies the socket (EPERM or EACCES).
    public static func isUnreachable(errno code: Int32) -> Bool {
        [ENOENT, ECONNREFUSED, EPERM, EACCES].contains(code)
    }

    /// Stops a closed peer from raising SIGPIPE on write; writes then fail with EPIPE.
    public static func setNoSigPipe(_ fd: Int32) {
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Writes every byte of `data`. Returns false if the peer is gone.
    @discardableResult
    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let written = send(fd, base.advanced(by: offset), raw.count - offset, 0)
                if written < 0 && errno == EINTR { continue }
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }
}

/// Blocking client: one connection, one request at a time.
public final class SocketClient {
    /// The interim line a server sends before waiting on a pending request.
    private struct PendingNotice: Decodable {
        var id: Int
        var pending: Bool
        var request: String
    }

    private var fd: Int32
    private var nextId = 1
    private var buffer = LineBuffer()
    /// Lines read but not yet asked for.
    private var lines: [Data] = []

    /// Request ID announced by the server's interim `pending` line during the last `call`, if any. Set when a
    /// submit waits for approval, so the caller can resume with `status ID --wait` if the connection drops.
    public private(set) var pendingRequestId: String?
    /// Called with that ID as soon as it is known.
    public var onPending: ((String) -> Void)?

    /// Connects now. Throws `ClientError.notRunning` if the app is not listening.
    public init(path: String) throws {
        fd = try UnixSocket.connectTo(path: path)
    }

    deinit {
        close()
    }

    /// Closes the connection. Further calls throw.
    public func close() {
        guard fd >= 0 else { return }
        Darwin.close(fd)
        fd = -1
    }

    /// Sends one request and returns its response. `timeout` nil waits forever (used for waits on approval).
    public func call(_ method: String, _ params: JSONValue = .object([:]), timeout: TimeInterval? = 30) throws -> WireResponse {
        guard fd >= 0 else { throw ClientError.io("client is closed") }
        let id = nextId
        nextId += 1
        pendingRequestId = nil
        setReceiveTimeout(timeout ?? 0)
        let line = try JSONCoding.encoder.encode(WireRequest(id: id, method: method, params: params))
        guard UnixSocket.writeAll(fd, line + Data([0x0A])) else {
            throw ClientError.io("connection closed while sending \(method)")
        }
        while true {
            let raw = try readLine()
            if let notice = try? JSONCoding.decoder.decode(PendingNotice.self, from: raw), notice.id == id, notice.pending {
                pendingRequestId = notice.request
                onPending?(notice.request)
                continue
            }
            if let response = try? JSONCoding.decoder.decode(WireResponse.self, from: raw), response.id == id {
                return response
            }
            // Anything else (for example a subscription push) is not this call's response.
        }
    }

    /// Reads the next line that is not a response to a call (for example a `changed` push after `subscribe`).
    public func readPush(timeout: TimeInterval) throws -> JSONValue {
        setReceiveTimeout(timeout)
        return try JSONCoding.decoder.decode(JSONValue.self, from: readLine())
    }

    private func setReceiveTimeout(_ seconds: TimeInterval) {
        var value = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
    }

    private func readLine() throws -> Data {
        while true {
            if !lines.isEmpty { return lines.removeFirst() }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) { throw ClientError.timeout }
            if count <= 0 { throw ClientError.io("connection closed before a response") }
            lines = buffer.add(Data(chunk[..<count]))
        }
    }
}
