import CalGateCore
import Foundation

let usageText = """
cal-gate: read and change the user's calendars and reminders through the cal-gate app.

Read:    calendars | lists | events --from DATE --to DATE [--calendar ID]... | event ID
         search TEXT [--from DATE --to DATE] [--reminders]
         reminders [--list ID]... [--open | --completed | --due-from DATE --due-to DATE] | reminder ID
Events:  create-event --calendar ID --title T --start S --end E [--all-day] [--time-zone TZ] [--location L]
                      [--notes N] [--url U] [--alarm MIN]... [--availability busy|free|tentative|unavailable]
                      [--repeat daily|weekly|monthly|yearly|none] [--interval N] [--until DATE | --count N]
         edit-event ID [same fields except --calendar] [--span this|future]
         delete-event ID [--span this|future] | move-event ID --to CALENDAR_ID [--span this|future]
Reminders: create-reminder --list ID --title T [--notes N] [--url U] [--start DATE] [--due DATE]
                      [--priority 0-9] [--alarm MIN]... [--repeat ...]
         edit-reminder ID [same fields except --list] | complete ID | uncomplete ID | delete-reminder ID
Batch:   batch FILE|-   (JSON array of operations, as shown by --json)
Requests: status ID [--wait] | pending | cancel ID

Options: --json  --agent NAME (or CAL_GATE_AGENT)  --no-wait  --wait-seconds N
Exit: 0 done, 1 error, 2 usage, 3 denied, 4 refused, 5 not found, 6 expired, 7 not running, 8 pending
"""

/// Prints a failure and exits with its code. With `--json` every failure goes to stdout as the JSON envelope,
/// whether it came from the app or the CLI. A waiting request is announced on stdout, since the caller is
/// expected to resume it.
func report(_ failure: CLIFailure, json: Bool) -> Never {
    if json {
        print(failure.json)
    } else if failure.exitCode == CLIExit.pending {
        print(VisibleText.show(failure.message))
    } else {
        FileHandle.standardError.write(Data("cal-gate: \(VisibleText.show(failure.message))\n".utf8))
    }
    exit(failure.exitCode)
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty || ["help", "--help", "-h"].contains(arguments[0]) {
    print(usageText)
    exit(arguments.isEmpty ? CLIExit.usage : CLIExit.ok)
}

// Before parsing, `--json` is read from the raw arguments, so a usage error can still use the envelope.
let wantsJSON = arguments.contains("--json")
var command: CLICommand
do {
    command = try parseCLI(arguments, env: ProcessInfo.processInfo.environment)
} catch let error as CLIUsageError {
    report(.usage("\(error.message). Run cal-gate --help for usage."), json: wantsJSON)
} catch {
    report(.usage("\(error)"), json: wantsJSON)
}

if let source = command.batchSource {
    do {
        let data = source == "-"
            ? FileHandle.standardInput.readDataToEndOfFile()
            : try Data(contentsOf: URL(fileURLWithPath: source))
        command = try applyBatch(command, operations: try batchOperations(data))
    } catch let error as CLIUsageError {
        report(.usage(error.message), json: command.json)
    } catch {
        report(.usage("cannot read \(source): \(error.localizedDescription)"), json: command.json)
    }
}

let socketPath = command.socket ?? Paths.agentSocket
let client: SocketClient
do {
    client = try SocketClient(path: socketPath)
} catch ClientError.notRunning(let path) {
    report(.notRunning(path: path), json: command.json)
} catch {
    report(.local("cannot connect to \(socketPath): \(error)"), json: command.json)
}

// Writes and status may wait for the user, so they have no client timeout. For the rest it is longer than the app gives
// a calendar server that does not answer, before it lists the other calendars.
let mayWait = command.method == "submit" || command.method == "status"
// Said at once, because the program that runs this may stop it long before the user decides.
client.onPending = { FileHandle.standardError.write(Data("cal-gate: request \($0) waits for the user\n".utf8)) }
let response: WireResponse
do {
    response = try client.call(command.method, command.params, timeout: mayWait ? nil : 90)
} catch {
    // The connection dropped (for example the app quit) while a request was waiting. The request stays
    // stored, so the caller resumes it instead of submitting again.
    let waiting = CLIFailure.waitingRequest(for: command, pendingRequestId: client.pendingRequestId)
    report(.connectionLost(request: waiting, detail: "\(error)"), json: command.json)
}

guard response.ok, let result = response.result else {
    report(.app(response.error ?? WireError(code: "internal", message: "no result")), json: command.json)
}

do {
    let code = try Printer(json: command.json, client: client).render(command, result)
    exit(code)
} catch {
    report(.local("unexpected reply from cal-gate: \(error)"), json: command.json)
}
