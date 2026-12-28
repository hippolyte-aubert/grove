import AppKit
import GroveCore

@MainActor
final class AccountModel: ObservableObject {
    enum Method: String { case none, cli, token }
    enum Phase: Equatable {
        case idle, working
        case waiting(code: String, url: URL)
    }

    @Published private(set) var user: GitHubUser?
    @Published private(set) var phase = Phase.idle
    @Published var error: String?
    @Published private(set) var repositories: [GitHubRepo] = []
    @Published private(set) var loadingRepositories = false

    static let service = "app.grove.github"
    private let defaults = UserDefaults.standard
    private var cachedCLIToken: (value: String, date: Date)?
    private var signInTask: Task<Void, Never>?

    var isSignedIn: Bool { user != nil }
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
        guard method != .none else { return }
        do { user = try await api()?.user() }
        catch let error as GitHubError where error.status == 401 { self.error = error.message }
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
    func credential() async -> GitCredential? { await token().map { GitCredential(token: $0) } }
    func api() async -> GitHubAPI? { await token().map { GitHubAPI(token: $0) } }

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
                throw GitHubError(status: 0, message: "The GitHub CLI didn't return a token.")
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
                throw GitHubError(status: 0, message: "GitHub returned an unexpected sign-in address.")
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
        repositories = []
    }

    func loadRepositories() async {
        guard !loadingRepositories, let api = await api() else { return }
        loadingRepositories = true
        defer { loadingRepositories = false }
        do { repositories = try await api.repositories() } catch { self.error = error.localizedDescription }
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
