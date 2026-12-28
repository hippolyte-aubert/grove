import Foundation
import Testing
@testable import GroveCore

private func c(_ sha: String, _ parents: String...) -> Commit { Commit(sha: sha, parents: parents) }
private func columns(_ lanes: [GraphLane]) -> Set<Int> { Set(lanes.map(\.column)) }

@Suite struct GraphTests {
    @Test func linearHistoryStaysInOneLane() {
        let rows = GraphLayout.rows(for: [c("3", "2"), c("2", "1"), c("1")])
        #expect(rows.map(\.column) == [0, 0, 0])
        #expect(rows[0].into.isEmpty && columns(rows[0].out) == [0])
        #expect(rows[2].out.isEmpty && columns(rows[2].into) == [0])
    }

    @Test func mergeOpensAndClosesALane() {
        let rows = GraphLayout.rows(for: [c("m", "a", "b"), c("a", "r"), c("b", "r"), c("r")])
        #expect(rows.map(\.column) == [0, 0, 1, 0])
        #expect(columns(rows[0].out) == [0, 1])
        #expect(columns(rows[3].into) == [0, 1])
    }

    @Test func workingCopyIsJoinedToHead() {
        // HEAD is behind another branch, so that branch must not take HEAD's lane.
        let rows = GraphLayout.rows(for: [c("new", "head"), c("head")], workingCopies: ["head"])
        #expect(rows.count == 3)
        #expect(rows[0].out == [GraphLane(column: 0, dashed: true)])
        #expect(rows[1].column == 1)
        #expect(rows[2].column == 0 && columns(rows[2].into) == [0, 1])
    }

    @Test func everyDirtyFolderGetsItsOwnRow() {
        let rows = GraphLayout.rows(for: [c("a", "r"), c("b", "r"), c("r")], workingCopies: ["r", nil, "b"])
        #expect(rows.count == 6)
        #expect(rows.prefix(3).map(\.column) == [0, 1, 1])
        #expect(rows[1].out.isEmpty)  // no commits there yet, so nothing to join
        #expect(rows[2].through == [GraphLane(column: 0, dashed: true)])
        #expect(rows[4].column == 1 && rows[4].into == [GraphLane(column: 1, dashed: true)])
    }

    /// Every line leaving the bottom of a row must arrive at the top of the next one.
    @Test func linesAreContinuousInRandomHistories() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<150 {
            let n = 60
            let commits = (0..<n).map { i -> Commit in
                let count = i == n - 1 ? 0 : Int.random(in: 1...3, using: &generator)
                let parents = Set((0..<count).map { _ in Int.random(in: (i + 1)...min(n - 1, i + 8), using: &generator) })
                return Commit(sha: "\(i)", parents: parents.map(String.init))
            }
            let rows = GraphLayout.rows(for: commits, workingCopies: ["3", "7", "3"])
            for (above, below) in zip(rows, rows.dropFirst()) {
                #expect(columns(above.through + above.out) == columns(below.through + below.into))
                #expect(!columns(below.through).contains(below.column))
            }
            #expect(rows.last!.out.isEmpty)
        }
    }

    @Test func largeHistoryIsFast() {
        let commits = (0..<50_000).map { i in
            Commit(sha: "\(i)", parents: i % 7 == 0 ? ["\(i + 1)", "\(i + 5)"] : ["\(i + 1)"])
        }
        let start = Date()
        #expect(GraphLayout.rows(for: commits).count == 50_000)
        #expect(Date().timeIntervalSince(start) < 5)
    }
}
