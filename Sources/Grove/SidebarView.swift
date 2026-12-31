import GroveCore
import SwiftUI

struct SidebarView: View {
    @ObservedObject var model: RepoModel
    @ObservedObject var account: AccountModel
    @State private var filter = ""
    /// Room for the toolbar, which lies on top.
    var topInset: CGFloat = 0
    @AppStorage("collapsedSections") private var collapsed = "tags"

    private func shown(_ name: String) -> Bool { filter.isEmpty || name.localizedCaseInsensitiveContains(filter) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(Theme.secondary)
                TextField("Filter branches and tags", text: $filter).textFieldStyle(.plain)
            }
            .font(.system(size: 12)).padding(.horizontal, 12).frame(height: 34)
            .overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let locals = model.localBranches.filter { shown($0.name) }
                    section("Local", "laptopcomputer", count: locals.count) { model.sheet = .createBranch(at: nil) } content: {
                        ForEach(locals) { refRow($0, title: $0.name) }
                    }
                    worktrees
                    remotes
                    if let project = model.project, model.isProjectSignedIn { pullRequests(project) }
                    let tags = model.refs.filter { $0.kind == .tag && shown($0.name) }
                    section("Tags", "tag", count: tags.count) {
                        if let sha = model.status.headSha { model.sheet = .createTag(at: sha) }
                    } content: { ForEach(tags) { refRow($0, title: $0.name) } }
                    section("Stashes", "tray.full", count: model.stashes.count) { model.sheet = .stash() } content: {
                        ForEach(model.stashes) { stash in
                            SidebarRow(icon: "tray", title: stash.message, selected: model.selection == .commit(stash.sha)) { model.reveal(stash.sha) }
                                .contextMenu { MenuItems(actions: model.actions(for: stash)) }
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .padding(.top, topInset).background(Theme.panel)
    }

    private func isCollapsed(_ id: String) -> Bool { filter.isEmpty && collapsed.split(separator: ",").contains(Substring(id.lowercased())) }
    private func toggle(_ id: String) {
        var set = Set(collapsed.split(separator: ",").map(String.init))
        if set.remove(id.lowercased()) == nil { set.insert(id.lowercased()) }
        collapsed = set.sorted().joined(separator: ",")
    }

    private func section<C: View>(_ title: String, _ icon: String, count: Int, add: @escaping () -> Void, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button { toggle(title) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed(title) ? "chevron.right" : "chevron.down").font(.system(size: 8, weight: .bold)).frame(width: 10)
                        Image(systemName: icon).frame(width: 16)
                        Text(title).fontWeight(.semibold)
                        Text("\(count)").foregroundStyle(Theme.secondary).monospacedDigit()
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button(action: add) { Image(systemName: "plus") }.buttonStyle(.borderless).help("New…").accessibilityLabel("New \(title)")
            }
            .font(.system(size: 12)).padding(.horizontal, 10).frame(height: 30)
            if !isCollapsed(title) { content() }
        }
        .padding(.top, 6)
    }

    private func refRow(_ ref: Ref, title: String) -> some View {
        SidebarRow(icon: ref.isHead ? "checkmark" : ref.kind == .tag ? "tag" : "arrow.triangle.branch", title: title, bold: ref.isHead,
                   ahead: ref.ahead, behind: ref.behind, doubleClick: { if !ref.isHead { model.checkout(ref) } }) { model.reveal(ref.sha) }
            .contextMenu { MenuItems(actions: model.actions(for: ref)) }
            .help(ref.kind == .local ? (ref.upstreamName.map { ref.upstreamGone ? "\($0) was deleted on the remote" : "Tracks \($0)" } ?? "Not on a remote") : ref.name)
    }

    private var worktrees: some View {
        let list = model.worktrees.filter { shown($0.name) || shown($0.branch ?? "") }
        return section("Worktrees", "folder", count: list.count) { model.sheet = .createWorktree() } content: {
            ForEach(list) { tree in
                if model.otherWorktrees.contains(tree) {
                    SidebarRow(icon: tree.isMissing ? "questionmark.folder" : tree.lockReason != nil ? "lock" : "folder", title: tree.name,
                               changes: model.worktreeStatus[tree.path]?.changedFileCount ?? 0, selected: model.selection == .worktree(tree.path),
                               doubleClick: { model.open(tree) }) { model.center = .graph; model.selection = .worktree(tree.path) }
                        .contextMenu { MenuItems(actions: model.actions(for: tree)) }
                        .help((tree.branch ?? "No branch checked out") + "\n" + (tree.path as NSString).abbreviatingWithTildeInPath)
                } else {
                    SidebarRow(icon: "checkmark", title: tree.name, bold: true, changes: model.status.changedFileCount) {
                        if model.status.isClean { if let sha = model.status.headSha { model.reveal(sha) } } else { model.center = .graph; model.selection = .workingCopy }
                    }
                    .help("The folder open in this tab")
                }
            }
        }
    }

    private var remotes: some View {
        section("Remote", "cloud", count: model.remotes.count) { model.sheet = .addRemote } content: {
            ForEach(model.remotes) { remote in
                let project = HostedProject(remoteURL: remote.url, servers: account.servers)
                SidebarRow(icon: project?.service == "GitHub" ? "cat" : "server.rack", title: remote.name, bold: true) {}
                    .help(remote.url)
                    .contextMenu {
                        Button("Fetch") { model.fetch() }
                        Button("Edit URL…") { model.sheet = .editRemote(remote) }
                        Button("Copy URL") { copyToClipboard(remote.url) }
                        if let project { Button("View on \(project.service)") { model.open(project.webURL.absoluteString) } }
                        Divider()
                        Button("Remove…", role: .destructive) { model.remove(remote) }
                    }
                ForEach(model.refs.filter { $0.kind == .remote && model.remote(of: $0) == remote.name && shown($0.name) }) { ref in
                    refRow(ref, title: String(ref.name.dropFirst(remote.name.count + 1))).padding(.leading, 14)
                }
            }
        }
    }

    private func pullRequests(_ project: HostedProject) -> some View {
        let list = model.pullRequests.filter { shown($0.title) }
        return section(project.request + "s", "arrow.triangle.pull", count: list.count) { model.sheet = .pullRequest() } content: {
            ForEach(list) { pr in
                SidebarRow(icon: pr.draft == true ? "pencil.circle" : "arrow.triangle.pull", title: "\(project.mark)\(pr.number) \(pr.title)") {
                    if model.commits.contains(where: { $0.sha == pr.head.sha }) { model.reveal(pr.head.sha) } else { model.open(pr.html_url) }
                }
                .help("\(pr.head.ref) → \(pr.base.ref), by \(pr.user.login)")
                .contextMenu {
                    Button("Open on \(project.service)") { model.open(pr.html_url) }
                    if let ref = model.refs.first(where: { $0.kind == .remote && $0.sha == pr.head.sha && $0.name.hasSuffix("/" + pr.head.ref) }) {
                        Button("Check Out \(pr.head.ref)") { model.checkout(ref) }
                    }
                    Button("Copy Link") { copyToClipboard(pr.html_url) }
                }
            }
        }
    }
}

