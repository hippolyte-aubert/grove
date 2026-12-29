import CryptoKit
import Foundation

/// gitlab.com or a self-hosted GitLab, which may use its own port or live under a path.
public struct GitLabServer: Hashable, Codable, Identifiable, Sendable {
    /// `https://host[:port][/path]`, without a trailing slash.
    public let url: String
    public static let gitlabCom = GitLabServer("gitlab.com")!

    /// Accepts what people type or paste: `gitlab.example.com`, or the address of the start page.
    /// Only HTTPS, because tokens are sent there. Plain HTTP works for a server on this Mac.
    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty, host.unicodeScalars.allSatisfy(Self.hostCharacters.contains),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) else { return nil }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        guard path.unicodeScalars.allSatisfy(GitLabProject.pathCharacters.union(["/"]).contains), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        let port = parts.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        url = "\(scheme)://\(host)\(port)\(path)"
    }
    private static let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.")

    public var id: String { url }
    var components: URLComponents { URLComponents(string: url)! }
    public var host: String { components.host! }
    /// Scheme, host and port: what a git credential is limited to.
    public var origin: String { String(url.dropLast(components.path.count)) }
    /// How people refer to it: the address without `https://`.
    public var name: String { String(url[url.range(of: "://")!.upperBound...]) }
    public var isGitLabCom: Bool { self == .gitlabCom }

    public func page(_ path: String) -> URL { URL(string: url + path)! }

    /// Whether `link` is a page on this server.
    public func owns(_ link: URL) -> Bool {
        link.user == nil && owns(ignoringUser: link)
    }

    /// Remotes can carry a user name: `https://ada@gitlab.example.com/…`.
    public func owns(ignoringUser link: URL) -> Bool {
        let mine = components
        func port(_ port: Int?) -> Int { port ?? (mine.scheme == "http" ? 80 : 443) }
        return link.scheme?.lowercased() == mine.scheme && link.host?.lowercased() == mine.host && port(link.port) == port(mine.port)
    }

    /// The sign-in page git was told to use when a group's single sign-on session has ended.
    public func signOnPage(in message: String) -> URL? {
        guard let range = message.range(of: #"https?://[^\s"'<>]+/-/saml/sso[^\s"'<>]*"#, options: .regularExpression),
              let link = URL(string: message[range].trimmingCharacters(in: CharacterSet(charactersIn: ".,)"))), owns(link) else { return nil }
        return link
    }
}

/// A project on a GitLab server. Groups can be nested: `company/team/app`.
public struct GitLabProject: Hashable, Sendable {
    public let server: GitLabServer
    public let path: String
    static let pathCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
    public var webURL: URL { server.page("/" + path) }
    /// The project's path as one URL component, which is how the API names projects.
    var encodedPath: String { path.replacingOccurrences(of: "/", with: "%2F") }

    /// nil when the remote isn't on this server.
    public init?(remoteURL: String, on server: GitLabServer) {
        let remote = remoteURL.trimmingCharacters(in: .whitespaces)
        let mine = server.components
        var rest: String
        if let parts = URLComponents(string: remote), let scheme = parts.scheme?.lowercased(), remote.contains("://") {
            guard parts.host?.lowercased() == mine.host else { return nil }
            rest = parts.path
            switch scheme {
            case "https", "http":
                func port(_ p: URLComponents) -> Int { p.port ?? (p.scheme?.lowercased() == "http" ? 80 : 443) }
                guard scheme == mine.scheme, port(parts) == port(mine), rest.hasPrefix(mine.path + "/") else { return nil }
                rest = String(rest.dropFirst(mine.path.count))
            case "ssh", "git+ssh": break  // SSH has its own port, and never the web address's path
            default: return nil
            }
        } else if let colon = remote.firstIndex(of: ":"), !remote[..<colon].contains("/") {
            // git@host:group/project.git
            guard remote[..<colon].split(separator: "@").last.map({ $0.lowercased() }) == mine.host else { return nil }
            rest = String(remote[remote.index(after: colon)...])
        } else { return nil }
        while rest.hasPrefix("/") { rest.removeFirst() }
        while rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(4) }
        let names = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard names.count >= 2, names.allSatisfy({ name in
            !name.isEmpty && name != "." && name != ".." && name.unicodeScalars.allSatisfy(Self.pathCharacters.contains)
        }) else { return nil }
        self.server = server
        path = rest
    }
}

/// Sends requests to one server only. A redirect to anywhere else is refused, so a token can't follow it.
private final class SameServerOnly: NSObject, URLSessionTaskDelegate {
    let server: GitLabServer
    init(_ server: GitLabServer) { self.server = server }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        request.url.map { server.owns($0) } == true ? request : nil
    }
}

private func send(_ request: URLRequest, to server: GitLabServer, _ session: URLSession) async throws -> (Data, Int) {
    var request = request
    request.setValue("Grove", forHTTPHeaderField: "User-Agent")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await session.data(for: request, delegate: SameServerOnly(server))
    return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
}

