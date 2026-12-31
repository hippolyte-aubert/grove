import Foundation

/// A sign-in handed to git for one server's remotes, during network commands only.
public struct GitCredential: Sendable {
    /// Scheme, host and port, like `https://gitlab.example.com:8443`.
    public let origin: String
    public let username: String
    public let token: String
    public init(origin: String = "https://github.com", username: String = "x-access-token", token: String) {
        self.origin = origin
        self.username = username
        self.token = token
    }

    /// Environment that installs one-shot credential helpers. The tokens stay out of
    /// argv, git config and the remote URL, and each is scoped to a single server.
    static func environment(_ credentials: [GitCredential]) -> [String: String] {
        guard !credentials.isEmpty else { return [:] }
        var env = ["GIT_CONFIG_COUNT": "\(credentials.count * 2)"]
        for (i, credential) in credentials.enumerated() {
            for n in [2 * i, 2 * i + 1] { env["GIT_CONFIG_KEY_\(n)"] = "credential.\(credential.origin).helper" }
            env["GIT_CONFIG_VALUE_\(2 * i)"] = ""  // drop inherited helpers
            env["GIT_CONFIG_VALUE_\(2 * i + 1)"] =
                "!f() { test \"$1\" = get && printf 'username=%s\\npassword=%s\\n' \"$GROVE_GIT_USER_\(i)\" \"$GROVE_GIT_TOKEN_\(i)\"; }; f"
            env["GROVE_GIT_USER_\(i)"] = credential.username
            env["GROVE_GIT_TOKEN_\(i)"] = credential.token
        }
        return env
    }
}

/// Thin async wrapper over the user's own `git`. Every function maps to one command
/// (or a short sequence), so behaviour, hooks and config match the command line.
public struct GitRepository: Sendable {
    public typealias Progress = @Sendable (String) -> Void
    public let root: URL

    public init(root: URL) { self.root = root }

    public static let gitPath: String = ProcessRunner.locate("git") ?? "/usr/bin/git"

    // MARK: Running git

    private static let pathCommands: Set<String> =
        ["add", "blame", "checkout", "diff", "log", "ls-files", "reset", "restore", "rm"]

    @discardableResult
    public static func git(
        _ args: [String], in directory: URL?, credentials: [GitCredential] = [], stdin: Data? = nil,
        environment: [String: String] = [:], accept: Set<Int32> = [0], onProgress: Progress? = nil
    ) async throws -> CommandResult {
        var env = [
            "GIT_TERMINAL_PROMPT": "0",       // fail instead of waiting for a terminal
            "GIT_EDITOR": "true",             // accept default messages for merge/rebase --continue
            "LC_ALL": "en_US.UTF-8", "LANGUAGE": "en",
        ]
        // File names containing * or : are just names. Limited to commands we pass paths
        // to: git's own scripts (stash, merge, hooks) rely on pathspec magic internally.
        if let command = args.first, pathCommands.contains(command) { env["GIT_LITERAL_PATHSPECS"] = "1" }
        env.merge(GitCredential.environment(credentials)) { $1 }
        env.merge(environment) { $1 }
        let result = try await ProcessRunner.run(
            gitPath, args, in: directory, environment: env, stdin: stdin, onProgress: onProgress)
        guard accept.contains(result.status) else {
            throw CommandError(command: "git " + args.joined(separator: " "), status: result.status,
                               message: cleanMessage(result))
        }
        return result
    }

    /// Drops progress noise and prefixes so dialogs show what git actually said.
    static func cleanMessage(_ result: CommandResult) -> String {
        let noise = ["remote: Enumerating", "remote: Counting", "remote: Compressing", "Receiving objects",
                     "Resolving deltas", "Writing objects", "Counting objects", "Compressing objects",
                     "Enumerating objects", "Delta compression", "hint: "]
        let text = (result.err + "\n" + result.out)
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n")
            .filter { line in !noise.contains { line.hasPrefix($0) } }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "git exited with status \(result.status)" : text
    }

    @discardableResult
    func run(_ args: String..., stdin: Data? = nil, accept: Set<Int32> = [0]) async throws -> CommandResult {
        try await Self.git(args, in: root, stdin: stdin, accept: accept)
    }

