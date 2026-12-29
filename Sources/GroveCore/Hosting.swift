import Foundation

// What GitHub and GitLab have in common. Field names follow GitHub's API.

public struct RemoteUser: Codable, Hashable, Sendable {
    public let login: String
    public let name: String?
    /// Empty when there's no picture.
    public let avatar_url: String
}

public struct RemoteRepo: Codable, Hashable, Sendable {
    public let id: Int
    public let full_name: String
    public let name: String
    public let description: String?
    public let `private`: Bool
    public let clone_url: String
    public let html_url: String
    public let default_branch: String?
}

/// A pull request on GitHub, or a merge request on GitLab.
public struct PullRequest: Codable, Identifiable, Hashable, Sendable {
    public struct Branch: Codable, Hashable, Sendable { public let ref: String; public let sha: String }
    public struct User: Codable, Hashable, Sendable { public let login: String }
    public let id: Int
    public let number: Int
    public let title: String
    public let html_url: String
    public let draft: Bool?
    public let user: User
    public let head: Branch
    public let base: Branch
}

public struct ServiceError: LocalizedError, Sendable {
    public let status: Int
    public let message: String
    public var errorDescription: String? { message }

    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
}

/// The server that turned git away because there's no working sign-in, going by git's own message.
public func serverNeedingSignIn(in message: String) -> String? {
    let pattern = #"(?:could not read (?:Username|Password) for|Authentication failed for) 'https?://(?:[^@/']*@)?([^/']+)"#
    guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
          let range = Range(match.range(at: 1), in: message) else { return nil }
    return String(message[range])
}

/// The project behind a repository's remote.
public enum HostedProject: Hashable, Sendable {
    case github(GitHubSlug)
    case gitlab(GitLabProject)

    /// Finds the first remote on GitHub or one of `servers`, looking at `origin` first.
    public init?(remotes: [Remote], servers: [GitLabServer]) {
        let ordered = remotes.filter { $0.name == "origin" } + remotes.filter { $0.name != "origin" }
        guard let found = ordered.lazy.compactMap({ Self(remoteURL: $0.url, servers: servers) }).first else { return nil }
        self = found
    }

    public init?(remoteURL: String, servers: [GitLabServer]) {
        if let slug = GitHubSlug(remoteURL: remoteURL) { self = .github(slug); return }
        // Two servers can share a host under different paths. The longer address is the closer match.
        for server in servers.sorted(by: { $0.url.count > $1.url.count }) {
            if let project = GitLabProject(remoteURL: remoteURL, on: server) { self = .gitlab(project); return }
        }
        return nil
    }

    public var service: String { if case .github = self { "GitHub" } else { "GitLab" } }
    /// What the service calls a request to merge a branch.
    public var request: String { if case .github = self { "Pull Request" } else { "Merge Request" } }
    /// Goes before a request's number.
    public var mark: String { if case .github = self { "#" } else { "!" } }
    public var webURL: URL {
        switch self {
        case .github(let slug): slug.webURL
        case .gitlab(let project): project.webURL
        }
    }
    public func page(forCommit sha: String) -> String {
        if case .github = self { webURL.absoluteString + "/commit/" + sha } else { webURL.absoluteString + "/-/commit/" + sha }
    }
}

/// Talks to the service an account belongs to.
public enum HostingAPI: Sendable {
    case github(GitHubAPI)
    case gitlab(GitLabAPI)

    public func user() async throws -> RemoteUser {
        switch self {
        case .github(let api): try await api.user()
        case .gitlab(let api): try await api.user()
        }
    }
    public func repositories() async throws -> [RemoteRepo] {
        switch self {
        case .github(let api): try await api.repositories()
        case .gitlab(let api): try await api.repositories()
        }
    }
    public func createRepository(name: String, description: String, isPrivate: Bool) async throws -> RemoteRepo {
        switch self {
        case .github(let api): try await api.createRepository(name: name, description: description, isPrivate: isPrivate)
        case .gitlab(let api): try await api.createRepository(name: name, description: description, isPrivate: isPrivate)
        }
    }

    public func pullRequests(_ project: HostedProject) async throws -> [PullRequest] {
        switch (self, project) {
        case (.github(let api), .github(let slug)): try await api.pullRequests(slug)
        case (.gitlab(let api), .gitlab(let project)): try await api.mergeRequests(project)
        default: []
        }
    }
    public func createPullRequest(_ project: HostedProject, title: String, body: String, head: String, base: String, draft: Bool) async throws -> PullRequest {
        switch (self, project) {
        case (.github(let api), .github(let slug)):
            try await api.createPullRequest(slug, title: title, body: body, head: head, base: base, draft: draft)
        case (.gitlab(let api), .gitlab(let project)):
            try await api.createMergeRequest(project, title: title, body: body, source: head, target: base, draft: draft)
        default: throw ServiceError(status: 0, message: "Sign in to \(project.service) first.")
        }
    }
    /// Author email → picture. GitLab would have to be asked about each address, so it has none.
    public func avatars(_ project: HostedProject) async throws -> [String: URL] {
        if case .github(let api) = self, case .github(let slug) = project { try await api.avatars(slug) } else { [:] }
    }
}
