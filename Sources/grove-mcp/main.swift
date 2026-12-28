import Foundation
import GroveCore

// Lets AI agents read a repository, stage changes and resolve conflicts through Grove's git code.
// Messages are JSON-RPC, one per line, on stdin and stdout. Nothing else may be printed to stdout.

let usage = """
    grove-mcp: Grove's tools for AI agents, as an MCP server over stdio.

    Usage: grove-mcp [--repo PATH]...

      --repo PATH   Only allow this repository. Repeat it to allow several; the first is the default.
                    Without it, the default is the folder the server starts in, and agents can
                    name any other repository.
    """

var allowed: [String] = []
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    switch arguments.removeFirst() {
    case "--repo" where !arguments.isEmpty: allowed.append(arguments.removeFirst())
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        exit(2)
    }
}

let tools: Toolbox
do {
    tools = try await Toolbox(allowed: allowed)
} catch {
    FileHandle.standardError.write(Data("grove-mcp: \(error.localizedDescription)\n".utf8))
    exit(1)
}
await Server(tools: tools).run()
