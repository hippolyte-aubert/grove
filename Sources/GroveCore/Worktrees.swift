import Foundation

/// A folder with its own checked-out branch, sharing one repository with the others.
public struct Worktree: Identifiable, Hashable, Sendable {
    public let path: String
    /// nil before the first commit.
    public var head: String?
    /// nil when a commit is checked out instead of a branch, which is also the case during a rebase.
    public var branch: String?
    /// The folder the repository was created in. Git can't remove it.
    public var isMain = false
    /// Why the worktree is locked: empty when no reason was given, nil when it isn't locked.
    public var lockReason: String?
    /// The folder was deleted or moved, or is on a disk that isn't connected.
    public var isMissing = false

    public init(path: String) { self.path = path }
    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path) }
    public var name: String { url.lastPathComponent }
    public func isAt(_ folder: URL) -> Bool { Self.resolved(url) == Self.resolved(folder) }
    func contains(_ folder: URL) -> Bool { Self.resolved(folder).hasPrefix(Self.resolved(url) + "/") }
    private static func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
}

/// Everything a folder has that `base` doesn't, committed or not.
public struct WorktreeComparison: Equatable, Sendable {
    /// The commit both sides share, which the files are compared with.
    public let base: String
    public let ahead: Int
    public let behind: Int
    public let files: [FileChange]
}

/// What goes away with a worktree's folder.
public struct WorktreeRemoval: Equatable, Sendable {
    public let changedFiles: Int
    /// Ignored files and folders, such as `.env` or build output.
    public let ignored: [String]
    /// Commits that no branch, tag or remote has.
    public let unreachableCommits: Int
}

extension Parsers {
    public static func worktrees(_ data: Data) -> [Worktree] {
        var list: [Worktree] = [], current: Worktree?, isFirst = true, isBare = false
        func finish() {
            if let current, !isBare { list.append(current) }
            if current != nil { isFirst = false }
            current = nil
            isBare = false
        }
        for field in fields(data) {
            let parts = field.split(separator: " ", maxSplits: 1).map(String.init)
            let value = parts.count > 1 ? parts[1] : ""
            switch parts.first {
            case nil: finish()  // an empty field ends each record
            case "worktree":
                finish()
                current = Worktree(path: value)
                current?.isMain = isFirst
            case "HEAD": current?.head = value.allSatisfy { $0 == "0" } ? nil : value
            case "branch": current?.branch = value.hasPrefix("refs/heads/") ? String(value.dropFirst("refs/heads/".count)) : value
            case "locked": current?.lockReason = value
            case "prunable": current?.isMissing = true
            case "bare": isBare = true
            default: break
            }
        }
        finish()
        return list
    }
}

extension GitRepository {
    /// Every folder of this repository, the main one first.
    public func worktrees() async throws -> [Worktree] {
        Parsers.worktrees(try await read(["worktree", "list", "--porcelain", "-z"]).stdout).map { tree in
            var tree = tree
            if !FileManager.default.fileExists(atPath: tree.path) { tree.isMissing = true }
            return tree
        }
    }

    /// Where branches and other shared data live. Differs from `gitDirectory` in a linked worktree.
    public func commonDirectory() async throws -> URL {
        URL(fileURLWithPath: try await read(["rev-parse", "--path-format=absolute", "--git-common-dir"]).trimmed)
    }

    /// Whether `path`, which git reports as one untracked item, is a worktree of some repository.
    func isWorktreeFolder(_ path: String) -> Bool {
        guard path.hasSuffix("/"),
              let link = try? String(contentsOf: root.appendingPathComponent(path + ".git"), encoding: .utf8) else { return false }
        return link.hasPrefix("gitdir:") && link.contains("/worktrees/")
    }

    public enum WorktreeSource: Sendable {
        /// Starts a branch at a commit.
        case newBranch(String, at: String)
        /// Uses a branch. For a remote one, a local branch that tracks it is created.
        case existing(Ref)
    }

    public func addWorktree(at folder: URL, _ source: WorktreeSource) async throws {
        let options: [String], start: String
        switch source {
        case .newBranch(let name, let sha):
            guard await isValidBranchName(name) else {
                throw CommandError(command: "git worktree", status: 1, message: "“\(name)” isn't a valid branch name.")
            }
            (options, start) = (["--no-track", "-b", name], sha)
        case .existing(let ref) where ref.kind == .remote:
            (options, start) = (["--track", "-b", ref.localName], ref.fullName)
        case .existing(let ref): (options, start) = ([], ref.name)
        }
        try await Self.git(["worktree", "add"] + options + ["--", folder.path, start], in: root)
    }

