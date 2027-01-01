import AppKit
import GroveCore

enum Selection: Hashable {
    case workingCopy
    case commit(String)
    /// Another folder of this repository, by path.
    case worktree(String)
}

/// A graph row for a folder with uncommitted changes. `worktree` is nil for the open folder.
struct WorkingCopy: Equatable {
    var worktree: Worktree?
    var head: String?
}

struct DiffTarget: Equatable {
    enum Source: Equatable {
        case staged, unstaged, commit(String)
        /// Uncommitted changes in another folder, by path.
        case worktree(String, staged: Bool)
        /// Everything another folder has that the commit `since` doesn't.
        case comparison(String, since: String)
    }
    var file: FileChange
    var source: Source

    init(file: FileChange, source: Source) {
        // Line counts change with every edit, and this has to stay the same target.
        self.file = FileChange(path: file.path, oldPath: file.oldPath, kind: file.kind)
        self.source = source
    }

    /// The folder to ask, and what to compare there.
    func comparison(in open: GitRepository) -> (GitRepository, GitRepository.Comparison) {
        func folder(_ path: String) -> GitRepository { GitRepository(root: URL(fileURLWithPath: path)) }
        switch source {
        case .commit(let sha): return (open, .commit(sha))
        case .staged: return (open, .staged)
        case .unstaged: return (open, .unstaged)
        case .worktree(let path, let staged): return (folder(path), staged ? .staged : .unstaged)
        case .comparison(let path, let base): return (folder(path), .since(base))
        }
    }
}

enum CenterMode: Equatable {
    case graph
    case diff(DiffTarget)
    case conflict(String)
    case history(String)
    case blame(String, at: String?)
}

struct Confirmation: Identifiable {
    struct Choice { var title: String; var destructive = false; var action: () -> Void }
    let id = UUID()
    var title: String
    var message: String
    var choices: [Choice]
}

enum RepoSheet: Identifiable {
    case createBranch(at: String?), renameBranch(Ref), createTag(at: String), addRemote, editRemote(Remote), publish
    /// nil means the checked-out branch, and a suggested base.
    case pullRequest(head: Ref? = nil, base: String? = nil)
    case rebase(RebasePlan)
    case history
    /// Every change, unless it starts with just one file picked.
    case stash(only: String? = nil)
    /// A worktree for `branch`, or for a new branch starting at `sha` or the current commit.
    case createWorktree(branch: Ref? = nil, at: String? = nil)
    var id: String {
        switch self {
        case .createBranch(let at): "branch\(at ?? "")"
        case .renameBranch(let r): "rename\(r.id)"
        case .createTag(let at): "tag\(at)"
        case .stash: "stash"
        case .addRemote: "remote"
        case .editRemote(let r): "remote\(r.name)"
        case .publish: "publish"
        case .pullRequest: "pr"
        case .rebase: "rebase"
        case .createWorktree: "worktree"
        case .history: "history"
        }
    }
}

/// State and actions for one open repository.
@MainActor
final class RepoModel: ObservableObject, Identifiable {
    let git: GitRepository
    let account: AccountModel
    nonisolated let id: String
    var name: String { git.root.lastPathComponent }

    // Snapshot of the repository
    @Published private(set) var commits: [Commit] = []
    @Published private(set) var rows: [GraphRow] = []
    @Published private(set) var refs: [Ref] = []
    @Published private(set) var status = WorkingStatus()
    @Published private(set) var stashes: [Stash] = []
    @Published private(set) var remotes: [Remote] = []
    @Published private(set) var operation: OngoingOperation?
    /// What was done in this folder, newest first.
    @Published private(set) var history: [ActionRecord] = []
    /// Every folder of this repository, including the open one.
    @Published private(set) var worktrees: [Worktree] = []
    private(set) var otherWorktrees: [Worktree] = []
    /// Uncommitted changes in the other folders, by path.
    @Published private(set) var worktreeStatus: [String: WorkingStatus] = [:]
    /// The rows above the commits.
    private(set) var workingCopies: [WorkingCopy] = []
    @Published private(set) var pullRequests: [PullRequest] = []
    @Published private(set) var loaded = false
    /// Bumped whenever the graph needs redrawing.
    @Published private(set) var graphVersion = 0
    private(set) var refsBySha: [String: [Ref]] = [:]

    // What the user is looking at
    @Published var selection: Selection? { didSet { if selection != oldValue { selectionChanged() } } }
    @Published private(set) var detail: CommitDetail?
    /// Of the selected stash, with the commit that holds them.
    @Published private(set) var stashedNewFiles: (commit: String, files: [FileChange])?
    @Published var center = CenterMode.graph { didSet { if center != oldValue { loadCenter() } } }
    @Published private(set) var diff: FileDiff?
    /// Syntax colours by line id, and both versions if the file is a picture. Always set just before `diff`.
    private(set) var syntax: [Int: [SyntaxSpan]] = [:]
    private(set) var pictures: PicturePair?
    @Published var selectedLines = Set<Int>()
    @Published private(set) var fileHistory: [Commit] = []
    @Published private(set) var blame: [BlameLine] = []
    @Published var conflict: ConflictFile?
    @Published var search = "" { didSet { if search != oldValue { updateMatches() } } }
    @Published private(set) var matches: [String]?
    @Published var revealed: String?
    /// Whether the selected worktree shows its whole difference from `compareBase` or only uncommitted changes.
    @Published var comparing = false
    /// Full name of the branch to compare with. nil is whatever this folder has checked out.
    @Published var compareBase: String? { didSet { if compareBase != oldValue { comparison = nil; loadComparison() } } }
    @Published private(set) var comparison: WorktreeComparison?

    // Commit form
    @Published var message = ""
    @Published var amend = false { didSet { if amend != oldValue { amendChanged() } } }

    // Feedback
    @Published private(set) var busy: String?
    @Published private(set) var progress: String?
    @Published private(set) var notice: String?
    @Published var confirmation: Confirmation?
    @Published var sheet: RepoSheet?

