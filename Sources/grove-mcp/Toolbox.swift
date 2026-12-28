import CryptoKit
import Foundation
import GroveCore

/// The tools agents can use. Reading, staging and conflicts only: nothing here commits, pushes,
/// moves a branch, discards work or deletes a file.
final class Toolbox: @unchecked Sendable {
    private let allowed: [GitRepository]
    private(set) var all: [Tool] = []

    init(allowed paths: [String]) async throws {
        var repositories: [GitRepository] = []
        for path in paths { repositories.append(try await Self.open(path)) }
        allowed = repositories
        all = reading + staging + conflicts
    }

    // MARK: Repository

    private static func open(_ path: String) async throws -> GitRepository {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw ToolError("There's no folder at \(url.path).")
        }
        do { return try await GitRepository.open(url) } catch let error as CommandError {
            throw ToolError(error.message.contains("not a git repository") ? "\(url.path) isn't in a git repository. Pass “repo” with the path of one." : error.message)
        }
    }

    private func repository(_ arguments: Arguments) async throws -> GitRepository {
        guard let path = try arguments.text("repo") else {
            if let first = allowed.first { return first }
            return try await Self.open(FileManager.default.currentDirectoryPath)
        }
        let repository = try await Self.open(path)
        guard allowed.isEmpty || allowed.contains(where: { $0.root == repository.root }) else {
            throw ToolError("This server only has access to: \(allowed.map(\.root.path).joined(separator: ", ")).")
        }
        return repository
    }

    private static let repo = Parameter.text("repo", "Path of the repository. Leave out to use the default one.")
    private static let path = Parameter.text("path", "File path, relative to the top of the repository.", required: true)

    private func tool(_ name: String, _ title: String, readOnly: Bool, _ about: String, _ parameters: [Parameter],
                      _ run: @escaping (Arguments, GitRepository) async throws -> JSON) -> Tool {
        Tool(name: name, title: title, about: about, readOnly: readOnly, parameters: parameters + [Self.repo]) { [self] arguments in
            try await run(arguments, try await repository(arguments))
        }
    }

    // MARK: Output

    private static func short(_ sha: String) -> String { String(sha.prefix(12)) }
    private static func date(_ date: Date) -> String { date.formatted(.iso8601) }
    /// Keeps one minified line from filling the agent's context.
    private static func clip(_ text: String, _ limit: Int = 500) -> String {
        text.count > limit ? "\(text.prefix(limit))… [\(text.count - limit) more characters]" : text
    }
    private static func hash(_ parts: [Data]) -> String {
        var hasher = SHA256()
        for part in parts {
            withUnsafeBytes(of: part.count) { hasher.update(bufferPointer: $0) }
            hasher.update(data: part)
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func describe(_ file: FileChange) -> JSON {
        let kind = switch file.kind {
        case .added: "added"
        case .modified: "modified"
        case .deleted: "deleted"
        case .renamed: "renamed"
        case .copied: "copied"
        case .typeChanged: "type changed"
        case .untracked: "untracked"
        case .conflicted: "conflicted"
        }
        var json: JSON = ["path": file.path, "change": kind]
        json["old_path"] = file.oldPath
        json["additions"] = file.additions
        json["deletions"] = file.deletions
        return json
    }

    private static func describe(_ files: [FileChange]) -> JSON {
        var json: JSON = ["count": files.count, "files": files.prefix(300).map { describe($0) as JSON }]
        if files.count > 300 { json["note"] = "Only the first 300 files are listed." }
        return json
    }

    private static func summary(_ repository: GitRepository) async throws -> JSON {
        let status = try await repository.status()
        var json: JSON = ["repo": repository.root.path, "staged": describe(status.staged),
                          "unstaged": describe(status.unstaged), "conflicted": describe(status.conflicted)]
        json["branch"] = status.branch ?? "(detached)"
        json["head"] = status.headSha.map(short)
        if let upstream = status.upstream { json["upstream"] = ["name": upstream, "ahead": status.ahead, "behind": status.behind] as JSON }
        json["in_progress"] = GitRepository.ongoingOperation(gitDirectory: try await repository.gitDirectory())?.rawValue
        return json
    }

    // MARK: Reading

    private var reading: [Tool] {
        [
            tool("status", "Repository status", readOnly: true,
                 "Current branch, how far it is from its upstream, staged, unstaged and conflicted files, and any merge or rebase in progress.",
                 []) { _, repository in try await Self.summary(repository) },

            tool("refs", "Branches, tags and stashes", readOnly: true,
                 "Every local branch, remote branch, tag and stash, with the commit each points to. Local branches include their upstream and how far ahead or behind it they are. At most 100 of each kind are listed.",
                 [.text("filter", "Only names containing this text. Ignores case.")]) { arguments, repository in
                let filter = try arguments.text("filter") ?? ""
                func matches(_ name: String) -> Bool { filter.isEmpty || name.localizedCaseInsensitiveContains(filter) }
                let refs = try await repository.refs(), stashes = try await repository.stashes()
                func list(_ kind: Ref.Kind) -> JSON {
                    let found = refs.filter { $0.kind == kind && matches($0.name) }
                    // The current branch comes first, so the limit can't hide it.
                    let shown = (found.filter(\.isHead) + found.filter { !$0.isHead }).prefix(100)
                    return ["count": found.count, "list": shown.map { ref -> JSON in
                        var json: JSON = ["name": ref.name, "commit": Self.short(ref.sha)]
                        if ref.isHead { json["current"] = true }
                        if let upstream = ref.upstreamName {
                            json["upstream"] = (ref.upstreamGone ? ["name": upstream, "deleted": true] : ["name": upstream, "ahead": ref.ahead, "behind": ref.behind]) as JSON
                        }
                        return json
                    }]
                }
                let shownStashes = stashes.filter { matches($0.message) }
                return ["branches": list(.local), "remote_branches": list(.remote), "tags": list(.tag),
                        "stashes": ["count": shownStashes.count,
                                    "list": shownStashes.prefix(100).map { ["name": $0.selector, "commit": Self.short($0.sha), "message": $0.message] as JSON }] as JSON]
            },

            tool("log", "Commit graph", readOnly: true,
                 "Commits, newest first, with their parents and the branches and tags on them, which together describe the commit graph. Covers all branches unless “from” is given. Filters can be combined.",
                 [.text("from", "Only commits reachable from this branch, tag or commit."),
                  .text("path", "Only commits that changed this file or folder."),
                  .text("message", "Only commits whose message contains this text. Ignores case."),
                  .text("changed_text", "Only commits that added or removed this exact text in a file."),
                  .number("limit", "How many commits to return. Default 30, at most 200."),
                  .number("skip", "How many matching commits to skip, to get the next page.")]) { arguments, repository in
                var start: String?
                if let from = try arguments.text("from") { start = try await repository.resolveCommit(from) }
                let limit = max(1, try arguments.number("limit", default: 30, max: 200))
                let skip = try arguments.number("skip", default: 0)
                let commits = try await repository.log(from: start, path: try arguments.text("path"), message: try arguments.text("message"),
                                                       changedText: try arguments.text("changed_text"), skip: skip, limit: limit + 1)
                let refs = Dictionary(grouping: try await repository.refs(), by: \.sha)
                let head = try await repository.status().headSha
                var json: JSON = ["commits": commits.prefix(limit).map { commit in
                    var json: JSON = ["commit": Self.short(commit.sha), "parents": commit.parents.map(Self.short), "author": commit.author,
                                      "date": Self.date(commit.date), "subject": Self.clip(commit.subject)]
                    let names = (commit.sha == head ? ["HEAD"] : []) + (refs[commit.sha] ?? []).map { $0.kind == .tag ? "tag: \($0.name)" : $0.name }
                    if !names.isEmpty { json["refs"] = names }
                    return json
                }]
                if commits.count > limit { json["next_skip"] = skip + limit }
                return json
            },

            tool("show_commit", "Commit details", readOnly: true,
                 "A commit's full message, author, parents and changed files. Use diff with “commit” to see what changed in one of the files.",
                 [.text("commit", "Branch, tag or commit.", required: true)]) { arguments, repository in
                let detail = try await repository.detail(of: try await repository.resolveCommit(try arguments.need("commit")))
                return ["commit": detail.sha, "message": Self.clip(detail.message, 10_000), "author": detail.author,
                        "date": Self.date(detail.authorDate), "parents": detail.parents.map(Self.short), "changed": Self.describe(detail.files)]
            },

            tool("diff", "File diff", readOnly: true,
                 "Changes to one file: not yet staged (default), staged, or made by a commit. Each line starts with its number, then + for added, - for removed. Pass those numbers and the diff_id to stage_lines or unstage_lines.",
                 [Self.path, .flag("staged", "Show what is staged, not what isn't."),
                  .text("commit", "Show what this commit changed in the file, compared with its first parent."),
                  .number("from_line", "Diff line to start at, to continue a long diff.")]) { arguments, repository in
                let path = try arguments.need("path")
                let staged = try arguments.flag("staged")
                let diff: FileDiff
                if let commit = try arguments.text("commit") {
                    guard !staged else { throw ToolError("Use either “staged” or “commit”, not both.") }
                    let sha = try await repository.resolveCommit(commit)
                    guard let file = try await repository.detail(of: sha).files.first(where: { $0.path == path }) else {
                        throw ToolError("\(commit) didn't change \(path). show_commit lists the files it changed.")
                    }
                    diff = try await repository.diff(commit: sha, file: file)
                } else {
                    diff = try await Self.workingDiff(path, staged: staged, in: repository).diff
                }
                return Self.describe(diff, path: path, from: try arguments.number("from_line", default: 0))
            },

            tool("blame", "Line history", readOnly: true,
                 "Who last changed each line of a file, and in which commit.",
                 [Self.path, .text("commit", "Look at the file as of this branch, tag or commit."),
                  .number("start", "First line number. Default 1."), .number("end", "Last line number. At most 400 lines are returned.")]) { arguments, repository in
                var sha: String?
                if let commit = try arguments.text("commit") { sha = try await repository.resolveCommit(commit) }
                let lines = try await repository.blame(try arguments.need("path"), at: sha)
                let start = max(1, try arguments.number("start", default: 1))
                let end = min(lines.count, try arguments.number("end", default: lines.count), start + 399)
                var commits: JSON = [:]
                let shown = start <= end ? lines[(start - 1)..<end] : []
                for line in shown where !line.isUncommitted {
                    commits[Self.short(line.sha)] = ["author": line.author, "date": Self.date(line.date), "subject": Self.clip(line.summary)] as JSON
                }
                return ["total_lines": lines.count, "commits": commits,
                        "lines": shown.map { "\($0.number) \($0.isUncommitted ? "uncommitted " : Self.short($0.sha)) | \(Self.clip($0.text))" }]
            },
        ]
    }

    /// The only way to reach a working file: its path has to be one git reports as changed.
    private static func workingDiff(_ path: String, staged: Bool, in repository: GitRepository) async throws -> (file: FileChange, diff: FileDiff) {
        let status = try await repository.status()
        if status.conflicted.contains(where: { $0.path == path }) {
            throw ToolError("\(path) has conflicts. Use the conflicts tool to see them.")
        }
        guard let file = (staged ? status.staged : status.unstaged).first(where: { $0.path == path }) else {
            let elsewhere = (staged ? status.unstaged : status.staged).contains { $0.path == path }
            throw ToolError("\(path) has no \(staged ? "staged" : "unstaged") changes."
                + (elsewhere ? " It does have \(staged ? "unstaged" : "staged") ones." : ""))
        }
        return (file, try await repository.diff(workingFile: file, staged: staged))
    }

    /// Changes whenever the diff does, so line numbers from an older diff are never applied to a newer one.
    private static func id(of diff: FileDiff) -> String {
        hash(diff.header + diff.hunks.flatMap { hunk in
            [Data(hunk.header.utf8)] + hunk.lines.map { Data([$0.kind == .addition ? 43 : $0.kind == .deletion ? 45 : 32, $0.noNewline ? 1 : 0]) + $0.raw }
        })
    }

    private static func describe(_ diff: FileDiff, path: String, from first: Int) -> JSON {
        var json: JSON = ["path": path, "diff_id": id(of: diff), "additions": diff.additions, "deletions": diff.deletions]
        if diff.isNew { json["new_file"] = true }
        if diff.isDeleted { json["deleted_file"] = true }
        if diff.isBinary { json["binary"] = true }
        if diff.hunks.isEmpty {
            json["note"] = diff.isBinary ? "Binary file: it can only be staged whole." : "No changed lines; only the file's name, mode or existence changed."
            return json
        }
        let last = first + 799
        json["hunks"] = diff.hunks.compactMap { hunk -> JSON? in
            let lines = hunk.lines.filter { $0.id >= first && $0.id <= last }
            guard !lines.isEmpty else { return nil }
            return ["hunk": hunk.id, "header": hunk.header, "lines": lines.map { line in
                let marker = line.kind == .addition ? "+" : line.kind == .deletion ? "-" : " "
                return "\(line.id) \(marker)\(clip(line.text))\(line.noNewline ? " [no newline at end of file]" : "")"
            }]
        }
        if diff.lineCount > last + 1 { json["next_from_line"] = last + 1 }
        return json
    }

    // MARK: Staging

    private var staging: [Tool] {
        let paths = Parameter.list("paths", of: ["type": "string"], "Files or folders, relative to the top of the repository. “.” means everything.", required: true)
        let lines: [Parameter] = [
            Self.path, .text("diff_id", "The diff_id returned by diff, so the numbers can't refer to a different version.", required: true),
            .list("lines", of: ["type": "integer"], "Numbers of the added or removed lines."),
            .list("hunks", of: ["type": "integer"], "Numbers of whole hunks."),
        ]
        return [
            tool("stage", "Stage files", readOnly: false,
                 "Stage whole files. For a file with conflicts, this marks it as resolved, and is refused while conflicts remain.",
                 [paths]) { arguments, repository in
                let status = try await repository.status()
                let files = try Self.match(try arguments.texts("paths"), in: status.unstaged + status.conflicted, what: "unstaged")
                for file in files where file.kind == .conflicted { try await Self.checkResolved(file.path, in: repository) }
                try await repository.stage(files.map(\.path))
                return ["staged_now": files.map(\.path), "status": try await Self.summary(repository)]
            },
            tool("unstage", "Unstage files", readOnly: false,
                 "Take whole files out of the next commit. The files themselves don't change.", [paths]) { arguments, repository in
                let files = try Self.match(try arguments.texts("paths"), in: try await repository.status().staged, what: "staged")
                try await repository.unstage(files)
                return ["unstaged_now": files.map(\.path), "status": try await Self.summary(repository)]
            },
            tool("stage_lines", "Stage lines", readOnly: false,
                 "Stage only some lines or hunks of a file. Call diff first. To replace a line, include both its - and + lines.",
                 lines) { try await Self.applyLines(.stage, $0, $1) },
            tool("unstage_lines", "Unstage lines", readOnly: false,
                 "Unstage only some lines or hunks of a file. Call diff with staged = true first. The file itself doesn't change.",
                 lines) { try await Self.applyLines(.unstage, $0, $1) },
        ]
    }

    private static func match(_ paths: [String], in files: [FileChange], what: String) throws -> [FileChange] {
        guard !paths.isEmpty else { throw ToolError("“paths” can't be empty.") }
        var found: [FileChange] = [], seen = Set<String>()
        for path in paths {
            let folder = path.hasSuffix("/") ? path : path + "/"
            let matches = files.filter { path == "." || $0.path == path || $0.path.hasPrefix(folder) }
            if matches.isEmpty { throw ToolError("\(path) has no \(what) changes. Nothing was changed.") }
            found += matches.filter { seen.insert($0.path).inserted }
        }
        return found
    }

    private static func applyLines(_ action: GitRepository.LineAction, _ arguments: Arguments, _ repository: GitRepository) async throws -> JSON {
        let path = try arguments.need("path")
        let staged = action == .unstage
        let (file, diff) = try await workingDiff(path, staged: staged, in: repository)
        guard id(of: diff) == (try arguments.need("diff_id")) else {
            throw ToolError("\(path) has changed since that diff was read. Call diff again and use the new numbers.")
        }
        guard !diff.isBinary else { throw ToolError("\(path) is binary, so it can only be \(staged ? "unstaged" : "staged") whole.") }
        let changed = Set(diff.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.id))
        var selected = Set(try arguments.numbers("lines"))
        if let wrong = selected.subtracting(changed).min() { throw ToolError("Line \(wrong) isn't an added or removed line in this diff.") }
        for number in try arguments.numbers("hunks") {
            guard diff.hunks.indices.contains(number) else { throw ToolError("There's no hunk \(number) in this diff.") }
            selected.formUnion(diff.hunks[number].lines.filter { $0.kind != .context }.map(\.id))
        }
        guard !selected.isEmpty else { throw ToolError("Choose at least one line or hunk.") }
        try await repository.apply(action, lines: selected, of: diff, file: file)

        // Numbers shift after every change, so return the rest ready to use.
        let status = try await repository.status()
        var json: JSON = [staged ? "unstaged_lines" : "staged_lines": selected.count]
        if let rest = (staged ? status.staged : status.unstaged).first(where: { $0.path == path }) {
            json[staged ? "still_staged" : "still_unstaged"] = describe(try await repository.diff(workingFile: rest, staged: staged), path: path, from: 0)
        }
        return json
    }

    // MARK: Conflicts

    private enum Conflict {
        case text(ConflictFile), binary, deleted(by: String), unsupported(String)
    }

    private var conflicts: [Tool] {
        let resolution: JSON = [
            "type": "object", "additionalProperties": false, "required": ["conflict", "use"],
            "properties": [
                "conflict": ["type": "integer", "minimum": 0, "description": "The conflict's number."],
                "use": ["type": "string", "enum": ["ours", "theirs", "both", "text"],
                        "description": "Which lines to keep. “both” puts ours before theirs. “text” uses the lines in “text”."],
                "text": ["type": "string", "description": "The merged lines that replace the conflict. Empty removes it."],
            ] as JSON,
        ]
        return [
            tool("conflicts", "Conflicts", readOnly: true,
                 "Files with merge conflicts. With “path”, every conflict in that file: our lines, their lines, the original lines when known, and the lines around it.",
                 [.text("path", "One conflicted file. Leave out to list them all.")]) { arguments, repository in
                let operation = GitRepository.ongoingOperation(gitDirectory: try await repository.gitDirectory())
                if let path = try arguments.text("path") { return try await Self.describeConflicts(path, operation, in: repository) }
                var files: [JSON] = []
                for file in try await repository.status().conflicted {
                    var json: JSON = ["path": file.path]
                    switch try await Self.conflict(file.path, in: repository).kind {
                    case .text(let parsed): json["conflicts"] = parsed.conflicts.count
                    case .binary: json["kind"] = "binary"
                    case .deleted(let side): json["kind"] = "deleted by \(side)"
                    case .unsupported(let reason): json["kind"] = reason
                    }
                    files.append(json)
                }
                var json: JSON = ["files": files]
                json["in_progress"] = operation?.rawValue
                return json
            },
            tool("resolve_conflicts", "Resolve conflicts", readOnly: false,
                 "Resolve some or all conflicts in one file. Call conflicts with the path first. The file is saved but not staged, so it can be checked; then stage it to mark it resolved.",
                 [Self.path, .text("version", "The version returned by conflicts, so edits made since then aren't overwritten.", required: true),
                  .list("resolutions", of: resolution, "How to resolve each conflict. Conflicts left out stay as they are."),
                  .init(name: "side", schema: ["type": "string", "enum": ["ours", "theirs"], "description": "For binary files only: which version to keep."])],
                 Self.resolve),
        ]
    }

    /// Reads a conflicted file. The path has to be one git reports as conflicted.
    private static func conflict(_ path: String, in repository: GitRepository) async throws -> (kind: Conflict, url: URL, version: String) {
        guard try await repository.status().conflicted.contains(where: { $0.path == path }) else { throw ToolError("\(path) has no conflicts.") }
        let sides = try await repository.conflictSides(path)
        let url = repository.root.appendingPathComponent(path)
        let data = try? Data(contentsOf: url)
        let version = hash([Data(sides.sorted { $0.key < $1.key }.map { "\($0.key)\($0.value)" }.joined().utf8), data ?? Data(), Data([data == nil ? 0 : 1])])
        func result(_ kind: Conflict) -> (Conflict, URL, String) { (kind, url, version) }

        if sides.values.contains("160000") { return result(.unsupported("submodule")) }
        if sides.values.contains("120000") { return result(.unsupported("symbolic link")) }
        guard sides[2] != nil || sides[3] != nil else { return result(.deleted(by: "both")) }
        guard sides[2] != nil else { return result(.deleted(by: "ours")) }
        guard sides[3] != nil else { return result(.deleted(by: "theirs")) }
        guard let data else { return result(.unsupported("missing from the working folder")) }
        if data.prefix(8000).contains(0) { return result(.binary) }
        guard let text = String(data: data, encoding: .utf8) else { return result(.unsupported("not UTF-8 text")) }
        return result(.text(ConflictFile(text)))
    }

    private static func describeConflicts(_ path: String, _ operation: OngoingOperation?, in repository: GitRepository) async throws -> JSON {
        let (kind, _, version) = try await conflict(path, in: repository)
        var json: JSON = ["path": path, "version": version]
        if operation == .rebase {
            json["note"] = "During a rebase, “ours” is the branch being rebased onto and “theirs” is the commit being moved."
        }
        switch kind {
        case .binary: json["kind"] = "binary: use resolve_conflicts with “side”"
        case .deleted("both"): json["kind"] = "deleted by both: the user has to resolve this one"
        case .deleted(let side): json["kind"] = "deleted by \(side), changed by the other side: stage it to keep the file. Removing it is up to the user."
        case .unsupported(let reason): json["kind"] = "\(reason): the user has to resolve this one"
        case .text(let file):
            func lines(_ lines: [String]) -> [String] { lines.map { clip($0.trimmingCharacters(in: ["\r"]), 2000) } }
            json["conflicts"] = file.segments.indices.compactMap { index -> JSON? in
                guard case .conflict(let block) = file.segments[index] else { return nil }
                var item: JSON = ["conflict": block.id, "ours": lines(block.ours), "theirs": lines(block.theirs),
                                  "ours_label": block.oursLabel, "theirs_label": block.theirsLabel]
                item["original"] = block.base.map(lines)
                if index > 0, case .text(let before) = file.segments[index - 1] { item["before"] = lines(before.suffix(5)) }
                if index + 1 < file.segments.count, case .text(let after) = file.segments[index + 1] { item["after"] = lines(Array(after.prefix(5))) }
                return item
            }
            if file.conflicts.isEmpty { json["kind"] = "no conflicts left in the file: stage it to mark it resolved" }
        }
        return json
    }

    private static func resolve(_ arguments: Arguments, _ repository: GitRepository) async throws -> JSON {
        let path = try arguments.need("path")
        let (kind, url, version) = try await conflict(path, in: repository)
        guard version == (try arguments.need("version")) else {
            throw ToolError("\(path) has changed since its conflicts were read. Call conflicts again. Nothing was changed.")
        }
        let resolutions = try arguments.objects("resolutions"), side = try arguments.text("side")

        switch kind {
        case .binary:
            guard let side, ["ours", "theirs"].contains(side), resolutions == nil else { throw ToolError("\(path) is binary. Pass “side” as ours or theirs, without “resolutions”.") }
            try write(try await repository.conflictContent(path, side: side == "ours" ? 2 : 3), to: url)
            try await repository.stage([path])
            return ["path": path, "kept": side, "resolved": true]
        case .deleted, .unsupported:
            return try await describeConflicts(path, nil, in: repository).merging(["changed": false]) { $1 }
        case .text(var file):
            guard side == nil else { throw ToolError("“side” is for binary files. Use “resolutions”, so changes that merged cleanly are kept.") }
            guard let resolutions, !resolutions.isEmpty else { throw ToolError("“resolutions” can't be empty.") }
            let usesCRLF = file.text.contains("\r\n")
            var seen = Set<Int>()
            for item in resolutions {
                guard let number = item["conflict"].flatMap(Arguments.integer), file.conflicts.contains(where: { $0.id == number }) else {
                    throw ToolError("Each resolution needs the number of a conflict in \(path). Nothing was changed.")
                }
                guard seen.insert(number).inserted else { throw ToolError("Conflict \(number) is listed twice. Nothing was changed.") }
                let text = item["text"] as? String
                switch (item["use"] as? String, text) {
                case ("ours", nil): file.choose(.ours, for: number)
                case ("theirs", nil): file.choose(.theirs, for: number)
                case ("both", nil): file.choose(.both, for: number)
                case ("text", let text?): file.choose(.custom(split(text, crlf: usesCRLF)), for: number)
                default: throw ToolError("Conflict \(number): “use” must be ours, theirs, both, or text together with “text”. Nothing was changed.")
                }
            }
            try write(Data(file.text.utf8), to: url)
            let left = file.conflicts.filter { $0.choice == .unresolved }.count
            var json: JSON = ["path": path, "resolved": seen.count, "remaining": left]
            if left > 0 { json["file"] = try await describeConflicts(path, nil, in: repository) }
            else { json["next"] = "Check the file, then stage it to mark it resolved." }
            return json
        }
    }

    private static func split(_ text: String, crlf: Bool) -> [String] {
        var text = text.replacingOccurrences(of: "\r\n", with: "\n")
        if text.isEmpty { return [] }
        if text.hasSuffix("\n") { text.removeLast() }
        return text.components(separatedBy: "\n").map { crlf ? $0 + "\r" : $0 }
    }

    /// Writes in place, keeping the file's permissions. Links are never followed out of the repository,
    /// because conflicts involving links are refused before this.
    private static func write(_ data: Data, to url: URL) throws {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { throw ToolError("\(url.lastPathComponent) is a link. Nothing was changed.") }
        try data.write(to: url)
    }

    private static func checkResolved(_ path: String, in repository: GitRepository) async throws {
        switch try await conflict(path, in: repository).kind {
        case .text(let file) where file.conflicts.isEmpty: return
        case .text(let file): throw ToolError("\(path) still has \(file.conflicts.count) unresolved conflict\(file.conflicts.count == 1 ? "" : "s"). Nothing was staged.")
        case .binary: throw ToolError("\(path) is a binary conflict. Choose a version with resolve_conflicts first. Nothing was staged.")
        case .deleted("both"): throw ToolError("Both sides deleted or renamed \(path); the user has to resolve this one. Nothing was staged.")
        case .deleted:
            guard FileManager.default.fileExists(atPath: repository.root.appendingPathComponent(path).path) else {
                throw ToolError("\(path) is no longer in the working folder, so staging it would delete it. Leave that to the user. Nothing was staged.")
            }
        case .unsupported(let reason): throw ToolError("\(path): \(reason). The user has to resolve this one. Nothing was staged.")
        }
    }
}
