import Foundation

public struct DiffLine: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case context, addition, deletion }
    public let id: Int
    public let kind: Kind
    public let oldNumber: Int?
    public let newNumber: Int?
    /// Exact bytes without the leading marker or trailing newline. Patches are
    /// built from this so non-UTF-8 files survive partial staging.
    public let raw: Data
    public var noNewline = false
    public var text: String { String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "\r", with: "") }
}

public struct DiffHunk: Identifiable, Hashable, Sendable {
    public let id: Int
    public let header: String
    public let oldStart: Int
    public let newStart: Int
    public var lines: [DiffLine]
}

public struct FileDiff: Hashable, Sendable {
    public var header: [Data] = []
    public var hunks: [DiffHunk] = []
    public var isBinary = false
    public var isNew = false
    public var isDeleted = false
    /// Lines that differ only in whitespace are shown as unchanged. Such a diff can be read but not staged from.
    public var ignoresWhitespace = false
    /// Nothing is left to show because whitespace is ignored.
    public var hasOnlyWhitespaceChanges = false
    public init() {}

    public var additions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .addition }.count } }
    public var deletions: Int { hunks.reduce(0) { $0 + $1.lines.filter { $0.kind == .deletion }.count } }
    public var lineCount: Int { hunks.reduce(0) { $0 + $1.lines.count } }
}

public enum DiffParser {
    /// Parses the diff of a single file.
    public static func parse(_ data: Data) -> FileDiff {
        var diff = FileDiff()
        var lineID = 0, oldNumber = 0, newNumber = 0, oldLeft = 0, newLeft = 0

        for line in data.split(separator: 0x0a, omittingEmptySubsequences: false) {
            // Counting down the hunk's declared size means content that looks like a
            // header ("--- foo", "@@") is never misread.
            if oldLeft > 0 || newLeft > 0, !diff.hunks.isEmpty {
                let kind: DiffLine.Kind
                switch line.first {
                case UInt8(ascii: "+"): kind = .addition
                case UInt8(ascii: "-"): kind = .deletion
                case UInt8(ascii: "\\"): markNoNewline(&diff); continue
                default: kind = .context
                }
                diff.hunks[diff.hunks.count - 1].lines.append(DiffLine(
                    id: lineID, kind: kind,
                    oldNumber: kind == .addition ? nil : oldNumber,
                    newNumber: kind == .deletion ? nil : newNumber,
                    raw: Data(line.dropFirst())))
                lineID += 1
                if kind != .addition { oldNumber += 1; oldLeft -= 1 }
                if kind != .deletion { newNumber += 1; newLeft -= 1 }
                continue
            }
            if line.first == UInt8(ascii: "\\") { markNoNewline(&diff); continue }
            let text = String(decoding: line, as: UTF8.self)
            if let h = parseHunkHeader(text) {
                (oldNumber, oldLeft, newNumber, newLeft) = h
                diff.hunks.append(DiffHunk(id: diff.hunks.count, header: text, oldStart: h.0, newStart: h.2, lines: []))
            } else if diff.hunks.isEmpty, !line.isEmpty {
                diff.header.append(Data(line))
                if text.hasPrefix("Binary files ") || text == "GIT binary patch" { diff.isBinary = true }
                if text.hasPrefix("new file mode") { diff.isNew = true }
                if text.hasPrefix("deleted file mode") { diff.isDeleted = true }
            }
        }
        return diff
    }

    private static func markNoNewline(_ diff: inout FileDiff) {
        guard let h = diff.hunks.indices.last, let l = diff.hunks[h].lines.indices.last else { return }
        diff.hunks[h].lines[l].noNewline = true
    }

