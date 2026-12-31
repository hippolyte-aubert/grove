import GroveCore
import SwiftUI

struct RepoView: View {
    @ObservedObject var model: RepoModel
    @ObservedObject var account: AccountModel
    @FocusState private var searching: Bool
    @State private var sidebarWidth: CGFloat = 230

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                SidebarView(model: model, account: account, topInset: topInset).frame(minWidth: 170, idealWidth: 230, maxWidth: 420)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sidebarWidth = $0 }
                center.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                // One stable child: swapping the pane itself would make the split view resize the others.
                ZStack { detail }.padding(.top, topInset).background(Theme.panel).frame(minWidth: 280, idealWidth: 340, maxWidth: 560, maxHeight: .infinity)
            }
            .overlay(alignment: .top) {
                VStack(spacing: 0) {
                    toolbar
                    if let operation = model.operation { banner(operation) }
                }
            }
            statusBar
        }
        .sheet(item: $model.sheet) { RepoSheetView(sheet: $0, model: model, account: account).glassButtons() }
        .alert(model.confirmation?.title ?? "", isPresented: Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }),
               presenting: model.confirmation) { item in
            ForEach(Array(item.choices.enumerated()), id: \.offset) { _, choice in
                Button(choice.title, role: choice.destructive ? .destructive : nil, action: choice.action)
            }
            Button(item.choices.isEmpty ? "OK" : "Cancel", role: .cancel) {}
        } message: { Text($0.message) }
        .onChange(of: account.hosts) { Task { await model.loadHostedData() } }
    }

    // MARK: Toolbar

    private static let toolbarHeight: CGFloat = 60, bannerHeight: CGFloat = 42
    private var topInset: CGFloat { Self.toolbarHeight + (model.operation == nil ? 0 : Self.bannerHeight) }

    private var toolbar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(model.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                // Hugs its name, but cuts a long one off instead of running into the buttons.
                ViewThatFits(in: .horizontal) { branchMenu.fixedSize(); branchMenu }
            }
            // Over the sidebar, so the buttons start where the graph does.
            .frame(width: max(sidebarWidth - 12, 120), alignment: .leading)
            GlassGroup {
                HStack(spacing: 8) { tools }
            }
            .disabled(model.busy != nil)
            Spacer(minLength: 12)
            searchField
        }
        .padding(.horizontal, 14).frame(height: Self.toolbarHeight)
        // Catches clicks between the buttons, which would otherwise reach the rows underneath.
        .background { WindowDragArea() }
        .background { if !ToolbarBackdrop.isClear { Theme.panel.overlay(alignment: .bottom) { Theme.border.frame(height: 1) } } }
    }

    private var branchMenu: some View {
        Menu {
            ForEach(model.localBranches) { ref in
                Button { model.checkout(ref) } label: { if ref.isHead { Label(ref.name, systemImage: "checkmark") } else { Text(ref.name + (model.worktree(using: ref) == nil ? "" : " (open its worktree)")) } }.disabled(ref.isHead)
            }
            Divider()
            Button("New Branch…") { model.sheet = .createBranch(at: nil) }
        } label: {
            Label(model.status.branch ?? "Detached at \(model.status.headSha?.prefix(7) ?? "")", systemImage: "arrow.triangle.branch").lineLimit(1)
        }
        .menuStyle(.borderlessButton).font(.system(size: 12))
    }

    @ViewBuilder private var tools: some View {
        HStack(spacing: 0) {
            tool("Fetch", "arrow.down.circle.dotted", "Download new commits without changing your files") { model.fetch() }
            tool("Pull", "arrow.down.to.line", "Bring in remote commits (⇧⌘L)", badge: model.status.behind) { model.pull() }
                .contextMenu {
                    Button("Pull (Fast-Forward Only)") { model.pull(.fastForward) }
                    Button("Pull and Merge") { model.pull(.merge) }
                    Button("Pull and Rebase") { model.pull(.rebase) }
                }
            tool("Push", "arrow.up.to.line", "Send your commits (⇧⌘P)", badge: model.status.ahead) { model.push() }
                .contextMenu {
                    if let head = model.headBranch { Button("Force Push…", role: .destructive) { model.confirmForcePush(head) } }
                }
        }
        .glassSurface(14)
        HStack(spacing: 0) {
            tool("Branch", "arrow.triangle.branch", "New branch (⌘B)") { model.sheet = .createBranch(at: nil) }
            tool("Stash", "tray.and.arrow.down", "Set your changes aside", enabled: !model.status.isClean) { model.sheet = .stash() }
            tool("Pop", "tray.and.arrow.up", "Restore the latest stash", enabled: !model.stashes.isEmpty) { if let s = model.stashes.first { model.pop(s) } }
        }
        .glassSurface(14)
        HStack(spacing: 0) {
            tool("Undo", "arrow.uturn.backward", "Undo your last action", enabled: model.operation == nil && (model.status.headSha != nil || !model.history.isEmpty)) { model.undo() }
            tool("History", "clock.arrow.circlepath", "See recent actions and take them back (⌥⌘Z)") { model.sheet = .history }
        }
        .glassSurface(14)
    }

    private func tool(_ title: String, _ icon: String, _ help: String, badge: Int = 0, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        ToolButton(title: title, icon: icon, badge: badge, action: action).help(help).disabled(!enabled)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondary)
            TextField("Search commits", text: $model.search).textFieldStyle(.plain).focused($searching)
                .onSubmit { model.nextMatch() }
                .onExitCommand { model.search = ""; searching = false }
            if let matches = model.matches {
                Text(matches.isEmpty ? "None" : position(matches)).foregroundStyle(Theme.secondary).monospacedDigit()
                Button { model.nextMatch(backwards: true) } label: { Image(systemName: "chevron.up") }.accessibilityLabel("Previous match")
                Button { model.nextMatch() } label: { Image(systemName: "chevron.down") }.accessibilityLabel("Next match")
            }
        }
        .buttonStyle(.borderless).font(.system(size: 12)).padding(.horizontal, 12).frame(minWidth: 110, maxWidth: 250).frame(height: 32)
        .glassSurface(16)
        .overlay { RoundedRectangle(cornerRadius: 16).stroke(searching ? Theme.accent : .clear) }
        .background { Button("") { searching = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
    }

    private func position(_ matches: [String]) -> String {
        if case .commit(let sha) = model.selection, let i = matches.firstIndex(of: sha) { return "\(i + 1) of \(matches.count)" }
        return "\(matches.count)"
    }

    // MARK: Panes

    private func banner(_ operation: OngoingOperation) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
            Text(operation.title).fontWeight(.semibold)
            let left = model.status.conflicted.count
            Text(left > 0 ? "\(left) conflicted \(left == 1 ? "file" : "files") left to resolve" : "All conflicts resolved. Continue to finish.")
                .foregroundStyle(Theme.secondary)
            Spacer()
            Button("Abort…") { model.abortOperation() }
            if operation != .merge { Button("Skip Commit") { model.skipOperation() } }
            Button("Continue") { model.continueOperation() }.prominentButton().disabled(left > 0)
        }
        .font(.system(size: 12)).disabled(model.busy != nil).padding(.horizontal, 14).frame(height: Self.bannerHeight)
        .background(Theme.warning.opacity(0.14)).background(Theme.panel)
        .overlay(alignment: .bottom) { Theme.border.frame(height: 1) }
    }

    @ViewBuilder private var center: some View {
        // The graph stays alive underneath so its scroll position survives opening a diff.
        ZStack {
            if !model.loaded { ProgressView().padding(.top, topInset) }
            else if model.rows.isEmpty {
                Placeholder(icon: "point.topleft.down.to.point.bottomright.curvepath", title: "No commits yet",
                            message: "Add files to this folder, then stage and commit them to start the history.").padding(.top, topInset)
            } else { GraphTable(model: model, topInset: topInset).opacity(model.center == .graph ? 1 : 0).allowsHitTesting(model.center == .graph) }
            Group { switch model.center {
            case .graph: EmptyView()
            case .diff(let target): DiffView(model: model, target: target)
            case .conflict(let path): ConflictView(model: model, path: path)
            case .history(let path): HistoryView(model: model, path: path)
            case .blame(let path, _): BlameView(model: model, path: path)
            } }
            .padding(.top, topInset)
            if ToolbarBackdrop.isClear, model.center == .graph { ToolbarBackdrop().frame(height: topInset).frame(maxHeight: .infinity, alignment: .top) }
        }
        .background(Theme.background)
    }

    @ViewBuilder private var detail: some View {
        switch model.selection {
        case .commit: CommitDetailView(model: model)
        case .worktree(let path):
            if let tree = model.otherWorktrees.first(where: { $0.path == path }) { WorktreeDetailView(model: model, tree: tree) }
        default: WorkingCopyView(model: model)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let busy = model.busy {
                ProgressView().controlSize(.mini)
                Text(model.progress ?? "\(busy)…").lineLimit(1)
            } else if let notice = model.notice { Text(notice) }
            else if let head = model.headBranch {
                Text(head.upstreamName.map { upstream in
                    head.upstreamGone ? "\(upstream) was deleted on the remote"
                        : head.ahead + head.behind == 0 ? "In sync with \(upstream)" : "\(head.ahead) ahead, \(head.behind) behind \(upstream)"
                } ?? "\(head.name) isn't on a remote yet")
            }
            Spacer()
            Text(model.git.root.path).lineLimit(1).truncationMode(.head)
        }
        .font(.system(size: 11)).foregroundStyle(Theme.secondary).padding(.horizontal, 14).frame(height: 26)
        .background(Theme.chrome)
        .overlay(alignment: .top) { Theme.border.frame(height: 1) }
    }
}

struct ToolButton: View {
    let title: String
    let icon: String
    var badge = 0
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 15)).frame(height: 18)
                    .overlay(alignment: .topTrailing) {
                        if badge > 0 {
                            Text("\(badge)").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.background).padding(.horizontal, 4)
                                .background(Theme.accent, in: Capsule()).fixedSize().offset(x: 13, y: -4)
                        }
                    }
                Text(title).font(.system(size: 11))
            }
            .frame(width: 54, height: 44)
            .background(hovering && enabled ? Theme.border.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 11).inset(by: 3))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.4).onHover { hovering = $0 }
        .accessibilityLabel(badge > 0 ? "\(title), \(badge) commits" : title)
    }
}
