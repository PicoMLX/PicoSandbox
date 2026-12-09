import Foundation
import MCP

/// The MCP tools Pico sees. One sandbox per Pico account, created on first
/// use, so there are no tools to create, list or pick machines.
///
/// Every `tools/call` must carry the Pico account in `_meta["pico.ai/user"]`.
/// The server trusts it as routing data because only Pico holds the token; a
/// call without it is rejected, and there is no shared default sandbox.
enum SandboxTools {
    static let accountKey = "pico.ai/user"
    static let maxOutputCharacters = 64_000
    static let maxFileBytes = 4 << 20

    static let instructions = """
        A Linux computer (Ubuntu 24.04) for this Pico account only. It keeps its files between \
        commands and between chats. Commands run as root in /root. It reaches the hosts this Mac \
        allows (by default package sources such as Ubuntu, PyPI, npm and GitHub) over HTTP and \
        HTTPS; a refused host answers 403 and names the setting to change.
        """

    static func makeServer(pool: SandboxPool, activity: SandboxToolActivity) async -> Server {
        let server = Server(
            name: "pico-sandbox",
            version: "0.1.0-spike",
            instructions: instructions,
            capabilities: .init(tools: .init(listChanged: false))
        )
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: tools)
        }
        await server.withMethodHandler(CallTool.self) { params in
            guard let userID = params._meta?[accountKey]?.stringValue, !userID.isEmpty else {
                log("rejected \(params.name): no account in _meta")
                throw MCPError.invalidParams("This sandbox needs the Pico account in _meta[\"\(accountKey)\"].")
            }
            let account = Account.forPicoUser(userID)
            guard activity.beginCall() else {
                return CallTool.Result(content: [.text(text: "Pico Sandbox is restarting for an update. Retry when it reconnects.")], isError: true)
            }
            defer { activity.endCall() }
            let start = ContinuousClock.now
            do {
                let text = try await call(params.name, arguments: params.arguments ?? [:], account: account, pool: pool)
                log("[\(account.name)] \(params.name) in \(ContinuousClock.now - start)")
                return CallTool.Result(content: [.text(text: text)], isError: false)
            } catch let error as MCPError {
                throw error
            } catch {
                log("[\(account.name)] \(params.name) failed: \(error)")
                return CallTool.Result(content: [.text(text: "\(error)")], isError: true)
            }
        }
        return server
    }

    private static func call(_ name: String, arguments: [String: Value], account: Account, pool: SandboxPool) async throws -> String {
        switch name {
        case "run":
            let command = try string("command", in: arguments)
            let timeout = min(max(arguments["timeout_seconds"]?.intValue ?? 60, 1), 600)
            let cwd = arguments["cwd"]?.stringValue ?? "/root"
            let result = try await pool.run(
                account,
                arguments: ["/bin/sh", "-c", runSupervisor, "pico-run", String(timeout), command],
                workingDirectory: cwd,
                timeoutSeconds: Int64(timeout + 15))
            var text = capped(result.stdout)
            if !result.stderr.isEmpty {
                text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "[stderr]\n" + capped(result.stderr)
            }
            if result.timedOut || result.exitCode == 124 || result.exitCode == 137 {
                text += (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "[timed out after \(timeout) s]"
            }
            return text + (text.isEmpty || text.hasSuffix("\n") ? "" : "\n") + "[exit \(result.exitCode)]"

        case "write_file":
            let path = try absolutePath(arguments)
            let content = try string("content", in: arguments)
            let data = Data(content.utf8)
            guard data.count <= maxFileBytes else { throw SpikeError("Files are limited to \(maxFileBytes >> 20) MB.") }
            try await pool.writeFile(account, path: path, contents: data)
            return "Wrote \(data.count) bytes to \(path)."

        case "read_file":
            let path = try absolutePath(arguments)
            let lines = lineRange(offset: arguments["offset"]?.intValue, limit: arguments["limit"]?.intValue)
            let result = try await pool.run(
                account,
                arguments: ["sed", "-n", "\(lines.lowerBound),\(lines.upperBound)p", "--", path],
                workingDirectory: "/root",
                timeoutSeconds: 30)
            guard result.exitCode == 0 else { throw SpikeError(result.stderr.isEmpty ? "Can't read \(path)." : result.stderr) }
            return result.stdout.isEmpty ? "(no lines from \(lines.lowerBound))" : capped(result.stdout)

        case "list_checkpoints":
            let checkpoints = try await pool.checkpoints(account)
            guard !checkpoints.isEmpty else { return "No checkpoints yet." }
            return checkpoints.map(\.id).joined(separator: "\n")

        case "create_checkpoint":
            let label = try string("label", in: arguments)
            _ = try Account(label)  // same rules: a-z, 0-9 and '-'
            try pool.host.requireFreeSpace()
            let checkpoint = try await pool.withStoppedDisk(account) { try $0.createCheckpoint(label: label) }
            return "Saved checkpoint \(checkpoint.id)."

        case "delete_checkpoint":
            let id = try string("checkpoint", in: arguments)
            try await pool.deleteCheckpoint(account, id: id)
            return "Deleted checkpoint \(id)."

        case "restore_checkpoint":
            let id = try string("checkpoint", in: arguments)
            let undo = try await pool.withStoppedDisk(account) { disk in
                try disk.restore(from: disk.checkpoint(id: id).url, undoLabel: "before-restore")
            }
            return "Restored \(id). The state before the restore is checkpoint \(undo.id)."

        case "reset_sandbox":
            let base = try await pool.baseSnapshot()
            let undo = try await pool.withStoppedDisk(account) { try $0.restore(from: base, undoLabel: "before-reset") }
            return "Reset to a fresh Ubuntu 24.04. The old disk is checkpoint \(undo.id)."

        default:
            throw MCPError.invalidParams("Unknown tool: \(name)")
        }
    }

    private static func string(_ key: String, in arguments: [String: Value]) throws -> String {
        guard let value = arguments[key]?.stringValue else { throw MCPError.invalidParams("Missing \(key).") }
        return value
    }

    private static func absolutePath(_ arguments: [String: Value]) throws -> String {
        let path = try string("path", in: arguments)
        guard path.hasPrefix("/") else { throw MCPError.invalidParams("path must be absolute, such as /root/notes.txt.") }
        return path
    }

    /// Runs command `$2` with /bin/sh, limited to `$1` seconds. timeout(1) puts the command in
    /// its own process group and sends the group TERM at the limit, but it sends KILL only while
    /// the command's shell is still running: a worker that ignores TERM outlives a shell that
    /// died. So once the limit is hit, whatever is left of the group is killed here.
    static let runSupervisor = """
        timeout -k 5 "$1" /bin/sh -c "$2" & group=$!
        wait "$group"; status=$?
        if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then kill -9 -"$group" 2>/dev/null; fi
        exit "$status"
        """

    /// The lines `read_file` returns: from `offset` (1-based), at most `limit` of them (2,000 by
    /// default, 10,000 at most). The last line stops at `Int.max` rather than overflowing, which
    /// would crash the app and every account's sandbox with it.
    static func lineRange(offset: Int?, limit: Int?) -> ClosedRange<Int> {
        let first = max(offset ?? 1, 1)
        let count = min(max(limit ?? 2000, 1), 10_000)
        let (last, overflow) = first.addingReportingOverflow(count - 1)
        return first...(overflow ? Int.max : last)
    }

    private static func capped(_ text: String) -> String {
        guard text.count > maxOutputCharacters else { return text }
        return String(text.prefix(maxOutputCharacters)) + "\n[\(text.count - maxOutputCharacters) more characters not shown]"
    }

    // MARK: Definitions

    static let tools: [Tool] = [
        Tool(
            name: "run",
            description: "Run a shell command (/bin/sh -c) in your Linux sandbox and return stdout, stderr and the exit code. The command is killed after timeout_seconds.",
            inputSchema: schema([
                "command": .object(["type": "string", "description": "The shell command."]),
                "timeout_seconds": .object(["type": "integer", "minimum": 1, "maximum": 600, "description": "Default 60."]),
                "cwd": .object(["type": "string", "description": "Working directory. Default /root."]),
            ], required: ["command"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)),
        Tool(
            name: "write_file",
            description: "Write text to a file in your sandbox, creating parent folders. Replaces an existing file.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path, such as /root/app.py."]),
                "content": .object(["type": "string"]),
            ], required: ["path", "content"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)),
        Tool(
            name: "read_file",
            description: "Read lines from a text file in your sandbox.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path."]),
                "offset": .object(["type": "integer", "minimum": 1, "description": "First line, from 1. Default 1."]),
                "limit": .object(["type": "integer", "minimum": 1, "maximum": 10000, "description": "Lines to read. Default 2000."]),
            ], required: ["path"]),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "list_checkpoints",
            description: "List the saved versions of your sandbox's disk.",
            inputSchema: schema([:], required: []),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "create_checkpoint",
            description: "Save the sandbox's whole disk as a version you can go back to. Running programs stop. The sandbox keeps its \(AccountDisk.maxCheckpoints) newest checkpoints; saving more removes the oldest, automatic before-restore and before-reset ones first.",
            inputSchema: schema([
                "label": .object(["type": "string", "description": "Lowercase letters, digits and '-'."]),
            ], required: ["label"]),
            annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: false)),
        Tool(
            name: "delete_checkpoint",
            description: "Delete a saved version of the sandbox's disk, which frees the space only it was keeping.",
            inputSchema: schema([
                "checkpoint": .object(["type": "string", "description": "An ID from list_checkpoints."]),
            ], required: ["checkpoint"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)),
        Tool(
            name: "restore_checkpoint",
            description: "Put the sandbox's disk back to a saved version. The current state is saved first, so this can be undone.",
            inputSchema: schema([
                "checkpoint": .object(["type": "string", "description": "An ID from list_checkpoints."]),
            ], required: ["checkpoint"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)),
        Tool(
            name: "reset_sandbox",
            description: "Start over from a fresh Ubuntu disk. The current disk is saved as a checkpoint first.",
            inputSchema: schema([:], required: []),
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)),
    ]

    private static func schema(_ properties: [String: Value], required: [String]) -> Value {
        .object([
            "type": "object",
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
            "additionalProperties": false,
        ])
    }
}
