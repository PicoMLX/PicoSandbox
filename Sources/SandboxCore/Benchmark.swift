import Containerization
import Darwin
import Foundation
import Virtualization

/// Times each step of a sandbox's life and samples the VM's memory on the Mac.
/// Every run starts from a fresh clone of the base image in `root/bench/`.
struct Benchmark {
    let host: SandboxHost
    let runs: Int

    struct Stats: Codable {
        var n: Int
        var median: Double
        var p95: Double
        var min: Double
        var max: Double
    }

    struct Report: Codable {
        var date: Date
        var macOS: String
        var kernel: String
        var image: String
        var cpus: Int
        var memoryMiB: UInt64
        var runs: Int
        /// Seconds per step.
        var times: [String: Stats]
        /// The VM process's physical footprint on the Mac, in MiB.
        var memoryFootprintMiB: [String: Stats]
        /// Allocated bytes on the Mac. APFS clones share blocks, so these overlap.
        var diskMiB: [String: Double]
    }

    func run() async throws -> Report {
        let (manager, image, snapshots) = try await host.prepare()
        guard let base = try await snapshots.get(image) else { throw SpikeError("no base snapshot") }
        let folder = host.root.appending(path: "bench")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let small = folder.appending(path: "1mb.bin")
        let large = folder.appending(path: "100mb.bin")
        try Self.randomFile(at: small, bytes: 1 << 20)
        try Self.randomFile(at: large, bytes: 100 << 20)

        var times: [String: [Double]] = [:]
        var memory: [String: [Double]] = [:]
        var disk: [String: Double] = [:]
        let clock = ContinuousClock()
        func time<T>(_ step: String, _ body: () async throws -> T) async throws -> T {
            let start = clock.now
            let value = try await body()
            times[step, default: []].append((clock.now - start).seconds)
            return value
        }

        for index in 1...runs {
            print("run \(index)/\(runs)")
            let account = AccountDisk(directory: folder.appending(path: "account"))
            try? FileManager.default.removeItem(at: account.directory)
            try FileManager.default.createDirectory(at: account.directory, withIntermediateDirectories: true)

            try await time("new sandbox (clone base)") {
                guard clonefile(base.path, account.disk.path, 0) == 0 else { throw SpikeError("clonefile: \(errno)") }
            }

            var vm = try await boot(manager: manager, image: image, disk: account.disk, step: "cold boot to first command", time: time)
            if let footprint = vm.footprintMiB() { memory["idle after boot", default: []].append(footprint) }

            for _ in 0..<5 {
                _ = try await time("command round trip (true)") { try await SandboxHost.exec("true", in: vm.container, timeoutSeconds: 10) }
            }
            for (name, file) in [("1 MB", small), ("100 MB", large)] {
                let guestPath = URL(filePath: "/root/\(file.lastPathComponent)")
                try await time("copy in \(name)") { try await vm.container.copyIn(from: file, to: guestPath) }
                let back = folder.appending(path: "out-\(file.lastPathComponent)")
                try? FileManager.default.removeItem(at: back)
                try await time("copy out \(name)") { try await vm.container.copyOut(from: guestPath, to: back) }
            }

            // A stand-in for a build until the build image is approved: fill the
            // guest's page cache, then free it inside the guest.
            _ = try await SandboxHost.exec(
                "dd if=/dev/urandom of=/root/fill bs=1M count=512 status=none && sync",
                in: vm.container, timeoutSeconds: 120)
            if let footprint = vm.footprintMiB() { memory["after writing 512 MB in the guest", default: []].append(footprint) }
            // Deleting the file drops its cached pages inside the guest.
            _ = try await SandboxHost.exec("rm /root/fill && sync", in: vm.container, timeoutSeconds: 60)
            if let footprint = vm.footprintMiB() { memory["after freeing it in the guest", default: []].append(footprint) }

            try await time("pause") { try await vm.container.withVirtualMachineInstance { try await $0.pause() } }
            if let footprint = vm.footprintMiB() { memory["paused", default: []].append(footprint) }
            try await time("resume to first command") {
                try await vm.container.withVirtualMachineInstance { try await $0.resume() }
                _ = try await SandboxHost.exec("true", in: vm.container, timeoutSeconds: 10)
            }

            try await time("shut down") { try await vm.container.stop() }
            // The VM's process exits on shutdown, which frees all its memory.
            memory["after shutdown", default: []].append(vm.footprintMiB() ?? 0)

            if index == 1 {
                disk["base image snapshot"] = Self.allocatedMiB(base)
                disk["account disk after the run"] = Self.allocatedMiB(account.disk)
            }

            let checkpoint = try await time("checkpoint") { try account.createCheckpoint(label: "bench") }
            try await time("restore checkpoint") { try account.restore(from: checkpoint.url, undoLabel: "before-restore") }
            vm = try await boot(manager: manager, image: image, disk: account.disk, step: "cold boot after restore", time: time)
            try await vm.container.stop()

            try await time("reset to first command") {
                try account.restore(from: base, undoLabel: "before-reset")
                vm = try await boot(manager: manager, image: image, disk: account.disk, step: nil, time: time)
            }
            try await vm.container.stop()
        }
        try? FileManager.default.removeItem(at: folder)

        return Report(
            date: Date(),
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            kernel: host.kernelPath.lastPathComponent,
            image: "\(image.reference) \(image.digest)",
            cpus: host.cpus,
            memoryMiB: host.memoryMiB,
            runs: runs,
            times: times.mapValues(Self.stats),
            memoryFootprintMiB: memory.mapValues(Self.stats),
            diskMiB: disk
        )
    }

