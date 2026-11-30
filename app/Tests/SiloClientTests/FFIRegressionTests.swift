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
                // Filled again, it is a secret again.
                value.withMutableBytes { $0.copyBytes(from: Array("ghp_next".utf8)) }
                #expect(FFI.code { _ = try client.secretsAdd(name: "s", allowedHosts: ["a.example"], value: value) } == .invalidHandle)
                #expect(calls.value == 2)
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
            let one = Data(#"{"v":1,"events":[{"seq":5,"ends_input":true,"event":{"kind":"port_closed","data":{"port":1}}}]}"#.utf8)
            let read = try client.interpretFollow(kind: 1, history: history, seq: 5, announced: 1, eventsJSON: one)
            #expect(read.kind == .events && read.events.count == 1)
            #expect(try client.interpretFollow(kind: 0, history: history, seq: 5, announced: 0, eventsJSON: Data()).kind == .none)
            #expect(try client.interpretFollow(kind: 2, history: history, seq: 5, announced: 0, eventsJSON: Data()).kind == .resync)

            let broken: [(Int32, UInt32, Data)] = [
                (1, 2, one),
                (1, 0, one),
                (1, 1, Data("{".utf8)),
                (1, 1, Data(#"{"v":2,"events":[]}"#.utf8)),
                (7, 0, Data()),
            ]
            let calls = Counter()
            for (kind, announced, json) in broken {
                client.handle.setOwesResync(false)
                #expect(throws: SiloError.self) {
                    try client.interpretFollow(kind: kind, history: history, seq: 6, announced: announced, eventsJSON: json)
                }
                withAfterCallHook({ calls.add() }) {
                    for _ in 0..<2 {
                        let next = try? client.follow(timeoutMs: -1)
                        #expect(next == FollowResult(kind: .resync, history: history, seq: 6))
                    }
                }
            }
            #expect(calls.value == 0)
            // A snapshot clears it; then the follow reaches the library again.
            client.handle.setOwesResync(false)
            #expect(FFI.code { _ = try client.follow(timeoutMs: 0) } == .invalidHandle)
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

@Suite struct LargeStackTests {
    @Test func aCallFromASmallStackRunsOnALargeOne() {
        let ran = onSmallStack { () -> Bool in
            #expect(!LargeStack.onLargeStack)
            return (try? LargeStack.run { LargeStack.onLargeStack }) ?? false
        }
        #expect(ran == true)
    }

    @Test func aCallOnALargeStackRunsInPlace() throws {
        let inner = try LargeStack.run { () -> Bool in
            let me = pthread_self()
            return (try? LargeStack.run { pthread_equal(pthread_self(), me) != 0 }) ?? false
        }
        #expect(inner)
    }

    @Test func runAsyncHandsBackTheResultOrTheFailure() async throws {
        let onLarge = try await LargeStack.runAsync { () throws(SiloError) -> Bool in LargeStack.onLargeStack }
        #expect(onLarge)
        await #expect(throws: SiloError.failed(.portBusy, message: "x")) {
            try await LargeStack.runAsync { () throws(SiloError) -> Int in throw .failed(.portBusy, message: "x") }
        }
    }
}
