import Darwin
import Foundation

/// One account's disk and its checkpoints, all APFS clones in one folder.
///
/// Files in `directory`:
/// - `disk.ext4`: the writable disk the sandbox boots.
/// - `checkpoints/<id>.ext4`: saved versions, where `<id>` is `<timestamp>-<label>`.
/// - `restore.journal`: present only while a restore is in progress.
/// - `lock`: held by whichever process is using this account.
///
/// Every operation runs with the account's lock held and the VM stopped, so a
/// checkpoint is always taken from a cleanly unmounted disk.
///
/// A checkpoint keeps every block the disk has changed since it was taken, so an
/// account keeps at most `maxCheckpoints`; saving one more removes the oldest.
struct AccountDisk {
    let directory: URL

    static let maxCheckpoints = 10
    /// The labels restores and resets give the checkpoint that undoes them.
    static let automaticLabels = ["before-restore", "before-reset"]

    var disk: URL { directory.appending(path: "disk.ext4") }
    var checkpointsDirectory: URL { directory.appending(path: "checkpoints") }
    private var journalURL: URL { directory.appending(path: "restore.journal") }
    private var restoringURL: URL { directory.appending(path: "disk.restoring.ext4") }

    /// Steps after which `--crash-after` kills the process, to test recovery.
    enum Step: String, CaseIterable {
        case journal, undo, clone, swap, prune
    }

    struct Checkpoint {
        var id: String
        var url: URL
        var allocatedBytes: Int
        var created: Date
    }

    private struct Journal: Codable {
        /// The disk image the account is being restored to.
        var source: String
        /// The checkpoint that keeps the state from before the restore.
        var undo: String
        /// Absent in older journals and until the disk swap is durable.
        var diskReplaced: Bool?
    }

    // MARK: Lock

