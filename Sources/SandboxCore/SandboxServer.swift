import Foundation
import HTTPTypes
import Hummingbird
import MCP
import NIOCore
import ServiceLifecycle
import Synchronization

/// Coordinates an updater restart with tool calls across all MCP sessions.
public final class SandboxToolActivity: Sendable {
    private struct State {
        var activeCalls = 0
        var restarting = false
    }

    private let state = Mutex(State())

    public init() {}

    func beginCall() -> Bool {
        state.withLock { state in
            guard !state.restarting else { return false }
            state.activeCalls += 1
            return true
        }
    }

    func endCall() {
        state.withLock { $0.activeCalls -= 1 }
    }

    /// Closes admission atomically with checking for active work, so a new command
    /// cannot slip in between the update confirmation and the application's shutdown.
    public func prepareForUpdate(interruptActiveCalls: Bool = false) -> Bool {
        state.withLock { state in
            guard state.activeCalls == 0 || interruptActiveCalls else { return false }
            state.restarting = true
            return true
        }
    }

    public func resumeAfterUpdateAttempt() {
        state.withLock { $0.restarting = false }
    }
}

/// What the app and the command-line tool run: the sandbox pool behind the MCP
/// server, until the calling task is cancelled.
public enum SandboxService {
    /// The data folder: kernels, images, account disks and the token.
    public static var defaultRoot: URL {
        URL.applicationSupportDirectory.appending(path: "PicoSandbox")
    }

    /// The defaults key Pico reads in its app group, and the JSON it expects there.
    public static let discoveryKey = "picoSandbox.discovery"

    public static func discoveryJSON(port: Int, token: String, status: String) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: ["version": 1, "port": port, "token": token, "status": status] as [String: Any],
            options: [.sortedKeys])
    }

    /// Serves until cancelled, then shuts down every sandbox cleanly. Calls `onListening`
    /// with the port and token once the server accepts connections. `networkPolicy` is asked
    /// on every new connection a sandbox makes, so changes apply at once.
    public static func serve(
        root: URL = defaultRoot, port: Int, idleSeconds: Int, maxRunning: Int,
        networkPolicy: @escaping @Sendable () -> NetworkPolicy = { .default },
        activity: SandboxToolActivity = SandboxToolActivity(),
        filPairing: FilPairing? = nil,
        onListening: @escaping @Sendable (_ port: Int, _ token: String) async -> Void
    ) async throws {
        let host = SandboxHost(
            root: root, baseImage: SandboxHost.defaultBaseImage, debugKernel: false, cpus: 2, memoryMiB: 1024,
            network: true, networkPolicy: networkPolicy)
        try await serve(host: host, port: port, idleSeconds: idleSeconds, maxRunning: maxRunning,
                        activity: activity, filPairing: filPairing, onListening: onListening)
    }

    static func serve(
        host: SandboxHost, port: Int, idleSeconds: Int, maxRunning: Int,
        activity: SandboxToolActivity = SandboxToolActivity(),
        filPairing: FilPairing? = nil,
        onListening: @escaping @Sendable (_ port: Int, _ token: String) async -> Void
    ) async throws {
        // The Host check compares against this port, so it has to be the one the server gets.
        guard (1...65_535).contains(port) else {
            throw SpikeError("Use a fixed port from 1 to 65535; Pico finds it in the discovery record.")
        }
        let token = newToken()
        let pool = try await SandboxPool(host: host, idleTimeout: .seconds(idleSeconds), maxRunning: maxRunning)
        let server = SandboxServer(port: port, token: token) {
            await SandboxTools.makeServer(pool: pool, activity: activity, filPairing: filPairing)
        }
        let served: Result<Void, Error>
        do {
            try await server.run { port in
                log("serving http://127.0.0.1:\(port)/mcp")
                await onListening(port, token)
            }
            served = .success(())
        } catch {
            served = .failure(error)
        }
        // Cancels the idle timers, stops every VM, and waits for shutdowns already under way.
        await pool.shutDownAll()
        try served.get()
    }

    /// A new bearer token for each launch, never stored. Pico re-reads the published token
    /// before every turn, so a new one makes it reconnect after the app restarts. Its MCP
    /// client doesn't start a new session when a server forgets the old one, so with a kept
    /// token every call would fail with "Session expired" until Pico itself restarted.
    static func newToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// MCP over streamable HTTP on 127.0.0.1, at `/mcp`, with one MCP session per
