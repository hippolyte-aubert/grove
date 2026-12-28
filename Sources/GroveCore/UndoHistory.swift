import Foundation

/// An action to list in the undo history, and what taking it back involves.
public struct UndoableAction: Sendable {
    /// How the checked-out branch goes back: `soft` and `mixed` leave files alone, `keep` changes
    /// them too but refuses to overwrite uncommitted work. These are git's own reset modes.
    public enum Move: String, Codable, Sendable { case soft, mixed, keep }
    public enum Saves: Sendable {
        case nothing
        /// Every uncommitted change that a hard reset to this commit would destroy.
        case everything(target: String)
        /// These files as they are now.
        case files([String])
    }
    public var title: String
    public var move = Move.keep
    public var saves = Saves.nothing
    public var rename: BranchRename?
    /// Switching branches is only worth listing when it leaves commits behind that no branch has.
    public var isCheckout = false
    var kind = ActionRecord.Kind.done
    var undoes: UUID?
    var broughtChangesBack = false

    public init(_ title: String, move: Move = .keep, saves: Saves = .nothing, rename: BranchRename? = nil, isCheckout: Bool = false) {
        self.title = title
        self.move = move
        self.saves = saves
        self.rename = rename
        self.isCheckout = isCheckout
    }
}

public struct BranchRename: Codable, Hashable, Sendable {
    public let from: String
    public let to: String
    public init(from: String, to: String) { self.from = from; self.to = to }
}

/// The parts of a repository that an action can change and that can be put back.
struct RepositoryState: Codable, Hashable, Sendable {
    struct Position: Codable, Hashable, Sendable {
        /// Full name, or nil when a commit is checked out directly.
        var branch: String?
        var sha: String?
    }
    struct RefState: Codable, Hashable, Sendable {
        /// The object the name points to, which for an annotated tag is the tag itself.
        var sha: String
        var remote: String?
        var merge: String?
    }
    struct SavedStash: Codable, Hashable, Sendable {
        var sha: String
        var message: String
    }
    var position: Position
    /// Local branches and tags.
    var refs: [String: RefState]
    var stashes: [SavedStash]
}

