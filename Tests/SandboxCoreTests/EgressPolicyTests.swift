import Darwin
import NIOCore
import Testing
@testable import SandboxCore

/// The proxy's address policy: only public unicast addresses that aren't the Mac's own.
@Suite struct EgressPolicyTests {

    @Test(arguments: ["1.1.1.1", "8.8.8.8", "151.101.0.223", "140.82.112.3", "185.125.190.36"])
    func publicIPv4IsAllowed(_ address: String) {
        #expect(EgressProxy.isAllowed(bytes(address), localAddresses: []))
    }

    @Test(arguments: [
        "0.0.0.0", "10.0.0.1", "10.255.255.255", "100.64.0.1", "100.127.255.254", "127.0.0.1",
        "127.255.255.254", "169.254.169.254", "172.16.0.1", "172.31.255.254", "192.0.0.8",
        "192.0.2.1", "192.88.99.1", "192.168.1.1", "198.18.0.1", "198.19.255.254", "198.51.100.1",
        "203.0.113.1", "224.0.0.251", "239.255.255.250", "240.0.0.1", "255.255.255.255",
    ])
    func privateLocalAndSpecialIPv4IsBlocked(_ address: String) {
        #expect(!EgressProxy.isAllowed(bytes(address), localAddresses: []))
    }

    @Test(arguments: ["2606:4700:4700::1111", "2001:4860:4860::8888", "2a04:4e42::223", "2620:2d:4000:1::16"])
    func publicIPv6IsAllowed(_ address: String) {
        #expect(EgressProxy.isAllowed(bytes(address), localAddresses: []))
    }

    @Test(arguments: [
        "::", "::1", "fe80::1", "fc00::1", "fd12:3456::1", "ff02::1", "fec0::1",
        "2001:db8::1", "2001::1", "2002:c0a8:101::1", "3fff::1", "100::1", "64:ff9b:1::1",
        "::7f00:1",  // IPv4-compatible, deprecated
    ])
    func localAndSpecialIPv6IsBlocked(_ address: String) {
        #expect(!EgressProxy.isAllowed(bytes(address), localAddresses: []))
    }

    @Test func embeddedIPv4IsCheckedAsIPv4() {
        // IPv4-mapped and NAT64 addresses are allowed only when the IPv4 address inside is.
        #expect(!EgressProxy.isAllowed(bytes("::ffff:127.0.0.1"), localAddresses: []))
        #expect(!EgressProxy.isAllowed(bytes("::ffff:192.168.1.10"), localAddresses: []))
        #expect(!EgressProxy.isAllowed(bytes("64:ff9b::a9fe:a9fe"), localAddresses: []))  // 169.254.169.254
        #expect(EgressProxy.isAllowed(bytes("::ffff:1.1.1.1"), localAddresses: []))
        #expect(EgressProxy.isAllowed(bytes("64:ff9b::101:101"), localAddresses: []))     // 1.1.1.1
    }

    @Test func theMacsOwnAddressesAreBlocked() {
        let own: Set<[UInt8]> = [bytes("2a02:1234:5678::42"), bytes("84.12.3.4")]
        #expect(!EgressProxy.isAllowed(bytes("2a02:1234:5678::42"), localAddresses: own))
        #expect(!EgressProxy.isAllowed(bytes("84.12.3.4"), localAddresses: own))
        #expect(!EgressProxy.isAllowed(bytes("::ffff:84.12.3.4"), localAddresses: own))
        #expect(EgressProxy.isAllowed(bytes("2a02:1234:5678::43"), localAddresses: own))
    }

    @Test func liveLocalAddressesIncludeLoopback() {
        let own = EgressProxy.localAddresses()
        #expect(own.contains(bytes("127.0.0.1")))
        #expect(own.contains(bytes("::1")))
    }

    @Test(arguments: [
        ("pypi.org:443", "pypi.org", 443), ("[2606:4700::1]:443", "2606:4700::1", 443),
        ("10.0.0.1:80", "10.0.0.1", 80),
    ])
    func connectTargetsSplitIntoHostAndPort(_ target: String, _ host: String, _ port: Int) throws {
        let (parsedHost, parsedPort) = try #require(EgressProxy.splitHostPort(target))
        #expect(parsedHost == host)
        #expect(parsedPort == port)
    }

    // MARK: Routes

    /// A public address can belong to a device on the Mac's own network (home routers hand
    /// out public IPv6 addresses) or to a range a split-tunnel VPN routes into its tunnel.
    /// The address checks passed both; the route check refuses them.
    @Test func onlyRoutesTheWayTheInternetGoesAreAllowed() {
        let en0 = UInt16(4), utun3 = UInt16(20)
        let viaRouter = EgressProxy.Route(interfaceIndex: en0, viaGateway: true)
        #expect(EgressProxy.isInternetRoute(viaRouter, defaultRoute: viaRouter))
        // A device on the LAN, reached directly.
        #expect(!EgressProxy.isInternetRoute(.init(interfaceIndex: en0, viaGateway: false), defaultRoute: viaRouter))
        // A public range a VPN routes into its tunnel, or a second network's router.
        #expect(!EgressProxy.isInternetRoute(.init(interfaceIndex: utun3, viaGateway: true), defaultRoute: viaRouter))
        #expect(!EgressProxy.isInternetRoute(.init(interfaceIndex: utun3, viaGateway: false), defaultRoute: viaRouter))
        // No route, or no default route: offline.
        #expect(!EgressProxy.isInternetRoute(nil, defaultRoute: viaRouter))
        #expect(!EgressProxy.isInternetRoute(viaRouter, defaultRoute: nil))
    }

    @Test func aFullTunnelVPNWithoutARouterStillReachesTheInternet() {
        let en0 = UInt16(4), utun3 = UInt16(20)
        let tunnel = EgressProxy.Route(interfaceIndex: utun3, viaGateway: false)
        #expect(EgressProxy.isInternetRoute(tunnel, defaultRoute: tunnel))
        #expect(!EgressProxy.isInternetRoute(.init(interfaceIndex: en0, viaGateway: false), defaultRoute: tunnel))
    }

    @Test(arguments: ["127.0.0.1", "::1"])
    func loopbackIsNotTheInternet(_ address: String) throws {
        #expect(!EgressProxy.routesToInternet(try SocketAddress(ipAddress: address, port: 80)))
    }

    @Test(.enabled(if: EgressProxy.route(to: [0, 0, 0, 0], isDefault: true) != nil, "needs an IPv4 default route"))
    func aPublicAddressIsTheInternetWhenTheMacIsOnline() throws {
        #expect(EgressProxy.routesToInternet(try SocketAddress(ipAddress: "1.1.1.1", port: 443)))
        #expect(EgressProxy.routesToInternet(try SocketAddress(ipAddress: "::ffff:1.1.1.1", port: 443)))
    }

    private func bytes(_ text: String) -> [UInt8] {
        if text.contains(":") {
            var address = in6_addr()
            precondition(inet_pton(AF_INET6, text, &address) == 1, text)
            return withUnsafeBytes(of: address) { Array($0) }
        }
        var address = in_addr()
        precondition(inet_pton(AF_INET, text, &address) == 1, text)
        return withUnsafeBytes(of: address) { Array($0) }
    }
}
