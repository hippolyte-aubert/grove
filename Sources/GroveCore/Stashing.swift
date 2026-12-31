import Foundation

/// Stashing some of the changes.
///
/// `git stash push -- FILES` isn't used, because it also puts every other staged file into the stash and
/// refuses renamed files. This makes the same kind of commit, so git and other apps can restore it.
extension GitRepository {
    /// - Parameter paths: The files to stash, or nil for every change.
    public func stashPush(message: String, paths: Set<String>?) async throws {
        guard let paths else { return try await stashPush(message: message, includeUntracked: true) }
        let status = try await status()
        guard status.conflicted.isEmpty else { throw refusal("Resolve the conflicts first. Git can't stash while there are any.") }
        let tracked = (status.staged + status.unstaged).filter { $0.kind != .untracked }, new = status.unstaged.filter { $0.kind == .untracked }
        let chosen = (tracked + new).filter { paths.contains($0.path) }
        guard !chosen.isEmpty else { throw refusal("Those files have no changes left to stash.") }
        if tracked.allSatisfy({ paths.contains($0.path) }) {
            if new.allSatisfy({ paths.contains($0.path) }) { return try await stashPush(message: message, includeUntracked: true) }
            if !new.contains(where: { paths.contains($0.path) }) { return try await stashPush(message: message, includeUntracked: false) }
        }
        guard try await hasCommits() else { throw refusal("Make a first commit before stashing. A stash needs one to build on.") }
        guard Self.ongoingOperation(gitDirectory: try await gitDirectory()) != .merge else {
            throw refusal("Finish the merge first. Setting some of its files aside would leave their part out of it.")
        }

        let tip = try await read(["rev-parse", "HEAD"]).trimmed
        // A renamed file is two paths, and both have to go back.
        let all = Set(chosen.map(\.path) + chosen.filter { $0.kind == .renamed }.compactMap(\.oldPath)).sorted()
        let head = try await entries(["ls-tree", "-r", "-z", "HEAD"], among: all)
        let index = try await entries(["ls-files", "--stage", "-z"], among: all)
        for path in all { try checkCanStash(path, isLink: (head[path] ?? index[path] ?? "").hasPrefix("160000 "), isInHead: head[path] != nil) }

        /// On most Macs `a` and `A` are the same file, so changing a name's case leaves both paths on disk.
        func isOnDisk(_ path: String) -> Bool {
            guard isFile(path) else { return false }
            guard index[path] == nil else { return true }
            return !index.keys.contains { $0.lowercased() == path.lowercased() && fileNumber($0) == fileNumber(path) }
        }
        let known = all.filter { head[$0] != nil || index[$0] != nil }, untracked = all.filter { head[$0] == nil && index[$0] == nil }
        let (staged, work) = try await withScratchIndex { scratch in
            func set(_ lines: [String]) async throws {
                guard !lines.isEmpty else { return }
                try await Self.git(["update-index", "-z", "--index-info"], in: root, stdin: Data(lines.map { $0 + "\0" }.joined().utf8), environment: scratch)
            }
            func removal(_ path: String) -> String { "0 \(String(repeating: "0", count: tip.count))\t\(path)" }
            func tree() async throws -> String { try await Self.git(["write-tree"], in: root, environment: scratch).trimmed }
            try await Self.git(["read-tree", "HEAD"], in: root, environment: scratch)
            // Removals first: a file can have taken the place of a folder.
            try await set(known.filter { index[$0] == nil }.map(removal))
            try await set(known.compactMap { path in index[path].map { "\($0)\t\(path)" } })
            let staged = try await tree()
            try await set(known.filter { !isOnDisk($0) }.map(removal))
            try await add(known.filter(isOnDisk), index: scratch)
            return (staged, try await tree())
        }
        let untrackedTree = untracked.isEmpty ? nil : try await withScratchIndex { scratch in
            try await add(untracked, index: scratch)
            return try await Self.git(["write-tree"], in: root, environment: scratch).trimmed
        }

        let on = status.branch ?? "(no branch)"
        let base = "\(on): \(try await read(["log", "-1", "--format=%h %s", "HEAD"]).trimmed)"
        let title = message.isEmpty ? "WIP on \(base)" : "On \(on): \(message)"
        // Without a name set up, git signs stashes like this too.
        let committer = try await read(["var", "GIT_COMMITTER_IDENT"], accept: [0, 1, 128]), author = try await read(["var", "GIT_AUTHOR_IDENT"], accept: [0, 1, 128])
        let identity = committer.status == 0 && author.status == 0 ? [:] : ["GIT_AUTHOR_NAME": "git stash", "GIT_AUTHOR_EMAIL": "git@stash", "GIT_COMMITTER_NAME": "git stash", "GIT_COMMITTER_EMAIL": "git@stash"]
        func commit(_ tree: String, _ parents: [String], _ message: String) async throws -> String {
            try await Self.git(["commit-tree", tree] + parents.flatMap { ["-p", $0] } + ["-m", message], in: root, environment: identity).trimmed
        }
        var parents = [tip, try await commit(staged, [tip], "index on \(base)")]
        if let untrackedTree { parents.append(try await commit(untrackedTree, [], "untracked files on \(base)")) }
        try await run("stash", "store", "-m", title, try await commit(work, parents, title))

        // Everything is saved, so the files can go.
        do {
            try await onPaths(["rm", "-q", "-f"], known.filter { head[$0] == nil })
            for path in untracked { try remove(path) }
            try await onPaths(["restore", "--source=HEAD", "--staged", "--worktree"], known.filter { head[$0] != nil })
        } catch {
            throw refusal("Your changes are in Stashes, but some of them are also still in the folder.\n\n\(error.localizedDescription)")
        }
    }

