import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing
@testable import SandboxCore

@Suite struct FilRelayTests {
    @Test func acceptsOnlyThePairedOriginAndCookie() throws {
        var head = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/")
        head.headers.add(name: "Host", value: "127.0.0.1:1234")
        head.headers.add(name: "Cookie", value: "PicoFil=paired")
        func allowed(_ head: HTTPRequestHead) -> Bool {
            FilRelay.Request(head, port: 1234, token: "paired") != nil
        }
        #expect(allowed(head))
        for (name, value) in [
            ("Host", "localhost:1234"), ("Host", "127.0.0.1:1235"),
            ("Cookie", "PicoFil=other"), ("Cookie", "PicoFil=paired; PicoFil=other"),
            ("Cookie", "PicoFil= paired"), ("Cookie", "SomePicoFil=paired"), ("Origin", "null"), ("Origin", "http://127.0.0.1:1235"),
            ("Sec-Fetch-Site", "same-site"), ("Sec-Fetch-Site", "cross-site"),
            ("Transfer-Encoding", "chunked"), ("Content-Length", "2147483649"),
            ("Upgrade", "websocket"),
        ] {
            var invalid = head
            invalid.headers.replaceOrAdd(name: name, value: value)
            #expect(!allowed(invalid))
        }
        head.headers.add(name: "host", value: "127.0.0.1:1234")
        #expect(!allowed(head))
    }

    @Test func rejectsAnotherWindowBeforeConnectingToTheGuest() async throws {
        let relay = try await FilRelay.start(socketPath: "/no-such-guest")
        defer { relay.stop() }
        let other = try await FilRelay.start(socketPath: "/no-such-guest")
        defer { other.stop() }

        let url = try #require(URL(string: "http://127.0.0.1:\(relay.port)/"))
        for cookie in ["", "PicoFil=\(other.token)"] {
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            let (_, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 403)
        }
    }

