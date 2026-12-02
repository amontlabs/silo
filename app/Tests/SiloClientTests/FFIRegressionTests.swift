import Foundation
import Testing

@testable import SiloClient

/// Counts what a hook saw, from any thread.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0

    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// Runs `body` with `hook` called after every call into the library, then removes it.
@discardableResult
func withAfterCallHook<T>(_ hook: @escaping @Sendable () -> Void, _ body: () throws -> T) rethrows -> T {
    SiloLibrary.afterCallHook.withLock { $0 = hook }
    defer { SiloLibrary.afterCallHook.withLock { $0 = nil } }
    return try body()
}

extension FFI {
    @Suite struct Regressions {
        /// A stop that comes while a call holds a buffer the library returned waits for the call
        /// to copy and free it, and then finds nothing open.
        @Test func shutdownWaitsForACallStillReadingItsBuffers() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let reached = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let paused = Counter()
            let callDone = DispatchSemaphore(value: 0)
            let callError = Found<SiloError>()
            let stopDone = DispatchSemaphore(value: 0)
            let stopResult = Found<String>()
            withAfterCallHook({
                paused.add()
                guard paused.value == 1 else { return }
                reached.signal()
                release.wait()
            }) {
                Thread {
                    do {
                        _ = try client.engineStatus()
                    } catch let error as SiloError {
                        callError.set(error)
                    } catch {}
                    callDone.signal()
                }.start()
                // The call returned from the library with a message to free, and waits there.
                reached.wait()
                Thread {
                    do {
                        try SiloLibrary.shutdown()
                        stopResult.set("ok")
                    } catch {
                        stopResult.set("\(error)")
                    }
                    stopDone.signal()
                }.start()
                #expect(stopDone.wait(timeout: .now() + 0.3) == .timedOut, "the stop did not wait for the call")
                release.signal()
                #expect(callDone.wait(timeout: .now() + 5) == .success)
                #expect(stopDone.wait(timeout: .now() + 5) == .success)
            }
            #expect(callError.get() == .failed(.invalidHandle, message: "invalid_handle"))
            #expect(stopResult.get() == "ok")
            #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0)
            #expect(!SiloLibrary.isInitialized)
        }

        @Test func aStopClosesEveryHandleAndItsInstancesSaySo() throws {
            try FFI.startFresh()
            let a = LiveSiloClient(handle: .wrapping(raw: .max))
            let b = LiveSiloClient(handle: .wrapping(raw: 0))
            #expect(!a.handle.isClosed && !b.handle.isClosed)
            try SiloLibrary.shutdown()
            #expect(a.handle.isClosed && b.handle.isClosed)
            try SiloLibrary.initialize()
            for (name, call) in FFI.everyCall {
                #expect(FFI.code { try call(a) } == .handleClosed, "\(name)")
            }
            a.close()
            FFI.stopClean()
        }

        @Test func closesOnManyThreadsCloseOnce() throws {
            try FFI.startFresh()
            for _ in 0..<50 {
                let handle = SiloClientHandle.wrapping(raw: .max)
                DispatchQueue.concurrentPerform(iterations: 8) { _ in handle.close() }
                #expect(handle.isClosed)
            }
            FFI.stopClean()
        }

