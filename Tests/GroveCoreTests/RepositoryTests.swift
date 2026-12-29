import Foundation
import Testing
@testable import GroveCore

private let numbered = (1...30).map { "line \($0)\n" }.joined()

@Suite struct WorkingTreeTests {
    @Test func statusSeparatesStagedUnstagedAndOddNames() async throws {
        let s = try await Sandbox()
        #expect(try await s.repo.status().headSha == nil)
        try await s.commit("a.txt", "a\n", "one")
        try await s.commit("old name.txt", numbered, "two")
        try s.write("a.txt", "b\n")
        try s.write("we*ird [x] é.txt", "x\n")
        try await s.repo.run("mv", "old name.txt", "new name.txt")
        let st = try await s.repo.status()
        #expect(st.branch == "main")
        #expect(st.staged == [FileChange(path: "new name.txt", oldPath: "old name.txt", kind: .renamed)])
        #expect(st.unstaged.map(\.path).sorted() == ["a.txt", "we*ird [x] é.txt"])
        try await s.repo.stage(["we*ird [x] é.txt"])
        #expect(try await s.repo.status().staged.count == 2)
        try await s.repo.unstage(try await s.repo.status().staged)
        #expect(try await s.repo.status().staged.isEmpty)
    }

    @Test func unstageBeforeFirstCommit() async throws {
        let s = try await Sandbox()
        try s.write("a.txt", "a\n")
        try await s.repo.stage(["a.txt"])
        try await s.repo.unstage(try await s.repo.status().staged)
        #expect(try await s.repo.status().unstaged.first?.kind == .untracked)
        #expect(s.exists("a.txt"))
        #expect(try await s.repo.log(limit: 10).isEmpty)
    }

    @Test func stageUnstageAndDiscardSingleLines() async throws {
        let s = try await Sandbox()
        try await s.commit("f.txt", numbered, "base")
        let edited = numbered.replacingOccurrences(of: "line 2\n", with: "TWO\n")
            .replacingOccurrences(of: "line 25\n", with: "line 25\nextra A\nextra B\n")
        try s.write("f.txt", edited)
        let file = try #require(try await s.repo.status().unstaged.first)
        var diff = try await s.repo.diff(workingFile: file, staged: false)
        #expect(diff.hunks.count == 2)
        let extraB = try #require(diff.hunks[1].lines.first { $0.text == "extra B" })
        try await s.repo.apply(.stage, lines: [extraB.id], of: diff, file: file)
        #expect(try await s.indexed("f.txt") == numbered.replacingOccurrences(of: "line 25\n", with: "line 25\nextra B\n"))

        try await s.repo.stageAll()
        diff = try await s.repo.diff(workingFile: file, staged: true)
        let first = Set(diff.hunks[0].lines.map(\.id))
        try await s.repo.apply(.unstage, lines: first, of: diff, file: file)
        #expect(try await s.indexed("f.txt") == edited.replacingOccurrences(of: "TWO\n", with: "line 2\n"))

        diff = try await s.repo.diff(workingFile: file, staged: false)
        try await s.repo.apply(.discard, lines: Set(diff.hunks.flatMap { $0.lines.map(\.id) }), of: diff, file: file)
        #expect(try s.read("f.txt") == edited.replacingOccurrences(of: "TWO\n", with: "line 2\n"))
    }

