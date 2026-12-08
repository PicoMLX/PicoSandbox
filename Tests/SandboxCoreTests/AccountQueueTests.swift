import Synchronization
import Testing
@testable import SandboxCore

/// One operation per account at a time. A call that Pico cancels while it waits behind another
/// on the same account used to start once its turn came, so a cancelled restore or reset
/// still replaced the disk, and Pico never heard that it had.
@Suite struct AccountQueueTests {

    @Test func aTakenTurnIsRefusedUntilReleased() {
        let queue = AccountQueue()
        #expect(queue.tryAcquire("a"))
        #expect(!queue.tryAcquire("a"))
        #expect(queue.tryAcquire("b"))
        queue.release("a")
        #expect(queue.tryAcquire("a"))
    }

    @Test func aCancelledWaiterThrowsAndNeverGetsTheTurn() async throws {
        let queue = AccountQueue()
        #expect(queue.tryAcquire("a"))
        let waiter = Task { try await queue.acquire("a") }
        try await waitUntil { queue.waitingCount("a") == 1 }

        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(queue.waitingCount("a") == 0)

        // The turn is freed, not handed to the cancelled call.
        queue.release("a")
        #expect(queue.tryAcquire("a"))
    }

    @Test func aCallCancelledBeforeItQueuesDoesntWait() async {
        let queue = AccountQueue()
        #expect(queue.tryAcquire("a"))
        let waiter = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await queue.acquire("a")
        }
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(queue.waitingCount("a") == 0)
    }

    @Test func theTurnSkipsACancelledWaiter() async throws {
        let queue = AccountQueue()
        #expect(queue.tryAcquire("a"))
        let first = Task { try await queue.acquire("a") }
        try await waitUntil { queue.waitingCount("a") == 1 }
        let second = Task { try await queue.acquire("a") }
        try await waitUntil { queue.waitingCount("a") == 2 }

        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        queue.release("a")
        try await second.value
        #expect(!queue.tryAcquire("a"), "the second call holds the turn")
        queue.release("a")
        #expect(queue.tryAcquire("a"))
    }

    @Test func waitersGetTheTurnInArrivalOrder() async throws {
        let queue = AccountQueue()
        let order = Order()
        #expect(queue.tryAcquire("a"))
        var waiters: [Task<Void, any Error>] = []
        for index in 1...3 {
            waiters.append(Task {
                try await queue.acquire("a")
                await order.append(index)
                queue.release("a")
            })
            try await waitUntil { queue.waitingCount("a") == index }
        }
        queue.release("a")
        for waiter in waiters { try await waiter.value }
        #expect(await order.values == [1, 2, 3])
    }

    /// A call that queues just as the turn is released must still get it. `acquire` used to
    /// check the turn and join the queue under two separate locks; a release between them
    /// found nobody waiting and freed the turn, and the call then waited for good.
    @Test func aCallQueuingDuringAReleaseStillGetsTheTurn() async throws {
        let queue = AccountQueue()
        for _ in 0..<20_000 {
            #expect(queue.tryAcquire("a"))
            let started = Atomic(false)
            let waiter = Task.detached {
                started.store(true, ordering: .releasing)
                try await queue.acquire("a")
            }
            // Release while the waiter is inside `acquire`, to hit the window.
            while !started.load(ordering: .acquiring) {}
            queue.release("a")
            guard await finishes(waiter, within: .seconds(5)) else {
                Issue.record("a call waited for a turn nobody held")
                return
            }
            queue.release("a")
        }
    }
}

private actor Order {
    var values: [Int] = []
    func append(_ value: Int) { values.append(value) }
}

/// Polls `condition` until it holds, for at most 10 s.
func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("timed out waiting")
            return
        }
        try await Task.sleep(for: .milliseconds(1))
    }
}
