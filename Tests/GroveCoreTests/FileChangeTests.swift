import Foundation
import Testing
@testable import GroveCore

@Suite struct FileChangeTests {
    private let nothing = ChangeScope()
    private let own = ChangeScope(repository: true)

    /// Paths as file events spell them, with symlinks resolved.
    private func scope(_ s: Sandbox, _ paths: String...) async throws -> ChangeScope {
        let root = try #require(realpath(s.repo.root.path, nil).map { String(cString: $0) })
        return await s.repo.scope(of: Set(paths.map { $0.hasPrefix("/") ? $0 : root + "/" + $0 }), worktrees: try await s.repo.worktrees().filter { !$0.isAt(s.repo.root) })
    }
    private func write(_ s: Sandbox, _ path: String) throws {
        let url = s.repo.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: url)
    }

    @Test func skipsIgnoredFilesOnly() async throws {
        let s = try await Sandbox()
        try await s.commit(".gitignore", "Library/\n*.log\n!keep.log\n", "ignore")
        for path in ["Library/a b.bin", "Library/deep/é.bin", "x.log", "keep.log", "new.txt"] { try write(s, path) }
        #expect(try await scope(s, "Library/a b.bin", "Library/deep/é.bin", "x.log") == nothing)
        #expect(try await scope(s, "Library", "Library/gone.bin") == nothing)
        #expect(try await scope(s, "Library/a b.bin", "new.txt") == own)
        #expect(try await scope(s, "keep.log") == own)
        #expect(try await scope(s, ".gitignore") == own)
        #expect(try await scope(s, "deleted.txt") == own)
    }

    @Test func noticesTrackedFilesInIgnoredFolders() async throws {
        let s = try await Sandbox()
        try await s.commit("Library/kept.txt", "a\n", "before it was ignored")
        try await s.commit(".gitignore", "Library/\n", "ignore")
        try write(s, "Library/other.txt")
        #expect(try await scope(s, "Library/other.txt") == nothing)
        #expect(try await scope(s, "Library/other.txt", "Library/kept.txt") == own)
    }

    @Test func noticesGitDataButNotObjects() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "a\n", "one")
        #expect(try await scope(s, ".git/objects/ab/cdef", ".git/lfs/objects/x") == nothing)
        for path in [".git/index", ".git/HEAD", ".git/refs/heads/main", ".git/objects-not"] { #expect(try await scope(s, path) == own) }
    }

    @Test func tellsWorktreesApart() async throws {
        let s = try await Sandbox()
        let first = try await s.commit(".gitignore", "Library/\ntrees/\n", "ignore")
        let inner = s.repo.root.appendingPathComponent("trees/inner"), outer = s.base.appendingPathComponent("outer")
        try await s.repo.addWorktree(at: inner, .newBranch("inner", at: first))
        try await s.repo.addWorktree(at: outer, .newBranch("outer", at: first))
        let other = ChangeScope(worktrees: true), outside = try #require(realpath(outer.path, nil).map { String(cString: $0) })
        // Inside a folder that the main one ignores, but still a worktree.
        #expect(try await scope(s, "trees/inner/new.txt") == other)
        #expect(try await scope(s, "trees/inner/Library/x") == nothing)
        #expect(try await scope(s, outside + "/new.txt") == other)
        #expect(try await scope(s, outside + "/Library/x", "Library/x") == nothing)
        #expect(try await scope(s, outside + "/new.txt", "new.txt") == ChangeScope(repository: true, worktrees: true))
        // Anything unexpected counts as a change.
        #expect(try await scope(s, "/somewhere/else") == ChangeScope(repository: true, worktrees: true))
    }
}
