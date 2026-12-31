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

    static func makeServer(pool: SandboxPool, activity: SandboxToolActivity, filPairing: FilPairing? = nil) async -> Server {
        let server = Server(
            name: "pico-sandbox",
            version: "0.1.0-spike",
            instructions: instructions,
            capabilities: .init(tools: .init(listChanged: false))
        )
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: filPairing == nil ? tools : tools + [openFil])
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
                let arguments = params.arguments ?? [:]
                let content: [Tool.Content]
                switch params.name {
                case "share_file":
                    content = try await shareFile(arguments, account: account, pool: pool)
                case "fil":
                    let result = try await FilTools.call(arguments) { body in
                        try await pool.filRequest(account, body: body)
                    }
                    content = [.text(text: result)]
                case "fil_open":
                    guard let filPairing, arguments.count == 1, let code = arguments["code"]?.stringValue else {
                        throw MCPError.invalidParams("Use a pairing code from Open Fil in the Pico Sandbox Mac app.")
                    }
                    try await pool.openFil(account, window: filPairing, code: code)
                    content = [.text(text: "Fil is open on the server Mac. Close the window when you’re done.")]
                default:
                    content = [.text(text: try await call(params.name, arguments: arguments, account: account, pool: pool))]
                }
                log("[\(account.name)] \(params.name) in \(ContinuousClock.now - start)")
                return CallTool.Result(content: content, isError: false)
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
                arguments: ["/bin/sh", "-c", readScript, "pico-read", path, String(lines.lowerBound), String(lines.upperBound)],
                workingDirectory: "/root",
                timeoutSeconds: 30)
            guard result.exitCode == 0 else { throw SpikeError(result.stderr.isEmpty ? "Can't read \(path)." : result.stderr) }
            // The first line is the file's line count.
            let output = result.stdout
            let newline = output.firstIndex(of: "\n") ?? output.endIndex
            guard let count = Int(output[..<newline]) else { throw SpikeError("Can't read \(path).") }
            let text = newline == output.endIndex ? "" : String(output[output.index(after: newline)...])
            return try FileTools.readReply(
                text, first: lines.lowerBound,
                requested: arguments["limit"] == nil ? nil : lines.upperBound - lines.lowerBound + 1,
                totalLines: count, path: path)

        case "edit_file":
            let path = try absolutePath(arguments)
            let edits = try FileTools.edits(from: arguments)
            return try await pool.editFile(account, path: path, maxBytes: maxFileBytes) { text in
                try FileTools.apply(edits, to: text, path: path)
            }

        case "grep":
            let pattern = try string("pattern", in: arguments)
            let path = try absolutePath(arguments, default: "/root")
            let limit = min(max(arguments["limit"]?.intValue ?? 100, 1), 1000)
            let context = min(max(arguments["context"]?.intValue ?? 0, 0), 20)
            // Hidden files, but not .git's insides, which fd skips too.
            var options = ["--no-config", "--json", "--line-number", "--color=never", "--hidden", "--glob=!.git"]
            if arguments["ignore_case"]?.boolValue == true { options.append("--ignore-case") }
            if arguments["literal"]?.boolValue == true { options.append("--fixed-strings") }
            if var glob = arguments["glob"]?.stringValue {
                let negated = glob.hasPrefix("!")
                if negated { glob.removeFirst() }
                while glob.hasPrefix("./") { glob.removeFirst(2) }
                options += ["--glob", (negated ? "!" : "") + glob]
            }
            if context > 0 { options += ["--context", String(context)] }
            // head stops ripgrep early on a large tree; the host keeps at most 1 MiB anyway.
            let result = try await pool.run(
                account,
                arguments: ["/bin/sh", "-c", FileTools.grepScript, "pico-grep", path] + options + ["--", pattern],
                workingDirectory: "/root",
                timeoutSeconds: 60)
            if let reply = FileTools.grepReply(
                result.stdout, folder: path, limit: limit, context: context, timedOut: result.timedOut) { return reply }
            let errors = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard errors.isEmpty else { throw SpikeError(errors) }
            return "No matches found."

        case "find":
            let pattern = try string("pattern", in: arguments)
            let path = try absolutePath(arguments, default: "/root")
            let limit = min(max(arguments["limit"]?.intValue ?? 1000, 1), 5000)
            let result = try await pool.run(
                account, arguments: FileTools.findArguments(pattern: pattern, path: path, limit: limit),
                workingDirectory: "/root", timeoutSeconds: 60)
            let errors = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.exitCode == 0 || errors.isEmpty else { throw SpikeError(errors) }
            return FileTools.findReply(result.stdout, limit: limit, timedOut: result.timedOut)

        case "list_files":
            let path = try absolutePath(arguments, default: "/root")
            let limit = min(max(arguments["limit"]?.intValue ?? 500, 1), 5000)
            let result = try await pool.run(
                account, arguments: ["/bin/sh", "-c", FileTools.listScript, "pico-list", path, String(limit + 1)],
                workingDirectory: "/root", timeoutSeconds: 60)
            guard result.exitCode == 0 else { throw SpikeError(result.stderr.isEmpty ? "Can't list \(path)." : result.stderr) }
            return FileTools.listReply(result.stdout, limit: limit)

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

    /// The one tool whose result holds more than text. The caption is for the chat, which reads
    /// it from the call's arguments.
    private static func shareFile(_ arguments: [String: Value], account: Account, pool: SandboxPool) async throws -> [Tool.Content] {
        let path = try absolutePath(arguments)
        let data = try await pool.copyOutFile(account, path: path, maxBytes: FileTools.maxShareBytes)
        return FileTools.sharedContent(path: path, data: data)
    }

    private static func string(_ key: String, in arguments: [String: Value]) throws -> String {
        guard let value = arguments[key]?.stringValue else { throw MCPError.invalidParams("Missing \(key).") }
        return value
    }

    private static func absolutePath(_ arguments: [String: Value], default fallback: String? = nil) throws -> String {
        let path = try fallback.map { arguments["path"]?.stringValue ?? $0 } ?? string("path", in: arguments)
        guard path.hasPrefix("/") else { throw MCPError.invalidParams("path must be absolute, such as /root/notes.txt.") }
        return path
    }

    /// Runs command `$2` with /bin/sh, limited to `$1` seconds, and prints the end of its output.
    ///
    /// timeout(1) puts the command in its own process group and sends the group TERM at the
    /// limit, but it sends KILL only while the command's shell is still running: a worker that
    /// ignores TERM outlives a shell that died. So once the limit is hit, whatever is left of the
    /// group is killed here.
    ///
    /// The command's stdout and stderr go to files in /tmp/pico-run. Each is printed whole when it
    /// fits `FileTools.maxLines` and `maxBytes`. Otherwise its end is printed, where errors are,
    /// with a line naming the file that keeps all of it; the newest 20 such files stay. With
    /// under 100 MB free the output isn't kept, so a command can still free space on a full disk.
    static let runSupervisor = """
        dir=/tmp/pico-run id=$(date +%Y%m%d-%H%M%S)-$$
        out=$dir/$id.stdout err=$dir/$id.stderr
        if [ "$(df -Pk /tmp 2>/dev/null | awk 'NR == 2 { print $4 }')" -gt 102400 ] 2>/dev/null \\
            && mkdir -p "$dir" 2>/dev/null && : >"$out" 2>/dev/null && : >"$err" 2>/dev/null; then
            # Readers opened first keep the output if the command deletes these files, as
            # rm -rf /tmp/* does. The command doesn't get them.
            exec 3<"$out" 4<"$err"
            timeout -k 5 "$1" /bin/sh -c "$2" >"$out" 2>"$err" 3<&- 4<&- & group=$!
        else
            out= err=
            timeout -k 5 "$1" /bin/sh -c "$2" & group=$!
        fi
        wait "$group"; status=$?
        if [ "$status" -eq 124 ] || [ "$status" -eq 137 ]; then kill -9 -"$group" 2>/dev/null; fi
        lines() { n=$(wc -l <"$1"); [ -s "$1" ] && [ "$(tail -c 1 "$1" | wc -l)" -eq 0 ] && n=$((n + 1)); echo "$n"; }
        show() {
            if [ "$(wc -c <"$1")" -le \(FileTools.maxBytes) ] && [ "$(lines "$1")" -le \(FileTools.maxLines) ]; then
                cat "$1"; rm -f "$1"; return
            fi
            tail -n \(FileTools.maxLines) "$1" | tail -c \(FileTools.maxBytes) >"$1.end"
            cat "$1.end"
            printf '\\n[Showing the last %s of %s lines. Full output: %s]\\n' "$(lines "$1.end")" "$(lines "$1")" "$1"
            rm -f "$1.end"
        }
        if [ -n "$out" ]; then
            [ -e "$out" ] || { mkdir -p "$dir" && cat <&3 >"$out"; } 2>/dev/null
            [ -e "$err" ] || { mkdir -p "$dir" && cat <&4 >"$err"; } 2>/dev/null
            exec 3<&- 4<&-
            show "$out"; show "$err" >&2
            ls -1t "$dir" | tail -n +21 | while read -r name; do rm -f "$dir/$name"; done
        fi
        exit "$status"
        """

    /// Prints the line count of file `$1`, then lines `$2` through `$3`, at most
    /// `FileTools.readBytes` of them.
    static let readScript = """
        [ -e "$1" ] || { echo "No such file: $1" >&2; exit 1; }
        [ -f "$1" ] || { echo "Not a file: $1" >&2; exit 1; }
        awk 'END { print NR }' <"$1" && sed -n "$2,$3p" <"$1" | head -c \(FileTools.readBytes)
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

    static let openFil = Tool(
        name: "fil_open",
        description: """
            Show this account’s entire Fil workspace on the server Mac. Only use a code the person \
            just copied from Pico Sandbox → Open Fil on that Mac. Anyone there can see and edit all canvases. \
            First use may download Fil and restart this account’s sandbox.
            """,
        inputSchema: schema(["code": .object(["type": "string", "description": "Single-use code from the Fil window."])],
                            required: ["code"]),
        annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true))

    static let tools: [Tool] = [
        Tool(
            name: "run",
            description: "Run a shell command (/bin/sh -c) in your Linux sandbox and return stdout, stderr and the exit code. The command is killed after timeout_seconds. Long output shows its last 2,000 lines or 50 KB, and the whole output is saved to a file in the sandbox.",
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
            description: "Read a text file in your sandbox. Shows up to 2,000 lines or 50 KB; for a longer file, continue with offset.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path."]),
                "offset": .object(["type": "integer", "minimum": 1, "description": "First line, from 1. Default 1."]),
                "limit": .object(["type": "integer", "minimum": 1, "maximum": 10000, "description": "Lines to read. Default 2000."]),
            ], required: ["path"]),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "edit_file",
            description: "Change a text file in your sandbox by replacing exact text. Each edit's old_text must match one place in the file exactly, including whitespace and line breaks, and edits must not overlap: all are matched against the file as it was. Put several changes to one file in one call.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path."]),
                "edits": .object([
                    "type": "array",
                    "minItems": 1,
                    "items": schema([
                        "old_text": .object(["type": "string", "description": "Text to replace. Must match one place in the file."]),
                        "new_text": .object(["type": "string", "description": "Text to put in its place."]),
                    ], required: ["old_text", "new_text"]),
                ]),
            ], required: ["path", "edits"]),
            annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false)),
        Tool(
            name: "grep",
            description: "Search the contents of files in your sandbox with ripgrep. Returns path:line: text for each match. Skips files that .gitignore lists. Shows up to limit matches or 50 KB; long lines are cut to 500 characters.",
            inputSchema: schema([
                "pattern": .object(["type": "string", "description": "A regular expression, or plain text with literal."]),
                "path": .object(["type": "string", "description": "Absolute path of a folder or file. Default /root."]),
                "glob": .object(["type": "string", "description": "Only files matching this, such as '*.py' (any depth) or 'src/**/*.ts' (from path)."]),
                "ignore_case": .object(["type": "boolean", "description": "Default false."]),
                "literal": .object(["type": "boolean", "description": "Match pattern as plain text. Default false."]),
                "context": .object(["type": "integer", "minimum": 0, "maximum": 20, "description": "Lines to show before and after each match. Default 0."]),
                "limit": .object(["type": "integer", "minimum": 1, "maximum": 1000, "description": "Most matches to show. Default 100."]),
            ], required: ["pattern"]),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "find",
            description: "Find files in your sandbox by name with fd. Returns absolute paths. Skips files that .gitignore lists. Shows up to limit results or 50 KB.",
            inputSchema: schema([
                "pattern": .object(["type": "string", "description": "A glob, such as '*.py' (names at any depth) or 'src/**/*.ts' (paths from path)."]),
                "path": .object(["type": "string", "description": "Absolute path of the folder to search. Default /root."]),
                "limit": .object(["type": "integer", "minimum": 1, "maximum": 5000, "description": "Most results to show. Default 1000."]),
            ], required: ["pattern"]),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "list_files",
            description: "List a folder in your sandbox, sorted by name, with / after each folder. Includes hidden files. Shows up to limit entries or 50 KB.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path of the folder. Default /root."]),
                "limit": .object(["type": "integer", "minimum": 1, "maximum": 5000, "description": "Most entries to show. Default 500."]),
            ], required: []),
            annotations: .init(readOnlyHint: true, openWorldHint: false)),
        Tool(
            name: "share_file",
            description: "Show the user a file you made in your sandbox, such as a chart, image, video, audio clip, PDF or CSV: it appears in the chat. Use it instead of describing the file. One file per call, up to 25 MB.",
            inputSchema: schema([
                "path": .object(["type": "string", "description": "Absolute path of the file, such as /root/chart.png."]),
                "caption": .object(["type": "string", "description": "Optional line to show with the file."]),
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
        FilTools.tool,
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
