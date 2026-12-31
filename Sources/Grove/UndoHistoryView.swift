import GroveCore
import SwiftUI

/// Recent actions in this folder, each with a way back.
struct UndoHistoryView: View {
    @ObservedObject var model: RepoModel
    @State private var expired = Set<UUID>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Undo History").font(.system(size: 15, weight: .semibold))
                Text("What you did in this folder with Grove, for up to 30 days. Undoing is listed too, so you can always go forward again. Pushes can't be undone here.")
                    .font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if model.history.isEmpty {
                    Placeholder(icon: "clock.arrow.circlepath", title: "Nothing to undo yet", message: "Commits, merges, resets, deleted branches and discarded changes will be listed here.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(model.history) { record in
                                UndoRow(record: record, isExpired: expired.contains(record.id), isBusy: model.busy != nil || model.operation != nil) { model.undo(record) }
                                Theme.border.frame(height: 1)
                            }
                        }
                    }
                }
            }
            .background(Theme.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).stroke(Theme.border) }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack {
                if let operation = model.operation { Text("Finish or abort the \(operation.rawValue) to undo something.").font(.system(size: 12)).foregroundStyle(Theme.secondary) }
                Spacer()
                Button("Done") { model.sheet = nil }.prominentButton().keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 600, height: 520)
        .onExitCommand { model.sheet = nil }
        .task(id: model.history) { expired = (try? await model.git.expired(model.history)) ?? [] }
    }
}

private struct UndoRow: View {
    let record: ActionRecord
    let isExpired: Bool
    let isBusy: Bool
    let undo: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(record.fullTitle).fontWeight(.medium).lineLimit(1).truncationMode(.middle).strikethrough(record.isUndone).help(record.fullTitle)
                    .foregroundStyle(record.isUndone ? Theme.secondary : Theme.text)
                let shown = record.details.prefix(3), more = record.details.count - shown.count
                Text((["\(record.date.relative)"] + shown + (more > 0 ? ["\(more) more"] : [])).joined(separator: "  ·  "))
                    .font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
                    .help(([record.date.full] + record.details).joined(separator: "\n"))
            }
            Spacer(minLength: 8)
            if record.isUndone { Text(record.kind == .undid ? "Redone" : "Undone").foregroundStyle(Theme.secondary) }
            else if isExpired { Text("Expired").foregroundStyle(Theme.secondary).help("Git has cleaned up the commits this needs") }
            else {
                Button(record.kind == .undid ? "Redo" : "Undo", action: undo).disabled(isBusy)
                    .accessibilityLabel("\(record.kind == .undid ? "Redo" : "Undo") \(record.title)")
            }
        }
        .font(.system(size: 12)).padding(.horizontal, 12).frame(height: 46)
        .accessibilityElement(children: .contain)
    }
}