/// One line of the undo history.
public struct ActionRecord: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case done, undid, redid }
    struct RefChange: Codable, Hashable, Sendable {
        var name: String
        var before: RepositoryState.RefState?
        var after: RepositoryState.RefState?
    }
    struct SavedFiles: Codable, Hashable, Sendable {
        var paths: [String]
        /// Holds the files as they were.
        var commit: String
        /// What they looked like once the action was done, to notice later edits.
        var treeAfter: String
    }

    public let id: UUID
    public let date: Date
    /// The original action, also for the records that undo or redo it.
    public let title: String
    public let kind: Kind
    public internal(set) var isUndone = false
    let folder: String
    public let move: UndoableAction.Move
    let before: RepositoryState.Position
    let after: RepositoryState.Position
    let changes: [RefChange]
    let stashes: [RepositoryState.SavedStash]
    let rename: BranchRename?
    /// Uncommitted changes, in the form git uses for a stash.
    let saved: String?
    public let savedCount: Int
    let files: SavedFiles?
    /// This undid a hard reset that had removed uncommitted changes, so redoing it removes them again, after saving them.
    let broughtChangesBack: Bool

    public var fullTitle: String {
        switch kind {
        case .done: title
        case .undid: "Undid \(quotedTitle)"
        case .redid: "Redid \(quotedTitle)"
        }
    }
    /// In quotation marks, with single ones for a name quoted inside it.
    public var quotedTitle: String {
        "“\(title.replacingOccurrences(of: "“", with: "‘").replacingOccurrences(of: "”", with: "’"))”"
    }

    /// One line per branch or tag, such as `main: 1a2b3c4 → 9f8e7d6`.
    public var details: [String] {
        var lines = changes.map { change in
            let name = Self.shortName(change.name)
            return switch (change.before, change.after) {
            case (let old?, let new?): "\(name): \(old.sha.prefix(7)) → \(new.sha.prefix(7))"
            case (let old?, nil): "\(name) was at \(old.sha.prefix(7))"
            case (nil, let new?): "\(name) starts at \(new.sha.prefix(7))"
            case (nil, nil): name
            }
        }
        if changes.isEmpty, rename == nil, files == nil, stashes.isEmpty, before.branch == nil, let old = before.sha, before != after {
            lines.append("No branch, was at \(old.prefix(7))")
        }
        if savedCount > 0 { lines.append(savedCount == 1 ? "1 changed file saved" : "\(savedCount) changed files saved") }
        return lines
    }

    /// What undoing does, for asking first.
    public var effects: [String] {
        if let rename { return ["The branch is called \(rename.from) again."] }
        if let files { return [files.paths.count == 1 ? "“\((files.paths[0] as NSString).lastPathComponent)” gets its changes back." : "\(files.paths.count) files get their changes back."] }
        var lines = changes.map { change in
            let name = Self.shortName(change.name)
            guard let old = change.before else {
                return change.name == before.branch ? "\(name) goes back to having no commits." : "\(name) is deleted."
            }
            return change.after == nil ? "\(name) comes back at \(old.sha.prefix(7))." : "\(name) \(kind == .undid ? "moves" : "goes back") to \(old.sha.prefix(7))."
        }
        if before.branch != after.branch, let branch = before.branch { lines.append("\(Self.shortName(branch)) is checked out again.") }
        if changes.isEmpty, before.branch == nil, before != after, let old = before.sha { lines.append("Commit \(old.prefix(7)) is checked out again.") }
        if !stashes.isEmpty { lines.append("“\(stashes[0].message)” goes back to Stashes. Your files stay as they are.") }
        if move != .keep, !changes.isEmpty { lines.append("Your files stay as they are.") }
        if broughtChangesBack { lines.append("Your uncommitted changes are saved again, then removed.") }
        if savedCount > 0 { lines.append(savedCount == 1 ? "The uncommitted changes to 1 file come back too." : "The uncommitted changes to \(savedCount) files come back too.") }
        return lines
    }

    static func shortName(_ ref: String) -> String {
        for prefix in ["refs/heads/", "refs/tags/"] where ref.hasPrefix(prefix) { return String(ref.dropFirst(prefix.count)) }
        return ref
    }

    /// Objects git must not clean up while this record can still be used.
    var objects: Set<String> {
        Set(changes.flatMap { [$0.before?.sha, $0.after?.sha].compactMap { $0 } } + [before.sha, after.sha, saved, files?.commit].compactMap { $0 } + stashes.map(\.sha))
    }
    /// Objects that undoing needs.
    var needed: Set<String> {
        Set(changes.compactMap { $0.before?.sha } + [saved, files?.commit, changes.isEmpty && before.branch == nil ? before.sha : nil].compactMap { $0 } + stashes.map(\.sha))
    }
}

/// Whether a record can be undone right now, and what to mention first.
public struct UndoPreview: Equatable, Sendable {
    /// Why it can't be undone at the moment.
    public var problem: String?
    /// Branches and tags that have moved since. Undoing takes that back as well.
    public var changedSince: [String] = []
    /// Whether the open folder is still where the action left it.
    public var isLatest = true
    /// Whether a remote still has commits that undoing removes from a branch.
    public var removesPushedCommits = false
}

/// The history file, shared by every folder of a repository.
private struct UndoStore {
    struct Contents: Codable {
        /// An action that git stopped partway, waiting for conflicts to be resolved.
        struct Unfinished: Codable {
            var title: String
            var move: UndoableAction.Move
            var before: RepositoryState
        }
        var records: [ActionRecord] = []  // oldest first
        var unfinished: [String: Unfinished] = [:]
    }
    static let maximum = 100
    /// Git keeps unreachable commits that are in a log for 30 days by default.
    static let lifetime: TimeInterval = 30 * 86_400
    let url: URL

    init(commonDirectory: URL) { url = commonDirectory.appendingPathComponent("grove/undo.json") }

