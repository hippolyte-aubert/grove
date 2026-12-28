import Foundation
import Security

public struct GitHubUser: Codable, Hashable, Sendable {
    public let login: String
    public let name: String?
    public let avatar_url: String
}

public struct GitHubRepo: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let full_name: String
    public let name: String
    public let description: String?
    public let `private`: Bool
    public let clone_url: String
    public let html_url: String
    public let default_branch: String?
}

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

public struct GitHubError: LocalizedError, Sendable {
    public let status: Int
    public let message: String
    public var errorDescription: String? { message }

    public init(status: Int, message: String) {
        self.status = status
        self.message = message
    }
}

/// `owner/name` extracted from an HTTPS or SSH remote URL.
public struct GitHubSlug: Hashable, Sendable {
    public let owner: String
    public let name: String
    public var webURL: URL { URL(string: "https://github.com/\(owner)/\(name)")! }

    public init?(remoteURL: String) {
        var rest = remoteURL.trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("git@github.com:") {
            rest = String(rest.dropFirst("git@github.com:".count))
        } else if let parts = URLComponents(string: rest), parts.host?.lowercased() == "github.com",
                  ["https", "http", "ssh", "git"].contains(parts.scheme ?? "") {
            rest = parts.path
        } else { return nil }
        if rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let p = rest.split(separator: "/").map(String.init)
        guard p.count == 2, p.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) }) else { return nil }
        owner = p[0]
        name = p[1]
    }
}

public struct GitHubAPI: Sendable {
    let token: String
    let session: URLSession
    public init(token: String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    func request<T: Decodable>(_ method: String = "GET", _ path: String, query: [String: String] = [:],
                               body: [String: Any]? = nil) async throws -> T {
        var parts = URLComponents(string: "https://api.github.com" + path)!
        if !query.isEmpty { parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0, value: $1) } }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Grove", forHTTPHeaderField: "User-Agent")
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Self.error(status: status, data: data) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func error(status: Int, data: Data) -> GitHubError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        var message = json?["message"] as? String ?? "GitHub returned status \(status)."
        let details = (json?["errors"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        if !details.isEmpty { message += "\n" + details.joined(separator: "\n") }
        if status == 401 { message = "GitHub rejected the sign-in. Sign in again in Settings." }
        return GitHubError(status: status, message: message)
    }

    public func user() async throws -> GitHubUser { try await request("GET", "/user") }

    public func repositories() async throws -> [GitHubRepo] {
        var all: [GitHubRepo] = []
        for page in 1...5 {
            let batch: [GitHubRepo] = try await request("GET", "/user/repos",
                query: ["per_page": "100", "sort": "pushed", "page": "\(page)"])
            all += batch
            if batch.count < 100 { break }
        }
        return all
    }

    public func createRepository(name: String, description: String, isPrivate: Bool) async throws -> GitHubRepo {
        try await request("POST", "/user/repos", body: ["name": name, "description": description, "private": isPrivate])
    }

    public func pullRequests(_ slug: GitHubSlug) async throws -> [PullRequest] {
        try await request("GET", "/repos/\(slug.owner)/\(slug.name)/pulls", query: ["state": "open", "per_page": "50"])
    }

    public func createPullRequest(_ slug: GitHubSlug, title: String, body: String, head: String, base: String,
                                  draft: Bool) async throws -> PullRequest {
        try await request("POST", "/repos/\(slug.owner)/\(slug.name)/pulls",
                          body: ["title": title, "body": body, "head": head, "base": base, "draft": draft])
    }

    /// Author email → avatar for recent commits. Uses GitHub's own mapping, so no
    /// email address is ever sent to a third-party avatar service.
    public func avatars(_ slug: GitHubSlug) async throws -> [String: URL] {
        struct Entry: Decodable {
            struct Inner: Decodable { struct Person: Decodable { let email: String? }; let author: Person? }
            struct Account: Decodable { let avatar_url: String? }
            let commit: Inner
            let author: Account?
        }
        let entries: [Entry] = try await request("GET", "/repos/\(slug.owner)/\(slug.name)/commits", query: ["per_page": "100"])
        var result: [String: URL] = [:]
        for entry in entries {
            if let email = entry.commit.author?.email, let url = entry.author?.avatar_url.flatMap(URL.init(string:)) {
                result[email.lowercased()] = url
            }
        }
        return result
    }
}

// MARK: - Device flow

/// GitHub's OAuth device flow: the user types a short code on github.com, so the app
/// never sees a password and needs no client secret.
public struct GitHubDeviceFlow: Sendable {
    public struct Code: Decodable, Sendable {
        public let device_code: String
        public let user_code: String
        public let verification_uri: String
        public let expires_in: Int
        public let interval: Int
    }
    public static let scopes = "repo workflow read:org"

