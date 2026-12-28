import Foundation

public struct Commit: Identifiable, Hashable, Sendable {
    public let sha: String
    public var parents: [String]
    public let author: String
    public let email: String
    public let date: Date
    public let subject: String
    public var stash: String?

    public var id: String { sha }
    public var shortSha: String { String(sha.prefix(7)) }
    public var isMerge: Bool { parents.count > 1 }

    public init(sha: String, parents: [String], author: String = "", email: String = "",
                date: Date = .distantPast, subject: String = "", stash: String? = nil) {
        self.sha = sha
        self.parents = parents
        self.author = author
        self.email = email
        self.date = date
        self.subject = subject
        self.stash = stash
    }
}

public struct Ref: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable { case local, remote, tag }
    public let fullName: String
    public let kind: Kind
    /// Commit the ref resolves to (annotated tags are peeled).
    public let sha: String
    public let isHead: Bool
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let upstreamGone: Bool

    public var id: String { fullName }

    /// `main`, `origin/main` or `v1.0`.
    public var name: String {
        switch kind {
        case .local: String(fullName.dropFirst("refs/heads/".count))
        case .remote: String(fullName.dropFirst("refs/remotes/".count))
        case .tag: String(fullName.dropFirst("refs/tags/".count))
        }
    }

    /// The local branch a remote one is checked out as: `origin/main` → `main`.
    public var localName: String {
        kind == .remote ? name.split(separator: "/", maxSplits: 1).last.map(String.init) ?? name : name
    }

    /// `refs/remotes/origin/main` → `origin/main`.
    public var upstreamName: String? {
        upstream.map { $0.hasPrefix("refs/remotes/") ? String($0.dropFirst("refs/remotes/".count)) : $0 }
    }
}

public struct Remote: Identifiable, Hashable, Sendable {
    public let name: String
    public let url: String
    public var id: String { name }
}

public struct Stash: Identifiable, Hashable, Sendable {
    public let selector: String
    public let sha: String
    public let message: String
    /// The index and untracked-files commits git stores behind a stash.
    public let internalParents: [String]
    public var id: String { sha }
}

public enum ChangeKind: String, Sendable {
    case added = "A", modified = "M", deleted = "D", renamed = "R", copied = "C"
    case typeChanged = "T", untracked = "?", conflicted = "U"
}

public struct FileChange: Identifiable, Hashable, Sendable {
    public let path: String
    public let oldPath: String?
    public let kind: ChangeKind
    public var additions: Int?
    public var deletions: Int?
    public var id: String { path }

    public init(path: String, oldPath: String? = nil, kind: ChangeKind, additions: Int? = nil, deletions: Int? = nil) {
        self.path = path
        self.oldPath = oldPath
        self.kind = kind
        self.additions = additions
        self.deletions = deletions
    }
}

public struct WorkingStatus: Equatable, Sendable {
    public var branch: String?
    public var headSha: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var staged: [FileChange] = []
    public var unstaged: [FileChange] = []
    public var conflicted: [FileChange] = []
    public init() {}

    public var isClean: Bool { staged.isEmpty && unstaged.isEmpty && conflicted.isEmpty }
    public var changedFileCount: Int {
        Set((staged + unstaged + conflicted).map(\.path)).count
    }
}

public enum OngoingOperation: String, Sendable {
    case merge, rebase, cherryPick = "cherry-pick", revert

    public var title: String {
        switch self {
        case .merge: "Merge in progress"
        case .rebase: "Rebase in progress"
        case .cherryPick: "Cherry-pick in progress"
        case .revert: "Revert in progress"
        }
    }
}

public struct CommitDetail: Sendable {
    public let sha: String
    public let message: String
    public let author: String
    public let email: String
    public let authorDate: Date
    public let committer: String
    public let commitDate: Date
    public let parents: [String]
    public let files: [FileChange]
}

public struct BlameLine: Identifiable, Sendable {
    public let number: Int
    public let sha: String
    public let author: String
    public let date: Date
    public let summary: String
    public let text: String
    public var id: Int { number }
    public var isUncommitted: Bool { sha.allSatisfy { $0 == "0" } }
}

public enum ResetMode: String, CaseIterable, Sendable { case soft, mixed, hard }
public enum PullMode: String, CaseIterable, Sendable { case fastForward, merge, rebase }
