import CalGateCore
import SwiftUI

/// A warning, an error or a result. Only the icon has the colour: small orange, green or red text is hard to read.
public struct Notice: View {
    let text: String
    let symbol: String
    let color: Color

    public init(_ text: String, symbol: String, color: Color) {
        self.text = text
        self.symbol = symbol
        self.color = color
    }
    public init(warning: String) { self.init(warning, symbol: "exclamationmark.triangle.fill", color: .orange) }
    public init(error: String) { self.init(error, symbol: "xmark.octagon.fill", color: .red) }
    public init(done: String) { self.init(done, symbol: "checkmark.circle.fill", color: .green) }

    public var body: some View {
        Label {
            Text(text).foregroundStyle(Color.primary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
        }
    }
}

/// Small capsule label for a state, like "Applied" or "Undone".
struct StatusBadge: View {
    let text: String
    let color: Color
    /// Increased on a selected row, where the tint would be hard to read on the accent colour.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let selected = prominence == .increased
        Text(text)
            .font(.caption)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(selected ? Color.white.opacity(0.2) : color.opacity(0.2), in: Capsule())
            .fixedSize()
    }
}

/// Tinted symbol shown at the start of a list row.
struct RowIcon: View {
    let symbol: String
    let color: Color
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let selected = prominence == .increased
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(selected ? Color.white : color)
            .frame(width: 26, height: 26)
            .background(selected ? Color.white.opacity(0.2) : color.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

/// List row: a title of up to two lines and a caption, with an optional trailing badge. Its tooltip has the full text.
struct ItemRow<Trailing: View>: View {
    let symbol: String
    let color: Color
    let title: String
    let caption: String
    var strikethrough = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            RowIcon(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).strikethrough(strikethrough).lineLimit(2).truncationMode(.tail)
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.vertical, 4)
        .help("\(title)\n\(caption)")
    }
}

/// Coloured strip for warnings and errors above the content.
struct NoticeBar<Actions: View>: View {
    let text: String
    let symbol: String
    let color: Color
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Notice(Describe.visible(text), symbol: symbol, color: color)
            Spacer(minLength: 0)
            actions
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}

/// Large title with metadata lines, shown at the top of a detail pane.
struct DetailHeader<Extra: View>: View {
    let title: String
    let symbol: String
    let color: Color
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 40, height: 40)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                extra.font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

/// Bottom bar holding a detail pane's actions.
struct ActionBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) { content }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .background(.bar)
    }
}

enum Look {
    static func symbol(_ op: Operation) -> String {
        switch op {
        case .createEvent: return "calendar.badge.plus"
        case .editEvent, .editReminder: return "pencil"
        case .deleteEvent, .deleteReminder: return "trash"
        case .moveEvent: return "arrow.right"
        case .createReminder: return "plus"
        case .setReminderCompleted(_, let done): return done ? "checkmark" : "arrow.uturn.backward"
        }
    }

    static func color(_ op: Operation) -> Color {
        switch op {
        case .createEvent, .createReminder: return .green
        case .editEvent, .editReminder: return .blue
        case .deleteEvent, .deleteReminder: return .red
        case .moveEvent: return .purple
        case .setReminderCompleted: return .teal
        }
    }

    /// A request that deletes anything looks like a deletion, wherever in it that is.
    static func symbol(_ r: RequestRecord) -> String {
        if deletes(r) { return "trash" }
        return mixed(r) ? "square.stack" : Describe.approved(r).first.map { symbol($0.operation) } ?? "questionmark"
    }

    static func color(_ r: RequestRecord) -> Color {
        if deletes(r) { return .red }
        return mixed(r) ? .indigo : Describe.approved(r).first.map { color($0.operation) } ?? .secondary
    }

    private static func mixed(_ r: RequestRecord) -> Bool { Set(Describe.approved(r).map { symbol($0.operation) }).count > 1 }
    private static func deletes(_ r: RequestRecord) -> Bool {
        Describe.approved(r).contains {
            switch $0.operation {
            case .deleteEvent, .deleteReminder: return true
            default: return false
            }
        }
    }

    /// Orange when it is not known whether the change was made.
    @MainActor static func outcomeColor(_ r: RequestRecord) -> Color { Describe.unclear(r) ? .orange : color(r.state) }

    static func color(_ s: RequestState) -> Color {
        switch s {
        case .pending, .applying: return .blue
        case .applied: return .green
        case .partiallyApplied: return .orange
        case .failed, .denied, .refused: return .red
        case .cancelled, .expired: return .secondary
        }
    }

    static func symbol(action: String) -> String {
        switch action {
        case "create": return "plus"
        case "delete": return "trash"
        case "move": return "arrow.right"
        case "complete": return "checkmark"
        case "uncomplete": return "circle"
        case "undo": return "arrow.uturn.backward"
        default: return "pencil"
        }
    }

    static func color(action: String) -> Color {
        switch action {
        case "create": return .green
        case "delete": return .red
        case "move": return .purple
        case "complete", "uncomplete": return .teal
        case "undo": return .secondary
        default: return .blue
        }
    }
}

/// Shown for an empty list: `content` when there is nothing, otherwise that cal-gate does not know yet.
struct EmptyList<Content: View>: View {
    @ObservedObject var model: GateModel
    /// What is listed, such as "requests".
    let name: String
    @ViewBuilder var content: Content

    var body: some View {
        switch model.unknown {
        case .loading: ProgressView("Checking for \(name)")
        case .unavailable:
            ContentUnavailableView {
                Label("Can't check for \(name)", systemImage: "bolt.horizontal.circle")
            } description: {
                Text(model.connected ? "The \(name) could not be loaded." : "cal-gate is not connected.")
            } actions: {
                if model.connected { Button("Try again") { model.dismissError() } }
            }
        case nil: content
        }
    }
}

/// List on the left and detail on the right, or a single full-size empty state when there is nothing to list.
/// Both panes fill the height; without that the split view shrinks them and the divider stops short.
struct ListDetail<ListContent: View, Detail: View, Empty: View>: View {
    let showsList: Bool
    var listWidth: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (280, 320, 440)
    @ViewBuilder var list: ListContent
    @ViewBuilder var detail: Detail
    @ViewBuilder var empty: Empty

    var body: some View {
        if showsList {
            HSplitView {
                list.frame(minWidth: listWidth.min, idealWidth: listWidth.ideal, maxWidth: listWidth.max, maxHeight: .infinity)
                detail.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            empty.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
