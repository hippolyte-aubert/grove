import CryptoKit
import Foundation
import Testing
@testable import GroveCore

private let key = Curve25519.Signing.PrivateKey()
private let source = UpdateSource(feed: URL(string: "https://example.com/latest")!, downloads: "https://example.com/dl/", key: key.publicKey.rawRepresentation.base64EncodedString())

private func release(_ tag: String, asset: String? = nil, digest: String? = "sha256:" + String(repeating: "A", count: 64), url: String = "https://example.com/dl/Grove.zip", signature: String? = "https://example.com/dl/Grove.zip.sig") throws -> Data {
    var file: [String: Any] = ["name": asset ?? "Grove-\(tag.dropFirst()).zip", "size": 10, "browser_download_url": url]
    file["digest"] = digest
    var assets: [[String: Any]] = [["name": "other.txt", "size": 1, "browser_download_url": "x"], file]
    if let signature { assets.append(["name": "Grove-\(tag.dropFirst()).zip.sig", "size": 89, "browser_download_url": signature]) }
    return try JSONSerialization.data(withJSONObject: ["tag_name": tag, "html_url": "https://example.com/notes", "assets": assets])
}

/// Small signed apps in a temporary folder.
private final class Apps {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("grove-update-\(UUID().uuidString)")
    let installed: URL
    init() async throws {
        installed = folder.appendingPathComponent("Applications/My Grove.app")
        try await Self.make(installed, version: "1.0")
    }
    deinit { try? FileManager.default.removeItem(at: folder) }

    static func make(_ app: URL, version: String, id: String = "app.grove.Test", system: String = "14.0") async throws {
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: contents.appendingPathComponent("MacOS/Grove").path)
        let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleExecutable": "Grove", "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version, "LSMinimumSystemVersion": system]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        #expect(try await ProcessRunner.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path]).status == 0)
    }

    /// A download holding `version`, and the update that describes it.
    func download(_ version: String, says: String? = nil, id: String = "app.grove.Test", system: String = "14.0", tamper: Bool = false,
                  signer: Curve25519.Signing.PrivateKey = key, signedVersion: String? = nil) async throws -> AppUpdate {
        let app = folder.appendingPathComponent("\(UUID().uuidString)/Grove.app"), zip = folder.appendingPathComponent("\(UUID().uuidString).zip")
        try await Self.make(app, version: version, id: id, system: system)
        if tamper { try Data("x".utf8).write(to: app.appendingPathComponent("Contents/extra")) }
        #expect(try await ProcessRunner.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path]).status == 0)
        let digest = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        let signature = folder.appendingPathComponent("\(UUID().uuidString).sig")
        let text = Updater.signedText(version: signedVersion ?? says ?? version, digest: digest)
        try Data((try signer.signature(for: text).base64EncodedString() + "\n").utf8).write(to: signature)
        return AppUpdate(version: says ?? version, page: zip, download: zip, size: 1, signature: signature, digest: digest)
    }
    var version: String? { NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String }
    var neighbours: [String] { (try? FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path)) ?? [] }
}

@Suite struct UpdateTests {
    @Test func comparesVersionsAsNumbers() {
        func newer(_ a: String, _ b: String) -> Bool { Updater.isNewer(Updater.numbers(a)!, than: Updater.numbers(b)!) }
        #expect(newer("1.10.0", "1.9.9") && newer("2.0", "1.99.99") && newer("1.4.1", "1.4"))
        #expect(!newer("1.4.0", "1.4") && !newer("1.4.1", "1.4.1") && !newer("1.4", "1.4.1"))
        #expect(Updater.numbers("1.5.0-beta") == nil && Updater.numbers("") == nil && Updater.numbers("1..2") == nil && Updater.numbers("99999999999999999999") == nil)
    }

