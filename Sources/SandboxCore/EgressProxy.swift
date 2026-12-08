import Containerization
import Darwin
import Foundation
import NIOCore
import NIOPosix

/// Which hosts sandboxes may reach. Whatever the mode, the proxy never connects to the Mac, the
/// local network, link-local addresses or ports other than 80 and 443.
public struct NetworkPolicy: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, CaseIterable {
        /// Every request is refused.
        case off
        /// Only hosts matching `allowedHosts`.
        case allowList
        /// Any public host.
        case anyPublicHost
    }

    public var mode: Mode
    /// Exact hosts (`pypi.org`) or wildcards for subdomains (`*.githubusercontent.com`, which
    /// doesn't match the apex). Matching ignores case and a trailing dot.
    public var allowedHosts: [String]

    public init(mode: Mode, allowedHosts: [String]) {
        self.mode = mode
        self.allowedHosts = allowedHosts
    }

    /// Where packages and code come from, for the tools in the image.
    public static let defaultAllowedHosts = [
        // Ubuntu packages (arm64 uses ports; the others for completeness)
        "ports.ubuntu.com", "archive.ubuntu.com", "security.ubuntu.com",
        // Python
        "pypi.org", "files.pythonhosted.org", "astral.sh",
        // JavaScript
        "registry.npmjs.org", "registry.yarnpkg.com", "nodejs.org",
        // GitHub, including release downloads and raw files
        "github.com", "*.github.com", "*.githubusercontent.com",
        // Rust and Go
        "crates.io", "static.crates.io", "index.crates.io", "static.rust-lang.org",
        "proxy.golang.org", "sum.golang.org",
        // Ruby and Java
        "rubygems.org", "repo.maven.apache.org", "repo1.maven.org",
    ]

    public static let `default` = NetworkPolicy(mode: .allowList, allowedHosts: defaultAllowedHosts)

    /// Whether the policy lets a sandbox reach `host` (before the address checks).
    public func permits(host: String) -> Bool {
        switch mode {
        case .off: return false
        case .anyPublicHost: return true
        case .allowList:
            let host = Self.normalized(host)
            return allowedHosts.contains { entry in
                let entry = Self.normalized(entry)
                if entry.hasPrefix("*.") {
                    return host.hasSuffix(String(entry.dropFirst(1))) && host.count > entry.count - 1
                }
                return !entry.isEmpty && host == entry
            }
        }
    }

    private static func normalized(_ host: String) -> String {
        var host = host.trimmingCharacters(in: .whitespaces).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }
}

/// The only way out of a sandbox: an HTTP(S) proxy on the Mac, one per running sandbox.
///
/// The VM has no network device. Containerization relays this proxy's Unix socket into the
/// guest at `guestSocketPath`, and a small forwarder in the guest (`guestForwarder`) listens
/// on `127.0.0.1:3128` and passes each connection through. Commands get the usual
/// `http_proxy`/`https_proxy` variables, so apt, pip, npm, git and curl use it.
///
/// - HTTPS goes through `CONNECT host:443`; the proxy never sees inside TLS.
/// - Plain HTTP (`GET http://host/…`) is forwarded on port 80, one request per connection.
/// - The proxy resolves names itself, checks every resolved address with `isAllowed` and
///   `routesToInternet`, and connects to the address it checked, so a name can't be pointed
///   somewhere else between the check and the connection.
/// - A public address can still belong to a device on one of the Mac's networks (a LAN with
///   public IPv6 addresses) or to a range a VPN routes into its tunnel. `routesToInternet`
///   asks the kernel which route it would take and refuses both. A full-tunnel VPN, whose
///   tunnel is the default route, and the router's own public IPv4 address stay reachable.
/// - Only ports 80 and 443 are allowed.
final class EgressProxy: Sendable {
    static let guestSocketPath = "/run/pico-proxy.sock"
    static let guestPort = 3128
    static let allowedPorts: Set<Int> = [80, 443]

    /// The variables that point command-line tools at the guest forwarder.
    static let guestEnvironment: [String] = {
        let url = "http://127.0.0.1:\(guestPort)"
        return ["http_proxy=\(url)", "https_proxy=\(url)", "HTTP_PROXY=\(url)", "HTTPS_PROXY=\(url)",
                "no_proxy=localhost,127.0.0.1,::1", "NO_PROXY=localhost,127.0.0.1,::1"]
    }()

    let account: String
    let socketPath: String
    private let channel: Channel
    /// Asked on every new connection, so a changed policy applies at once.
    private let policy: @Sendable () -> NetworkPolicy

