import AuthenticationServices
import GroveCore

struct GitLabAccount: Codable, Equatable, Identifiable {
    let server: GitLabServer
    var user: RemoteUser
    /// The application used to sign in through the browser. nil for a personal access token.
    var clientID: String?
    var groupID = ""
    /// GitLab no longer accepts this sign-in.
    var ended = false
    var id: String { server.url }
}

/// Sign-ins to gitlab.com and self-hosted servers, one account on each.
@MainActor
final class GitLabAccounts: ObservableObject {
    @Published private(set) var accounts: [GitLabAccount] = [] { didSet { save() } }
    /// The server being signed in to.
    @Published private(set) var signingIn: GitLabServer?
    @Published var error: String?

    private static let service = "app.grove.gitlab"
    private let defaults = UserDefaults.standard
    private var tokens: [GitLabServer: GitLabSignIn.Tokens] = [:]
    private var refreshes: [GitLabServer: Task<GitLabSignIn.Tokens, Error>] = [:]
    private var signInTask: Task<Void, Never>?

    init() {
        #if DEBUG
        if UICheck.isRunning { return }  // leave the developer's accounts alone
        #endif
        if let data = defaults.data(forKey: "gitlabAccounts"), let saved = try? JSONDecoder().decode([GitLabAccount].self, from: data) { accounts = saved }
    }

    private func save() {
        #if DEBUG
        if UICheck.isRunning { return }
        #endif
        defaults.set(try? JSONEncoder().encode(accounts), forKey: "gitlabAccounts")
    }

    func account(on server: GitLabServer) -> GitLabAccount? { accounts.first { $0.server == server } }

    /// The application ID last used on a server, or for gitlab.com the one baked in at build time.
    func clientID(for server: GitLabServer) -> String {
        if let saved = (defaults.dictionary(forKey: "gitlabClientIDs") as? [String: String])?[server.url] { return saved }
        return server.isGitLabCom ? Bundle.main.object(forInfoDictionaryKey: "GroveGitLabClientID") as? String ?? "" : ""
    }

    // MARK: Tokens

    private func storedTokens(_ server: GitLabServer) -> GitLabSignIn.Tokens? {
        #if DEBUG
        if UICheck.isRunning { return tokens[server] }
        #endif
        return Keychain.read(service: Self.service, account: server.url).flatMap { try? JSONDecoder().decode(GitLabSignIn.Tokens.self, from: Data($0.utf8)) }
    }

    private func store(_ new: GitLabSignIn.Tokens?, for server: GitLabServer) throws {
        tokens[server] = new
        #if DEBUG
        if UICheck.isRunning { return }
        #endif
        if let new { try Keychain.write(String(decoding: JSONEncoder().encode(new), as: UTF8.self), service: Self.service, account: server.url) }
        else { Keychain.delete(service: Self.service, account: server.url) }
    }

    /// A token that works for the next few minutes, or nil when only signing in again helps.
    func token(for server: GitLabServer) async -> String? {
        guard let account = account(on: server), !account.ended else { return nil }
        guard let current = tokens[server] ?? storedTokens(server) else { markEnded(server); return nil }
        tokens[server] = current
        guard current.isEnding(), let clientID = account.clientID, let refresh = current.refresh else { return current.access }
        do { return try await refreshed(server, clientID, refresh).access }
        catch let error as ServiceError where error.status == 401 {
            // Signed out, or signed in again, while waiting.
            if tokens[server] == current { markEnded(server) }
            return nil
        } catch {
            // Offline or the server is down. The old token may have a few minutes left.
            return current.expires.map { $0 > Date() } == true ? current.access : nil
        }
    }

    /// A refresh token works once, so everyone who needs a new token waits for the same request.
    private func refreshed(_ server: GitLabServer, _ clientID: String, _ refresh: String) async throws -> GitLabSignIn.Tokens {
        if let running = refreshes[server] { return try await running.value }
        // Another copy of Grove may have refreshed already.
        if let stored = storedTokens(server), stored.refresh != refresh, !stored.isEnding() { tokens[server] = stored; return stored }
        let task = Task { [self] in
            let new = try await GitLabSignIn(server: server, clientID: clientID).refresh(refresh)
            // Not if the account was removed or replaced meanwhile.
            if tokens[server]?.refresh == refresh {
                do { try store(new, for: server) } catch { self.error = error.localizedDescription }
            }
            return new
        }
        refreshes[server] = task
        defer { refreshes[server] = nil }
        return try await task.value
    }

