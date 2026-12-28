import Foundation
import Testing
@testable import GroveCore

@Suite struct WorktreeTests {
    /// A folder next to the sandbox's repository.
    private func folder(_ s: Sandbox, _ name: String) -> URL { s.base.appendingPathComponent(name) }
    private func tree(_ s: Sandbox, _ name: String) async throws -> Worktree {
        try #require(try await s.repo.worktrees().first { $0.name == name })
    }
    private func write(_ url: URL, _ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: url.appendingPathComponent(path))
    }
    /// Stands in for the Trash.
    private func bin(_ s: Sandbox) -> (URL) throws -> Void {
        { try FileManager.default.moveItem(at: $0, to: s.base.appendingPathComponent("trashed-" + $0.lastPathComponent)) }
    }

    @Test func parsesEveryKindOfRecord() {
        let zero = String(repeating: "0", count: 40)
        let text = ["worktree /r/bare.git", "bare", "",
                    "worktree /r/with space\nand newline", "HEAD abc", "branch refs/heads/feature/x", "",
                    "worktree /r/locked", "HEAD def", "detached", "locked in use by agent", "",
                    "worktree /r/new", "HEAD \(zero)", "branch refs/heads/main", "locked", "",
                    "worktree /r/gone", "HEAD abc", "detached", "prunable gitdir file points to non-existent location", "", ""].joined(separator: "\0")
        let list = Parsers.worktrees(Data(text.utf8))
        #expect(list.map(\.path) == ["/r/with space\nand newline", "/r/locked", "/r/new", "/r/gone"])
        #expect(list.map(\.branch) == ["feature/x", nil, "main", nil])
        #expect(list.map(\.lockReason) == [nil, "in use by agent", "", nil])
        #expect(list.map(\.head) == ["abc", "def", nil, "abc"])
        #expect(list.map(\.isMissing) == [false, false, false, true])
        #expect(!list.contains { $0.isMain })  // the bare repository is the main one
    }

    @Test func createsFromNewLocalAndRemoteBranches() async throws {
        let s = try await Sandbox()
        let first = try await s.commit("a.txt", "a\n", "one")
        try await s.commit("a.txt", "b\n", "two")
        try await s.repo.run("branch", "topic")
        try await s.repo.run("tag", "topic", first)  // same name as the branch
        try await s.repo.run("update-ref", "refs/remotes/origin/team/x", first)
        try await s.repo.run("remote", "add", "origin", s.base.path)

        try await s.repo.addWorktree(at: folder(s, "new"), .newBranch("feature/new", at: first))
        try await s.repo.addWorktree(at: folder(s, "deep/er/local"), .existing(try #require(try await s.repo.refs().first { $0.fullName == "refs/heads/topic" })))
        try await s.repo.addWorktree(at: folder(s, "remote"), .existing(try await s.ref("origin/team/x")))
        let list = try await s.repo.worktrees()
        #expect(Set(list.map(\.branch)) == ["main", "feature/new", "topic", "team/x"])
        #expect(list.first?.isMain == true && list.first?.isAt(s.repo.root) == true)
        #expect(try await tree(s, "new").head == first)
        #expect(try await tree(s, "local").head == (try await s.head()))
        #expect(try await s.ref("team/x").upstreamName == "origin/team/x")
        #expect(try await s.ref("feature/new").upstream == nil)

        await #expect(throws: CommandError.self) { try await s.repo.addWorktree(at: folder(s, "bad"), .newBranch("-bad", at: first)) }
        await #expect(throws: CommandError.self) { try await s.repo.addWorktree(at: folder(s, "again"), .existing(try await s.ref("feature/new"))) }
        #expect(!FileManager.default.fileExists(atPath: folder(s, "bad").path))
        // Both share the main repository's data.
        let linked = GitRepository(root: folder(s, "new"))
        let common = try await linked.commonDirectory().resolvingSymlinksInPath().path
        #expect(common == s.repo.root.appendingPathComponent(".git").resolvingSymlinksInPath().path)
    }

    @Test func worktreesInsideTheRepositoryStayOutOfIt() async throws {
        let s = try await Sandbox()
        let head = try await s.commit("a.txt", "a\n", "one")
        try await s.repo.addWorktree(at: s.repo.root.appendingPathComponent(".agents/one"), .newBranch("one", at: head))
        #expect(try await s.repo.status().isClean)
        try s.write("a.txt", "b\n")
        try s.write("new.txt", "n\n")
        #expect(try await s.repo.status().unstaged.map(\.path) == ["a.txt", "new.txt"])
        try await s.repo.stageAll()
        #expect(try await s.repo.status().staged.map(\.path) == ["a.txt", "new.txt"])
        #expect(try await s.repo.run("ls-files").out == "a.txt\nnew.txt\n")
    }

    @Test func comparesCommitsAndUncommittedWork() async throws {
        let s = try await Sandbox()
        try s.write("moved.txt", (1...30).map { "row \($0)\n" }.joined())
        let base = try await s.commit("a.txt", "a\n", "base")
        let url = folder(s, "agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: base))
        let agent = GitRepository(root: url)
        try write(url, "done.txt", "done\n")
        try await agent.run("mv", "moved.txt", "renamed.txt")
        try await agent.stageAll()
        try await agent.commit(message: "agent work")
        try write(url, "a.txt", "a\nedited\n")
        try write(url, "fresh.txt", "fresh\n")
        try await s.commit("only-main.txt", "m\n", "main moved on")

        let result = try await agent.comparison(with: try await s.head())
        #expect(result.base == base && result.ahead == 1 && result.behind == 1)
        #expect(result.files.map(\.path) == ["a.txt", "done.txt", "fresh.txt", "renamed.txt"])
        #expect(result.files.map(\.kind) == [.modified, .added, .untracked, .renamed])
        #expect(result.files[0].additions == 1 && result.files[3].oldPath == "moved.txt")
        for (file, added) in zip(result.files, [1, 1, 1, 0]) {
            #expect(try await agent.diff(file, since: result.base).additions == added)
        }
        // A folder with no history in common is compared with the other side directly.
        try await s.repo.run("checkout", "-q", "--orphan", "other")
        let other = try await s.commit("x.txt", "x\n", "unrelated")
        #expect(try await agent.comparison(with: other).base == other)
    }

    @Test func removalReportsWhatWouldGo() async throws {
        let s = try await Sandbox()
        let head = try await s.commit(".gitignore", "*.env\nbuild/\n", "one")
        let url = folder(s, "agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: head))
        #expect(try await s.repo.removal(of: try await tree(s, "agent")) == WorktreeRemoval(changedFiles: 0, ignored: [], unreachableCommits: 0))
        try write(url, "local.env", "SECRET\n")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("build"), withIntermediateDirectories: true)
        try write(url, "build/out.o", "o\n")
        let agent = GitRepository(root: url)
        try await agent.run("switch", "-q", "--detach")
        try write(url, "b.txt", "b\n")
        try await agent.stageAll()
        try await agent.commit(message: "on no branch")
        try write(url, "c.txt", "c\n")
        let removal = try await s.repo.removal(of: try await tree(s, "agent"))
        #expect(removal == WorktreeRemoval(changedFiles: 1, ignored: ["build/", "local.env"], unreachableCommits: 1))
        // The graph can still show that commit.
        let detached = try #require(try await tree(s, "agent").head)
        #expect(try await s.repo.log(limit: 10, heads: [detached]).first?.subject == "on no branch")
        #expect(try await s.repo.log(limit: 10).first?.subject == "one")
    }

    @Test func removingKeepsTheBranchAndTheFiles() async throws {
        let s = try await Sandbox()
        let head = try await s.commit(".gitignore", "*.env\n", "one")
        let url = folder(s, "agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: head))
        try write(url, "local.env", "SECRET\n")
        try write(url, "draft.txt", "draft\n")
        try await s.repo.removeWorktree(try await tree(s, "agent"), trash: bin(s))
        #expect(try await s.repo.worktrees().count == 1)
        #expect(try await s.ref("agent").sha == head)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        for file in ["local.env", "draft.txt"] {
            #expect(FileManager.default.fileExists(atPath: folder(s, "trashed-agent").appendingPathComponent(file).path))
        }
        // The folder and branch can be used again straight away.
        try await s.repo.addWorktree(at: url, .existing(try await s.ref("agent")))
    }

    @Test func refusesToRemoveWhatItShouldNot() async throws {
        let s = try await Sandbox()
        let head = try await s.commit("a.txt", "a\n", "one")
        let url = folder(s, "agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: head))
        let stale = try await tree(s, "agent")
        let agent = GitRepository(root: url)
        try await agent.addWorktree(at: url.appendingPathComponent("inner"), .newBranch("inner", at: head))
        let never: (URL) throws -> Void = { _ in Issue.record("nothing should be moved") }

        await #expect(throws: CommandError.self) { try await s.repo.removeWorktree(stale, trash: never) }  // holds another worktree
        try await s.repo.removeWorktree(try await tree(s, "inner"), trash: bin(s))
        await #expect(throws: CommandError.self) { try await agent.removeWorktree(stale, trash: never) }  // from inside itself
        let main = try #require(try await s.repo.worktrees().first)
        await #expect(throws: CommandError.self) { try await agent.removeWorktree(main, trash: never) }
        // Locked after the list was read.
        try await s.repo.run("worktree", "lock", "--reason", "agent running", url.path)
        let error = await #expect(throws: CommandError.self) { try await s.repo.removeWorktree(stale, trash: never) }
        #expect(error?.message.contains("agent running") == true)
        try await s.repo.unlockWorktree(stale)
        try await s.repo.removeWorktree(stale, trash: bin(s))
        await #expect(throws: CommandError.self) { try await s.repo.removeWorktree(stale, trash: never) }  // already gone
    }

    @Test func forgetsAFolderThatIsGone() async throws {
        let s = try await Sandbox()
        let head = try await s.commit("a.txt", "a\n", "one")
        let url = folder(s, "agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: head))
        try FileManager.default.removeItem(at: url)
        let missing = try await tree(s, "agent")
        #expect(missing.isMissing)
        #expect(try await s.repo.removal(of: missing).changedFiles == 0)
        try await s.repo.removeWorktree(missing) { _ in Issue.record("there is no folder to move") }
        #expect(try await s.repo.worktrees().count == 1)
    }
}