    private init(account: String, socketPath: String, channel: Channel, policy: @escaping @Sendable () -> NetworkPolicy) {
        self.account = account
        self.socketPath = socketPath
        self.channel = channel
        self.policy = policy
    }

    /// Starts listening on a new Unix socket for `account`'s sandbox.
    static func start(account: String, policy: @escaping @Sendable () -> NetworkPolicy) async throws -> EgressProxy {
        // Unix socket paths are limited to 104 bytes, so not under Application Support.
        let folder = FileManager.default.temporaryDirectory.appending(path: "pico-sandbox")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let socketPath = folder.appending(path: "\(account).sock").path
        let server = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog, value: 64)
            .bind(unixDomainSocketPath: socketPath, cleanupExistingSocketFile: true) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        chmod(socketPath, 0o600)
        let proxy = EgressProxy(account: account, socketPath: socketPath, channel: server.channel, policy: policy)
        Task {
            try? await server.executeThenClose { inbound in
                try await withThrowingDiscardingTaskGroup { group in
                    for try await client in inbound {
                        group.addTask { await proxy.serve(client) }
                    }
                }
            }
        }
        return proxy
    }

    func stop() {
        channel.close(promise: nil)
        unlink(socketPath)
    }

    // MARK: One client connection

    private func serve(_ client: NIOAsyncChannel<ByteBuffer, ByteBuffer>) async {
        try? await client.executeThenClose { clientIn, clientOut in
            var iterator = clientIn.makeAsyncIterator()
            var head = ByteBuffer()
            var headerEnd: Int?
            while headerEnd == nil {
                guard var chunk = try await iterator.next() else { return }
                head.writeBuffer(&chunk)
                headerEnd = head.readableBytesView.firstRange(of: Array("\r\n\r\n".utf8))?.upperBound
                if headerEnd == nil, head.readableBytes > 64 * 1024 {
                    try await Self.reply(clientOut, 431, "Request headers too large.")
                    return
                }
            }
            let end = headerEnd! - head.readerIndex
            let headerText = head.readString(length: end) ?? ""
            var lines = headerText.components(separatedBy: "\r\n").filter { !$0.isEmpty }
            let requestLine = lines.isEmpty ? "" : lines.removeFirst()
            let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard parts.count == 3 else {
                try await Self.reply(clientOut, 400, "Malformed request.")
                return
            }
            let (method, target, version) = (parts[0], parts[1], parts[2])

            let host: String, port: Int
            var upstreamHead: ByteBuffer?
            if method == "CONNECT" {
                guard let (h, p) = Self.splitHostPort(target) else {
                    try await Self.reply(clientOut, 400, "CONNECT needs host:port.")
                    return
                }
                (host, port) = (h, p)
            } else {
                guard let url = URLComponents(string: target), url.scheme?.lowercased() == "http",
                      let h = url.host, !h.isEmpty else {
                    try await Self.reply(clientOut, 400, "Only http:// URLs and CONNECT are proxied.")
                    return
                }
                // An IPv6 literal keeps its brackets in the URL's host; getaddrinfo wants it bare.
                (host, port) = (h.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), url.port ?? 80)
                var path = url.percentEncodedPath.isEmpty ? "/" : url.percentEncodedPath
                if let query = url.percentEncodedQuery { path += "?" + query }
                let kept = lines.filter { line in
                    let name = line.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
                    return !["proxy-connection", "proxy-authorization", "connection", "keep-alive"].contains(name)
                }
                var buffer = ByteBuffer()
                buffer.writeString(([("\(method) \(path) \(version)")] + kept + ["Connection: close", "", ""]).joined(separator: "\r\n"))
                upstreamHead = buffer
            }

            guard Self.allowedPorts.contains(port) else {
                log("[\(account)] blocked \(host):\(port): port not allowed")
                try await Self.reply(clientOut, 403, "Only ports 80 and 443 are allowed.")
                return
            }
            let policy = policy()
            guard policy.permits(host: host) else {
                if policy.mode == .off {
                    log("[\(account)] blocked \(host):\(port): the network is off")
                    try await Self.reply(clientOut, 403, "The network is off for sandboxes on this Mac.")
                } else {
                    log("[\(account)] blocked \(host):\(port): not on the allowlist")
                    try await Self.reply(clientOut, 403,
                        "\(host) isn't on this Mac's sandbox allowlist. An admin can add it in Pico Sandbox's settings.")
                }
                return
            }
            let addresses = await Self.resolve(host: host, port: port)
            let localAddresses = Self.localAddresses()
            let publicAddresses = addresses.filter { Self.isAllowed($0, localAddresses: localAddresses) }
            guard !publicAddresses.isEmpty else {
                let reason = addresses.isEmpty ? "doesn't resolve" : "only private or local addresses"
                log("[\(account)] blocked \(host):\(port): \(reason)")
                try await Self.reply(clientOut, addresses.isEmpty ? 502 : 403,
                                     addresses.isEmpty ? "Can't resolve \(host)." : "\(host) is a private or local address.")
                return
            }
            guard let address = publicAddresses.first(where: Self.routesToInternet) else {
                log("[\(account)] blocked \(host):\(port): routes to a local network or a VPN")
                try await Self.reply(clientOut, 403, "\(host) is on a network this Mac is attached to, or behind its VPN.")
                return
            }

            let upstream: NIOAsyncChannel<ByteBuffer, ByteBuffer>
            do {
                upstream = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(10))
                    .connect(to: address) { channel in
                        channel.eventLoop.makeCompletedFuture {
                            try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                        }
                    }
            } catch {
                log("[\(account)] \(host):\(port) at \(address.ipAddress ?? "?"): connect failed")
                try await Self.reply(clientOut, 502, "Can't connect to \(host).")
                return
            }
            log("[\(account)] \(method == "CONNECT" ? "CONNECT" : method) \(host):\(port) via \(address.ipAddress ?? "?")")

            try await upstream.executeThenClose { upstreamIn, upstreamOut in
                if let upstreamHead {
                    try await upstreamOut.write(upstreamHead)
                } else {
                    var established = ByteBuffer()
                    established.writeString("HTTP/1.1 200 Connection Established\r\n\r\n")
                    try await clientOut.write(established)
                }
                if head.readableBytes > 0 { try await upstreamOut.write(head) }

                // Copy both ways. Whichever side closes first ends the connection.
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await chunk in upstreamIn { try await clientOut.write(chunk) }
                        clientOut.finish()
                    }
                    while let chunk = try await iterator.next() { try await upstreamOut.write(chunk) }
                    upstreamOut.finish()
                    group.cancelAll()
                }
            }
        }
    }

    private static func reply(_ out: NIOAsyncChannelOutboundWriter<ByteBuffer>, _ status: Int, _ message: String) async throws {
        let reason = [400: "Bad Request", 403: "Forbidden", 431: "Request Header Fields Too Large", 502: "Bad Gateway"][status] ?? "Error"
        var buffer = ByteBuffer()
        buffer.writeString("HTTP/1.1 \(status) \(reason)\r\nContent-Type: text/plain\r\nContent-Length: \(message.utf8.count + 1)\r\nConnection: close\r\n\r\n\(message)\n")
        try await out.write(buffer)
    }

    static func splitHostPort(_ target: String) -> (String, Int)? {
        if target.hasPrefix("["), let close = target.firstIndex(of: "]") {
            let host = String(target[target.index(after: target.startIndex)..<close])
            let rest = target[target.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
            return (host, port)
        }
        guard let colon = target.lastIndex(of: ":"), let port = Int(target[target.index(after: colon)...]) else { return nil }
        return (String(target[..<colon]), port)
    }

    // MARK: Addresses

    private static func resolve(host: String, port: Int) async -> [SocketAddress] {
        await Task.detached {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else { return [] }
            defer { freeaddrinfo(first) }
            var addresses: [SocketAddress] = []
            var entry: UnsafeMutablePointer<addrinfo>? = first
            while let info = entry {
                if let address = info.pointee.ai_addr {
                    switch Int32(address.pointee.sa_family) {
                    case AF_INET:
                        let v4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        addresses.append(SocketAddress(v4, host: host))
                    case AF_INET6:
                        let v6 = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                        addresses.append(SocketAddress(v6, host: host))
                    default:
                        break
                    }
                }
                entry = info.pointee.ai_next
            }
            return addresses
        }.value
    }

    /// The Mac's own addresses right now. A Mac often has a public IPv6 address, through which
    /// a sandbox could otherwise reach services listening on all interfaces.
    static func localAddresses() -> Set<[UInt8]> {
        var addresses: Set<[UInt8]> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return addresses }
        defer { freeifaddrs(first) }
        var entry: UnsafeMutablePointer<ifaddrs>? = first
        while let current = entry {
            if let address = current.pointee.ifa_addr, let bytes = rawBytes(address) {
                addresses.insert(bytes)
            }
            entry = current.pointee.ifa_next
        }
        return addresses
    }

    static func isAllowed(_ address: SocketAddress, localAddresses: Set<[UInt8]>) -> Bool {
        guard let bytes = bytes(of: address) else { return false }
        return isAllowed(bytes, localAddresses: localAddresses)
    }

    /// The address's network-order bytes: 4 for IPv4, 16 for IPv6.
    static func bytes(of address: SocketAddress) -> [UInt8]? {
        switch address {
        case .v4(let v4): withUnsafeBytes(of: v4.address.sin_addr) { Array($0) }
        case .v6(let v6): withUnsafeBytes(of: v6.address.sin6_addr) { Array($0) }
        default: nil
        }
    }

    // MARK: Routes

    /// The route the kernel picks for an address: its interface, and whether it goes through a
    /// router. An address the Mac reaches without a router is on a network it's attached to.
    struct Route: Equatable {
        var interfaceIndex: UInt16
        var viaGateway: Bool
    }

    /// Whether the Mac would reach `address` the way it reaches the internet. Asks the kernel
    /// on every connection, so it follows the Mac between networks.
    static func routesToInternet(_ address: SocketAddress) -> Bool {
        guard var bytes = bytes(of: address) else { return false }
        // An IPv4-mapped address (::ffff:a.b.c.d) is reached over IPv4.
        if bytes.count == 16, Array(bytes[0..<12]) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff] {
            bytes = Array(bytes[12..<16])
        }
        let any = [UInt8](repeating: 0, count: bytes.count)
        return isInternetRoute(route(to: bytes), defaultRoute: route(to: any, isDefault: true))
    }

    /// Only routes on the default route's interface, and through a router when the default route
    /// has one. A route without a router there is on-link: a device on the Mac's own network,
    /// even with a public IPv6 address. A route on another interface goes into a VPN's tunnel,
    /// or onto a second network. A full-tunnel VPN's default route is often the tunnel itself,
    /// with no router, and then everything through the tunnel counts as the internet.
    static func isInternetRoute(_ route: Route?, defaultRoute: Route?) -> Bool {
        guard let route, let defaultRoute, route.interfaceIndex == defaultRoute.interfaceIndex else { return false }
        return route.viaGateway || !defaultRoute.viaGateway
    }

    /// Asks the kernel's routing socket for the route to `bytes` (4 or 16 bytes), as
    /// `route -n get` does; with `isDefault`, for the default route of that family.
    static func route(to bytes: [UInt8], isDefault: Bool = false) -> Route? {
        let fd = socket(PF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addresses = socketAddressBytes(bytes)
        var which = RTA_DST
        if isDefault {
            // The default route is the one whose netmask is all zeros.
            addresses += socketAddressBytes([UInt8](repeating: 0, count: bytes.count))
            which |= RTA_NETMASK
        } else {
            // Asks the kernel to name the route's interface.
            var link = sockaddr_dl()
            link.sdl_len = UInt8(MemoryLayout<sockaddr_dl>.size)
            link.sdl_family = sa_family_t(AF_LINK)
            addresses += withUnsafeBytes(of: link) { Array($0) }
            which |= RTA_IFP
        }
        var header = rt_msghdr()
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + addresses.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_addrs = which
        header.rtm_pid = getpid()
        let sequence = Int32.random(in: 1...Int32.max)
        header.rtm_seq = sequence
        let message = withUnsafeBytes(of: header) { Array($0) } + addresses
        // Fails with ESRCH when there's no route at all.
        guard message.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == message.count else { return nil }

        // The socket also carries the system's other routing messages; skip to the answer.
        var reply = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = reply.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count >= MemoryLayout<rt_msghdr>.size else { return nil }
            let answer = reply.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard answer.rtm_pid == header.rtm_pid, answer.rtm_seq == sequence else { continue }
            guard answer.rtm_errno == 0 else { return nil }
            return Route(interfaceIndex: answer.rtm_index, viaGateway: answer.rtm_flags & RTF_GATEWAY != 0)
        }
    }

    /// A `sockaddr_in` or `sockaddr_in6` holding `bytes`. Both sizes are multiples of 4, the
    /// alignment the routing socket expects between addresses.
    private static func socketAddressBytes(_ bytes: [UInt8]) -> [UInt8] {
        if bytes.count == 4 {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: bytes) }
            return withUnsafeBytes(of: address) { Array($0) }
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        withUnsafeMutableBytes(of: &address.sin6_addr) { $0.copyBytes(from: bytes) }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    /// The policy, on the address's network-order bytes (4 for IPv4, 16 for IPv6).
    /// Only public unicast addresses that aren't the Mac's own are allowed.
    static func isAllowed(_ bytes: [UInt8], localAddresses: Set<[UInt8]>) -> Bool {
        if localAddresses.contains(bytes) { return false }
        if bytes.count == 4 { return isPublicIPv4(bytes) }
        guard bytes.count == 16 else { return false }
        // IPv4-mapped (::ffff:a.b.c.d) and the well-known NAT64 prefix (64:ff9b::/96) carry an
        // IPv4 address, which must pass the IPv4 rules and isn't one of the Mac's own.
        let mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
        let nat64: [UInt8] = [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]
        if Array(bytes[0..<12]) == mapped || Array(bytes[0..<12]) == nat64 {
            let v4 = Array(bytes[12..<16])
            return !localAddresses.contains(v4) && isPublicIPv4(v4)
        }
        // Otherwise only global unicast (2000::/3), without its special-purpose blocks.
        guard bytes[0] & 0xe0 == 0x20 else { return false }
        let first16 = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let second16 = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        if first16 == 0x2001 && second16 < 0x0200 { return false }     // 2001::/23 IETF special purpose, incl. Teredo
        if first16 == 0x2001 && second16 == 0x0db8 { return false }    // 2001:db8::/32 documentation
        if first16 == 0x2002 { return false }                          // 2002::/16 6to4, which embeds IPv4
        if first16 == 0x3fff && second16 < 0x1000 { return false }     // 3fff::/20 documentation
        return true
    }

    static func isPublicIPv4(_ b: [UInt8]) -> Bool {
        switch (b[0], b[1], b[2]) {
        case (0, _, _), (10, _, _), (127, _, _): return false          // this network, private, loopback
        case (100, 64...127, _): return false                          // carrier-grade NAT (and Tailscale)
        case (169, 254, _): return false                               // link-local, incl. cloud metadata
        case (172, 16...31, _): return false                           // private
        case (192, 0, 0), (192, 0, 2): return false                    // IETF assignments, documentation
        case (192, 88, 99): return false                               // 6to4 relay
        case (192, 168, _): return false                               // private
        case (198, 18...19, _): return false                           // benchmarking
        case (198, 51, 100), (203, 0, 113): return false               // documentation
        case (224...255, _, _): return false                           // multicast, reserved, broadcast
        default: return true
        }
    }

    private static func rawBytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8]? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) }
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
            }
        default:
            return nil
        }
    }

    // MARK: The guest side

    /// Starts the forwarder in a booted sandbox and waits until it accepts connections, so the
    /// first command can use the network.
    static func startGuestForwarder(in container: LinuxContainer) async throws {
        let forwarder = try await container.exec("proxy-forwarder") { config in
            config.arguments = ["perl", "-e", guestForwarder]
            config.environmentVariables = ["PATH=\(LinuxProcessConfiguration.defaultPath)"]
        }
        try await forwarder.start()
        let ready = try await SandboxHost.exec(
            ["perl", "-MIO::Socket::INET", "-e",
             "for (1..200) { exit 0 if IO::Socket::INET->new('127.0.0.1:\(guestPort)'); select(undef, undef, undef, 0.01) } exit 1"],
            in: container, timeoutSeconds: 10)
        guard ready.exitCode == 0 else { throw SpikeError("The network forwarder didn't start in the sandbox.") }
    }

    /// Listens on 127.0.0.1:3128 in the guest and passes each connection to the relayed socket.
    /// Ubuntu's minimal image has no socat or Python, but always has perl-base.
    static let guestForwarder = #"""
        use strict; use warnings; use Socket; use IO::Socket::INET; use IO::Socket::UNIX; use IO::Select;
        $SIG{CHLD} = 'IGNORE';
        my $listener = IO::Socket::INET->new(LocalAddr => '127.0.0.1', LocalPort => PORT,
            Listen => 64, ReuseAddr => 1) or die "listen: $!";
        while (1) {
            my $client = $listener->accept or next;
            my $pid = fork;
            if (!defined $pid || $pid) { close $client; next; }
            close $listener;
            my $upstream = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => 'SOCKET') or exit 1;
            my $select = IO::Select->new($client, $upstream);
            OUTER: while (my @ready = $select->can_read) {
                for my $from (@ready) {
                    my $n = sysread($from, my $buffer, 65536);
                    last OUTER if !$n;
                    my $to = $from == $client ? $upstream : $client;
                    my $offset = 0;
                    while ($offset < $n) {
                        my $written = syswrite($to, $buffer, $n - $offset, $offset);
                        last OUTER if !defined $written;
                        $offset += $written;
                    }
                }
            }
            exit 0;
        }
        """#
        .replacingOccurrences(of: "PORT", with: String(guestPort))
        .replacingOccurrences(of: "SOCKET", with: guestSocketPath)
}