    /// Read-only commands skip optional locks so background refreshes never collide
    /// with a git command the user is running elsewhere.
    func read(_ args: [String], accept: Set<Int32> = [0]) async throws -> CommandResult {
        try await Self.git(args, in: root, environment: ["GIT_OPTIONAL_LOCKS": "0"], accept: accept)
    }

    // MARK: Opening, creating, cloning

    /// Resolves any folder inside a working tree to its top level.
    public static func open(_ url: URL) async throws -> GitRepository {
        let result = try await git(["rev-parse", "--show-toplevel"], in: url)
        return GitRepository(root: URL(fileURLWithPath: result.trimmed))
    }

    public static func initialize(at url: URL) async throws -> GitRepository {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let configured = try await git(["config", "--get", "init.defaultBranch"], in: url, accept: [0, 1]).trimmed
        try await git(["init", "-b", configured.isEmpty ? "main" : configured], in: url)
        return GitRepository(root: url)
    }

    public static func clone(_ source: String, to destination: URL, credentials: [GitCredential] = [],
                             onProgress: Progress? = nil) async throws -> GitRepository {
        try await git(["clone", "--progress", "--recurse-submodules", "--", source, destination.path],
                      in: nil, credentials: credentials, onProgress: onProgress)
        return GitRepository(root: destination)
    }

    // MARK: Reading

    /// `heads` are extra commits to include, for worktrees that have no branch checked out.
    public func log(limit: Int, stashes: [Stash] = [], heads: [String] = []) async throws -> [Commit] {
        let hasHead = try await read(["rev-parse", "--verify", "--quiet", "HEAD"], accept: [0, 1]).status == 0
        var args = ["log", "--date-order", "--format=\(Parsers.logFormat)", "-n", "\(limit)",
                    "--branches", "--remotes", "--tags"]
        if hasHead { args.append("HEAD") }
        args += stashes.map(\.sha) + heads
        args.append("--")
        var commits = Parsers.log(try await read(args).stdout)
        guard !stashes.isEmpty else { return commits }
        // A stash is stored as a merge with helper commits; show it as a single node.
        let hidden = Set(stashes.flatMap(\.internalParents))
        let bySha = Dictionary(stashes.map { ($0.sha, $0) }, uniquingKeysWith: { a, _ in a })
        commits.removeAll { hidden.contains($0.sha) }
        for i in commits.indices {
            if let stash = bySha[commits[i].sha] {
                commits[i].stash = stash.selector
                commits[i].parents = Array(commits[i].parents.prefix(1))
            }
        }
        return commits
    }

    public func refs() async throws -> [Ref] {
        Parsers.refs(try await read(["for-each-ref", "--format=\(Parsers.refFormat)",
                                     "refs/heads", "refs/remotes", "refs/tags"]).stdout)
    }

    public func status() async throws -> WorkingStatus {
        var status = Parsers.status(try await read(["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"]).stdout)
        // A worktree kept inside this folder isn't part of it.
        status.unstaged.removeAll { $0.kind == .untracked && isWorktreeFolder($0.path) }
        return status
    }

    public func stashes() async throws -> [Stash] {
        Parsers.stashes(try await read(["stash", "list", "--format=\(Parsers.stashFormat)"]).stdout)
    }

    public func remotes() async throws -> [Remote] {
        Parsers.remotes(try await read(["remote", "-v"]).out)
    }

    public func gitDirectory() async throws -> URL {
        URL(fileURLWithPath: try await read(["rev-parse", "--absolute-git-dir"]).trimmed)
    }

