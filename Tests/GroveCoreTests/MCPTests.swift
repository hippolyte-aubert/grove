import Foundation
import Testing
@testable import GroveCore

private typealias JSON = [String: Any]

/// Talks to the real grove-mcp program over stdin and stdout, the way an agent's client does.
private final class Client {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var pending = Data(), nextID = 0

    init(_ arguments: [String] = [], in folder: URL, path: String? = nil) throws {
        if let path { process.environment = ProcessInfo.processInfo.environment.merging(["PATH": path + ":/usr/bin:/bin"]) { $1 } }
        process.executableURL = Bundle(for: Client.self).bundleURL.deletingLastPathComponent().appendingPathComponent("grove-mcp")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }
    deinit { if process.isRunning { process.terminate() } }

    func write(_ line: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8)) }
    func readLine() throws -> JSON {
        while true {
            if let end = pending.firstIndex(of: 0x0a) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[(end + 1)...])
                return try #require(try JSONSerialization.jsonObject(with: Data(line)) as? JSON)
            }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { throw CommandError(command: "grove-mcp", status: 1, message: "the server closed its output") }
            pending.append(chunk)
        }
    }
    func raw(_ method: String, _ params: JSON = [:]) throws -> JSON {
        nextID += 1
        let message: JSON = ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params]
        try write(String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self))
        let reply = try readLine()
        #expect(reply["id"] as? Int == nextID)
        return reply
    }
    func request(_ method: String, _ params: JSON = [:], version: String = "2026-07-28") throws -> JSON {
        try raw(method, params.merging(["_meta": ["io.modelcontextprotocol/protocolVersion": version,
                                                  "io.modelcontextprotocol/clientCapabilities": JSON()] as JSON]) { $1 })
    }
    func call(_ tool: String, _ arguments: JSON = [:]) throws -> (ok: Bool, value: JSON, text: String) {
        let result = try #require(try request("tools/call", ["name": tool, "arguments": arguments])["result"] as? JSON)
        let text = try #require((result["content"] as? [JSON])?.first?["text"] as? String)
        return (result["isError"] as? Bool == false, result["structuredContent"] as? JSON ?? [:], text)
    }
    func ok(_ tool: String, _ arguments: JSON = [:]) throws -> JSON {
        let reply = try call(tool, arguments)
        #expect(reply.ok, "\(tool): \(reply.text)")
        return reply.value
    }
    /// Expects a refusal and returns what the agent is told.
    func refused(_ tool: String, _ arguments: JSON = [:]) throws -> String {
        let reply = try call(tool, arguments)
        #expect(!reply.ok, "\(tool) should have been refused: \(reply.text)")
        return reply.text
    }
    func finish() -> Int32 {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

private func paths(_ json: Any?) -> [String] { ((json as? JSON)?["files"] as? [JSON] ?? []).compactMap { $0["path"] as? String } }

@Suite struct MCPProtocolTests {
    @Test func currentProtocol() async throws {
        let s = try await Sandbox()
        let c = try Client(in: s.repo.root)
        let found = try #require(try c.request("server/discover")["result"] as? JSON)
        #expect((found["supportedVersions"] as? [String])?.first == "2026-07-28")
        #expect(found["resultType"] as? String == "complete")
        #expect(found["ttlMs"] != nil && found["cacheScope"] != nil)

        func code(_ reply: JSON) -> Int? { (reply["error"] as? JSON)?["code"] as? Int }
        #expect(code(try c.request("tools/list", version: "1900-01-01")) == -32022)
        #expect(code(try c.raw("tools/list")) == -32602)
        #expect(code(try c.request("ping")) == -32601)
        #expect(code(try c.request("tools/call", ["name": "push"])) == -32602)
        try c.write("not json")
        #expect(code(try c.readLine()) == -32700)
        // A line separator inside a string is not the end of the message.
        #expect(try c.refused("diff", ["path": "a\u{2028}b"]).contains("no unstaged changes"))
        #expect(c.finish() == 0)
    }

    @Test func cancelling() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n", "a")
        // Stands in for a search of a huge history: records its process id, then hangs.
        try s.write("../bin/git", "#!/bin/sh\ncase \"$*\" in *-Sslow*) echo $$ > '\(s.base.path)/pid'; exec sleep 20;; esac\nexec '\(GitRepository.gitPath)' \"$@\"\n")
        let bin = s.base.appendingPathComponent("bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("git").path)
        let c = try Client(in: s.repo.root, path: bin.path)
        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        let started = Date()
        try c.write(#"{"jsonrpc":"2.0","id":"slow","method":"tools/call","params":{\#(meta),"name":"log","arguments":{"changed_text":"slow"}}}"#)
        var pid: Int32?
        while pid == nil, Date().timeIntervalSince(started) < 10 {
            try await Task.sleep(for: .milliseconds(20))
            pid = (try? s.read("../pid")).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let git = try #require(pid)
        try c.write(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"slow"}}"#)
        // The next reply belongs to the next request: nothing is ever sent for the cancelled one.
        #expect(try c.ok("status")["branch"] as? String == "main")
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(kill(git, 0) != 0, "git was stopped too")
    }

    @Test func olderClients() async throws {
        let s = try await Sandbox()
        let c = try Client(in: s.repo.root)
        let hello = try #require(try c.raw("initialize", ["protocolVersion": "2025-06-18", "capabilities": JSON()])["result"] as? JSON)
        #expect(hello["protocolVersion"] as? String == "2025-06-18")
        try c.write(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        #expect(try c.raw("ping")["result"] != nil)
        let tools = try #require((try c.raw("tools/list")["result"] as? JSON)?["tools"] as? [JSON])
        #expect(tools.count == 12)
        let status = try #require(try c.raw("tools/call", ["name": "status"])["result"] as? JSON)
        #expect((status["structuredContent"] as? JSON)?["branch"] as? String == "main")
    }

    /// The agreed limits: adding a tool has to be a deliberate change here too.
    @Test func onlyReadingStagingAndConflicts() async throws {
        let s = try await Sandbox()
        let tools = try #require((try Client(in: s.repo.root).request("tools/list")["result"] as? JSON)?["tools"] as? [JSON])
        let writing = tools.filter { ($0["annotations"] as? JSON)?["readOnlyHint"] as? Bool == false }.compactMap { $0["name"] as? String }
        #expect(tools.compactMap { $0["name"] as? String } == ["status", "refs", "log", "show_commit", "diff", "blame", "stage", "unstage",
                                                             "stage_lines", "unstage_lines", "conflicts", "resolve_conflicts"])
        #expect(writing == ["stage", "unstage", "stage_lines", "unstage_lines", "resolve_conflicts"])
    }

    @Test func staysInsideAllowedRepositories() async throws {
        let s = try await Sandbox(), other = try await Sandbox()
        try s.write("a.txt", "1\n")
        let c = try Client(["--repo", s.repo.root.path], in: other.repo.root)
        #expect(paths(try c.ok("status")["unstaged"]) == ["a.txt"])
        #expect(try c.refused("status", ["repo": other.repo.root.path]).contains("only has access to"))
        #expect(try c.refused("status", ["repo": "/nowhere"]).contains("no folder"))
        #expect(try Client(in: other.repo.root).ok("status", ["repo": s.repo.root.path])["branch"] as? String == "main")
    }
}

@Suite struct MCPToolTests {
    @Test func reading() async throws {
        let s = try await Sandbox()
        let first = try await s.commit("a.txt", "one\ntwo\n", "Add a")
        let second = try await s.commit("a.txt", "one\nTWO\n", "Shout two")
        try await s.repo.createBranch("side", at: first, checkout: false)
        try await s.repo.createTag("v1", at: first, message: "")
        let c = try Client(in: s.repo.root)

        let log = try #require(try c.ok("log")["commits"] as? [JSON])
        #expect(log.map { $0["subject"] as? String } == ["Shout two", "Add a"])
        #expect(log[0]["refs"] as? [String] == ["HEAD", "main"])
        #expect(Set(log[1]["refs"] as? [String] ?? []) == ["side", "tag: v1"])
        #expect(log[0]["parents"] as? [String] == [String(first.prefix(12))])
        #expect((try c.ok("log", ["from": "side"])["commits"] as? [JSON])?.count == 1)
        #expect((try c.ok("log", ["message": "SHOUT"])["commits"] as? [JSON])?.count == 1)
        #expect((try c.ok("log", ["changed_text": "TWO"])["commits"] as? [JSON])?.count == 1)
        #expect(try c.ok("log", ["limit": 1])["next_skip"] as? Int == 1)
        #expect((try c.ok("refs")["branches"] as? JSON)?["count"] as? Int == 2)
        #expect(((try c.ok("refs", ["filter": "SID"])["branches"] as? JSON)?["list"] as? [JSON])?.map { $0["name"] as? String } == ["side"])
        #expect(paths(try c.ok("show_commit", ["commit": "main"])["changed"]) == ["a.txt"])
        let diff = try c.ok("diff", ["path": "a.txt", "commit": second])
        #expect((diff["hunks"] as? [JSON])?.first?["lines"] as? [String] == ["0  one", "1 -two", "2 +TWO"])
        let blame = try #require(try c.ok("blame", ["path": "a.txt", "start": 2])["lines"] as? [String])
        #expect(blame == ["2 \(second.prefix(12)) | TWO"])
    }

    @Test func badInputIsRefused() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n", "a")
        let target = s.base.appendingPathComponent("stolen")
        try s.write("../secret.txt", "secret\n")
        let c = try Client(in: s.repo.root)
        // Text that looks like an option must never reach git as one.
        for tool in ["log", "show_commit", "diff", "blame"] {
            let key = tool == "log" ? "from" : "commit"
            var arguments: JSON = [key: "--output=\(target.path)"]
            if ["diff", "blame"].contains(tool) { arguments["path"] = "a.txt" }
            #expect(try c.refused(tool, arguments).contains("isn't a branch"))
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        for path in ["../secret.txt", s.base.appendingPathComponent("secret.txt").path] {
            for (tool, extra) in [("diff", [:]), ("blame", [:]), ("resolve_conflicts", ["version": "x"])] as [(String, JSON)] {
                #expect(!(try c.refused(tool, extra.merging(["path": path]) { $1 })).contains("secret\n"))
            }
            _ = try c.refused("stage", ["paths": [path]])
        }
        #expect(try c.refused("status", ["repos": "x"]).contains("Unknown argument"))
        #expect(try c.refused("diff").contains("Missing argument"))
        #expect(try c.refused("log", ["limit": true]).contains("whole number"))
        #expect(try c.refused("stage", ["paths": "a.txt"]).contains("list of text"))
    }

    @Test func staging() async throws {
        let s = try await Sandbox()
        try await s.commit("a.txt", "1\n2\n3\n", "a")
        let head = try await s.head()
        try s.write("a.txt", "one\n2\nthree\n")
        try s.write("dir/new.txt", "x\ny\n")
        try s.write("[b]*.txt", "b\n")
        let c = try Client(in: s.repo.root)

        #expect(try c.refused("stage", ["paths": ["dir", "typo.txt"]]).contains("Nothing was changed"))
        #expect(paths(try c.ok("status")["staged"]).isEmpty)
        #expect(try c.ok("stage", ["paths": ["dir", "[b]*.txt"]])["staged_now"] as? [String] == ["dir/new.txt", "[b]*.txt"])
        #expect(paths(try c.ok("unstage", ["paths": ["."]])["unstaged_now"].map { ["files": ($0 as! [String]).map { ["path": $0] }] }).count == 2)

        // Lines: 0 -1, 1 +one, 2 context, 3 -3, 4 +three
        let diff = try c.ok("diff", ["path": "a.txt"])
        let id = try #require(diff["diff_id"] as? String)
        #expect(try c.refused("stage_lines", ["path": "a.txt", "diff_id": id, "lines": [2]]).contains("isn't an added or removed"))
        let left = try c.ok("stage_lines", ["path": "a.txt", "diff_id": id, "lines": [0, 1]])
        #expect(try await s.indexed("a.txt") == "one\n2\n3\n")
        #expect((left["still_unstaged"] as? JSON)?["additions"] as? Int == 1)
        // The old numbers now mean something else, so they are refused.
        #expect(try c.refused("stage_lines", ["path": "a.txt", "diff_id": id, "lines": [3, 4]]).contains("has changed since"))
        #expect(try await s.indexed("a.txt") == "one\n2\n3\n")

        let staged = try c.ok("diff", ["path": "a.txt", "staged": true])
        _ = try c.ok("unstage_lines", ["path": "a.txt", "diff_id": staged["diff_id"]!, "hunks": [0]])
        #expect(try await s.indexed("a.txt") == "1\n2\n3\n")

        let new = try c.ok("diff", ["path": "dir/new.txt"])
        _ = try c.ok("stage_lines", ["path": "dir/new.txt", "diff_id": new["diff_id"]!, "lines": [0]])
        #expect(try await s.indexed("dir/new.txt") == "x\n")
        // Staging never touches the files or the branch.
        #expect(try s.read("a.txt") == "one\n2\nthree\n" && s.read("dir/new.txt") == "x\ny\n")
        #expect(try await s.head() == head)
    }

    /// Commits `ours` on main and `theirs` on another branch, then merges them. nil deletes the file.
    private func conflicted(_ path: String, base: String, ours: String?, theirs: String?, diff3: Bool = false) async throws -> Sandbox {
        let s = try await Sandbox()
        if diff3 { try await s.repo.run("config", "merge.conflictStyle", "diff3") }
        try await s.commit(path, base, "base")
        func change(_ text: String?, _ message: String) async throws {
            if let text { try s.write(path, text) } else { try FileManager.default.removeItem(at: s.repo.root.appendingPathComponent(path)) }
            try await s.repo.stageAll()
            try await s.repo.commit(message: message)
        }
        try await s.repo.createBranch("theirs", at: nil, checkout: true)
        try await change(theirs, "theirs")
        try await s.repo.checkout(try await s.ref("main"))
        try await change(ours, "ours")
        await #expect(throws: CommandError.self) { try await s.repo.merge("theirs") }
        return s
    }

    @Test(arguments: ["\n", "\r\n"]) func resolvingText(newline: String) async throws {
        func text(_ lines: String...) -> String { lines.map { $0 + newline }.joined() }
        let s = try await conflicted("a.txt", base: text("top", "1", "a", "b", "c", "2", "end"), ours: text("top", "o1", "a", "b", "c", "o2", "end"),
                                     theirs: text("top", "t1", "a", "b", "c", "t2", "end"), diff3: true)
        let url = s.repo.root.appendingPathComponent("a.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let head = try await s.head()
        let c = try Client(in: s.repo.root)

        #expect((try c.ok("conflicts")["files"] as? [JSON])?.first?["conflicts"] as? Int == 2)
        #expect(try c.refused("diff", ["path": "a.txt"]).contains("conflicts tool"))
        #expect(try c.refused("stage", ["paths": ["."]]).contains("2 unresolved conflicts"))
        let file = try c.ok("conflicts", ["path": "a.txt"])
        let first = try #require((file["conflicts"] as? [JSON])?.first)
        #expect(first["ours"] as? [String] == ["o1"] && first["theirs"] as? [String] == ["t1"] && first["original"] as? [String] == ["1"])
        #expect(first["before"] as? [String] == ["top"])

        // One bad entry means nothing is written.
        let before = try s.read("a.txt")
        #expect(try c.refused("resolve_conflicts", ["path": "a.txt", "version": file["version"]!, "resolutions": [["conflict": 0, "use": "ours"], ["conflict": 9, "use": "ours"]]]).contains("Nothing was changed"))
        #expect(try s.read("a.txt") == before)

        let half = try c.ok("resolve_conflicts", ["path": "a.txt", "version": file["version"]!, "resolutions": [["conflict": 0, "use": "text", "text": "merged\nlines\n"]]])
        #expect(half["remaining"] as? Int == 1)
        #expect(try s.read("a.txt").contains("||||||| "), "the conflict left alone keeps its original lines")
        #expect(try c.refused("resolve_conflicts", ["path": "a.txt", "version": file["version"]!, "resolutions": [["conflict": 0, "use": "ours"]]]).contains("has changed"))
        let version = try #require((half["file"] as? JSON)?["version"] as? String)
        _ = try c.ok("resolve_conflicts", ["path": "a.txt", "version": version, "resolutions": [["conflict": 0, "use": "both"]]])
        #expect(try s.read("a.txt") == text("top", "merged", "lines", "a", "b", "c", "o2", "t2", "end"))
        #expect(FileManager.default.isExecutableFile(atPath: url.path))

        #expect(try await s.repo.status().conflicted.count == 1, "not marked resolved until it is staged")
        _ = try c.ok("stage", ["paths": ["a.txt"]])
        #expect(try await s.repo.status().conflicted.isEmpty)
        #expect(try await s.head() == head, "finishing the merge is left to the user")
    }

    @Test func deletedOnOneSideIsNeverDeletedByAgents() async throws {
        let s = try await conflicted("a.txt", base: "1\n", ours: "2\n", theirs: nil)
        let c = try Client(in: s.repo.root)
        let file = try c.ok("conflicts", ["path": "a.txt"])
        #expect((file["kind"] as? String)?.hasPrefix("deleted by theirs") == true)
        let answer = try c.ok("resolve_conflicts", ["path": "a.txt", "version": file["version"]!, "side": "theirs"])
        #expect(answer["changed"] as? Bool == false)
        #expect(s.exists("a.txt"))
        try FileManager.default.moveItem(at: s.repo.root.appendingPathComponent("a.txt"), to: s.base.appendingPathComponent("aside"))
        #expect(try c.refused("stage", ["paths": ["a.txt"]]).contains("would delete it"))
        try FileManager.default.moveItem(at: s.base.appendingPathComponent("aside"), to: s.repo.root.appendingPathComponent("a.txt"))
        _ = try c.ok("stage", ["paths": ["a.txt"]])
        #expect(try await s.indexed("a.txt") == "2\n")
    }

    @Test func binaryConflicts() async throws {
        let s = try await conflicted("a.bin", base: "\0base", ours: "\0ours", theirs: "\0theirs")
        let c = try Client(in: s.repo.root)
        #expect(try c.refused("stage", ["paths": ["a.bin"]]).contains("Choose a version"))
        let version = try #require(try c.ok("conflicts", ["path": "a.bin"])["version"])
        _ = try c.ok("resolve_conflicts", ["path": "a.bin", "version": version, "side": "theirs"])
        #expect(try s.read("a.bin") == "\0theirs")
        #expect(try await s.repo.status().conflicted.isEmpty)
    }
}
