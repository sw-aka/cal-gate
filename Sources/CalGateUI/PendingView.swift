import CalGateCore
import SwiftUI

/// Requests waiting for the user: a list on the left, full detail with editing on the right.
struct RequestsView: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation

    var body: some View {
        let selection = nav.request
        // A request just decided stays on screen as its outcome, even when it was the last one.
        let decided = selection.flatMap(model.outcome)
        ListDetail(showsList: !model.pending.isEmpty || decided != nil) {
            List(selection: $nav.request) {
                ForEach(model.pending) { r in
                    ItemRow(symbol: Look.symbol(r), color: Look.color(r), title: Describe.request(r, model: model),
                            caption: Describe.caption(r, at: r.created)) {
                        let warnings = Describe.warnings(r)
                        if !warnings.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help(warnings.joined(separator: "\n"))
                                .accessibilityLabel(warnings.joined(separator: " "))
                        }
                    }.tag(r.id)
                }
            }
            .listStyle(.inset)
        } detail: {
            if let id = selection, let r = model.pending.first(where: { $0.id == id }) {
                RequestDetail(model: model, nav: nav, request: r).id(r.id)
            } else if let decided {
                DecidedDetail(model: model, nav: nav, request: decided, isOutcome: true)
            } else {
                ContentUnavailableView("Select a request", systemImage: "tray")
            }
        } empty: {
            EmptyList(model: model, name: "requests") {
                ContentUnavailableView("Nothing waiting", systemImage: "checkmark.circle",
                                       description: Text("Requests from agents that need your approval appear here."))
            }
        }
        .onAppear { nav.selectFirst(of: model.pending) }
        // The window can open before the requests are known.
        .onChange(of: model.loaded) { if model.loaded { nav.selectFirst(of: model.pending) } }
    }
}

/// Requests that are no longer pending, newest first.
struct HistoryView: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    @State private var selection: String?

    var body: some View {
        ListDetail(showsList: !model.history.isEmpty, listWidth: (300, 340, 460)) {
            List(selection: $selection) {
                ForEach(model.history) { r in
                    ItemRow(symbol: Look.symbol(r), color: Look.color(r), title: Describe.request(r, model: model),
                            caption: Describe.caption(r, at: r.decidedAt ?? r.created)) {
                        // The full text of this state is too long for a row; the detail has it.
                        StatusBadge(text: Describe.badge(r), color: Look.outcomeColor(r))
                    }.tag(r.id)
                }
            }
            .listStyle(.inset)
        } detail: {
            if let id = selection, let r = model.history.first(where: { $0.id == id }) {
                DecidedDetail(model: model, nav: nav, request: r)
            } else {
                ContentUnavailableView("Select a request", systemImage: "clock")
            }
        } empty: {
            EmptyList(model: model, name: "past requests") {
                ContentUnavailableView("No history yet", systemImage: "clock",
                                       description: Text("Approved, denied and expired requests appear here."))
            }
        }
    }
}

/// A request that is no longer pending: outcome, per-item results and the user's edits.
struct DecidedDetail: View {
    @ObservedObject var model: GateModel
    @ObservedObject var nav: Navigation
    let request: RequestRecord
    /// Shown right after deciding, in place of the request: takes the VoiceOver focus and offers the next one.
    var isOutcome = false
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        Form {
            Section {
                DetailHeader(title: Describe.request(request, model: model), symbol: Look.symbol(request), color: Look.color(request)) {
                    StatusBadge(text: Describe.outcome(request), color: Look.outcomeColor(request))
                    Label("\(Describe.agent(request.agent)), \(Describe.when(request.created))", systemImage: "person.crop.circle")
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($focused)
                if let by = request.decidedBy, let at = request.decidedAt {
                    LabeledContent("Decided") { Text("by \(by), \(Describe.when(at))") }
                }
                if let reason = request.denyReason { LabeledContent("Reason") { Text(reason) } }
                if let msg = request.refusalMessage { Notice(warning: Describe.visible(msg)) }
            }
            Section("Changes") {
                let ops = request.finalOperations ?? request.operations
                ForEach(ops.indices, id: \.self) { i in
                    ResultRow(line: Describe.line(ops[i], model: model, title: model.loggedTitle(request, i)), result: request.results?.first { $0.index == i }, skipped: request.skipped.contains(i),
                              fields: Describe.editedNames(ops[i]))
                }
            }
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            let next = isOutcome ? model.pending.first : nil
            let entry = undoable
            if next != nil || entry != nil {
                ActionBar {
                    // On the left: Approve was on the right, and a second click there must do nothing.
                    if next != nil { Button("Next request (\(model.pending.count) left)") { model.pending.first.map(nav.showNext) }
                            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                            .help("Next request (Option-Command-Right Arrow)")
                    }
                    if let entry {
                        Button("Undo…") { nav.logEntry = entry; nav.tab = .log }
                            .help("Shows this change in the Change log, where it can be undone")
                    }
                    Spacer()
                }
            }
        }
        // After the view that had the focus is gone.
        .task(id: request.id) {
            guard isOutcome else { return }
            try? await Task.sleep(for: .milliseconds(100))
            focused = true
        }
    }

    /// The first change of this request that is still in the change log and not undone.
    private var undoable: String? {
        let entries = (request.results ?? []).compactMap(\.logEntryId)
        return entries.first { id in model.log.contains { $0.id == id && $0.undoneAt == nil } }
    }
}

/// What became of one item of a decided request.
private struct ResultRow: View {
    let line: String
    let result: OperationResult?
    let skipped: Bool
    /// What an edit set. Its line has only the title.
    let fields: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: look.symbol).foregroundStyle(look.color).accessibilityLabel(look.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(line)
                if let fields { Text(fields).font(.callout).foregroundStyle(.secondary) }
                if skipped || result == nil { Text(look.label).font(.caption).foregroundStyle(.secondary) }
                if result?.edited == true { Text("Edited before approval").font(.caption).foregroundStyle(.secondary) }
                if !skipped, let error = result.flatMap(Describe.error) { Text(error).font(.callout).textSelection(.enabled) }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var look: (symbol: String, color: Color, label: String) {
        if skipped { return ("minus.circle.fill", .secondary, "Skipped") }
        // No result means the change never ran (denied, cancelled, expired, refused): neutral, not failed.
        guard let result else { return ("minus.circle.fill", .secondary, "Not applied") }
        if Describe.unclear(result) { return ("questionmark.circle.fill", .orange, "Not confirmed") }
        return result.ok ? ("checkmark.circle.fill", .green, "Applied") : ("xmark.circle.fill", .red, "Failed")
    }
}
