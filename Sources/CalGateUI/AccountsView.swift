import CalGateCore
import SwiftUI

/// The form that adds an account or updates the password of one.
struct AccountForm: Equatable {
    var params = AccountAddParams(name: "", url: "", username: "", password: "")
    /// Set while the server is asked. The answer belongs to this form, so it can be neither cancelled nor replaced then.
    var busy = false

    /// The form for a new password of `account`.
    static func update(_ account: ServerAccount) -> AccountForm {
        AccountForm(params: AccountAddParams(name: account.name, url: account.url, username: account.username, password: ""))
    }

    var canLeave: Bool { !busy }
    var canSubmit: Bool { !busy && !params.url.isEmpty && !params.username.isEmpty && !params.password.isEmpty }
    func submitTitle(_ accounts: [ServerAccount]) -> String { params.existing(in: accounts) == nil ? "Connect and add" : "Update password" }
}

/// CalDAV accounts of the Mac whose calendars are shown. That Mac makes the connection test and keeps the password.
struct AccountsSettingsView: View {
    @ObservedObject var model: GateModel
    @State var form: AccountForm?
    @State private var message: String?
    @State private var removing: ServerAccount?

    var body: some View {
        if let accounts = model.accounts {
            section(accounts)
        }
    }

    private func section(_ accounts: [ServerAccount]) -> some View {
        Section {
            ForEach(accounts) { account in
                LabeledContent {
                    HStack {
                        Button("Update password") { form = .update(account); message = nil }
                            .accessibilityLabel("Update password of \(account.name)")
                        Button("Remove") { removing = account }
                            .accessibilityLabel("Remove \(account.name)")
                    }
                    .disabled(!model.connected || form?.canLeave == false)
                } label: {
                    Text(account.name)
                    Text("\(account.username) at \(account.url)").textSelection(.enabled)
                    if let error = account.error {
                        Notice(error: error)
                    } else {
                        Text(account.calendars == 1 ? "1 calendar" : "\(account.calendars) calendars")
                    }
                }
            }
            if let form {
                Group {
                    TextField("Name", text: field(\.name), prompt: Text("Nextcloud"))
                    TextField("Server URL", text: field(\.url), prompt: Text("https://cloud.example.com/remote.php/dav"))
                    TextField("User name", text: field(\.username))
                    SecureField("Password", text: field(\.password), prompt: Text("An app password if the server offers them"))
                }
                .disabled(form.busy)
                if let existing = form.params.existing(in: accounts) {
                    Text("\(existing.name) is already added. Only its password is changed; its calendars and access levels stay.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Cancel") { self.form = nil; message = nil }.disabled(!form.canLeave)
                    Spacer()
                    if form.busy { ProgressView().controlSize(.small).accessibilityLabel("Connecting") }
                    Button(form.submitTitle(accounts)) {
                        // Not the `form` above: Return runs an earlier copy of this action, with what was typed until then.
                        guard let form = self.form, form.canSubmit else { return }
                        self.form?.busy = true
                        message = nil
                        model.addAccount(form.params) { error in
                            message = error.map { model.connected ? $0 : $0 + " The change may still have been made; check the list once reconnected." }
                            if error == nil { self.form = nil } else { self.form?.busy = false }
                        }
                    }
                    .disabled(!form.canSubmit || !model.connected)
                    .keyboardShortcut(.defaultAction)
                }
            } else {
                HStack {
                    Button("Add CalDAV account") { form = AccountForm(); message = nil }.disabled(!model.connected)
                    Spacer()
                    if !accounts.isEmpty { Button("Refresh calendars") { model.refreshAccounts() }.disabled(!model.connected) }
                }
            }
            if let message { Notice(error: message) }
        } header: {
            Text("CalDAV accounts")
        } footer: {
            Text("CalDAV calendars (Nextcloud, Radicale, Fastmail and others) support tags, status, privacy, priority and color on events. "
                 + "The password is kept in a file in cal-gate's data folder that only your user account can read. Use an app password. "
                 + "New calendars start Hidden; set their level in Calendars & Lists.")
                .foregroundStyle(.secondary)
        }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove account", role: .destructive) { if let removing { model.removeAccount(removing.id) }; removing = nil }
        } message: {
            Text("cal-gate stops using this account. Nothing on the server is deleted.")
        }
    }

    private func field(_ key: WritableKeyPath<AccountAddParams, String>) -> Binding<String> {
        Binding(get: { form?.params[keyPath: key] ?? "" }, set: { form?.params[keyPath: key] = $0 })
    }
}