    struct BootedVM {
        var container: LinuxContainer
        var pid: pid_t?

        func footprintMiB() -> Double? {
            guard let pid else { return nil }
            var info = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard result == 0 else { return nil }
            return Double(info.ri_phys_footprint) / 1_048_576
        }
    }

    private func boot(
        manager: ContainerManager,
        image: Containerization.Image,
        disk: URL,
        step: String?,
        time: (String, () async throws -> Void) async throws -> Void
    ) async throws -> BootedVM {
        var manager = manager
        let id = "pico-bench"
        try FileManager.default.createDirectory(
            at: host.store.appending(path: "containers").appending(path: id), withIntermediateDirectories: true)
        let before = Set(Self.virtualMachinePIDs())
        let container = try await manager.create(
            id,
            image: image,
            rootfs: .block(format: "ext4", source: disk.path, destination: "/", options: []),
            networking: false,
            vm: VMResources(cpus: host.cpus, memoryInBytes: host.memoryMiB.mib() + VMResources.guestMemoryOverhead)
        ) { config in
            config.cpus = host.cpus
            config.memoryInBytes = host.memoryMiB.mib()
            config.process.arguments = ["sleep", "infinity"]
        }
        let start = {
            try await container.create()
            try await container.start()
            _ = try await SandboxHost.exec("true", in: container, timeoutSeconds: 10)
        }
        if let step { try await time(step, start) } else { try await start() }
        let pid = Self.virtualMachinePIDs().first { !before.contains($0) }
        return BootedVM(container: container, pid: pid)
    }

    /// Virtualization runs each VM in its own XPC service process.
    static func virtualMachinePIDs() -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return pids.prefix(max(0, count)).filter { pid in
            proc_pidpath(pid, &path, UInt32(path.count)) > 0
                && String(cString: path).hasSuffix("com.apple.Virtualization.VirtualMachine")
        }
    }

    static func stats(_ values: [Double]) -> Stats {
        let sorted = values.sorted()
        let rank = { (p: Double) in sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))] }
        return Stats(n: sorted.count, median: rank(0.5), p95: rank(0.95), min: sorted.first ?? 0, max: sorted.last ?? 0)
    }

    static func allocatedMiB(_ url: URL) -> Double {
        let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
        return Double(values?.totalFileAllocatedSize ?? 0) / 1_048_576
    }

    static func randomFile(at url: URL, bytes: Int) throws {
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, bytes) }
        try data.write(to: url)
    }
}