    let clientID: String
    let session: URLSession
    let sleep: @Sendable (Int) async throws -> Void

    public init(clientID: String, session: URLSession = .shared,
                sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.clientID = clientID
        self.session = session
        self.sleep = sleep
    }

    private func post(_ url: String, _ body: [String: String]) async throws -> Data {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw GitHubError(status: status, message: status == 404
                ? "GitHub doesn't recognise that client ID." : "GitHub returned status \(status).")
        }
        return data
    }

    public func start() async throws -> Code {
        let data = try await post("https://github.com/login/device/code", ["client_id": clientID, "scope": Self.scopes])
        if let code = try? JSONDecoder().decode(Code.self, from: data) { return code }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        throw GitHubError(status: 200, message: json?["error"] as? String == "device_flow_disabled"
            ? "Turn on “Enable Device Flow” in your OAuth app's settings on GitHub."
            : json?["error_description"] as? String ?? "GitHub didn't return a sign-in code.")
    }

    /// Polls until the user approves, declines, or the code expires.
    public func waitForToken(_ code: Code) async throws -> String {
        struct Reply: Decodable { let access_token: String?; let error: String?; let error_description: String?; let interval: Int? }
        var interval = max(code.interval, 1), waited = 0
        while waited < code.expires_in {
            try await sleep(interval)
            waited += interval
            let data = try await post("https://github.com/login/oauth/access_token", [
                "client_id": clientID, "device_code": code.device_code,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let token = reply.access_token { return token }
            switch reply.error {
            case "authorization_pending": continue
            case "slow_down": interval = reply.interval ?? interval + 5
            case "access_denied": throw GitHubError(status: 200, message: "Sign-in was cancelled on GitHub.")
            default: throw GitHubError(status: 200, message: reply.error_description ?? "The sign-in code expired. Try again.")
            }
        }
        throw GitHubError(status: 200, message: "The sign-in code expired. Try again.")
    }
}

// MARK: - GitHub CLI

public enum GitHubCLI {
    public static var path: String? { ProcessRunner.locate("gh") }

    /// The CLI's current token. It can be short-lived, so ask each time and never store it.
    public static func token(environment: [String: String] = [:]) async -> String? {
        guard let path, let result = try? await ProcessRunner.run(
            path, ["auth", "token", "--hostname", "github.com"], environment: environment),
              result.status == 0, !result.trimmed.isEmpty else { return nil }
        return result.trimmed
    }

    /// Browser sign-in through `gh`. Reports the one-time code; returns once GitHub approves.
    public static func login(environment: [String: String] = [:], onCode: @escaping @Sendable (String) -> Void) async throws {
        guard let path else { throw GitHubError(status: 0, message: "The GitHub CLI isn't installed.") }
        // `true` as browser: the app opens the page itself, once the code is on screen.
        var env = environment
        env["GH_BROWSER"] = "true"
        let result = try await ProcessRunner.run(
            path, ["auth", "login", "--hostname", "github.com", "--git-protocol", "https", "--web", "--skip-ssh-key"],
            environment: env) { chunk in
                if let code = Self.code(in: chunk) { onCode(code) }
            }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw GitHubError(status: Int(result.status), message: result.err.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func code(in text: String) -> String? {
        text.range(of: "[A-Z0-9]{4}-[A-Z0-9]{4}", options: .regularExpression).map { String(text[$0]) }
    }
}

// MARK: - Keychain

public enum Keychain {
    private static func query(_ service: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "github.com"]
    }

    public static func read(service: String) -> String? {
        var q = query(service)
        q[kSecReturnData] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func write(_ value: String, service: String) throws {
        SecItemDelete(query(service) as CFDictionary)
        var q = query(service)
        q[kSecValueData] = Data(value.utf8)
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            let text = SecCopyErrorMessageString(status, nil) as String? ?? "code \(status)"
            throw GitHubError(status: Int(status), message: "Couldn't save the token to your keychain: \(text)")
        }
    }

    public static func delete(service: String) { SecItemDelete(query(service) as CFDictionary) }
}
