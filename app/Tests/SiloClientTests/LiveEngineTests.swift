import Foundation
import Testing

@testable import SiloClient

/// The engine program `Scripts/build-engine-lib.sh` builds, found from this file's place: the
/// one built beside the app's library, else the one of the engine's own build.
let engineProgram: String = {
    let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // SiloClientTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // app
        .deletingLastPathComponent()
    let candidates = ["app/.zig-out/bin/silo-engine", "engine/zig-out/bin/silo-engine"].map {
        repository.appendingPathComponent($0).path
    }
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? candidates[0]
}()

/// A `silo-engine` of its own, on a data directory of its own, its secrets' values in its memory
/// alone, stopped and removed at the end.
final class EngineUnderTest {
    let folder: URL
    let dataDirectory: String
    private let process = Process()

    init() throws {
        folder = try Self.shortFolder()
        dataDirectory = folder.appendingPathComponent("d").path
        process.executableURL = URL(fileURLWithPath: engineProgram)
        // Secrets' values in the engine's memory: a test never reaches this Mac's Keychain.
        process.arguments = ["--data", dataDirectory, "--keychain-in-memory"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// A new private folder whose path is short enough for the engine's socket under it, which
    /// must stay under 104 bytes: in `$ATELIER_TMP` when the run has a short one, else in
    /// `/tmp`, never in a long `$TMPDIR`.
    static func shortFolder() throws -> URL {
        var base = "/tmp"
        if let tmp = ProcessInfo.processInfo.environment["ATELIER_TMP"], !tmp.isEmpty, tmp.utf8.count <= 40 {
            base = tmp
        }
        var template = Array("\(base)/silo-e2e-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
        guard made != nil else { throw SiloError.failed(.writeFailed, message: "mkdtemp") }
        let path = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard path.utf8.count < 70 else { throw SiloError.failed(.socketPathTooLong, message: path) }
        return URL(fileURLWithPath: path)
    }

    /// Connects once the engine listens, for at most ten seconds.
    func connect() throws -> LiveSiloClient {
        for _ in 0..<100 {
            let opened = Result { () throws(SiloError) -> LiveSiloClient in try LiveSiloClient.open(dataDirectory: dataDirectory) }
            switch opened {
            case .success(let client): return client
            case .failure(let error) where error.code == .engineUnreachable: Thread.sleep(forTimeInterval: 0.1)
            case .failure(let error): throw error
            }
        }
        throw SiloError.failed(.engineUnreachable, message: "the engine did not start")
    }

    /// Stops the engine with SIGTERM, as the app does, and removes its data.
    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: folder)
    }
}

/// What a thread found, for a test to read after it.
final class Found<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?

    func set(_ v: T) { lock.withLock { value = v } }
    func get() -> T? { lock.withLock { value } }
}

extension FFI {
    @Suite(.enabled(if: FileManager.default.isExecutableFile(atPath: engineProgram), "build the engine with Scripts/build-engine-lib.sh"))
    struct LiveEngine {
        /// Follows until `done` holds of the events seen, reading the whole state again when told to.
        static func follow(_ client: LiveSiloClient, until done: ([EventRecord]) -> Bool) throws -> [EventRecord] {
            var seen: [EventRecord] = []
            for _ in 0..<20 {
                let r = try client.follow(timeoutMs: 1000)
                switch r {
                case .events(_, let batch): seen += batch.records
                case .resync: _ = try client.snapshot()
                case .none: break
                }
                if done(seen) { return seen }
            }
            Issue.record("the events never came")
            return seen
        }

        @Test func everyCallAgainstARealEngine() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            let client = try engine.connect()

            let status = try client.engineStatus()
            #expect(status.version == 3)
            let snapshot = try client.snapshot()
            #expect(snapshot.history == status.history)
            // The history the follow names is the one the state is written with.
            let first = try #require(try client.follow(timeoutMs: 0).position)
            #expect(first.historyHex == snapshot.history)
            #expect(first.history == snapshot.historyId)
            #expect(first.seq == snapshot.seq)

