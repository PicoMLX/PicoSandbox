import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// The private WebView and its guest agree on the same loopback origin. Only this
/// relay listens on the Mac. Each opening gets its own port and cookie, bound to one VM socket.
final class FilRelay: Sendable {
    let port: Int
    let token: String
    private let listener: Channel
    private let clients: Clients

    private typealias Browser = NIOAsyncChannel<HTTPServerRequestPart, ByteBuffer>
    private typealias Guest = NIOAsyncChannel<ByteBuffer, ByteBuffer>

    private init(port: Int, token: String, listener: Channel, clients: Clients) {
        self.port = port
        self.token = token
        self.listener = listener
        self.clients = clients
    }

    static func start(socketPath: String) async throws -> FilRelay {
        let clients = Clients()
        let token = SandboxService.newToken()
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture {
                    guard clients.admit(channel) else { throw ChannelError.ioOnClosedChannel }
                    var limits = NIOHTTPDecoderLimitConfiguration()
                    limits.maxHeaderFieldSize = 16 * 1024
                    limits.maxHeaderListSize = 32 * 1024
                    limits.maxHeaderFieldCount = 100
                    let decoder = HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes, limitConfiguration: limits)
                    try channel.pipeline.syncOperations.addHandler(
                        ByteToMessageHandler(decoder, maximumBufferSize: 64 * 1024), name: "request")
                    return try Browser(wrappingChannelSynchronously: channel)
                }
            }
        guard let port = server.channel.localAddress?.port else {
            server.channel.close(promise: nil)
            throw SpikeError("No port for the Fil browser.")
        }
        Task {
            defer { clients.stop() }
            try? await server.executeThenClose { inbound in
                try await withThrowingDiscardingTaskGroup { group in
                    for try await browser in inbound {
                        group.addTask {
                            try? await serve(browser, socketPath: socketPath, port: port, token: token)
                        }
                    }
                }
            }
        }
        return FilRelay(port: port, token: token, listener: server.channel, clients: clients)
    }

    func stop() {
        clients.stop()
        listener.close(promise: nil)
    }

    deinit { stop() }

    /// Closing the listener alone leaves established WebSockets and partial requests open.
    private final class Clients: Sendable {
        private let active = Mutex<[ObjectIdentifier: Channel]?>([:])

        func admit(_ channel: Channel) -> Bool {
            let id = ObjectIdentifier(channel)
            let admitted = active.withLock { channels in
                guard let count = channels?.count, count < 64 else { return false }
                channels?[id] = channel
                return true
            }
            if admitted {
                channel.closeFuture.whenComplete { [weak self] _ in
                    self?.active.withLock { $0?[id] = nil }
                }
            }
            return admitted
        }

        func stop() {
            let channels = active.withLock { active in
                defer { active = nil }
                return active ?? [:]
            }
            for channel in channels.values { channel.close(promise: nil) }
        }
    }

    /// Issue only one HTTP request per connection. The guest never receives the
    /// browser's capability, and a pipelined second request is never forwarded.
    struct Request {
        let bytes: ByteBuffer
        let websocket: Bool

        init?(_ head: HTTPRequestHead, port: Int, token: String) {
            let host = "127.0.0.1:\(port)"
            let headers = head.headers
            guard head.version == .http1_1,
                  [.GET, .HEAD, .POST, .PUT, .PATCH, .DELETE, .OPTIONS].contains(head.method),
                  head.uri.hasPrefix("/"), !head.uri.hasPrefix("//"),
                  headers["host"] == [host],
                  headers["origin"].isEmpty || headers["origin"] == ["http://\(host)"],
                  headers["sec-fetch-site"].isEmpty || headers["sec-fetch-site"] == ["same-origin"]
                    || headers["sec-fetch-site"] == ["none"],
                  headers["cookie"].count == 1, let cookie = headers.first(name: "cookie"),
                  !headers.contains(name: "transfer-encoding"), !headers.contains(name: "expect"),
                  headers["content-length"].count <= 1,
                  let length = Int(headers.first(name: "content-length") ?? "0"),
                  (0...(2 << 30)).contains(length) else { return nil } // Fil storage accepts up to 2 GiB.

            let credentials = cookie.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("PicoFil=") }
            guard credentials.count == 1,
                  credentials[0].utf8.count == "PicoFil=".utf8.count + token.utf8.count,
                  SandboxServer.isAuthorized("Bearer " + credentials[0].dropFirst("PicoFil=".count), token: token)
            else { return nil }

            websocket = headers.contains(name: "upgrade")
            if websocket {
                guard head.method == .GET, length == 0, !headers["origin"].isEmpty,
                      head.uri.split(separator: "?", maxSplits: 1).first == "/realtime/v1/websocket",
                      headers["upgrade"].map({ $0.lowercased() }) == ["websocket"],
                      headers[canonicalForm: "connection"].contains(where: { $0.lowercased() == "upgrade" }),
                      headers["sec-websocket-version"] == ["13"],
                      headers["sec-websocket-key"].count == 1 else { return nil }
            }

            var buffer = ByteBuffer(string: "\(head.method.rawValue) \(head.uri) HTTP/1.1\r\n")
            for (name, value) in headers {
                switch name.lowercased() {
                case "cookie", "connection", "proxy-connection", "proxy-authorization", "te", "trailer", "keep-alive":
                    continue
                default: buffer.writeString("\(name): \(value)\r\n")
                }
            }
            buffer.writeString(websocket ? "Connection: Upgrade\r\n\r\n" : "Connection: close\r\n\r\n")
            bytes = buffer
        }
    }

    private static func serve(_ client: Browser, socketPath: String, port: Int, token: String) async throws {
        try await client.executeThenClose { input, output in
            let deadline = client.channel.eventLoop.scheduleTask(in: .seconds(10)) { client.channel.close(promise: nil) }
            defer { deadline.cancel() }
            var incoming = input.makeAsyncIterator()
            guard case .head(let head)? = try await incoming.next(),
                  let request = Request(head, port: port, token: token) else {
                try await output.write(ByteBuffer(string: "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"))
                return
            }
            deadline.cancel()
            let guest: Guest
            do {
                guest = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(5))
                    .connect(unixDomainSocketPath: socketPath) { channel in
                        channel.eventLoop.makeCompletedFuture {
                            try Guest(wrappingChannelSynchronously: channel)
                        }
                    }
            } catch {
                try await output.write(ByteBuffer(string: "HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"))
                return
            }
            client.channel.closeFuture.whenComplete { _ in guest.channel.close(promise: nil) }
            try await guest.executeThenClose { responses, send in
                let timeout = client.channel.eventLoop.scheduleTask(in: .minutes(5)) { client.channel.close(promise: nil) }
                defer { timeout.cancel() }
                try await send.write(request.bytes)
                requestBody: while true {
                    switch try await incoming.next() {
                    case .body(let chunk): try await send.write(chunk)
                    case .end: break requestBody
                    case .head, nil: return
                    }
                }

                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        defer { client.channel.close(promise: nil) }
                        try await forward(responses, to: client.channel, port: port, websocket: request.websocket, timeout: timeout)
                    }
                    if request.websocket {
                        defer { guest.channel.close(promise: nil) }
                        while case .body(let frame)? = try await incoming.next() { try await send.write(frame) }
                        group.cancelAll()
                    }
                }
            }
        }
    }

    /// Keep the guest's framing, including streaming downloads. Apply a second
    /// policy alongside Fil's own policy before sending the headers to WebKit.
    private static func forward(
        _ responses: NIOAsyncChannelInboundStream<ByteBuffer>, to channel: Channel,
        port: Int, websocket: Bool, timeout: Scheduled<Void>
    ) async throws {
        var replies = responses.makeAsyncIterator()
        var response = ByteBuffer()
        while response.readableBytes < 8192, var part = try await replies.next() {
            response.writeBuffer(&part)
            if response.readableBytesView.firstRange(of: [13, 10]) != nil { break }
        }
        guard let end = response.readableBytesView.firstRange(of: [13, 10])?.upperBound, end <= 8192,
              let line = response.readString(length: end), line.hasPrefix("HTTP/1.1 ") else { return }
        if line.hasPrefix("HTTP/1.1 1") {
            guard websocket, line.hasPrefix("HTTP/1.1 101 ") else { return }
            try await upgrade(channel)
            timeout.cancel()
        }
        var first = ByteBuffer(string: line)
        first.writeString("Content-Security-Policy: connect-src 'self' ws://127.0.0.1:\(port) blob: data:; form-action 'self'; base-uri 'self'\r\n")
        first.writeBuffer(&response)
        // Wait for the socket to flush before closing even when WebKit is reading slowly.
        try await channel.writeAndFlush(first)
        while let part = try await replies.next() { try await channel.writeAndFlush(part) }
    }

    /// Only after Fil accepts a realtime upgrade can the browser send raw frames.
    /// Install the adapter first, since removing the decoder may release buffered bytes.
    private static func upgrade(_ channel: Channel) async throws {
        try await channel.eventLoop.submit {
            let pipeline = channel.pipeline.syncOperations
            let decoder = try pipeline.context(name: "request").handler
            try pipeline.addHandler(Frames(), position: .after(decoder))
            return pipeline.removeHandler(name: "request")
        }.flatMap { $0 }.get()
    }

    private final class Frames: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = HTTPServerRequestPart

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            context.fireChannelRead(wrapInboundOut(.body(unwrapInboundIn(data))))
        }
    }
}