/// client. The request checks are the ones PicoXcodeBridge uses: no Origin
/// header, a loopback Host, and the bearer token, compared in constant time.
final class SandboxServer: Sendable {
    let port: Int
    let token: String
    let sessions: SessionStore

    /// `makeServer` makes the MCP server for each new session.
    init(port: Int, token: String, makeServer: @escaping @Sendable () async -> Server) {
        self.port = port
        self.token = token
        self.sessions = SessionStore(makeServer: makeServer)
    }

    /// How long a graceful shutdown may wait for responses still being written before the
    /// server cancels them. The sandboxes stop only after the server does.
    static let gracefulShutdownLimit = Duration.seconds(5)

    /// Listens until the task is cancelled, then shuts down gracefully, as PicoXcodeBridge does.
    func run(onListening: @escaping @Sendable (Int) async -> Void) async throws {
        let app = Application(
            responder: CallbackResponder { [self] (request: Request, _: BasicRequestContext) in
                await respond(to: request)
            },
            configuration: ApplicationConfiguration(address: .hostname("127.0.0.1", port: port)),
            onServerRunning: { channel in
                await onListening(channel.localAddress?.port ?? self.port)
            }
        )
        // The group runs in its own task so that cancelling `run` shuts the server down
        // gracefully instead of cancelling its connections mid-write.
        var configuration = ServiceGroupConfiguration(services: [app], logger: app.logger)
        configuration.maximumGracefulShutdownDuration = Self.gracefulShutdownLimit
        let group = ServiceGroup(configuration: configuration)
        let running = Task { try await group.run() }
        try await withTaskCancellationHandler {
            try await running.value
        } onCancel: { [sessions] in
            // Pico keeps each session's event stream open, and a graceful shutdown waits for
            // every response to end, so the sessions close first. That ends their streams.
            Task {
                await sessions.closeAll()
                await group.triggerGracefulShutdown()
            }
        }
    }

    func respond(to request: Request) async -> Response {
        if request.headers[.origin] != nil {
            return Self.error(.forbidden, "Requests with an Origin header are refused.")
        }
        guard let host = request.head.authority, Self.isLoopback(host, port: port) else {
            return Self.error(.misdirectedRequest, "Use http://127.0.0.1:\(port)/mcp.")
        }
        guard let authorization = request.headers[.authorization], Self.isAuthorized(authorization, token: token) else {
            var response = Self.error(.unauthorized, "Missing or wrong bearer token.")
            response.headers[.wwwAuthenticate] = "Bearer"
            return response
        }
        guard request.uri.path == "/mcp" else {
            return Self.error(.notFound, "The MCP endpoint is /mcp.")
        }

        var request = request
        let body: ByteBuffer
        do {
            body = try await request.collectBody(upTo: 8 << 20)
        } catch {
            return Self.error(.contentTooLarge, "The request body is too large.")
        }
        let mcpRequest = MCP.HTTPRequest(
            method: request.method.rawValue,
            headerFields: request.headers.map { ($0.name.rawName, $0.value) },
            body: body.readableBytes > 0 ? Data(buffer: body) : nil,
            path: request.uri.path)
        return Self.convert(await sessions.handle(mcpRequest))
    }

    private static func convert(_ response: MCP.HTTPResponse) -> Response {
        var fields = HTTPFields()
        for (name, value) in response.headers {
            if let name = HTTPField.Name(name) { fields[name] = value }
        }
        let status = HTTPTypes.HTTPResponse.Status(code: response.statusCode)
        if case .stream(let stream, _) = response {
            return Response(status: status, headers: fields, body: ResponseBody { writer in
                for try await chunk in stream {
                    try await writer.write(ByteBuffer(bytes: chunk))
                }
                try await writer.finish(nil)
            })
        }
        return Response(status: status, headers: fields, body: ResponseBody(byteBuffer: ByteBuffer(bytes: response.bodyData ?? Data())))
    }

