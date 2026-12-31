import Foundation
import MCP
import Testing
@testable import SandboxCore

@Suite struct FilToolsTests {
    @Test func canModifyAnAccountsCanvases() {
        #expect(FilTools.tool.name == "fil")
        #expect(FilTools.tool.annotations.readOnlyHint == false)
        #expect(FilTools.tool.annotations.destructiveHint == true)
        #expect(FilTools.tool.annotations.idempotentHint == false)
    }

    private static func catalogue(_ body: Data) throws -> Data {
        let request = try JSONDecoder().decode(Value.self, from: body)
        let expected: Value = ["jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": .object([:])]
        #expect(request == expected)
        return Data("""
            {"jsonrpc":"2.0","id":1,"result":{"tools":[
              {"name":"generate","title":"Paid","inputSchema":{"type":"object"}},
              {"name":"create_canvas","title":"New canvas","inputSchema":{"type":"object","properties":{}}},
              {"name":"future_tool","title":"Unknown","inputSchema":{"type":"object"}},
              {"name":"update_node","title":"Change a node","inputSchema":{"type":"object",
                "properties":{"text":{"type":"string","maxLength":9000},"clean_now":{"type":"boolean"},"max_cents":{"type":"integer"}}}},
              {"name":"add_node","title":"Add a node","inputSchema":{"type":"object","properties":{
                "canvas_id":{"type":"string"},"kind":{"type":"string"},"format":{"type":"string"},"model":{"type":"string"}}}}
            ]}}
            """.utf8)
    }

    @Test func filtersBeforePaging() async throws {
        let first = try await FilTools.call(["limit": 1], send: Self.catalogue)
        let next = try await FilTools.call(["action": "list", "offset": 1], send: Self.catalogue)
        let page = try JSONDecoder().decode([String: Value].self, from: Data(first.utf8))
        #expect(page["nextOffset"] == 1)
        #expect(page["tools"] == [["name": "create_canvas", "title": "New canvas"]])
        let last = try JSONDecoder().decode([String: Value].self, from: Data(next.utf8))
        #expect(last["nextOffset"] == nil)
        let names = last["tools"]?.arrayValue?.compactMap { $0.objectValue?["name"]?.stringValue }
        #expect(names == ["update_node"])
    }

    @Test func describesOnlyTheInputsThisBridgeAccepts() async throws {
        let reply = try await FilTools.call(["action": "describe", "name": "update_node"], send: Self.catalogue)
        let tool = try JSONDecoder().decode(Tool.self, from: Data(reply.utf8))
        #expect(tool.inputSchema.objectValue?["properties"] == ["text": ["type": "string", "maxLength": 9000]])
    }

    @Test(arguments: [
        ["action": "list", "limit": 0],
        ["offset": -1],
        ["action": "describe", "name": "generate"],
        ["action": "call", "name": "createAgentKey"],
        ["action": "call", "name": "future_tool"],
        ["action": "call", "name": "update_node", "arguments": ["clean_now": true, "max_cents": 20]],
        ["action": "call", "name": "add_node", "arguments": ["kind": "image", "format": "slides"]],
        ["action": "call", "name": "add_node", "arguments": ["kind": "code", "format": "slides"]],
        ["action": "call", "name": "get_canvas", "headers": ["Authorization": "x"]],
        ["action": "call", "name": "get_canvas", "arguments": ["path": "/api/studio"]],
        ["action": "call", "name": "list_canvases", "arguments": "not an object"],
    ] as [[String: Value]])
    func rejectsInvalidInputBeforeStartingFil(_ input: [String: Value]) async {
        await #expect(throws: MCPError.self) {
            try await FilTools.call(input) { _ in
                Issue.record("An invalid request reached the guest.")
                return Data()
            }
        }
    }

    @Test func boundsTheEncodedRequestAndReturnedText() async throws {
        let text = String(repeating: "é", count: 32_768)
        await #expect(throws: MCPError.self) {
            try await FilTools.call(["action": "call", "name": "write_file", "arguments": ["text": .string(text)]]) { _ in
                Issue.record("Oversized request reached the guest.")
                return Data()
            }
        }
        let reply = try await FilTools.call(["action": "call", "name": "read_file"]) { _ in
            Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"\#(text)"}]}}"#.utf8)
        }
        #expect(reply.utf8.count <= SandboxTools.maxOutputCharacters)
        #expect(reply.hasSuffix("[Fil output truncated. Request a smaller range.]"))
    }

    @Test func sendsOnlyTheFixedEnvelopeAndReturnsTextWithoutSecrets() async throws {
        let fields: Value = ["name": "Draft \"1\""]
        let reply = try await FilTools.call(["action": "call", "name": "create_canvas", "arguments": fields]) { body in
            let request = try JSONDecoder().decode(Value.self, from: body)
            let expected: Value = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "create_canvas", "arguments": fields],
            ]
            #expect(request == expected)
            return Data("""
                {"jsonrpc":"2.0","id":1,"result":{"content":[
                  {"type":"text","text":"Made http://127.0.0.1:59002/#canvas/2768"},
                  {"type":"image","data":"private"},
                  {"type":"text","text":"http://127.0.0.1:59002/f/signed fct_\(String(repeating: "a", count: 43))"}
                ]}}
                """.utf8)
        }
        #expect(reply == "Made canvas 2768\n[Fil file] [Fil key]")
    }

    @Test(arguments: [
        "unavailable",
        #"{"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"unauthorized"}}"#,
        #"{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":"wrong response"}]}}"#,
        #"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#,
    ])
    func refusesInvalidReplies(_ response: String) async {
        await #expect(throws: SpikeError.self) {
            try await FilTools.call(["action": "call", "name": "list_canvases"]) { _ in Data(response.utf8) }
        }
    }

    @Test func guestToolErrorsAreNotSuccessfulEdits() async {
        await #expect(throws: MCPError.self) {
            try await FilTools.call(["action": "call", "name": "write_file"]) { _ in
                Data(#"{"jsonrpc":"2.0","id":1,"result":{"isError":true,"content":[{"type":"text","text":"Missing node"}]}}"#.utf8)
            }
        }
    }
}