    @Test func forwardsOneRequestWithoutPassingTheWindowCookie() async throws {
        try await withGuest { guest in
            try await guest.executeThenClose { input, output in
                var received = ByteBuffer()
                for try await chunk in input {
                    received.writeImmutableBuffer(chunk)
                    if received.readableBytesView.firstRange(of: Array("\r\n\r\nhello".utf8)) != nil { break }
                }
                let request = String(decoding: received.readableBytesView, as: UTF8.self)
                #expect(request.contains("POST /auth/v1/local HTTP/1.1"))
                #expect(request.contains("Connection: close"))
                #expect(!request.lowercased().contains("cookie"))
                #expect(request.hasSuffix("\r\n\r\nhello"))
                try await output.write(ByteBuffer(string: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"))
            }
        } browser: { relay, client in
            try await client.executeThenClose { input, output in
                let request = "POST /auth/v1/local HTTP/1.1\r\nHost: 127.0.0.1:\(relay.port)\r\nCookie: PicoFil=\(relay.token)\r\nContent-Length: 5\r\n\r\nhello"
                try await output.write(ByteBuffer(string: request + "GET / HTTP/1.1\r\nHost: 127.0.0.1:\(relay.port)\r\n\r\n"))
                var received = ByteBuffer()
                for try await chunk in input { received.writeImmutableBuffer(chunk) }
                let response = String(decoding: received.readableBytesView, as: UTF8.self)
                #expect(response.contains("Content-Security-Policy: connect-src 'self'"))
                #expect(response.hasSuffix("\r\n\r\nOK"))
            }
        }
    }

    @Test func streamsALargeFileAndPreservesItsFinalBytes() async throws {
        let body = ByteBuffer(repeating: 0xA5, count: 2 * 1024 * 1024)
        try await withGuest { guest in
            try await guest.executeThenClose { input, _ in
                var requests = input.makeAsyncIterator()
                _ = try await requests.next()
                try await guest.channel.writeAndFlush(ByteBuffer(string: "HTTP/1.1 200 OK\r"))
                try await guest.channel.writeAndFlush(ByteBuffer(string: "\nContent-Length: \(body.readableBytes)\r\n\r\n"))
                try await guest.channel.writeAndFlush(body)
            }
        } browser: { relay, client in
            try await client.executeThenClose { input, output in
                let request = "GET /assets/script.js HTTP/1.1\r\nHost: 127.0.0.1:\(relay.port)\r\nCookie: PicoFil=\(relay.token)\r\n\r\n"
                try await output.write(ByteBuffer(string: request))
                var received = ByteBuffer()
                for try await chunk in input { received.writeImmutableBuffer(chunk) }
                let start = try #require(received.readableBytesView.firstRange(of: [13, 10, 13, 10])?.upperBound)
                received.moveReaderIndex(to: start)
                #expect(received == body)
            }
        }
    }

    @Test func realtimeUpgradesOnlyAfterApprovalAndStopsWithTheWindow() async throws {
        try await withGuest { guest in
            try await guest.executeThenClose { input, output in
                var parts = input.makeAsyncIterator()
                let head = try #require(try await parts.next())
                #expect(!String(decoding: head.readableBytesView, as: UTF8.self).contains("PicoFil"))
                try await output.write(ByteBuffer(string: "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"))
                let frame = try #require(try await parts.next())
                #expect(Array(frame.readableBytesView) == [0x81, 0x80, 1, 2, 3, 4])
                try await output.write(ByteBuffer(bytes: [0x81, 0]))
                #expect(try await parts.next() == nil)
            }
        } browser: { relay, client in
            try await client.executeThenClose { input, output in
                let host = "127.0.0.1:\(relay.port)"
                let request = [
                    "GET /realtime/v1/websocket?apikey=local HTTP/1.1", "Host: \(host)", "Origin: http://\(host)",
                    "Cookie: PicoFil=\(relay.token)", "Connection: Upgrade", "Upgrade: websocket",
                    "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==", "", "",
                ].joined(separator: "\r\n")
                try await output.write(ByteBuffer(string: request))
                var parts = input.makeAsyncIterator()
                let response = try #require(try await parts.next())
                #expect(String(decoding: response.readableBytesView, as: UTF8.self).hasPrefix("HTTP/1.1 101 "))
                try await output.write(ByteBuffer(bytes: [0x81, 0x80, 1, 2, 3, 4]))
                let frame = try #require(try await parts.next())
                #expect(Array(frame.readableBytesView) == [0x81, 0])
                relay.stop()
                #expect(try await parts.next() == nil)
            }
        }
    }

    private typealias Connection = NIOAsyncChannel<ByteBuffer, ByteBuffer>

    /// Real TCP and Unix-domain sockets, without a VM, provider keys, or network access.
    private func withGuest(
        _ guest: @escaping @Sendable (Connection) async throws -> Void,
        browser: (FilRelay, Connection) async throws -> Void
    ) async throws {
        let path = "/private/tmp/fil-test-\(UUID().uuidString).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let group = MultiThreadedEventLoopGroup.singleton
        let server = try await ServerBootstrap(group: group).bind(unixDomainSocketPath: path) { channel in
            channel.eventLoop.makeCompletedFuture { try Connection(wrappingChannelSynchronously: channel) }
        }
        let relay = try await FilRelay.start(socketPath: path)
        let mock = Task {
            try await server.executeThenClose { requests in
                for try await request in requests {
                    try await guest(request)
                    return
                }
            }
        }
        defer {
            relay.stop()
            server.channel.close(promise: nil)
            mock.cancel()
        }
        let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: relay.port) { channel in
            channel.eventLoop.makeCompletedFuture { try Connection(wrappingChannelSynchronously: channel) }
        }
        let timeout = client.channel.eventLoop.scheduleTask(in: .seconds(5)) { client.channel.close(promise: nil) }
        defer { timeout.cancel() }
        try await browser(relay, client)
        try await mock.value
    }
}