    public static func ongoingOperation(gitDirectory: URL) -> OngoingOperation? {
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: gitDirectory.appendingPathComponent(name).path)
        }
        if exists("rebase-merge") || exists("rebase-apply") { return .rebase }
        if exists("MERGE_HEAD") { return .merge }
        if exists("CHERRY_PICK_HEAD") { return .cherryPick }
        if exists("REVERT_HEAD") { return .revert }
        return nil
    }

    private func emptyTree() async throws -> String {
        try await run("hash-object", "-t", "tree", "/dev/null").trimmed
    }

    /// Commits are compared with their first parent, like most Git clients do.
    private func base(of sha: String) async throws -> String {
        let parent = try await read(["rev-parse", "--verify", "--quiet", "\(sha)^1"], accept: [0, 1])
        return parent.status == 0 ? parent.trimmed : try await emptyTree()
    }

    public func detail(of sha: String) async throws -> CommitDetail {
        let format = "%H%x00%P%x00%an%x00%ae%x00%at%x00%cn%x00%ct%x00%B"
        async let info = read(["show", "-s", "--format=\(format)", sha])
        let base = try await base(of: sha)
        async let names = read(["diff", "--name-status", "-z", "-M", base, sha, "--"])
        async let numbers = read(["diff", "--numstat", "-z", "-M", base, sha, "--"])
        let f = Parsers.fields(try await info.stdout)
        guard f.count >= 8 else { throw CommandError(command: "git show", status: 0, message: "Couldn't read commit \(sha)") }
        let stats = Parsers.numstat(try await numbers.stdout)
        let files = Parsers.nameStatus(try await names.stdout).map { change in
            var change = change
            change.additions = stats[change.path]?.0
            change.deletions = stats[change.path]?.1
            return change
        }
        return CommitDetail(
            sha: f[0], message: f[7].trimmingCharacters(in: .whitespacesAndNewlines), author: f[2], email: f[3],
            authorDate: Date(timeIntervalSince1970: Double(f[4]) ?? 0), committer: f[5],
            commitDate: Date(timeIntervalSince1970: Double(f[6]) ?? 0),
            parents: f[1].split(separator: " ").map(String.init), files: files)
    }

    static let diffOptions = ["--no-color", "--no-ext-diff", "--no-textconv",
                                      "--src-prefix=a/", "--dst-prefix=b/", "-U3"]

    /// What a file's change is measured between.
    public enum Comparison: Hashable, Sendable {
        /// A commit and its first parent.
        case commit(String)
        /// The last commit and the index.
        case staged
        /// The index and the file on disk.
        case unstaged
        /// A commit and the file on disk.
        case since(String)
    }

    public func diff(commit sha: String, file: FileChange) async throws -> FileDiff { try await diff(file, in: .commit(sha)) }
    public func diff(workingFile file: FileChange, staged: Bool) async throws -> FileDiff { try await diff(file, in: staged ? .staged : .unstaged) }

    public func diff(_ file: FileChange, in comparison: Comparison, ignoringWhitespace: Bool = false) async throws -> FileDiff {
        // A file that's only on one side has nothing to compare its whitespace with.
        guard ignoringWhitespace, ![.added, .untracked, .deleted].contains(file.kind) else { return try await diff(file, in: comparison, options: []) }
        var diff = try await diff(file, in: comparison, options: ["--ignore-all-space"])
        diff.ignoresWhitespace = true
        if diff.hunks.isEmpty, !diff.isBinary { diff.hasOnlyWhitespaceChanges = try await !self.diff(file, in: comparison, options: []).hunks.isEmpty }
        return diff
    }

    private func diff(_ file: FileChange, in comparison: Comparison, options: [String]) async throws -> FileDiff {
        let options = Self.diffOptions + options
        if file.kind == .untracked {
            return DiffParser.parse(try await read(["diff", "--no-index"] + options + ["--", "/dev/null", file.path], accept: [0, 1]).stdout)
        }
        let range = switch comparison {
        case .commit(let sha): ["-M", try await base(of: sha), sha]
        case .staged: ["--cached", "-M"]
        case .unstaged: [String]()
        case .since(let base): ["-M", base]
        }
        return DiffParser.parse(try await read(["diff"] + options + range + ["--"] + [file.oldPath, file.path].compactMap { $0 }).stdout)
    }

    /// The whole file before and after a change. A side is nil when the file isn't there, can't be read or is over `limit` bytes.
    ///
    /// - Parameter converted: true gives what a checkout would write, such as the picture behind a Git LFS pointer.
    public func versions(of file: FileChange, in comparison: Comparison, converted: Bool = false, limit: Int) async throws -> (old: Data?, new: Data?) {
        let old: String, new: String?
        switch comparison {
        case .commit(let sha): (old, new) = (try await base(of: sha) + ":", sha + ":")
        case .staged: (old, new) = ("HEAD:", ":0:")
        // An unresolved file has no single version in the index, so take this side's.
        case .unstaged: (old, new) = (file.kind == .conflicted ? ":2:" : ":0:", nil)
        case .since(let base): (old, new) = (base + ":", nil)
        }
        @Sendable func stored(_ object: String) async -> Data? {
            guard let size = try? await read(["cat-file", "-s", object]).trimmed, let size = Int(size), size <= limit else { return nil }
            return try? await read(["cat-file", converted ? "--filters" : "blob", object]).stdout
        }
        async let before = [.added, .untracked].contains(file.kind) ? nil : stored(old + (file.oldPath ?? file.path))
        async let after = file.kind == .deleted ? nil : new == nil ? onDisk(file.path, limit: limit) : stored(new! + file.path)
        return await (before, after)
    }

    private func onDisk(_ path: String, limit: Int) async -> Data? {
        let url = root.appendingPathComponent(path)
        // Git stores where a link points, not the file behind it.
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true,
              (info.fileSize ?? 0) <= limit else { return nil }
        return try? Data(contentsOf: url)
    }

    /// Turns a branch, tag or sha into a commit sha. Anything else, including text that
    /// looks like an option, is refused, so the result is safe to pass to other commands.
    public func resolveCommit(_ revision: String) async throws -> String {
        let result = revision.isEmpty || revision.hasPrefix("-") ? nil
            : try await read(["rev-parse", "--verify", "--quiet", "\(revision)^{commit}"], accept: [0, 1, 128])
        guard let result, result.status == 0 else {
            throw CommandError(command: "git rev-parse", status: 1, message: "“\(revision)” isn't a branch, tag or commit in this repository.")
        }
        return result.trimmed
    }

    /// Commits filtered by starting point, path, message or changed text. Without `from`, every branch and tag is searched.
    public func log(from sha: String?, path: String?, message: String?, changedText: String?, skip: Int, limit: Int) async throws -> [Commit] {
        var args = ["log", "--date-order", "--format=\(Parsers.logFormat)", "-n", "\(limit)", "--skip=\(skip)"]
        if let message { args += ["-i", "--fixed-strings", "--grep=\(message)"] }
        if let changedText { args.append("-S\(changedText)") }
        if let sha { args.append(sha) }
        else { args += ["--branches", "--remotes", "--tags"] + (try await hasCommits() ? ["HEAD"] : []) }
        return Parsers.log(try await read(args + ["--"] + (path.map { [$0] } ?? [])).stdout)
    }

    /// File modes of each side of a conflict: 1 is the common ancestor, 2 ours, 3 theirs.
    /// A missing side means that side deleted the file, or never had it.
    public func conflictSides(_ path: String) async throws -> [Int: String] {
        var sides: [Int: String] = [:]
        for entry in Parsers.fields(try await read(["ls-files", "-u", "-z", "--", path]).stdout) {
            let parts = entry.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2, parts[1] == path else { continue }
            let info = parts[0].split(separator: " ")
            if info.count == 3, let stage = Int(info[2]) { sides[stage] = String(info[0]) }
        }
        return sides
    }

    /// The stored content of one side of a conflict.
    public func conflictContent(_ path: String, side: Int) async throws -> Data {
        try await read(["show", ":\(side):\(path)"]).stdout
    }

    public func history(of path: String, limit: Int = 500) async throws -> [Commit] {
        Parsers.log(try await read(["log", "--follow", "--format=\(Parsers.logFormat)", "-n", "\(limit)", "--", path]).stdout)
    }

    public func blame(_ path: String, at sha: String? = nil) async throws -> [BlameLine] {
        Parsers.blame(try await read(["blame", "--porcelain"] + (sha.map { [$0] } ?? []) + ["--", path]).stdout)
    }

    /// Shas matching a message, author, sha prefix or changed text across all branches.
    public func searchContent(_ text: String) async throws -> Set<String> {
        let out = try await read(["log", "--all", "--format=%H", "-n", "1000", "-S\(text)", "--"]).out
        return Set(out.split(separator: "\n").map(String.init))
    }

    // MARK: Index and working tree

    public func stage(_ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await run("add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul", stdin: Self.nulList(paths))
    }
    public func stageAll() async throws {
        let here = Worktree(path: root.path)
        guard try await worktrees().contains(where: { here.contains($0.url) }) else {
            try await run("add", "-A")
            return
        }
        // `add -A` would add a worktree inside this folder as if it were a submodule.
        let status = try await status()
        try await stage((status.unstaged + status.conflicted).flatMap { [$0.oldPath, $0.path].compactMap { $0 } })
    }

    public func unstage(_ files: [FileChange]) async throws {
        guard !files.isEmpty else { return }
        let list = Self.nulList(files.flatMap { [$0.oldPath, $0.path].compactMap { $0 } })
        if try await hasCommits() {
            try await run("reset", "-q", "--pathspec-from-file=-", "--pathspec-file-nul", stdin: list)
        } else {
            try await run("rm", "-r", "-q", "--cached", "--pathspec-from-file=-", "--pathspec-file-nul", stdin: list)
        }
    }

    private static func nulList(_ paths: [String]) -> Data { Data(paths.joined(separator: "\0").utf8) }

    public func hasCommits() async throws -> Bool {
        try await read(["rev-parse", "--verify", "--quiet", "HEAD"], accept: [0, 1]).status == 0
    }

    /// Reverts unstaged changes. Untracked files go to the Trash so they can be recovered.
    public func discard(_ files: [FileChange]) async throws {
        let tracked = files.filter { $0.kind != .untracked }.map(\.path)
        if !tracked.isEmpty {
            try await run("restore", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul", stdin: Self.nulList(tracked))
        }
        for file in files where file.kind == .untracked {
            try Self.moveToTrash(root.appendingPathComponent(file.path))
        }
    }

    public enum LineAction: Sendable { case stage, unstage, discard }

    /// Applies only the selected diff lines.
    public func apply(_ action: LineAction, lines: Set<Int>, of diff: FileDiff, file: FileChange) async throws {
        let reverse = action != .stage
        // Its unchanged lines may differ from the real ones, so a patch made from it could be wrong.
        guard !diff.ignoresWhitespace else {
            throw CommandError(command: "git apply", status: 1, message: "Show whitespace changes first, then choose the lines again.")
        }
        guard let patch = PatchBuilder.patch(from: diff, selecting: lines, reverse: reverse) else { return }
        if action == .stage, file.kind == .untracked {
            // Register the path first, so the rest of the file stays visible as unstaged.
            try await run("add", "--intent-to-add", "--", file.path)
        }
        var args = ["apply", "--whitespace=nowarn"]
        if action != .discard { args.append("--cached") }
        if reverse { args.append("--reverse") }
        try await Self.git(args + ["-"], in: root, stdin: patch)
    }

    public func ignore(_ pattern: String) throws {
        let url = root.appendingPathComponent(".gitignore")
        var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        try (text + pattern + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: Committing

    public func commit(message: String, amend: Bool = false) async throws {
        try await Self.git(["commit", "-F", "-"] + (amend ? ["--amend"] : []), in: root, stdin: Data(message.utf8))
    }

    /// Moves the branch back one commit and leaves its changes staged.
    public func undoLastCommit() async throws {
        if try await read(["rev-parse", "--verify", "--quiet", "HEAD^"], accept: [0, 1]).status == 0 {
            try await run("reset", "--soft", "HEAD^")
        } else {
            try await run("update-ref", "-d", "HEAD")
        }
    }

    public func lastCommitMessage() async throws -> String {
        try await read(["log", "-1", "--format=%B"]).trimmed
    }

    // MARK: Branches and tags

    public func isValidBranchName(_ name: String) async -> Bool {
        (try? await read(["check-ref-format", "--branch", name])) != nil
    }

    public func checkout(_ ref: Ref) async throws {
        switch ref.kind {
        case .local: try await run("switch", ref.name)
        case .tag: try await run("switch", "--detach", ref.fullName)
        case .remote:
            // Reuse the local branch when there is one, otherwise create it with tracking.
            let local = ref.localName
            let exists = try await read(["show-ref", "--verify", "--quiet", "refs/heads/\(local)"], accept: [0, 1]).status == 0
            if exists { try await run("switch", local) }
            else { try await run("switch", "--track", "-c", local, ref.fullName) }
        }
    }
    public func checkoutDetached(_ sha: String) async throws { try await run("switch", "--detach", sha) }

    public func createBranch(_ name: String, at start: String?, checkout: Bool) async throws {
        guard await isValidBranchName(name) else {
            throw CommandError(command: "git branch", status: 1, message: "“\(name)” isn't a valid branch name.")
        }
        let start = start.map { [$0] } ?? []
        try await Self.git((checkout ? ["switch", "--no-track", "-c", name] : ["branch", "--no-track", name]) + start, in: root)
    }
    public func renameBranch(_ old: String, to new: String) async throws { try await run("branch", "-m", "--", old, new) }
    public func deleteBranch(_ name: String, force: Bool) async throws {
        try await run("branch", force ? "-D" : "-d", "--", name)
    }
    public func setUpstream(_ upstream: String?, for branch: String) async throws {
        if let upstream { try await run("branch", "--set-upstream-to=\(upstream)", "--", branch) }
        else { try await run("branch", "--unset-upstream", "--", branch) }
    }

    public func createTag(_ name: String, at sha: String, message: String) async throws {
        if message.isEmpty { try await run("tag", "--no-sign", "--", name, sha) }
        else { try await run("tag", "-a", "-F", "-", "--", name, sha, stdin: Data(message.utf8)) }
    }
    public func deleteTag(_ name: String) async throws { try await run("tag", "-d", "--", name) }

    // MARK: Integrating

    public func merge(_ ref: String, noFastForward: Bool = false) async throws {
        try await Self.git(["merge", "--no-edit"] + (noFastForward ? ["--no-ff"] : []) + ["--", ref], in: root)
    }
    public func rebase(onto ref: String) async throws { try await run("rebase", "--end-of-options", ref) }

    /// Merges any branch into a local one, checking the target out first when needed.
    public func merge(_ source: Ref, into target: Ref, noFastForward: Bool = false) async throws {
        if !target.isHead { try await run("switch", target.name) }
        // The full name can't be confused with a tag, but git would put "refs/heads/…" in the
        // message, so write the message git uses for short names.
        let kind = source.kind == .remote ? "remote-tracking branch" : "branch"
        let suffix = ["main", "master"].contains(target.name) ? "" : " into \(target.name)"
        try await Self.git(["merge"] + (noFastForward ? ["--no-ff"] : [])
            + ["-m", "Merge \(kind) '\(source.name)'\(suffix)", "--", source.fullName], in: root)
    }
    /// Moves a local branch forward to `source`. Git refuses if that would drop commits.
    /// A branch that isn't checked out moves without touching the working tree.
    public func fastForward(_ target: Ref, to source: Ref) async throws {
        if target.isHead { try await run("merge", "--ff-only", source.fullName) }
        else { try await run("fetch", "--no-tags", "--no-prune", ".", "\(source.fullName):\(target.fullName)") }
    }
    /// Checks out `source` and replays its commits on top of `target`.
    public func rebase(_ source: Ref, onto target: Ref) async throws {
        try await run("rebase", "--end-of-options", target.fullName, source.name)
    }

    public func cherryPick(_ commit: Commit) async throws {
        try await Self.git(["cherry-pick"] + (commit.isMerge ? ["-m", "1"] : []) + [commit.sha], in: root)
    }
    public func revert(_ commit: Commit) async throws {
        try await Self.git(["revert", "--no-edit"] + (commit.isMerge ? ["-m", "1"] : []) + [commit.sha], in: root)
    }
    public func reset(to sha: String, mode: ResetMode) async throws { try await run("reset", "--\(mode.rawValue)", sha) }

    @discardableResult
    public func continueOperation(_ op: OngoingOperation) async throws -> Bool { try await resume(op, "--continue") }
    @discardableResult
    public func abortOperation(_ op: OngoingOperation) async throws -> Bool { try await resume(op, "--abort") }
    @discardableResult
    public func skipOperation(_ op: OngoingOperation) async throws -> Bool { try await resume(op, "--skip") }

    /// Takes one side of a conflicted file. A side that deleted the file deletes it here too.
    public func resolve(_ path: String, useOurs: Bool) async throws {
        let stage = useOurs ? "2" : "3"
        let entries = try await read(["ls-files", "-u", "-z", "--", path]).stdout
        let hasSide = Parsers.fields(entries).contains { $0.split(separator: "\t").first?.hasSuffix(" \(stage)") == true }
        if hasSide {
            try await run("checkout", useOurs ? "--ours" : "--theirs", "--", path)
            try await run("add", "--", path)
        } else {
            try await run("rm", "-q", "--ignore-unmatch", "--", path)
        }
    }

    // MARK: Stash

    public func stashPush(message: String, includeUntracked: Bool) async throws {
        try await Self.git(["stash", "push"] + (includeUntracked ? ["--include-untracked"] : [])
            + (message.isEmpty ? [] : ["-m", message]), in: root)
    }
    public func stashApply(_ stash: Stash) async throws { try await run("stash", "apply", stash.sha) }

    /// Selectors shift when another tool touches the stash, so confirm the sha before removing.
    private func currentSelector(_ stash: Stash) async throws -> String {
        guard let match = try await stashes().first(where: { $0.sha == stash.sha }) else {
            throw CommandError(command: "git stash", status: 1, message: "That stash no longer exists.")
        }
        return match.selector
    }
    public func stashPop(_ stash: Stash) async throws { try await run("stash", "pop", currentSelector(stash)) }
    public func stashDrop(_ stash: Stash) async throws { try await run("stash", "drop", currentSelector(stash)) }

    // MARK: Remotes

    private func network(_ args: [String], _ credentials: [GitCredential], _ onProgress: Progress?) async throws {
        try await Self.git(args, in: root, credentials: credentials, onProgress: onProgress)
    }

    public func fetch(credentials: [GitCredential], onProgress: Progress? = nil) async throws {
        try await network(["fetch", "--all", "--prune", "--progress"], credentials, onProgress)
    }

    public func pull(_ mode: PullMode, credentials: [GitCredential], onProgress: Progress? = nil) async throws {
        let flags = switch mode {
        case .fastForward: ["--ff-only"]
        case .merge: ["--no-rebase", "--ff", "--no-edit"]
        case .rebase: ["--rebase"]
        }
        try await network(["pull", "--progress"] + flags, credentials, onProgress)
    }

    /// Pushes a branch to its upstream, or publishes it to `remote` and starts tracking.
    public func push(_ branch: Ref, remote: String, force: Bool, credentials: [GitCredential], onProgress: Progress? = nil) async throws {
        var remote = remote, target = "refs/heads/\(branch.name)"
        if let upstream = branch.upstreamName, !branch.upstreamGone,
           let match = try await remotes().filter({ upstream.hasPrefix($0.name + "/") }).max(by: { $0.name.count < $1.name.count }) {
            remote = match.name
            target = "refs/heads/" + upstream.dropFirst(match.name.count + 1)
        }
        try await network(["push", "--progress", "--set-upstream"] + (force ? ["--force-with-lease"] : [])
            + ["--", remote, "\(branch.fullName):\(target)"], credentials, onProgress)
    }
    public func pushTag(_ name: String, remote: String, credentials: [GitCredential]) async throws {
        try await network(["push", "--", remote, "refs/tags/\(name)"], credentials, nil)
    }
    public func deleteRemoteBranch(_ ref: Ref, remote: String, credentials: [GitCredential]) async throws {
        try await network(["push", "--delete", "--", remote, "refs/heads/" + ref.name.dropFirst(remote.count + 1)], credentials, nil)
    }
    public func addRemote(_ name: String, url: String) async throws { try await run("remote", "add", "--", name, url) }
    public func removeRemote(_ name: String) async throws { try await run("remote", "remove", "--", name) }
    public func setRemoteURL(_ name: String, url: String) async throws { try await run("remote", "set-url", "--", name, url) }

    // MARK: Identity

    public static func globalConfig(_ key: String) async -> String {
        (try? await git(["config", "--global", "--get", key], in: nil, accept: [0, 1]).trimmed) ?? ""
    }
    public static func setGlobalConfig(_ key: String, _ value: String) async throws {
        try await git(["config", "--global", key, value], in: nil)
    }
}