            // A computer is set up; this Mac's engine has no helper yet, so the setup may fail
            // with `driverFailed`, and the events say how it ended either way.
            let setup = try client.computersSetup(name: "main", networkMode: .open)
            let computer = try #require(setup.computer)
            let op = try #require(setup.op)
            let events = try Self.follow(client) { seen in
                seen.contains { if case .operationFinished(op, _, _) = $0.event { true } else { false } }
            }
            #expect(events.first?.event.kind == .computerAdded)
            #expect(events.allSatisfy { $0.seq > snapshot.seq })

            // The record of the computer reads back as the events it saw.
            let lines = try client.recordQuery(RecordQuery(computer: computer))
            #expect(!lines.isEmpty)
            for line in lines {
                #expect(line.computer == .computer(computer))
                if case .engineEvent(_, let history) = line.source { #expect(history == snapshot.history) }
                #expect(line.is == .fact)
                #expect(try line.engineEvent() != nil)
            }
            #expect(try client.recordQuery(RecordQuery(computer: computer, limit: 1)).count == 1)
            // Page by page, the same lines, from the line after the one the read goes on after.
            var paged: [RecordEntry] = []
            try client.recordEntries(RecordQuery(computer: computer)) { paged += $0 }
            #expect(paged == lines.map(RecordEntry.line))
            var pagedAfter: [RecordEntry] = []
            try client.recordEntries(RecordQuery(computer: computer, afterSeq: lines.first?.seq)) { pagedAfter += $0 }
            #expect(pagedAfter == lines.dropFirst().map(RecordEntry.line))
            // After a line, the lines past it by seq; after 0, every line; after the last, none.
            let firstSeq = try #require(lines.first?.seq)
            let lastSeq = try #require(lines.last?.seq)
            let seqs = lines.map(\.seq)
            #expect(try client.recordQuery(RecordQuery(computer: computer, afterSeq: firstSeq)).map(\.seq) == Array(seqs.dropFirst()))
            #expect(try client.recordQuery(RecordQuery(computer: computer, afterSeq: 0)).map(\.seq) == seqs)
            #expect(try client.recordQuery(RecordQuery(computer: computer, afterSeq: lastSeq)).isEmpty)
            #expect(try client.recordQuery(RecordQuery(computer: computer, afterSeq: lastSeq + 100)).isEmpty)
            #expect(try client.recordQuery(RecordQuery(computer: computer, limit: 1, afterSeq: firstSeq)).map(\.seq) == Array(seqs.dropFirst().prefix(1)))
            _ = try client.recordQuery(RecordQuery(computer: computer, kinds: [.gap, .report], filter: .reports))
            #expect(try client.recordHead(computer: computer).seq == lines.last?.seq)
            #expect(try client.recordVerify(computer: computer).ok)

            // A secret: added, listed, refused twice; its value wiped every time.
            let value = SecretBytes(copying: Array("ghp_live_value".utf8))
            let added = try client.secretsAdd(name: "github", allowedHosts: ["api.github.com"], value: value)
            #expect(SecretBytesTests.allZero(value))
            let secret = try #require(added.secret)
            #expect(added.secretDetails?.secretName == "github")
            #expect(added.secretDetails?.allowedHosts == ["api.github.com"])
            let again = SecretBytes(copying: Array("other".utf8))
            #expect(FFI.code { _ = try client.secretsAdd(name: "github", allowedHosts: ["api.github.com"], value: again) } == .duplicateSecretName)
            #expect(SecretBytesTests.allZero(again))
            // A value no text of the record holds: `secrets.add` refuses one it holds before it
            // reads the hosts (`secret-values-v2`), and the record holds the path of the program
            // that called, whatever letters it has.
            let noHosts = SecretBytes(copying: Array("Silo-Q7-no-hosts-value".utf8))
            #expect(FFI.code { _ = try client.secretsAdd(name: "npm", allowedHosts: [], value: noHosts) } == .emptyHosts)
            #expect(SecretBytesTests.allZero(noHosts))
            #expect(try client.secretsList().map(\.name) == ["github"])

            // Reads of what is not there, and refusals, each with its own code.
            #expect(try client.linksListPending().isEmpty)
            #expect(try client.portsList(computer: nil).isEmpty)
            #expect(try client.receiptsList(computer: computer, sinceNs: nil, untilNs: nil).isEmpty)
            #expect(FFI.code { _ = try client.receiptsGet(receipt: 999) } == .unknownReceipt)
            #expect(FFI.code { _ = try client.receiptsExport(receipt: 999, format: .markdown, includeRecord: false, includeDiffs: false, destPath: nil) } == .unknownReceipt)
            #expect(FFI.code { _ = try client.linksApprove(link: 999) } == .unknownLink)
            #expect(FFI.code { _ = try client.linksDeny(link: 999) } == .unknownLink)
            #expect(FFI.code { _ = try client.portsClose(port: 999) } == .unknownPort)
            #expect(FFI.code { _ = try client.computersGet(computer: 999) } == .unknownComputer)
            #expect(FFI.code { _ = try client.networkAllowHost(computer: 999, host: "pypi.org") } == .unknownComputer)
            #expect(FFI.code { _ = try client.checkpointsCreate(computer: 999, label: "x") } == .unknownComputer)
            #expect(FFI.code { _ = try client.checkpointsCreate(computer: 999, label: "") } == .unknownComputer)
            #expect(FFI.code { _ = try client.checkpointsCreate(computer: 999, label: nil) } == .unknownComputer)

            // From a queue of Dispatch, on its worker thread's stack.
            let fromQueue = Found<EngineStatus>()
            let queueDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                if let s = try? client.engineStatus() { fromQueue.set(s) }
                queueDone.signal()
            }
            queueDone.wait()
            #expect(fromQueue.get()?.history == snapshot.history)

