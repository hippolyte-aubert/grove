import AppKit
import GroveCore
import SwiftUI

/// One menu description, rendered as a SwiftUI context menu or an AppKit menu.
struct MenuAction: Identifiable {
    let id = UUID()
    var title: String
    var destructive = false
    var enabled = true
    var children: [MenuAction] = []
    var isDivider = false
    var action: () -> Void = {}

    static var divider: MenuAction { MenuAction(title: "", isDivider: true) }
}

struct MenuItems: View {
    let actions: [MenuAction]
    var body: some View {
        ForEach(actions) { item in
            if item.isDivider { Divider() }
            else if !item.children.isEmpty { Menu(item.title) { AnyView(MenuItems(actions: item.children)) } }
            else { Button(item.title, role: item.destructive ? .destructive : nil, action: item.action).disabled(!item.enabled) }
        }
    }
}

final class ActionMenuItem: NSMenuItem {
    private var handler: () -> Void = {}
    static func menu(_ actions: [MenuAction]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            if action.isDivider { menu.addItem(.separator()); continue }
            let item = ActionMenuItem(title: action.title, action: #selector(run), keyEquivalent: "")
            item.target = item
            item.handler = action.action
            item.isEnabled = action.enabled
            if !action.children.isEmpty { item.submenu = self.menu(action.children) }
            menu.addItem(item)
        }
        return menu
    }
    @objc private func run() { handler() }
}

func copyToClipboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

extension RepoModel {
    func actions(for ref: Ref) -> [MenuAction] {
        let current = status.branch ?? "HEAD"
        let elsewhere = worktree(using: ref)
        var list: [MenuAction] = []
        if let elsewhere { list.append(MenuAction(title: "Open Worktree \(elsewhere.name)") { self.open(elsewhere) }) }
        else if !ref.isHead {
            list.append(MenuAction(title: "Check Out \(ref.name)") { self.checkout(ref) })
            if canAddWorktree(for: ref) { list.append(MenuAction(title: "New Worktree for \(ref.name)…") { self.sheet = .createWorktree(branch: ref) }) }
        }
        if !ref.isHead, ref.kind != .tag {
            list += [MenuAction(title: "Merge \(ref.name) into \(current)") { self.merge(ref.name) },
                     MenuAction(title: "Rebase \(current) onto \(ref.name)") { self.rebase(onto: ref.name) }]
            if let head = headBranch {
                list.append(MenuAction(title: "Interactive Rebase \(current) onto \(ref.name)…", enabled: operation == nil) { self.planRebase(head, onto: ref) })
            }
        }
        list += [.divider, MenuAction(title: "New Branch from Here…") { self.sheet = .createBranch(at: ref.sha) }]
        switch ref.kind {
        case .local:
            list += [MenuAction(title: "Push") { self.push(ref) }]
            if ref.upstream != nil { list.append(MenuAction(title: "Force Push…", destructive: true) { self.confirmForcePush(ref) }) }
            if ref.isHead {
                list.append(MenuAction(title: "Pull") { self.pull() })
                if let project { list.append(MenuAction(title: "New \(project.request)…") { self.sheet = .pullRequest() }) }
            }
            list += [.divider, MenuAction(title: "Rename…") { self.sheet = .renameBranch(ref) },
                     MenuAction(title: "Delete…", destructive: true, enabled: !ref.isHead && elsewhere == nil) { self.delete(ref) }]
        case .remote:
            list += [.divider, MenuAction(title: "Delete from Remote…", destructive: true) { self.delete(ref) }]
        case .tag:
            list += [MenuAction(title: "Push Tag") { self.pushTag(ref) },
                     .divider, MenuAction(title: "Delete…", destructive: true) { self.delete(ref) }]
        }
        list += [.divider, MenuAction(title: "Copy Name") { copyToClipboard(ref.name) }]
        return list
    }

    /// What dropping `source` on `target` can do. Empty when the pair has nothing to offer.
    func dropActions(_ source: Ref, on target: Ref) -> [MenuAction] {
        guard source.id != target.id, source.sha != target.sha, source.kind != .tag, target.kind != .tag else { return [] }
        let targetIsBehind = History.contains(target.sha, in: source.sha, commits: commits)
        let sourceIsBehind = History.contains(source.sha, in: target.sha, commits: commits)
        // A branch that's checked out in another folder can only be changed there.
        let canMoveSource = source.kind == .local && worktree(using: source) == nil
        let canMoveTarget = target.kind == .local && worktree(using: target) == nil
        var list: [MenuAction] = []
        if canMoveTarget, !sourceIsBehind {
            if targetIsBehind {
                list += [MenuAction(title: "Fast-Forward \(target.name) to \(source.name)") { self.fastForward(target, to: source) },
                         MenuAction(title: "Merge \(source.name) into \(target.name) with a Merge Commit") { self.merge(source, into: target, noFastForward: true) }]
            } else {
                list.append(MenuAction(title: "Merge \(source.name) into \(target.name)") { self.merge(source, into: target) })
            }
        }
        if canMoveSource, !targetIsBehind {
            // With nothing of its own to replay, a rebase only moves the branch forward.
            list.append(sourceIsBehind
                ? MenuAction(title: "Fast-Forward \(source.name) to \(target.name)") { self.fastForward(source, to: target) }
                : MenuAction(title: "Rebase \(source.name) onto \(target.name)") { self.rebase(source, onto: target) })
        }
        if canMoveSource, !sourceIsBehind, operation == nil {
            list.append(MenuAction(title: "Interactive Rebase \(source.name) onto \(target.name)…") { self.planRebase(source, onto: target) })
        }
        if source.kind == .local, !sourceIsBehind, let project, isProjectSignedIn, let remote = defaultRemote {
            let remoteName = target.kind == .remote ? target.name : target.upstreamName
            if let remoteName, remoteName.hasPrefix(remote + "/"), remoteName != source.upstreamName {
                let base = String(remoteName.dropFirst(remote.count + 1))
                list += [.divider, MenuAction(title: "New \(project.request) from \(source.name) to \(base)…") { self.sheet = .pullRequest(head: source, base: base) }]
            }
        }
        return list
    }

