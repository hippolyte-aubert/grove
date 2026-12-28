import Foundation
import Testing
@testable import GroveCore

@Suite struct UndoTests {
    private func latest(_ s: Sandbox) async throws -> ActionRecord { try #require(try await s.repo.undoHistory().first) }
    private func problem(_ s: Sandbox, _ record: ActionRecord) async throws -> String { try await s.repo.undoPreview(record).problem ?? "" }
    private func short(_ s: Sandbox) async throws -> String { try await s.repo.run("status", "--short").out }
    private func commit(_ s: Sandbox, _ path: String, _ text: String, _ message: String) async throws {
        try s.write(path, text)
        try await s.repo.stageAll()
        try await s.repo.recorded(UndoableAction("Committed \(message)", move: .soft)) { try await s.repo.commit(message: message) }
    }
    private func hardReset(_ s: Sandbox, to sha: String) async throws {
        try await s.repo.recorded(UndoableAction("Reset main", saves: .everything(target: sha))) { try await s.repo.reset(to: sha, mode: .hard) }
    }
    /// What git's own clean-up does at its most eager, short of clearing the logs.
    private func cleanUp(_ s: Sandbox) async throws {
        try? FileManager.default.removeItem(at: s.repo.root.appendingPathComponent(".git/logs/HEAD"))
        try await s.repo.run("gc", "--quiet", "--prune=now")
    }

    @Test func hardResetGivesEverythingBack() async throws {
        let s = try await Sandbox()
        try s.write(".gitignore", "*.env\n")
        try s.write("gone.txt", "gone\n")
        let old = try await s.commit("a.txt", "one\n", "one")
        try await s.repo.run("switch", "-q", "-c", "other")
        try s.write("local.env", "from the other branch\n")
        try s.write("notes.txt", "theirs\n")
        try await s.repo.run("add", "-f", "local.env", "notes.txt")
        try await s.repo.commit(message: "tracks files that are untracked on main")
        let other = try await s.head()
        try await s.repo.run("switch", "-q", "main")
        let tip = try await s.commit("b.txt", "b\n", "two")

        try s.write("a.txt", "staged\n")
        try await s.repo.stage(["a.txt"])
        try s.write("a.txt", "staged\nunstaged\n")
        try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent("gone.txt"))
        try s.write("local.env", "SECRET\n")
        try s.write("notes.txt", "mine\n")
        try s.write("untouched.txt", "untracked\n")
        let before = try await short(s)
        for target in [old, other, tip] {
            try await hardReset(s, to: target)
            #expect(try await s.repo.status().staged.isEmpty)
            #expect(try s.read("a.txt") == "one\n")
            let record = try await latest(s)
            #expect(record.title == "Reset main" && record.savedCount == (target == other ? 4 : 2))
            try await cleanUp(s)
            try await s.repo.undo(record)
            #expect(try await s.head() == tip)
            #expect(try await short(s) == before)
            #expect(try s.read("a.txt") == "staged\nunstaged\n")
            #expect(try await s.indexed("a.txt") == "staged\n")
            #expect(try s.read("local.env") == "SECRET\n" && s.read("notes.txt") == "mine\n" && !s.exists("gone.txt"))
        }
        // Only the user's own history shows up elsewhere.
        #expect(try await s.repo.run("log", "--all", "--format=%an").out.split(separator: "\n").allSatisfy { $0 == "Test" })
        #expect(try await s.repo.stashes().isEmpty)
    }

