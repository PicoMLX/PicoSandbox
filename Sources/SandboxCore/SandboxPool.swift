import Containerization
import Foundation

/// The running sandboxes, one per account, for the MCP server.
///
/// - Operations on one account run one at a time; different accounts run in
///   parallel.
/// - A sandbox boots on its account's first command and shuts down after
///   `idleTimeout` without one. The benchmarks put a cold boot at about 0.3 s
///   and show that only shutdown gives memory back, so idle sandboxes stop soon.
/// - At most `maxRunning` VMs run or boot at once. A new one shuts down the
///   least recently used idle one; when all are busy or booting, the call fails.
/// - While a VM runs, the server holds its account's lock, so the command-line
///   tool can't restore or reset the disk underneath it.
actor SandboxPool {
    let host: SandboxHost
    let idleTimeout: Duration
    let maxRunning: Int

    private var manager: ContainerManager
    private let image: Containerization.Image
    /// The journaled base disk that new and reset sandboxes clone.
    private let base: URL

    private struct Running {
        let container: LinuxContainer
        let lock: FileHandle
        let proxy: EgressProxy?
        var lastUsed: ContinuousClock.Instant
    }

    private var running: [String: Running] = [:]
    /// Accounts whose VM is booting. A boot suspends before its VM is in `running`, so these
    /// count toward `maxRunning`; otherwise first commands from several accounts at once
    /// would all pass the check and boot.
    private var starting: Set<String> = []
    /// Shutdowns in progress, wherever they started (the reaper, making room, a checkpoint),
    /// so `shutDownAll` can wait for every VM to stop.
    private var stopping: [String: Task<Void, Never>] = [:]
    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(host: SandboxHost, idleTimeout: Duration, maxRunning: Int) async throws {
        let (manager, image, base) = try await host.prepare()
        self.host = host
        self.idleTimeout = idleTimeout
        self.maxRunning = maxRunning
        self.manager = manager
        self.image = image
        self.base = base
    }

    // MARK: Operations

    func run(_ account: Account, arguments: [String], workingDirectory: String, timeoutSeconds: Int64) async throws -> ExecResult {
        try await withAccount(account) {
            let container = try await self.container(for: account)
            return try await SandboxHost.exec(
                arguments, workingDirectory: workingDirectory,
                environment: self.host.commandEnvironment,
                in: container, timeoutSeconds: timeoutSeconds)
        }
    }

    func writeFile(_ account: Account, path: String, contents: Data) async throws {
        try await withAccount(account) {
            let container = try await self.container(for: account)
            let staging = self.host.root.appending(path: "staging").appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: staging)
            defer { try? FileManager.default.removeItem(at: staging) }
            try await container.copyIn(from: staging, to: URL(filePath: path))
        }
    }

    func checkpoints(_ account: Account) async throws -> [AccountDisk.Checkpoint] {
        try await withAccount(account) { try self.host.accountDisk(account).list() }
    }

    /// Checkpoints, restores and resets need the VM stopped, so the disk is
    /// cleanly unmounted.
    func withStoppedDisk<T: Sendable>(_ account: Account, _ body: @Sendable (AccountDisk) throws -> T) async throws -> T {
        try await withAccount(account) {
            await self.shutDown(account.name)
            let disk = self.host.accountDisk(account)
            let lock = try disk.tryLock()
            defer { try? lock.close() }
            _ = try disk.recover()
            return try body(disk)
        }
    }

    func baseSnapshot() async throws -> URL {
        base
    }

    // MARK: Lifecycle

    /// Shuts down sandboxes idle longer than `idleTimeout`, until cancelled.
    func reapIdle() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            let now = ContinuousClock.now
            let idle = running.filter { now - $0.value.lastUsed > idleTimeout }.map(\.key)
            for name in idle where running[name] != nil && !busy.contains(name) {
                busy.insert(name)
                await shutDown(name)
                release(name)
                log("[\(name)] shut down after \(idleTimeout) idle")
            }
        }
    }

    /// Stops every running VM, and waits for shutdowns that other callers started.
    func shutDownAll() async {
        for name in Array(running.keys) { await shutDown(name) }
        for stop in Array(stopping.values) { await stop.value }
    }

    private func container(for account: Account) async throws -> LinuxContainer {
        if var entry = running[account.name] {
            entry.lastUsed = .now
            running[account.name] = entry
            return entry.container
        }
        try await reserveSlot(for: account.name)
        defer { starting.remove(account.name) }
        let disk = host.accountDisk(account)
        let lock = try disk.tryLock()
        var proxy: EgressProxy?
        do {
            if let recovered = try disk.recover() { log("[\(account.name)] \(recovered)") }
            if !FileManager.default.fileExists(atPath: disk.disk.path) {
                try SandboxHost.cloneBase(base, to: disk.disk)
                log("[\(account.name)] new disk")
            }
            let start = ContinuousClock.now
            if host.network { proxy = try await EgressProxy.start(account: account.name, policy: host.networkPolicy) }
            // Without networking, create doesn't change the manager, so a copy is fine.
            var manager = self.manager
            let container = try await host.makeContainer(
                account: account, disk: disk.disk, manager: &manager, image: image, proxy: proxy)
            try await container.create()
            try await container.start()
            if proxy != nil { try await EgressProxy.startGuestForwarder(in: container) }
            running[account.name] = Running(container: container, lock: lock, proxy: proxy, lastUsed: .now)
            log("[\(account.name)] booted in \(ContinuousClock.now - start)\(proxy == nil ? "" : " with the filtered network")")
            return container
        } catch {
            proxy?.stop()
            try? lock.close()
            throw error
        }
    }

    /// Makes room for one more VM and counts `name` as booting. The last check and the
    /// reservation happen without a suspension between them, so concurrent boots can't
    /// both take the last slot.
    private func reserveSlot(for name: String) async throws {
        while running.count + starting.count >= maxRunning {
            guard let victim = running.filter({ !busy.contains($0.key) }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) else {
                throw SpikeError("All \(maxRunning) sandboxes are busy. Try again in a moment.")
            }
            let name = victim.key
            busy.insert(name)
            await shutDown(name)
            release(name)
            log("[\(name)] shut down to make room")
        }
        starting.insert(name)
    }

    private func shutDown(_ name: String) async {
        guard let entry = running.removeValue(forKey: name) else {
            // Someone else is stopping it; wait for them.
            await stopping[name]?.value
            return
        }
        let stop = Task {
            do {
                try await entry.container.stop()
            } catch {
                log("[\(name)] stop failed: \(error)")
            }
            entry.proxy?.stop()
            try? entry.lock.close()
        }
        stopping[name] = stop
        await stop.value
        if stopping[name] == stop { stopping[name] = nil }
    }

    // MARK: One operation per account at a time

    private func withAccount<T: Sendable>(_ account: Account, _ body: () async throws -> T) async throws -> T {
        await acquire(account.name)
        defer {
            if var entry = running[account.name] {
                entry.lastUsed = .now
                running[account.name] = entry
            }
            release(account.name)
        }
        return try await body()
    }

    private func acquire(_ name: String) async {
        guard busy.contains(name) else {
            busy.insert(name)
            return
        }
        // release() hands the account straight to the next waiter.
        await withCheckedContinuation { waiting[name, default: []].append($0) }
    }

    private func release(_ name: String) {
        if var queue = waiting[name], !queue.isEmpty {
            let next = queue.removeFirst()
            waiting[name] = queue.isEmpty ? nil : queue
            next.resume()
        } else {
            busy.remove(name)
        }
    }
}

func log(_ message: String) {
    let time = Date().formatted(date: .omitted, time: .standard)
    FileHandle.standardError.write(Data("\(time) \(message)\n".utf8))
}
