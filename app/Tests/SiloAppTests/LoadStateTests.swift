import Foundation
import SiloClient
import Synchronization
import Testing

@testable import SiloAppCore

// The rules of one read entry, as the protocol model of the store's reads states them, checked
// on `LoadState` alone: one read under way and one asked after it (`OneLiveReadPerKey`), only
// the answer of the read under way kept (`NoOlderAnswerKept`), a whole read never undone by a
// read asked after it (`FullReadNeverUndone`), and every read dropped named so its waiters are
// told (`EveryAskSettles`).
struct LoadStateTests {
    /// Gives numbers in order, as the store does.
    final class Numbers {
        var last: UInt64 = 0
        func next() -> ReadNumber {
            last += 1
            return ReadNumber(value: last)
        }
    }

    @Test func asksWhileAReadIsUnderWayJoinOneReadAfterIt() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        let first = state.ask(full: false, number: numbers.next)
        #expect(first == .start(ReadNumber(value: 1), full: false))
        let second = state.ask(full: false, number: numbers.next)
        #expect(second == .wait(ReadNumber(value: 2)))
        let third = state.ask(full: false, number: numbers.next)
        #expect(third == .wait(ReadNumber(value: 2)), "a third ask made a read of its own")
        #expect(numbers.last == 2)
        #expect(state.isLoading)

