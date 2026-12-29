import AppKit
import Combine
import GroveCore

/// A service people can be signed in to.
enum Host: Hashable, Identifiable {
    case github
    case gitlab(GitLabServer)
    var id: Self { self }
    var name: String {
        switch self {
        case .github: "GitHub"
        case .gitlab(let server): server.isGitLabCom ? "GitLab.com" : server.name
        }
    }
}

@MainActor
final class AccountModel: ObservableObject {
    enum Method: String { case none, cli, token }
    enum Phase: Equatable {
        case idle, working
        case waiting(code: String, url: URL)
    }

    @Published private(set) var user: RemoteUser?
    @Published private(set) var phase = Phase.idle
    @Published var error: String?
    @Published private(set) var repositories: [Host: [RemoteRepo]] = [:]
    @Published private(set) var loadingRepositories = false
    let gitlab = GitLabAccounts()
    private var gitlabChanges: AnyCancellable?

    static let service = "app.grove.github"
    private let defaults = UserDefaults.standard
    private var cachedCLIToken: (value: String, date: Date)?
    private var signInTask: Task<Void, Never>?

    init() { gitlabChanges = gitlab.objectWillChange.sink { [weak self] in self?.objectWillChange.send() } }

    /// Where the user is signed in, GitHub first.
    var hosts: [Host] { (user == nil ? [] : [.github]) + gitlab.accounts.filter { !$0.ended }.map { .gitlab($0.server) } }
    func user(on host: Host) -> RemoteUser? {
        switch host {
        case .github: user
        case .gitlab(let server): gitlab.account(on: server)?.user
        }
    }
    /// GitLab servers whose addresses Grove recognises in remotes.
    var servers: [GitLabServer] { [.gitlabCom] + gitlab.accounts.map(\.server).filter { !$0.isGitLabCom } }

    var hasCLI: Bool { GitHubCLI.path != nil }
    private(set) var method: Method {
        get { Method(rawValue: defaults.string(forKey: "githubMethod") ?? "") ?? .none }
        set { defaults.set(newValue.rawValue, forKey: "githubMethod") }
    }

    /// Set in Settings, or baked in at build time through Info.plist.
    var clientID: String {
        let saved = defaults.string(forKey: "githubClientID") ?? ""
        return saved.isEmpty ? Bundle.main.object(forInfoDictionaryKey: "GroveGitHubClientID") as? String ?? "" : saved
    }

    func restore() async {
        await gitlab.restore()
        guard method != .none else { return }
        do { user = try await api()?.user() }
        catch let error as ServiceError where error.status == 401 { self.error = error.message }
        catch {}  // offline: stay quiet and keep the saved method
    }

    func token() async -> String? {
        switch method {
        case .none: return nil
        case .token: return Keychain.read(service: Self.service)
        case .cli:
            if let cached = cachedCLIToken, -cached.date.timeIntervalSinceNow < 120 { return cached.value }
            guard let token = await GitHubCLI.token() else { return nil }
            cachedCLIToken = (token, Date())
            return token
        }
    }
    /// Groups on GitLab can require a recent single sign-on in the browser. Git then says where.
    func signOnPage(in error: Error) -> URL? { servers.lazy.compactMap { $0.signOnPage(in: error.localizedDescription) }.first }

    /// Plain words for errors about signing in, or the error's own.
    func explain(_ error: Error) -> String {
        let text = error.localizedDescription
        guard let server = serverNeedingSignIn(in: text) else { return text }
        return "\(server) asked for a sign-in, and Grove has none that works there. Sign in to it in Settings, then try again.\n\n\(text)"
    }

    private func api() async -> GitHubAPI? { await token().map { GitHubAPI(token: $0) } }

    func api(for host: Host) async -> HostingAPI? {
        switch host {
        case .github: await api().map { .github($0) }
        case .gitlab(let server): await gitlab.api(for: server).map { .gitlab($0) }
        }
    }

