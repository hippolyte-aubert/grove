import Foundation

/// What an interactive rebase will do to a run of commits. Nothing happens until
/// it's passed to `GitRepository.rebase(_:)`.
public struct RebasePlan: Hashable, Sendable {
    public enum Action: String, CaseIterable, Sendable {
        case keep
        /// Combine with the older commit before it, adding this message to its message.
        case squash
        /// Combine with the older commit before it, without this message.
        case fixup
        case drop

        var combines: Bool { self == .squash || self == .fixup }
    }

    public struct Step: Identifiable, Hashable, Sendable {
        public let commit: Commit
        /// The commit's full original message.
        public let message: String
        public let isPushed: Bool
        public fileprivate(set) var action = Action.keep
        fileprivate var edited: String?
        public var id: String { commit.sha }
    }

    /// Local branch being rebased, or nil for a detached HEAD.
    public let branch: Ref?
    /// Where the branch was when the plan was made.
    public let tip: String
    /// The commit the result is built on. nil rewrites history from its first commit.
    public let base: String?
    /// Name of the branch being moved onto, when that isn't where the commits already are.
    public let onto: String?
    /// Oldest first.
    public private(set) var steps: [Step]
    private let original: [String]

    init(branch: Ref?, tip: String, base: String?, onto: String?, steps: [Step]) {
        self.branch = branch
        self.tip = tip
        self.base = base
        self.onto = onto
        self.steps = steps
        original = steps.map(\.id)
    }

    // MARK: Reading the plan

    /// The commit that `id` ends up in: itself, or the one it's combined with.
    public func destination(of id: String) -> Step? {
        guard let index = steps.firstIndex(where: { $0.id == id }) else { return nil }
        switch steps[index].action {
        case .keep: return steps[index]
        case .drop: return nil
        case .squash, .fixup: return steps[..<index].last { $0.action == .keep }
        }
    }

    /// Commits combined into `id`, oldest first.
    private func combined(into id: String) -> [Step] {
        steps.filter { $0.action.combines && destination(of: $0.id)?.id == id }
    }

    /// The message a kept commit will have.
    public func message(for id: String) -> String {
        guard let step = steps.first(where: { $0.id == id }) else { return "" }
        return step.edited ?? ([step] + combined(into: id).filter { $0.action == .squash }).map(\.message).joined(separator: "\n\n")
    }

    public func isReworded(_ id: String) -> Bool { steps.first { $0.id == id }?.edited != nil }
    public var resultCount: Int { steps.filter { $0.action == .keep }.count }

    /// Why the plan can't run, or nil when it can.
    public var problem: String? {
        guard resultCount > 0 else { return "Keep at least one commit." }
        if let step = steps.first(where: { $0.action.combines && destination(of: $0.id) == nil }) {
            return "“\(step.commit.subject)” has no older commit to combine with."
        }
        if let step = steps.first(where: { $0.action == .keep && Self.clean(message(for: $0.id)).isEmpty }) {
            return "“\(step.commit.subject)” needs a message."
        }
        return nil
    }

    /// Commits that get a new identity. Older ones before the first change stay exactly as they are.
    public var rewritten: ArraySlice<Step> {
        guard onto == nil else { return steps[...] }
        let first = steps.indices.first { index in
            let step = steps[index]
            return step.id != original[index] || step.action != .keep || message(for: step.id) != step.message || !combined(into: step.id).isEmpty
        }
        return steps[(first ?? steps.endIndex)...]
    }
    public var isChanged: Bool { !rewritten.isEmpty }

    // MARK: Changing the plan

    public mutating func set(_ action: Action, for ids: Set<String>) {
        change { steps in
            for index in steps.indices where ids.contains(steps[index].id) {
                steps[index].action = action
                if action != .keep { steps[index].edited = nil }
            }
        }
    }

    public mutating func setMessage(_ text: String, for id: String) {
        guard let index = steps.firstIndex(where: { $0.id == id }), steps[index].action == .keep, text != message(for: id) else { return }
        steps[index].edited = nil
        if message(for: id) != text { steps[index].edited = text }
    }

