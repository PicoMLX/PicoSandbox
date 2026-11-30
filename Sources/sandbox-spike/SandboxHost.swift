import Containerization
import ContainerizationOCI
import Foundation
import Synchronization

/// Owns the files on the Mac and boots one account's sandbox at a time.
///
/// Layout under `root`:
/// - `kernels/kata-<version>/vmlinux-*`: from `scripts/fetch-kernel.sh`.
/// - `store/`: Containerization's image store, including `initfs.ext4` (vminitd).
/// - `store/snapshots/`: each base image unpacked once, as ext4.
/// - `accounts/<account>/disk.ext4`: the account's one writable disk, an APFS
///   clone of the base snapshot made on first use.
struct SandboxHost {
    static let initImage = "ghcr.io/apple/containerization/vminit:0.57.0"
    static let defaultBaseImage = "docker.io/library/ubuntu:24.04"
    static let kernelVersion = "4.3.1"
    static let kernelName = "vmlinux-6.18.56-208"

    var root: URL
    var baseImage: String
    var debugKernel: Bool
    var cpus: Int
    var memoryMiB: UInt64

    var store: URL { root.appending(path: "store") }
    var snapshotsDirectory: URL { store.appending(path: "snapshots") }

    var kernelPath: URL {
        root.appending(path: "kernels/kata-\(Self.kernelVersion)")
            .appending(path: debugKernel ? "\(Self.kernelName)-debug" : Self.kernelName)
    }

    func accountDisk(_ account: Account) -> AccountDisk {
        AccountDisk(directory: root.appending(path: "accounts").appending(path: account.name))
    }

    /// The unpacked base image, which `reset` restores from.
    func baseSnapshot() async throws -> URL {
        let (_, image, snapshots) = try await prepare()
        guard let snapshot = try await snapshots.get(image) else {
            throw SpikeError("the base image has no snapshot")
        }
        return snapshot
    }

    /// Pulls the init and base images if needed and unpacks the base once.
    func prepare() async throws -> (manager: ContainerManager, image: Containerization.Image, snapshots: SnapshotManager) {
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            throw SpikeError("No kernel at \(kernelPath.path). Run scripts/fetch-kernel.sh first.")
        }
        let snapshots = try SnapshotManager(path: snapshotsDirectory)
        let manager = try await ContainerManager(
            kernel: Kernel(path: kernelPath, platform: .linuxArm),
            initfsReference: Self.initImage,
            root: store,
            network: nil,
            snapshots: snapshots
        )
        let image = try await manager.imageStore.get(reference: baseImage, pull: true)
        _ = try await snapshots.unpack(image)
        return (manager, image, snapshots)
    }

    /// Boots the account's sandbox, runs `command` with a time limit, and stops
    /// the VM cleanly (kill, unmount, sync, stop).
    func run(account: Account, command: String, timeoutSeconds: Int64) async throws -> RunReport {
        let clock = ContinuousClock()
        let started = clock.now
        let accountDisk = accountDisk(account)
        let lock = try accountDisk.lock()
        defer { try? lock.close() }
        let recovered = try accountDisk.recover()
        var (manager, image, snapshots) = try await prepare()
        let prepared = clock.now

        let disk = accountDisk.disk
        var createdDisk = false
        if !FileManager.default.fileExists(atPath: disk.path) {
            _ = try await snapshots.clone(image, to: disk)
            createdDisk = true
        }
        let cloned = clock.now

        // ContainerManager writes the boot log to store/containers/<id>/.
        let id = "pico-\(account.name)"
        try FileManager.default.createDirectory(
            at: store.appending(path: "containers").appending(path: id),
            withIntermediateDirectories: true
        )
        let container = try await manager.create(
            id,
            image: image,
            rootfs: .block(format: "ext4", source: disk.path, destination: "/", options: []),
            networking: false,
            vm: VMResources(cpus: cpus, memoryInBytes: memoryMiB.mib() + VMResources.guestMemoryOverhead)
        ) { config in
            config.cpus = cpus
            config.memoryInBytes = memoryMiB.mib()
            config.hostname = id
            // The sandbox idles; commands run through exec.
            config.process.arguments = ["sleep", "infinity"]
            config.process.workingDirectory = "/root"
        }

        do {
            try await container.create()
            try await container.start()
            let booted = clock.now

            let result = try await Self.exec(command, in: container, timeoutSeconds: timeoutSeconds)
            let ran = clock.now

            try await container.stop()
            let stopped = clock.now

            return RunReport(
                account: account.name,
                recovered: recovered,
                createdDisk: createdDisk,
                result: result,
                prepareSeconds: (prepared - started).seconds,
                cloneSeconds: (cloned - prepared).seconds,
                bootSeconds: (booted - cloned).seconds,
                execSeconds: (ran - booted).seconds,
                stopSeconds: (stopped - ran).seconds
            )
        } catch {
            try? await container.stop()
            throw error
        }
    }

    static func exec(_ command: String, in container: LinuxContainer, timeoutSeconds: Int64) async throws -> ExecResult {
        let stdout = OutputBuffer()
        let stderr = OutputBuffer()
        let process = try await container.exec("exec-\(UUID().uuidString.prefix(8).lowercased())") { config in
            config.arguments = ["/bin/sh", "-c", command]
            config.workingDirectory = "/root"
            config.environmentVariables = ["PATH=\(LinuxProcessConfiguration.defaultPath)", "HOME=/root"]
            config.stdout = stdout
            config.stderr = stderr
        }
        try await process.start()
        var timedOut = false
        let status: ExitStatus
        do {
            status = try await process.wait(timeoutInSeconds: timeoutSeconds)
        } catch {
            timedOut = true
            try? await process.kill(.kill)
            status = try await process.wait(timeoutInSeconds: 5)
        }
        try await process.delete()
        return ExecResult(
            stdout: stdout.text,
            stderr: stderr.text,
            exitCode: status.exitCode,
            timedOut: timedOut
        )
    }
}

/// A Pico account's sandbox name. Restricted so it's safe as a path component
/// and a container ID.
struct Account {
    let name: String

    init(_ name: String) throws {
        let allowed = name.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
        guard allowed, (1...40).contains(name.count), name.first != "-" else {
            throw SpikeError("Account names use a-z, 0-9 and '-', up to 40 characters: \(name)")
        }
        self.name = name
    }
}

struct ExecResult {
    var stdout: String
    var stderr: String
    var exitCode: Int32
    var timedOut: Bool
}

struct RunReport {
    var account: String
    var recovered: String?
    var createdDisk: Bool
    var result: ExecResult
    var prepareSeconds: Double
    var cloneSeconds: Double
    var bootSeconds: Double
    var execSeconds: Double
    var stopSeconds: Double
}

final class OutputBuffer: Writer, Sendable {
    private let data = Mutex(Data())

    func write(_ data: Data) throws {
        self.data.withLock { $0.append(data) }
    }

    func close() throws {}

    var text: String {
        data.withLock { String(decoding: $0, as: UTF8.self) }
    }
}

struct SpikeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

extension Duration {
    var seconds: Double {
        let (s, attoseconds) = components
        return Double(s) + Double(attoseconds) / 1e18
    }
}
