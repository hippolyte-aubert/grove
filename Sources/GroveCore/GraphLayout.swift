import Foundation

/// A vertical line in a given lane of the graph.
public struct GraphLane: Hashable, Sendable {
    public let column: Int
    public let dashed: Bool
    public init(column: Int, dashed: Bool = false) {
        self.column = column
        self.dashed = dashed
    }
}

/// Everything needed to draw one row, independent of its neighbours.
public struct GraphRow: Hashable, Sendable {
    /// Lane holding this row's node.
    public var column: Int
    /// Lanes that pass straight through, top to bottom.
    public var through: [GraphLane] = []
    /// Lanes arriving from above that end at the node.
    public var into: [GraphLane] = []
    /// Lanes leaving the node towards the row below.
    public var out: [GraphLane] = []

    public var maxColumn: Int {
        max(column, (through + into + out).map(\.column).max() ?? 0)
    }
}

public enum History {
    /// Whether `ancestor` is reachable from `sha`. Commits must be ordered children-before-parents,
    /// so one pass is enough. Commits beyond the loaded history count as unreachable.
    public static func contains(_ ancestor: String, in sha: String, commits: [Commit]) -> Bool {
        var wanted: Set<String> = [sha]
        for commit in commits where wanted.contains(commit.sha) {
            if commit.sha == ancestor { return true }
            wanted.formUnion(commit.parents)
        }
        return false
    }
}

/// Assigns commits to lanes. Commits must be ordered children-before-parents.
///
/// A lane holds the sha it is waiting for. Lanes never shift sideways, so every
/// branch is a straight vertical line that only bends at the row where it forks
/// or merges. Freed lanes are reused to keep the graph narrow.
public enum GraphLayout {
    private struct Slot { var sha: String; var dashed: Bool }

    /// - Parameter workingCopies: one entry per folder with uncommitted changes, holding the commit
    ///   it has checked out. Each gets a row above the commits, joined to that commit by a dashed line.
    public static func rows(for commits: [Commit], workingCopies: [String?] = []) -> [GraphRow] {
        var lanes: [Slot?] = []
        /// sha → lanes waiting for it, so lookups don't scan every lane.
        var waiting: [String: [Int]] = [:]
        var rows: [GraphRow] = []
        rows.reserveCapacity(commits.count + workingCopies.count)

        func firstFree(after minimum: Int = 0) -> Int {
            if minimum < lanes.count, let free = lanes[minimum...].firstIndex(where: { $0 == nil }) { return free }
            lanes.append(nil)
            return lanes.count - 1
        }
        func occupy(_ column: Int, _ sha: String, dashed: Bool = false) {
            lanes[column] = Slot(sha: sha, dashed: dashed)
            waiting[sha, default: []].append(column)
        }

        for parent in workingCopies {
            var row = GraphRow(column: lanes.count)
            row.through = lanes.indices.map { GraphLane(column: $0, dashed: true) }
            if let parent {
                occupy(firstFree(), parent, dashed: true)
                row.out = [GraphLane(column: row.column, dashed: true)]
            }
            rows.append(row)
        }

        for commit in commits {
            let arriving = (waiting.removeValue(forKey: commit.sha) ?? []).sorted()
            let column = arriving.first ?? firstFree()
            var row = GraphRow(column: column)
            row.into = arriving.map { GraphLane(column: $0, dashed: lanes[$0]?.dashed ?? false) }
            for lane in arriving { lanes[lane] = nil }
            for (index, slot) in lanes.enumerated() {
                if let slot { row.through.append(GraphLane(column: index, dashed: slot.dashed)) }
            }

            for (index, parent) in commit.parents.enumerated() {
                if index == 0 {
                    // The first parent always continues this commit's own lane.
                    occupy(column, parent, dashed: commit.stash != nil)
                    row.out.append(GraphLane(column: column, dashed: commit.stash != nil))
                } else if let existing = waiting[parent]?.first(where: { $0 != column }) {
                    // Already on its way down in another lane: join it.
                    row.out.append(GraphLane(column: existing))
                } else if waiting[parent] == nil {
                    let lane = firstFree(after: column + 1)
                    occupy(lane, parent)
                    row.out.append(GraphLane(column: lane))
                }
            }
            while let last = lanes.last, last == nil { lanes.removeLast() }
            rows.append(row)
        }
        return rows
    }
}
