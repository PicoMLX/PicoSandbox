import ArgumentParser
import Foundation

@main
struct SandboxSpike: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sandbox-spike",
        abstract: "Phase 0 spike: per-account Linux sandboxes on Containerization.",
        subcommands: [
            Setup.self, Run.self, CreateCheckpoint.self, ListCheckpoints.self, Restore.self, Reset.self,
            Bench.self, SaveProbe.self, Serve.self,
        ]
    )
}

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Serve the sandbox tools over MCP on 127.0.0.1, one sandbox per Pico account."
    )

    @OptionGroup var options: HostOptions
    @Option(help: "Port on 127.0.0.1.")
    var port = 7438
    @Option(help: "Seconds without a command before a sandbox shuts down.")
    var idleSeconds = 60
    @Option(help: "Most sandboxes running at once.")
    var maxRunning = 2

    func run() async throws {
        let host = options.host
        let token = try Self.token(in: host.root)
        let pool = try await SandboxPool(host: host, idleTimeout: .seconds(idleSeconds), maxRunning: maxRunning)
        let server = SandboxServer(port: port, token: token, pool: pool)

        // Where a signed app would publish to the shared app group. A command-line
        // tool can't reach the app group's defaults, so it writes a file instead.
        let discovery = host.root.appending(path: "discovery.json")
        let published: [String: Any] = ["version": 1, "port": port, "token": token, "status": "running"]
        try JSONSerialization.data(withJSONObject: published, options: [.sortedKeys]).write(to: discovery)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: discovery.path)
        log("serving http://127.0.0.1:\(port)/mcp; port and token in \(discovery.path)")

        let reaper = Task { await pool.reapIdle() }
        defer { reaper.cancel() }
        do {
            try await server.run()
        } catch {
            await pool.shutDownAll()
            throw error
        }
        await pool.shutDownAll()
    }

    /// The bearer token, made once and kept in `server-token` (mode 0600).
    static func token(in root: URL) throws -> String {
        let file = root.appending(path: "server-token")
        if let token = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            return token
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        arc4random_buf(&bytes, bytes.count)
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        return token
    }
}

struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Time every lifecycle step and write the results as JSON.")

    @OptionGroup var options: HostOptions
    @Option(help: "Runs per step.")
    var runs = 20
    @Option(help: "Where to write the JSON results.")
    var output: String?

    func run() async throws {
        let host = options.host
        let report = try await Benchmark(host: host, runs: runs).run()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let path = output ?? "benchmarks/\(host.cpus)cpu-\(host.memoryMiB)mb\(host.debugKernel ? "-debug" : "").json"
        let url = URL(filePath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(report).write(to: url)

        print("\n\(report.cpus) vCPU, \(report.memoryMiB) MB, \(report.kernel), \(report.runs) runs")
        print("step".padding(toLength: 36, withPad: " ", startingAt: 0) + "  median     p95")
        for (step, s) in report.times.sorted(by: { $0.value.median > $1.value.median }) {
            print(step.padding(toLength: 36, withPad: " ", startingAt: 0) + String(format: "  %6.3f s  %6.3f s", s.median, s.p95))
        }
        print("\nVM memory on the Mac (phys footprint)")
        for (point, s) in report.memoryFootprintMiB.sorted(by: { $0.key < $1.key }) {
            print(point.padding(toLength: 36, withPad: " ", startingAt: 0) + String(format: "  %6.0f MB  p95 %6.0f MB", s.median, s.p95))
        }
        print("\ndisk (allocated; clones share blocks)")
        for (name, mib) in report.diskMiB.sorted(by: { $0.key < $1.key }) {
            print(name.padding(toLength: 36, withPad: " ", startingAt: 0) + String(format: "  %6.0f MB", mib))
        }
        print("\nwrote \(path)")
    }
}

struct SaveProbe: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "save-probe",
        abstract: "Try saving a running sandbox's memory to disk and restoring it."
    )

    @OptionGroup var options: HostOptions
    @Option var account = "save-probe"

    func run() async throws {
        try await SaveStateProbe.run(host: options.host, account: try Account(account))
    }
}

extension AccountDisk.Step: ExpressibleByArgument {}

/// Opens an account's disk with its lock held and any interrupted restore
/// finished or rolled back.
func openAccount(_ name: String, host: SandboxHost) throws -> (AccountDisk, FileHandle) {
    let disk = host.accountDisk(try Account(name))
    let lock = try disk.lock()
    if let recovered = try disk.recover() {
        print("recovery: \(recovered)")
    }
    return (disk, lock)
}

func describe(_ checkpoint: AccountDisk.Checkpoint) -> String {
    "\(checkpoint.id)  \(checkpoint.allocatedBytes / 1_048_576) MB allocated (shared blocks counted in full)"
}

func timed<T>(_ body: () async throws -> T) async rethrows -> (T, String) {
    let clock = ContinuousClock()
    let start = clock.now
    let value = try await body()
    return (value, String(format: "%.3f s", (clock.now - start).seconds))
}

