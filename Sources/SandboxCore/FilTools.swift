import Foundation
import MCP

/// Fil runs inside the caller's guest. Its owner session is more powerful than this tool:
/// both discovery and dispatch must be constrained here, independently of the guest's catalogue.
enum FilTools {
    static let tool = Tool(
        name: "fil",
        description: """
            Work on Fil canvases, documents and slide pages in this account’s sandbox. \
            List available tools with action=list, then use action=describe with a name to see its inputs. \
            Use action=call with that name and arguments, e.g. create_canvas with {"name":"Draft"}. \
            These edits do not run models or spend credits. First use may download Fil and restart this account’s sandbox.
            """,
        inputSchema: [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "action": ["type": "string", "enum": ["list", "describe", "call"], "default": "list"],
                "name": ["type": "string", "description": "Fil tool name for describe or call."],
                "arguments": ["type": "object", "description": "Inputs for call, as shown by describe."],
                "offset": ["type": "integer", "minimum": 0, "description": "For list, start at this offset."],
                "limit": ["type": "integer", "minimum": 1, "maximum": 16, "default": 8],
            ],
        ],
        annotations: .init(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false))

    // Some otherwise free tools also accept paid operations. In particular, update_node can
    // run Cleanvoice. New upstream options must opt in here before a model can send them.
    private static let inputs: [String: Set<String>] = [
        "list_canvases": ["workspace_id", "query", "limit"],
        "create_canvas": ["name", "workspace_id"],
        "get_canvas": ["canvas_id", "page", "section", "query", "limit", "offset"],
        "add_prompt": ["canvas_id", "text", "name", "into", "note", "x", "y", "page"],
        "add_document": ["canvas_id", "name", "text", "table", "into", "note", "x", "y", "page"],
        "connect": ["canvas_id", "from", "to"],
        "update_node": ["canvas_id", "node_id", "name", "text", "note", "x", "y", "width", "height", "icon", "page"],
        "add_section": ["canvas_id", "name", "icon", "node_ids", "x", "y", "page", "width", "height", "padding"],
        "add_canvas_page": ["canvas_id", "name", "copy_of", "node_ids", "position"],
        "arrange": ["canvas_id", "groups"],
        "read_file": ["canvas_id", "node_id", "max_chars", "offset"],
        "write_file": ["canvas_id", "node_id", "text", "edits", "note"],
    ]

    static func call(_ arguments: [String: Value], send: @Sendable (Data) async throws -> Data) async throws -> String {
        let action = arguments["action"] ?? "list"
        if action == "list" {
            let offset = (arguments["offset"] ?? 0).intValue
            let limit = (arguments["limit"] ?? 8).intValue
            guard Set(arguments.keys).isSubset(of: ["action", "offset", "limit"]),
                  let offset, offset >= 0, let limit, (1...16).contains(limit) else {
                throw MCPError.invalidParams("For list, use an offset of 0 or more and a limit of 1 to 16.")
            }
            let tools = try await catalogue(send)
            let page = tools.dropFirst(offset).prefix(limit)
            var result: [String: Value] = ["tools": .array(page.map {
                ["name": .string($0.name), "title": .string($0.title ?? $0.name)]
            })]
            if page.endIndex < tools.count { result["nextOffset"] = .int(page.endIndex) }
            return try json(result)
        }
        guard let name = arguments["name"]?.stringValue, let allowed = inputs[name] else {
            throw MCPError.invalidParams("Choose a free Fil tool by name from action=list.")
        }
        if action == "describe", arguments.count == 2 {
            guard let tool = try await catalogue(send).first(where: { $0.name == name }) else {
                throw SpikeError("This version of Fil does not offer \(name).")
            }
            return try describe(tool, allowed: allowed)
        }
        guard action == "call", Set(arguments.keys).isSubset(of: ["action", "name", "arguments"]),
              let fields = (arguments["arguments"] ?? .object([:])).objectValue,
              Set(fields.keys).isSubset(of: allowed) else {
            throw MCPError.invalidParams("Use action=describe with name=\(name) to see the allowed inputs for call.")
        }
        let result: CallResult = try await rpc(
            "tools/call", params: ["name": .string(name), "arguments": .object(fields)], send: send)
        let text = result.content.filter { $0.type == "text" }.compactMap(\.text).joined(separator: "\n")
        guard !text.isEmpty else { throw SpikeError("Fil did not return a text result.") }
        let answer = visibleText(text)
        if result.isError == true {
            // Tool errors may contain private canvas text. Answer the caller without writing it to the server log.
            throw MCPError.invalidParams("Fil: \(answer)")
        }
        return answer
    }

    private static func catalogue(_ send: @Sendable (Data) async throws -> Data) async throws -> [Tool] {
        let result: ListTools.Result = try await rpc("tools/list", params: [:], send: send)
        return result.tools.filter { inputs[$0.name] != nil }
    }

    private static func describe(_ tool: Tool, allowed: Set<String>) throws -> String {
        guard let schema = tool.inputSchema.objectValue, let properties = schema["properties"]?.objectValue else {
            throw SpikeError("Fil returned an invalid tool schema.")
        }
        let fields = properties.filter { allowed.contains($0.key) }
        let required = schema["required"]?.arrayValue ?? []
        var description = tool.description ?? tool.name
        if tool.name == "update_node" {
            description = "Change a node’s text, name, note, layout or page, or adjust a section."
        }
        return try json([
            "name": .string(tool.name), "description": .string(description),
            "inputSchema": [
                "type": "object", "properties": .object(fields), "required": .array(required), "additionalProperties": false,
            ],
        ])
    }

    // Ignore screenshots, structured content and metadata: this bridge only returns Fil's text.
    private struct CallResult: Decodable {
        struct Part: Decodable {
            let type: String
            let text: String?
        }
        let content: [Part]
        let isError: Bool?
    }

    private struct Reply<Result: Decodable>: Decodable {
        let jsonrpc: String
        let id: Int
        let result: Result
        let error: Value?
    }

    private static func rpc<Result: Decodable>(
        _ method: String, params: [String: Value], send: @Sendable (Data) async throws -> Data
    ) async throws -> Result {
        let request: Value = ["jsonrpc": "2.0", "id": 1, "method": .string(method), "params": .object(params)]
        let body = try JSONEncoder().encode(request)
        guard body.count <= 64 << 10 else { throw MCPError.invalidParams("Fil requests are limited to 64 KiB.") }
        let data = try await send(body)
        guard data.count <= 4 << 20, let reply = try? JSONDecoder().decode(Reply<Result>.self, from: data),
              reply.jsonrpc == "2.0", reply.id == 1, reply.error == nil else {
            throw SpikeError("Fil did not return a valid reply. Check the canvas before retrying an edit.")
        }
        return reply.result
    }

    private static func json(_ value: [String: Value]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= SandboxTools.maxOutputCharacters else { throw SpikeError("Fil’s tool description is too large.") }
        return String(decoding: data, as: UTF8.self)
    }

    private static func visibleText(_ text: String) -> String {
        // A guest loopback link would open the user's own computer. Keep the canvas ID, but
        // omit signed download links and credentials from the model's context.
        let clean = text
            .replacingOccurrences(of: #"http://127\.0\.0\.1:\d+/#canvas/"#, with: "canvas ", options: .regularExpression)
            .replacingOccurrences(of: #"http://127\.0\.0\.1:\d+/(?:f|s|d|storage)/\S+"#, with: "[Fil file]", options: .regularExpression)
            .replacingOccurrences(of: #"fct_[\w-]{43}"#, with: "[Fil key]", options: .regularExpression)
        let limit = SandboxTools.maxOutputCharacters
        guard clean.utf8.count > limit else { return clean }
        return String(decoding: clean.utf8.prefix(limit - 64), as: UTF8.self) + "\n[Fil output truncated. Request a smaller range.]"
    }
}