private func notGitLab(_ server: GitLabServer, _ status: Int) -> ServiceError {
    ServiceError(status: status, message: "\(server.name) didn't answer like a GitLab server. Check the address. If your company's network needs a VPN, connect to it first.")
}

public struct GitLabAPI: Sendable {
    let server: GitLabServer
    let token: String
    let session: URLSession
    public init(server: GitLabServer, token: String, session: URLSession = .shared) {
        self.server = server
        self.token = token
        self.session = session
    }

    private func request<T: Decodable>(_ method: String = "GET", _ path: String, query: [String: String] = [:],
                                       body: [String: Any]? = nil) async throws -> T {
        var parts = server.components
        parts.percentEncodedPath += "/api/v4" + path
        if !query.isEmpty { parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0, value: $1) } }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        // Works for OAuth and personal access tokens alike.
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, status) = try await send(request, to: server, session)
        guard (200..<300).contains(status) else { throw Self.failure(status, data, server) }
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw notGitLab(server, status) }
    }

    static func failure(_ status: Int, _ data: Data, _ server: GitLabServer) -> ServiceError {
        if status == 401 { return ServiceError(status: 401, message: "Your sign-in to \(server.name) has ended. Sign in again in Settings.") }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (300..<500).contains(status) ? notGitLab(server, status) : ServiceError(status: status, message: "\(server.name) returned status \(status).")
        }
        if json["error"] as? String == "insufficient_scope" {
            return ServiceError(status: status, message: "This sign-in to \(server.name) isn't allowed to do that. It needs the api scope.")
        }
        // `message` is text, a list, or lists by field: {"title": ["is too long"]}.
        func text(_ value: Any?) -> String? {
            switch value {
            case let text as String: text
            case let list as [Any]: list.compactMap(text).joined(separator: "\n")
            case let fields as [String: Any]:
                fields.sorted { $0.key < $1.key }.compactMap { key, value in text(value).flatMap { $0.isEmpty ? nil : key == "base" ? $0 : "\(key) \($0)" } }.joined(separator: "\n")
            default: nil
            }
        }
        let message = text(json["message"]) ?? text(json["error_description"]) ?? text(json["error"]) ?? ""
        return ServiceError(status: status, message: message.isEmpty ? "\(server.name) returned status \(status)." : message)
    }

    private struct User: Decodable { let username: String; let name: String?; let avatar_url: String? }

    public func user() async throws -> RemoteUser {
        let user: User = try await request("GET", "/user")
        // GitLab points to gravatar.com for people without a picture. Only this server is asked for one.
        let avatar = user.avatar_url.flatMap(URL.init(string:)).flatMap { server.owns($0) ? $0.absoluteString : nil }
        return RemoteUser(login: user.username, name: user.name, avatar_url: avatar ?? "")
    }

    private struct Project: Decodable {
        let id: Int, path_with_namespace: String, path: String, description: String?, visibility: String?
        let http_url_to_repo: String, web_url: String, default_branch: String?
        var repo: RemoteRepo {
            RemoteRepo(id: id, full_name: path_with_namespace, name: path, description: description, private: visibility != "public",
                       clone_url: http_url_to_repo, html_url: web_url, default_branch: default_branch)
        }
    }

    public func repositories() async throws -> [RemoteRepo] {
        var all: [RemoteRepo] = []
        for page in 1...5 {
            let batch: [Project] = try await request("GET", "/projects",
                query: ["membership": "true", "simple": "true", "order_by": "last_activity_at", "per_page": "100", "page": "\(page)"])
            all += batch.map(\.repo)
            if batch.count < 100 { break }
        }
        return all
    }

    public func createRepository(name: String, description: String, isPrivate: Bool) async throws -> RemoteRepo {
        let project: Project = try await request("POST", "/projects",
            body: ["name": name, "path": name, "description": description, "visibility": isPrivate ? "private" : "public"])
        return project.repo
    }

    private struct MergeRequest: Decodable {
        struct Author: Decodable { let username: String }
        let id: Int, iid: Int, title: String, web_url: String, draft: Bool?, sha: String?
        let source_branch: String, target_branch: String, author: Author?
        var request: PullRequest {
            PullRequest(id: id, number: iid, title: title, html_url: web_url, draft: draft, user: .init(login: author?.username ?? "a deleted user"),
                        head: .init(ref: source_branch, sha: sha ?? ""), base: .init(ref: target_branch, sha: ""))
        }
    }

    public func mergeRequests(_ project: GitLabProject) async throws -> [PullRequest] {
        let list: [MergeRequest] = try await request("GET", "/projects/\(project.encodedPath)/merge_requests", query: ["state": "opened", "per_page": "50"])
        return list.map(\.request)
    }

    public func createMergeRequest(_ project: GitLabProject, title: String, body: String, source: String, target: String,
                                   draft: Bool) async throws -> PullRequest {
        // GitLab has no draft field here: the title marks a draft.
        let title = draft && !title.lowercased().hasPrefix("draft:") ? "Draft: " + title : title
        let created: MergeRequest = try await request("POST", "/projects/\(project.encodedPath)/merge_requests",
            body: ["title": title, "description": body, "source_branch": source, "target_branch": target])
        return created.request
    }
}