    func api(for server: GitLabServer) async -> GitLabAPI? { await token(for: server).map { GitLabAPI(server: server, token: $0) } }

    private func markEnded(_ server: GitLabServer) {
        if let i = accounts.firstIndex(where: { $0.server == server }), !accounts[i].ended { accounts[i].ended = true }
    }

    /// Remembers that GitLab turned a request away because the sign-in is no longer valid.
    func note(_ error: Error, from server: GitLabServer) {
        if (error as? ServiceError)?.status == 401 { markEnded(server) }
    }

    func restore() async {
        for account in accounts where !account.ended {
            guard let api = await api(for: account.server) else { continue }
            do {
                let user = try await api.user()
                if let i = accounts.firstIndex(where: { $0.server == account.server }), accounts[i].user != user { accounts[i].user = user }
            } catch { note(error, from: account.server) }  // when offline, keep what was saved
        }
    }

    // MARK: Signing in

    func signIn(to server: GitLabServer, clientID: String, groupID: String = "") {
        begin(server) { [self] in
            let flow = GitLabSignIn(server: server, clientID: clientID)
            let attempt = flow.begin(groupID: groupID)
            let new = try await flow.finish(attempt, callback: try await Self.browse(attempt.page))
            try await finish(server, new, clientID: clientID, groupID: groupID)
            var known = defaults.dictionary(forKey: "gitlabClientIDs") as? [String: String] ?? [:]
            known[server.url] = clientID
            defaults.set(known, forKey: "gitlabClientIDs")
        }
    }

    func signIn(to server: GitLabServer, token: String) {
        begin(server) { [self] in try await finish(server, .init(access: token.trimmingCharacters(in: .whitespacesAndNewlines)), clientID: nil, groupID: "") }
    }

    private func finish(_ server: GitLabServer, _ new: GitLabSignIn.Tokens, clientID: String?, groupID: String) async throws {
        let user: RemoteUser
        do { user = try await GitLabAPI(server: server, token: new.access).user() }
        catch let error as ServiceError where error.status == 401 {
            throw ServiceError(status: 401, message: "\(server.name) didn't accept that token.")
        }
        try Task.checkCancellation()
        try store(new, for: server)
        let account = GitLabAccount(server: server, user: user, clientID: clientID, groupID: groupID)
        if let i = accounts.firstIndex(where: { $0.server == server }) { accounts[i] = account } else { accounts.append(account) }
    }

    private func begin(_ server: GitLabServer, _ work: @escaping @MainActor () async throws -> Void) {
        signInTask?.cancel()
        error = nil
        signingIn = server
        signInTask = Task {
            do { try await work() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            if !Task.isCancelled { signingIn = nil }
        }
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signingIn = nil
    }

    /// Forgets the account in Grove. The browser stays signed in to GitLab.
    func signOut(of server: GitLabServer) {
        try? store(nil, for: server)
        accounts.removeAll { $0.server == server }
        error = nil
    }

    /// Opens the page in the default browser, where people may be signed in already, and waits for the answer.
    private static func browse(_ page: URL) async throws -> URL {
        #if DEBUG
        if let answer = try await UICheck.browse(page) { return answer }
        #endif
        return try await BrowserSession().open(page)
    }
}

@MainActor
private final class BrowserSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ page: URL) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let session = ASWebAuthenticationSession(url: page, callbackURLScheme: GitLabSignIn.callbackScheme) { @Sendable url, error in
                    if let url { continuation.resume(returning: url) }
                    else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { continuation.resume(throwing: CancellationError()) }
                    else { continuation.resume(throwing: error ?? CancellationError()) }
                }
                session.presentationContextProvider = self
                self.session = session
                // A session that can't start reports it to the handler above.
                session.start()
            }
        } onCancel: { Task { @MainActor in self.session?.cancel() } }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
    }
}
