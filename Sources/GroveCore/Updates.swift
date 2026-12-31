import CryptoKit
import Foundation

/// A newer version of the app, as published on GitHub.
public struct AppUpdate: Equatable, Sendable {
    public let version: String
    /// The release notes.
    public let page: URL
    public let download: URL
    public let size: Int
    /// Made with the private key when the release was built.
    let signature: URL
    /// GitHub's SHA-256 of the download, in hex.
    let digest: String
}

/// Where new versions come from.
public struct UpdateSource: Sendable {
    let feed: URL
    /// Downloads from anywhere else are refused.
    let downloads: String
    /// The public half of the key that signs releases, see `scripts/sign-release.swift`. Without the private half,
    /// even someone who can publish releases can't make an update that Grove accepts.
    let key: String

    public init(feed: URL, downloads: String, key: String) { self.feed = feed; self.downloads = downloads; self.key = key }
    public static let github = UpdateSource(feed: URL(string: "https://api.github.com/repos/hippolyte-aubert/grove/releases/latest")!,
                                            downloads: "https://github.com/hippolyte-aubert/grove/releases/download/",
                                            key: "FRqAiZm1tFOvC85BxLnxNiZ821JLc34rLTBJrpCe2aM=")
}

public struct UpdateError: LocalizedError, Equatable {
    public let errorDescription: String?
    /// The release itself can't be trusted, so don't send anyone to its page.
    public let isUntrusted: Bool
    public init(_ message: String, isUntrusted: Bool = false) { errorDescription = message; self.isUntrusted = isUntrusted }
}

public struct Updater: Sendable {
    /// Far above the size of a release.
    static let sizeLimit = 300_000_000
    let source: UpdateSource
    let session: URLSession

    public init(source: UpdateSource = .github, session: URLSession = .shared) { self.source = source; self.session = session }

    // MARK: Checking

    /// The latest release if it's newer than `current`. GitHub leaves out drafts and prereleases.
    public func update(from current: String) async throws -> AppUpdate? {
        var request = URLRequest(url: source.feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Grove", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw UpdateError(status == 403 || status == 429 ? "GitHub is limiting requests from your network. Try again in an hour." : "GitHub returned status \(status).")
        }
        return try parse(data, current: current)
    }