// MARK: - Browser sign-in

/// OAuth with PKCE, as GitLab recommends for apps. People sign in on their own GitLab page, so single
/// sign-on works whatever the company uses, and Grove never sees a password or needs a secret.
public struct GitLabSignIn: Sendable {
    public struct Tokens: Codable, Equatable, Sendable {
        public var access: String
        /// Swapped for new tokens when `access` ends. Each one works once.
        public var refresh: String?
        public var expires: Date?
        public init(access: String, refresh: String? = nil, expires: Date? = nil) {
            self.access = access
            self.refresh = refresh
            self.expires = expires
        }
        /// Ends soon enough that a long push could outlast it.
        public func isEnding(at now: Date = Date()) -> Bool { expires.map { $0.timeIntervalSince(now) < 300 } ?? false }
    }
    /// One attempt. The answer must carry the same `state`, and only `verifier` can turn it into a token.
    public struct Attempt: Sendable {
        let state: String, verifier: String
        public let page: URL
    }

    public static let callbackScheme = "app.grove"
    /// What the application registered on the server must list as its redirect URI.
    public static let redirectURI = "app.grove://gitlab"
    public static let scopes = ["api", "write_repository"]

    let server: GitLabServer
    let clientID: String
    let session: URLSession
    public init(server: GitLabServer, clientID: String, session: URLSession = .shared) {
        self.server = server
        self.clientID = clientID
        self.session = session
    }

    /// `groupID` sends people through a gitlab.com group's own single sign-on first.
    public func begin(groupID: String = "") -> Attempt {
        func random() -> String { Self.base64URL(Data((0..<48).map { _ in UInt8.random(in: .min ... .max) })) }
        return begin(groupID: groupID, state: random(), verifier: random())
    }

    func begin(groupID: String, state: String, verifier: String) -> Attempt {
        var fields = [("client_id", clientID), ("redirect_uri", Self.redirectURI), ("response_type", "code"), ("state", state),
                      ("scope", Self.scopes.joined(separator: " ")), ("code_challenge", Self.challenge(verifier)), ("code_challenge_method", "S256")]
        if !groupID.isEmpty { fields.append(("root_namespace_id", groupID)) }
        return Attempt(state: state, verifier: verifier, page: server.page("/oauth/authorize?" + Self.form(fields)))
    }

    static func challenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func form(_ fields: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return fields.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: plain)!)" }.joined(separator: "&")
    }

    /// Turns the address the browser came back with into tokens.
    public func finish(_ attempt: Attempt, callback: URL) async throws -> Tokens {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard callback.scheme?.lowercased() == Self.callbackScheme, value("state") == attempt.state else {
            throw ServiceError(status: 0, message: "That answer didn't belong to this sign-in. Try again.")
        }
        guard let code = value("code") else {
            throw ServiceError(status: 0, message: value("error") == "access_denied" ? "Sign-in was cancelled on \(server.name)."
                : value("error_description")?.replacingOccurrences(of: "+", with: " ") ?? "\(server.name) didn't finish the sign-in.")
        }
        return try await tokens([("grant_type", "authorization_code"), ("code", code), ("code_verifier", attempt.verifier)])
    }

    /// New tokens for ones that are ending. The old ones stop working. Throws status 401 when only
    /// signing in again helps.
    public func refresh(_ refresh: String) async throws -> Tokens {
        try await tokens([("grant_type", "refresh_token"), ("refresh_token", refresh)])
    }

    private func tokens(_ fields: [(String, String)]) async throws -> Tokens {
        struct Reply: Decodable { let access_token: String; let refresh_token: String?; let expires_in: Double? }
        struct Problem: Decodable { let error: String; let error_description: String? }
        var request = URLRequest(url: server.page("/oauth/token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form([("client_id", clientID), ("redirect_uri", Self.redirectURI)] + fields).utf8)
        let (data, status) = try await send(request, to: server, session)
        if status == 200, let reply = try? JSONDecoder().decode(Reply.self, from: data) {
            return Tokens(access: reply.access_token, refresh: reply.refresh_token, expires: reply.expires_in.map { Date(timeIntervalSinceNow: $0) })
        }
        guard let problem = try? JSONDecoder().decode(Problem.self, from: data) else {
            throw status >= 500 ? ServiceError(status: status, message: "\(server.name) returned status \(status).") : notGitLab(server, status)
        }
        switch problem.error {
        case "invalid_grant": throw ServiceError(status: 401, message: "Your sign-in to \(server.name) has ended. Sign in again in Settings.")
        case "invalid_client": throw ServiceError(status: 401, message: "\(server.name) didn't accept the application ID. Check it, and make sure “Confidential” is off for that application.")
        default: throw ServiceError(status: status, message: problem.error_description ?? problem.error)
        }
    }
}