    private var limit = 3000
    private var logKey = ""
    private var gitDirectory: URL?
    private var watcher: FileWatcher?, worktreeWatcher: FileWatcher?
    private var watchedWorktrees: [String] = []
    private var worktreeTask: Task<Void, Never>?, worktreesStale = false
    /// Changed files nobody has looked at yet. `everythingChanged` is for when macOS couldn't list them.
    private var changedPaths = Set<String>(), everythingChanged = false
    private var changeTask: Task<Void, Never>?
    private var comparisonTask: Task<Void, Never>?
    private var refreshing = false, refreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var centerTask: Task<Void, Never>?, detailTask: Task<Void, Never>?, noticeTask: Task<Void, Never>?
    private var fetchLoop: Task<Void, Never>?

    init(git: GitRepository, account: AccountModel) {
        self.git = git
        self.account = account
        id = git.root.path
    }
    deinit { fetchLoop?.cancel() }

    var headBranch: Ref? { refs.first { $0.isHead } }
    var localBranches: [Ref] { refs.filter { $0.kind == .local } }
    /// This repository on GitHub or GitLab.
    var project: HostedProject? { HostedProject(remotes: remotes, servers: account.servers) }
    /// Whether requests to merge can be listed and created there.
    var isProjectSignedIn: Bool { project.map { account.hosts.contains($0.host) } ?? false }
    var defaultRemote: String? { remotes.first { $0.name == "origin" }?.name ?? remotes.first?.name }
    var canLoadMore: Bool { commits.count >= limit - stashes.count * 3 }

    // MARK: Loading

    func start() async {
        await refresh()
        // The newest commit may be on a branch that's checked out in another folder.
        selection = status.isClean ? (status.headSha ?? commits.first?.sha).map { .commit($0) } : .workingCopy
        gitDirectory = try? await git.gitDirectory()
        var paths = [git.root.path]
        // A linked worktree shares its branches with the main folder, so watch the git data there.
        if let dir = try? await git.commonDirectory(), !dir.path.hasPrefix(git.root.path + "/") { paths.append(dir.path) }
        watcher = FileWatcher(paths: paths) { [weak self] paths in
            Task { @MainActor in self?.filesChanged(paths) }
        }
        await loadHostedData()
        fetchLoop = Task { [weak self] in
            while !Task.isCancelled {
                let minutes = UserDefaults.standard.object(forKey: "autoFetchMinutes") as? Int ?? 5
                try? await Task.sleep(for: .seconds(max(minutes, 1) * 60))
                guard let self, !Task.isCancelled else { return }
                if minutes > 0, self.busy == nil, !self.remotes.isEmpty { await self.quietFetch() }
            }
        }
    }

    func loadHostedData() async {
        guard let project, isProjectSignedIn, let api = await account.api(for: project.host) else { pullRequests = []; return }
        do { pullRequests = try await api.pullRequests(project) } catch {
            pullRequests = []
            if case .gitlab(let server) = project.host { account.gitlab.note(error, from: server) }
        }
        if let avatars = try? await api.avatars(project) { AvatarStore.shared.add(avatars) }
    }

    /// Refreshes never overlap; a request made during one runs right after it.
    /// Returns once everything up to this call has been read, even if another refresh was already running:
    /// callers go on to look at the new state, such as whether a merge stopped on conflicts.
    func refresh() async {
        if refreshing { await withCheckedContinuation { refreshWaiters.append($0) }; return }
        refreshing = true
        await reload()
        while !refreshWaiters.isEmpty {
            let waiting = refreshWaiters
            refreshWaiters = []
            await reload()
            waiting.forEach { $0.resume() }
        }
        refreshing = false
    }

    /// Catches up with files changed by other programs: at once after a quiet spell, and with
    /// pauses while they keep coming.
    private func filesChanged(_ paths: Set<String>?) {
        if let paths { changedPaths.formUnion(paths) } else { everythingChanged = true }
        guard changeTask == nil else { return }
        changeTask = Task { [weak self] in
            while let self, self.everythingChanged || !self.changedPaths.isEmpty {
                let start = Date(), paths = self.changedPaths, everything = self.everythingChanged
                (self.changedPaths, self.everythingChanged) = ([], false)
                let scope = everything ? ChangeScope(repository: true, worktrees: true) : await self.git.scope(of: paths, worktrees: self.otherWorktrees)
                if scope.repository { await self.refresh() } else if scope.worktrees { self.updateWorktreeStatus() }
                await Self.rest(after: start)
            }
            self?.changeTask = nil
        }
    }

    /// Several times as long as the work since `start` took, within reason.
    private static func rest(after start: Date) async {
        try? await Task.sleep(for: .seconds(min(max(1, Date().timeIntervalSince(start) * 5), 10)))
    }