    private static func error(_ status: HTTPTypes.HTTPResponse.Status, _ message: String) -> Response {
        let body = Data(#"{"error":"\#(message)"}"#.utf8)
        return Response(status: status, headers: [.contentType: "application/json"], body: ResponseBody(byteBuffer: ByteBuffer(bytes: body)))
    }

    static func isLoopback(_ host: String, port: Int) -> Bool {
        guard let colon = host.lastIndex(of: ":") else { return false }
        let name = host[..<colon].lowercased()
        return (name == "127.0.0.1" || name == "localhost") && Int(host[host.index(after: colon)...]) == port
    }

    static func isAuthorized(_ authorization: String, token: String) -> Bool {
        let parts = authorization.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer", !token.isEmpty else { return false }
        let lhs = Array(parts[1].utf8), rhs = Array(token.utf8)
        var difference = UInt8(truncatingIfNeeded: lhs.count ^ rhs.count)
        for index in 0..<max(lhs.count, rhs.count) {
            difference |= (index < lhs.count ? lhs[index] : 0) ^ (index < rhs.count ? rhs[index] : 0)
        }
        return difference == 0
    }
}

/// One MCP server and transport per `Mcp-Session-Id`, as in the MCP SDK's own
/// HTTP sample. A new session starts only with an `initialize` request.
actor SessionStore {
    private struct Session {
        let server: Server
        let transport: StatefulHTTPServerTransport
    }

    private struct FixedSessionID: SessionIDGenerator {
        let id: String
        func generateSessionID() -> String { id }
    }

    private let makeServer: @Sendable () async -> Server
    private var sessions: [String: Session] = [:]
    /// Set at shutdown. Pico renews a forgotten session, which would open a new event stream.
    private var closed = false

    init(makeServer: @escaping @Sendable () async -> Server) {
        self.makeServer = makeServer
    }

    /// Ends every session and its event streams, and refuses new ones.
    func closeAll() async {
        closed = true
        let open = sessions.values
        sessions.removeAll()
        for session in open { await session.transport.disconnect() }
        if !open.isEmpty { log("closed \(open.count) MCP sessions for shutdown") }
    }

    func handle(_ request: MCP.HTTPRequest) async -> MCP.HTTPResponse {
        if closed {
            return .error(statusCode: 503, .internalError("Pico Sandbox is shutting down."))
        }
        if let id = request.header(HTTPHeaderName.sessionID), let session = sessions[id] {
            let response = await session.transport.handleRequest(request)
            if request.method.uppercased() == "DELETE", response.statusCode == 200 {
                sessions.removeValue(forKey: id)
            }
            return response
        }
        if request.method.uppercased() == "POST", let body = request.body, Self.isInitialize(body) {
            let id = UUID().uuidString
            let transport = StatefulHTTPServerTransport(sessionIDGenerator: FixedSessionID(id: id))
            let server = await makeServer()
            do {
                try await server.start(transport: transport)
            } catch {
                await transport.disconnect()
                return .error(statusCode: 500, .internalError("Can't start a session: \(error)"))
            }
            sessions[id] = Session(server: server, transport: transport)
            let response = await transport.handleRequest(request)
            if case .error = response {
                sessions.removeValue(forKey: id)
                await transport.disconnect()
            }
            log("session \(id.prefix(8)) started (\(sessions.count) open)")
            return response
        }
        if request.header(HTTPHeaderName.sessionID) != nil {
            return .error(statusCode: 404, .invalidRequest("Session not found or expired."))
        }
        return .error(statusCode: 400, .invalidRequest("Missing \(HTTPHeaderName.sessionID) header."))
    }

    private static func isInitialize(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
        return object["method"] as? String == "initialize"
    }
}
