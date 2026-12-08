import Darwin
import Foundation
import MCP
import Synchronization
import Testing
@testable import SandboxCore

/// Pico keeps an MCP event stream (GET /mcp) open for as long as it's connected. The server's
/// graceful shutdown waited for that stream to end, and the sandboxes only stop after the
/// server does, so quitting Pico Sandbox stalled while Pico was connected.
@Suite struct ServerShutdownTests {
    @Test func updateRestartClosesAdmissionWithoutInterruptingActiveCalls() {
        let activity = SandboxToolActivity()
        #expect(activity.beginCall())
        #expect(!activity.prepareForUpdate())
        #expect(activity.beginCall())
        activity.endCall()
        #expect(!activity.prepareForUpdate())
        activity.endCall()
        #expect(activity.prepareForUpdate())
        #expect(!activity.beginCall())
        activity.resumeAfterUpdateAttempt()
        #expect(activity.beginCall())
        #expect(activity.prepareForUpdate(interruptActiveCalls: true))
        #expect(!activity.beginCall())
        activity.endCall()
    }

    @Test func cancellingTheServerEndsAnOpenEventStream() async throws {
        let port = try freePort()
        let token = "test-token"
        let server = SandboxServer(port: port, token: token) {
            Server(name: "test", version: "1", capabilities: .init(tools: .init(listChanged: false)))
        }
        let (listening, listened) = AsyncStream.makeStream(of: Void.self)
        let running = Task { try await server.run { _ in listened.yield() } }
        for await _ in listening { break }

        let endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!
        func request(_ method: String, session: String?, body: [String: Any]?) throws -> URLRequest {
            var request = URLRequest(url: endpoint)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue("2025-11-25", forHTTPHeaderField: "MCP-Protocol-Version")
            if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
            if let body {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            return request
        }

        let initialize: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": [
                "protocolVersion": "2025-11-25", "capabilities": [String: Any](),
                "clientInfo": ["name": "test", "version": "1"],
            ],
        ]
        let (_, initialized) = try await URLSession.shared.data(for: request("POST", session: nil, body: initialize))
        let session = try #require((initialized as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id"))
        _ = try await URLSession.shared.data(for: request(
            "POST", session: session, body: ["jsonrpc": "2.0", "method": "notifications/initialized"]))

        // The event stream Pico holds open, with nothing to send.
        let (events, opened) = try await URLSession.shared.bytes(for: request("GET", session: session, body: nil))
        #expect((opened as? HTTPURLResponse)?.statusCode == 200)
        let reader = Task { for try await _ in events {} }
        defer { reader.cancel() }

        running.cancel()
        #expect(await finishes(running, within: .seconds(5)), "the server is still waiting for the event stream")
    }
}

/// Whether `task` finishes within `limit`. Doesn't wait for a task that hangs.
func finishes<T>(_ task: Task<T, any Error>, within limit: Duration) async -> Bool {
    let decided = Mutex(false)
    return await withCheckedContinuation { continuation in
        func decide(_ finished: Bool) {
            let first = decided.withLock { done in
                defer { done = true }
                return !done
            }
            if first { continuation.resume(returning: finished) }
        }
        Task { _ = await task.result; decide(true) }
        Task { try? await Task.sleep(for: limit); decide(false) }
    }
}

/// A loopback port nothing is listening on right now.
func freePort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SpikeError("socket failed: \(errno)") }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
            bind(fd, generic, length) == 0 && getsockname(fd, generic, &length) == 0
        }
    }
    guard bound else { throw SpikeError("bind failed: \(errno)") }
    return Int(UInt16(bigEndian: address.sin_port))
}