    private func reload() async {
        do {
            async let newRefs = git.refs()
            async let newStatus = git.status()
            async let newStashes = git.stashes()
            async let newRemotes = git.remotes()
            async let newWorktrees = git.worktrees()
            async let newHistory = git.undoHistory()
            let (refs, status, stashes, remotes) = try await (newRefs, newStatus, newStashes, newRemotes)
            let worktrees = (try? await newWorktrees) ?? [], history = (try? await newHistory) ?? []
            if gitDirectory == nil { gitDirectory = try await git.gitDirectory() }
            let others = worktrees.filter { !$0.isAt(git.root) }
            // Their branches are in the history already; commits checked out without one may not be.
            let heads = others.filter { $0.branch == nil }.compactMap(\.head)

            // Saving a file changes the status but not history, so skip re-reading the log.
            let key = refs.map { "\($0.fullName)\($0.sha)" }.joined() + (status.headSha ?? "") + stashes.map(\.sha).joined() + heads.joined() + "\(limit)"
            let historyChanged = key != logKey
            let newCommits = historyChanged ? try await git.log(limit: limit, stashes: stashes, heads: heads) : commits
            let copies = (status.isClean ? [] : [WorkingCopy(head: status.headSha)])
                + others.filter { worktreeStatus[$0.path]?.isClean == false }.map { WorkingCopy(worktree: $0, head: $0.head) }
            if historyChanged || copies != workingCopies {
                let heads = copies.map(\.head)
                rows = await Task.detached { GraphLayout.rows(for: newCommits, workingCopies: heads) }.value
                workingCopies = copies
                graphVersion += 1
            }
            if refs != self.refs || status != self.status || worktrees != self.worktrees { graphVersion += 1 }
            logKey = key
            if historyChanged { commits = newCommits }
            if refs != self.refs { refsBySha = Dictionary(grouping: refs, by: \.sha) }
            // Setting any of these redraws the window, even to the same value.
            update(\.refs, refs)
            update(\.status, status)
            update(\.stashes, stashes)
            update(\.remotes, remotes)
            update(\.worktrees, worktrees)
            update(\.history, history)
            update(\.otherWorktrees, others)
            update(\.operation, gitDirectory.flatMap(GitRepository.ongoingOperation))
            update(\.loaded, true)
            if historyChanged { updateMatches() }
            fixSelection()
            refreshCenter()
            watchWorktrees()
            updateWorktreeStatus()
        } catch {
            loaded = true
            show(error: error, title: "Couldn't read this repository")
        }
    }

    private func update<Value: Equatable>(_ property: ReferenceWritableKeyPath<RepoModel, Value>, _ value: Value) {
        if self[keyPath: property] != value { self[keyPath: property] = value }
    }

    func loadMore() {
        guard canLoadMore, !refreshing else { return }
        limit *= 2
        Task { await refresh() }
    }

    private func fixSelection() {
        switch selection {
        case .workingCopy where status.isClean:
            selection = (status.headSha ?? commits.first?.sha).map { .commit($0) }
        case .commit(let sha) where !commits.contains { $0.sha == sha } && detail?.sha != sha:
            selection = commits.first.map { .commit($0.sha) }
        case .worktree(let path) where !otherWorktrees.contains { $0.path == path }:
            selection = (status.headSha ?? commits.first?.sha).map { .commit($0) }
        case nil: selection = status.isClean ? commits.first.map { .commit($0.sha) } : .workingCopy
        default: break
        }
    }

    private func selectionChanged() {
        detailTask?.cancel()
        if case .diff = center { center = .graph }
        if case .conflict = center { center = .graph }
        comparison = nil
        loadComparison()
        guard case .commit(let sha) = selection else { detail = nil; return }
        detailTask = Task {
            do {
                let detail = try await git.detail(of: sha)
                let new = if let stash = stashes.first(where: { $0.sha == sha }) { try await git.newFiles(in: stash) } else { nil as (commit: String, files: [FileChange])? }
                if !Task.isCancelled { (self.detail, stashedNewFiles) = (detail, new) }
            } catch { if !Task.isCancelled { show(error: error, title: "Couldn't read that commit") } }
        }
    }

    func reveal(_ sha: String) {
        center = .graph
        guard commits.contains(where: { $0.sha == sha }) else {
            selection = .commit(sha)
            flash("That commit is older than the loaded history")
            return
        }
        selection = .commit(sha)
        revealed = sha
    }

    // MARK: Other worktrees

    /// Files edited in the other folders don't show up in this folder's watcher.
    private func watchWorktrees() {
        let paths = otherWorktrees.filter { !$0.isMissing }.map(\.path).filter { !$0.hasPrefix(git.root.path + "/") }
        guard paths != watchedWorktrees else { return }
        watchedWorktrees = paths
        worktreeWatcher = paths.isEmpty ? nil : FileWatcher(paths: paths) { [weak self] paths in
            Task { @MainActor in self?.filesChanged(paths) }
        }
    }

    /// Reads the other folders' changes now, or soon if that has just happened. Builds and agents
    /// can touch files constantly, so this rests for several times as long as the last read took.
    /// Tabs in the background wait until they're shown.
    func updateWorktreeStatus() {
        worktreesStale = true
        guard worktreeTask == nil, AppModel.shared.activeID == id else { return }
        worktreeTask = Task { [weak self] in
            while let self, self.worktreesStale, AppModel.shared.activeID == self.id {
                self.worktreesStale = false
                let start = Date()
                await self.readWorktreeStatus()
                await Self.rest(after: start)
            }
            self?.worktreeTask = nil
        }
    }

    private func readWorktreeStatus() async {
        let paths = otherWorktrees.filter { !$0.isMissing }.map(\.path)
        let found = await withTaskGroup(of: (String, WorkingStatus?).self, returning: [String: WorkingStatus].self) { group in
            var waiting = paths.makeIterator(), result: [String: WorkingStatus] = [:]
            func next() {
                guard let path = waiting.next() else { return }
                group.addTask { (path, try? await GitRepository(root: URL(fileURLWithPath: path)).status()) }
            }
            for _ in 0..<4 { next() }  // at most four at a time
            for await (path, status) in group { result[path] = status; next() }
            return result
        }
        func dirty(_ all: [String: WorkingStatus]) -> Set<String> { Set(all.filter { !$0.value.isClean }.keys) }
        let rowsChanged = dirty(found) != dirty(worktreeStatus)
        if found != worktreeStatus {
            worktreeStatus = found
            graphVersion += 1
        }
        if rowsChanged { await refresh() }
        if case .diff(let target) = center, case .worktree = target.source { refreshCenter() }
        loadComparison()
    }