            let deleted = try client.secretsDelete(secret: secret)
            let deleteOp = try #require(deleted.op)
            _ = try Self.follow(client) { seen in
                seen.contains { $0.event == .operationFinished(op: deleteOp, outcome: .done, computer: nil) }
            }
            // Every call reaches the engine and comes back with an answer or a named refusal.
            for (name, call) in FFI.everyCall {
                do {
                    try call(client)
                } catch {
                    let code = (error as? SiloError)?.code
                    #expect(code?.isEngineCode == true, "\(name): \(error)")
                }
            }

            _ = try client.snapshot()

            // A read from a thread with the 512 KiB stack of Swift's tasks and Dispatch's queues,
            // which the library fits in.
            let small = Found<EngineStatus>()
            let ran = DispatchSemaphore(value: 0)
            let smallThread = Thread {
                if let s = try? client.engineStatus() { small.set(s) }
                ran.signal()
            }
            smallThread.stackSize = 512 << 10
            smallThread.start()
            ran.wait()
            #expect(small.get()?.history == snapshot.history)

            // A follow that waits for ever does not hold up a snapshot, and a close wakes it.
            let woke = DispatchSemaphore(value: 0)
            let found = Found<SiloError>()
            Thread {
                // As the app's follow loop: it waits for ever, again and again, until the close.
                do {
                    while true { _ = try client.follow(timeoutMs: -1) }
                } catch let error as SiloError {
                    found.set(error)
                } catch {
                    Issue.record("follow failed with \(error)")
                }
                woke.signal()
            }.start()
            Thread.sleep(forTimeInterval: 0.3)
            let during = try client.snapshot()
            #expect(during.history == snapshot.history)
            client.close()
            #expect(woke.wait(timeout: .now() + 5) == .success)
            #expect(found.get()?.code == .handleClosed)
            #expect(FFI.code { _ = try client.engineStatus() } == .handleClosed)

            // Nothing is left open, and no buffer was freed twice.
            FFI.stopClean()
        }
    }
}
