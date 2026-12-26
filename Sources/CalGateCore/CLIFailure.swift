import Foundation

/// A failure the CLI reports itself: the exit code, and the message. With `--json` it is printed as
/// `{"error":{"code":..,"message":..},"request":ID-or-null}` instead.
public struct CLIFailure: Equatable {
    public var exitCode: Int32
    public var code: String
    public var message: String
    /// A stored request the caller can resume with `status ID --wait`; nil when there is none.
    public var request: String?

    public init(exitCode: Int32, code: String, message: String, request: String? = nil) {
        self.exitCode = exitCode
        self.code = code
        self.message = message
        self.request = request
    }

    /// A usage error, found before anything is sent.
    public static func usage(_ message: String) -> CLIFailure {
        CLIFailure(exitCode: CLIExit.usage, code: "usage", message: message)
    }

    /// A failure in the CLI itself: an unreadable file, an unexpected reply, a socket that cannot be opened.
    public static func local(_ message: String) -> CLIFailure {
        CLIFailure(exitCode: CLIExit.error, code: "error", message: message)
    }

    /// An error the app returned. The exit code is the one for its code.
    public static func app(_ error: WireError) -> CLIFailure {
        CLIFailure(exitCode: CLIExit.code(forWireError: error.code), code: error.code, message: error.message)
    }

    /// The app cannot be reached on the socket: it is not running, or a sandbox denies the socket.
    public static func notRunning(path: String) -> CLIFailure {
        CLIFailure(
            exitCode: CLIExit.notRunning, code: "not_running",
            message: "cannot reach cal-gate at \(path): cal-gate is not running, or your sandbox does not allow this socket")
    }

    /// The connection dropped before the answer arrived. A request already stored as pending is not lost:
    /// the caller resumes it instead of submitting it again, so the exit code is `pending`.
    public static func connectionLost(request: String?, detail: String) -> CLIFailure {
        guard let request else {
            return CLIFailure(exitCode: CLIExit.error, code: "connection_lost", message: "no answer from cal-gate: \(detail). If this was a change, it may have been made: check the item before trying again")
        }
        return CLIFailure(
            exitCode: CLIExit.pending, code: "connection_lost",
            message: "connection to cal-gate lost while request \(request) was waiting (it stays stored). Do not submit again; run: cal-gate status \(request) --wait",
            request: request)
    }

    /// The request a lost call was waiting on: the pending ID announced by a submit, or the ID of a
    /// `status ID --wait`. Nil when the call was not waiting on a request.
    public static func waitingRequest(for command: CLICommand, pendingRequestId: String?) -> String? {
        if let pendingRequestId {
            return pendingRequestId
        }
        guard command.method == "status", case let .object(fields) = command.params,
              case let .string(id)? = fields["id"], let wait = fields["wait"], wait != .null
        else { return nil }
        return id
    }

    /// The failure a stored request ended in, for `--json` output: denied, expired, refused, failed or partly applied.
    /// Nil for every other state, which prints the request as before.
    public static func forRequest(_ record: RequestRecord) -> CLIFailure? {
        let exitCode = CLIExit.code(for: record)
        switch record.state {
        case .denied:
            return CLIFailure(exitCode: exitCode, code: "denied", message: record.denyReason ?? "request denied")
        case .expired:
            return CLIFailure(exitCode: exitCode, code: "expired", message: "request expired before it was approved")
        case .refused:
            return CLIFailure(
                exitCode: exitCode, code: record.refusalCode ?? "refused", message: record.refusalMessage ?? "request refused")
        case .failed:
            let firstError = record.results?.compactMap(\.error).first
            return CLIFailure(exitCode: exitCode, code: "failed", message: firstError ?? "request failed")
        case .partiallyApplied:
            let firstError = record.results?.compactMap(\.error).first
            return CLIFailure(
                exitCode: exitCode, code: "partially_applied", message: firstError ?? "some items were not applied")
        default:
            return nil
        }
    }

    /// The `--json` error form for a request: `{"error":{"code","message"},"request":<record>}`. With `edits`, the
    /// indexes of the operations that changed are added as `"edits"`, as in the success form.
    public static func envelope(_ failure: CLIFailure, request: JSONValue, edits: [Int]? = nil) -> JSONValue {
        var fields: [String: JSONValue] = [
            "error": .object(["code": .string(failure.code), "message": .string(failure.message)]),
            "request": request,
        ]
        if let edits {
            fields["edits"] = .array(edits.map { .number(Double($0)) })
        }
        return .object(fields)
    }

    /// The JSON form printed with `--json`.
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let envelope = Envelope(error: Body(code: code, message: message), request: request)
        return (try? String(decoding: encoder.encode(envelope), as: UTF8.self)) ?? "{}"
    }

    private struct Body: Encodable {
        var code: String
        var message: String
    }

    /// `request` is written as null when there is none, so the key is always present.
    private struct Envelope: Encodable {
        var error: Body
        var request: String?

        private enum CodingKeys: String, CodingKey { case error, request }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(error, forKey: .error)
            try container.encode(request, forKey: .request)
        }
    }
}
