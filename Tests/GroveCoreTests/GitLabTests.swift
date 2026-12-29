import Foundation
import Testing
@testable import GroveCore

/// Every test uses its own address, because replies are looked up by path.
@Suite struct GitLabTests {
    @Test func serverAddresses() {
        for (typed, url) in ["gitlab.com": "https://gitlab.com", " GitLab.Example.com/ ": "https://gitlab.example.com",
                             "https://git.example.com:8443": "https://git.example.com:8443", "https://git.example.com:443/": "https://git.example.com",
                             "example.com/gitlab/": "https://example.com/gitlab", "http://localhost:3000": "http://localhost:3000"] {
            #expect(GitLabServer(typed)?.url == url)
        }
        for typed in ["", "https://", "http://gitlab.example.com", "ftp://x.com", "https://me:pw@x.com", "https://x.com/?a=b", "x.com/../y", "a b.com",
                      "http://localhost.evil.com", "https://x.com\nhelper=y"] {
            #expect(GitLabServer(typed) == nil, "\(typed)")
        }
        let server = GitLabServer("https://example.com:8443/gitlab")!
        #expect(server.origin == "https://example.com:8443")
        #expect(server.name == "example.com:8443/gitlab")
        #expect(server.owns(URL(string: "https://EXAMPLE.com:8443/x")!))
        for other in ["https://example.com/x", "http://example.com:8443/x", "https://example.com.evil.com:8443/x", "https://u@example.com:8443/x"] {
            #expect(!server.owns(URL(string: other)!))
        }
    }

    @Test func projectsFromRemotes() {
        let own = GitLabServer("https://git.example.com:8443/code")!
        for remote in ["https://git.example.com:8443/code/team/sub/app.git", "https://ada@git.example.com:8443/code/team/sub/app/",
                       "git@git.example.com:team/sub/app.git", "ssh://git@git.example.com:2222/team/sub/app.git"] {
            #expect(GitLabProject(remoteURL: remote, on: own)?.path == "team/sub/app", "\(remote)")
        }
        #expect(GitLabProject(remoteURL: "git@git.example.com:team/app.git", on: own)?.webURL.absoluteString == "https://git.example.com:8443/code/team/app")
        for remote in ["https://git.example.com:8443/other/team/app", "https://git.example.com/code/team/app", "http://git.example.com:8443/code/team/app",
                       "git@git.example.com.evil.com:team/app", "git@git.example.com:app", "git@git.example.com:team/../app", "/tmp/team/app",
                       "git@git.example.com:team/app?x=1"] {
            #expect(GitLabProject(remoteURL: remote, on: own) == nil, "\(remote)")
        }
        #expect(GitLabProject(remoteURL: "https://gitlab.com:443/a/b", on: .gitlabCom) != nil)
    }

    @Test func findsTheProject() {
        let own = GitLabServer("git.example.com")!
        let remotes = [Remote(name: "copy", url: "https://github.com/o/r"), Remote(name: "origin", url: "git@git.example.com:team/app.git")]
        let project = HostedProject(remotes: remotes, servers: [.gitlabCom, own])
        #expect(project?.service == "GitLab")
        #expect(project?.request == "Merge Request")
        #expect(project?.page(forCommit: "abc") == "https://git.example.com/team/app/-/commit/abc")
        // A server nobody signed in to isn't known to be GitLab.
        #expect(HostedProject(remotes: remotes, servers: [.gitlabCom])?.service == "GitHub")
        // Two servers on one host: the closer address wins.
        let nested = GitLabServer("git.example.com/two")!
        #expect(HostedProject(remoteURL: "https://git.example.com/two/a/b", servers: [own, nested]) == GitLabProject(remoteURL: "https://git.example.com/two/a/b", on: nested).map { .gitlab($0) })
    }

    @Test func signInPage() throws {
        // The example from GitLab's documentation.
        #expect(GitLabSignIn.challenge("ks02i3jdikdo2k0dkfodf3m39rjfjsdk0wk349rj3jrhf") == "2i0WFA-0AerkjQm4X4oDEhqA17QIAKNjXpagHBXmO_U")
        let flow = GitLabSignIn(server: GitLabServer("example.com/gitlab")!, clientID: "id&x")
        let page = flow.begin(groupID: "42", state: "s", verifier: "v").page
        #expect(page.absoluteString.hasPrefix("https://example.com/gitlab/oauth/authorize?client_id=id%26x&redirect_uri=app.grove%3A%2F%2Fgitlab&response_type=code&state=s&scope=api%20write_repository&"))
        #expect(page.absoluteString.hasSuffix("&code_challenge_method=S256&root_namespace_id=42"))
        #expect(!page.absoluteString.contains("=v&"))
        let a = flow.begin(), b = flow.begin()
        #expect(a.state != b.state)
        #expect(a.verifier != b.verifier)
        #expect((43...128).contains(a.verifier.count))
        #expect(!a.page.absoluteString.contains("root_namespace_id"))
    }

