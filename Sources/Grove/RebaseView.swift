import GroveCore
import SwiftUI

extension RebasePlan.Action {
    var title: String {
        switch self {
        case .keep: "Keep"
        case .squash: "Squash"
        case .fixup: "Fixup"
        case .drop: "Drop"
        }
    }
    var icon: String {
        switch self {
        case .keep: "circle.fill"
        case .squash: "arrow.turn.right.down"
        case .fixup: "arrow.down"
        case .drop: "xmark"
        }
    }
    var color: Color {
        switch self {
        case .keep: Theme.accent
        case .squash, .fixup: Theme.warning
        case .drop: Theme.removed
        }
    }
    var help: String {
        switch self {
        case .keep: "Keep as its own commit (K)"
        case .squash: "Combine with the commit below, joining both messages (S)"
        case .fixup: "Combine with the commit below, without this message (F)"
        case .drop: "Remove from the branch (D)"
        }
    }
    init?(key: Character) {
        switch key {
        case "k", "p": self = .keep
        case "s": self = .squash
        case "f": self = .fixup
        case "d": self = .drop
        default: return nil
        }
    }
}

/// Plans an interactive rebase. Commits are listed newest first, like the graph.
struct RebaseView: View {
    @ObservedObject var model: RepoModel
    @State var plan: RebasePlan
    @State private var selection = Set<String>()
    @FocusState private var focus: Pane?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.controlActiveState) private var windowState

    private enum Pane { case list, message }

    private var ids: [String] { plan.steps.reversed().map(\.id) }
    private var selected: RebasePlan.Step? { selection.count == 1 ? plan.steps.first { selection.contains($0.id) } : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Rebase \(plan.branch?.name ?? "detached HEAD")" + (plan.onto.map { " onto \($0)" } ?? "")).font(.system(size: 15, weight: .semibold))
                Text("Newest first. Drag to reorder. Nothing changes until you click Rebase.").foregroundStyle(Theme.secondary)
            }
            actions
            list
            message.frame(height: 128)
            notes
            HStack {
                Text(plan.problem ?? summary).foregroundStyle(plan.problem == nil ? Theme.secondary : Theme.removed).lineLimit(2)
                Spacer()
                Button("Reset") { plan.reset() }.disabled(!canReset)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rebase") { dismiss(); model.rebase(plan) }.prominentButton().keyboardShortcut(.defaultAction).disabled(!plan.isChanged || plan.problem != nil)
            }
        }
        .font(.system(size: 12)).padding(20).frame(width: 660, height: 600)
        .onAppear { selection = Set(ids.prefix(1)); focus = .list }
    }

    private var canReset: Bool {
        var fresh = plan
        fresh.reset()
        return fresh != plan
    }

    private var summary: String {
        let before = plan.steps.count, after = plan.resultCount
        if !plan.isChanged { return "No changes yet" }
        return before == after ? "\(after) \(after == 1 ? "commit" : "commits")" : "\(before) commits become \(after)"
    }

    // MARK: Commits

    private var actions: some View {
        HStack(spacing: 6) {
            ForEach(RebasePlan.Action.allCases, id: \.self) { action in
                Button { plan.set(action, for: selection) } label: { Label(action.title, systemImage: action.icon) }.help(action.help)
            }
            Spacer()
            Button { move(up: true) } label: { Image(systemName: "chevron.up") }.help("Move up (⌥↑)").accessibilityLabel("Move up")
                .keyboardShortcut(.upArrow, modifiers: .option)
            Button { move(up: false) } label: { Image(systemName: "chevron.down") }.help("Move down (⌥↓)").accessibilityLabel("Move down")
                .keyboardShortcut(.downArrow, modifiers: .option)
        }
        .disabled(selection.isEmpty)
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(plan.steps.reversed()) { step in
                RebaseRow(step: step, message: plan.message(for: step.id), reworded: plan.isReworded(step.id),
                          highlighted: selection.contains(step.id) && focus == .list && windowState != .inactive).listRowSeparator(.hidden)
            }
            .onMove { source, destination in
                var order = ids
                order.move(fromOffsets: source, toOffset: destination)
                plan.reorder(order.reversed())
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Theme.background)
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(Theme.border) }
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .focused($focus, equals: .list)
        // Only while the list has the focus, so typing a message isn't affected.
        .onKeyPress(phases: .down) { press in
            guard press.modifiers.isEmpty, let key = press.characters.lowercased().first else { return .ignored }
            if key == "r", selected?.action == .keep { focus = .message; return .handled }
            guard let action = RebasePlan.Action(key: key) else { return .ignored }
            plan.set(action, for: selection)
            return .handled
        }
        .contextMenu(forSelectionType: String.self) { ids in
            ForEach(RebasePlan.Action.allCases, id: \.self) { action in Button(action.title) { plan.set(action, for: ids) } }
        }
    }

    /// Moves the selected commits one place, keeping their order.
    private func move(up: Bool) {
        var order = up ? ids : ids.reversed()
        for i in order.indices.dropFirst() where selection.contains(order[i]) && !selection.contains(order[i - 1]) { order.swapAt(i, i - 1) }
        plan.reorder(up ? order.reversed() : order)
    }

    // MARK: Message

    @ViewBuilder private var message: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Commit message").font(.system(size: 12, weight: .medium))
            if let step = selected, step.action == .keep {
                TextEditor(text: Binding(get: { plan.message(for: step.id) }, set: { plan.setMessage($0, for: step.id) }))
                    .font(.system(size: 13)).focused($focus, equals: .message).id(step.id)
                    .accessibilityLabel("Commit message")
                    .overlay { RoundedRectangle(cornerRadius: 5).stroke(Theme.border) }
            } else {
                Text(explanation).foregroundStyle(Theme.secondary).padding(.top, 4)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var explanation: String {
        guard let step = selected else { return selection.isEmpty ? "Select a commit to change its message." : "\(selection.count) commits selected" }
        let target = plan.destination(of: step.id)?.commit.subject
        return switch step.action {
        case .drop: "This commit will be removed from the branch."
        case .squash: target.map { "Combined with “\($0)”. Select that commit to edit the joined message." } ?? "There's no older commit to combine with."
        case .fixup: target.map { "Combined with “\($0)”. This commit's message is left out." } ?? "There's no older commit to combine with."
        case .keep: ""
        }
    }

    @ViewBuilder private var notes: some View {
        let pushed = plan.rewritten.filter(\.isPushed).count
        if pushed > 0 {
            Label("\(pushed) of the commits this changes \(pushed == 1 ? "is" : "are") already on a remote. You'd need to force push, and anyone else using the branch would have to reset theirs.",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
        }
        if !model.status.isClean {
            Label("Your uncommitted changes are set aside first, then put back.", systemImage: "tray.and.arrow.down").foregroundStyle(Theme.secondary)
        }
    }
}

private struct RebaseRow: View {
    let step: RebasePlan.Step
    let message: String
    let reworded: Bool
    /// Selected in the focused list, where the background is the system's accent colour.
    let highlighted: Bool

    private var kept: Bool { step.action == .keep }
    private var subject: String { kept ? message.split(separator: "\n").first.map(String.init) ?? "" : step.commit.subject }
    private var quiet: Color { highlighted ? .white.opacity(0.8) : Theme.secondary }
    private func tint(_ color: Color) -> Color { highlighted ? .white : color }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: step.action.icon).font(.system(size: kept ? 7 : 11, weight: .semibold))
                .foregroundStyle(tint(step.action.color)).frame(width: 16)
                .padding(.leading, step.action == .squash || step.action == .fixup ? 14 : 0)
            Text(subject).lineLimit(1).strikethrough(step.action == .drop).foregroundStyle(kept ? tint(Theme.text) : quiet)
            if !kept { badge(step.action.title, step.action.color) } else if reworded { badge("Reworded", Theme.accent) }
            Spacer(minLength: 8)
            if step.isPushed { Image(systemName: "cloud").foregroundStyle(quiet).help("Already on a remote") }
            Text(step.commit.author).foregroundStyle(quiet).lineLimit(1)
            Text(step.commit.shortSha).font(Theme.mono).foregroundStyle(quiet)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(step.action.title), \(subject), \(step.commit.author)")
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(tint(color)).padding(.horizontal, 6).padding(.vertical, 1)
            .background(tint(color).opacity(0.18), in: Capsule()).fixedSize()
    }
}
