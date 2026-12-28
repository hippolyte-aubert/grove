import Foundation
import Testing
@testable import GroveCore

@Suite struct RebaseTests {
    /// base, then one commit per name, each adding its own file.
    private func sandbox(_ names: String...) async throws -> Sandbox {
        let s = try await Sandbox()
        try await s.commit("base.txt", "base\n", "base")
        for name in names { try await s.commit("\(name).txt", "\(name)\n", name) }
        return s
    }
    private func plan(_ s: Sandbox, from subject: String) async throws -> RebasePlan {
        let commit = try #require(try await s.repo.log(limit: 100).first { $0.subject == subject })
        return try await s.repo.rebasePlan(from: commit.sha)
    }
    private func id(_ plan: RebasePlan, _ subject: String) throws -> String { try #require(plan.steps.first { $0.commit.subject == subject }).id }
    /// Full messages, oldest first.
    private func messages(_ s: Sandbox) async throws -> [String] {
        try await s.repo.run("log", "--reverse", "-z", "--format=%B").out.split(separator: "\0").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    @Test func reorderRewordCombineAndDrop() async throws {
        let s = try await sandbox("a", "b", "c", "d", "e")
        // Settings that change how git rebases mustn't change what the plan does.
        for (key, value) in ["rebase.autoSquash": "true", "rebase.missingCommitsCheck": "error", "rebase.updateRefs": "true", "rebase.rebaseMerges": "true"] {
            try await s.repo.run("config", key, value)
        }
        try await s.repo.createBranch("bystander", at: nil, checkout: false)
        let bystander = try await s.ref("bystander").sha
        var p = try await plan(s, from: "a")
        #expect(p.steps.map(\.commit.subject) == ["a", "b", "c", "d", "e"] && !p.isChanged && p.problem == nil)

        let (a, b, c, d, e) = (try id(p, "a"), try id(p, "b"), try id(p, "c"), try id(p, "d"), try id(p, "e"))
        p.reorder([a, c, b, d, e])
        p.setMessage("#42 It's \"$HOME\" `x`\n\n# not a comment\nbody", for: a)
        p.set(.squash, for: [b])
        p.set(.drop, for: [d])
        #expect(p.message(for: c) == "c\n\nb" && p.resultCount == 3 && p.rewritten.count == 5)
        try await s.repo.recorded(UndoableAction("Rebased")) { try await s.repo.rebase(p) }

        #expect(try await messages(s) == ["base", "#42 It's \"$HOME\" `x`\n\n# not a comment\nbody", "c\n\nb", "e"])
        #expect(s.exists("b.txt") && s.exists("c.txt") && !s.exists("d.txt"))
        #expect(try await s.repo.status().branch == "main")
        #expect(try await s.ref("bystander").sha == bystander)

        try await s.repo.undo(try #require(try await s.repo.undoHistory().first))
        #expect(try await s.head() == p.tip && s.exists("d.txt"))
    }

    @Test func combining() async throws {
        let s = try await sandbox("a", "b", "c", "d", "e")
        var p = try await plan(s, from: "b")
        let (b, c, d, e) = (try id(p, "b"), try id(p, "c"), try id(p, "d"), try id(p, "e"))
        // fixup keeps the first message; an edited message wins even when every other commit is a fixup.
        p.set(.fixup, for: [c, e])
        p.setMessage("both", for: d)
        try await s.repo.rebase(p)
        #expect(try await messages(s) == ["base", "a", "b", "both"])
        #expect(s.exists("c.txt") && s.exists("e.txt"))
        #expect(b != d)
    }

    @Test func editedMessagesKeepUpWithThePlan() async throws {
        let s = try await sandbox("a", "b", "c")
        var p = try await plan(s, from: "a")
        let (a, b, c) = (try id(p, "a"), try id(p, "b"), try id(p, "c"))
        p.setMessage("edited", for: a)
        p.set(.squash, for: [b])
        #expect(p.message(for: a) == "edited\n\nb")
        p.set(.squash, for: [c])
        #expect(p.message(for: a) == "edited\n\nb\n\nc")
        p.reset()
        #expect(!p.isChanged)
        p.setMessage("x", for: b)
        #expect(p.rewritten.map(\.id) == [b, c], "commits before the first change keep their identity")
        p.setMessage("b", for: b)
        #expect(!p.isChanged && !p.isReworded(b))

        p.set(.squash, for: [a])
        #expect(p.problem?.contains("no older commit") == true)
        p.set(.drop, for: [a, b, c])
        #expect(p.problem == "Keep at least one commit.")
        await #expect(throws: CommandError.self) { try await s.repo.rebase(p) }
        p.reset()
        p.setMessage(" \n", for: a)
        #expect(p.problem?.contains("needs a message") == true)
    }

    @Test func fromTheFirstCommit() async throws {
        let s = try await sandbox("a")
        var p = try await plan(s, from: "base")
        #expect(p.base == nil)
        p.setMessage("start", for: try id(p, "base"))
        p.set(.squash, for: [try id(p, "a")])
        try await s.repo.rebase(p)
        #expect(try await messages(s) == ["start\n\na"])
    }

    @Test func ontoAnotherBranch() async throws {
        let s = try await sandbox()
        try await s.repo.createBranch("side", at: nil, checkout: true)
        for name in ["a", "b"] { try await s.commit("\(name).txt", "\(name)\n", name) }
        try await s.repo.checkout(try await s.ref("main"))
        let main = try await s.commit("m.txt", "m\n", "m")
        var p = try await s.repo.rebasePlan(try await s.ref("side"), onto: try await s.ref("main"))
        #expect(p.onto == "main" && p.isChanged, "moving is a change by itself")
        p.reorder(p.steps.map(\.id).reversed())
        try await s.repo.rebase(p)
        #expect(try await messages(s) == ["base", "m", "b", "a"])
        #expect(try await s.repo.status().branch == "side")
        #expect(try await s.ref("main").sha == main)
        // main is now behind side, so the same plan rewrites in place.
        #expect(try await s.repo.rebasePlan(try await s.ref("side"), onto: try await s.ref("main")).onto == nil)
    }

    /// Three commits to the same line, so leaving out the first conflicts with the second.
    private func conflicting() async throws -> (Sandbox, RebasePlan) {
        let s = try await Sandbox()
        for (text, name) in [("0", "base"), ("1", "one"), ("2", "two")] { try await s.commit("a.txt", text + "\n", name) }
        try await s.commit("b.txt", "b\n", "three")
        try await s.commit("c.txt", "c\n", "four")
        var p = try await plan(s, from: "one")
        p.set(.drop, for: [try id(p, "one")])
        p.setMessage("two, reworded", for: try id(p, "two"))
        p.setMessage("three, reworded", for: try id(p, "three"))
        p.set(.squash, for: [try id(p, "four")])
        await #expect(throws: CommandError.self) { try await s.repo.rebase(p) }
        #expect(try await s.repo.status().conflicted.map(\.path) == ["a.txt"])
        return (s, p)
    }

    @Test func messagesSurviveAConflict() async throws {
        let (s, _) = try await conflicting()
        try s.write("a.txt", "2\n")
        try await s.repo.stage(["a.txt"])
        try await s.repo.continueOperation(.rebase)
        #expect(try await messages(s) == ["base", "two, reworded", "three, reworded\n\nfour"])
        #expect(!FileManager.default.fileExists(atPath: s.repo.root.appendingPathComponent(".git/rebase-merge").path))
    }

    @Test func skippingNeverMovesAMessage() async throws {
        let (s, _) = try await conflicting()
        try await s.repo.skipOperation(.rebase)
        #expect(try await messages(s) == ["base", "three, reworded\n\nfour"])
        #expect(try s.read("a.txt") == "0\n")
    }

    @Test func aborting() async throws {
        let (s, p) = try await conflicting()
        try await s.repo.abortOperation(.rebase)
        #expect(try await s.head() == p.tip)
        let status = try await s.repo.status()
        #expect(status.branch == "main" && status.isClean)
    }

    /// A commit left with no changes keeps its own message and doesn't rename the one before it.
    @Test func commitsThatBecomeEmpty() async throws {
        let s = try await Sandbox()
        for (text, name) in [("0", "base"), ("1", "change"), ("0", "change back")] { try await s.commit("a.txt", text + "\n", name) }
        var p = try await plan(s, from: "change")
        p.set(.drop, for: [try id(p, "change")])
        p.setMessage("now empty", for: try id(p, "change back"))
        try await s.repo.rebase(p)
        #expect(try await messages(s) == ["base", "now empty"])
    }

    @Test func uncommittedChangesComeBack() async throws {
        let s = try await sandbox("a", "b")
        var p = try await plan(s, from: "a")
        p.setMessage("A", for: try id(p, "a"))
        try s.write("base.txt", "edited\n")
        #expect(try await s.repo.rebase(p))
        #expect(try s.read("base.txt") == "edited\n")
        #expect(try await s.repo.stashes().isEmpty)

        // When they no longer fit, they stay in the stash and the caller is told.
        try s.write("b.txt", "my edit\n")
        var q = try await plan(s, from: "A")
        q.set(.drop, for: [try id(q, "b")])
        #expect(try await s.repo.rebase(q) == false)
        #expect(try await s.repo.stashes().count == 1)
    }

    @Test func refusals() async throws {
        let s = try await sandbox("a", "b")
        try await s.repo.createBranch("side", at: try await s.repo.run("rev-parse", "HEAD~1").trimmed, checkout: true)
        let outside = try await s.commit("c.txt", "c\n", "c")
        try await s.repo.checkout(try await s.ref("main"))
        await #expect(throws: CommandError.self) { try await s.repo.rebasePlan(from: outside) }

        // The branch moved after the plan was made.
        var stale = try await plan(s, from: "a")
        stale.setMessage("A", for: try id(stale, "a"))
        let latest = try await s.commit("d.txt", "d\n", "d")
        await #expect(throws: CommandError.self) { try await s.repo.rebase(stale) }
        #expect(try await s.head() == latest)

        try await s.repo.merge("side")
        do {
            _ = try await plan(s, from: "a")
            Issue.record("a merge should be refused")
        } catch { #expect(error.localizedDescription.contains("include a merge")) }
    }

    @Test func pushedCommitsAreMarked() async throws {
        let s = try await sandbox("a")
        try await s.repo.run("update-ref", "refs/remotes/origin/main", "HEAD")
        try await s.commit("b.txt", "b\n", "b")
        var p = try await plan(s, from: "a")
        #expect(p.steps.map(\.isPushed) == [true, false])
        p.setMessage("B", for: try id(p, "b"))
        #expect(p.rewritten.map(\.isPushed) == [false])
    }
}
