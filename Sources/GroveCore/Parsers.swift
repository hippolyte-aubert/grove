import Foundation

/// Pure functions that turn git's machine-readable output into models.
public enum Parsers {
    static func string(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    static func fields(_ data: Data, separator: UInt8 = 0) -> [String] {
        data.split(separator: separator, omittingEmptySubsequences: false).map { string($0) }
    }

    // MARK: log

    /// Records end in 0x1e, fields in NUL. git replaces NUL in messages, so this is unambiguous.
    public static let logFormat = "%H%x00%P%x00%an%x00%ae%x00%at%x00%s%x1e"

    public static func log(_ data: Data) -> [Commit] {
        data.split(separator: 0x1e).compactMap { record in
            let start = record.first == 0x0a ? record.dropFirst() : record
            let f = start.split(separator: 0, maxSplits: 5, omittingEmptySubsequences: false)
            guard f.count == 6 else { return nil }
            return Commit(
                sha: string(f[0]),
                parents: string(f[1]).split(separator: " ").map(String.init),
                author: string(f[2]),
                email: string(f[3]),
                date: Date(timeIntervalSince1970: Double(string(f[4])) ?? 0),
                subject: string(f[5]))
        }
    }

    // MARK: refs

    public static let refFormat =
        "%(refname)%00%(objectname)%00%(*objectname)%00%(HEAD)%00%(upstream)%00%(upstream:track,nobracket)%00%(symref)"

    public static func refs(_ data: Data) -> [Ref] {
        data.split(separator: 0x0a).compactMap { line in
            let f = fields(line)
            guard f.count == 7, f[6].isEmpty else { return nil }  // skip origin/HEAD
            let kind: Ref.Kind
            if f[0].hasPrefix("refs/heads/") { kind = .local }
            else if f[0].hasPrefix("refs/remotes/") { kind = .remote }
            else if f[0].hasPrefix("refs/tags/") { kind = .tag }
            else { return nil }
            var ahead = 0, behind = 0
            for part in f[5].components(separatedBy: ", ") {
                let words = part.split(separator: " ")
                guard words.count == 2, let n = Int(words[1]) else { continue }
                if words[0] == "ahead" { ahead = n } else if words[0] == "behind" { behind = n }
            }
            return Ref(fullName: f[0], kind: kind, sha: f[2].isEmpty ? f[1] : f[2], isHead: f[3] == "*",
                       upstream: f[4].isEmpty ? nil : f[4], ahead: ahead, behind: behind,
                       upstreamGone: f[5] == "gone")
        }
    }

    // MARK: status

    public static func status(_ data: Data) -> WorkingStatus {
        var status = WorkingStatus()
        let records = fields(data)
        var i = 0
        while i < records.count {
            let record = records[i]
            i += 1
            guard let tag = record.first else { continue }
            switch tag {
            case "#":
                let parts = record.split(separator: " ", maxSplits: 2).map(String.init)
                guard parts.count == 3 else { continue }
                switch parts[1] {
                case "branch.oid": status.headSha = parts[2] == "(initial)" ? nil : parts[2]
                case "branch.head": status.branch = parts[2] == "(detached)" ? nil : parts[2]
                case "branch.upstream": status.upstream = parts[2]
                case "branch.ab":
                    let ab = parts[2].split(separator: " ")
                    if ab.count == 2 {
                        status.ahead = Int(ab[0].dropFirst()) ?? 0
                        status.behind = Int(ab[1].dropFirst()) ?? 0
                    }
                default: break
                }
            case "1":
                let p = record.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard p.count == 9 else { continue }
                add(xy: p[1], path: String(p[8]), oldPath: nil, to: &status)
            case "2":
                let p = record.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                let old = i < records.count ? records[i] : nil
                i += 1
                guard p.count == 10 else { continue }
                add(xy: p[1], path: String(p[9]), oldPath: old, to: &status)
            case "u":
                let p = record.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard p.count == 11 else { continue }
                status.conflicted.append(FileChange(path: String(p[10]), kind: .conflicted))
            case "?":
                status.unstaged.append(FileChange(path: String(record.dropFirst(2)), kind: .untracked))
            default: break
            }
        }
        return status
    }

    private static func add(xy: Substring, path: String, oldPath: String?, to status: inout WorkingStatus) {
        let x = String(xy.first ?? "."), y = String(xy.last ?? ".")
        if x != ".", let kind = ChangeKind(rawValue: x) {
            status.staged.append(FileChange(path: path, oldPath: kind == .renamed || kind == .copied ? oldPath : nil, kind: kind))
        }
        if y != ".", let kind = ChangeKind(rawValue: y) {
            status.unstaged.append(FileChange(path: path, oldPath: kind == .renamed || kind == .copied ? oldPath : nil, kind: kind))
        }
    }

    // MARK: changed files of a commit

    public static func nameStatus(_ data: Data) -> [FileChange] {
        let f = fields(data)
        var changes: [FileChange] = []
        var i = 0
        while i + 1 < f.count {
            guard let letter = f[i].first, let kind = ChangeKind(rawValue: String(letter)) else { i += 1; continue }
            if kind == .renamed || kind == .copied, i + 2 < f.count {
                changes.append(FileChange(path: f[i + 2], oldPath: f[i + 1], kind: kind))
                i += 3
            } else {
                changes.append(FileChange(path: f[i + 1], kind: kind))
                i += 2
            }
        }
        return changes
    }

    /// path → (additions, deletions); binary files have nil counts and are omitted.
    public static func numstat(_ data: Data) -> [String: (Int, Int)] {
        let f = fields(data)
        var result: [String: (Int, Int)] = [:]
        var i = 0
        while i < f.count {
            let p = f[i].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard p.count == 3 else { i += 1; continue }
            var path = String(p[2])
            if path.isEmpty, i + 2 < f.count {  // rename: "a\td\t" NUL old NUL new
                path = f[i + 2]
                i += 2
            }
            if let a = Int(p[0]), let d = Int(p[1]) { result[path] = (a, d) }
            i += 1
        }
        return result
    }

    // MARK: stash, remotes, blame

    public static let stashFormat = "%H%x00%P%x00%gs%x1e"

    /// Selectors are numbered here because %gd turns into a date when log.date is set.
    public static func stashes(_ data: Data) -> [Stash] {
        let records = data.split(separator: 0x1e).filter { $0.count > 1 }
        return records.enumerated().compactMap { index, record in
            let f = fields(record.first == 0x0a ? record.dropFirst() : record)
            guard f.count == 3 else { return nil }
            return Stash(selector: "stash@{\(index)}", sha: f[0], message: f[2],
                         internalParents: f[1].split(separator: " ").dropFirst().map(String.init))
        }
    }

    public static func remotes(_ text: String) -> [Remote] {
        text.split(separator: "\n").compactMap { line in
            guard line.hasSuffix(" (fetch)") || line.contains(" (fetch) ") else { return nil }
            let p = line.split(separator: "\t", maxSplits: 1)
            guard p.count == 2, let end = p[1].range(of: " (fetch)") else { return nil }
            return Remote(name: String(p[0]), url: String(p[1][..<end.lowerBound]))
        }
    }

    public static func blame(_ data: Data) -> [BlameLine] {
        struct Info { var author = "", date = Date.distantPast, summary = "" }
        var infos: [String: Info] = [:]
        var lines: [BlameLine] = []
        var sha = "", number = 0
        for raw in data.split(separator: 0x0a, omittingEmptySubsequences: false) {
            if raw.first == 0x09 {
                let info = infos[sha] ?? Info()
                lines.append(BlameLine(number: number, sha: sha, author: info.author, date: info.date,
                                       summary: info.summary, text: string(raw.dropFirst())))
                continue
            }
            let line = string(raw)
            let p = line.split(separator: " ", maxSplits: 1)
            guard let key = p.first else { continue }
            let value = p.count > 1 ? String(p[1]) : ""
            if key.count >= 40, key.allSatisfy(\.isHexDigit) {
                sha = String(key)
                let n = value.split(separator: " ")
                number = n.count > 1 ? Int(n[1]) ?? 0 : 0
                if infos[sha] == nil { infos[sha] = Info() }
            } else if key == "author" { infos[sha]?.author = value }
            else if key == "author-time" { infos[sha]?.date = Date(timeIntervalSince1970: Double(value) ?? 0) }
            else if key == "summary" { infos[sha]?.summary = value }
        }
        return lines
    }
}