    @Test func partialStagingOfNewAndDeletedFiles() async throws {
        let s = try await Sandbox()
        try await s.commit("gone.txt", "1\n2\n3\n", "base")
        try s.write("dir/new file.txt", "a\nb\nc\n")
        let new = try #require(try await s.repo.status().unstaged.first)
        var diff = try await s.repo.diff(workingFile: new, staged: false)
        #expect(diff.isNew)
        try await s.repo.apply(.stage, lines: [diff.hunks[0].lines[1].id], of: diff, file: new)
        #expect(try await s.indexed("dir/new file.txt") == "b\n")

        try await s.repo.stageAll()
        let staged = try #require(try await s.repo.status().staged.first)
        diff = try await s.repo.diff(workingFile: staged, staged: true)
        try await s.repo.apply(.unstage, lines: [diff.hunks[0].lines[0].id], of: diff, file: staged)
        #expect(try await s.indexed("dir/new file.txt") == "b\nc\n")

        try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent("gone.txt"))
        let gone = try #require(try await s.repo.status().unstaged.first { $0.path == "gone.txt" })
        diff = try await s.repo.diff(workingFile: gone, staged: false)
        #expect(diff.isDeleted)
        try await s.repo.apply(.stage, lines: [diff.hunks[0].lines[1].id], of: diff, file: gone)
        #expect(try await s.indexed("gone.txt") == "1\n3\n")
    }

    @Test func preservesCRLFAndNonUTF8AndMissingNewline() async throws {
        let s = try await Sandbox()
        let url = s.repo.root.appendingPathComponent("b.txt")
        try Data([0xE9, 0x0D, 0x0A, 0x62, 0x0D, 0x0A, 0x63]).write(to: url)
        try await s.repo.stageAll()
        try await s.repo.commit(message: "latin1")
        let changed = Data([0xE8, 0x0D, 0x0A, 0x62, 0x0D, 0x0A, 0x64])
        try changed.write(to: url)
        let file = try #require(try await s.repo.status().unstaged.first)
        let diff = try await s.repo.diff(workingFile: file, staged: false)
        try await s.repo.apply(.stage, lines: Set(diff.hunks[0].lines.map(\.id)), of: diff, file: file)
        #expect(try await s.repo.run("show", ":b.txt").stdout == changed)
    }

    @Test func amendUndoAndDiscard() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n", "first")
        try await s.commit("a.txt", "2\n", "secnod")
        try await s.repo.commit(message: "second\n\nbody", amend: true)
        #expect(try await s.repo.lastCommitMessage() == "second\n\nbody")
        #expect(try await s.repo.log(limit: 10).count == 2)
        try await s.repo.undoLastCommit()
        #expect(try await s.repo.status().staged.map(\.path) == ["a.txt"])
        try await s.repo.unstage(try await s.repo.status().staged)
        try await s.repo.discard(try await s.repo.status().unstaged)
        #expect(try s.read("a.txt") == "1\n")
        try await s.repo.undoLastCommit()
        #expect(try await s.repo.hasCommits() == false)
    }
}

@Suite struct BranchTests {
    @Test func branchLifecycle() async throws {
        let s = try await Sandbox()
        let first = try await s.commit("a.txt", "1\n", "first")
        try await s.commit("a.txt", "2\n", "second")
        try await s.repo.createBranch("feature/x", at: first, checkout: true)
        #expect(try await s.repo.status().branch == "feature/x")
        try await s.repo.renameBranch("feature/x", to: "feature/y")
        await #expect(throws: CommandError.self) { try await s.repo.createBranch("-bad name", at: nil, checkout: false) }
        try await s.commit("b.txt", "b\n", "on feature")
        try await s.repo.checkout(try await s.ref("main"))
        await #expect(throws: CommandError.self) { try await s.repo.deleteBranch("feature/y", force: false) }
        try await s.repo.deleteBranch("feature/y", force: true)
        try await s.repo.createTag("v1", at: first, message: "")
        try await s.repo.createTag("v2", at: first, message: "annotated")
        #expect(try await s.ref("v2").sha == first)
        try await s.repo.checkout(try await s.ref("v1"))
        #expect(try await s.repo.status().branch == nil)
        try await s.repo.deleteTag("v1")
        #expect(try await s.repo.refs().map(\.name).sorted() == ["main", "v2"])
    }

