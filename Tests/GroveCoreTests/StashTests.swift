import Foundation
import Testing
@testable import GroveCore

@Suite struct StashTests {
    /// Every kind of change at once.
    private func messy() async throws -> Sandbox {
        let s = try await Sandbox()
        for name in ["edited", "staged", "both", "gone", "gone staged", "old", "dir/deep/only", "st*r", "star", "mode", ".gitignore"] { try s.write(name, name == ".gitignore" ? "*.log\n" : "1\n2\n3\n\(name)\n") }
        try s.write("uncached", "secret\n")
        try await s.repo.stageAll()
        try await s.repo.run("commit", "-qm", "base")
        try s.write("staged", "staged\n"); try s.write("both", "first\n"); try s.write("added", "added\n"); try s.write("added then edited", "a\n")
        try await s.repo.stage(["staged", "both", "added", "added then edited"])
        try s.write("both", "second\n"); try s.write("added then edited", "b\n"); try s.write("edited", "edited\n")
        try s.write("st*r", "x\n"); try s.write("star", "y\n")
        try await s.repo.run("mv", "old", "dir/renamed é")
        try await s.repo.run("rm", "-q", "gone staged")
        try await s.repo.run("rm", "-q", "--cached", "uncached")
        try s.write("uncached", "changed secret\n")
        try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent("gone"))
        try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent("dir/deep/only"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo.root.appendingPathComponent("mode").path)
        try FileManager.default.createSymbolicLink(atPath: s.repo.root.appendingPathComponent("link").path, withDestinationPath: "nowhere")
        try s.write("new/a", "n\n"); try s.write("new/b", "n\n"); try s.write("noise.log", "ignored\n")
        return s
    }

    /// The index and everything on disk, by path.
    private func snapshot(_ s: Sandbox) async throws -> [String: String] {
        var all: [String: String] = [:]
        for line in Parsers.fields(try await s.repo.read(["ls-files", "--stage", "-z"]).stdout) where !line.isEmpty {
            let parts = line.split(separator: "\t", maxSplits: 1)
            all["index " + parts[1]] = String(parts[0])
        }
        let root = s.repo.root.path
        for path in try FileManager.default.subpathsOfDirectory(atPath: root) where !path.hasPrefix(".git/") && path != ".git" {
            let info = try FileManager.default.attributesOfItem(atPath: root + "/" + path)
            switch info[.type] as? FileAttributeType {
            case .typeDirectory?: break  // git doesn't keep empty ones
            case .typeSymbolicLink?: all["disk " + path] = "-> " + (try FileManager.default.destinationOfSymbolicLink(atPath: root + "/" + path))
            default: all["disk " + path] = "\(((info[.posixPermissions] as? Int) ?? 0) & 0o100) " + (try String(contentsOfFile: root + "/" + path, encoding: .utf8))
            }
        }
        return all
    }

    @Test(arguments: 0..<24) func takesOnlyThePickedFilesAndGitBringsThemBack(seed: Int) async throws {
        let s = try await messy()
        let before = try await snapshot(s), status = try await s.repo.status()
        let changes = status.staged + status.unstaged, paths = Set(changes.map(\.path)).sorted()
        // One file at a time first, then mixtures.
        var mix = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        let picked = Set(seed < paths.count ? [paths[seed]] : paths.filter { _ in mix = mix &* 6364136223846793005 &+ 1442695040888963407; return mix >> 62 != 0 })
        try #require(!picked.isEmpty && paths.count > 14)
        try await s.repo.stashPush(message: "part", paths: picked)

        // What was picked is gone, and nothing else moved.
        let own = picked.union(changes.filter { picked.contains($0.path) }.compactMap(\.oldPath))
        let after = try await snapshot(s), left = try await s.repo.status()
        #expect(Set((left.staged + left.unstaged).map(\.path)) == Set(paths).subtracting(picked))
        for (key, value) in before where !own.contains(String(key.drop { $0 != " " }.dropFirst())) { #expect(after[key] == value, "\(key)") }

        // The stash holds those files and no others.
        let stash = try #require(try await s.repo.stashes().first)
        #expect(stash.message == "On main: part")
        let detail = try await s.repo.detail(of: stash.sha), new = try await s.repo.newFiles(in: stash)
        let held = Set(detail.files.flatMap { [$0.path] + ($0.oldPath.map { [$0] } ?? []) } + (new?.files.map(\.path) ?? []))
        #expect(held.isSubset(of: own))
        #expect(Set(new?.files.map(\.path) ?? []) == picked.intersection(status.unstaged.filter { $0.kind == .untracked && $0.path != "uncached" }.map(\.path)))
        #expect(try await s.repo.read(["diff", "--name-only", "-z", "HEAD", stash.internalParents[0]]).stdout.split(separator: 0).allSatisfy { own.contains(String(decoding: $0, as: UTF8.self)) })

        // The staged versions are kept too, for apps that restore those.
        let staged = Parsers.fields(try await s.repo.read(["ls-tree", "-r", "-z", stash.internalParents[0]]).stdout).filter { !$0.isEmpty }
            .map { $0.split(separator: "\t", maxSplits: 1).map(String.init) }.reduce(into: [String: String]()) { $0[$1[1]] = $1[0].replacingOccurrences(of: " blob ", with: " ") + " 0" }
        for path in own { #expect(staged[path] == before["index " + path], "\(path)") }

        // Restoring puts every file back as it was, and still leaves the others alone.
        try await s.repo.stashPop(stash)
        let popped = try await snapshot(s)
        #expect(popped.filter { $0.key.hasPrefix("disk") } == before.filter { $0.key.hasPrefix("disk") })
        for (key, value) in before where key.hasPrefix("index") && !own.contains(String(key.dropFirst(6))) { #expect(popped[key] == value, "\(key)") }
        #expect(try await s.repo.stashes().isEmpty)
        #expect(try await s.repo.run("fsck", "--no-dangling").status == 0)
    }

    @Test func everythingUsesGitsOwnStash() async throws {
        let s = try await messy()
        // Git can't restore its own stash of a file that was just removed from tracking.
        try await s.repo.run("reset", "-q", "--", "uncached")
        let status = try await s.repo.status()
        let new = Set(status.unstaged.filter { $0.kind == .untracked }.map(\.path)), all = Set((status.staged + status.unstaged).map(\.path))
        try await s.repo.stashPush(message: "tracked", paths: all.subtracting(new))
        #expect(Set(try await s.repo.status().unstaged.map(\.path)) == new)
        #expect(try await s.repo.newFiles(in: try await s.repo.stashes()[0]) == nil)
        try await s.repo.stashPush(message: "", paths: nil)
        #expect(try await s.repo.status().isClean)
        #expect(try await s.repo.newFiles(in: try await s.repo.stashes()[0])?.files.map(\.path) == ["link", "new/a", "new/b"])
        try await s.repo.stashPop(try await s.repo.stashes()[0])
        #expect(try s.read("new/a") == "n\n")
    }

    @Test func popsInGroveAndMergesWithNewerCommits() async throws {
        let s = try await Sandbox()
        try await s.commit("a", "1\n2\n3\n4\n5\n6\n7\n", "base")
        try await s.commit("b", "b\n", "two")
        try s.write("a", "one\n2\n3\n4\n5\n6\n7\n"); try s.write("b", "B\n")
        try await s.repo.stage(["b"])
        try await s.repo.stashPush(message: "", paths: ["a"])
        #expect(try await s.repo.stashes()[0].message.hasPrefix("WIP on main: "))
        try await s.repo.run("commit", "-qm", "b")
        try await s.commit("a", "1\n2\n3\n4\n5\n6\nseven\n", "other end")
        try await s.repo.stashPop(try await s.repo.stashes()[0])
        #expect(try s.read("a") == "one\n2\n3\n4\n5\n6\nseven\n" && s.read("b") == "B\n")
    }

    @Test func changedCaseOfAName() async throws {
        let s = try await Sandbox()
        try await s.commit("readme", "hello\nthere\n", "base")
        try await s.commit("x", "x\n", "x")
        try await s.repo.run("mv", "readme", "README")
        try s.write("x", "y\n")
        let before = try await snapshot(s)
        try await s.repo.stashPush(message: "", paths: ["README"])
        #expect(try await s.repo.status().staged.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: s.repo.root.path).sorted() == [".git", "readme", "x"])
        try await s.repo.run("stash", "pop", "--index", "-q")
        #expect(try await snapshot(s) == before)
    }

    @Test func stopsBeforeAnythingIsLost() async throws {
        let s = try await Sandbox()
        await #expect(throws: CommandError.self) { try s.write("n", "n\n"); try s.write("m", "m\n"); try await s.repo.stashPush(message: "", paths: ["n"]) }
        #expect(s.exists("n"))
        try await s.commit("a", "a\n", "base")
        try await s.commit("d/x", "x\n", "folder")
        let root = s.repo.root
        // A file became a folder, and a folder became a file.
        try FileManager.default.removeItem(at: root.appendingPathComponent("a")); try s.write("a/inside", "keep\n")
        try FileManager.default.removeItem(at: root.appendingPathComponent("d")); try s.write("d", "keep\n")
        let before = try await snapshot(s)
        for path in ["a", "d/x"] { await #expect(throws: CommandError.self) { try await s.repo.stashPush(message: "", paths: [path]) } }
        await #expect(throws: CommandError.self) { try await s.repo.stashPush(message: "", paths: ["not there"]) }
        // A repository inside this one.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try await GitRepository.git(["init", "-q"], in: root.appendingPathComponent("inner"))
        try s.write("inner/f", "f\n")
        for file in try await s.repo.status().unstaged where file.path.hasPrefix("inner") {
            await #expect(throws: CommandError.self) { try await s.repo.stashPush(message: "", paths: [file.path]) }
        }
        #expect(s.exists("inner/f") && s.exists("inner/.git"))
        #expect(try await snapshot(s).filter { !$0.key.contains("inner") } == before)
        #expect(try await s.repo.stashes().isEmpty)
    }

    @Test func intentToAddAndDetachedHead() async throws {
        let s = try await Sandbox()
        try await s.commit("a", "a\n", "base")
        try await s.repo.run("checkout", "-q", "--detach")
        try s.write("planned", "text\n"); try s.write("a", "b\n")
        try await s.repo.run("add", "-N", "planned")
        try await s.repo.stashPush(message: "later", paths: ["planned"])
        #expect(!s.exists("planned"))
        #expect(try s.read("a") == "b\n")
        #expect(try await s.repo.stashes()[0].message == "On (no branch): later")
        try await s.repo.stashPop(try await s.repo.stashes()[0])
        #expect(try s.read("planned") == "text\n")
    }
}