    func load() -> Contents {
        guard let data = try? Data(contentsOf: url), var contents = try? JSONDecoder().decode(Contents.self, from: data) else { return Contents() }
        contents.records = contents.records.filter { $0.date.timeIntervalSinceNow > -Self.lifetime }.suffix(Self.maximum)
        return contents
    }
    func save(_ contents: Contents) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(contents).write(to: url, options: .atomic)
    }
}

extension GitRepository {
    /// What was done in this folder, newest first.
    public func undoHistory() async throws -> [ActionRecord] {
        UndoStore(commonDirectory: try await commonDirectory()).load().records.filter { $0.folder == root.path }.reversed()
    }

    // MARK: Recording

    /// Runs `work` and lists what it changed in the undo history. When there's something to save
    /// first and that fails, the work isn't started. Otherwise the history never gets in its way.
    public func recorded(_ action: UndoableAction, _ work: () async throws -> Void) async throws {
        var saved: (commit: String, count: Int)?, files: (paths: [String], commit: String, tree: String)?
        do {
            switch action.saves {
            case .nothing: break
            case .everything(let target): saved = try await saveUncommitted(overwrittenBy: target)
            case .files(let paths): files = paths.isEmpty ? nil : try await saveFiles(paths)
            }
        } catch {
            throw CommandError(command: "git", status: 1, message: "Nothing was changed, because your current changes couldn't be saved first.\n\n\(error.localizedDescription)")
        }
        guard let common = try? await commonDirectory(), let directory = try? await gitDirectory(), let start = try? await state() else {
            if saved != nil || files != nil { throw CommandError(command: "git", status: 1, message: "Nothing was changed, because the undo history couldn't be read.") }
            return try await work()
        }
        let operationBefore = Self.ongoingOperation(gitDirectory: directory)
        var failure: Error?
        do { try await work() } catch { failure = error }
        do {
            try await finish(action, from: start, saved: saved, files: files, succeeded: failure == nil, store: UndoStore(commonDirectory: common),
                             operations: (operationBefore, Self.ongoingOperation(gitDirectory: directory)))
        } catch {
            // Only worth interrupting for when there's saved work that the list can't lead back to.
            if failure == nil, let commit = saved?.commit ?? files?.commit {
                throw CommandError(command: "git", status: 1, message: "It worked, but couldn't be added to the undo history. Your changes are saved in commit \(commit.prefix(12)) for now.\n\n\(error.localizedDescription)")
            }
        }
        if let failure { throw failure }
    }

