import Foundation
@testable import GroveCore

/// A throwaway repository, isolated from the developer's own git config.
final class Sandbox: @unchecked Sendable {
    let base: URL
    let repo: GitRepository

    init() async throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("grove-\(UUID().uuidString)")
        let root = base.appendingPathComponent("work")
        repo = try await GitRepository.initialize(at: root)
        try await Self.configure(repo)
    }
    deinit { try? FileManager.default.removeItem(at: base) }

    static func configure(_ repo: GitRepository) async throws {
        for (k, v) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                       "core.hooksPath": "/dev/null", "core.autocrlf": "false"] {
            try await repo.run("config", k, v)
        }
        try await repo.run("symbolic-ref", "HEAD", "refs/heads/main")
    }

    func write(_ path: String, _ text: String) throws {
        let url = repo.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ path: String) throws -> String {
        String(decoding: try Data(contentsOf: repo.root.appendingPathComponent(path)), as: UTF8.self)
    }
    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: repo.root.appendingPathComponent(path).path)
    }
    @discardableResult
    func commit(_ path: String, _ text: String, _ message: String) async throws -> String {
        try write(path, text)
        try await repo.stageAll()
        try await repo.commit(message: message)
        return try await head()
    }
    func head() async throws -> String { try await repo.run("rev-parse", "HEAD").trimmed }
    func ref(_ name: String) async throws -> Ref {
        guard let ref = try await repo.refs().first(where: { $0.name == name }) else {
            throw CommandError(command: "ref", status: 1, message: "no ref \(name)")
        }
        return ref
    }
    func indexed(_ path: String) async throws -> String { try await repo.run("show", ":\(path)").out }
}