    /// Holds an exclusive lock on the account until the returned handle is closed.
    func lock() throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SpikeError("can't open \(path): \(errno)") }
        guard flock(fd, LOCK_EX) == 0 else {
            close(fd)
            throw SpikeError("can't lock \(path): \(errno)")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// The lock, or an error at once if another process holds it.
    func tryLock() throws -> FileHandle {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw SpikeError("can't open \(path): \(errno)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw SpikeError("This sandbox is in use by another process.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    // MARK: Checkpoints

    func list() throws -> [Checkpoint] {
        guard FileManager.default.fileExists(atPath: checkpointsDirectory.path) else { return [] }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .creationDateKey]
        return try FileManager.default.contentsOfDirectory(at: checkpointsDirectory, includingPropertiesForKeys: keys)
            .filter { $0.pathExtension == "ext4" && !$0.lastPathComponent.hasPrefix(".") }
            .map { url in
                let values = try url.resourceValues(forKeys: Set(keys))
                return Checkpoint(
                    id: url.deletingPathExtension().lastPathComponent,
                    url: url,
                    allocatedBytes: values.totalFileAllocatedSize ?? 0,
                    created: values.creationDate ?? .distantPast
                )
            }
            .sorted { $0.id < $1.id }
    }

    func checkpoint(id: String) throws -> Checkpoint {
        guard let found = try list().first(where: { $0.id == id }) else {
            throw SpikeError("no checkpoint \(id)")
        }
        return found
    }

    /// Saves the current disk as a new checkpoint.
    @discardableResult
    func createCheckpoint(label: String) throws -> Checkpoint {
        guard FileManager.default.fileExists(atPath: disk.path) else {
            throw SpikeError("this account has no disk yet")
        }
        let id = Self.checkpointID(label: label)
        try cloneAtomically(disk, to: checkpointsDirectory.appending(path: "\(id).ext4"))
        try pruneCheckpoints(keeping: id)
        return try checkpoint(id: id)
    }

    /// Removes a checkpoint, and with it the blocks only it kept.
    func deleteCheckpoint(id: String) throws {
        try FileManager.default.removeItem(at: checkpoint(id: id).url)
        try syncDirectory(checkpointsDirectory)
    }

    /// Removes the oldest checkpoints past `maxCheckpoints`, the automatic ones restores and
    /// resets made before any named one, and never `kept`, the one just saved.
    private func pruneCheckpoints(keeping kept: String) throws {
        let all = try list().filter { $0.id != kept }  // oldest first
        let excess = all.count + 1 - Self.maxCheckpoints
        guard excess > 0 else { return }
        let isAutomatic = { (id: String) in Self.automaticLabels.contains { id.hasSuffix("-\($0)") } }
        let removed = (all.filter { isAutomatic($0.id) } + all.filter { !isAutomatic($0.id) }).prefix(excess)
        for checkpoint in removed {
            try FileManager.default.removeItem(at: checkpoint.url)
        }
        try syncDirectory(checkpointsDirectory)
        log("[\(directory.lastPathComponent)] removed old checkpoints: \(removed.map(\.id).joined(separator: ", "))")
    }

    // MARK: Restore

    /// Replaces the disk with a clone of `source`, keeping the current disk as
    /// a checkpoint labeled `undoLabel` so the restore can be undone.
    ///
    /// The journal is written first. If the process dies before the undo
    /// checkpoint exists, `recover()` rolls back and nothing has changed; after
    /// that, `recover()` finishes the restore.
    @discardableResult
    func restore(from source: URL, undoLabel: String, crashAfter: Step? = nil) throws -> Checkpoint {
        guard FileManager.default.fileExists(atPath: disk.path) else {
            throw SpikeError("this account has no disk yet")
        }
        let undo = Self.checkpointID(label: undoLabel)
        let journal = Journal(source: source.path, undo: undo)
        try writeJournal(journal)
        crash(if: .journal, crashAfter)

        try cloneAtomically(disk, to: checkpointsDirectory.appending(path: "\(undo).ext4"))
        crash(if: .undo, crashAfter)

        try finishRestore(journal, crashAfter: crashAfter)
        return try checkpoint(id: undo)
    }

    /// Completes or rolls back a restore that a previous process didn't finish.
    /// Returns a description of what it did, or nil when there was nothing to do.
    func recover() throws -> String? {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return nil }
        let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
        let undoURL = checkpointsDirectory.appending(path: "\(journal.undo).ext4")
        if FileManager.default.fileExists(atPath: undoURL.path) {
            // The old disk is safe in the undo checkpoint: finish the restore.
            try finishRestore(journal)
            return "finished an interrupted restore (undo checkpoint \(journal.undo))"
        } else {
            // The swap never started, so the disk is unchanged: roll back.
            try? FileManager.default.removeItem(at: restoringURL)
            try FileManager.default.removeItem(at: journalURL)
            try syncDirectory(directory)
            return "rolled back an interrupted restore; the disk is unchanged"
        }
    }

    private func finishRestore(_ journal: Journal, crashAfter: Step? = nil) throws {
        if journal.diskReplaced != true {
            try? FileManager.default.removeItem(at: restoringURL)
            try clone(URL(filePath: journal.source), to: restoringURL)
            crash(if: .clone, crashAfter)

            // rename(2) replaces disk.ext4 in one step.
            guard rename(restoringURL.path, disk.path) == 0 else {
                throw SpikeError("can't replace the disk: \(errno)")
            }
            try syncDirectory(directory)
            crash(if: .swap, crashAfter)

            // Pruning may delete the source. Record that recovery can now skip the swap.
            try writeJournal(Journal(source: journal.source, undo: journal.undo, diskReplaced: true))
        }

        try pruneCheckpoints(keeping: journal.undo)
        crash(if: .prune, crashAfter)
        try FileManager.default.removeItem(at: journalURL)
        try syncDirectory(directory)
    }

    // MARK: Files

    private func writeJournal(_ journal: Journal) throws {
        let temporary = directory.appending(path: ".restore.journal.tmp")
        let data = try JSONEncoder().encode(journal)
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, journalURL.path) == 0 else {
            throw SpikeError("can't write the restore journal: \(errno)")
        }
        try syncDirectory(directory)
    }

    /// Clones under a temporary name, then renames, so a partial clone never
    /// looks like a finished checkpoint.
    private func cloneAtomically(_ source: URL, to destination: URL) throws {
        let folder = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appending(path: ".\(destination.lastPathComponent).tmp")
        try? FileManager.default.removeItem(at: temporary)
        try clone(source, to: temporary)
        guard rename(temporary.path, destination.path) == 0 else {
            throw SpikeError("can't move \(temporary.lastPathComponent) into place: \(errno)")
        }
        try syncDirectory(folder)
    }

    private func clone(_ source: URL, to destination: URL) throws {
        guard clonefile(source.path, destination.path, 0) == 0 else {
            throw SpikeError("clonefile \(source.lastPathComponent) failed: \(String(cString: strerror(errno)))")
        }
    }

    private func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw SpikeError("can't open \(url.path): \(errno)") }
        defer { close(fd) }
        // F_FULLFSYNC asks the drive to flush too; fsync alone may not on macOS.
        if fcntl(fd, F_FULLFSYNC) != 0 {
            fsync(fd)
        }
    }

    private func crash(if step: Step, _ crashAfter: Step?) {
        guard step == crashAfter else { return }
        print("simulated crash after step '\(step.rawValue)'")
        fflush(stdout)
        kill(getpid(), SIGKILL)
    }

    private static func checkpointID(label: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return "\(formatter.string(from: Date()))-\(label)"
    }
}