    /// Sign-ins for git to use with these remotes. Only the servers involved are asked for a fresh token.
    func credentials(for remotes: [String]) async -> [GitCredential] {
        var list = await token().map { [GitCredential(token: $0)] } ?? []
        for account in gitlab.accounts where remotes.contains(where: { URL(string: $0).map(account.server.owns(ignoringUser:)) == true }) {
            // Two servers under one address would get in each other's way. The first one wins.
            guard !list.contains(where: { $0.origin == account.server.origin }), let token = await gitlab.token(for: account.server) else { continue }
            list.append(GitCredential(origin: account.server.origin, username: "oauth2", token: token))
        }
        return list
    }

    // MARK: Signing in

    private func begin(_ work: @escaping @MainActor () async throws -> Void) {
        signInTask?.cancel()
        error = nil
        phase = .working
        signInTask = Task {
            do { try await work() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { phase = .idle }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        phase = .idle
    }

    /// Uses the CLI's session, starting its browser sign-in when it has none.
    func signInWithCLI() {
        begin { [self] in
            if await GitHubCLI.token() == nil {
                try await GitHubCLI.login { code in
                    Task { @MainActor in
                        self.phase = .waiting(code: code, url: URL(string: "https://github.com/login/device")!)
                    }
                }
            }
            guard let token = await GitHubCLI.token() else {
                throw ServiceError(status: 0, message: "The GitHub CLI didn't return a token.")
            }
            let user = try await GitHubAPI(token: token).user()
            try Task.checkCancellation()
            cachedCLIToken = (token, Date())
            method = .cli
            self.user = user
        }
    }

    func signInWithBrowser() {
        let id = clientID
        begin { [self] in
            let flow = GitHubDeviceFlow(clientID: id)
            let code = try await flow.start()
            guard let url = URL(string: code.verification_uri), url.scheme == "https", url.host == "github.com" else {
                throw ServiceError(status: 0, message: "GitHub returned an unexpected sign-in address.")
            }
            phase = .waiting(code: code.user_code, url: url)
            try await store(try await flow.waitForToken(code))
        }
    }

    func signIn(token: String) {
        begin { [self] in try await store(token.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    private func store(_ token: String) async throws {
        let user = try await GitHubAPI(token: token).user()
        try Task.checkCancellation()
        try Keychain.write(token, service: Self.service)
        method = .token
        self.user = user
    }

    /// Forgets the account in Grove only. The GitHub CLI keeps its own session.
    func signOut() {
        if method == .token { Keychain.delete(service: Self.service) }
        method = .none
        cachedCLIToken = nil
        user = nil
        repositories[.github] = nil
    }

    /// Returns what went wrong, if anything.
    func loadRepositories(on host: Host) async -> String? {
        loadingRepositories = true
        defer { loadingRepositories = false }
        guard let api = await api(for: host) else { return "Couldn't reach \(host.name)." }
        do { repositories[host] = try await api.repositories() } catch {
            if case .gitlab(let server) = host { gitlab.note(error, from: server) }
            return error is CancellationError || Task.isCancelled ? nil : error.localizedDescription
        }
        return nil
    }
}

extension HostedProject {
    var host: Host {
        switch self {
        case .github: .github
        case .gitlab(let project): .gitlab(project.server)
        }
    }
}

/// Avatars for commit authors, falling back to coloured initials.
@MainActor
final class AvatarStore {
    static let shared = AvatarStore()
    static let didChange = Notification.Name("GroveAvatarsChanged")
    private var urls: [String: URL] = [:]
    private var images: [String: NSImage] = [:]
    private var loading = Set<String>()

    func add(_ map: [String: URL]) {
        urls.merge(map) { $1 }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    func image(for email: String) -> NSImage? {
        let key = email.lowercased()
        if let image = images[key] { return image }
        guard let url = urls[key], url.scheme == "https", loading.insert(key).inserted else { return nil }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = NSImage(data: data) else { return }
            images[key] = image
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
        return nil
    }

    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard let first = words.first?.first else { return "?" }
        return (String(first) + (words.count > 1 ? String(words.last!.first!) : "")).uppercased()
    }
}