    private func loadComparison() {
        comparisonTask?.cancel()
        guard case .worktree(let path) = selection, let tree = otherWorktrees.first(where: { $0.path == path }), !tree.isMissing, tree.head != nil,
              let sha = refs.first(where: { $0.id == compareBase })?.sha ?? status.headSha else { return }
        comparisonTask = Task {
            do {
                let new = try await GitRepository(root: tree.url).comparison(with: sha)
                guard !Task.isCancelled else { return }
                if new != comparison { comparison = new }
                // Keep an open file of this comparison in step with the folder.
                guard case .diff(let target) = center, case .comparison(path, _) = target.source else { return }
                guard let file = new.files.first(where: { $0.path == target.file.path }) else { center = .graph; return }
                let current = DiffTarget(file: file, source: .comparison(path, since: new.base))
                if current == target { reloadCenter() } else { center = .diff(current) }
            } catch { if !Task.isCancelled { show(error: error, title: "Couldn't compare “\(tree.name)”") } }
        }
    }

    // MARK: Centre pane

    private func loadCenter() {
        selectedLines = []
        syntax = [:]
        pictures = nil
        diff = nil
        conflict = nil
        reloadCenter()
    }

    static let hidesWhitespace = "hideWhitespace"
    /// Loads the open diff again if it was made with the other whitespace setting.
    func whitespaceSettingChanged() {
        if case .diff = center { reloadCenter() }
    }

    private func reloadCenter() {
        centerTask?.cancel()
        let mode = center
        centerTask = Task {
            do {
                switch mode {
                case .graph: break
                case .diff(let target):
                    let file = target.file
                    let (git, comparison) = target.comparison(in: git)
                    let new = try await git.diff(file, in: comparison, ignoringWhitespace: UserDefaults.standard.bool(forKey: Self.hidesWhitespace))
                    guard !Task.isCancelled, center == mode, new != diff else { return }
                    // Extras: if they can't be made, the diff is still worth showing.
                    var pair: PicturePair?, colors: [Int: [SyntaxSpan]] = [:]
                    if PicturePair.canShow(file.path), let data = try? await git.versions(of: file, in: comparison, converted: true, limit: PicturePair.sizeLimit) {
                        pair = await Task.detached { PicturePair(old: data.old, new: data.new, of: file) }.value
                    }
                    if !new.hunks.isEmpty, Syntax.supports(file.path), let data = try? await git.versions(of: file, in: comparison, limit: Syntax.sizeLimit) {
                        colors = await Task.detached { Syntax.colors(for: new, path: file.path, old: data.old, new: data.new) }.value
                    }
                    guard !Task.isCancelled, center == mode else { return }
                    selectedLines = []
                    syntax = colors
                    pictures = pair
                    diff = new
                case .conflict(let path):
                    let text = try String(contentsOf: git.root.appendingPathComponent(path), encoding: .utf8)
                    guard !Task.isCancelled, center == mode else { return }
                    conflict = ConflictFile(text)
                case .history(let path):
                    fileHistory = []
                    let new = try await git.history(of: path)
                    if !Task.isCancelled { fileHistory = new }
                case .blame(let path, let sha):
                    blame = []
                    let new = try await git.blame(path, at: sha)
                    if !Task.isCancelled { blame = new }
                }
            } catch {
                guard !Task.isCancelled, center == mode else { return }
                center = .graph
                show(error: error, title: "Couldn't open that file")
            }
        }
    }

    /// Keeps an open working-tree diff in step with the files on disk.
    private func refreshCenter() {
        switch center {
        case .diff(var target):
            let list: [FileChange]
            switch target.source {
            case .staged: list = status.staged
            case .unstaged: list = status.unstaged
            case .worktree(let path, let staged):
                let other = worktreeStatus[path] ?? WorkingStatus()
                list = staged ? other.staged : other.unstaged + other.conflicted
            case .commit, .comparison: return
            }
            guard let current = list.first(where: { $0.path == target.file.path }) else { center = .graph; return }
            if current != target.file {
                target.file = current
                center = .diff(target)
            } else { reloadCenter() }
        case .conflict(let path):
            if !status.conflicted.contains(where: { $0.path == path }) { center = .graph }
        default: break
        }
    }

    // MARK: Search

    private func updateMatches() {
        let text = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty else { matches = nil; graphVersion += 1; return }
        matches = commits.filter {
            $0.subject.lowercased().contains(text) || $0.author.lowercased().contains(text)
                || $0.email.lowercased().contains(text) || $0.sha.hasPrefix(text)
                || (refsBySha[$0.sha]?.contains { $0.name.lowercased().contains(text) } ?? false)
        }.map(\.sha)
        graphVersion += 1
    }

    func nextMatch(backwards: Bool = false) {
        guard let matches, !matches.isEmpty else { return }
        var index = backwards ? matches.count - 1 : 0
        if case .commit(let sha) = selection, let current = matches.firstIndex(of: sha) {
            index = (current + (backwards ? matches.count - 1 : 1)) % matches.count
        }
        reveal(matches[index])
    }

    // MARK: Running actions

