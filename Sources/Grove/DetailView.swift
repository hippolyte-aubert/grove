import GroveCore
import SwiftUI

struct FileRow: View {
    @ObservedObject var model: RepoModel
    let file: FileChange
    let source: DiffTarget.Source
    var quick: (String, () -> Void)?
    @State private var hovering = false

    private var isOpen: Bool { model.center == .diff(DiffTarget(file: file, source: source)) }

    private func open() { model.center = .diff(DiffTarget(file: file, source: source)) }

    var body: some View {
        Button(action: open) { label }
            .buttonStyle(.plain)
            .overlay(alignment: .trailing) {
                // Beside the row's button rather than inside it: nested buttons don't receive clicks.
                if let quick, hovering { Button(quick.0, action: quick.1).controlSize(.small).padding(.trailing, 10) }
            }
            .onHover { hovering = $0 }
            .contextMenu { MenuItems(actions: model.fileActions(for: file, source: source)) }
            .help(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(file.path), \(file.kind.label)")
            .accessibilityAction(.default, open)
            .accessibilityAction(named: quick?.0 ?? "Open") { if let quick { quick.1() } else { open() } }
    }

    private var label: some View {
        HStack(spacing: 7) {
            Image(systemName: file.kind.symbol).font(.system(size: 11)).foregroundStyle(file.kind.color).frame(width: 15)
            Text(file.name).lineLimit(1).layoutPriority(1)
            Text(file.folder).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 4)
            if let a = file.additions, let d = file.deletions {
                Text("+\(a)").foregroundStyle(Theme.added)
                Text("−\(d)").foregroundStyle(Theme.removed)
            }
        }
        .font(.system(size: 12)).monospacedDigit().padding(.horizontal, 6).frame(height: 27)
        .background(isOpen ? Theme.accent.opacity(0.22) : hovering ? Theme.border.opacity(0.5) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }
}

struct SectionBar<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack { Text(title).fontWeight(.semibold); Spacer(); trailing }
            .font(.system(size: 12)).controlSize(.small).padding(.horizontal, 12).frame(height: 32)
            .background(Theme.chrome.opacity(0.6))
    }
}

struct WorkingCopyView: View {
    @ObservedObject var model: RepoModel
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            VSplitView {
                fileLists.frame(minHeight: 180, maxHeight: .infinity)
                form.frame(minHeight: 170, idealHeight: 210, maxHeight: 230)
            }
        }
        .background(Theme.panel)
    }

    private var fileLists: some View {
        let status = model.status
        return VStack(spacing: 0) {
            if !status.conflicted.isEmpty {
                SectionBar(title: "Conflicts (\(status.conflicted.count))") { EmptyView() }
                ScrollView { LazyVStack(spacing: 0) { ForEach(status.conflicted) { conflictRow($0) } } }.frame(maxHeight: 150)
            }
            SectionBar(title: "Unstaged (\(status.unstaged.count))") {
                if !status.unstaged.isEmpty {
                    Button("Discard All…") { model.discard(status.unstaged) }
                    Button("Stage All") { model.stage(status.unstaged) }
                }
            }
            list(status.unstaged, .unstaged, empty: "No unstaged changes") { file in ("Stage", { model.stage([file]) }) }
            SectionBar(title: "Staged (\(status.staged.count))") {
                if !status.staged.isEmpty { Button("Unstage All") { model.unstage(status.staged) } }
            }
            list(status.staged, .staged, empty: "Stage files to include them in the next commit") { file in ("Unstage", { model.unstage([file]) }) }
        }
    }

    private func list(_ files: [FileChange], _ source: DiffTarget.Source, empty: String,
                      quick: @escaping (FileChange) -> (String, () -> Void)) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if files.isEmpty {
                    Text(empty).font(.system(size: 12)).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                ForEach(files) { FileRow(model: model, file: $0, source: source, quick: quick($0)) }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func conflictRow(_ file: FileChange) -> some View {
        Button { model.center = .conflict(file.path) } label: { HStack(spacing: 7) {
            Image(systemName: file.kind.symbol).foregroundStyle(file.kind.color).frame(width: 15)
            Text(file.name).lineLimit(1)
            Text(file.folder).foregroundStyle(Theme.secondary).lineLimit(1)
            Spacer()
        }
        .font(.system(size: 12)).padding(.horizontal, 6).frame(height: 27)
        .background(model.center == .conflict(file.path) ? Theme.accent.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
        .contentShape(Rectangle()) }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Resolve…") { model.center = .conflict(file.path) }
            Button("Use Current Version") { model.resolve(file.path, ours: true) }
            Button("Use Incoming Version") { model.resolve(file.path, ours: false) }
            Button("Mark as Resolved") { model.markResolved(file.path) }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                let subject = model.message.split(separator: "\n", omittingEmptySubsequences: false).first?.count ?? 0
                Text("Commit message").fontWeight(.semibold)
                Spacer()
                if subject > 50 {
                    Text("Subject: \(subject)").foregroundStyle(subject > 72 ? Theme.warning : Theme.secondary).monospacedDigit()
                        .help("Subjects longer than 72 characters get cut off in many tools")
                }
            }
            TextEditor(text: $model.message)
                .font(.system(size: 13)).scrollContentBackground(.hidden).padding(6).focused($editing)
                .background(Theme.background, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).stroke(editing ? Theme.accent : Theme.border) }
                .overlay(alignment: .topLeading) {
                    if model.message.isEmpty {
                        Text("Summary, then an optional description").foregroundStyle(Theme.secondary).font(.system(size: 13))
                            .padding(.leading, 11).padding(.top, 6).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("Commit message")
            HStack(spacing: 8) {
                Toggle("Amend", isOn: $model.amend).toggleStyle(.checkbox).disabled(model.status.headSha == nil || model.operation != nil)
                    .fixedSize().help("Replace the last commit instead of adding a new one")
                Spacer()
                Button(commitTitle) { model.commit() }
                    .prominentButton().keyboardShortcut(.return, modifiers: .command).disabled(!model.canCommit)
                    .help("Commit (⌘↩)")
                Menu { Button("Commit and Push") { model.commit(thenPush: true) }.disabled(!model.canCommit || model.defaultRemote == nil) } label: { EmptyView() }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More commit options")
            }
        }
        .font(.system(size: 12)).padding(12)
    }

    private var commitTitle: String {
        if model.amend { return "Amend Commit" }
        let n = model.status.staged.count
        return n == 0 ? "Commit" : n == 1 ? "Commit 1 File" : "Commit \(n) Files"
    }
}