    /// The new files in a stash. Git keeps them in a commit of their own.
    public func newFiles(in stash: Stash) async throws -> (commit: String, files: [FileChange])? {
        guard stash.internalParents.count == 2 else { return nil }
        let commit = stash.internalParents[1]
        return (commit, try await detail(of: commit).files)
    }

    private func refusal(_ message: String) -> CommandError { CommandError(command: "git stash", status: 1, message: message) }

    /// Mode and object by path.
    private func entries(_ command: [String], among paths: [String]) async throws -> [String: String] {
        let wanted = Set(paths)
        var found: [String: String] = [:]
        for line in Parsers.fields(try await read(command).stdout) {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let path = String(line[line.index(after: tab)...]), info = line[..<tab].split(separator: " ")
            guard wanted.contains(path), info.count == 3 else { continue }
            // ls-tree says "mode type object", ls-files "mode object stage".
            found[path] = "\(info[0]) \(info[1].count > 10 ? info[1] : info[2])"
        }
        return found
    }

    /// Restoring a file removes whatever took its place, so stop if that isn't part of the stash.
    private func checkCanStash(_ path: String, isLink: Bool, isInHead: Bool) throws {
        func type(_ path: String) -> FileAttributeType? {
            try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.type] as? FileAttributeType
        }
        if isLink || path.hasSuffix("/") { throw refusal("“\(path)” is a repository of its own, so it can't go into a stash with only some of your changes. Leave it out, or stash everything.") }
        guard isInHead else { return }
        var folder = (path as NSString).deletingLastPathComponent
        var isBlocked = type(path) == .typeDirectory
        while !folder.isEmpty, !isBlocked {
            if let type = type(folder), type != .typeDirectory { isBlocked = true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        if isBlocked { throw refusal("Something else is now where “\(path)” was, and stashing only some files would delete it. Stash everything instead.") }
    }

    private func fileNumber(_ path: String) -> Int? {
        try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.systemFileNumber] as? Int
    }

    private func onPaths(_ command: [String], _ paths: [String]) async throws {
        guard !paths.isEmpty else { return }
        try await Self.git(command + ["--pathspec-from-file=-", "--pathspec-file-nul"], in: root, stdin: Data(paths.joined(separator: "\0").utf8))
    }

    /// Deletes a file, and the folders that leaves empty, as git does.
    private func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(path))
        var folder = (path as NSString).deletingLastPathComponent
        while !folder.isEmpty, rmdir(root.appendingPathComponent(folder).path) == 0 { folder = (folder as NSString).deletingLastPathComponent }
    }
}
