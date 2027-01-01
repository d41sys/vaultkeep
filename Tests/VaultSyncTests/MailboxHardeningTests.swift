import Foundation
import Testing
@testable import VaultSync

@Suite struct MailboxHardeningTests {
    private func waitUntilSuspended(_ box: Mailbox) async {
        for _ in 0 ..< 10_000 {
            if box.hasWaiter { return }
            await Task.yield()
        }
        Issue.record("Timed out waiting for mailbox receiver to suspend")
    }

    @Test func burstOver256FramesReleasesCapacityOnDrain() async throws {
        let box = Mailbox()
        let count = 512
        for i in 0 ..< count {
            box.put(Data([UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF)]))
        }
        #expect(box.storageCapacity >= count)

        for i in 0 ..< count {
            let payload = try await box.take()
            #expect(payload == Data([UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF)]))
        }
        #expect(box.storageCapacity <= 256)
    }

    @Test func interleavedSendAndReceiveCompactsWithoutLeakingCapacity() async throws {
        let box = Mailbox()
        // Keep the queue non-empty so drain-on-empty never runs during the loop;
        // periodic head compaction must keep storage bounded.
        box.put(Data([0, 0]))
        box.put(Data([1, 0]))

        for i in 2 ..< 600 {
            let expected = i - 2
            let frame = try await box.take()
            #expect(frame == Data([UInt8(expected & 0xFF), UInt8((expected >> 8) & 0xFF)]))
            box.put(Data([UInt8(i & 0xFF), UInt8((i >> 8) & 0xFF)]))
            #expect(box.storageCapacity <= 256)
        }

        let penultimate = try await box.take()
        let last = try await box.take()
        #expect(penultimate == Data([UInt8(598 & 0xFF), UInt8((598 >> 8) & 0xFF)]))
        #expect(last == Data([UInt8(599 & 0xFF), UInt8((599 >> 8) & 0xFF)]))
        #expect(box.storageCapacity <= 256)
    }

    @Test func zeroByteFrameFloodHitsMaxMessagesAndCloses() async throws {
        let box = Mailbox(limit: 1024, maxMessages: 8)
        for _ in 0 ..< 8 {
            box.put(Data())
        }
        // Reading one frame frees one slot.
        #expect(try await box.take().isEmpty)
        box.put(Data())

        // The 9th queued empty frame exceeds maxMessages and closes the mailbox.
        box.put(Data())
        #expect(box.storageCapacity == 0)
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }

    @Test func defaultMaxMessagesCapsZeroByteFlood() async throws {
        let box = Mailbox()
        for _ in 0 ..< Mailbox.defaultMaxMessages {
            box.put(Data())
        }
        box.put(Data())
        #expect(box.storageCapacity == 0)
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }

    @Test func oversizedFrameWhenBufferedClosesAndWipesMailbox() async throws {
        let box = Mailbox(limit: 16)
        // Exact limit succeeds.
        box.put(Data(repeating: 0xAA, count: 16))
        #expect(try await box.take() == Data(repeating: 0xAA, count: 16))

        // Queued valid frame followed by an oversized frame drops buffered data and closes.
        box.put(Data([1, 2, 3, 4]))
        box.put(Data(repeating: 0xBB, count: 17))
        #expect(box.storageCapacity == 0)
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }

    @Test func oversizedFrameWhileWaiterSuspendedClosesAndFailsWaiter() async throws {
        let box = Mailbox(limit: 16)

        // Exact limit delivered directly to a suspended waiter succeeds.
        let validTask = Task { try await box.take() }
        await waitUntilSuspended(box)
        box.put(Data(repeating: 0x11, count: 16))
        #expect(try await validTask.value == Data(repeating: 0x11, count: 16))

        // Oversized frame delivered while waiter is suspended must close the mailbox and fail the waiter.
        let oversizedTask = Task { try await box.take() }
        await waitUntilSuspended(box)
        box.put(Data(repeating: 0x22, count: 17))
        await #expect(throws: SyncError.channelClosed) { try await oversizedTask.value }

        // Mailbox stays closed afterwards.
        box.put(Data([1]))
        await #expect(throws: SyncError.channelClosed) { try await box.take() }
    }

    @Test func byteBudgetCheckIsOverflowSafeAtIntMaxLimit() async throws {
        let box = Mailbox(limit: Int.max, maxMessages: 4)
        let payload = Data(repeating: 0x5A, count: 32)
        box.put(payload)
        #expect(try await box.take() == payload)
    }

    @Test func nonPositiveLimitAndMaxMessagesAreClampedToOne() async throws {
        let zeroBox = Mailbox(limit: 0, maxMessages: 0)
        zeroBox.put(Data([0x42]))
        #expect(try await zeroBox.take() == Data([0x42]))
        zeroBox.put(Data([0x01, 0x02]))
        await #expect(throws: SyncError.channelClosed) { try await zeroBox.take() }

        let negativeBox = Mailbox(limit: -10, maxMessages: -5)
        negativeBox.put(Data())
        negativeBox.put(Data())
        await #expect(throws: SyncError.channelClosed) { try await negativeBox.take() }

        let minBox = Mailbox(limit: Int.min, maxMessages: Int.min)
        minBox.put(Data([0x7F]))
        #expect(try await minBox.take() == Data([0x7F]))
    }

    @Test func cancelledWaiterDoesNotStealSubsequentReceiver() async throws {
        let box = Mailbox()

        // Sequential cancel followed immediately by a new receiver.
        let first = Task { try await box.take() }
        await waitUntilSuspended(box)
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }

        let second = Task { try await box.take() }
        await waitUntilSuspended(box)
        box.put(Data([42]))
        #expect(try await second.value == Data([42]))

        // Stress race: wake a suspended waiter via put() concurrently with cancel(),
        // then immediately attach a new receiver. The old waiter's onCancel must never
        // cancel the new receiver.
        for i in 0 ..< 100 {
            let msg1 = Data([1, UInt8(i & 0xFF)])
            let msg2 = Data([2, UInt8(i & 0xFF)])

            let waiter1 = Task { try await box.take() }
            await waitUntilSuspended(box)

            box.put(msg1)
            waiter1.cancel()

            let firstResult = await waiter1.result
            switch firstResult {
            case let .success(received):
                #expect(received == msg1)
            case let .failure(error):
                #expect(error is CancellationError)
                // If cancellation won before put() ran, msg1 was buffered; drain it before attaching waiter2.
                #expect(try await box.take() == msg1)
            }

            let waiter2 = Task { try await box.take() }
            await waitUntilSuspended(box)
            box.put(msg2)
            #expect(try await waiter2.value == msg2)
        }
    }

    @Test func preCancelledTaskFailsWithoutCorruptingMailbox() async throws {
        let box = Mailbox()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await box.take()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!box.hasWaiter)

        let next = Task { try await box.take() }
        await waitUntilSuspended(box)
        box.put(Data([99]))
        #expect(try await next.value == Data([99]))
    }
}
