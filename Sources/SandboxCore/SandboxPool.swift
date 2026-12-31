import Containerization
import Foundation
import Synchronization

/// The running sandboxes, one per account, for the MCP server.
///
/// - Operations on one account run one at a time; different accounts run in
///   parallel. A call that's cancelled while it waits its turn never starts.
/// - A sandbox boots on its account's first command and shuts down after
///   `idleTimeout` without one. The benchmarks put a cold boot at about 0.3 s
///   and show that only shutdown gives memory back, so idle sandboxes stop soon.
///   Each running sandbox has its own idle timer, restarted after every
///   operation, so with no sandboxes running the pool sets no timers at all.
/// - At most `maxRunning` VMs run or boot at once. A new one shuts down the
///   least recently used idle one; when all are busy or booting, the call fails.
/// - While a VM runs, the server holds its account's lock, so the command-line
///   tool can't restore or reset the disk underneath it.
/// - A VM that fails to stop may still have its disk mounted. Its account keeps
///   the lock and its slot until the app quits, which ends the VM, and refuses
///   boots, checkpoints, restores and resets until then.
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
        let filSocket: FilSocket?
        var fil: FilService?
        var viewer: (id: UUID, pairing: FilPairing)?
        /// Read at boot from the tools disk this VM mounted, and kept for its lifetime.
        let environment: [String]
        var lastUsed: ContinuousClock.Instant
    }

    private var running: [String: Running] = [:]
    private var installingFil: Task<Void, Error>?
    private var closing = false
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
    /// Accounts whose VM failed to stop, with the account lock that's kept for them. The VM
    /// may still be running with the disk mounted, so a second VM, a checkpoint or a restore
    /// could corrupt it. Each counts toward `maxRunning`, since it may still hold its memory.
    private var stuck: [String: FileHandle] = [:]
    private let queue = AccountQueue()
    /// Checks the Mac's free space while any sandbox runs; see `watchFreeSpace`.
    private var spaceWatch: Task<Void, Never>?
    static let spaceCheckInterval = Duration.seconds(5)

    static let stuckMessage = """
        This sandbox's computer didn't shut down cleanly, so its disk is locked to keep it safe. \
        Quit and reopen Pico Sandbox to use it again.
        """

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

    /// The standard tools image already includes Fil. A fresh Ubuntu-only install
    /// can build just Fil in a disposable guest, once, through the normal allowlist.
    /// Never run the installer in a user's VM or replace a pre-existing tools disk.
    private func ensureFilDisk() async throws {
        guard !closing else { throw CancellationError() }
        if let installingFil { return try await installingFil.value }
        if FileManager.default.fileExists(atPath: host.toolsDisk.path) { return }
        guard host.network, host.networkPolicy().mode != .off else {
            throw SpikeError("Fil needs a tools disk. Install one offline or enable internet access for the initial download.")
        }
        let install = Task { [host] in
            // The builder is a real VM. Concurrent first calls share this slot and
            // no caller holds an account lock while the builder needs to evict one.
            let name = "build-opt-tools"
            try await self.reserveSlot(for: name)
            defer { self.starting.remove(name) }
            try Task.checkCancellation()
            var builder = host
            builder.baseName = nil
            builder.memoryMiB = max(4096, host.memoryMiB)
            do {
                _ = try await builder.buildToolsDisk(
                    script: FilService.resource("install-fil.sh"), capacity: 6 << 30,
                    timeoutSeconds: 900, firstUse: true)
            } catch {
                log("Fil install failed: \(error)")
                throw SpikeError("Fil installation failed. Check Pico Sandbox’s allowed hosts and the tools build log on the server Mac.")
            }
        }
        installingFil = install
        defer { installingFil = nil }
        try await install.value
    }

    /// Call only inside withAccount. A new browser port is a new Fil origin.
    /// Shut the old process down before reopening the same database.
    private func fil(for account: Account, pairing: (UUID, FilPairing)? = nil) async throws -> FilService {
        if let current = running[account.name]?.fil, pairing == nil { return current }
        try Task.checkCancellation()
        if let entry = running[account.name], entry.filSocket == nil {
            // First use after this VM booted without a tools disk.
            await shutDown(account.name)
        }
        let entry = try await sandbox(for: account)
        guard let socket = entry.filSocket else { throw SpikeError("The Fil tools disk isn’t mounted.") }
        guard entry.viewer == nil else { throw SpikeError("Fil is already open for this account.") }
        if let old = entry.fil {
            running[account.name]?.fil = nil
            await old.stop()
        }
        let relay = pairing == nil ? nil : try await FilRelay.start(socketPath: socket.url.path)
        let service = try await FilService.start(in: entry.container, socket: socket, port: relay?.port ?? 4747)
        guard running[account.name]?.filSocket === socket else {
            await service.stop()
            throw SpikeError("The sandbox stopped while opening Fil.")
        }
        running[account.name]?.fil = service
        if let (id, window) = pairing, let relay {
            running[account.name]?.viewer = (id, window)
            let session = FilSession(id: id, port: relay.port, token: relay.token)
            let accepted = await window.present(session) { [weak self] in
                relay.stop()
                Task { await self?.releaseViewer(account.name, id: id) }
            }
            guard accepted else {
                releaseViewer(account.name, id: id)
                throw SpikeError("The Fil window closed before pairing finished.")
            }
        }
        return service
    }

    private func releaseViewer(_ name: String, id: UUID) {
        guard running[name]?.viewer?.id == id else { return }
        running[name]?.viewer = nil
        running[name]?.lastUsed = .now
        restartIdleTimer(name)
    }

    func filRequest(_ account: Account, body: Data) async throws -> Data {
        try await ensureFilDisk()
        return try await withAccount(account) {
            let service = try await self.fil(for: account)
            do {
                return try await service.client.send(body)
            } catch {
                // A dead guest process must not poison later calls. Never retry the edit.
                if self.running[account.name]?.viewer == nil, self.running[account.name]?.fil?.process === service.process {
                    self.running[account.name]?.fil = nil
                    await service.stop()
                }
                throw error
            }
        }
    }

    func openFil(_ account: Account, window: FilPairing, code: String) async throws {
        let id = try await window.claim(code)
        do {
            try await ensureFilDisk()
            try await withAccount(account) {
                guard await window.isWaiting(for: id) else { throw CancellationError() }
                _ = try await self.fil(for: account, pairing: (id, window))
            }
        } catch {
            await window.end(id, message: "Couldn’t open Fil. Check the Pico Sandbox tools disk and internet settings.")
            throw error
        }
    }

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

    /// Reads a UTF-8 text file of at most `maxBytes` from the sandbox, changes it with `change`,
    /// and writes it back, all in one turn on the account. copyIn truncates the file in place
    /// rather than replacing it, so the file keeps its permissions.
    func editFile<T: Sendable>(
        _ account: Account, path: String, maxBytes: Int, _ change: (String) throws -> (String, T)
    ) async throws -> T {
        try await withAccount(account) {
            let container = try await self.sandbox(for: account).container
            let info = try await SandboxHost.exec(["/bin/sh", "-c", """
                [ -e "$1" ] || { echo "No such file: $1" >&2; exit 1; }
                [ -f "$1" ] || { echo "Not a file: $1" >&2; exit 1; }
                stat -L -c %s "$1"
                """, "pico-size", path], in: container, timeoutSeconds: 30)
            guard info.exitCode == 0, let size = Int(info.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw SpikeError(info.stderr.isEmpty ? "Can't read \(path)." : info.stderr)
            }
            guard size <= maxBytes else { throw SpikeError("\(path) is over \(maxBytes >> 20) MB; edit it with run instead.") }

            let staging = self.host.root.appending(path: "staging")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let copy = staging.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: copy) }
            try await container.copyOut(from: URL(filePath: path), to: copy)
            guard let text = FileTools.text(try Data(contentsOf: copy)) else {
                throw SpikeError("\(path) isn't UTF-8 text, so edit_file can't change it.")
            }
            let (changed, result) = try change(text)
            try Data(changed.utf8).write(to: copy)
            try await container.copyIn(from: copy, to: URL(filePath: path))
            return result
        }
    }

    /// A file from the account's VM, at most `maxBytes`. The VM first copies at most
    /// `maxBytes + 1` bytes of it to a temporary file, and that copy comes to the Mac, so a file
    /// that grows after the size check, or a huge sparse one, can't send more. Links resolve in
    /// the VM.
    func copyOutFile(_ account: Account, path: String, maxBytes: Int) async throws -> Data {
        try await withAccount(account) {
            let container = try await self.sandbox(for: account).container
            let copy = try await SandboxHost.exec(["/bin/sh", "-c", """
                [ -e "$1" ] || { echo "No such file: $1" >&2; exit 1; }
                [ -f "$1" ] || { echo "Not a file: $1" >&2; exit 1; }
                size=$(stat -L -c %s "$1") || exit 1
                [ "$size" -le "$2" ] || { echo "$size"; exit 3; }
                mkdir -p /tmp/pico-share && t=$(mktemp /tmp/pico-share/XXXXXXXX) || exit 1
                head -c "$(($2 + 1))" "$1" > "$t" || { rm -f "$t"; exit 1; }
                echo "$t"
                """, "pico-share", path, String(maxBytes)], in: container, timeoutSeconds: 60)
            let output = copy.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if copy.exitCode == 3, let size = Int(output) { throw SpikeError(FileTools.tooBigToShare(path, size: size)) }
            guard copy.exitCode == 0, output.hasPrefix("/tmp/pico-share/") else {
                throw SpikeError(copy.stderr.isEmpty ? "Can't read \(path)." : copy.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            let staging = self.host.root.appending(path: "staging")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let local = staging.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: local) }
            var failure: (any Error)?
            do { try await container.copyOut(from: URL(filePath: output), to: local) } catch { failure = error }
            _ = try? await SandboxHost.exec(["rm", "-f", output], in: container, timeoutSeconds: 30)
            if let failure { throw failure }
            let data = try Data(contentsOf: local)
            guard data.count <= maxBytes else { throw SpikeError(FileTools.tooBigToShare(path, size: data.count)) }
            return data
        }
    }

    func checkpoints(_ account: Account) async throws -> [AccountDisk.Checkpoint] {
        try await withAccount(account) { try self.host.accountDisk(account).list() }
    }

    /// Checkpoints aren't mounted, so deleting one doesn't stop the VM.
    func deleteCheckpoint(_ account: Account, id: String) async throws {
        try await withAccount(account) {
            // A stop the free-space check started; its outcome decides who holds the lock.
            await self.stopping[account.name]?.value
            let disk = self.host.accountDisk(account)
            // A running or stuck VM holds the account's lock, and booted after `recover()`.
            // Otherwise take the lock, so the command-line tool isn't restoring from this
            // checkpoint meanwhile, and finish an interrupted restore that may still need it.
            let lock = self.running[account.name] == nil && self.stuck[account.name] == nil
                ? try disk.tryLock() : nil
            defer { try? lock?.close() }
            if lock != nil, let recovered = try disk.recover() { log("[\(account.name)] \(recovered)") }
            try disk.deleteCheckpoint(id: id)
        }
    }

    /// Checkpoints, restores and resets need the VM stopped, so the disk is
    /// cleanly unmounted.
    func withStoppedDisk<T: Sendable>(_ account: Account, _ body: @Sendable (AccountDisk) throws -> T) async throws -> T {
        try await withAccount(account) {
            await self.shutDown(account.name)
            if self.stuck[account.name] != nil { throw SpikeError(Self.stuckMessage) }
            // The last point before the disk changes. A call cancelled meanwhile only stopped
            // the VM, which boots again on the next command.
            try Task.checkCancellation()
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
        closing = true
        installingFil?.cancel()
        _ = await installingFil?.result
        spaceWatch?.cancel()
        spaceWatch = nil
        for timer in idleTimers.values { timer.cancel() }
        idleTimers.removeAll()
        for name in Array(running.keys) { await shutDown(name) }
        for stop in Array(stopping.values) { await stop.value }
    }

    /// Restarts `name`'s idle timer, after each operation on a running sandbox.
    private func restartIdleTimer(_ name: String) {
        idleTimers[name]?.cancel()
        guard let entry = running[name], entry.viewer == nil else {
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
        guard let entry = running[name], entry.viewer == nil, ContinuousClock.now - entry.lastUsed >= idleTimeout,
              queue.tryAcquire(name) else { return }
        await shutDown(name)
        queue.release(name)
        if stuck[name] == nil { log("[\(name)] shut down after \(idleTimeout) idle") }
    }

    /// While any sandbox runs, checks the Mac's free space every `spaceCheckInterval`, and stops
    /// every running sandbox when it's below `SandboxHost.freeSpaceFloor`: a command can write
    /// until its disk reaches 64 GiB, and those blocks come out of the Mac's own free space.
    /// With no sandbox running there's nothing to check, so the task ends.
    private func watchFreeSpace() {
        guard spaceWatch == nil else { return }
        spaceWatch = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.spaceCheckInterval) } catch { return }
                guard !running.isEmpty || !starting.isEmpty else { break }
                do {
                    try host.requireFreeSpace()
                } catch {
                    log("low on free space: stopping \(running.count) sandboxes")
                    for name in Array(running.keys) { await shutDown(name) }
                }
            }
            spaceWatch = nil
        }
    }

    /// The account's running VM, booted if needed.
    private func sandbox(for account: Account) async throws -> Running {
        guard !closing else { throw CancellationError() }
        if var entry = running[account.name] {
            entry.lastUsed = .now
            running[account.name] = entry
            return entry
        }
        if stuck[account.name] != nil { throw SpikeError(Self.stuckMessage) }
        try host.requireFreeSpace()
        try await reserveSlot(for: account.name)
        defer { starting.remove(account.name) }
        let disk = host.accountDisk(account)
        let lock = try disk.tryLock()
        var proxy: EgressProxy?
        // Set once the VM exists. If `create()` fails, Containerization stops the VM itself.
        var created: LinuxContainer?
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
            let filSocket = FileManager.default.fileExists(atPath: host.toolsDisk.path) ? try FilSocket() : nil
            let booting = try await host.makeContainer(
                account: account, disk: disk.disk, manager: &manager, image: image, proxy: proxy, filSocket: filSocket)
            try await booting.create()
            created = booting
            try await booting.start()
            if proxy != nil { try await EgressProxy.startGuestForwarder(in: booting) }
            let entry = Running(
                container: booting, lock: lock, proxy: proxy, filSocket: filSocket,
                environment: await host.commandEnvironment(in: booting), lastUsed: .now)
            running[account.name] = entry
            watchFreeSpace()
            log("[\(account.name)] booted in \(ContinuousClock.now - start)\(proxy == nil ? "" : " with the filtered network")")
            return entry
        } catch {
            // A VM that got partway up isn't in `running`, so nothing else would stop it. Stop
            // it before giving up the lock, so a checkpoint or restore finds the disk unmounted.
            proxy?.stop()
            if let created {
                do {
                    try await stopVM(created)
                } catch let stopError {
                    log("[\(account.name)] stop failed after a failed boot: \(stopError); disk stays locked")
                    stuck[account.name] = lock
                    throw error
                }
            }
            try? lock.close()
            throw error
        }
    }

    /// Stops a VM, or fails as if it couldn't when `SandboxHost.simulateStopFailure` is set, for
    /// the regression test. The simulated failure leaves the VM running with its disk mounted.
    private func stopVM(_ container: LinuxContainer) async throws {
        if host.simulateStopFailure { throw SpikeError("simulated stop failure") }
        try await container.stop()
    }

    /// Makes room for one more VM and counts `name` as booting. Running, booting and stopping
    /// VMs all count. The last check and the reservation happen without a suspension between
    /// them, so concurrent boots can't both take the last slot.
    private func reserveSlot(for name: String) async throws {
        while running.count + starting.count + stopping.count + stuck.count >= maxRunning {
            // The least recently used idle one; `tryAcquire` takes it, so no call starts on it.
            let byAge = running.filter { $0.value.viewer == nil }.sorted { $0.value.lastUsed < $1.value.lastUsed }.map(\.key)
            if let victimName = byAge.first(where: { queue.tryAcquire($0) }) {
                await shutDown(victimName)
                queue.release(victimName)
                if stuck[victimName] == nil { log("[\(victimName)] shut down to make room") }
            } else if let stop = stopping.values.first {
                // A VM is on its way down; its slot frees when it has stopped.
                await stop.value
            } else if !stuck.isEmpty {
                throw SpikeError("""
                    \(stuck.count) of the \(maxRunning) sandbox slots are held by computers that didn't \
                    shut down cleanly, and the rest are busy. Quit and reopen Pico Sandbox to free them.
                    """)
            } else {
                throw SpikeError("All \(maxRunning) sandboxes are busy. Try again in a moment.")
            }
        }
        starting.insert(name)
    }

    /// Stops `name`'s VM. If the stop fails, the account goes into `stuck`: it keeps its lock and
    /// its slot, since the VM may still have the disk mounted.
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
            // The network goes either way: a VM that didn't stop must not reach out.
            defer { entry.proxy?.stop() }
            if let viewer = entry.viewer {
                await viewer.pairing.end(viewer.id, message: "The sandbox stopped. Pair again to reopen your workspace.")
            }
            await entry.fil?.stop()
            do {
                try await self.stopVM(entry.container)
                try? entry.lock.close()
            } catch {
                log("[\(name)] stop failed: \(error); its disk stays locked until Pico Sandbox restarts")
                self.stuck[name] = entry.lock
            }
            self.stopping[name] = nil
        }
        stopping[name] = stop
        await stop.value
    }

    // MARK: One operation per account at a time

    /// Runs `body` with the account to itself. Throws `CancellationError` without running `body`
    /// if the call is cancelled before its turn comes.
    private func withAccount<T: Sendable>(_ account: Account, _ body: () async throws -> T) async throws -> T {
        try await queue.acquire(account.name)
        defer {
            if var entry = running[account.name] {
                entry.lastUsed = .now
                running[account.name] = entry
            }
            restartIdleTimer(account.name)
            queue.release(account.name)
        }
        // The turn can be handed over just as the call is cancelled.
        try Task.checkCancellation()
        return try await body()
    }
}

