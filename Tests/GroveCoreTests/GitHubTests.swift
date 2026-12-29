import Foundation
import Testing
@testable import GroveCore

final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var replies: [String: [(Int, String)]] = [:]
    /// What was asked, by path: method, query, headers and body.
    nonisolated(unsafe) static var requests: [String: [(request: URLRequest, body: String)]] = [:]
    static let lock = NSLock()
    static func sent(_ path: String) -> [(request: URLRequest, body: String)] { lock.withLock { requests[path] ?? [] } }
    static func session(_ replies: [String: [(Int, String)]]) -> URLSession {
        lock.withLock { self.replies.merge(replies) { $1 } }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { body.append(contentsOf: buffer[..<n]) }
            stream.close()
        }
        Self.lock.withLock { Self.requests[path, default: []].append((request, String(decoding: body, as: UTF8.self))) }
        let reply = Self.lock.withLock { () -> (Int, String) in
            guard var list = Self.replies[path], !list.isEmpty else { return (500, "{}") }
            let next = list.removeFirst()
            Self.replies[path] = list
            return next
        }
        if reply.0 == 302 {  // the text is where to
            let response = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": reply.1])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: URL(string: reply.1)!), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite struct GitHubTests {
    @Test func slugs() {
        for url in ["https://github.com/o/r.git", "git@github.com:o/r.git", "ssh://git@github.com/o/r", "https://github.com/o/r/"] {
            #expect(GitHubSlug(remoteURL: url)?.owner == "o")
            #expect(GitHubSlug(remoteURL: url)?.name == "r")
        }
        for url in ["https://gitlab.com/o/r", "https://github.com.evil.com/o/r", "/tmp/x", "git@github.com:o/r/../x"] {
            #expect(GitHubSlug(remoteURL: url) == nil)
        }
    }

    @Test func deviceFlowWaitsSlowsDownAndSucceeds() async throws {
        let session = StubProtocol.session([
            "/login/device/code": [(200, #"{"device_code":"d","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#)],
            "/login/oauth/access_token": [
                (200, #"{"error":"authorization_pending"}"#), (200, #"{"error":"slow_down","interval":10}"#),
                (200, #"{"access_token":"tok","token_type":"bearer","scope":"repo"}"#)],
        ])
        let waits = Waits()
        let flow = GitHubDeviceFlow(clientID: "id", session: session) { await waits.add($0) }
        let code = try await flow.start()
        #expect(code.user_code == "ABCD-1234")
        #expect(try await flow.waitForToken(code) == "tok")
        #expect(await waits.all == [5, 5, 10])
    }
    actor Waits { var all: [Int] = []; func add(_ n: Int) { all.append(n) } }

    @Test func apiErrorsAreReadable() async {
        let session = StubProtocol.session(["/repos/o/r/pulls": [(422, #"{"message":"Validation Failed","errors":[{"message":"No commits between main and x"}]}"#)]])
        let error = await #expect(throws: ServiceError.self) {
            _ = try await GitHubAPI(token: "t", session: session).pullRequests(GitHubSlug(remoteURL: "https://github.com/o/r")!)
        }
        #expect(error?.message.contains("No commits between") == true)
    }

    @Test func credentialHelperAnswersOnlyForItsHost() async throws {
        let s = try await Sandbox()
        func fill(_ host: String) async throws -> CommandResult {
            try await GitRepository.git(["credential", "fill"], in: s.repo.root,
                credentials: [GitCredential(token: "s3cret")], stdin: Data("protocol=https\nhost=\(host)\n\n".utf8),
                environment: ["GIT_ASKPASS": "/usr/bin/false", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"], accept: [0, 128])
        }
        #expect(try await fill("github.com").out.contains("password=s3cret"))
        let other = try await fill("example.com")
        #expect(!other.out.contains("s3cret") && other.status != 0)
    }

    @Test func parsesCodeFromCLIOutput() {
        #expect(GitHubCLI.code(in: "! First copy your one-time code: 1A2B-C3D4\n") == "1A2B-C3D4")
        #expect(GitHubCLI.code(in: "Opening browser") == nil)
    }

    @Test func largeOutputDoesNotDeadlock() async throws {
        let r = try await ProcessRunner.run("/bin/sh", ["-c", "cat; head -c 3000000 /dev/zero | tr '\\0' x >&2"], stdin: Data(count: 3_000_000))
        #expect(r.stdout.count == 3_000_000 && r.stderr.count == 3_000_000)
    }
}