        #expect(state.settle(ReadNumber(value: 1), .success(10)) == .startNext(ReadNumber(value: 2), full: false))
        #expect(state.value == 10 && state.isLoading, "loading ends only when the last read asked ends")
        #expect(state.settle(ReadNumber(value: 2), .success(11)) == .done)
        #expect(state.value == 11 && !state.isLoading)
    }

    /// A whole read asked between two others makes the read after the one under way whole.
    @Test func aWholeReadIsNeverUndoneByAPartOneAskedAfterIt() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        _ = state.ask(full: false, number: numbers.next)
        _ = state.ask(full: true, number: numbers.next)
        _ = state.ask(full: false, number: numbers.next)
        #expect(state.reading == .oneThenAgain(ReadNumber(value: 1), next: ReadNumber(value: 2), full: true))
        #expect(state.settle(ReadNumber(value: 1), .success(1)) == .startNext(ReadNumber(value: 2), full: true))
    }

    /// An answer of a read that is not the one under way changes nothing: not one dropped
    /// before, nor one asked after it.
    @Test func anOlderAnswerIsNeverKept() {
        let numbers = Numbers()
        var state = LoadState<Int>()
        let first = state.ask(full: false, number: numbers.next).number
        #expect(state.abandon() == [first])
        // Asked again after the drop: a new read, which the old answer must not settle.
        let second = state.ask(full: false, number: numbers.next).number
        #expect(second != first)
        #expect(state.settle(first, .success(1)) == nil, "a dropped read's answer was kept")
        #expect(state.value == nil && state.isLoading)
        // Nor does the answer of the read asked after the one under way, before its turn.
        let next = state.ask(full: false, number: numbers.next).number
        #expect(state.settle(next, .success(3)) == nil)
        #expect(state.settle(second, .success(2)) == .startNext(next, full: false))
        #expect(state.settle(second, .success(9)) == nil, "the same answer was kept twice")
        #expect(state.value == 2)
    }

    /// Dropping names every read under way or asked, and keeps what was read.
    @Test func abandonNamesEveryReadAndKeepsTheValue() {
        let numbers = Numbers()
        var state = LoadState<Int>(value: 5)
        #expect(state.abandon().isEmpty)
        let first = state.ask(full: false, number: numbers.next).number
        let next = state.ask(full: true, number: numbers.next).number
        #expect(state.abandon() == [first, next])
        #expect(!state.isLoading && state.value == 5)
    }

    /// A failure keeps the value read before it; "not supported" drops it, as the engine says
    /// there is nothing to show; a value read again clears both.
    @Test func answersAreOneOfThreeKinds() {
        let numbers = Numbers()
        var state = LoadState<Int>(value: 1)
        let failure = SiloError.decodingFailed("x")
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .failure(failure))
        #expect(state.answer == .failed(failure, kept: 1))
        #expect(state.value == 1 && state.error == failure && state.unsupportedReason == nil)
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .failure(.failed(.notSupportedInMvp, message: "")))
        #expect(state.answer == .unsupported(reason: SiloErrorCode.notSupportedInMvp.userMessage))
        #expect(state.value == nil && state.error == nil)
        _ = state.settle(state.ask(full: false, number: numbers.next).number, .success(2))
        #expect(state.answer == .value(2) && state.error == nil && state.unsupportedReason == nil)
    }

    /// An entry being read is never evicted from a cache, and what is evicted or removed is
    /// handed back, so the reads it held are dropped and their waiters told.
    @Test func aCacheNeverEvictsAnEntryBeingReadAndHandsBackWhatGoes() {
        var cache = LRUCache<Int, LoadState<Int>>(capacity: 2)
        var reading = LoadState<Int>()
        _ = reading.ask(full: false) { ReadNumber(value: 1) }
        #expect(cache.set(1, reading, protecting: \.isLoading).isEmpty)
        #expect(cache.set(2, LoadState(value: 2), protecting: \.isLoading).isEmpty)
        let evicted = cache.set(3, LoadState(value: 3), protecting: \.isLoading)
        #expect(evicted == [LoadState(value: 2)], "the entry being read was evicted")
        #expect(cache.keys == [1, 3])
        // Every entry protected: the cache holds more than its capacity until one is not.
        var other = reading
        _ = other.abandon()
        _ = other.ask(full: false) { ReadNumber(value: 2) }
        #expect(cache.set(4, other, protecting: \.isLoading) == [LoadState(value: 3)])
        #expect(cache.count == 2)
        let removed = cache.removeAll { $0 == 1 }
        #expect(removed == [reading])
    }

    /// Actions queued on a connection go before the reads queued before them; within a kind,
    /// first come first served.
    @Test func aQueuedActionGoesBeforeQueuedReads() async {
        let queue = CallQueue()
        let order = Log()
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        async let first = queue.submit(.read) { () throws(SiloError) -> Void in
            started.signal()
            gate.wait()
            order.lines.withLock { $0.append("read 1") }
        }
        // The first read is being carried out: everything below waits behind it.
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                started.wait()
                c.resume()
            }
        }
        let calls = Task {
            async let r2 = queue.submit(.read) { () throws(SiloError) -> Void in order.lines.withLock { $0.append("read 2") } }
            async let r3 = queue.submit(.read) { () throws(SiloError) -> Void in order.lines.withLock { $0.append("read 3") } }
            async let a1 = queue.submit(.action) { () throws(SiloError) -> Void in order.lines.withLock { $0.append("action 1") } }
            async let a2 = queue.submit(.action) { () throws(SiloError) -> Void in order.lines.withLock { $0.append("action 2") } }
            _ = await (r2, r3, a1, a2)
        }
        // `async let` children join the queue in an order of their own: wait until all four
        // are in it before the first read ends.
        await queuedEventually(queue, 4)
        gate.signal()
        _ = await first
        await calls.value
        let done = order.lines.withLock { $0 }
        #expect(done.first == "read 1")
        #expect(Array(done.dropFirst().prefix(2)).allSatisfy { $0.hasPrefix("action") }, "\(done)")
        #expect(Array(done.suffix(2)).allSatisfy { $0.hasPrefix("read") }, "\(done)")
    }

    final class Log: Sendable {
        let lines = Mutex<[String]>([])
    }

    private func queuedEventually(_ queue: CallQueue, _ n: Int) async {
        for _ in 0..<5_000 where queue.waitingCount < n {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(queue.waitingCount == n)
    }
}
