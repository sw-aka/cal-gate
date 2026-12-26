import CalGateCore
import Darwin
import Foundation

/// Relays the human socket over stdio, so an SSH session can drive it:
/// stdin lines go to the socket, socket lines go to stdout. Exits when either side closes.
/// The bridge authenticates with the human token before relaying; the auth reply is not written to stdout.

var socketPath = Paths.humanSocket
var tokenPath = Paths.humanToken
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--socket":
        guard let path = arguments.next() else {
            fputs("cal-gate-human-bridge: --socket needs a path\n", stderr)
            exit(2)
        }
        socketPath = path
    case "--token-file":
        guard let path = arguments.next() else {
            fputs("cal-gate-human-bridge: --token-file needs a path\n", stderr)
            exit(2)
        }
        tokenPath = path
    default:
        fputs("cal-gate-human-bridge: unknown argument \(argument)\n", stderr)
        exit(2)
    }
}

signal(SIGPIPE, SIG_IGN)

let token: String
do {
    token = try String(contentsOfFile: tokenPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
} catch {
    token = ""
}
guard !token.isEmpty else {
    fputs("cal-gate-human-bridge: cannot read the human token at \(tokenPath). Open the cal-gate app once to create it.\n", stderr)
    exit(7)
}

// The first line on the socket must be the token. Read the reply here, so it never reaches stdout.
// cal-gate closes the connection when it gives up on a slow or failing client, so a closed connection and a
// refused token are reported differently. A closed connection before the reply is retried up to 3 times,
// 0.5 s apart, with a fresh connection each time.
let authLine = try! JSONCoding.encoder.encode(WireRequest(id: 0, method: "auth", params: .object(["token": .string(token)])))
let maxRetries = 3
var attempt = 0
let fd: Int32
while true {
    attempt += 1
    let connected: Int32
    do {
        connected = try UnixSocket.connectTo(path: socketPath)
    } catch ClientError.notRunning(let path) {
        fputs("cal-gate-human-bridge: cal-gate is not running (no human socket at \(path)). Open the cal-gate app.\n", stderr)
        exit(7)
    } catch {
        fputs("cal-gate-human-bridge: cannot connect to \(socketPath): \(error)\n", stderr)
        exit(7)
    }
    if UnixSocket.writeAll(connected, authLine + Data([0x0A])), let reply = readLineBlocking(connected) {
        guard let response = try? JSONCoding.decoder.decode(WireResponse.self, from: reply), response.ok else {
            fputs("cal-gate-human-bridge: cal-gate refused the human token (check \(tokenPath)).\n", stderr)
            exit(7)
        }
        fd = connected
        break
    }
    close(connected)
    if attempt > maxRetries {
        fputs("cal-gate-human-bridge: cal-gate closed the connection before authenticating (it did not get the token in time, or too many attempts failed).\n", stderr)
        exit(7)
    }
    Thread.sleep(forTimeInterval: 0.5)
}

// Lines sent to the socket and lines received from it. On stdin EOF the bridge waits for replies to the
// requests already sent. Lines that are not replies (pushed subscribe updates) also count, so the wait can end early.
let lines = NSCondition()
var linesSent = 0
var linesReceived = 0

/// Reads one newline-terminated line, one byte at a time, so nothing after it is consumed.
func readLineBlocking(_ fd: Int32) -> Data? {
    var line = Data()
    var byte: UInt8 = 0
    while true {
        let count = recv(fd, &byte, 1, 0)
        if count < 0 && errno == EINTR { continue }
        if count <= 0 { return nil }
        if byte == 0x0A { return line }
        line.append(byte)
    }
}

// Socket to stdout, on its own thread. When the app closes the socket, the bridge exits.
let toStdout = Thread {
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = recv(fd, &chunk, chunk.count, 0)
        if count < 0 && errno == EINTR { continue }
        if count <= 0 { exit(0) }
        let newlines = chunk[0..<count].reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        if newlines > 0 {
            lines.lock()
            linesReceived += newlines
            lines.broadcast()
            lines.unlock()
        }
        var offset = 0
        while offset < count {
            let written = chunk.withUnsafeBufferPointer { buffer in
                write(STDOUT_FILENO, buffer.baseAddress!.advanced(by: offset), count - offset)
            }
            if written < 0 && errno == EINTR { continue }
            if written <= 0 { exit(0) }
            offset += written
        }
    }
}
toStdout.start()

// Stdin to socket, on the main thread. When stdin closes, the bridge exits.
while let line = readLine(strippingNewline: false) {
    guard UnixSocket.writeAll(fd, Data(line.utf8)) else {
        fputs("cal-gate-human-bridge: cal-gate closed the connection\n", stderr)
        exit(0)
    }
    // cal-gate ignores empty lines and does not answer them, so only a line with content is counted as sent.
    let content = line.utf8.last == 0x0A ? line.utf8.dropLast() : line.utf8[...]
    guard !content.isEmpty else { continue }
    lines.lock()
    linesSent += 1
    lines.unlock()
}

// Stdin closed: give cal-gate up to 10 s to answer the requests already sent, then exit.
let replyDeadline = Date().addingTimeInterval(10)
lines.lock()
while linesReceived < linesSent {
    if !lines.wait(until: replyDeadline) { break }
}
lines.unlock()
exit(0)