    /// Several branches can share a commit, so each pair gets its own section or submenu.
    func dropActions(_ sources: [Ref], on targets: [Ref]) -> [MenuAction] {
        let pairs = sources.flatMap { source in targets.map { (source, $0, dropActions(source, on: $0)) } }.filter { !$0.2.isEmpty }
        if pairs.count == 1 { return pairs[0].2 }
        return pairs.map { MenuAction(title: "\($0.0.name) → \($0.1.name)", children: $0.2) }
    }

    func actions(for commit: Commit) -> [MenuAction] {
        if let stash = stashes.first(where: { $0.sha == commit.sha }) { return actions(for: stash) }
        let current = status.branch ?? "HEAD"
        let here = refsBySha[commit.sha] ?? []
        var list = here.map { ref in MenuAction(title: ref.name, children: actions(for: ref)) }
        if !list.isEmpty { list.append(.divider) }
        list += [
            MenuAction(title: "Check Out This Commit") { self.checkout(detached: commit.sha) },
            MenuAction(title: "New Branch Here…") { self.sheet = .createBranch(at: commit.sha) },
            MenuAction(title: "New Tag Here…") { self.sheet = .createTag(at: commit.sha) },
            MenuAction(title: "New Worktree Here…") { self.sheet = .createWorktree(at: commit.sha) },
            .divider,
            MenuAction(title: "Cherry-Pick onto \(current)") { self.cherryPick(commit) },
            MenuAction(title: "Revert") { self.revert(commit) },
            MenuAction(title: "Merge into \(current)") { self.merge(commit.sha) },
            MenuAction(title: "Rebase \(current) onto This") { self.rebase(onto: commit.sha) },
            MenuAction(title: "Interactive Rebase from Here…", enabled: canRebase(from: commit)) { self.planRebase(from: commit) },
            MenuAction(title: "Reset \(current) to Here", children: [
                MenuAction(title: "Soft: keep all changes staged") { self.reset(to: commit, mode: .soft) },
                MenuAction(title: "Mixed: keep changes, unstage them") { self.reset(to: commit, mode: .mixed) },
                MenuAction(title: "Hard: discard all changes…", destructive: true) { self.reset(to: commit, mode: .hard) },
            ]),
            .divider,
            MenuAction(title: "Copy Commit SHA") { copyToClipboard(commit.sha) },
            MenuAction(title: "Copy Message") { copyToClipboard(commit.subject) },
        ]
        if commit.sha == status.headSha {
            list.insert(MenuAction(title: "Undo Commit…") { self.undoLastCommit() }, at: list.count - 3)
        }
        if let project {
            list.append(MenuAction(title: "View on \(project.service)") { self.open(project.page(forCommit: commit.sha)) })
        }
        return list
    }

    func actions(for stash: Stash) -> [MenuAction] {
        [MenuAction(title: "Pop (Restore and Delete)") { self.pop(stash) },
         MenuAction(title: "Apply (Restore and Keep)") { self.apply(stash) },
         .divider, MenuAction(title: "Delete Stash…", destructive: true) { self.drop(stash) }]
    }

    func fileActions(for file: FileChange, source: DiffTarget.Source) -> [MenuAction] {
        var list: [MenuAction] = []
        switch source {
        case .unstaged:
            list += [MenuAction(title: "Stage") { self.stage([file]) },
                     MenuAction(title: "Stash File…") { self.sheet = .stash(only: file.path) },
                     MenuAction(title: "Discard Changes…", destructive: true) { self.discard([file]) }]
            if file.kind == .untracked {
                let ext = (file.path as NSString).pathExtension
                var options = [MenuAction(title: "Ignore This File") { self.ignore("/" + file.path) }]
                if !ext.isEmpty { options.append(MenuAction(title: "Ignore All .\(ext) Files") { self.ignore("*.\(ext)") }) }
                if !file.folder.isEmpty { options.append(MenuAction(title: "Ignore Folder \(file.folder)") { self.ignore("/" + file.folder + "/") }) }
                list.append(MenuAction(title: "Ignore", children: options))
            }
        case .staged:
            list += [MenuAction(title: "Unstage") { self.unstage([file]) },
                     MenuAction(title: "Stash File…") { self.sheet = .stash(only: file.path) }]
        case .commit, .worktree, .comparison: break
        }
        let tracked = file.kind != .untracked && file.kind != .added
        var sha: String?
        if case .commit(let s) = source { sha = s }
        var root = git.root
        switch source {
        case .worktree(let path, _), .comparison(let path, _): root = URL(fileURLWithPath: path)
        default:
            list += [.divider,
                     MenuAction(title: "File History", enabled: tracked || sha != nil) { self.center = .history(file.path) },
                     MenuAction(title: "Blame", enabled: (tracked || sha != nil) && file.kind != .deleted) { self.center = .blame(file.path, at: sha) },
                     .divider]
        }
        let url = root.appendingPathComponent(file.path)
        let exists = FileManager.default.fileExists(atPath: url.path)
        list += [MenuAction(title: "Open", enabled: exists) { NSWorkspace.shared.open(url) },
                 MenuAction(title: "Show in Finder", enabled: exists) { NSWorkspace.shared.activateFileViewerSelecting([url]) },
                 MenuAction(title: "Copy Path") { copyToClipboard(file.path) }]
        return list
    }
}
