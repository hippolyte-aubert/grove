// Signs releases, so Grove only installs updates made by whoever holds the private key.
//
//     swift scripts/sign-release.swift create                 make the key, once
//     swift scripts/sign-release.swift sign VERSION ZIP       write ZIP.sig
//
// The private key lives in the login keychain, and macOS asks before anything reads it.
// Choose Allow, not Always Allow: that would let any program on this Mac sign updates.
// The public key goes in Sources/GroveCore/Updates.swift.
import CryptoKit
import Foundation

let item = "Grove release signing key"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func security(_ arguments: [String], input: String? = nil) -> (status: Int32, output: String) {
    let process = Process(), output = Pipe(), stdin = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = stdin
    do { try process.run() } catch { fail("Couldn't run security: \(error.localizedDescription)") }
    if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
    try? stdin.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

let exists = security(["find-generic-password", "-s", item]).status == 0
let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "create" where arguments.count == 1:
    guard !exists else { fail("There's already a “\(item)” in the keychain. A new one would lock out every Grove that trusts the old one.") }
    let key = Curve25519.Signing.PrivateKey()
    // Sent as input, because other programs can see a command's arguments. -T "" trusts no program, so macOS always asks.
    let command = "add-generic-password -a grove -s \"\(item)\" -j \"Signs Grove's updates. Keep a copy somewhere safe.\" -T \"\" -w \(key.rawRepresentation.base64EncodedString())\n"
    guard security(["-i"], input: command).status == 0, security(["find-generic-password", "-s", item]).status == 0 else { fail("The keychain didn't accept the key.") }
    print("Public key: \(key.publicKey.rawRepresentation.base64EncodedString())")

case "sign" where arguments.count == 3:
    let version = arguments[1], zip = URL(fileURLWithPath: arguments[2])
    guard exists else { fail("There's no “\(item)” in the keychain.") }
    guard let source = try? String(contentsOfFile: "Sources/GroveCore/Updates.swift", encoding: .utf8) else { fail("Run this from the project folder.") }
    guard let file = try? Data(contentsOf: zip) else { fail("Can't read \(zip.path).") }
    let answer = security(["find-generic-password", "-s", item, "-w"])
    guard answer.status == 0, let raw = Data(base64Encoded: answer.output), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
        fail("The key couldn't be read. Choose Allow when macOS asks.")
    }
    guard source.contains("\"\(key.publicKey.rawRepresentation.base64EncodedString())\"") else { fail("This isn't the key Grove trusts, so Grove would refuse the update.") }
    // The same text as Updater.signedText. The version is part of it, so an old release can't pass for a new one.
    let digest = SHA256.hash(data: file).map { String(format: "%02x", $0) }.joined()
    let signature = try key.signature(for: Data("Grove \(version) sha256:\(digest)".utf8))
    try Data((signature.base64EncodedString() + "\n").utf8).write(to: URL(fileURLWithPath: zip.path + ".sig"))
    print("Signed \(zip.lastPathComponent)")

default: fail("Usage: swift scripts/sign-release.swift create | sign VERSION ZIP")
}
