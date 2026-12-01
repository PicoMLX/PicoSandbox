import Containerization
import Foundation

/// The running sandboxes, one per account, for the MCP server.
///
/// - Operations on one account run one at a time; different accounts run in
///   parallel.
/// - A sandbox boots on its account's first command and shuts down after
///   `idleTimeout` without one. The benchmarks put a cold boot at about 0.3 s
///   and show that only shutdown gives memory back, so idle sandboxes stop soon.
///   Each running sandbox has its own idle timer, restarted after every
///   operation, so with no sandboxes running the pool sets no timers at all.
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
        /// Read at boot from the tools disk this VM mounted, and kept for its lifetime.
        let environment: [String]
        var lastUsed: ContinuousClock.Instant
    }

    private var running: [String: Running] = [:]
    /// Accounts whose VM is booting. A boot suspends before its VM is in `running`, so these
    /// count toward `maxRunning`; otherwise first commands from several accounts at once
    /// would all pass the check and boot.
    private var starting: Set<String> = []
    /// For each running sandbox, the task that stops it once it has been idle for `idleTimeout`.
    private var idleTimers: [String: Task<Void, Never>] = [:]
    /// Shutdowns in progress, wherever they started (an idle timer, making room, a checkpoint),
    /// so `shutDownAll` can wait for every VM to stop. A stopping VM still holds its memory,
    /// so it counts toward `maxRunning` too. Each shutdown removes its own entry before it
    /// finishes, so whoever awaits it sees the slot free.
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
            let sandbox = try await self.sandbox(for: account)
            return try await SandboxHost.exec(
                arguments, workingDirectory: workingDirectory,
                environment: sandbox.environment,
                in: sandbox.container, timeoutSeconds: timeoutSeconds)
        }
    }

    func writeFile(_ account: Account, path: String, contents: Data) async throws {
        try await withAccount(account) {
            let container = try await self.sandbox(for: account).container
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

    /// Stops every running VM, and waits for shutdowns that other callers started.
    func shutDownAll() async {
        for timer in idleTimers.values { timer.cancel() }
        idleTimers.removeAll()
        for name in Array(running.keys) { await shutDown(name) }
        for stop in Array(stopping.values) { await stop.value }
    }

    /// Restarts `name`'s idle timer, after each operation on a running sandbox.
    private func restartIdleTimer(_ name: String) {
        idleTimers[name]?.cancel()
        guard running[name] != nil else {
            idleTimers[name] = nil
            return
        }
        idleTimers[name] = Task { [idleTimeout] in
            do { try await Task.sleep(for: idleTimeout) } catch { return }
            await self.stopIfIdle(name)
        }
    }

    private func stopIfIdle(_ name: String) async {
        // A sandbox in use now gets a new timer when its operation ends.
        guard let entry = running[name], !busy.contains(name),
              ContinuousClock.now - entry.lastUsed >= idleTimeout else { return }
        busy.insert(name)
        await shutDown(name)
        release(name)
        log("[\(name)] shut down after \(idleTimeout) idle")
    }

    /// The account's running VM, booted if needed.
    private func sandbox(for account: Account) async throws -> Running {
        if var entry = running[account.name] {
            entry.lastUsed = .now
            running[account.name] = entry
            return entry
        }
        try await reserveSlot(for: account.name)
        defer { starting.remove(account.name) }
        let disk = host.accountDisk(account)
        let lock = try disk.tryLock()
        var proxy: EgressProxy?
        var container: LinuxContainer?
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
            let booting = try await host.makeContainer(
                account: account, disk: disk.disk, manager: &manager, image: image, proxy: proxy)
            container = booting
            try await booting.create()
            try await booting.start()
            if proxy != nil { try await EgressProxy.startGuestForwarder(in: booting) }
            let entry = Running(
                container: booting, lock: lock, proxy: proxy,
                environment: await host.commandEnvironment(in: booting), lastUsed: .now)
            running[account.name] = entry
            log("[\(account.name)] booted in \(ContinuousClock.now - start)\(proxy == nil ? "" : " with the filtered network")")
            return entry
        } catch {
            // A VM that got partway up isn't in `running`, so nothing else would stop it. Stop
            // it before giving up the lock, so a checkpoint or restore finds the disk unmounted.
            if let container { try? await container.stop() }
            proxy?.stop()
            try? lock.close()
            throw error
        }
    }

    /// Makes room for one more VM and counts `name` as booting. Running, booting and stopping
    /// VMs all count. The last check and the reservation happen without a suspension between
    /// them, so concurrent boots can't both take the last slot.
    private func reserveSlot(for name: String) async throws {
        while running.count + starting.count + stopping.count >= maxRunning {
            if let victim = running.filter({ !busy.contains($0.key) }).min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                let victimName = victim.key
                busy.insert(victimName)
                await shutDown(victimName)
                release(victimName)
                log("[\(victimName)] shut down to make room")
            } else if let stop = stopping.values.first {
                // A VM is on its way down; its slot frees when it has stopped.
                await stop.value
            } else {
                throw SpikeError("All \(maxRunning) sandboxes are busy. Try again in a moment.")
            }
        }
        starting.insert(name)
    }

    private func shutDown(_ name: String) async {
        guard let entry = running.removeValue(forKey: name) else {
            // Someone else is stopping it; wait for them.
            await stopping[name]?.value
            return
        }
        idleTimers.removeValue(forKey: name)?.cancel()
        // Isolated to the pool, so it can't start before `stopping` holds it, and it gives
        // the slot back before anyone awaiting it resumes.
        let stop = Task {
            do {
                try await entry.container.stop()
            } catch {
                log("[\(name)] stop failed: \(error)")
            }
            entry.proxy?.stop()
            try? entry.lock.close()
            self.stopping[name] = nil
        }
        stopping[name] = stop
        await stop.value
    }

    // MARK: One operation per account at a time

    private func withAccount<T: Sendable>(_ account: Account, _ body: () async throws -> T) async throws -> T {
        await acquire(account.name)
        defer {
            if var entry = running[account.name] {
                entry.lastUsed = .now
                running[account.name] = entry
            }
            restartIdleTimer(account.name)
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