        /// After `close()`, every call is `handleClosed`, whatever its arguments, and none reaches
        /// the library.
        @Test func aClosedHandleIsReportedBeforeAnyArgument() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            client.close()
            let calls = Counter()
            withAfterCallHook({ calls.add() }) {
                #expect(FFI.code { _ = try client.computersSetup(name: String(repeating: "n", count: 99), networkMode: .open) } == .handleClosed)
                #expect(FFI.code { _ = try client.networkAllowHost(computer: 1, host: String(repeating: "h", count: 300)) } == .handleClosed)
                #expect(FFI.code { _ = try client.receiptsExport(receipt: 1, format: .bundle, includeRecord: false, includeDiffs: false, destPath: nil) } == .handleClosed)
                #expect(FFI.code { _ = try client.follow(timeoutMs: -2) } == .handleClosed)
                let wiped = SecretBytes(count: 3)
                wiped.wipe()
                #expect(FFI.code { _ = try client.secretsAdd(name: "s", allowedHosts: [], value: wiped) } == .handleClosed)
                let value = SecretBytes(copying: Array("v".utf8))
                #expect(FFI.code { _ = try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value) } == .handleClosed)
                #expect(SecretBytesTests.allZero(value))
            }
            #expect(calls.value == 0)
            FFI.stopClean()
        }

        /// A timeout below -1 fails an assertion of the library, which stops the process: it
        /// never reaches it.
        @Test func aFollowTimeoutBelowMinusOneIsRefused() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let calls = Counter()
            withAfterCallHook({ calls.add() }) {
                for timeout in [Int32(-2), -1000, .min] {
                    #expect(throws: SiloError.failed(.invalidArgument, message: "timeoutMs must be >= -1")) {
                        try client.follow(timeoutMs: timeout)
                    }
                }
            }
            #expect(calls.value == 0)
            // -1 and 0 reach the library.
            #expect(FFI.code { _ = try client.follow(timeoutMs: 0) } == .invalidHandle)
            client.close()
            FFI.stopClean()
        }

        /// An empty destination is no path: refused, rather than read as "no destination", and
        /// never sent. A closed handle is still reported first.
        @Test func anEmptyExportPathIsRefusedWithoutReachingTheLibrary() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let calls = Counter()
            let refused = SiloError.failed(.invalidArgument, message: "destPath is empty")
            withAfterCallHook({ calls.add() }) {
                #expect(throws: refused) {
                    try client.receiptsExport(receipt: 1, format: .markdown, includeRecord: false, includeDiffs: false, destPath: "")
                }
                #expect(throws: refused) {
                    try client.receiptsExportBetween(computer: 1, from: 1, to: 2, format: .jsonl, includeRecord: false, includeDiffs: false, destPath: "")
                }
            }
            #expect(calls.value == 0)
            // No destination at all still reaches the library.
            #expect(FFI.code { _ = try client.receiptsExport(receipt: 1, format: .markdown, includeRecord: false, includeDiffs: false, destPath: nil) } == .invalidHandle)
            client.close()
            #expect(FFI.code { _ = try client.receiptsExport(receipt: 1, format: .markdown, includeRecord: false, includeDiffs: false, destPath: "") } == .handleClosed)
            FFI.stopClean()
        }

        /// A secret already wiped is never sent as zeros.
        @Test func aWipedSecretIsRefusedWithoutReachingTheLibrary() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let calls = Counter()
            let value = SecretBytes(copying: Array("ghp_once".utf8))
            withAfterCallHook({ calls.add() }) {
                // The first use reaches the library, which refuses the handle; the bytes are wiped.
                #expect(FFI.code { _ = try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value) } == .invalidHandle)
                #expect(calls.value == 1)
                #expect(value.isWiped)
                // The second does not reach it.
                #expect(throws: SiloError.failed(.invalidArgument, message: "secret was already wiped")) {
                    try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value)
                }
                #expect(calls.value == 1)
                // It is spent: a write gets no bytes, and it is still refused.
                #expect(value.withMutableBytes { $0.count } == 0)
                #expect(throws: SiloError.failed(.invalidArgument, message: "secret was already wiped")) {
                    try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value)
                }
                #expect(calls.value == 1)
            }
            client.close()
            FFI.stopClean()
        }

        /// A batch the library applied and this client could not hand out whole is never
        /// skipped: every follow after it says `resync` until a snapshot succeeds.
        @Test func aBatchThatCannotBeReadMakesTheNextFollowResync() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let history = HistoryId(hi: 1, lo: 2)
            let one = Data(#"{"v":2,"events":[{"seq":5,"ends_input":true,"event":{"kind":"port_closed","data":{"port":1,"computer":1}}}]}"#.utf8)
            let read = try client.interpretFollow(kind: 1, history: history, seq: 5, announced: 1, eventsJSON: one)
            let at = FollowPosition(history: history, seq: 5)
            guard case .events(at, let batch) = read else { throw SiloError.decodingFailed("not events: \(read)") }
            #expect(batch.records.count == 1 && batch.records.last?.seq == 5)
            #expect(try client.interpretFollow(kind: 0, history: history, seq: 5, announced: 0, eventsJSON: Data()) == .none(at: at))
            #expect(try client.interpretFollow(kind: 2, history: history, seq: 5, announced: 0, eventsJSON: Data()) == .resync(at: at))

            let broken: [(Int32, UInt32, Data)] = [
                (1, 2, one),
                (1, 0, one),
                (1, 1, Data("{".utf8)),
                (1, 1, Data(#"{"v":1,"events":[]}"#.utf8)),
                // Events announced with none handed out: a batch is never empty.
                (1, 0, Data(#"{"v":2,"events":[]}"#.utf8)),
                // A port's closing that names no computer.
                (1, 1, Data(#"{"v":2,"events":[{"seq":6,"ends_input":true,"event":{"kind":"port_closed","data":{"port":1}}}]}"#.utf8)),
                (7, 0, Data()),
            ]
            let calls = Counter()
            for (kind, announced, json) in broken {
                client.handle.clearResyncIfUnchanged(since: client.handle.resyncGeneration())
                #expect(throws: SiloError.self) {
                    try client.interpretFollow(kind: kind, history: history, seq: 6, announced: announced, eventsJSON: json)
                }
                withAfterCallHook({ calls.add() }) {
                    for _ in 0..<2 {
                        let next = try? client.follow(timeoutMs: -1)
                        #expect(next == .resync(at: FollowPosition(history: history, seq: 6)))
                    }
                }
            }
            #expect(calls.value == 0)
            // A snapshot clears it; then the follow reaches the library again.
            client.handle.clearResyncIfUnchanged(since: client.handle.resyncGeneration())
            #expect(FFI.code { _ = try client.follow(timeoutMs: 0) } == .invalidHandle)
            client.close()
            FFI.stopClean()
        }

        /// A `close()` during a stop waits until the library closed the handle: once it returned,
        /// the library holds no session for it.
        @Test func aCloseDuringAStopWaitsForTheLibrarysClose() throws {
            try FFI.startFresh()
            let handle = SiloClientHandle.wrapping(raw: .max)
            let reached = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let closes = Counter()
            let stopDone = DispatchSemaphore(value: 0)
            let closeDone = DispatchSemaphore(value: 0)
            SiloLibrary.beforeCloseHook.withLock {
                $0 = {
                    closes.add()
                    guard closes.value == 1 else { return }
                    reached.signal()
                    release.wait()
                }
            }
            defer { SiloLibrary.beforeCloseHook.withLock { $0 = nil } }
            Thread {
                try? SiloLibrary.shutdown()
                stopDone.signal()
            }.start()
            // The stop is about to close the handle in the library, and waits there.
            reached.wait()
            #expect(handle.isClosed)
            Thread {
                handle.close()
                closeDone.signal()
            }.start()
            #expect(closeDone.wait(timeout: .now() + 0.3) == .timedOut, "close returned before the library closed the handle")
            release.signal()
            #expect(closeDone.wait(timeout: .now() + 5) == .success)
            #expect(stopDone.wait(timeout: .now() + 5) == .success)
            // One close in the library: the stop's.
            #expect(closes.value == 1)
            #expect(!SiloLibrary.isInitialized)
            #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0)
        }

        /// A `close()` already under way when a stop begins finishes it; the stop waits for it.
        @Test func aStopWaitsForACloseUnderWay() throws {
            try FFI.startFresh()
            let handle = SiloClientHandle.wrapping(raw: .max)
            let reached = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let closes = Counter()
            let stopDone = DispatchSemaphore(value: 0)
            let closeDone = DispatchSemaphore(value: 0)
            SiloLibrary.beforeCloseHook.withLock {
                $0 = {
                    closes.add()
                    guard closes.value == 1 else { return }
                    reached.signal()
                    release.wait()
                }
            }
            defer { SiloLibrary.beforeCloseHook.withLock { $0 = nil } }
            Thread {
                handle.close()
                closeDone.signal()
            }.start()
            reached.wait()
            Thread {
                try? SiloLibrary.shutdown()
                stopDone.signal()
            }.start()
            #expect(stopDone.wait(timeout: .now() + 0.3) == .timedOut, "the stop did not wait for the close")
            release.signal()
            #expect(closeDone.wait(timeout: .now() + 5) == .success)
            #expect(stopDone.wait(timeout: .now() + 5) == .success)
            #expect(closes.value == 1)
            #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0)
        }

        /// The library counts a snapshot as handed out once it returned its bytes: one this
        /// client could not read leaves a `resync` owed.
        @Test func aSnapshotThatCannotBeReadLeavesAResyncOwed() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let history = HistoryId(hi: 3, lo: 4)
            _ = try client.interpretFollow(kind: 0, history: history, seq: 9, announced: 0, eventsJSON: Data())
            let before = client.handle.resyncGeneration()
            #expect(throws: SiloError.self) { try client.finishSnapshot(Data("{".utf8), generationBefore: before) }
            #expect(try client.follow(timeoutMs: -1) == .resync(at: FollowPosition(history: history, seq: 9)))
            // A snapshot read whole clears it.
            let good = try fixture("snapshot_empty.json")
            _ = try client.finishSnapshot(good, generationBefore: client.handle.resyncGeneration())
            #expect(FFI.code { _ = try client.follow(timeoutMs: 0) } == .invalidHandle)
            client.close()
            FFI.stopClean()
        }

        /// A resync owed before any follow reached the library names no position: it never
        /// makes up a history of zeros.
        @Test func aResyncOwedBeforeAnyFollowNamesNoPosition() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            #expect(throws: SiloError.self) { try client.finishSnapshot(Data("{".utf8), generationBefore: client.handle.resyncGeneration()) }
            #expect(try client.follow(timeoutMs: -1) == .resync(at: nil))
            client.close()
            FFI.stopClean()
        }

        /// A batch lost while a snapshot was under way is not cleared by that older snapshot.
        @Test func aSnapshotClearsOnlyWhatWasOwedBeforeIt() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let good = try fixture("snapshot_empty.json")
            let before = client.handle.resyncGeneration()
            // A follow on another thread loses a batch while the snapshot is in the library.
            #expect(throws: SiloError.self) {
                try client.interpretFollow(kind: 1, history: HistoryId(hi: 5, lo: 6), seq: 2, announced: 3, eventsJSON: Data(#"{"v":1,"events":[]}"#.utf8))
            }
            _ = try client.finishSnapshot(good, generationBefore: before)
            #expect(try client.follow(timeoutMs: -1) == .resync(at: FollowPosition(history: HistoryId(hi: 5, lo: 6), seq: 2)))
            // The next snapshot, begun after the loss, clears it.
            _ = try client.finishSnapshot(good, generationBefore: client.handle.resyncGeneration())
            #expect(FFI.code { _ = try client.follow(timeoutMs: 0) } == .invalidHandle)
            client.close()
            FFI.stopClean()
        }

        /// A write that waits on a secret while its call holds it finds it spent once the call
        /// lets go: it gets no bytes, and the secret stays wiped.
        @Test func aWriteWaitingOnASecretsCallFindsItSpent() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let value = SecretBytes(copying: Array("first".utf8))
            let reached = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let refilled = DispatchSemaphore(value: 0)
            let offered = Found<Int>()
            let calls = Counter()
            withAfterCallHook({
                calls.add()
                guard calls.value == 1 else { return }
                reached.signal()
                release.wait()
            }) {
                let callDone = DispatchSemaphore(value: 0)
                Thread {
                    _ = try? client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value)
                    callDone.signal()
                }.start()
                reached.wait()
                // Waits on the secret's lock, which the call holds, then tries to write at once.
                Thread {
                    offered.set(value.withMutableBytes { $0.count })
                    refilled.signal()
                }.start()
                release.signal()
                #expect(callDone.wait(timeout: .now() + 5) == .success)
                #expect(refilled.wait(timeout: .now() + 5) == .success)
            }
            #expect(offered.get() == 0)
            #expect(value.isWiped)
            #expect(SecretBytesTests.allZero(value))
            client.close()
            FFI.stopClean()
        }

        @Test func aSecretNeverFilledIsRefused() throws {
            try FFI.startFresh()
            let client = LiveSiloClient(handle: .wrapping(raw: .max))
            let unfilled = SecretBytes(count: 16)
            #expect(unfilled.isWiped)
            let calls = Counter()
            withAfterCallHook({ calls.add() }) {
                #expect(throws: SiloError.failed(.invalidArgument, message: "secret was never filled")) {
                    try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: unfilled)
                }
            }
            #expect(calls.value == 0)
            client.close()
            FFI.stopClean()
        }

        @Test func anEmptyTextIsNeverANullPointer() {
            withSiloStr("") { #expect($0.ptr != nil && $0.len == 0) }
            withSiloStr("main") { #expect($0.ptr != nil && $0.len == 4) }
            withSiloStrs(["", "ab", ""]) { strs in
                #expect(strs.map(\.len) == [0, 2, 0])
                #expect(strs.allSatisfy { $0.ptr != nil })
            }
        }
    }
}