struct CreateCheckpoint: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "checkpoint",
        abstract: "Save the account's disk as a checkpoint. The VM is always stopped between commands."
    )

    @OptionGroup var options: HostOptions
    @Option var account: String
    @Option(help: "Label: a-z, 0-9 and '-'.")
    var label: String

    func run() async throws {
        _ = try Account(label)  // same rules as account names
        let (disk, lock) = try openAccount(account, host: options.host)
        defer { try? lock.close() }
        let (checkpoint, time) = try await timed { try disk.createCheckpoint(label: label) }
        print("saved in \(time): \(describe(checkpoint))")
    }
}

struct ListCheckpoints: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "checkpoints", abstract: "List an account's checkpoints.")

    @OptionGroup var options: HostOptions
    @Option var account: String

    func run() async throws {
        let (disk, lock) = try openAccount(account, host: options.host)
        defer { try? lock.close() }
        for checkpoint in try disk.list() {
            print(describe(checkpoint))
        }
    }
}

struct Restore: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Go back to a checkpoint. The current disk is kept as a 'before-restore' checkpoint."
    )

    @OptionGroup var options: HostOptions
    @Option var account: String
    @Option(help: "Checkpoint ID from `checkpoints`.")
    var checkpoint: String
    @Option(help: .hidden)
    var crashAfter: AccountDisk.Step?

    func run() async throws {
        let (disk, lock) = try openAccount(account, host: options.host)
        defer { try? lock.close() }
        let source = try disk.checkpoint(id: checkpoint).url
        let (undo, time) = try await timed {
            try disk.restore(from: source, undoLabel: "before-restore", crashAfter: crashAfter)
        }
        print("restored \(checkpoint) in \(time); undo with \(undo.id)")
    }
}

struct Reset: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start fresh from the base image. The current disk is kept as a 'before-reset' checkpoint."
    )

    @OptionGroup var options: HostOptions
    @Option var account: String
    @Option(help: .hidden)
    var crashAfter: AccountDisk.Step?

    func run() async throws {
        let host = options.host
        let base = try await host.baseSnapshot()
        let (disk, lock) = try openAccount(account, host: host)
        defer { try? lock.close() }
        let (undo, time) = try await timed {
            try disk.restore(from: base, undoLabel: "before-reset", crashAfter: crashAfter)
        }
        print("reset in \(time); undo with \(undo.id)")
    }
}

struct HostOptions: ParsableArguments {
    @Option(help: "Data folder. Default: ~/Library/Application Support/PicoSandbox")
    var root: String?

    @Option(help: "Base image for new account disks.")
    var image = SandboxHost.defaultBaseImage

    @Flag(help: "Boot the -debug kernel, the one Apple's container CLI defaults to.")
    var debugKernel = false

    @Option(help: "vCPUs per sandbox.")
    var cpus = 2

    @Option(help: "Memory per sandbox in MiB, before vminitd's overhead.")
    var memory: UInt64 = 1024

    var host: SandboxHost {
        let root = root.map { URL(filePath: $0) }
            ?? URL.applicationSupportDirectory.appending(path: "PicoSandbox")
        return SandboxHost(root: root, baseImage: image, debugKernel: debugKernel, cpus: cpus, memoryMiB: memory)
    }
}

struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Pull vminit and the base image, and unpack the base once."
    )

    @OptionGroup var options: HostOptions

    func run() async throws {
        let host = options.host
        let clock = ContinuousClock()
        let start = clock.now
        let (_, image, snapshots) = try await host.prepare()
        let snapshot = try await snapshots.get(image)
        print("ready in \(String(format: "%.2f", (clock.now - start).seconds)) s")
        print("kernel:   \(host.kernelPath.path)")
        print("image:    \(image.reference) \(image.digest)")
        if let snapshot {
            print("snapshot: \(snapshot.path)")
        }
    }
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Boot an account's sandbox, run one command, and stop it cleanly."
    )

    @OptionGroup var options: HostOptions

    @Option(help: "The Pico account whose sandbox to use.")
    var account: String

    @Option(help: "Seconds before the command is killed.")
    var timeout: Int64 = 60

    @Argument(help: "Shell command, run with /bin/sh -c in /root.")
    var command: String

    func run() async throws {
        let report = try await options.host.run(
            account: try Account(account),
            command: command,
            timeoutSeconds: timeout
        )
        let f = { (s: Double) in String(format: "%.2f s", s) }
        if let recovered = report.recovered {
            print("recovery: \(recovered)")
        }
        print("[\(report.account)] \(report.createdDisk ? "new disk" : "existing disk")"
            + " · prepare \(f(report.prepareSeconds)) · clone \(f(report.cloneSeconds))"
            + " · boot \(f(report.bootSeconds)) · exec \(f(report.execSeconds)) · stop \(f(report.stopSeconds))")
        if !report.result.stdout.isEmpty {
            print("--- stdout\n\(report.result.stdout)", terminator: report.result.stdout.hasSuffix("\n") ? "" : "\n")
        }
        if !report.result.stderr.isEmpty {
            print("--- stderr\n\(report.result.stderr)", terminator: report.result.stderr.hasSuffix("\n") ? "" : "\n")
        }
        print("exit \(report.result.exitCode)\(report.result.timedOut ? " (timed out)" : "")")
    }
}
