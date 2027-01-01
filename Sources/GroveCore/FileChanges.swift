import Foundation

/// What a batch of file changes can have altered.
public struct ChangeScope: Equatable, Sendable {
    /// The repository's own folder or its git data.
    public var repository = false
    /// Files in another worktree's folder.
    public var worktrees = false

    public init(repository: Bool = false, worktrees: Bool = false) { (self.repository, self.worktrees) = (repository, worktrees) }
}

extension GitRepository {
    /// Sorts out which changed files matter. Ignored ones don't show up anywhere, and builds write
    /// thousands of them. Whatever can't be told apart counts as a change.
    public func scope(of paths: Set<String>, worktrees: [Worktree]) async -> ChangeScope {
        let own = Self.realPath(root.path)
        let folders = ([own] + worktrees.filter { !$0.isMissing }.map { Self.realPath($0.path) }).sorted { $0.count > $1.count }
        var scope = ChangeScope(), files: [String: [String]] = [:]
        for path in paths {
            // The innermost one: a worktree can be inside another, where it's often ignored.
            guard let folder = folders.first(where: { path.hasPrefix($0 + "/") }) else {
                if path.contains("/.git/objects/") { continue }
                return ChangeScope(repository: true, worktrees: true)
            }
            let inside = path.dropFirst(folder.count + 1)
            if inside.hasPrefix(".git/") {
                // New objects mean nothing until a branch or the index points at them.
                if !inside.hasPrefix(".git/objects/"), !inside.hasPrefix(".git/lfs/") { scope.repository = true }
            } else { files[folder, default: []].append(path) }
        }
        for (folder, paths) in files where !(folder == own ? scope.repository : scope.worktrees) {
            guard await !Self.allIgnored(paths, in: folder) else { continue }
            if folder == own { scope.repository = true } else { scope.worktrees = true }
        }
        return scope
    }

    private static func allIgnored(_ paths: [String], in folder: String) async -> Bool {
        let input = Data(paths.map { $0 + "\0" }.joined().utf8)
        // Tracked files are never reported, even if a pattern matches them.
        guard let result = try? await git(["check-ignore", "-z", "--stdin"], in: URL(fileURLWithPath: folder),
                                          stdin: input, environment: ["GIT_OPTIONAL_LOCKS": "0"], accept: [0, 1]) else { return false }
        return result.stdout.split(separator: 0).count == paths.count
    }

    /// As file events spell it. Foundation's own version leaves out `/private`.
    private static func realPath(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }
}