    /// `@@ -12,3 +14,5 @@` → (12, 3, 14, 5)
    static func parseHunkHeader(_ text: String) -> (Int, Int, Int, Int)? {
        guard text.hasPrefix("@@ -") else { return nil }
        let p = text.split(separator: " ")
        guard p.count >= 4, p[2].hasPrefix("+") else { return nil }
        func range(_ s: Substring) -> (Int, Int)? {
            let n = s.dropFirst().split(separator: ",")
            guard let start = n.first.flatMap({ Int($0) }) else { return nil }
            return (start, n.count > 1 ? Int(n[1]) ?? 1 : 1)
        }
        guard let old = range(p[1]), let new = range(p[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}

public enum PatchBuilder {
    /// Builds a patch containing only the selected changed lines.
    ///
    /// - Parameter reverse: true when the patch will be applied with `--reverse`
    ///   (unstage, discard). It decides which side unselected lines fall back to.
    public static func patch(from diff: FileDiff, selecting ids: Set<Int>, reverse: Bool) -> Data? {
        var body = Data()
        var dropped = false
        var delta = 0

        for hunk in diff.hunks {
            var content = Data()
            var oldCount = 0, newCount = 0, changes = 0
            for line in hunk.lines {
                var marker: String
                switch line.kind {
                case .context: marker = " "
                case .addition: marker = "+"
                case .deletion: marker = "-"
                }
                if line.kind != .context, !ids.contains(line.id) {
                    dropped = true
                    // An unselected change must look as if it isn't part of the patch:
                    // keep it as context if the target already has it, otherwise omit it.
                    let presentInTarget = reverse ? line.kind == .addition : line.kind == .deletion
                    guard presentInTarget else { continue }
                    marker = " "
                }
                if marker != "+" { oldCount += 1 }
                if marker != "-" { newCount += 1 }
                if marker != " " { changes += 1 }
                content.append(contentsOf: marker.utf8)
                content.append(line.raw)
                content.append(0x0a)
                if line.noNewline { content.append(contentsOf: "\\ No newline at end of file\n".utf8) }
            }
            guard changes > 0 else { continue }
            // Keep the side being matched at its real position; derive the other.
            let old = reverse ? hunk.newStart - delta : hunk.oldStart
            let new = reverse ? hunk.newStart : hunk.oldStart + delta
            delta += newCount - oldCount
            body.append(contentsOf: "@@ -\(max(old, oldCount == 0 ? 0 : 1)),\(oldCount) +\(max(new, newCount == 0 ? 0 : 1)),\(newCount) @@\n".utf8)
            body.append(content)
        }
        guard !body.isEmpty else { return nil }

        var patch = Data()
        for line in header(of: diff, partial: dropped, reverse: reverse) {
            patch.append(line)
            patch.append(0x0a)
        }
        patch.append(body)
        return patch
    }

    /// Partially undoing a creation, or partially staging a deletion, leaves the
    /// file in place, so it has to be described as a plain modification.
    private static func header(of diff: FileDiff, partial: Bool, reverse: Bool) -> [Data] {
        let asModification = partial && ((diff.isNew && reverse) || (diff.isDeleted && !reverse))
        guard asModification else { return diff.header }
        func starts(_ line: Data, _ prefix: String) -> Bool { line.starts(with: prefix.utf8) }
        let oldLine = diff.header.first { starts($0, "--- ") } ?? Data()
        let newLine = diff.header.first { starts($0, "+++ ") } ?? Data()
        func swapPrefix(_ line: Data, from: String, to: String) -> Data {
            // `+++ b/x` → `--- a/x`, also when git quoted the path: `+++ "b/x"`.
            let quoted = starts(line, from + "\"")
            let head = quoted ? from + "\"" : from
            return Data((to.prefix(4) + (quoted ? "\"" : "") + to.dropFirst(4)).utf8) + line.dropFirst(head.utf8.count + 2)
        }
        let first = diff.header.prefix(1)
        if diff.isNew {
            return first + [swapPrefix(newLine, from: "+++ ", to: "--- a/"), newLine]
        }
        return first + [oldLine, swapPrefix(oldLine, from: "--- ", to: "+++ b/")]
    }
}

// MARK: - Conflicts

public struct ConflictBlock: Identifiable, Hashable, Sendable {
    public enum Choice: Hashable, Sendable {
        case unresolved, ours, theirs, both
        case custom([String])
    }
    public let id: Int
    public var ours: [String]
    public var theirs: [String]
    /// The common ancestor's lines, when git is set to write them (`merge.conflictStyle = diff3`).
    public var base: [String]?
    public var oursLabel: String
    public var theirsLabel: String
    public var choice: Choice = .unresolved
    /// The conflict exactly as it is in the file, so one left unresolved is written back unchanged.
    var original: [String] = []

    var resolved: [String] {
        switch choice {
        case .ours: ours
        case .theirs: theirs
        case .both: ours + theirs
        case .custom(let lines): lines
        case .unresolved: original
        }
    }
}

/// A file with conflict markers, split into plain text and conflict blocks.
public struct ConflictFile: Hashable, Sendable {
    public enum Segment: Hashable, Sendable {
        case text([String])
        case conflict(ConflictBlock)
    }
    public var segments: [Segment]

    public init(_ text: String) {
        enum State { case text, ours, base, theirs }
        var state = State.text
        var plain: [String] = [], result: [Segment] = []
        var block = ConflictBlock(id: 0, ours: [], theirs: [], oursLabel: "", theirsLabel: "")
        var nextID = 0
        // Split on scalars: "\r\n" is a single Character and would not match "\n".
        for sub in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(sub)
            let bare = line.hasSuffix("\r") ? String(line.unicodeScalars.dropLast()) : line
            if state != .text { block.original.append(line) }
            switch state {
            case .text where bare.hasPrefix("<<<<<<< "):
                if !plain.isEmpty { result.append(.text(plain)); plain = [] }
                block = ConflictBlock(id: nextID, ours: [], theirs: [], oursLabel: String(bare.dropFirst(8)), theirsLabel: "")
                block.original = [line]
                nextID += 1
                state = .ours
            case .ours where bare == "|||||||" || bare.hasPrefix("||||||| "):
                block.base = []
                state = .base
            case .ours where bare == "=======", .base where bare == "=======": state = .theirs
            case .theirs where bare.hasPrefix(">>>>>>> "):
                block.theirsLabel = String(bare.dropFirst(8))
                result.append(.conflict(block))
                state = .text
            case .text: plain.append(line)
            case .ours: block.ours.append(line)
            case .theirs: block.theirs.append(line)
            case .base: block.base?.append(line)
            }
        }
        if !plain.isEmpty { result.append(.text(plain)) }
        segments = result
    }

    public var conflicts: [ConflictBlock] {
        segments.compactMap { if case .conflict(let c) = $0 { c } else { nil } }
    }
    public var isResolved: Bool { conflicts.allSatisfy { $0.choice != .unresolved } }

    public mutating func choose(_ choice: ConflictBlock.Choice, for id: Int) {
        for i in segments.indices {
            if case .conflict(var c) = segments[i], c.id == id {
                c.choice = choice
                segments[i] = .conflict(c)
            }
        }
    }

    public var text: String {
        segments.flatMap { segment -> [String] in
            switch segment {
            case .text(let lines): lines
            case .conflict(let c): c.resolved
            }
        }.joined(separator: "\n")
    }
}