extension FFI {
    /// The library fits in the 512 KiB stack of a secondary thread, the stack of Dispatch's queues
    /// and Swift's tasks: every call runs on the caller's thread, with no thread of its own.
    @Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: engineProgram), "build the engine with Scripts/build-engine-lib.sh"))
    struct SmallStackTests {
        @Test func everyCallRunsInPlaceOnA512KiBThread() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            let client = try engine.connect()
            let failures = onSmallStack { () -> [String] in
                // 512 KiB and its guard page: far below the 16 MiB thread of its own each call
                // used to run on.
                #expect(pthread_get_stacksize_np(pthread_self()) < 1 << 20)
                var failures: [String] = []
                do {
                    _ = try client.engineStatus()
                    _ = try client.snapshot()
                    _ = try client.follow(timeoutMs: 0)
                    let setup = try client.computersSetup(name: "small", networkMode: .open)
                    _ = try client.computersList()
                    if let computer = setup.computer {
                        _ = try client.recordQuery(RecordQuery(computer: computer))
                        _ = try client.recordHead(computer: computer)
                        _ = try client.recordVerify(computer: computer)
                    }
                    _ = try client.recordQuery(RecordQuery(computer: nil))
                    _ = try client.recordVerify(computer: nil)
                } catch {
                    failures.append("\(error)")
                }
                // Every call reaches the library from this thread and comes back with an answer or
                // a named refusal.
                for (name, call) in FFI.everyCall {
                    do {
                        try call(client)
                    } catch {
                        if (error as? SiloError)?.code?.isEngineCode != true { failures.append("\(name): \(error)") }
                    }
                }
                return failures
            }
            #expect(failures == [])
            client.close()
            FFI.stopClean()
        }
    }
}
