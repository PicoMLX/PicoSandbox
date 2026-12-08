import ArgumentParser
import Foundation

/// The command-line tool. Its `main.swift` calls `SandboxSpike.main()`.
public struct SandboxSpike: AsyncParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "sandbox-spike",
        abstract: "Phase 0 spike: per-account Linux sandboxes on Containerization.",
        subcommands: [
            Setup.self, Run.self, CreateCheckpoint.self, ListCheckpoints.self, Restore.self, Reset.self,
            Bench.self, SaveProbe.self, Serve.self, Provision.self, BuildTools.self,
        ]
    )

    public init() {}

    /// Parses the process's arguments and runs the command, as `AsyncParsableCommand.main()`
    /// does. It lives here so the parsing and the async check happen in this module: called
    /// from the executable, `main()` resolved to ParsableCommand's synchronous version, which
    /// refuses async subcommands.
    public static func runFromCommandLine() async {
        do {
            var command = try parseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            exit(withError: error)
        }
    }
}

struct Provision: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Build a named base disk by running a script in a fresh sandbox with the filtered network."
    )

    @OptionGroup var options: HostOptions
    @Argument(help: "The base's name, such as tools.")
    var name: String
    @Option(help: "The script to run as root, such as images/tools.sh.")
    var script: String
    @Option(help: "Seconds before the script is stopped.")
    var timeout: Int64 = 3600

    func run() async throws {
        _ = try Account(name)  // a-z, 0-9 and '-'
        let (base, result, seconds) = try await options.host.provision(
            name: name, script: URL(filePath: script), timeoutSeconds: timeout)
        print(result.stdout.split(separator: "\n", omittingEmptySubsequences: false).suffix(25).joined(separator: "\n"))
        let allocated = (try? base.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        print(String(format: "built %@ in %.0f s; %d MB on the Mac", base.lastPathComponent, seconds, allocated / 1_048_576))
    }
}

struct BuildTools: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build-tools",
        abstract: "Build the shared read-only tools disk that every sandbox mounts at /opt/tools."
    )

    @OptionGroup var options: HostOptions
    @Option(help: "The script to run as root with /opt/tools writable, such as images/opt-tools.sh. It must write the variables sandboxes need to /opt/tools/environment.")
    var script: String
    @Option(help: "The disk's capacity in GiB; it's sparse, so unused space costs nothing.")
    var capacity: UInt64 = 32
    @Option(help: "Seconds before the script is stopped.")
    var timeout: Int64 = 5400

    func run() async throws {
        let (disk, result, seconds) = try await options.host.buildToolsDisk(
            script: URL(filePath: script), capacity: capacity.gib(), timeoutSeconds: timeout)
        print(result.stdout.split(separator: "\n", omittingEmptySubsequences: false).suffix(30).joined(separator: "\n"))
        let allocated = (try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
        print(String(format: "built %@ in %.0f s; %d MB on the Mac", disk.lastPathComponent, seconds, allocated / 1_048_576))
    }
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
    @Flag(help: .hidden)
    var simulateStopFailure = false
    /// For `scripts/pool-test.py`: sets the free-space floor this many bytes below the free space
    /// now, as the server measures it. A negative value puts it above.
    @Option(help: .hidden)
    var freeSpaceHeadroomBytes: Int64?

    func run() async throws {
        let root = options.host.root
        var host = options.host
        host.simulateStopFailure = simulateStopFailure
        if let freeSpaceHeadroomBytes, let available = host.availableSpace() {
            host.freeSpaceFloor = available - freeSpaceHeadroomBytes
        }
        try await SandboxService.serve(
            host: host, port: port, idleSeconds: idleSeconds, maxRunning: maxRunning
        ) { port, token in
            // The app publishes to the shared app group. A command-line tool can't
            // reach the app group's defaults, so it writes a file instead.
            let discovery = root.appending(path: "discovery.json")
            do {
                try SandboxService.discoveryJSON(port: port, token: token, status: "running").write(to: discovery)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: discovery.path)
                log("port and token in \(discovery.path)")
            } catch {
                log("can't write \(discovery.path): \(error)")
            }
        }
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

    @Flag(inversion: .prefixedNo, help: "Let sandboxes reach allowed hosts through the filtering proxy (HTTP and HTTPS only; never the Mac, the LAN or link-local).")
    var network = true

    @Flag(help: "Allow any public host instead of the default allowlist.")
    var allowAllHosts = false

    @Option(help: "Also allow this host, such as example.com or *.example.com. Repeatable.")
    var allow: [String] = []

    @Option(help: "The provisioned base for new and reset sandboxes; the plain image until it's built. Pass an empty string for the plain image.")
    var base = "tools"

    var host: SandboxHost {
        let root = root.map { URL(filePath: $0) }
            ?? URL.applicationSupportDirectory.appending(path: "PicoSandbox")
        let policy = NetworkPolicy(
            mode: allowAllHosts ? .anyPublicHost : .allowList,
            allowedHosts: NetworkPolicy.defaultAllowedHosts + allow)
        return SandboxHost(
            root: root, baseImage: image, debugKernel: debugKernel, cpus: cpus, memoryMiB: memory, network: network,
            networkPolicy: { policy }, baseName: base.isEmpty ? nil : base)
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
        let (_, image, base) = try await host.prepare()
        print("ready in \(String(format: "%.2f", (clock.now - start).seconds)) s")
        print("kernel:   \(host.kernelPath.path)")
        print("image:    \(image.reference) \(image.digest)")
        print("base:     \(base.path)")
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
