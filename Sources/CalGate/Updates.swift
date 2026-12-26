import AppKit
import Combine
import Sparkle
import SwiftUI

/// In-app updates through Sparkle. Off in builds without an update key, such as ones you make yourself.
@MainActor
final class Updates: NSObject, ObservableObject, SPUStandardUserDriverDelegate {
    @Published private(set) var canCheck = false
    /// Version waiting to be shown; the menu bar menu mentions it instead of a window appearing on its own.
    @Published private(set) var available: String?
    private var controller: SPUStandardUpdaterController?

    var enabled: Bool { controller != nil }
    var automatic: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { objectWillChange.send(); controller?.updater.automaticallyChecksForUpdates = newValue }
    }
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }

    override init() {
        super.init()
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
        self.controller = controller
        controller.updater.publisher(for: \.canCheckForUpdates).receive(on: RunLoop.main).assign(to: &$canCheck)
    }

    @objc func check() {
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        let version = update.displayVersionString
        Task { @MainActor in self.available = version }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor in self.available = nil }
    }
}

struct UpdatesSection: View {
    @ObservedObject var updates: Updates

    var body: some View {
        Section("Updates") {
            LabeledContent {
                Button("Check for updates") { updates.check() }.disabled(!updates.canCheck)
            } label: {
                Text("Version \(Updates.version)")
                if !updates.enabled { Text("You built this copy yourself, so it does not look for updates.") }
                else if let available = updates.available { Text("Version \(available) is available.") }
            }
            if updates.enabled {
                Toggle(isOn: Binding(get: { updates.automatic }, set: { updates.automatic = $0 })) {
                    Text("Check once a day")
                    Text("Asks GitHub for the latest version. Nothing is installed without your confirmation.")
                }
            }
        }
    }
}