/// Who has each account's turn, and who waits for it, in arrival order.
///
/// A lock rather than actor state, so the pool can take an idle account with `tryAcquire`
/// in the same step as it checks it, and so the queue can be tested without VMs.
final class AccountQueue: Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var busy: Set<String> = []
        var waiting: [String: [Waiter]] = [:]
        var nextID: UInt64 = 0
    }

    private let state = Mutex(State())

    /// Takes `name`'s turn if nobody has it.
    func tryAcquire(_ name: String) -> Bool {
        state.withLock { $0.busy.insert(name).inserted }
    }

    /// Waits for `name`'s turn. A task cancelled while it waits leaves the queue and throws
    /// `CancellationError` without the turn; `release` then skips it.
    func acquire(_ name: String) async throws {
        let id: UInt64? = state.withLock { state in
            if state.busy.insert(name).inserted { return nil }
            state.nextID += 1
            return state.nextID
        }
        guard let id else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // Both checked under the lock that queues the call: if the cancel handler ran
                // first, it found nothing to remove, and if the turn was released since the
                // check above, that release found nobody waiting and freed it.
                let outcome: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.busy.insert(name).inserted { return .success(()) }
                    state.waiting[name, default: []].append(Waiter(id: id, continuation: continuation))
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            let waiter: Waiter? = state.withLock { state in
                guard var queue = state.waiting[name], let index = queue.firstIndex(where: { $0.id == id }) else {
                    return nil  // not queued yet, or already handed the turn
                }
                let waiter = queue.remove(at: index)
                state.waiting[name] = queue.isEmpty ? nil : queue
                return waiter
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    /// How many calls wait for `name`'s turn, so tests can tell when a call has queued.
    func waitingCount(_ name: String) -> Int {
        state.withLock { $0.waiting[name]?.count ?? 0 }
    }

    /// Hands `name`'s turn to the next waiter, or frees it.
    func release(_ name: String) {
        let next: Waiter? = state.withLock { state in
            guard var queue = state.waiting[name], !queue.isEmpty else {
                state.busy.remove(name)
                return nil
            }
            let next = queue.removeFirst()
            state.waiting[name] = queue.isEmpty ? nil : queue
            return next
        }
        next?.continuation.resume()
    }
}

func log(_ message: String) {
    let time = Date().formatted(date: .omitted, time: .standard)
    FileHandle.standardError.write(Data("\(time) \(message)\n".utf8))
}
