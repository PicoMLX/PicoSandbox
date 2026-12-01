import Foundation
import Testing
@testable import SandboxCore

@Suite struct ReadFileRangeTests {

    @Test func defaultsAndLimits() {
        #expect(SandboxTools.lineRange(offset: nil, limit: nil) == 1...2000)
        #expect(SandboxTools.lineRange(offset: 0, limit: 0) == 1...1)
        #expect(SandboxTools.lineRange(offset: 10, limit: 50_000) == 10...10_009)
    }

    /// An offset near Int.max used to overflow `offset + limit - 1` and crash the app.
    @Test func offsetsNearIntMaxDontOverflow() {
        #expect(SandboxTools.lineRange(offset: Int.max, limit: nil) == Int.max...Int.max)
        #expect(SandboxTools.lineRange(offset: Int.max - 5, limit: 100) == (Int.max - 5)...Int.max)
    }
}

@Suite struct ToolsEnvironmentTests {

    @Test func keepsVariablesAndSkipsCommentsAndBlankLines() throws {
        let text = "PATH=/opt/tools/bin:/usr/bin\n\n# a comment\nJAVA_HOME=/opt/tools/java\n  GOPATH=/root/go  \nEMPTY=\n"
        #expect(try SandboxHost.environmentLines(text)
            == ["PATH=/opt/tools/bin:/usr/bin", "JAVA_HOME=/opt/tools/java", "GOPATH=/root/go", "EMPTY="])
    }

    /// Anything else, such as the note a capped output adds, fails the build instead of
    /// reaching sandboxes as a broken variable.
    @Test(arguments: ["[42 more bytes not kept]", "1PATH=/bin", "=value", "PATH /bin", "MY-VAR=1"])
    func refusesLinesThatArentVariables(_ line: String) {
        #expect(throws: SpikeError.self) { try SandboxHost.environmentLines("PATH=/bin\n\(line)\n") }
    }
}

@Suite struct ServePortTests {

    /// The Host check compares requests against the configured port, so port 0 (any free port)
    /// would refuse every request. It's rejected before anything starts.
    @Test func portZeroIsRefusedUpFront() async {
        let root = FileManager.default.temporaryDirectory.appending(path: "pico-sandbox-port-test-\(UUID().uuidString)")
        let host = SandboxHost(root: root, baseImage: SandboxHost.defaultBaseImage, debugKernel: false, cpus: 1, memoryMiB: 512)
        await #expect(throws: SpikeError.self) {
            try await SandboxService.serve(host: host, port: 0, idleSeconds: 60, maxRunning: 1) { _, _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
