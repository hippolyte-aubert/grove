import AppKit
import GroveCore
import SwiftUI

func openInTerminal(_ folder: URL) {
    guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
    NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
}

// MARK: - Actions

extension RepoModel {
    /// The other folder that has this branch, or the local copy of this remote branch, checked out.
    func worktree(using ref: Ref) -> Worktree? {
        ref.kind == .tag ? nil : otherWorktrees.first { $0.branch == ref.localName }
    }

    /// A branch can be checked out in one folder only. A remote branch gets a new local one, so that name must be free.
    func canAddWorktree(for ref: Ref) -> Bool {
        switch ref.kind {
        case .local: !ref.isHead && worktree(using: ref) == nil
        case .remote: !localBranches.contains { $0.name == ref.localName }
        case .tag: false
        }
    }

    func open(_ tree: Worktree) {
        guard !tree.isMissing else { selection = .worktree(tree.path); return }
        Task { await AppModel.shared.openRepository(tree.url) }
    }

    func addWorktree(at folder: URL, _ source: GitRepository.WorktreeSource, thenOpen: Bool) {
        perform("Creating \(folder.lastPathComponent)", done: "Created \(folder.lastPathComponent)", failure: "Couldn't create the worktree") { [git] in
            try await git.addWorktree(at: folder, source)
            if thenOpen { await AppModel.shared.openRepository(folder) }
        }
    }

    func compare(_ tree: Worktree) {
        center = .graph
        selection = .worktree(tree.path)
        comparing = true
    }

    func unlock(_ tree: Worktree) {
        let reason = tree.lockReason.flatMap { $0.isEmpty ? nil : "The reason given: \($0). " } ?? ""
        confirm("Unlock “\(tree.name)”?", reason + "Something may still be using this folder. Unlocking lets it be removed.", button: "Unlock") { [self] in
            perform("Unlocking \(tree.name)", done: "Unlocked \(tree.name)") { [git] in try await git.unlockWorktree(tree) }
        }
    }

    /// Finds out what would go with the folder, then asks.
    func remove(_ tree: Worktree) {
        perform("Checking \(tree.name)", failure: "Couldn't check that worktree") { [self] in
            let removal = try await git.removal(of: tree)
            var notes: [String] = []
            if tree.isMissing {
                notes.append("Its folder isn't at \((tree.path as NSString).abbreviatingWithTildeInPath). If it's on a disk that isn't connected, connect that instead.")
            } else {
                notes.append("The folder moves to the Trash.")
                if removal.changedFiles > 0 { notes.append("\(removal.changedFiles == 1 ? "1 file" : "\(removal.changedFiles) files") with uncommitted changes will go with it.") }
                if !removal.ignored.isEmpty {
                    let more = removal.ignored.count - 3
                    notes.append("So will ignored files: \(removal.ignored.prefix(3).joined(separator: ", "))\(more > 0 ? " and \(more) more" : "").")
                }
            }
            if removal.unreachableCommits > 0 {
                notes.append("\(removal.unreachableCommits == 1 ? "1 commit there isn't" : "\(removal.unreachableCommits) commits there aren't") on any branch and will be lost. To keep that work, cancel and create a branch first.")
            }
            if let branch = tree.branch { notes.append("The branch \(branch) and its commits stay.") }
            confirm(tree.isMissing ? "Forget “\(tree.name)”?" : "Remove “\(tree.name)”?", notes.joined(separator: " "),
                    button: tree.isMissing ? "Forget" : "Move to Trash") { [self] in
                perform("Removing \(tree.name)", done: tree.isMissing ? "Forgot \(tree.name)" : "Removed \(tree.name)", failure: "Couldn't remove “\(tree.name)”") { [git] in
                    try await git.removeWorktree(tree)
                    let app = AppModel.shared
                    if let tab = app.tabs.first(where: { tree.isAt($0.git.root) }) { app.close(tab) }
                    app.forget(tree.path)
                }
            }
        }
    }

