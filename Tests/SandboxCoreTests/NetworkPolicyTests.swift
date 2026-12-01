import Foundation
import Testing
@testable import SandboxCore

/// Which hosts each network mode lets a sandbox reach. The address checks in
/// `EgressPolicyTests` apply after these, in every mode.
@Suite struct NetworkPolicyTests {

    private let list = NetworkPolicy(mode: .allowList, allowedHosts: ["pypi.org", "*.githubusercontent.com", "Example.COM."])

    @Test(arguments: ["pypi.org", "PyPI.org", "pypi.org.", "raw.githubusercontent.com",
                      "objects.githubusercontent.com", "a.b.githubusercontent.com", "example.com"])
    func listedHostsAreAllowed(_ host: String) {
        #expect(list.permits(host: host))
    }

    @Test(arguments: ["files.pythonhosted.org", "evil-pypi.org", "pypi.org.evil.com", "githubusercontent.com",
                      "xgithubusercontent.com", "www.example.com", "", "127.0.0.1"])
    func otherHostsAreRefused(_ host: String) {
        #expect(!list.permits(host: host))
    }

    @Test func offRefusesEverythingAndAnyPublicHostAllowsEverything() {
        let off = NetworkPolicy(mode: .off, allowedHosts: ["pypi.org"])
        #expect(!off.permits(host: "pypi.org"))
        let open = NetworkPolicy(mode: .anyPublicHost, allowedHosts: [])
        #expect(open.permits(host: "example.org"))
    }

    @Test func theDefaultIsTheAllowlistWithPackageSources() {
        let policy = NetworkPolicy.default
        #expect(policy.mode == .allowList)
        for host in ["ports.ubuntu.com", "pypi.org", "files.pythonhosted.org", "registry.npmjs.org", "nodejs.org",
                     "github.com", "api.github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"] {
            #expect(policy.permits(host: host), "\(host)")
        }
        #expect(!policy.permits(host: "example.com"))
    }

    @Test func aBlankEntryAllowsNothing() {
        let policy = NetworkPolicy(mode: .allowList, allowedHosts: ["", "  ", "*."])
        #expect(!policy.permits(host: "example.com"))
        #expect(!policy.permits(host: ""))
    }

    @Test func policyRoundTripsThroughJSON() throws {
        let data = try JSONEncoder().encode(NetworkPolicy.default)
        #expect(try JSONDecoder().decode(NetworkPolicy.self, from: data) == .default)
    }
}