    @Test func readsReleases() throws {
        let updater = Updater(source: source)
        let update = try #require(try updater.parse(try release("v1.5.0"), current: "1.4.1"))
        #expect(update.version == "1.5.0" && update.digest == String(repeating: "a", count: 64))
        // The same or an older version is never offered.
        #expect(try updater.parse(try release("v1.4.1"), current: "1.4.1") == nil)
        #expect(try updater.parse(try release("v1.4.0"), current: "1.4.1") == nil)
        #expect(throws: UpdateError.self) { try updater.parse(try release("v1.5.0", digest: nil), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(try release("v1.5.0", asset: "Grove-1.4.0.zip"), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(try release("v1.5.0", url: "https://example.com.evil.test/dl/Grove.zip"), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(try release("v1.5.0", signature: nil), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(try release("v1.5.0", signature: "https://evil.test/Grove.zip.sig"), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(try release("nightly"), current: "1.4.1") }
        #expect(throws: UpdateError.self) { try updater.parse(Data("{}".utf8), current: "1.4.1") }
    }

    @Test func installsAndKeepsTheAppsName() async throws {
        let apps = try await Apps()
        try await Updater(source: source).install(try await apps.download("1.1"), replacing: apps.installed)
        #expect(apps.version == "1.1" && apps.neighbours == ["My Grove.app"])
        #expect(try await ProcessRunner.run("/usr/bin/codesign", ["--verify", "--strict", apps.installed.path]).status == 0)
    }

    @Test func refusesAnythingUnexpected() async throws {
        let apps = try await Apps()
        let good = try await apps.download("1.1")
        let other = try await apps.download("1.1", system: "13.0")
        try #require(good.digest != other.digest)
        // The signature is for `good`, but the file isn't.
        let swapped = AppUpdate(version: "1.1", page: good.page, download: other.download, size: 1, signature: good.signature, digest: other.digest)
        let changed = AppUpdate(version: "1.1", page: good.page, download: other.download, size: 1, signature: good.signature, digest: good.digest)
        let bad = [swapped, changed, try await apps.download("1.1", signer: Curve25519.Signing.PrivateKey()), try await apps.download("1.1", signedVersion: "1.0"), try await apps.download("1.0", says: "1.1"), try await apps.download("1.1", id: "app.other"),
                   try await apps.download("1.1", tamper: true), try await apps.download("1.1", system: "99.0")]
        for (i, update) in bad.enumerated() {
            await #expect(throws: UpdateError.self, "case \(i)") { try await Updater(source: source).install(update, replacing: apps.installed) }
            #expect(apps.version == "1.0" && apps.neighbours == ["My Grove.app"])
        }
    }

    @Test func signatures() throws {
        let updater = Updater(source: source), url = URL(string: "https://example.com")!
        func update(_ version: String, _ digest: String) -> AppUpdate { AppUpdate(version: version, page: url, download: url, size: 1, signature: url, digest: digest) }
        let signature = Data(try key.signature(for: Data("Grove 1.1 sha256:ab".utf8)).base64EncodedString().utf8)
        try updater.checkSignature(signature, of: update("1.1", "ab"))
        #expect(throws: UpdateError.self) { try updater.checkSignature(signature, of: update("1.2", "ab")) }
        #expect(throws: UpdateError.self) { try updater.checkSignature(signature, of: update("1.1", "ac")) }
        for junk in ["", "hello", "AAAA", String(repeating: "A", count: 88)] {
            #expect(throws: UpdateError.self) { try updater.checkSignature(Data(junk.utf8), of: update("1.1", "ab")) }
        }
        // The key built into Grove has to be a usable one, or no update would ever install.
        let builtIn = try #require(Data(base64Encoded: UpdateSource.github.key))
        #expect(throws: Never.self) { try Curve25519.Signing.PublicKey(rawRepresentation: builtIn) }
    }

    @Test func saysWhyItCantInstall() async throws {
        let apps = try await Apps()
        #expect(Updater.obstacle(to: apps.installed) == nil)
        #expect(Updater.obstacle(to: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/Grove.app"))?.contains("Applications") == true)
        #expect(Updater.obstacle(to: apps.folder) != nil)
        let parent = apps.installed.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        #expect(Updater.obstacle(to: apps.installed)?.contains("permission") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent)
    }
}