    func actions(for tree: Worktree) -> [MenuAction] {
        let here = !tree.isMissing
        var list = [MenuAction(title: "Open in New Tab", enabled: here) { self.open(tree) },
                    MenuAction(title: "Compare with \(status.branch ?? "This Folder")", enabled: here && tree.head != nil) { self.compareBase = nil; self.compare(tree) },
                    .divider,
                    MenuAction(title: "Show in Finder", enabled: here) { NSWorkspace.shared.activateFileViewerSelecting([tree.url]) },
                    MenuAction(title: "Open in Terminal", enabled: here) { openInTerminal(tree.url) },
                    MenuAction(title: "Copy Path") { copyToClipboard(tree.path) },
                    .divider]
        if tree.lockReason != nil { list.append(MenuAction(title: "Unlock…") { self.unlock(tree) }) }
        list.append(MenuAction(title: tree.isMissing ? "Forget…" : "Remove…", destructive: true, enabled: !tree.isMain && tree.lockReason == nil) { self.remove(tree) })
        return list
    }
}

// MARK: - Details

/// What another folder of this repository is up to. Read-only: changes are made from its own tab.
struct WorktreeDetailView: View {
    @ObservedObject var model: RepoModel
    let tree: Worktree

    private var status: WorkingStatus { model.worktreeStatus[tree.path] ?? WorkingStatus() }

    var body: some View {
        VStack(spacing: 0) {
            header
            if tree.isMissing {
                Placeholder(icon: "questionmark.folder", title: "This folder is missing",
                            message: "It was moved or deleted, or it's on a disk that isn't connected. Choose Forget in Actions if it's gone for good.")
            } else {
                Picker("Show", selection: $model.comparing) {
                    Text("Uncommitted (\(status.changedFileCount))").tag(false)
                    Text("Compare").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.bottom, 10)
                if model.comparing { comparison } else { uncommitted }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top).background(Theme.panel)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tree.name).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
            Label(tree.branch ?? tree.head.map { "No branch, at \($0.prefix(7))" } ?? "No commits yet", systemImage: "arrow.triangle.branch").lineLimit(1)
            Label((tree.path as NSString).abbreviatingWithTildeInPath, systemImage: "folder").foregroundStyle(Theme.secondary)
                .lineLimit(1).truncationMode(.middle).help(tree.path)
            if let reason = tree.lockReason {
                Label(reason.isEmpty ? "Locked" : "Locked: \(reason)", systemImage: "lock").foregroundStyle(Theme.secondary).lineLimit(2)
            }
            HStack {
                Button("Open in New Tab") { model.open(tree) }.prominentButton().disabled(tree.isMissing)
                Menu("Actions") { MenuItems(actions: Array(model.actions(for: tree).dropFirst())) }.tint(Theme.text).fixedSize()
            }
            .padding(.top, 2)
        }
        .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(14)
    }

    private var uncommitted: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if model.worktreeStatus[tree.path] == nil { ProgressView().controlSize(.small).padding(20) }
                else if status.isClean { note("Everything here is committed.") }
                if !status.conflicted.isEmpty {
                    SectionBar(title: "Conflicts (\(status.conflicted.count))") { EmptyView() }
                    ForEach(status.conflicted) { FileRow(model: model, file: $0, source: .worktree(tree.path, staged: false)) }
                }
                if !status.unstaged.isEmpty {
                    SectionBar(title: "Unstaged (\(status.unstaged.count))") { EmptyView() }
                    ForEach(status.unstaged) { FileRow(model: model, file: $0, source: .worktree(tree.path, staged: false)) }
                }
                if !status.staged.isEmpty {
                    SectionBar(title: "Staged (\(status.staged.count))") { EmptyView() }
                    ForEach(status.staged) { FileRow(model: model, file: $0, source: .worktree(tree.path, staged: true)) }
                }
            }
        }
    }

    private var baseName: String { model.refs.first { $0.id == model.compareBase }?.name ?? model.status.branch ?? "this folder" }

    private var comparison: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("With")
                    Picker("Compare with", selection: $model.compareBase) {
                        Text(model.status.branch ?? "This folder's commit").tag(String?.none)
                        ForEach(model.localBranches.filter { !$0.isHead && $0.name != tree.branch }) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                }
                if let result = model.comparison {
                    Text(result.ahead + result.behind == 0 ? "On the same commit as \(baseName)." : "\(count(result.ahead)) ahead of \(baseName), \(result.behind) behind.")
                    Text("The files show all work done here since the two split, committed or not.").foregroundStyle(Theme.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 10)
            if let result = model.comparison {
                SectionBar(title: result.files.count == 1 ? "1 changed file" : "\(result.files.count) changed files") { EmptyView() }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if result.files.isEmpty { note("No differences since they split.") }
                        ForEach(result.files) { FileRow(model: model, file: $0, source: .comparison(tree.path, since: result.base)) }
                    }
                }
            } else if tree.head == nil || model.status.headSha == nil { note("There are no commits to compare yet.") }
            else { ProgressView().controlSize(.small).padding(20) }
        }
    }

    private func count(_ n: Int) -> String { n == 1 ? "1 commit" : "\(n) commits" }
    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Theme.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
}