    @Test func mergeRebaseCherryPickRevertReset() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "1\n", "base")
        try await s.repo.createBranch("f", at: nil, checkout: true)
        let pick = try await s.commit("f.txt", "f\n", "feature")
        try await s.repo.checkout(try await s.ref("main"))
        try await s.commit("m.txt", "m\n", "main work")
        try await s.repo.merge("f")
        let merge = try #require(try await s.repo.log(limit: 1).first)
        #expect(merge.isMerge)
        #expect(try await s.repo.detail(of: merge.sha).files.map(\.path) == ["f.txt"])
        try await s.repo.revert(merge)
        #expect(!s.exists("f.txt"))
        try await s.repo.reset(to: base, mode: .hard)
        try await s.repo.cherryPick(Commit(sha: pick, parents: [base]))
        #expect(s.exists("f.txt"))
        try await s.repo.reset(to: base, mode: .hard)
        try await s.commit("m.txt", "m\n", "main again")
        try await s.repo.checkout(try await s.ref("f"))
        try await s.repo.rebase(onto: "main")
        #expect(try await s.repo.log(limit: 10).map(\.subject) == ["feature", "main again", "base"])
    }

    @Test func branchOntoBranch() async throws {
        let s = try await Sandbox()
        let base = try await s.commit("a.txt", "1\n", "base")
        for name in ["one", "two", "old"] { try await s.repo.createBranch(name, at: base, checkout: false) }
        try await s.repo.checkout(try await s.ref("one"))
        let one = try await s.commit("one.txt", "1\n", "one")
        try await s.repo.checkout(try await s.ref("two"))
        try await s.commit("two.txt", "2\n", "two")

        // Fast-forward a branch that isn't checked out: nothing else moves.
        try await s.repo.fastForward(try await s.ref("old"), to: try await s.ref("one"))
        #expect(try await s.ref("old").sha == one)
        #expect(try await s.repo.status().branch == "two")
        // It must never drop commits.
        await #expect(throws: CommandError.self) { try await s.repo.fastForward(try await s.ref("two"), to: try await s.ref("one")) }
        await #expect(throws: CommandError.self) { try await s.repo.fastForward(try await s.ref("one"), to: try await s.ref("two")) }

        // Merge into, and rebase, branches that aren't checked out.
        try await s.repo.merge(try await s.ref("two"), into: try await s.ref("old"))
        #expect(try await s.repo.status().branch == "old")
        #expect(try await s.repo.log(limit: 1).first?.subject == "Merge branch 'two' into old")
        try await s.repo.rebase(try await s.ref("one"), onto: try await s.ref("two"))
        #expect(try await s.repo.status().branch == "one")
        #expect(try await s.repo.run("log", "--format=%s").out == "one\ntwo\nbase\n")

        try await s.repo.merge(try await s.ref("one"), into: try await s.ref("main"), noFastForward: true)
        #expect(try await s.repo.run("rev-list", "--parents", "-1", "HEAD").trimmed.split(separator: " ").count == 3)
        // A tag with the same name must not be picked instead of the branch.
        try await s.repo.createTag("two", at: base, message: "")
        let commits = try await s.repo.log(limit: 50)
        let two = try #require(try await s.repo.refs().first { $0.fullName == "refs/heads/two" })
        #expect(History.contains(two.sha, in: try await s.head(), commits: commits))
        #expect(!History.contains(try await s.head(), in: two.sha, commits: commits))
    }

    @Test func conflictsCanBeResolvedOrAborted() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "top\nbase\nend\n", "base")
        try await s.repo.createBranch("f", at: nil, checkout: true)
        try await s.commit("a.txt", "top\ntheirs\nend\n", "theirs")
        try await s.repo.checkout(try await s.ref("main"))
        try await s.commit("a.txt", "top\nours\nend\n", "ours")
        let dir = try await s.repo.gitDirectory()
        await #expect(throws: CommandError.self) { try await s.repo.merge("f") }
        #expect(GitRepository.ongoingOperation(gitDirectory: dir) == .merge)
        #expect(try await s.repo.status().conflicted.map(\.path) == ["a.txt"])
        try await s.repo.abortOperation(.merge)
        #expect(try await s.repo.status().isClean)

        await #expect(throws: CommandError.self) { try await s.repo.merge("f") }
        var file = ConflictFile(try s.read("a.txt"))
        #expect(file.conflicts.count == 1 && !file.isResolved)
        #expect(file.text == (try s.read("a.txt")))
        file.choose(.both, for: 0)
        #expect(file.text == "top\nours\ntheirs\nend\n")
        try await s.repo.resolve("a.txt", useOurs: false)
        #expect(try s.read("a.txt") == "top\ntheirs\nend\n")
        try await s.repo.continueOperation(.merge)
        #expect(GitRepository.ongoingOperation(gitDirectory: dir) == nil)
    }

    @Test func rebaseConflictContinues() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "base\n", "base")
        try await s.repo.createBranch("f", at: nil, checkout: true)
        try await s.commit("a.txt", "f\n", "f")
        try await s.repo.checkout(try await s.ref("main"))
        try await s.commit("a.txt", "m\n", "m")
        try await s.repo.checkout(try await s.ref("f"))
        await #expect(throws: CommandError.self) { try await s.repo.rebase(onto: "main") }
        #expect(GitRepository.ongoingOperation(gitDirectory: try await s.repo.gitDirectory()) == .rebase)
        try await s.repo.resolve("a.txt", useOurs: false)
        try await s.repo.continueOperation(.rebase)
        #expect(try s.read("a.txt") == "f\n")
        #expect(try await s.repo.status().branch == "f")
    }

    @Test func deletedSideOfConflict() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "base\n", "base")
        try await s.repo.createBranch("f", at: nil, checkout: true)
        try await s.repo.run("rm", "-q", "a.txt")
        try await s.repo.commit(message: "delete")
        try await s.repo.checkout(try await s.ref("main"))
        try await s.commit("a.txt", "changed\n", "change")
        await #expect(throws: CommandError.self) { try await s.repo.merge("f") }
        try await s.repo.resolve("a.txt", useOurs: false)
        #expect(!s.exists("a.txt"))
        #expect(try await s.repo.status().conflicted.isEmpty)
    }
}