    public func unlockWorktree(_ tree: Worktree) async throws { try await run("worktree", "unlock", "--", tree.path) }

    /// Looks at what removing a worktree would take with it.
    public func removal(of tree: Worktree) async throws -> WorktreeRemoval {
        var unreachable = 0
        if tree.branch == nil, let head = tree.head {
            unreachable = Int(try await read(["rev-list", "--count", head, "--not", "--branches", "--tags", "--remotes"]).trimmed) ?? 0
        }
        guard !tree.isMissing else { return WorktreeRemoval(changedFiles: 0, ignored: [], unreachableCommits: unreachable) }
        let folder = GitRepository(root: tree.url)
        let ignored = try await folder.read(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"]).stdout
        return WorktreeRemoval(changedFiles: try await folder.status().changedFileCount,
                               ignored: Parsers.fields(ignored).filter { !$0.isEmpty }, unreachableCommits: unreachable)
    }

    /// Moves the folder to the Trash, then has git forget it. The branch stays. `git worktree remove`
    /// would delete the folder for good, including ignored files, which it doesn't mention.
    public func removeWorktree(_ tree: Worktree, trash: (URL) throws -> Void = GitRepository.moveToTrash) async throws {
        func refuse(_ reason: String) -> CommandError { CommandError(command: "git worktree remove", status: 1, message: reason) }
        // Look again: an agent may have locked or changed it since the list was read.
        let all = try await worktrees()
        guard let tree = all.first(where: { $0.path == tree.path }) else { throw refuse("That worktree no longer exists.") }
        guard !tree.isMain else { throw refuse("This is the repository's main folder.") }
        guard !tree.isAt(root) else { throw refuse("Open another folder of this repository to remove this one.") }
        if let reason = tree.lockReason { throw refuse(reason.isEmpty ? "The worktree is locked." : "The worktree is locked: \(reason)") }
        if let inner = all.first(where: { !$0.isMissing && tree.contains($0.url) }) {
            throw refuse("Another worktree, “\(inner.name)”, is inside this folder. Remove that one first.")
        }
        if !tree.isMissing { try trash(tree.url) }
        try await run("worktree", "remove", "--", tree.path)
    }

    public static func moveToTrash(_ url: URL) throws {
        #if DEBUG
        // Keeps test runs out of the real Trash.
        if let folder = ProcessInfo.processInfo.environment["GROVE_TRASH"] {
            let place = URL(fileURLWithPath: folder).appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            return try FileManager.default.moveItem(at: url, to: place)
        }
        #endif
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    // MARK: Comparing

    /// Compares this folder, as it is on disk, with the point where it split off from `sha`.
    public func comparison(with sha: String) async throws -> WorktreeComparison {
        let shared = try await read(["merge-base", sha, "HEAD"], accept: [0, 1])
        let base = shared.status == 0 ? shared.trimmed : sha  // unrelated histories
        async let counts = read(["rev-list", "--left-right", "--count", "\(sha)...HEAD"])
        async let names = read(["diff", "--name-status", "-z", "-M", base, "--"])
        async let numbers = read(["diff", "--numstat", "-z", "-M", base, "--"])
        async let status = status()
        let stats = Parsers.numstat(try await numbers.stdout)
        var files = Parsers.nameStatus(try await names.stdout).map { change in
            var change = change
            change.additions = stats[change.path]?.0
            change.deletions = stats[change.path]?.1
            return change
        }
        let known = Set(files.map(\.path))
        files += try await status.unstaged.filter { $0.kind == .untracked && !known.contains($0.path) }
        let sides = try await counts.out.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        return WorktreeComparison(base: base, ahead: sides.last ?? 0, behind: sides.first ?? 0,
                                  files: files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
    }

    /// One file of a comparison.
    public func diff(_ file: FileChange, since base: String) async throws -> FileDiff {
        if file.kind == .untracked { return try await diff(workingFile: file, staged: false) }
        let paths = [file.oldPath, file.path].compactMap { $0 }
        return DiffParser.parse(try await read(["diff"] + Self.diffOptions + ["-M", base, "--"] + paths).stdout)
    }
}