    /// Puts the commits in this order, oldest first.
    public mutating func reorder(_ ids: [String]) {
        let byID = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0) })
        let ordered = ids.compactMap { byID[$0] }
        guard Set(ids).count == steps.count, ordered.count == steps.count else { return }
        change { $0 = ordered }
    }

    public mutating func reset() {
        let byID = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0) })
        steps = original.compactMap { byID[$0] }.map { Step(commit: $0.commit, message: $0.message, isPushed: $0.isPushed) }
    }

    /// When a commit joins one whose message was already edited, its message is added instead of getting lost.
    private mutating func change(_ body: (inout [Step]) -> Void) {
        let before = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, $0.action == .squash ? destination(of: $0.id)?.id : nil) })
        body(&steps)
        for step in steps where step.action == .squash {
            guard let target = destination(of: step.id), before[step.id] != target.id,
                  let index = steps.firstIndex(where: { $0.id == target.id }), let edited = steps[index].edited else { continue }
            steps[index].edited = Self.clean(edited) + "\n\n" + step.message
        }
    }

    // MARK: Handing the plan to git

    private static func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// git's to-do list, and the messages to use, by the commit git is on when it asks for one.
    var script: (todo: String, messages: [String: String]) {
        var lines: [String] = [], messages: [String: String] = [:]
        for step in steps where step.action == .keep {
            let text = message(for: step.id), others = combined(into: step.id)
            if let last = others.last {
                lines.append("pick \(step.id)")
                lines += others.dropLast().map { "fixup \($0.id)" }
                // git asks for the message once, at the last squash.
                lines.append("\(text == step.message ? "fixup" : "squash") \(last.id)")
                if text != step.message { messages[last.id] = Self.clean(text) + "\n" }
            } else if text != step.message {
                lines.append("reword \(step.id)")
                messages[step.id] = Self.clean(text) + "\n"
            } else { lines.append("pick \(step.id)") }
        }
        // Named explicitly: git can be set to complain about commits that just disappear.
        lines += steps.filter { $0.action == .drop }.map { "drop \($0.id)" }
        return (lines.joined(separator: "\n") + "\n", messages)
    }
}

extension GitRepository {
    private static let rebaseLimit = 500

    /// Plans a rebase of the current branch, from `sha` up to its latest commit, without moving it.
    public func rebasePlan(from sha: String) async throws -> RebasePlan {
        let status = try await status()
        guard let tip = status.headSha else { throw Self.rebaseError("There are no commits yet.") }
        let parent = try await read(["rev-parse", "--verify", "--quiet", "\(sha)^1"], accept: [0, 1])
        let base = parent.status == 0 ? parent.trimmed : nil
        guard try await read(["merge-base", "--is-ancestor", sha, tip], accept: [0, 1]).status == 0 else {
            throw Self.rebaseError("That commit isn't part of \(status.branch ?? "the current history").")
        }
        let steps = try await rebaseSteps(base.map { ["\($0)..\(tip)"] } ?? [tip], tip: tip)
        return RebasePlan(branch: try await refs().first(where: \.isHead), tip: tip, base: base, onto: nil, steps: steps)
    }

    /// Plans moving `branch` onto `target`, with the commits `target` doesn't have yet.
    public func rebasePlan(_ branch: Ref, onto target: Ref) async throws -> RebasePlan {
        let steps = try await rebaseSteps(["--right-only", "--cherry-pick", "\(target.sha)...\(branch.sha)"], tip: branch.sha)
        guard !steps.isEmpty else { throw Self.rebaseError("\(target.name) already has every commit from \(branch.name).") }
        let inPlace = try await read(["merge-base", "--is-ancestor", target.sha, branch.sha], accept: [0, 1]).status == 0
        return RebasePlan(branch: branch, tip: branch.sha, base: target.sha, onto: inPlace ? nil : target.name, steps: steps)
    }

