import Foundation

public struct CommandResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data
    public var out: String { String(decoding: stdout, as: UTF8.self) }
    public var err: String { String(decoding: stderr, as: UTF8.self) }
    public var trimmed: String { out.trimmingCharacters(in: .whitespacesAndNewlines) }
}

public struct CommandError: LocalizedError, Sendable {
    public let command: String
    public let status: Int32
    public let message: String
    public var errorDescription: String? { message }

    public init(command: String, status: Int32, message: String) {
        self.command = command
        self.status = status
        self.message = message
    }
}

/// Runs child processes without blocking the caller. Output pipes are drained
/// concurrently so large diffs can never dead-lock the child.
public enum ProcessRunner {
    /// Apps launched from Finder get a minimal PATH, which breaks hooks, Git LFS
    /// and credential helpers. Add the usual install locations.
    public static let searchPath: [String] = {
        let home = NSHomeDirectory()
        let existing = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        return (existing + extra).filter { seen.insert($0).inserted }
    }()

    public static func locate(_ tool: String) -> String? {
        searchPath.map { "\($0)/\(tool)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    private final class Buffer: @unchecked Sendable {
        var out = Data()
        var err = Data()
    }

    public static func run(
        _ executable: String,
        _ arguments: [String],
        in directory: URL? = nil,
        environment: [String: String] = [:],
        stdin: Data? = nil,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        _ = ignoreSIGPIPE
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath.joined(separator: ":")
        env.merge(environment) { $1 }
        process.environment = env

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = stdin == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let group = DispatchGroup()
                let buffer = Buffer()
                group.enter()
                process.terminationHandler = { _ in group.leave() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    group.leave()
                    continuation.resume(throwing: error)
                    return
                }
                let queue = DispatchQueue.global(qos: .userInitiated)
                queue.async(group: group) {
                    buffer.out = outPipe.fileHandleForReading.readDataToEndOfFile()
                }
                queue.async(group: group) {
                    let handle = errPipe.fileHandleForReading
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        buffer.err.append(chunk)
                        onProgress?(String(decoding: chunk, as: UTF8.self))
                    }
                }
                if let stdin, let inPipe {
                    queue.async(group: group) {
                        try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                        try? inPipe.fileHandleForWriting.close()
                    }
                }
                group.notify(queue: queue) {
                    continuation.resume(returning: CommandResult(
                        status: process.terminationStatus, stdout: buffer.out, stderr: buffer.err))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