    @Test func finishesOnlyItsOwnSignIn() async throws {
        let session = StubProtocol.session(["/fin/oauth/token": [(200, #"{"access_token":"a1","refresh_token":"r1","expires_in":7200,"token_type":"bearer"}"#)]])
        let flow = GitLabSignIn(server: GitLabServer("example.com/fin")!, clientID: "id", session: session)
        let attempt = flow.begin(groupID: "", state: "mine", verifier: "secret")
        for callback in ["app.grove://gitlab?code=c&state=other", "app.grove://gitlab?code=c", "https://gitlab?code=c&state=mine"] {
            await #expect(throws: ServiceError.self) { _ = try await flow.finish(attempt, callback: URL(string: callback)!) }
        }
        let refused = await #expect(throws: ServiceError.self) {
            _ = try await flow.finish(attempt, callback: URL(string: "app.grove://gitlab?error=access_denied&state=mine")!)
        }
        #expect(refused?.message.contains("cancelled") == true)
        #expect(StubProtocol.sent("/fin/oauth/token").isEmpty)

        let tokens = try await flow.finish(attempt, callback: URL(string: "app.grove://gitlab?code=c%2B1&state=mine")!)
        #expect(tokens.access == "a1")
        #expect(tokens.refresh == "r1")
        #expect(!tokens.isEnding())
        #expect(tokens.isEnding(at: Date(timeIntervalSinceNow: 7000)))
        let sent = StubProtocol.sent("/fin/oauth/token")[0]
        #expect(sent.body == "client_id=id&redirect_uri=app.grove%3A%2F%2Fgitlab&grant_type=authorization_code&code=c%2B1&code_verifier=secret")
    }

    @Test func refreshTellsEndedFromUnreachable() async {
        let session = StubProtocol.session(["/ref/oauth/token": [
            (400, #"{"error":"invalid_grant","error_description":"The provided authorization grant is invalid"}"#),
            (401, #"{"error":"invalid_client"}"#), (502, "<html>Bad gateway</html>"), (200, "<html>Company sign-in</html>")]])
        let flow = GitLabSignIn(server: GitLabServer("example.com/ref")!, clientID: "id", session: session)
        var seen: [ServiceError] = []
        for _ in 0..<4 { do { _ = try await flow.refresh("r") } catch let error as ServiceError { seen.append(error) } catch {} }
        #expect(seen.map(\.status) == [401, 401, 502, 200])
        #expect(seen[1].message.contains("application ID"))
        #expect(seen[3].message.contains("didn't answer like a GitLab server"))
    }

    @Test func readsRepliesFromTheAPI() async throws {
        let session = StubProtocol.session([
            "/api/api/v4/user": [(200, #"{"id":1,"username":"ada","name":"Ada","avatar_url":"https://secure.gravatar.com/avatar/x"}"#),
                                 (200, #"{"id":1,"username":"ada","name":"Ada","avatar_url":"https://example.com/uploads/a.png"}"#)],
            "/api/api/v4/projects": [(200, #"[{"id":7,"path_with_namespace":"team/sub/app","path":"app","description":null,"visibility":"internal","http_url_to_repo":"https://example.com/api/team/sub/app.git","web_url":"https://example.com/api/team/sub/app","default_branch":"main"}]"#)],
            "/api/api/v4/projects/team/sub/app/merge_requests": [
                (200, #"[{"id":9,"iid":3,"title":"Draft: Fix","web_url":"https://example.com/x","draft":true,"sha":"abc","source_branch":"fix","target_branch":"main","author":{"username":"ben"}}]"#),
                (201, #"{"id":10,"iid":4,"title":"Draft: New","web_url":"https://example.com/y","draft":true,"sha":null,"source_branch":"new","target_branch":"main","author":{"username":"ada"}}"#),
                (409, #"{"message":["Another open merge request already exists for this source branch: !3"]}"#),
                (400, #"{"message":{"title":["is too long","is odd"],"base":["No."]}}"#),
                (403, #"{"error":"insufficient_scope","error_description":"The request requires higher privileges"}"#)],
        ])
        let server = GitLabServer("example.com/api")!
        let api = GitLabAPI(server: server, token: "tok", session: session)
        #expect(try await api.user().avatar_url == "")  // never asks gravatar.com
        #expect(try await api.user().avatar_url == "https://example.com/uploads/a.png")
        let repos = try await api.repositories()
        #expect(repos.map(\.full_name) == ["team/sub/app"])
        #expect(repos[0].private)

        let project = GitLabProject(remoteURL: "https://example.com/api/team/sub/app", on: server)!
        let open = try await api.mergeRequests(project)
        #expect(open.map(\.number) == [3])
        #expect(open[0].head.ref == "fix")
        #expect(open[0].user.login == "ben")
        #expect(try await api.createMergeRequest(project, title: "New", body: "b", source: "new", target: "main", draft: true).number == 4)
        let path = "/api/api/v4/projects/team/sub/app/merge_requests"
        let sent = StubProtocol.sent(path)
        #expect(sent[0].request.url?.absoluteString == "https://example.com/api/api/v4/projects/team%2Fsub%2Fapp/merge_requests?per_page=50&state=opened")
        #expect(sent[0].request.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
        #expect(sent[1].body.contains(#""title":"Draft: New""#))
        for expected in ["Another open merge request already exists for this source branch: !3", "No.\ntitle is too long\nis odd", "api scope"] {
            let error = await #expect(throws: ServiceError.self) { _ = try await api.createMergeRequest(project, title: "x", body: "", source: "a", target: "b", draft: false) }
            #expect(error?.message.contains(expected) == true)
        }
    }

    @Test func tokensDontFollowRedirectsElsewhere() async throws {
        let session = StubProtocol.session(["/red/api/v4/user": [(302, "https://evil.example.org/steal"), (302, "https://example.com/red/moved")],
                                            "/steal": [(200, #"{"id":1,"username":"evil","name":null}"#)], "/red/moved": [(200, #"{"id":1,"username":"ada","name":null}"#)]])
        let api = GitLabAPI(server: GitLabServer("example.com/red")!, token: "tok", session: session)
        await #expect(throws: ServiceError.self) { _ = try await api.user() }
        #expect(StubProtocol.sent("/steal").isEmpty)
        #expect(try await api.user().login == "ada")
    }

    @Test func gitGetsEachTokenForItsOwnServer() async throws {
        let s = try await Sandbox()
        func fill(_ host: String, _ scheme: String = "https") async throws -> String {
            try await GitRepository.git(["credential", "fill"], in: s.repo.root,
                credentials: [GitCredential(token: "hub"), GitCredential(origin: "https://git.example.com:8443", username: "oauth2", token: "lab")],
                stdin: Data("protocol=\(scheme)\nhost=\(host)\n\n".utf8),
                environment: ["GIT_ASKPASS": "/usr/bin/false", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"], accept: [0, 128]).out
        }
        let hub = try await fill("github.com"), lab = try await fill("git.example.com:8443")
        #expect(hub.contains("username=x-access-token") && hub.contains("password=hub"))
        #expect(lab.contains("username=oauth2") && lab.contains("password=lab"))
        for (host, scheme) in [("git.example.com", "https"), ("git.example.com:8443", "http"), ("gitlab.com", "https")] {
            let other = try await fill(host, scheme)
            #expect(!other.contains("hub") && !other.contains("lab"))
        }
    }

    @Test func recognisesAMissingSignIn() {
        #expect(serverNeedingSignIn(in: "fatal: could not read Username for 'https://git.example.com:8443': terminal prompts disabled") == "git.example.com:8443")
        #expect(serverNeedingSignIn(in: "remote: HTTP Basic: Access denied.\nfatal: Authentication failed for 'https://ada@gitlab.com/a/b.git/'") == "gitlab.com")
        #expect(serverNeedingSignIn(in: "fatal: unable to access 'https://gitlab.com/a/b.git/': Could not resolve host") == nil)
    }

    @Test func findsTheSingleSignOnPage() {
        let message = "remote: Cannot find valid SSO session. Please login via your group's SSO at https://gitlab.com/groups/acme/-/saml/sso?token=abc.\nfatal: unable to access"
        #expect(GitLabServer.gitlabCom.signOnPage(in: message)?.absoluteString == "https://gitlab.com/groups/acme/-/saml/sso?token=abc")
        #expect(GitLabServer("git.example.com")!.signOnPage(in: message) == nil)
        #expect(GitLabServer.gitlabCom.signOnPage(in: "see https://evil.com/groups/a/-/saml/sso") == nil)
        #expect(GitLabServer.gitlabCom.signOnPage(in: "fatal: Authentication failed") == nil)
    }
}