    @Test func hardResetsCanBeRedone() async throws {
        let s = try await Sandbox()
        let old = try await s.commit("a.txt", "one\n", "one")
        let tip = try await s.commit("a.txt", "two\n", "two")
        try await s.repo.run("branch", "other")
        // To an older commit, to the current one, and without a branch.
        for (target, detached) in [(old, false), (tip, false), (old, true)] {
            if detached { try await s.repo.checkoutDetached(tip) }
            try s.write("a.txt", "edited\n")
            try await hardReset(s, to: target)
            let reset = try await latest(s)
            if !detached {
                try await s.repo.run("switch", "-q", "other")
                #expect(try await problem(s, reset).contains("Check out main first"))
                try await s.repo.run("switch", "-q", "main")
            }
            try await s.repo.undo(reset)
            #expect(try await s.head() == tip)
            #expect(try s.read("a.txt") == "edited\n")
            try await s.repo.undo(try await latest(s))
            #expect(try await latest(s).fullTitle == "Redid “Reset main”")
            #expect(try await s.head() == target)
            #expect(try await s.repo.status().isClean)
            try await s.repo.undo(try await latest(s))
            #expect(try await s.head() == tip)
            #expect(try s.read("a.txt") == "edited\n")
            try await s.repo.run("checkout", "-q", "--", "a.txt")
        }
    }

