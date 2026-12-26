import CalGateCore
import CalGateEventKit
import CalGateUI
import Foundation

/// Permissions, agent set-up and the practice request on this Mac, served to Settings through the human router.
final class ThisMac: HostControlling {
    private let lock = NSLock()
    private var startError: String?
    let setup = AgentSetup(home: FileManager.default.homeDirectoryForCurrentUser, dataDirectory: Paths.dataDirectory,
                           cli: Bundle.main.url(forAuxiliaryExecutable: "cal-gate"),
                           skill: Bundle.main.url(forResource: "SKILL", withExtension: "md"))

    func setStartError(_ message: String?) { lock.withLock { startError = message } }

    var problem: String? {
        if let error = lock.withLock({ startError }) { return error }
        let access = EventKitStore.accessState
        return AccessHelp.problem(calendars: access.events, reminders: access.reminders)
    }

    func status() -> HostStatus {
        let access = EventKitStore.accessState
        return HostStatus(calendarsAccess: access.events, remindersAccess: access.reminders, problem: problem,
                          agentSocket: Paths.agentSocket, dataFolder: Paths.dataDirectory.path, setup: setup.items())
    }

    func install(_ item: SetupItem.Kind, replace: Bool) throws -> String { try setup.install(item, replace: replace) }
    func remove(_ item: SetupItem.Kind) throws -> String { try setup.remove(item) }

    func sendPracticeRequest() throws {
        guard let tool = Bundle.main.url(forAuxiliaryExecutable: "cal-gate") else {
            throw WireError(code: "setup", message: "This copy of cal-gate does not contain its command line tool.")
        }
        let day = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        let date = format.string(from: day)
        let process = Process()
        process.executableURL = tool
        process.arguments = ["create-event", "--calendar", PracticeCalendar.id, "--title", "Coffee break",
                             "--start", "\(date)T15:00", "--end", "\(date)T15:30", "--location", "Kitchen",
                             "--agent", "cal-gate test", "--no-wait"]
        let errors = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        // 8 means the request is waiting for approval, which is what a test should do.
        guard process.terminationStatus == CLIExit.pending else {
            throw WireError(code: "setup", message: "The test request failed: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }
}
