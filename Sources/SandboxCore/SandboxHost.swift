import Containerization
import ContainerizationEXT4
import ContainerizationOCI
import CryptoKit
import Foundation
import Synchronization
import SystemPackage

/// Owns the files on the Mac and boots one account's sandbox at a time.
///
/// Layout under `root`:
/// - `kernels/kata-<version>/vmlinux-*`: from `scripts/fetch-kernel.sh`.
/// - `store/`: Containerization's image store, including `initfs.ext4` (vminitd).
/// - `store/bases/<digest>.ext4`: each base image unpacked once, as journaled ext4.
/// - `accounts/<account>/disk.ext4`: the account's one writable disk, an APFS
///   clone of the base disk made on first use, so it inherits the journal.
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
    /// Whether sandboxes reach the internet through `EgressProxy`. Off: no way out at all.
    var network = false
    /// Which hosts the proxy allows, asked on every new connection.
    var networkPolicy: @Sendable () -> NetworkPolicy = { .default }
    /// The provisioned base that new and reset sandboxes start from (`bases/<name>.ext4`, made by
    /// `provision`). Until it's built, they start from the plain image.
    var baseName: String? = "tools"
    /// For `scripts/stop-failure-test.sh` only: the pool's VM stops fail and leave the VM running.
    var simulateStopFailure = false
    /// The free space the Mac keeps for everything else, in bytes. Account disks are sparse and
    /// can grow to 64 GiB each, so below this sandboxes don't start, checkpoints aren't taken,
    /// and running sandboxes are stopped.
    var freeSpaceFloor: Int64 = 10_000_000_000

    /// The free space on the volume that holds the data folder, counting what macOS can purge.
    func availableSpace() -> Int64? {
        // A URL caches the resource values it reads, so `root` would report the same free
        // space forever. A new URL reads it again.
        try? URL(filePath: root.path(percentEncoded: false))
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    /// Throws when the volume that holds the data folder has less than `freeSpaceFloor` free.
    func requireFreeSpace() throws {
        guard let available = availableSpace() else { return }  // unknown: don't block
        guard available >= freeSpaceFloor else {
            throw SpikeError("""
                This Mac has less than \(freeSpaceFloor / 1_000_000_000) GB free, so sandboxes are stopped \
                and can't save checkpoints. Free up space on the Mac, or delete old checkpoints.
                """)
        }
    }

    var store: URL { root.appending(path: "store") }
    var basesDirectory: URL { store.appending(path: "bases") }

    var kernelPath: URL {
        root.appending(path: "kernels/kata-\(Self.kernelVersion)")
            .appending(path: debugKernel ? "\(Self.kernelName)-debug" : Self.kernelName)
    }

    func accountDisk(_ account: Account) -> AccountDisk {
        AccountDisk(directory: root.appending(path: "accounts").appending(path: account.name))
    }

    /// The unpacked base image, which `reset` restores from.
    func baseSnapshot() async throws -> URL {
        try await prepare().base
    }

    /// Pulls the init and base images if needed, and unpacks the base once as a journaled disk.
    func prepare() async throws -> (manager: ContainerManager, image: Containerization.Image, base: URL) {
        guard FileManager.default.fileExists(atPath: kernelPath.path) else {
            throw SpikeError("No kernel at \(kernelPath.path). Run scripts/fetch-kernel.sh first.")
        }
        let manager = try await ContainerManager(
            kernel: Kernel(path: kernelPath, platform: .linuxArm),
            initfsReference: Self.initImage,
            root: store,
            network: nil
        )
        let image = try await manager.imageStore.get(reference: baseImage, pull: true)
        let imageBase = try await journaledBase(for: image)
        if let baseName {
            let named = basesDirectory.appending(path: "\(baseName).ext4")
            if FileManager.default.fileExists(atPath: named.path) { return (manager, image, named) }
        }
        return (manager, image, imageBase)
    }

    /// Builds the named base: boots a copy of the plain image's journaled base with the filtered
    /// network, runs `script` as root, shuts the VM down cleanly, and keeps the disk as
    /// `bases/<name>.ext4`, with the script's output beside it. New and reset sandboxes clone it;
    /// existing ones keep their disks.
    func provision(name: String, script: URL, timeoutSeconds: Int64) async throws -> (base: URL, result: ExecResult, seconds: Double) {
        let clock = ContinuousClock()
        let start = clock.now
        var host = self
        host.baseName = nil
        let (_, _, imageBase) = try await host.prepare()
        let building = basesDirectory.appending(path: ".\(name).building.ext4")
        try? FileManager.default.removeItem(at: building)
        try Self.cloneBase(imageBase, to: building)

        let result: ExecResult
        do {
            // A base is built without the tools disk, so nothing in it depends on /opt/tools.
            result = try await host.runBuildScript(
                name: name, rootDisk: building, mounts: [], script: script, timeoutSeconds: timeoutSeconds,
                log: basesDirectory.appending(path: "\(name).log")).result
        } catch {
            try? FileManager.default.removeItem(at: building)
            throw error
        }
        let base = basesDirectory.appending(path: "\(name).ext4")
        guard rename(building.path, base.path) == 0 else {
            throw SpikeError("can't move the \(name) base into place: \(errno)")
        }
        return (base, result, (clock.now - start).seconds)
    }

    // MARK: The tools disk

    /// One read-only disk shared by every sandbox, mounted at `/opt/tools`. It holds
    /// self-contained toolchains, so it can be rebuilt and replaced without resetting anyone's
    /// disk: running sandboxes keep the file they opened until they stop, and new ones get the
    /// new one. It's optional; sandboxes run without it until it's built.
    var toolsDirectory: URL { store.appending(path: "tools") }
    var toolsDisk: URL { toolsDirectory.appending(path: "opt-tools.ext4") }

    /// Where the tools disk keeps the variables sandboxes need, such as PATH and JAVA_HOME, one
    /// `KEY=VALUE` per line. The build script writes it.
    static let toolsEnvironmentPath = "/opt/tools/environment"

    /// What commands in a booted sandbox get on top of the defaults: the proxy's variables, and
    /// those of the tools disk this VM mounted, read from that disk. Call it once per boot and
    /// keep the result: a rebuilt tools disk can change paths, and a running VM still has the
    /// disk it booted with. Without a tools disk, there are none of those.
    func commandEnvironment(in container: LinuxContainer) async -> [String] {
        var environment = network ? EgressProxy.guestEnvironment : []
        if let read = try? await Self.exec(["cat", "--", Self.toolsEnvironmentPath], in: container, timeoutSeconds: 10),
           read.exitCode == 0 {
            do {
                environment += try Self.environmentLines(read.stdout)
            } catch {
                log("ignoring the tools disk's environment: \(error)")
            }
        }
        return environment
    }

    /// Builds the tools disk: a builder sandbox (a copy of the current base) mounts a new, empty
    /// disk writable at /opt/tools and runs `script` as root with the network. The script writes
    /// the variables sandboxes need to `toolsEnvironmentPath`. The build fails without it, or
    /// with a line that isn't a variable, since it's read back as a file rather than taken from
    /// the script's output, which keeps only its first megabyte.
    func buildToolsDisk(
        script: URL, capacity: UInt64, timeoutSeconds: Int64, firstUse: Bool = false
    ) async throws -> (disk: URL, result: ExecResult, seconds: Double) {
        try requireFreeSpace()
        let clock = ContinuousClock()
        let start = clock.now
        let (_, _, base) = try await prepare()
        try FileManager.default.createDirectory(at: toolsDirectory, withIntermediateDirectories: true)
        // The CLI and app use the same builder files. Never replace an administrator's
        // disk as part of the initial Fil install, even if another build just finished.
        let lock = try AccountDisk(directory: toolsDirectory).tryLock()
        defer { try? lock.close() }
        guard !firstUse || !FileManager.default.fileExists(atPath: toolsDisk.path) else {
            throw SpikeError("A tools disk is already installed. Try Fil again.")
        }
        let builderRoot = toolsDirectory.appending(path: ".builder.ext4")
        let building = toolsDirectory.appending(path: ".opt-tools.building.ext4")
        try? FileManager.default.removeItem(at: builderRoot)
        try? FileManager.default.removeItem(at: building)
        defer { try? FileManager.default.removeItem(at: builderRoot) }
        try Self.cloneBase(base, to: builderRoot)
        let formatter = try EXT4.Formatter(FilePath(building.path), minDiskSize: capacity)
        try formatter.close()

        let result: ExecResult
        do {
            let build = try await runBuildScript(
                name: "opt-tools", rootDisk: builderRoot,
                mounts: [.block(format: "ext4", source: building.path, destination: "/opt/tools", options: [])],
                script: script, timeoutSeconds: timeoutSeconds, log: toolsDirectory.appending(path: "opt-tools.log"),
                readBack: Self.toolsEnvironmentPath, respectNetworkPolicy: firstUse)
            guard let text = build.readBack else {
                throw SpikeError("The script didn't write \(Self.toolsEnvironmentPath), so sandboxes couldn't find the tools.")
            }
            _ = try Self.environmentLines(text)
            result = build.result
        } catch {
            try? FileManager.default.removeItem(at: building)
            throw error
        }
        guard rename(building.path, toolsDisk.path) == 0 else {
            throw SpikeError("can't move the tools disk into place: \(errno)")
        }
        return (toolsDisk, result, (clock.now - start).seconds)
    }

    /// `KEY=VALUE` lines from an environment file. Blank lines and `#` comments are skipped;
    /// anything else that isn't a variable fails the build instead of reaching sandboxes.
    static func environmentLines(_ text: String) throws -> [String] {
        try text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { return nil }
            guard let equals = line.firstIndex(of: "="),
                  let first = line.first, first == "_" || (first.isASCII && first.isLetter),
                  line[..<equals].allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else {
                throw SpikeError("Not a KEY=VALUE line in \(toolsEnvironmentPath): \(line)")
            }
            return line
        }
    }

    /// Run an admin-supplied build with public internet access, or an automatic
    /// first-use build under the normal network policy. Save the log on failure.
    private func runBuildScript(
        name: String, rootDisk: URL, mounts: [Containerization.Mount], script: URL, timeoutSeconds: Int64, log logFile: URL,
        readBack: String? = nil, respectNetworkPolicy: Bool = false
    ) async throws -> (result: ExecResult, readBack: String?) {
        var (manager, image, _) = try await prepare()
        let account = try Account("build-\(name)")
        let proxy = try await EgressProxy.start(account: account.name, policy: {
            respectNetworkPolicy ? self.networkPolicy() : NetworkPolicy(mode: .anyPublicHost, allowedHosts: [])
        })
        defer { proxy.stop() }
        let container = try await makeContainer(
            account: account, disk: rootDisk, manager: &manager, image: image, proxy: proxy, mounts: mounts)
        let result: ExecResult
        var readBackText: String?
        do {
            try await container.create()
            try await container.start()
            try await EgressProxy.startGuestForwarder(in: container)
            if name == "opt-tools", try String(contentsOf: script, encoding: .utf8).contains("# PICO_INSTALL_FIL") {
                try await container.copyIn(from: FilService.resource("install-fil.sh"), to: URL(filePath: "/tmp/install-fil.sh"))
            }
            try await container.copyIn(from: script, to: URL(filePath: "/tmp/build.sh"))
            result = try await Self.exec(
                ["/bin/sh", "/tmp/build.sh"], environment: EgressProxy.guestEnvironment,
                in: container, timeoutSeconds: timeoutSeconds)
            if let readBack, result.exitCode == 0, !result.timedOut {
                let read = try await Self.exec(["cat", "--", readBack], in: container, timeoutSeconds: 30)
                readBackText = read.exitCode == 0 ? read.stdout : nil
            }
            _ = try await Self.exec("rm -f /tmp/build.sh; sync", in: container, timeoutSeconds: 30)
            try await container.stop()
        } catch {
            try? await container.stop()
            throw error
        }
        let output = "\(result.stdout)\n--- stderr\n\(result.stderr)\n--- exit \(result.exitCode)\n"
        try? output.write(to: logFile, atomically: true, encoding: .utf8)
        guard result.exitCode == 0, !result.timedOut else {
            throw SpikeError("The \(name) script failed (exit \(result.exitCode)); see \(logFile.path).")
        }
        return (result, readBackText)
    }

    /// The base image as ext4 with a JBD2 journal, so a crash while a sandbox writes leaves a
    /// disk the kernel repairs from the journal at the next mount. Containerization's
    /// `SnapshotManager` makes unjournaled snapshots, so the base is unpacked here instead.
    /// It's a sparse file: the capacity costs disk space only as the sandbox fills it.
    private func journaledBase(for image: Containerization.Image) async throws -> URL {
        let name = image.digest.replacingOccurrences(of: ":", with: "-")
        let base = basesDirectory.appending(path: "\(name).ext4")
        if FileManager.default.fileExists(atPath: base.path) { return base }
        try FileManager.default.createDirectory(at: basesDirectory, withIntermediateDirectories: true)
        // Unpack under a temporary name, then rename, so a partial disk is never used.
        let partial = basesDirectory.appending(path: ".\(name).\(UUID().uuidString).tmp")
        do {
            let unpacker = EXT4Unpacker(capacityInBytes: 64.gib(), journal: .default)
            _ = try await unpacker.unpack(image, for: .current, at: partial)
            guard rename(partial.path, base.path) == 0 else {
                throw SpikeError("can't move the base disk into place: \(errno)")
            }
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        log("unpacked \(image.reference) as a journaled base disk")
        return base
    }

    /// A new account disk: an APFS clone of the base, which shares its blocks until written.
    static func cloneBase(_ base: URL, to disk: URL) throws {
        try FileManager.default.createDirectory(at: disk.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard clonefile(base.path, disk.path, 0) == 0 else {
            throw SpikeError("can't clone the base disk: \(String(cString: strerror(errno)))")
        }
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
        var (manager, image, base) = try await prepare()
        let prepared = clock.now

        let disk = accountDisk.disk
        var createdDisk = false
        if !FileManager.default.fileExists(atPath: disk.path) {
            try Self.cloneBase(base, to: disk)
            createdDisk = true
        }
        let cloned = clock.now

        let proxy = network ? try await EgressProxy.start(account: account.name, policy: networkPolicy) : nil
        defer { proxy?.stop() }
        let container = try await makeContainer(account: account, disk: disk, manager: &manager, image: image, proxy: proxy)

        do {
            try await container.create()
            try await container.start()
            if proxy != nil { try await EgressProxy.startGuestForwarder(in: container) }
            let environment = await commandEnvironment(in: container)
            let booted = clock.now

            let result = try await Self.exec(
                ["/bin/sh", "-c", command], environment: environment,
                in: container, timeoutSeconds: timeoutSeconds)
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

    /// A container for the account's disk, created but not started. With a `proxy`, its socket
    /// is relayed into the guest; there is still no network device. `mounts` defaults to the
    /// tools disk, read-only at /opt/tools, when it has been built.
    func makeContainer(
        account: Account, disk: URL, manager: inout ContainerManager, image: Containerization.Image,
        proxy: EgressProxy? = nil, mounts: [Containerization.Mount]? = nil, filSocket: FilSocket? = nil
    ) async throws -> LinuxContainer {
        let extraMounts = mounts ?? (FileManager.default.fileExists(atPath: toolsDisk.path)
            ? [.block(format: "ext4", source: toolsDisk.path, destination: "/opt/tools", options: ["ro"])] : [])
        // ContainerManager writes the boot log to store/containers/<id>/.
        let id = "pico-\(account.name)"
        try FileManager.default.createDirectory(
            at: store.appending(path: "containers").appending(path: id),
            withIntermediateDirectories: true
        )
        return try await manager.create(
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
            config.mounts.append(contentsOf: extraMounts)
            if let proxy {
                config.sockets = [UnixSocketConfiguration(
                    source: URL(filePath: proxy.socketPath),
                    destination: URL(filePath: EgressProxy.guestSocketPath),
                    direction: .into)]
            }
            if let filSocket { config.sockets.append(filSocket.configuration) }
        }
    }

    /// Defaults for a model running commands: no pagers, colour or update notices, and no
    /// interactive installers.
    static let agentEnvironment = [
        "PAGER=cat", "GIT_PAGER=cat", "NO_COLOR=1", "TERM=dumb", "DEBIAN_FRONTEND=noninteractive",
        "PIP_DISABLE_PIP_VERSION_CHECK=1", "NPM_CONFIG_UPDATE_NOTIFIER=false", "NPM_CONFIG_FUND=false",
    ]

    /// `KEY=VALUE` entries with later keys replacing earlier ones, so the tools disk's PATH wins
    /// over the default. (With duplicates, Linux's getenv returns the first.)
    static func mergedEnvironment(_ entries: [String]) -> [String] {
        var merged: [String] = []
        var positions: [Substring: Int] = [:]
        for entry in entries {
            let key = entry.split(separator: "=", maxSplits: 1).first ?? Substring(entry)
            if let position = positions[key] {
                merged[position] = entry
            } else {
                positions[key] = merged.count
                merged.append(entry)
            }
        }
        return merged
    }

    /// Runs a shell command with `/bin/sh -c`.
    static func exec(_ command: String, in container: LinuxContainer, timeoutSeconds: Int64) async throws -> ExecResult {
        try await exec(["/bin/sh", "-c", command], in: container, timeoutSeconds: timeoutSeconds)
    }

    /// Runs `arguments` in the sandbox as root. The host kills the process if
    /// it hasn't exited after `timeoutSeconds`.
    static func exec(
        _ arguments: [String], workingDirectory: String = "/root", environment: [String] = [],
        in container: LinuxContainer, timeoutSeconds: Int64
    ) async throws -> ExecResult {
        let stdout = OutputBuffer()
        let stderr = OutputBuffer()
        let variables = Self.mergedEnvironment(
            ["PATH=\(LinuxProcessConfiguration.defaultPath)", "HOME=/root"] + Self.agentEnvironment + environment)
        let process = try await container.exec("exec-\(UUID().uuidString.prefix(8).lowercased())") { config in
            config.arguments = arguments
            config.workingDirectory = workingDirectory
            config.environmentVariables = variables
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

    /// The sandbox for a Pico user ID, which can be any string. Hashed so the
    /// ID never appears in paths or logs.
    static func forPicoUser(_ userID: String) -> Account {
        let digest = SHA256.hash(data: Data(userID.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return try! Account("u-\(hex)")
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

/// Collects a process's output, keeping the first `limit` bytes.
final class OutputBuffer: Writer, Sendable {
    static let limit = 1 << 20
    private let state = Mutex((data: Data(), dropped: 0))

    func write(_ data: Data) throws {
        state.withLock { state in
            let room = max(0, Self.limit - state.data.count)
            state.data.append(data.prefix(room))
            state.dropped += max(0, data.count - room)
        }
    }

    func close() throws {}

    var text: String {
        state.withLock { state in
            let text = String(decoding: state.data, as: UTF8.self)
            return state.dropped == 0 ? text : text + "\n[\(state.dropped) more bytes not kept]"
        }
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