    private func finish(_ action: UndoableAction, from start: RepositoryState, saved: (commit: String, count: Int)?,
                        files: (paths: [String], commit: String, tree: String)?, succeeded: Bool, store: UndoStore,
                        operations: (before: OngoingOperation?, after: OngoingOperation?)) async throws {
        let end = try await state()
        // People and agents can be at work in the other folders. Their branches aren't this action's doing.
        let elsewhere = Set(try await worktrees().filter { !$0.isAt(root) }.compactMap { $0.branch.map { "refs/heads/\($0)" } })
        var contents = store.load()
        var title = action.title, move = action.move, before = start, after = end
        var isRelevant: (String) -> Bool = { !elsewhere.contains($0) }

        switch operations {
        case (nil, .some):
            // Stopped at a conflict. It's listed as one action once it's finished.
            contents.unfinished[root.path] = .init(title: title, move: move, before: start)
            try await keep(Set([start.position.sha].compactMap { $0 }), tip: end.position.sha)
            return try store.save(contents)
        case (.some, nil):
            let unfinished = contents.unfinished.removeValue(forKey: root.path)
            if case .everything = action.saves {
                // A hard reset ends the operation instead of finishing it, so it goes by its own name.
            } else if let unfinished {
                (title, move, before) = (unfinished.title, unfinished.move, unfinished.before)
                let own = [before.position.branch, after.position.branch]
                isRelevant = { own.contains($0) }
            } else if before.position.branch == nil, let branch = after.position.branch {
                // Started outside Grove, so the branch's old commit is all there is to go back to.
                before.position = .init(branch: branch, sha: before.refs[branch]?.sha)
            }
        case (.some, .some):
            // Something else done in the middle, such as deleting a branch. HEAD belongs to the operation.
            after.position = before.position
        case (nil, nil): contents.unfinished[root.path] = nil
        }

        let changes = Set(before.refs.keys).union(after.refs.keys).sorted()
            .filter { before.refs[$0]?.sha != after.refs[$0]?.sha && isRelevant($0) }
            .map { ActionRecord.RefChange(name: $0, before: before.refs[$0], after: after.refs[$0]) }
        let dropped = before.stashes.filter { old in !after.stashes.contains { $0.sha == old.sha } }
        var savedFiles: ActionRecord.SavedFiles?
        if succeeded, let files {
            let tree = try await saveFiles(files.paths).tree
            if tree != files.tree { savedFiles = .init(paths: files.paths, commit: files.commit, treeAfter: tree) }
        }
        var isWorthListing = !changes.isEmpty || !dropped.isEmpty || savedFiles != nil || (succeeded && (action.broughtChangesBack || saved != nil || action.rename != nil))
        if !isWorthListing, before.position.branch == nil, before.position != after.position, let sha = before.position.sha {
            isWorthListing = action.isCheckout ? try await unreachableCommits(from: sha) > 0 : after.position.branch == nil
        }

        if succeeded, let undoes = action.undoes, let index = contents.records.firstIndex(where: { $0.id == undoes }) { contents.records[index].isUndone = true }
        if isWorthListing {
            let record = ActionRecord(
                id: UUID(), date: Date(), title: title, kind: action.kind, folder: root.path, move: move, before: before.position, after: after.position,
                changes: action.rename != nil && succeeded ? [] : changes, stashes: dropped, rename: succeeded ? action.rename : nil,
                saved: saved?.commit, savedCount: saved?.count ?? savedFiles?.paths.count ?? 0, files: savedFiles,
                broughtChangesBack: action.broughtChangesBack)
            try await keep(record.objects, tip: after.position.sha)
            contents.records.append(record)
        }
        try store.save(contents)
    }

    private func state() async throws -> RepositoryState {
        async let head = read(["rev-parse", "--verify", "--quiet", "HEAD"], accept: [0, 1])
        async let branch = read(["symbolic-ref", "--quiet", "HEAD"], accept: [0, 1])
        async let list = read(["for-each-ref", "--format=%(refname)%00%(objectname)%00%(upstream:remotename)%00%(upstream:remoteref)", "refs/heads", "refs/tags"])
        async let stashes = stashes()
        var refs: [String: RepositoryState.RefState] = [:]
        for line in try await list.stdout.split(separator: 0x0a) {
            let f = Parsers.fields(line)
            if f.count == 4 { refs[f[0]] = .init(sha: f[1], remote: f[2].isEmpty ? nil : f[2], merge: f[3].isEmpty ? nil : f[3]) }
        }
        let sha = try await head.trimmed, name = try await branch.trimmed
        return RepositoryState(position: .init(branch: name.isEmpty ? nil : name, sha: sha.isEmpty ? nil : sha), refs: refs,
                               stashes: try await stashes.map { .init(sha: $0.sha, message: $0.message) })
    }

    func unreachableCommits(from sha: String) async throws -> Int {
        Int(try await read(["rev-list", "--count", sha, "--not", "--branches", "--tags", "--remotes"]).trimmed) ?? 0
    }

    /// Git deletes objects that nothing refers to. A ref's log counts, so one private ref passes over
    /// everything worth keeping and ends on the current commit, which keeps `git log --all` as it was.
    private func keep(_ objects: Set<String>, tip: String?) async throws {
        for object in objects.sorted().filter({ $0 != tip }) + [tip].compactMap({ $0 }) {
            try await run("update-ref", "--create-reflog", "-m", "Kept for Grove's undo history", "refs/grove/kept", object)
        }
    }

    // MARK: Saving uncommitted work