// MARK: - New worktree

struct NewWorktreeView: View {
    @ObservedObject var model: RepoModel
    let sha: String?
    @State private var usesExisting: Bool
    @State private var branchID: String
    @State private var name = ""
    @State private var parent: URL
    @AppStorage("openNewWorktrees") private var openAfter = true

    init(model: RepoModel, branch: Ref?, sha: String?) {
        self.model = model
        self.sha = sha
        _usesExisting = State(initialValue: branch != nil)
        _branchID = State(initialValue: branch?.id ?? model.refs.first(where: model.canAddWorktree)?.id ?? "")
        _parent = State(initialValue: Self.mainFolder(model).deletingLastPathComponent())
    }

    private static func mainFolder(_ model: RepoModel) -> URL { model.worktrees.first { $0.isMain }?.url ?? model.git.root }

    private var available: [Ref] { model.refs.filter(model.canAddWorktree) }
    private var branch: Ref? { available.first { $0.id == branchID } }
    private var newName: String { name.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-") }
    /// Beside the repository, such as `orchard-feature-login`.
    private var folder: URL {
        let suffix = (usesExisting ? branch?.localName ?? "" : newName).replacingOccurrences(of: "/", with: "-")
        return parent.appendingPathComponent("\(Self.mainFolder(model).lastPathComponent)-\(suffix)")
    }
    private var start: String? { sha ?? model.status.headSha }

    var body: some View {
        let isNamed = usesExisting ? branch != nil : !newName.isEmpty
        let isTaken = isNamed && FileManager.default.fileExists(atPath: folder.path)
        SheetFrame(title: "New Worktree", button: "Create Worktree", enabled: isNamed && !isTaken && start != nil) {
            if usesExisting { if let branch { model.addWorktree(at: folder, .existing(branch), thenOpen: openAfter) } }
            else if let start { model.addWorktree(at: folder, .newBranch(newName, at: start), thenOpen: openAfter) }
        } content: {
            Text("A second folder for this repository with its own branch, so work in one doesn't disturb the other.")
                .foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Branch", selection: $usesExisting) {
                Text("New Branch").tag(false)
                Text("Existing Branch").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            if usesExisting {
                if available.isEmpty { Text("Every branch is already checked out in a folder.").foregroundStyle(Theme.secondary) }
                else { Picker("Branch", selection: $branchID) { ForEach(available) { Text($0.name).tag($0.id) } }.labelsHidden() }
            } else {
                Field(label: "Branch name", prompt: "feature/login", text: $name)
                Text(start == nil ? "Make a first commit before adding worktrees." : "Starts from \(sha.map { String($0.prefix(7)) } ?? model.status.branch ?? "the current commit").")
                    .foregroundStyle(Theme.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Folder").font(.system(size: 12, weight: .medium))
                HStack {
                    Text((isNamed ? folder : parent).path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.head).help(folder.path)
                    Spacer()
                    Button("Choose…") { if let url = AppModel.shared.chooseFolder("Choose", canCreate: true) { parent = url } }
                }
                if isTaken { Text("There's already something at that location.").foregroundStyle(Theme.warning) }
            }
            Toggle("Open in a new tab", isOn: $openAfter)
        }
    }
}