    @Test func resetInTheMiddleOfAConflictKeepsTheFixes() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "one\n", "one")
        try await s.repo.run("switch", "-q", "-c", "other")
        try await s.commit("a.txt", "theirs\n", "theirs")
        try await s.repo.run("switch", "-q", "main")
        let tip = try await s.commit("a.txt", "ours\n", "ours")
        await #expect(throws: CommandError.self) { try await s.repo.recorded(UndoableAction("Merged other")) { try await s.repo.merge("other") } }
        try s.write("a.txt", "half fixed\n")
        try await hardReset(s, to: tip)
        #expect(try await s.repo.undoHistory().map(\.title) == ["Reset main"])  // not the merge it ended
        #expect(try s.read("a.txt") == "ours\n")
        try await s.repo.undo(try await latest(s))
        #expect(try s.read("a.txt") == "half fixed\n")
    }

    @Test func savedChangesAreNeverMixedWithNewOnes() async throws {
        let s = try await Sandbox()
        let tip = try await s.commit("a.txt", "one\n", "one")
        try s.write("a.txt", "first\n")
        try await hardReset(s, to: tip)
        let record = try await latest(s)
        try s.write("a.txt", "second\n")
        #expect(try await problem(s, record).contains("Commit or stash"))
        await #expect(throws: CommandError.self) { try await s.repo.undo(record) }
        #expect(try s.read("a.txt") == "second\n")
        try await s.repo.run("checkout", "-q", "--", "a.txt")
        try await s.repo.undo(record)
        #expect(try s.read("a.txt") == "first\n")
        let undone = try #require(try await s.repo.undoHistory().last)
        #expect(undone.id == record.id)
        #expect(try await problem(s, undone).contains("already undone"))
    }

    @Test func commitsGoBackAndForthWithoutTouchingFiles() async throws {
        let s = try await Sandbox()
        try await commit(s, "a.txt", "one\n", "first")
        try await commit(s, "a.txt", "two\n", "second")
        let tip = try await s.head()
        let list = try await s.repo.undoHistory()
        #expect(list.map(\.title) == ["Committed second", "Committed first"])
        try await s.repo.undo(list[0])
        #expect(try await s.repo.status().staged.map(\.path) == ["a.txt"])
        try await s.repo.undo(list[1])  // back to no commits at all
        #expect(try await s.repo.status().headSha == nil)
        #expect(try s.read("a.txt") == "two\n")
        let undid = try await latest(s)
        #expect(undid.fullTitle == "Undid “Committed first”" && undid.kind == .undid)
        try await s.repo.undo(undid)
        #expect(try await latest(s).fullTitle == "Redid “Committed first”")
        try await s.repo.undo(try #require(try await s.repo.undoHistory().first { $0.fullTitle == "Undid “Committed second”" }))
        #expect(try await s.head() == tip)
        #expect(try await s.repo.status().isClean)
    }

    @Test func undoingAnOlderActionSaysWhatElseGoes() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try await s.repo.run("branch", "topic")
        try await s.repo.run("switch", "-q", "topic")
        try await s.commit("t.txt", "t\n", "topic work")
        try await s.repo.run("switch", "-q", "main")
        try await s.repo.recorded(UndoableAction("Merged topic")) { try await s.repo.merge("topic", noFastForward: true) }
        let merge = try await latest(s)
        #expect(try await s.repo.undoPreview(merge) == UndoPreview())
        let later = try await s.commit("b.txt", "b\n", "later")
        let preview = try await s.repo.undoPreview(merge)
        #expect(preview.changedSince == ["main"] && !preview.isLatest && preview.problem == nil)
        try s.write("b.txt", "unsaved\n")
        await #expect(throws: CommandError.self) { try await s.repo.undo(merge) }  // would overwrite b.txt
        #expect(try await s.head() == later)
        #expect(try s.read("b.txt") == "unsaved\n")
        #expect(try await problem(s, merge).isEmpty)  // and it can still be tried again
        try await s.repo.run("checkout", "-q", "--", "b.txt")
        try await s.repo.undo(merge)
        #expect(try await s.head() == base)
        #expect(!s.exists("b.txt"))
        try await s.repo.undo(try await latest(s))
        #expect(try await s.head() == later)
        #expect(s.exists("b.txt"))
    }

    @Test func pushedCommitsAreMentioned() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try await commit(s, "a.txt", "two\n", "two")
        let record = try await latest(s)
        #expect(try await s.repo.undoPreview(record).removesPushedCommits == false)
        try await s.repo.run("update-ref", "refs/remotes/origin/main", "main")
        #expect(try await s.repo.undoPreview(record).removesPushedCommits)
        // Undoing a reset adds commits, so there's nothing to warn about.
        try await hardReset(s, to: base)
        #expect(try await s.repo.undoPreview(try await latest(s)).removesPushedCommits == false)
    }

    @Test func aHardResetNeedsItsSafetyNet() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try s.write("a.txt", "precious\n")
        // Without room for a new object there's nowhere to save to.
        let objects = s.repo.root.appendingPathComponent(".git/objects").path
        func setWritable(_ mode: Int) throws {
            for folder in [objects] + (try FileManager.default.contentsOfDirectory(atPath: objects)).map({ objects + "/" + $0 }) {
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: folder)
            }
        }
        try setWritable(0o555)
        await #expect(throws: CommandError.self) { try await hardReset(s, to: base) }
        try setWritable(0o755)
        #expect(try s.read("a.txt") == "precious\n")
    }

    @Test func branchesAndTags() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "one\n", "base")
        try await s.repo.run("remote", "add", "origin", s.base.path)
        try await s.repo.run("switch", "-q", "-c", "feature/x")
        let lost = try await s.commit("x.txt", "x\n", "work")
        try await s.repo.run("update-ref", "refs/remotes/origin/feature/x", "main")
        try await s.repo.run("branch", "-q", "--set-upstream-to=origin/feature/x")
        try await s.repo.run("switch", "-q", "main")
        try await s.repo.createTag("v1", at: lost, message: "a note")
        let tag = try await s.repo.run("rev-parse", "refs/tags/v1").trimmed

        let ref = try await s.ref("feature/x")
        try await s.repo.recorded(UndoableAction("Deleted v1")) { try await s.repo.deleteTag("v1") }
        try await s.repo.recorded(UndoableAction("Deleted feature/x")) { try await s.repo.deleteBranch("feature/x", force: true) }
        try await cleanUp(s)
        for record in try await s.repo.undoHistory() { try await s.repo.undo(record) }
        #expect(try await s.ref("feature/x") == ref)  // with its upstream
        #expect(try await s.repo.run("rev-parse", "refs/tags/v1").trimmed == tag)

        // Creating with a checkout goes back to the old branch, along with uncommitted work.
        try await s.repo.recorded(UndoableAction("Created new")) { try await s.repo.createBranch("new", at: nil, checkout: true) }
        try s.write("a.txt", "edited\n")
        try await s.repo.undo(try await latest(s))
        #expect(try await s.repo.status().branch == "main")
        #expect(try s.read("a.txt") == "edited\n")
        await #expect(throws: CommandError.self) { try await s.ref("new") }

        try await s.repo.recorded(UndoableAction("Renamed", rename: .init(from: "main", to: "trunk"))) { try await s.repo.renameBranch("main", to: "trunk") }
        let renamed = try await latest(s)
        try await s.commit("a.txt", "more\n", "after the rename")
        let head = try await s.head()
        try await s.repo.undo(renamed)
        #expect(try await s.repo.status().branch == "main")  // keeps later commits
        #expect(try await s.head() == head)
        try await s.repo.undo(try await latest(s))
        #expect(try await s.repo.status().branch == "trunk")
        try await s.repo.run("branch", "main")
        #expect(try await problem(s, try await latest(s)).contains("another branch"))
    }

    @Test func actionsThatSwitchBranchesSwitchBack() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try await s.repo.run("switch", "-q", "-c", "topic")
        let topic = try await s.commit("t.txt", "t\n", "topic")
        let source = try await s.ref("topic"), target = try await s.ref("main")
        try await s.repo.recorded(UndoableAction("Merged topic into main")) { try await s.repo.merge(source, into: target, noFastForward: true) }
        #expect(try await s.repo.status().branch == "main")
        try await s.repo.undo(try await latest(s))
        #expect(try await s.repo.status().branch == "topic")
        #expect(try await s.head() == topic)
        #expect(try await s.ref("main").sha == base)
    }

    @Test func aConflictIsOneAction() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "one\n", "base")
        try await s.repo.run("branch", "spare")
        try await s.repo.run("switch", "-q", "-c", "topic")
        let tip = try await s.commit("a.txt", "topic\n", "topic")
        try await s.repo.run("switch", "-q", "main")
        try await s.commit("a.txt", "main\n", "main")
        try await s.repo.run("switch", "-q", "topic")
        func rebase() async throws {
            await #expect(throws: CommandError.self) { try await s.repo.recorded(UndoableAction("Rebased topic")) { try await s.repo.rebase(onto: "main") } }
        }
        try await rebase()
        #expect(try await s.repo.undoHistory().isEmpty)
        try await s.repo.recorded(UndoableAction("Aborted")) { try await s.repo.abortOperation(.rebase) }
        #expect(try await s.repo.undoHistory().isEmpty)

        try await rebase()
        try await s.repo.recorded(UndoableAction("Deleted spare")) { try await s.repo.deleteBranch("spare", force: true) }
        #expect(try await problem(s, try await latest(s)).contains("rebase in progress"))
        try s.write("a.txt", "both\n")
        try await s.repo.stageAll()
        try await s.repo.recorded(UndoableAction("Continued")) { try await s.repo.continueOperation(.rebase) }
        #expect(try await s.repo.undoHistory().map(\.title) == ["Rebased topic", "Deleted spare"])
        try await s.repo.undo(try await latest(s))
        #expect(try await s.head() == tip)
        #expect(try await s.repo.status().branch == "topic")
        #expect(try await s.repo.refs().contains { $0.name == "spare" } == false)  // that was its own action
    }

    @Test func discardedChangesComeBack() async throws {
        let s = try await Sandbox()
        try s.write("gone.txt", "gone\n")
        try await s.commit("we*ird é.txt", "one\n", "base")
        try s.write("we*ird é.txt", "edited\n")
        try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent("gone.txt"))
        let files = try await s.repo.status().unstaged
        #expect(files.count == 2)
        try await s.repo.recorded(UndoableAction("Discarded 2 files", saves: .files(files.map(\.path)))) { try await s.repo.discard(files) }
        #expect(try await s.repo.status().isClean)
        try await cleanUp(s)
        let record = try await latest(s)
        try s.write("we*ird é.txt", "new work\n")
        #expect(try await problem(s, record).contains("have changed since"))
        await #expect(throws: CommandError.self) { try await s.repo.undo(record) }
        #expect(try s.read("we*ird é.txt") == "new work\n")
        try s.write("we*ird é.txt", "one\n")
        try await s.repo.undo(record)
        #expect(try s.read("we*ird é.txt") == "edited\n" && !s.exists("gone.txt"))
        try await s.repo.undo(try await latest(s))  // discards them again
        #expect(try await s.repo.status().isClean)
        #expect(s.exists("gone.txt"))
    }

    @Test func deletedStashesComeBack() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "one\n", "base")
        try s.write("a.txt", "stashed\n")
        try await s.repo.stashPush(message: "idea", includeUntracked: true)
        let stash = try #require(try await s.repo.stashes().first)
        try await s.repo.recorded(UndoableAction("Deleted stash")) { try await s.repo.stashDrop(stash) }
        try await cleanUp(s)
        try await s.repo.undo(try await latest(s))
        #expect(try await s.repo.stashes() == [stash])
        try await s.repo.recorded(UndoableAction("Popped stash")) { try await s.repo.stashPop(stash) }
        try await s.repo.undo(try await latest(s))
        #expect(try await s.repo.stashes().first?.sha == stash.sha)
        #expect(try s.read("a.txt") == "stashed\n")
    }

    @Test func commitsLeftOnNoBranch() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try await s.repo.checkoutDetached(base)
        try await s.repo.recorded(UndoableAction("Checked out main", isCheckout: true)) { try await s.repo.checkout(try await s.ref("main")) }
        #expect(try await s.repo.undoHistory().isEmpty)  // nothing was left behind
        try await s.repo.checkoutDetached(base)
        try await commit(s, "b.txt", "b\n", "loose")
        let loose = try await s.head()
        try await s.repo.recorded(UndoableAction("Checked out main", isCheckout: true)) { try await s.repo.checkout(try await s.ref("main")) }
        try await cleanUp(s)
        try await s.repo.undo(try await latest(s))
        #expect(try await s.head() == loose)
        #expect(try await s.repo.status().branch == nil)
        try await s.repo.undo(try #require(try await s.repo.undoHistory().last))
        #expect(try await s.head() == base)
        #expect(s.exists("b.txt"))
    }

    @Test func otherFoldersAreLeftAlone() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        let url = s.base.appendingPathComponent("agent")
        try await s.repo.addWorktree(at: url, .newBranch("agent", at: base))
        let agent = GitRepository(root: url)
        // An agent commits while something else happens here.
        try await s.repo.recorded(UndoableAction("Tagged")) {
            try Data("x".utf8).write(to: url.appendingPathComponent("x.txt"))
            try await agent.stageAll()
            try await agent.commit(message: "agent work")
            try await s.repo.createTag("v1", at: base, message: "")
        }
        #expect(try await latest(s).details == ["v1 starts at \(base.prefix(7))"])
        #expect(try await agent.undoHistory().isEmpty)

        try await s.repo.recorded(UndoableAction("Deleted spare")) {
            try await s.repo.run("branch", "spare")
            try await s.repo.deleteBranch("spare", force: true)
        }
        try await s.repo.run("branch", "topic")
        try await s.repo.recorded(UndoableAction("Forwarded topic")) { try await s.repo.fastForward(try await s.ref("topic"), to: try await s.ref("agent")) }
        try await agent.run("switch", "-q", "topic")
        #expect(try await problem(s, try await latest(s)).contains("checked out in another folder"))
        await #expect(throws: CommandError.self) { try await s.repo.undo(try await latest(s)) }
    }

    @Test func historyNeverBlocksWorkAndKnowsItsLimits() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "one\n", "base")
        try await commit(s, "a.txt", "two\n", "two")
        let file = s.repo.root.appendingPathComponent(".git/grove/undo.json")
        try Data("not json".utf8).write(to: file)
        #expect(try await s.repo.undoHistory().isEmpty)
        try await hardReset(s, to: base)
        let record = try await latest(s)
        #expect(try await s.repo.expired([record]).isEmpty)
        // Someone clears every log, then cleans up.
        try await s.repo.run("reflog", "expire", "--expire=now", "--expire-unreachable=now", "--all")
        try await s.repo.run("gc", "--quiet", "--prune=now")
        #expect(try await s.repo.expired([record]) == [record.id])
        #expect(try await problem(s, record).contains("cleaned up"))
        // A failed action changes nothing, so it isn't listed.
        await #expect(throws: CommandError.self) { try await s.repo.recorded(UndoableAction("Merged nothing")) { try await s.repo.merge("nowhere") } }
        #expect(try await s.repo.undoHistory().count == 1)
    }
}
