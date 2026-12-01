import Testing
@testable import SandboxCore

/// Commands get the defaults, then the proxy's and the tools disk's variables. Linux's getenv
/// returns the first of duplicate keys, so later entries must replace earlier ones instead.
@Suite struct EnvironmentTests {

    @Test func laterKeysReplaceEarlierOnesInPlace() {
        let merged = SandboxHost.mergedEnvironment([
            "PATH=/usr/bin", "HOME=/root", "PAGER=cat", "PATH=/opt/tools/bin:/usr/bin", "JAVA_HOME=/opt/tools/java",
        ])
        #expect(merged == ["PATH=/opt/tools/bin:/usr/bin", "HOME=/root", "PAGER=cat", "JAVA_HOME=/opt/tools/java"])
    }

    @Test func valuesMayContainEqualsSigns() {
        let merged = SandboxHost.mergedEnvironment(["A=1", "B=x=y", "A=2=3"])
        #expect(merged == ["A=2=3", "B=x=y"])
    }
}