    func parse(_ data: Data, current: String) throws -> AppUpdate? {
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let size: Int; let digest: String?; let browser_download_url: String }
            let tag_name: String
            let html_url: String
            let assets: [Asset]
        }
        guard let release = try? JSONDecoder().decode(Release.self, from: data) else { throw UpdateError("GitHub's answer couldn't be read.") }
        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard let new = Self.numbers(version) else { throw UpdateError("The latest release has an unknown version, “\(release.tag_name)”.") }
        guard let old = Self.numbers(current), Self.isNewer(new, than: old) else { return nil }
        func file(_ name: String) -> (Release.Asset, URL)? {
            guard let asset = release.assets.first(where: { $0.name == name }), asset.browser_download_url.hasPrefix(source.downloads),
                  let url = URL(string: asset.browser_download_url) else { return nil }
            return (asset, url)
        }
        guard let page = URL(string: release.html_url), page.scheme == "https", let (asset, download) = file("Grove-\(version).zip"),
              let (_, signature) = file("Grove-\(version).zip.sig"), asset.size <= Self.sizeLimit,
              let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71 else {
            throw UpdateError("Grove \(version) is out, but its download or signature is missing.")
        }
        return AppUpdate(version: version, page: page, download: download, size: asset.size, signature: signature, digest: String(digest.dropFirst(7)).lowercased())
    }

    /// `1.10.0` → [1, 10, 0]. Anything but numbers and dots is nil.
    static func numbers(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { $0.allSatisfy { $0.isASCII && $0.isNumber } ? Int($0) : nil }
        return numbers.count == parts.count && parts.count <= 4 ? numbers : nil
    }

    static func isNewer(_ a: [Int], than b: [Int]) -> Bool {
        for i in 0..<max(a.count, b.count) {
            let (x, y) = (i < a.count ? a[i] : 0, i < b.count ? b[i] : 0)
            if x != y { return x > y }
        }
        return false
    }

    // MARK: Installing

    /// Why the app can't be replaced where it is, or nil when it can.
    public static func obstacle(to app: URL) -> String? {
        let files = FileManager.default
        guard app.pathExtension == "app" else { return "This copy of Grove isn't an app that can update itself." }
        // macOS runs a downloaded app from a hidden read-only copy until it's moved.
        if app.path.contains("/AppTranslocation/") { return "Move Grove to your Applications folder and open it from there, then try again." }
        guard files.isWritableFile(atPath: app.deletingLastPathComponent().path), files.isWritableFile(atPath: app.path) else {
            return "You don't have permission to change “\(app.deletingLastPathComponent().path)”. Move Grove to a folder you can change, or ask an administrator."
        }
        return nil
    }

    /// Downloads an update, checks it, and puts it in the place of `app`. Until the last step, `app` isn't touched.
    /// `onProgress` gets the downloaded part, from 0 to 1.
    public func install(_ update: AppUpdate, replacing app: URL, onProgress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        if let obstacle = Self.obstacle(to: app) { throw UpdateError(obstacle) }
        let files = FileManager.default
        // On the same disk as the app, so the swap is a rename that can't stop halfway.
        let folder = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? files.removeItem(at: folder) }
        func request(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            request.setValue("Grove", forHTTPHeaderField: "User-Agent")
            return request
        }
        let (signature, answer) = try await session.data(for: request(update.signature))
        if let status = (answer as? HTTPURLResponse)?.statusCode, status != 200 { throw UpdateError("The download failed. GitHub returned status \(status).") }
        // Checked before the big download, and it covers the digest that download has to match.
        try checkSignature(signature, of: update)
        let (file, response) = try await session.download(for: request(update.download), delegate: DownloadProgress(onProgress))
        defer { try? files.removeItem(at: file) }
        if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { throw UpdateError("The download failed. GitHub returned status \(status).") }
        let new = try await Self.unpack(file, update, in: folder, replacing: app)
        try Task.checkCancellation()
        do {
            _ = try files.replaceItemAt(app, withItemAt: new, options: .usingNewMetadataOnly)
        } catch {
            throw UpdateError("macOS didn't let Grove replace itself. Allow Grove in System Settings → Privacy & Security → App Management and try again, or download the new version yourself.\n\n\(error.localizedDescription)")
        }
    }

    static func signedText(version: String, digest: String) -> Data { Data("Grove \(version) sha256:\(digest)".utf8) }

    func checkSignature(_ signature: Data, of update: AppUpdate) throws {
        guard let key = Data(base64Encoded: source.key).flatMap({ try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }),
              let signature = Data(base64Encoded: String(decoding: signature.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              key.isValidSignature(signature, for: Self.signedText(version: update.version, digest: update.digest)) else {
            throw UpdateError("This update isn't signed by Grove's developer, so it may not be safe. Nothing was installed.", isUntrusted: true)
        }
    }

    /// Unpacks a download and makes sure it's the promised version of the same app.
    static func unpack(_ file: URL, _ update: AppUpdate, in folder: URL, replacing app: URL) async throws -> URL {
        let damaged = UpdateError("The download is damaged or was changed on the way. Nothing was installed.")
        guard try sha256(file) == update.digest else { throw damaged }
        let output = folder.appendingPathComponent("new")
        guard try await ProcessRunner.run("/usr/bin/ditto", ["-x", "-k", file.path, output.path]).status == 0 else { throw damaged }
        let new = output.appendingPathComponent("Grove.app")
        func info(_ app: URL) -> [String: Any] { NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:] }
        let details = info(new)
        guard let id = details["CFBundleIdentifier"] as? String, id == info(app)["CFBundleIdentifier"] as? String,
              details["CFBundleShortVersionString"] as? String == update.version,
              try await ProcessRunner.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", new.path]).status == 0 else { throw damaged }
        if let needed = (details["LSMinimumSystemVersion"] as? String).flatMap(numbers) {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            if isNewer(needed, than: [v.majorVersion, v.minorVersion, v.patchVersion]) {
                throw UpdateError("Grove \(update.version) needs macOS \(needed.map(String.init).joined(separator: ".")) or later.")
            }
        }
        return new
    }

    private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let report: @Sendable (Double) -> Void
        private var observation: NSKeyValueObservation?
        init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in report(progress.fractionCompleted) }
        }
    }

    private static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Opens `app` once the process that calls this has quit.
    public static func openAfterQuitting(_ app: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let script = #"n=0; while /bin/kill -0 "$1" 2>/dev/null && [ $n -lt 300 ]; do /bin/sleep 0.1; n=$((n+1)); done; exec /usr/bin/open "$2""#
        process.arguments = ["-c", script, "sh", "\(ProcessInfo.processInfo.processIdentifier)", app.path]
        try process.run()
    }
}
