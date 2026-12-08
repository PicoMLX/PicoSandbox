import Foundation
import Testing
@testable import SandboxCore

/// Every checkpoint keeps the blocks its disk has changed since, and every restore and reset
/// added an undo checkpoint, with no limit and no way to delete one. Account disks also grow
/// into the Mac's free space with nothing to stop them.
@Suite struct DiskSpaceTests {

    @Test func anAccountKeepsOnlyItsNewestCheckpoints() throws {
        let disk = try makeAccountDisk()
        var saved: [String] = []
        for index in 1...(AccountDisk.maxCheckpoints + 2) {
            saved.append(try disk.createCheckpoint(label: "v\(index)").id)
            Thread.sleep(forTimeInterval: 0.002)  // IDs are timestamps to the millisecond
        }
        #expect(try disk.list().map(\.id) == Array(saved.suffix(AccountDisk.maxCheckpoints)))
    }

    @Test func undoCheckpointsGoBeforeNamedOnes() throws {
        let disk = try makeAccountDisk()
        let named = try disk.createCheckpoint(label: "keep")
        for _ in 1...AccountDisk.maxCheckpoints {
            Thread.sleep(forTimeInterval: 0.002)
            try disk.restore(from: named.url, undoLabel: "before-restore")
        }
        let ids = try disk.list().map(\.id)
        #expect(ids.count == AccountDisk.maxCheckpoints)
        #expect(ids.contains(named.id), "the oldest automatic checkpoint goes first")
    }

    @Test func aCheckpointCanBeDeleted() throws {
        let disk = try makeAccountDisk()
        let first = try disk.createCheckpoint(label: "first")
        Thread.sleep(forTimeInterval: 0.002)
        let second = try disk.createCheckpoint(label: "second")
        try disk.deleteCheckpoint(id: first.id)
        #expect(try disk.list().map(\.id) == [second.id])
        #expect(throws: SpikeError.self) { try disk.deleteCheckpoint(id: first.id) }
        #expect(throws: SpikeError.self) { try disk.deleteCheckpoint(id: "../disk") }
    }

    @Test func sandboxesNeedTheFreeSpaceFloor() throws {
        var host = SandboxHost(
            root: FileManager.default.temporaryDirectory, baseImage: SandboxHost.defaultBaseImage,
            debugKernel: false, cpus: 1, memoryMiB: 512)
        host.freeSpaceFloor = 0
        try host.requireFreeSpace()
        host.freeSpaceFloor = .max
        #expect(throws: SpikeError.self) { try host.requireFreeSpace() }
    }

    private func makeAccountDisk() throws -> AccountDisk {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pico-sandbox-disk-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let disk = AccountDisk(directory: directory)
        try Data("disk".utf8).write(to: disk.disk)
        return disk
    }
}