    private static let savedBy = ["GIT_AUTHOR_NAME": "Grove", "GIT_AUTHOR_EMAIL": "grove@localhost",
                                  "GIT_COMMITTER_NAME": "Grove", "GIT_COMMITTER_EMAIL": "grove@localhost"]

    /// Runs git with a scratch index, so the real one isn't touched.
    private func withScratchIndex<T>(copying source: URL? = nil, _ body: ([String: String]) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grove-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = folder.appendingPathComponent("index")
        if let source, FileManager.default.fileExists(atPath: source.path) { try FileManager.default.copyItem(at: source, to: index) }
        return try await body(["GIT_INDEX_FILE": index.path])
    }

    private func isFile(_ path: String) -> Bool {
        // Looks at a link itself, so one that leads nowhere still counts.
        let type = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.type] as? FileAttributeType
        return type != nil && type != .typeDirectory
    }

    private func add(_ paths: [String], index: [String: String]) async throws {
        guard !paths.isEmpty else { return }
        try await Self.git(["add", "--force", "--pathspec-from-file=-", "--pathspec-file-nul"], in: root, stdin: Data(paths.joined(separator: "\0").utf8), environment: index)
    }

    /// Stores what a hard reset would destroy in the form of a stash, without changing anything.
    /// nil when there's nothing to save.
    private func saveUncommitted(overwrittenBy target: String) async throws -> (commit: String, count: Int)? {
        guard try await hasCommits() else { return nil }
        let head = try await read(["rev-parse", "HEAD^{tree}"]).trimmed
        // A reset also overwrites files git doesn't track yet, ignored ones too, if the target has them.
        let tracked = Set(Parsers.fields(try await read(["ls-files", "-z"]).stdout))
        let overwritten = Parsers.fields(try await read(["ls-tree", "-r", "-z", "--name-only", target]).stdout)
            .filter { !$0.isEmpty && !tracked.contains($0) && isFile($0) }
        let work = try await withScratchIndex(copying: gitDirectory().appendingPathComponent("index")) { index in
            try await Self.git(["add", "--update"], in: root, environment: index)
            try await add(overwritten, index: index)
            return try await Self.git(["write-tree"], in: root, environment: index).trimmed
        }
        // The index can't be stored while it has conflicts. The files with their markers still are.
        let staged = try await Self.git(["write-tree"], in: root, accept: [0, 128])
        let index = staged.status == 0 ? staged.trimmed : head
        guard work != head || index != head else { return nil }
        func commit(_ tree: String, _ arguments: [String]) async throws -> String {
            try await Self.git(["commit-tree", tree, "-p", "HEAD"] + arguments, in: root, environment: Self.savedBy).trimmed
        }
        let indexCommit = try await commit(index, ["-m", "Staged changes, saved by Grove"])
        let saved = try await commit(work, ["-p", indexCommit, "-m", "Uncommitted changes, saved by Grove"])
        let names = try await read(["diff-tree", "-r", "-z", "--name-only", head, work]).stdout
        return (saved, max(Parsers.fields(names).filter { !$0.isEmpty }.count, 1))
    }

    /// Stores the given files as they are. Missing ones are simply absent.
    private func saveFiles(_ paths: [String]) async throws -> (paths: [String], commit: String, tree: String) {
        let tree = try await withScratchIndex { index in
            try await add(paths.filter(isFile), index: index)
            return try await Self.git(["write-tree"], in: root, environment: index).trimmed
        }
        let commit = try await Self.git(["commit-tree", tree, "-m", "Discarded changes, saved by Grove"], in: root, environment: Self.savedBy).trimmed
        return (paths, commit, tree)
    }

    // MARK: Undoing

    /// The records among these that git no longer has the commits for.
    public func expired(_ records: [ActionRecord]) async throws -> Set<UUID> {
        let gone = try await missing(records.reduce(into: Set()) { $0.formUnion($1.needed) })
        return Set(records.filter { !$0.needed.isDisjoint(with: gone) }.map(\.id))
    }

    private func missing(_ objects: Set<String>) async throws -> Set<String> {
        guard !objects.isEmpty else { return [] }
        let list = Data((objects.joined(separator: "\n") + "\n").utf8)
        let out = try await Self.git(["cat-file", "--batch-check"], in: root, stdin: list).out
        return Set(out.split(separator: "\n").filter { $0.hasSuffix(" missing") }.map { String($0.dropLast(" missing".count)) })
    }

    public func undoPreview(_ record: ActionRecord) async throws -> UndoPreview {
        let now = try await state(), others = try await worktrees().filter { !$0.isAt(root) }
        func folder(using ref: String?) -> Worktree? { others.first { $0.branch.map { "refs/heads/\($0)" } == ref && ref != nil } }
        var preview = UndoPreview()
        preview.changedSince = record.changes.filter { now.refs[$0.name]?.sha != $0.after?.sha }.map { ActionRecord.shortName($0.name) }
        preview.isLatest = preview.changedSince.isEmpty && now.position == record.after

        if let operation = Self.ongoingOperation(gitDirectory: try await gitDirectory()) {
            preview.problem = "Finish or abort the \(operation.rawValue) in progress first."
        } else if record.isUndone {
            preview.problem = "This was already undone."
        } else if try await !missing(record.needed).isEmpty {
            preview.problem = "Git has cleaned up the commits this needs, so it can't be undone any more."
        } else if let rename = record.rename {
            if now.refs["refs/heads/\(rename.to)"] == nil { preview.problem = "There's no branch called \(rename.to) any more." }
            else if now.refs["refs/heads/\(rename.from)"] != nil { preview.problem = "There's another branch called \(rename.from) now." }
        } else if let files = record.files {
            if try await saveFiles(files.paths).tree != files.treeAfter {
                preview.problem = files.paths.count == 1 ? "“\((files.paths[0] as NSString).lastPathComponent)” has changed since. Bringing the old changes back would overwrite that."
                    : "Some of these files have changed since. Bringing the old changes back would overwrite that."
            }
        } else if let change = record.changes.first(where: { folder(using: $0.name) != nil }), let tree = folder(using: change.name) {
            preview.problem = "\(ActionRecord.shortName(change.name)) is checked out in another folder, “\(tree.name)”. Changing it from here would confuse the files there."
        } else if record.changes.contains(where: { $0.before == nil && $0.name == now.position.branch && record.before.branch != $0.name }), !canReturn(record, now, others) {
            preview.problem = "Check out another branch first, because this one would be deleted."
        } else if record.saved != nil || record.broughtChangesBack, now.position.branch != record.after.branch {
            let place = record.after.branch.map { "Check out \(ActionRecord.shortName($0)) first" } ?? "Go back to working without a branch first"
            preview.problem = "\(place), because that's where the uncommitted changes belong."
        } else if record.saved != nil {
            let status = try await status()
            if !status.staged.isEmpty || !status.conflicted.isEmpty || status.unstaged.contains(where: { $0.kind != .untracked }) {
                preview.problem = "Commit or stash your current changes first, so they don't get mixed up with the ones coming back."
            }
        }
        for change in record.changes where change.name.hasPrefix("refs/heads/") && !preview.removesPushedCommits {
            guard preview.problem == nil, let old = change.before?.sha, let current = now.refs[change.name]?.sha else { continue }
            func count(_ more: [String]) async throws -> String { try await read(["rev-list", "--count", current, "--not", old] + more).trimmed }
            preview.removesPushedCommits = try await count([]) != count(["--remotes"])
        }
        return preview
    }

    /// Whether the folder is where the action left it, and where it was before can still be checked out.
    private func canReturn(_ record: ActionRecord, _ now: RepositoryState, _ others: [Worktree]) -> Bool {
        guard record.before.branch != record.after.branch, now.position.branch == record.after.branch,
              now.position.branch != nil || now.position.sha == record.after.sha else { return false }
        guard let branch = record.before.branch else { return record.before.sha != nil }
        return now.refs[branch] != nil && !others.contains { $0.branch.map { "refs/heads/\($0)" } == branch }
    }

    /// Takes an action back. That is listed as well, so it can be undone in turn.
    public func undo(_ record: ActionRecord) async throws {
        if let problem = try await undoPreview(record).problem { throw CommandError(command: "undo", status: 1, message: problem) }
        var saves = record.files.map { UndoableAction.Saves.files($0.paths) } ?? .nothing
        if record.broughtChangesBack, let target = record.before.sha { saves = .everything(target: target) }
        var action = UndoableAction(record.title, move: record.move, saves: saves,
                                    rename: record.rename.map { BranchRename(from: $0.to, to: $0.from) })
        action.kind = record.kind == .undid ? .redid : .undid
        action.undoes = record.id
        action.broughtChangesBack = record.saved != nil
        try await recorded(action) {
            do { try await takeBack(record) } catch let error as CommandError where error.message.contains("not uptodate") || error.message.contains("would be overwritten") {
                throw CommandError(command: error.command, status: error.status, message: "Your uncommitted changes are in the way. Commit or stash them, then try again.")
            }
        }
    }

    private func takeBack(_ record: ActionRecord) async throws {
        if let rename = record.rename { return try await renameBranch(rename.to, to: rename.from) }
        if let files = record.files { return try await restore(files) }

        let now = try await state(), others = try await worktrees().filter { !$0.isAt(root) }
        // Steps that git may refuse come first, while nothing has changed yet.
        var branch = now.position.branch
        if canReturn(record, now, others) {
            branch = record.before.branch
            if let branch { try await run("switch", ActionRecord.shortName(branch)) } else if let sha = record.before.sha { try await run("switch", "--detach", sha) }
        } else if record.changes.isEmpty, record.stashes.isEmpty, branch == nil, record.after.branch == nil, let sha = record.before.sha {
            try await run("reset", record.broughtChangesBack ? "--hard" : "--\(record.move.rawValue)", sha)
        } else if record.changes.isEmpty, record.broughtChangesBack {
            try await run("reset", "--hard")
        }
        for change in record.changes.sorted(by: { a, _ in a.name == branch }) {
            let current = now.refs[change.name]
            switch (change.before, current) {
            case (let old?, let current?) where change.name == branch:
                if record.broughtChangesBack { try await run("reset", "--hard", old.sha) }
                else if old.sha != current.sha { try await run("reset", "--\(record.move.rawValue)", old.sha) }
            case (let old?, _):
                // Fails if something else moved it in the meantime. An empty value means it must not exist.
                try await run("update-ref", "-m", "Undone in Grove", change.name, old.sha, current?.sha ?? "")
                if current == nil, change.name.hasPrefix("refs/heads/"), let remote = old.remote, let merge = old.merge {
                    let name = ActionRecord.shortName(change.name)
                    try await run("config", "branch.\(name).remote", remote)
                    try await run("config", "branch.\(name).merge", merge)
                }
            case (nil, let current?):
                if change.name != branch, change.name.hasPrefix("refs/heads/") { try await deleteBranch(ActionRecord.shortName(change.name), force: true) }
                else { try await run("update-ref", "-d", change.name, current.sha) }
            case (nil, nil): break
            }
        }
        for stash in record.stashes.reversed() where !now.stashes.contains(where: { $0.sha == stash.sha }) {
            try await run("stash", "store", "-m", stash.message, stash.sha)
        }
        if let saved = record.saved { try await run("stash", "apply", "--index", "--quiet", saved) }
    }

    private func restore(_ files: ActionRecord.SavedFiles) async throws {
        let stored = Set(Parsers.fields(try await read(["ls-tree", "-r", "-z", "--name-only", files.commit]).stdout))
        let present = files.paths.filter(stored.contains)
        if !present.isEmpty {
            try await Self.git(["restore", "--source=\(files.commit)", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul"],
                               in: root, stdin: Data(present.joined(separator: "\0").utf8))
        }
        // These had been deleted, and the preview made sure nobody has edited them since.
        for path in files.paths where !stored.contains(path) && isFile(path) { try FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
    }
}
