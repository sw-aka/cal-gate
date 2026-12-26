import AppKit
import CoreServices
import ServiceManagement
import SwiftUI

// Keep the system's status authoritative: users can change Login Items outside
// the app, and registration may require their approval in System Settings.
public enum LoginItemStatus { case enabled, requiresApproval, notRegistered, notFound }
public protocol LoginItemService {
    var loginStatus: LoginItemStatus { get }
    func register() throws
    func unregister() throws
}
public struct SystemLoginItem: LoginItemService {
    public init() {}
    public var loginStatus: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }
    public func register() throws { try SMAppService.mainApp.register() }
    public func unregister() throws { try SMAppService.mainApp.unregister() }
}

public final class StartupSettings: ObservableObject {
    @Published public private(set) var status: LoginItemStatus = .notRegistered
    @Published public private(set) var error = ""
    private let service: LoginItemService
    public var enabled: Bool { status == .enabled || status == .requiresApproval }

    public init(service: LoginItemService = SystemLoginItem()) {
        self.service = service
        refresh()
    }
    public func refresh() { status = service.loginStatus }
    public func setEnabled(_ enabled: Bool) {
        error = ""
        do {
            if enabled { try service.register() } else { try service.unregister() }
        } catch {
            self.error = "Could not change launch at login: \(error.localizedDescription)"
        }
        refresh()
    }
    public func shouldShowWindow(event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent) -> Bool {
        let loginLaunch = event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
        return !loginLaunch
    }
}

public struct StartupSettingsView: View {
    @ObservedObject var settings: StartupSettings
    public init(settings: StartupSettings) { self.settings = settings }
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Launch at login", isOn: Binding(get: { settings.enabled }, set: { settings.setEnabled($0) }))
            Text("Starts quietly in the menu bar at login. Open the app from Spotlight or the menu bar to show its window. Closing the window keeps the app running without a Dock icon.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if settings.status == .requiresApproval {
                Text("Allow this app in System Settings to finish enabling launch at login.").font(.callout)
                Button("Open Login Items settings") { SMAppService.openSystemSettingsLoginItems() }
            }
            if !settings.error.isEmpty { Notice(error: settings.error).font(.callout) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in settings.refresh() }
    }
}
