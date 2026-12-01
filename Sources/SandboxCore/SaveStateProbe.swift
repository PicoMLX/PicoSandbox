import Containerization
import Dispatch
import Foundation
import Virtualization

/// Answers one spike question: can a Containerization VM's memory be saved to
/// a file and restored, so an idle sandbox frees its memory but keeps its
/// running processes?
///
/// Containerization 0.57.0 doesn't wrap Virtualization's save and restore,
/// and its VM lives on a private dispatch queue, so this reaches the queue by
/// reflection. Spike-only: real code would need an upstream API or a fork.
enum SaveStateProbe {
    // Virtualization exposes VM save and restore only on Apple silicon.
    #if arch(arm64)
    static func run(host: SandboxHost, account: Account) async throws {
        var (manager, image, base) = try await host.prepare()
        let accountDisk = host.accountDisk(account)
        let lock = try accountDisk.lock()
        defer { try? lock.close() }
        if !FileManager.default.fileExists(atPath: accountDisk.disk.path) {
            try SandboxHost.cloneBase(base, to: accountDisk.disk)
        }

        let id = "pico-\(account.name)"
        try FileManager.default.createDirectory(
            at: host.store.appending(path: "containers").appending(path: id), withIntermediateDirectories: true)
        let container = try await manager.create(
            id,
            image: image,
            rootfs: .block(format: "ext4", source: accountDisk.disk.path, destination: "/", options: []),
            networking: false,
            vm: VMResources(cpus: host.cpus, memoryInBytes: host.memoryMiB.mib() + VMResources.guestMemoryOverhead)
        ) { config in
            config.cpus = host.cpus
            config.memoryInBytes = host.memoryMiB.mib()
            config.process.arguments = ["sleep", "infinity"]
        }
        try await container.create()
        try await container.start()
        do {
            try await probe(container, host: host, account: account)
            try await container.stop()
        } catch {
            try? await container.stop()
            throw error
        }
    }

    private static func probe(_ container: LinuxContainer, host: SandboxHost, account: Account) async throws {

        // A background process whose survival shows the restore kept running state.
        let marker = try await SandboxHost.exec(
            "nohup sh -c 'while true; do date +%s > /tmp/tick; sleep 1; done' >/dev/null 2>&1 & echo $!",
            in: container, timeoutSeconds: 10)
        print("background process pid \(marker.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")

        let saveFile = host.root.appending(path: "bench/\(account.name).vmstate")
        try FileManager.default.createDirectory(at: saveFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: saveFile)

        let clock = ContinuousClock()
        try await container.withVirtualMachineInstance { instance in
            guard let instance = instance as? VZVirtualMachineInstance else {
                throw SpikeError("not a Virtualization VM")
            }
            guard let queue = Mirror(reflecting: instance).children.first(where: { $0.label == "queue" })?.value as? DispatchQueue else {
                throw SpikeError("can't reach the VM's queue")
            }
            nonisolated(unsafe) let vm = instance.vzVirtualMachine

            try await instance.pause()
            var start = clock.now
            try await onQueue(queue) { done in vm.saveMachineStateTo(url: saveFile, completionHandler: done) }
            let saveTime = (clock.now - start).seconds
            let size = (try? saveFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
            print(String(format: "saved in %.2f s, file %d MB (VM memory %d MB)", saveTime, size / 1_048_576, Int(host.memoryMiB + 128)))

            start = clock.now
            try await onQueue(queue) { done in vm.stop(completionHandler: done) }
            print(String(format: "stopped the VM in %.2f s (memory freed)", (clock.now - start).seconds))

            start = clock.now
            try await onQueue(queue) { done in vm.restoreMachineStateFrom(url: saveFile, completionHandler: done) }
            try await instance.resume()
            print(String(format: "restored and resumed in %.2f s", (clock.now - start).seconds))
        }

        let start = clock.now
        let after = try await SandboxHost.exec(
            "sleep 2; echo tick=$(cat /tmp/tick) now=$(date +%s); ps -eo pid,args | grep -c '[w]hile true'",
            in: container, timeoutSeconds: 20)
        print(String(format: "first command after restore took %.2f s (includes a 2 s sleep)", (clock.now - start).seconds))
        print(after.stdout, after.stderr, "exit \(after.exitCode)")
        try? FileManager.default.removeItem(at: saveFile)
    }

    /// Runs a Virtualization call on the VM's own queue, as Virtualization requires.
    private static func onQueue(
        _ queue: DispatchQueue,
        _ body: @escaping @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                body { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }
    }
    #else
    static func run(host: SandboxHost, account: Account) async throws {
        throw SpikeError("The VM save-state probe requires Apple silicon.")
    }
    #endif
}