struct SidebarRow: View {
    let icon: String
    let title: String
    var bold = false
    var ahead = 0
    var behind = 0
    /// Files with uncommitted changes.
    var changes = 0
    var selected = false
    var doubleClick: (() -> Void)?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button {
            if let doubleClick, NSApp.currentEvent?.clickCount == 2 { doubleClick() } else { action() }
        } label: { label }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 10)).foregroundStyle(bold ? Theme.accent : Theme.secondary).frame(width: 16)
            Text(title).lineLimit(1).truncationMode(.middle).fontWeight(bold ? .semibold : .regular)
            Spacer(minLength: 4)
            if changes > 0 {
                Text("\(changes)").foregroundStyle(Theme.warning).monospacedDigit()
                    .accessibilityLabel(changes == 1 ? "1 uncommitted change" : "\(changes) uncommitted changes")
            }
            if ahead > 0 { Text("\(ahead)↑").foregroundStyle(Theme.secondary).monospacedDigit() }
            if behind > 0 { Text("\(behind)↓").foregroundStyle(Theme.secondary).monospacedDigit() }
        }
        .font(.system(size: 12)).padding(.leading, 20).padding(.trailing, 6).frame(height: 25)
        .background(selected ? Theme.accent.opacity(0.2) : hovering ? Theme.border.opacity(0.5) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }
}