    func flash(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { notice = nil }
        }
    }

    func show(error: Error, title: String) {
        guard !(error is CancellationError) else { return }
        if let page = account.signOnPage(in: error) {
            confirmation = Confirmation(title: "Your single sign-on has ended", message: "Sign in again in your browser, then repeat what you were doing.",
                                        choices: [.init(title: "Open Sign-In Page") { NSWorkspace.shared.open(page) }])
            return
        }
        confirmation = Confirmation(title: title, message: String(account.explain(error).prefix(1500)), choices: [])
    }

    /// Runs one change at a time, refreshes, and reports the outcome. Changes with a `record` are
    /// listed in the undo history.
    func perform(_ label: String, done: String? = nil, failure: String? = nil, record: UndoableAction? = nil,
                 onError: ((Error) -> Bool)? = nil, _ work: @escaping () async throws -> Void) {
        guard busy == nil else { flash("Still working on: \(busy!)"); return }
        busy = label
        Task {
            var caught: Error?
            do { if let record { try await git.recorded(record, work) } else { try await work() } } catch { caught = error }
            progress = nil
            await refresh()
            busy = nil
            guard let caught else { if let done { flash(done) }; return }
            if onError?(caught) == true { return }
            if operation != nil, !status.conflicted.isEmpty {
                // Not a failure: git stopped so the user can resolve conflicts.
                selection = .workingCopy
                flash("Resolve the conflicts to continue")
            } else {
                show(error: caught, title: failure ?? "\(label) didn't work")
            }
        }
    }

    private var progressHandler: GitRepository.Progress {
        { [weak self] chunk in
            let last = chunk.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).last.map(String.init)
            Task { @MainActor in if let self, self.busy != nil { self.progress = last } }
        }
    }

    func confirm(_ title: String, _ message: String, button: String, action: @escaping () -> Void) {
        confirmation = Confirmation(title: title, message: message,
                                    choices: [.init(title: button, destructive: true, action: action)])
    }

    // MARK: Files

    func stage(_ files: [FileChange]) { perform("Staging") { [git] in try await git.stage(files.map(\.path)) } }
    func stageAll() { perform("Staging") { [git] in try await git.stageAll() } }
    func unstage(_ files: [FileChange]) { perform("Unstaging") { [git] in try await git.unstage(files) } }

    func discard(_ files: [FileChange]) {
        let untracked = files.filter { $0.kind == .untracked }.count
        let what = files.count == 1 ? "“\(files[0].name)”" : "\(files.count) files"
        var message = ""
        if files.count > untracked { message = "You can bring unstaged edits back from Undo History." }
        if untracked > 0 { message += (message.isEmpty ? "" : " ") + "New files will be moved to the Trash." }
        confirm("Discard changes in \(what)?", message, button: "Discard") { [self] in
            let edited = files.filter { $0.kind != .untracked }.map(\.path)
            perform("Discarding", record: UndoableAction("Discarded changes in \(what)", saves: .files(edited))) { [git] in try await git.discard(files) }
        }
    }

    func applyLines(_ action: GitRepository.LineAction, _ lines: Set<Int>) {
        guard case .diff(let target) = center, let diff, !diff.ignoresWhitespace else { return }
        let work = { [self] in
            let record = action == .discard ? UndoableAction("Discarded lines in “\(target.file.name)”", saves: .files([target.file.path])) : nil
            perform(action == .stage ? "Staging lines" : action == .unstage ? "Unstaging lines" : "Discarding lines", record: record) { [git] in
                try await git.apply(action, lines: lines, of: diff, file: target.file)
            }
        }
        if action == .discard {
            confirm("Discard these lines?", "They'll be removed from “\(target.file.name)” on disk. You can bring them back from Undo History.", button: "Discard", action: work)
        } else { work() }
    }

    func ignore(_ pattern: String) { perform("Ignoring", done: "Added to .gitignore") { [git] in try git.ignore(pattern) } }

    func resolve(_ path: String, ours: Bool) { perform("Resolving") { [git] in try await git.resolve(path, useOurs: ours) } }
    func markResolved(_ path: String) { perform("Resolving") { [git] in try await git.stage([path]) } }
    func saveConflict(_ path: String) {
        guard let conflict, conflict.isResolved else { return }
        perform("Resolving", done: "Resolved \((path as NSString).lastPathComponent)") { [git] in
            try Data(conflict.text.utf8).write(to: git.root.appendingPathComponent(path))
            try await git.stage([path])
        }
    }

    // MARK: Commit

    var canCommit: Bool {
        busy == nil && status.conflicted.isEmpty && (amend || !status.staged.isEmpty || operation == .merge)
            && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func commit(thenPush: Bool = false) {
        guard canCommit else { return }
        let text = message, amending = amend
        let subject = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").first.map(String.init) ?? ""
        perform(amending ? "Amending" : "Committing", done: amending ? "Commit amended" : "Committed", failure: "Couldn't commit",
                record: UndoableAction("\(amending ? "Amended" : "Committed") “\(subject)”", move: .soft)) { [self] in
            try await git.commit(message: text, amend: amending)
            message = ""
            amend = false
            if thenPush {
                await refresh()
                if let branch = headBranch, let remote = defaultRemote {
                    try await git.push(branch, remote: remote, force: false, credentials: await credentials(), onProgress: progressHandler)
                }
            }
        }
    }

    private func amendChanged() {
        guard amend else { return }
        if message.isEmpty { Task { message = (try? await git.lastCommitMessage()) ?? "" } }
    }

    /// Takes back the latest action in the history if this folder is still as that left it, otherwise the last commit.
    func undo() {
        guard let record = history.first(where: { !$0.isUndone && $0.kind != .undid }) else { return undoLastCommit() }
        Task {
            guard let preview = try? await git.undoPreview(record), preview.isLatest else { return undoLastCommit() }
            ask(toUndo: record, preview)
        }
    }

    /// From the history window, which closes first so that the question can be shown.
    func undo(_ record: ActionRecord) {
        sheet = nil
        Task {
            try? await Task.sleep(for: .milliseconds(350))
            do { ask(toUndo: record, try await git.undoPreview(record)) } catch { show(error: error, title: "Couldn't read the undo history") }
        }
    }

    private func ask(toUndo record: ActionRecord, _ preview: UndoPreview) {
        let verb = record.kind == .undid ? "Redo" : "Undo"
        if let problem = preview.problem {
            confirmation = Confirmation(title: "Can't \(verb.lowercased()) \(record.quotedTitle) right now", message: problem, choices: [])
            return
        }
        var notes = record.effects
        if !preview.changedSince.isEmpty {
            let names = ListFormatter.localizedString(byJoining: preview.changedSince)
            notes.append("\(names) changed again after this, and that is taken back too. Undo History lets you return to it.")
        }
        if preview.removesPushedCommits { notes.append("The remote keeps the commits it already has. Removing them there would take a force push.") }
        let commit = commits.first { $0.sha == status.headSha }
        confirmation = Confirmation(title: "\(verb) \(record.quotedTitle)?", message: notes.joined(separator: " "), choices: [.init(title: verb) { [self] in
            perform("\(verb)ing", done: verb == "Undo" ? "Undone" : "Redone", failure: "Couldn't \(verb.lowercased()) that") { [self] in
                let text = try? await git.lastCommitMessage()
                try await git.undo(record)
                // Taking back a commit leaves its changes staged, ready to commit again.
                guard record.move == .soft, let commit, try await git.status().headSha == commit.parents.first else { return }
                if message.isEmpty, let text { message = text }
                selection = .workingCopy
            }
        }])
    }

    func undoLastCommit() {
        guard let commit = commits.first(where: { $0.sha == status.headSha }) else { return }
        let pushed = headBranch.map { $0.upstream != nil && $0.ahead == 0 } ?? false
        confirm("Undo “\(commit.subject)”?",
                "The commit is removed from this branch and its changes stay staged."
                    + (pushed ? " It has already been pushed, so you'd need a force push to remove it from the remote." : ""),
                button: "Undo Commit") { [self] in
            perform("Undoing commit", done: "Commit undone", record: UndoableAction("Removed commit “\(commit.subject)”", move: .soft)) { [self] in
                let old = try await git.lastCommitMessage()
                try await git.undoLastCommit()
                if message.isEmpty { message = old }
                selection = .workingCopy
            }
        }
    }

    // MARK: Branches

    private var current: String { status.branch ?? "HEAD" }
    /// Menus pass a branch name or a full commit.
    private func short(_ name: String) -> String { name.count >= 40 && name.allSatisfy(\.isHexDigit) ? String(name.prefix(7)) : name }

    func checkout(_ ref: Ref) {
        // Git allows a branch in one folder at a time, so go to that folder.
        if let tree = worktree(using: ref) { return open(tree) }
        perform("Checking out \(ref.name)", done: "On \(ref.name)", failure: "Couldn't check out \(ref.name)",
                record: UndoableAction("Checked out \(ref.name)", isCheckout: true), onError: { [self] error in
            guard error.localizedDescription.contains("would be overwritten by checkout") else { return false }
            confirmation = Confirmation(
                title: "Your uncommitted changes conflict with \(ref.name)",
                message: "Stash them to switch now. You can restore them later from Stashes.",
                choices: [.init(title: "Stash and Switch") { [self] in
                    perform("Checking out \(ref.name)", done: "On \(ref.name). Your changes are in Stashes.",
                            record: UndoableAction("Checked out \(ref.name)", isCheckout: true)) { [git] in
                        try await git.stashPush(message: "Before switching to \(ref.name)", includeUntracked: true)
                        try await git.checkout(ref)
                    }
                }])
            return true
        }) { [git] in try await git.checkout(ref) }
    }
    func checkout(detached sha: String) {
        perform("Checking out", failure: "Couldn't check out that commit", record: UndoableAction("Checked out \(sha.prefix(7))", isCheckout: true)) { [git] in try await git.checkoutDetached(sha) }
    }
    func createBranch(_ name: String, at sha: String?, checkout: Bool) {
        perform("Creating \(name)", done: "Created \(name)", record: UndoableAction("Created branch \(name)")) { [git] in try await git.createBranch(name, at: sha, checkout: checkout) }
    }
    func rename(_ ref: Ref, to name: String) {
        let record = UndoableAction("Renamed \(ref.name) to \(name)", rename: BranchRename(from: ref.name, to: name))
        perform("Renaming", done: "Renamed to \(name)", record: record) { [git] in try await git.renameBranch(ref.name, to: name) }
    }

    func delete(_ ref: Ref) {
        switch ref.kind {
        case .local:
            confirm("Delete branch “\(ref.name)”?", "The remote copy, if there is one, stays.", button: "Delete") { [self] in
                let record = UndoableAction("Deleted branch \(ref.name)")
                perform("Deleting \(ref.name)", done: "Deleted \(ref.name)", record: record, onError: { [self] error in
                    guard error.localizedDescription.contains("not fully merged") else { return false }
                    confirm("“\(ref.name)” has commits that aren't merged", "You can bring it back from Undo History.", button: "Delete Anyway") { [self] in
                        perform("Deleting \(ref.name)", done: "Deleted \(ref.name)", record: record) { [git] in try await git.deleteBranch(ref.name, force: true) }
                    }
                    return true
                }) { [git] in try await git.deleteBranch(ref.name, force: false) }
            }
        case .remote:
            guard let remote = remote(of: ref) else { return }
            confirm("Delete “\(ref.name)” from \(remote)?", "This removes the branch for everyone who uses the remote.", button: "Delete from Remote") { [self] in
                perform("Deleting \(ref.name)", done: "Deleted \(ref.name)") { [self] in
                    try await git.deleteRemoteBranch(ref, remote: remote, credentials: await credentials())
                }
            }
        case .tag:
            confirm("Delete tag “\(ref.name)”?", "It's removed from this computer only.", button: "Delete") { [self] in
                perform("Deleting \(ref.name)", done: "Deleted \(ref.name)", record: UndoableAction("Deleted tag \(ref.name)")) { [git] in try await git.deleteTag(ref.name) }
            }
        }
    }

    func remote(of ref: Ref) -> String? {
        remotes.map(\.name).filter { ref.name.hasPrefix($0 + "/") }.max { $0.count < $1.count }
    }

    func createTag(_ name: String, at sha: String, message: String) {
        perform("Tagging", done: "Tagged \(name)", record: UndoableAction("Created tag \(name)")) { [git] in try await git.createTag(name, at: sha, message: message) }
    }
    func pushTag(_ ref: Ref) {
        guard let remote = defaultRemote else { sheet = .addRemote; return }
        perform("Pushing \(ref.name)", done: "Pushed \(ref.name)") { [self] in
            try await git.pushTag(ref.name, remote: remote, credentials: await credentials())
        }
    }

    func merge(_ name: String) { perform("Merging \(name)", done: "Merged \(name)", record: UndoableAction("Merged \(short(name)) into \(current)")) { [git] in try await git.merge(name) } }
    func rebase(onto name: String) { perform("Rebasing onto \(name)", done: "Rebased onto \(name)", record: UndoableAction("Rebased \(current) onto \(short(name))")) { [git] in try await git.rebase(onto: name) } }
    func merge(_ source: Ref, into target: Ref, noFastForward: Bool = false) {
        perform("Merging \(source.name) into \(target.name)", done: "Merged \(source.name) into \(target.name)",
                record: UndoableAction("Merged \(source.name) into \(target.name)")) { [git] in
            try await git.merge(source, into: target, noFastForward: noFastForward)
        }
    }
    func fastForward(_ target: Ref, to source: Ref) {
        perform("Fast-forwarding \(target.name)", done: "\(target.name) is now at \(source.name)",
                record: UndoableAction("Fast-forwarded \(target.name) to \(source.name)")) { [git] in try await git.fastForward(target, to: source) }
    }
    func rebase(_ source: Ref, onto target: Ref) {
        perform("Rebasing \(source.name) onto \(target.name)", done: "Rebased \(source.name) onto \(target.name)",
                record: UndoableAction("Rebased \(source.name) onto \(target.name)")) { [git] in
            try await git.rebase(source, onto: target)
        }
    }

    /// Whether everything from `commit` to HEAD is a plain run of commits, which is what an interactive rebase can change.
    func canRebase(from commit: Commit) -> Bool {
        guard operation == nil, commit.stash == nil else { return false }
        var next = status.headSha
        for candidate in commits where candidate.sha == next {
            if candidate.isMerge { return false }
            if candidate.sha == commit.sha { return true }
            next = candidate.parents.first
        }
        return false
    }
    /// Opens the rebase window. The rebase itself only starts from there.
    func planRebase(from commit: Commit) {
        perform("Reading commits", failure: "Can't rebase from here") { [self] in sheet = .rebase(try await git.rebasePlan(from: commit.sha)) }
    }
    func planRebase(_ branch: Ref, onto target: Ref) {
        perform("Reading commits", failure: "Can't rebase interactively") { [self] in sheet = .rebase(try await git.rebasePlan(branch, onto: target)) }
    }
    func planRebaseFromSelection() {
        guard operation == nil else { flash("Finish the \(operation!.rawValue) in progress first"); return }
        guard case .commit(let sha) = selection, let commit = commits.first(where: { $0.sha == sha }), canRebase(from: commit) else {
            confirmation = Confirmation(title: "Select the oldest commit to change",
                                        message: "Click a commit in the graph that belongs to \(status.branch ?? "the current history") and comes after its latest merge. That commit and the ones after it can then be edited.", choices: [])
            return
        }
        planRebase(from: commit)
    }
    func rebase(_ plan: RebasePlan) {
        let title = "Rebased \(plan.branch?.name ?? "HEAD")\(plan.onto.map { " onto \($0)" } ?? "") interactively"
        perform("Rebasing", done: "Rebased. Undo puts it back.", failure: "The rebase didn't work", record: UndoableAction(title)) { [self] in
            finishedRebase(restored: try await git.rebase(plan))
        }
    }
    private func finishedRebase(restored: Bool) {
        guard !restored else { return }
        confirmation = Confirmation(title: "Your uncommitted changes are in Stashes",
                                    message: "The rebase finished, but those changes no longer fit on top of it. They're safe: restore them from Stashes and resolve the conflicts.", choices: [])
    }
    func cherryPick(_ commit: Commit) { perform("Cherry-picking", done: "Cherry-picked \(commit.shortSha)", record: UndoableAction("Cherry-picked “\(commit.subject)”")) { [git] in try await git.cherryPick(commit) } }
    func revert(_ commit: Commit) { perform("Reverting", done: "Reverted \(commit.shortSha)", record: UndoableAction("Reverted “\(commit.subject)”")) { [git] in try await git.revert(commit) } }

    func reset(to commit: Commit, mode: ResetMode) {
        let run = { [self] in
            let record = UndoableAction("Reset \(current) to \(commit.shortSha) (\(mode.rawValue))", move: mode == .hard ? .keep : mode == .mixed ? .mixed : .soft,
                                        saves: mode == .hard ? .everything(target: commit.sha) : .nothing)
            perform("Resetting", done: mode == .hard ? "Reset to \(commit.shortSha). Undo puts it back." : "Reset to \(commit.shortSha)", record: record) { [git] in try await git.reset(to: commit.sha, mode: mode) }
        }
        guard mode == .hard else { run(); return }
        confirm("Hard reset to \(commit.shortSha)?",
                "Uncommitted changes are removed, and later commits leave \(status.branch ?? "this branch"). Grove saves both first, so you can bring them back from Undo History.",
                button: "Reset", action: run)
    }

    func continueOperation() {
        guard let operation else { return }
        perform("Continuing \(operation.rawValue)", done: "Done", record: UndoableAction("Finished the \(operation.rawValue)")) { [self] in
            finishedRebase(restored: try await git.continueOperation(operation))
        }
    }
    func skipOperation() {
        guard let operation else { return }
        perform("Skipping", record: UndoableAction("Finished the \(operation.rawValue)")) { [self] in
            finishedRebase(restored: try await git.skipOperation(operation))
        }
    }
    func abortOperation() {
        guard let operation else { return }
        confirm("Abort the \(operation.rawValue)?", "The branch goes back to how it was, and any conflict fixes are lost.", button: "Abort") { [self] in
            perform("Aborting", done: "Aborted", record: UndoableAction("Aborted the \(operation.rawValue)")) { [self] in
                finishedRebase(restored: try await git.abortOperation(operation))
            }
        }
    }

    // MARK: Stashes

    /// `paths` are the files to stash, or nil for all of them.
    func stash(message: String, paths: Set<String>?) {
        let done = paths.map { $0.count == 1 ? "1 file stashed" : "\($0.count) files stashed" } ?? "Changes stashed"
        perform("Stashing", done: done) { [git] in try await git.stashPush(message: message, paths: paths) }
    }
    func pop(_ stash: Stash) { perform("Popping stash", done: "Stash restored", record: UndoableAction("Popped stash “\(stash.message)”")) { [git] in try await git.stashPop(stash) } }
    func apply(_ stash: Stash) { perform("Applying stash", done: "Stash applied") { [git] in try await git.stashApply(stash) } }
    func drop(_ stash: Stash) {
        confirm("Delete this stash?", "You can bring “\(stash.message)” back from Undo History.", button: "Delete") { [self] in
            perform("Deleting stash", done: "Stash deleted", record: UndoableAction("Deleted stash “\(stash.message)”")) { [git] in try await git.stashDrop(stash) }
        }
    }

    // MARK: Remotes

    private func credentials() async -> [GitCredential] { await account.credentials(for: remotes.map(\.url)) }

    private func quietFetch() async {
        try? await git.fetch(credentials: await credentials())
        await refresh()
    }

    func fetch() {
        guard !remotes.isEmpty else { sheet = .publish; return }
        perform("Fetching", done: "Up to date with remotes") { [self] in
            try await git.fetch(credentials: await credentials(), onProgress: progressHandler)
            await loadHostedData()
        }
    }

    func pull(_ mode: PullMode? = nil) {
        let mode = mode ?? PullMode(rawValue: UserDefaults.standard.string(forKey: "pullMode") ?? "") ?? .fastForward
        guard !remotes.isEmpty else { sheet = .publish; return }
        guard headBranch?.upstream != nil else { flash("This branch isn't on a remote yet. Push it first."); return }
        perform("Pulling", done: "Pulled", record: UndoableAction("Pulled \(current)"), onError: { [self] error in
            guard mode == .fastForward, error.localizedDescription.contains("fast-forward") else { return false }
            confirmation = Confirmation(
                title: "You and the remote both have new commits",
                message: "Choose how to combine them.",
                choices: [.init(title: "Merge") { [self] in pull(.merge) }, .init(title: "Rebase") { [self] in pull(.rebase) }])
            return true
        }) { [self] in
            try await git.pull(mode, credentials: await credentials(), onProgress: progressHandler)
        }
    }

    func push(_ branch: Ref? = nil, force: Bool = false) {
        guard let branch = branch ?? headBranch else { flash("Check out a branch to push"); return }
        guard let remote = defaultRemote else { sheet = .publish; return }
        perform(force ? "Force pushing \(branch.name)" : "Pushing \(branch.name)", done: "Pushed \(branch.name)", onError: { [self] error in
            guard !force, error.localizedDescription.contains("[rejected]") else { return false }
            confirmation = Confirmation(
                title: "The remote has commits you don't have",
                message: "Pull to combine them with yours. Force pushing replaces the remote branch with your version.",
                choices: (branch.isHead ? [.init(title: "Pull") { [self] in pull() }] : [])
                    + [.init(title: "Force Push…", destructive: true) { [self] in confirmForcePush(branch) }])
            return true
        }) { [self] in
            try await git.push(branch, remote: remote, force: force, credentials: await credentials(), onProgress: progressHandler)
        }
    }

    func confirmForcePush(_ branch: Ref) {
        // Give the previous alert a moment to close before presenting the next one.
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            confirm("Force push “\(branch.name)”?",
                    "Commits that exist only on the remote branch will be removed from it. If someone pushed since your last fetch, git will refuse.",
                    button: "Force Push") { [self] in push(branch, force: true) }
        }
    }

    func addRemote(_ name: String, url: String) { perform("Adding \(name)", done: "Added \(name)") { [git] in try await git.addRemote(name, url: url) } }
    func setURL(_ url: String, for remote: Remote) { perform("Updating \(remote.name)", done: "Updated \(remote.name)") { [git] in try await git.setRemoteURL(remote.name, url: url) } }
    func remove(_ remote: Remote) {
        confirm("Remove remote “\(remote.name)”?", "Only this computer's link to it is removed. Nothing is deleted on the server.", button: "Remove") { [self] in
            perform("Removing \(remote.name)", done: "Removed \(remote.name)") { [git] in try await git.removeRemote(remote.name) }
        }
    }

    func publish(to host: Host, name: String, description: String, isPrivate: Bool) {
        perform("Publishing to \(host.name)", done: "Published to \(host.name)") { [self] in
            guard let api = await account.api(for: host) else { throw ServiceError(status: 401, message: "Sign in to \(host.name) first.") }
            let repo = try await api.createRepository(name: name, description: description, isPrivate: isPrivate)
            try await git.addRemote("origin", url: repo.clone_url)
            if let branch = headBranch {
                try await git.push(branch, remote: "origin", force: false, credentials: await account.credentials(for: [repo.clone_url]), onProgress: progressHandler)
            }
        }
    }

    func createPullRequest(title: String, body: String, head: Ref?, base: String, draft: Bool) {
        let noun = project?.request.lowercased() ?? "pull request"
        perform("Creating \(noun)", done: "\(noun.prefix(1).uppercased() + noun.dropFirst()) created") { [self] in
            guard let project, let api = await account.api(for: project.host), let branch = head ?? headBranch, let remote = defaultRemote else {
                throw ServiceError(status: 0, message: "Sign in and check out a branch first.")
            }
            if branch.upstream == nil || branch.ahead > 0 || branch.upstreamGone {
                try await git.push(branch, remote: remote, force: false, credentials: await credentials(), onProgress: progressHandler)
            }
            let pr = try await api.createPullRequest(project, title: title, body: body, head: branch.name, base: base, draft: draft)
            await loadHostedData()
            open(pr.html_url)
        }
    }

    func open(_ link: String) {
        if let url = URL(string: link), url.scheme == "https" { NSWorkspace.shared.open(url) }
    }
}