    private func rebaseSteps(_ range: [String], tip: String) async throws -> [RebasePlan.Step] {
        func log(_ format: String) async throws -> Data {
            try await read(["log", "--topo-order", "-n", "\(Self.rebaseLimit + 1)", "--format=\(format)"] + range + ["--"]).stdout
        }
        let commits = Parsers.log(try await log(Parsers.logFormat))
        guard commits.count <= Self.rebaseLimit else {
            throw Self.rebaseError("That's more than \(Self.rebaseLimit) commits. Start from a more recent one.")
        }
        if let merge = commits.first(where: \.isMerge) {
            throw Self.rebaseError("These commits include a merge, “\(merge.subject)”, which an interactive rebase would flatten. Start from a commit after it.")
        }
        var messages: [String: String] = [:]
        for entry in Parsers.fields(try await log("%x00%H%n%B")) {
            let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            messages[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let local = Set(try await read(["rev-list", "-n", "\(Self.rebaseLimit + 1)", tip, "--not", "--remotes"]).out.split(separator: "\n").map(String.init))
        return commits.reversed().map { .init(commit: $0, message: messages[$0.sha] ?? $0.subject, isPushed: !local.contains($0.sha)) }
    }

    private static func rebaseError(_ message: String) -> CommandError { CommandError(command: "git rebase", status: 1, message: message) }

    /// Answers git's requests for a message. The new messages are kept in git's own folder for the
    /// rebase, so they outlast a conflict, or Grove quitting, and git deletes them when it's done.
    /// They're looked up by commit, so skipping a commit never gives its message to another.
    private static let messageEditor = """
        f() { d="$(git rev-parse --absolute-git-dir)/rebase-merge"; \
        c="$(tail -n 1 "$d/done" | cut -d ' ' -f 2)"; \
        m="$d/grove-messages/$(git rev-parse --verify --quiet "$c")"; \
        if [ -f "$m" ]; then cat "$m" > "$1"; fi; }; f
        """
    /// Lines starting with # are part of a message, like “#42 Fix login”, not comments.
    private static let messageOptions = ["-c", "core.commentChar=\u{1}"]

    /// Runs the plan. Uncommitted changes are set aside and put back at the end.
    /// Throws when git stops at a conflict, leaving the rebase in progress.
    /// - Returns: false when the uncommitted changes conflicted and are still in the stash.
    @discardableResult
    public func rebase(_ plan: RebasePlan) async throws -> Bool {
        if let problem = plan.problem { throw Self.rebaseError(problem) }
        let now = try await resolveCommit(plan.branch?.fullName ?? "HEAD")
        guard now == plan.tip else { throw Self.rebaseError("The branch changed since the rebase was opened. Nothing was changed; open it again.") }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grove-rebase-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let messages = folder.appendingPathComponent("messages")
        try FileManager.default.createDirectory(at: messages, withIntermediateDirectories: true)
        let script = plan.script
        try Data(script.todo.utf8).write(to: folder.appendingPathComponent("todo"))
        for (sha, text) in script.messages { try Data(text.utf8).write(to: messages.appendingPathComponent(sha)) }

        // The other options switch off personal settings that would change what the plan does.
        // --empty=keep: a commit that ends up empty has to stay, or its message would go to the one before it.
        let result = try await Self.git(
            Self.messageOptions + ["rebase", "--interactive", "--autostash", "--no-autosquash", "--no-update-refs", "--no-rebase-merges", "--empty=keep"]
                + (plan.base.map { ["--onto", $0, $0] } ?? ["--root"]) + (plan.branch.map { $0.isHead ? [] : [$0.name] } ?? []),
            in: root, environment: [
                "GROVE_REBASE": folder.path, "GIT_EDITOR": Self.messageEditor,
                "GIT_SEQUENCE_EDITOR": #"f() { cp "$GROVE_REBASE/todo" "$1" && cp -R "$GROVE_REBASE/messages" "$(dirname "$1")/grove-messages"; }; f"#,
            ])
        return Self.changesWereRestored(result)
    }

    private static func changesWereRestored(_ result: CommandResult) -> Bool {
        !(result.err + result.out).contains("autostash resulted in conflicts")
    }

    /// `--continue`, `--skip` or `--abort`. Finishes one of Grove's interactive rebases with the planned messages.
    func resume(_ operation: OngoingOperation, _ step: String) async throws -> Bool {
        let planned = try await gitDirectory().appendingPathComponent("rebase-merge/grove-messages")
        let ours = operation == .rebase && FileManager.default.fileExists(atPath: planned.path)
        return Self.changesWereRestored(try await Self.git(
            (ours ? Self.messageOptions : []) + [operation.rawValue, step], in: root,
            environment: ours ? ["GIT_EDITOR": Self.messageEditor] : [:]))
    }

    /// Puts the current branch back where it was before a rebase. Refuses if that would overwrite uncommitted changes.
    public func undoRebase(to sha: String) async throws { try await run("reset", "--keep", sha) }
}
