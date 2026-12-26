import AppKit
import CalGateCore
import SwiftUI

/// Permissions and agent set-up of the Mac whose calendars are shown. `actions` is nil when that is another Mac.
public struct HostSettingsView: View {
    @ObservedObject var model: GateModel
    let actions: LocalActions?

    public init(model: GateModel, actions: LocalActions?) {
        self.model = model
        self.actions = actions
    }

    public var body: some View {
        if let host = model.host {
            Section(actions == nil ? "Permissions on the other Mac" : "Permissions") {
                PermissionRows(model: model, actions: actions)
            }
            AgentSection(model: model, actions: actions, title: actions == nil ? "Agents on the other Mac" : "Agents")
            Section {
                LabeledContent {
                    Button("Copy path") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(host.agentSocket, forType: .string)
                    }
                } label: {
                    Text("Agent socket")
                    Text(host.agentSocket).font(.caption.monospaced()).textSelection(.enabled)
                }
                LabeledContent {
                    if let actions { Button("Show in Finder", action: actions.showDataFolder) }
                } label: {
                    Text("Data folder")
                    Text(host.dataFolder).font(.caption.monospaced()).textSelection(.enabled)
                }
                BoundaryNote()
            } header: {
                Text("Sandboxed agents")
            } footer: {
                Text("A sandbox must allow connecting to the agent socket. Never give an agent the rest of the data folder.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