struct CommitDetailView: View {
    @ObservedObject var model: RepoModel

    var body: some View {
        if let detail = model.detail {
            let commit = Commit(sha: detail.sha, parents: detail.parents, author: detail.author, email: detail.email, subject: subject(detail))
            let isStash = model.stashes.contains { $0.sha == detail.sha }
            let new = isStash ? model.stashedNewFiles : nil, count = detail.files.count + (new?.files.count ?? 0)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(subject(detail)).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                        let body = detail.message.split(separator: "\n", maxSplits: 1).dropFirst().first.map { $0.trimmingCharacters(in: .newlines) } ?? ""
                        if !body.isEmpty { Text(body).textSelection(.enabled) }
                        HStack(spacing: 8) {
                            AvatarView(name: detail.author, email: detail.email)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(detail.author).fontWeight(.medium)
                                Text(detail.authorDate.full).foregroundStyle(Theme.secondary)
                            }
                            .help(detail.email)
                        }
                        if detail.committer != detail.author {
                            Text("Committed by \(detail.committer), \(detail.commitDate.full)").foregroundStyle(Theme.secondary)
                        }
                        HStack(spacing: 6) {
                            Button(String(detail.sha.prefix(10))) { copyToClipboard(detail.sha); model.flash("SHA copied") }.help("Copy the full SHA")
                            // A stash's other parents are git's own bookkeeping.
                            ForEach(isStash ? Array(detail.parents.prefix(1)) : detail.parents, id: \.self) { parent in
                                Button("Parent \(parent.prefix(7))") { model.reveal(parent) }
                            }
                        }
                        .buttonStyle(.link).font(.system(size: 11, design: .monospaced))
                    }
                    .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                .frame(maxHeight: 230).fixedSize(horizontal: false, vertical: true)
                SectionBar(title: count == 1 ? "1 changed file" : "\(count) changed files") {
                    Menu("Actions") { MenuItems(actions: model.actions(for: commit)) }.tint(Theme.text).fixedSize()
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(detail.files) { FileRow(model: model, file: $0, source: .commit(detail.sha)) }
                        if let new { ForEach(new.files) { FileRow(model: model, file: $0, source: .commit(new.commit)) } }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .background(Theme.panel)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.panel)
        }
    }

    private func subject(_ d: CommitDetail) -> String { String(d.message.split(separator: "\n").first ?? "(no message)") }
}

struct AvatarView: View {
    let name: String
    let email: String
    var size: CGFloat = 28
    var body: some View {
        if let image = AvatarStore.shared.image(for: email) {
            Image(nsImage: image).resizable().frame(width: size, height: size).clipShape(Circle())
        } else {
            Text(AvatarStore.initials(name)).font(.system(size: size * 0.38, weight: .bold)).foregroundStyle(Theme.background)
                .frame(width: size, height: size).background(Theme.accent, in: Circle())
        }
    }
}