@Suite struct StashAndRemoteTests {
    @Test func stashShowsAsOneNode() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n", "base")
        try await s.repo.run("config", "log.date", "iso")
        try s.write("a.txt", "2\n")
        try s.write("u.txt", "untracked\n")
        try await s.repo.stashPush(message: "wip things", includeUntracked: true)
        #expect(try await s.repo.status().isClean)
        let stashes = try await s.repo.stashes()
        #expect(stashes.count == 1 && stashes[0].selector == "stash@{0}" && stashes[0].message.contains("wip things"))
        let log = try await s.repo.log(limit: 10, stashes: stashes)
        #expect(log.count == 2 && log[0].stash == "stash@{0}" && log[0].parents.count == 1)
        try await s.repo.stashApply(stashes[0])
        #expect(s.exists("u.txt"))
        try await s.repo.stashDrop(stashes[0])
        #expect(try await s.repo.stashes().isEmpty)
        try await s.repo.stashPush(message: "", includeUntracked: true)
        try await s.repo.stashPop(try await s.repo.stashes()[0])
        #expect(try s.read("a.txt") == "2\n")
    }

    @Test func publishFetchPullAndForcePush() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n", "one")
        let bare = s.base.appendingPathComponent("remote.git")
        try await GitRepository.git(["init", "-q", "--bare", "-b", "main", bare.path], in: nil)
        try await s.repo.addRemote("origin", url: bare.path)
        #expect(try await s.repo.remotes() == [Remote(name: "origin", url: bare.path)])
        try await s.repo.push(try await s.ref("main"), remote: "origin", force: false, credentials: [])
        #expect(try await s.ref("main").upstreamName == "origin/main")

        let other = try await GitRepository.clone(bare.path, to: s.base.appendingPathComponent("other"))
        for (k, v) in ["user.name": "O", "user.email": "o@example.com", "commit.gpgsign": "false"] { try await other.run("config", k, v) }
        try Data("2\n".utf8).write(to: other.root.appendingPathComponent("a.txt"))
        try await other.stageAll()
        try await other.commit(message: "two")
        try await other.push(try #require(try await other.refs().first { $0.isHead }), remote: "origin", force: false, credentials: [])

        try await s.repo.fetch(credentials: [])
        let st = try await s.repo.status()
        #expect(st.behind == 1 && st.ahead == 0)
        #expect(try await s.ref("main").behind == 1)
        try await s.repo.pull(.fastForward, credentials: [])
        #expect(try s.read("a.txt") == "2\n")

        try await s.repo.commit(message: "two, amended", amend: true)
        await #expect(throws: CommandError.self) {
            try await s.repo.push(try await s.ref("main"), remote: "origin", force: false, credentials: [])
        }
        try await s.repo.push(try await s.ref("main"), remote: "origin", force: true, credentials: [])
        #expect(try await s.repo.status().ahead == 0)

        try await s.repo.createBranch("topic", at: nil, checkout: false)
        try await s.repo.push(try await s.ref("topic"), remote: "origin", force: false, credentials: [])
        try await s.repo.deleteBranch("topic", force: true)
        try await s.repo.checkout(try await s.ref("origin/topic"))
        #expect(try await s.repo.status().upstream == "origin/topic")
        try await s.repo.checkout(try await s.ref("main"))
        try await s.repo.deleteRemoteBranch(try await s.ref("origin/topic"), remote: "origin", credentials: [])
        #expect(try await !s.repo.refs().contains { $0.name == "origin/topic" })
    }

    @Test func historyBlameAndSearch() async throws {
        let s = try await Sandbox()
        let first = try await s.commit("a.txt", numbered, "one")
        try await s.repo.run("mv", "a.txt", "b.txt")
        try await s.repo.commit(message: "rename")
        let third = try await s.commit("b.txt", numbered + "tail\n", "three")
        #expect(try await s.repo.history(of: "b.txt").map(\.subject) == ["three", "rename", "one"])
        let blame = try await s.repo.blame("b.txt")
        #expect(blame.count == 31 && blame[0].sha == first && blame[30].sha == third && blame[30].text == "tail")
        #expect(try await s.repo.searchContent("tail") == [third])
        let detail = try await s.repo.detail(of: first)
        #expect(detail.files == [FileChange(path: "a.txt", kind: .added, additions: 30, deletions: 0)])
    }
}
