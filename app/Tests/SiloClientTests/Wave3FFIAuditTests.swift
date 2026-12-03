import Darwin
import Foundation
import SiloTestSupport
import Testing

@testable import SiloClient

// ---------------------------------------------------------------------------------------------
// A hostile engine: a Unix socket of this process that speaks protocol 2's framing and answers
// what a test scripts, broken frames included
// ---------------------------------------------------------------------------------------------

/// Protocol 2's framing, enough to stand in for an engine: a 64-byte header, then a body checked
/// by CRC-32C (`engine/src/protocol/api.zig`).
enum HostileWire {
    static let hello: UInt16 = 1
    static let welcome: UInt16 = 2
    static let register: UInt16 = 3
    static let registered: UInt16 = 4
    static let request: UInt16 = 5
    static let reply: UInt16 = 6
    static let read: UInt16 = 7
    static let state: UInt16 = 8
    static let follow: UInt16 = 9
    static let errorMsg: UInt16 = 12

    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F6_3B78 : c >> 1 }
        return c
    }

    static func crc32c(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes { crc = table[Int((crc ^ UInt32(b)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }

    static func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] {
        withUnsafeBytes(of: v.littleEndian) { Array($0) }
    }

    static func header(
        kind: UInt16, size: UInt32, crc: UInt32, session: UInt64 = 0, number: UInt64 = 0, version: UInt16 = 2,
        magic: [UInt8] = Array("SILO".utf8)
    ) -> [UInt8] {
        var h = magic + le(version) + le(kind) + le(size) + le(crc) + le(session) + le(number)
        h += [UInt8](repeating: 0, count: 64 - h.count)
        return h
    }

    static func frame(_ kind: UInt16, _ body: [UInt8], session: UInt64 = 0, number: UInt64 = 0) -> [UInt8] {
        header(kind: kind, size: UInt32(body.count), crc: crc32c(body), session: session, number: number) + body
    }

    /// `Welcome`: version, history (u128), last event (u64), and the 32-byte nonce every later
    /// message of the connection echoes.
    static func welcomeBody(history: UInt64 = 0xA11CE, lastEvent: UInt64 = 0) -> [UInt8] {
        le(UInt16(2)) + le(history) + le(UInt64(0x5EED)) + le(lastEvent) + [UInt8](repeating: 0x5A, count: 32)
    }

    /// `StateChunk`: history, event number, index, count, then the chunk's text (u16 length).
    static func stateChunk(index: UInt16, count: UInt16, bytes: [UInt8], history: UInt64 = 0xA11CE, declaredLength: UInt16? = nil) -> [UInt8] {
        le(history) + le(UInt64(0x5EED)) + le(UInt64(0)) + le(index) + le(count)
            + le(declaredLength ?? UInt16(bytes.count)) + bytes
    }
}

/// What the hostile engine does with one frame a client sent it.
enum HostileStep: Sendable {
    /// Sends these bytes and reads on.
    case send([UInt8])
    /// Sends these bytes, then closes the connection.
    case sendAndClose([UInt8])
    /// Closes the connection at once.
    case close
}

/// A socket at `<data>/run/engine.sock` that answers each frame a client sends with what
/// `answer` says, given the frame's kind and the connection's number. Stopped and removed by
/// `stop()`.
final class HostileEngine: @unchecked Sendable {
    let folder: URL
    let dataDirectory: String
    private let listener: Int32
    private let lock = NSLock()
    private var stopped = false
    private var accepted = 0
    private var threads: [Thread] = []
    private let done = DispatchGroup()
    private let answer: @Sendable (_ kind: UInt16, _ connection: Int) -> HostileStep

    var connections: Int { lock.withLock { accepted } }

    init(answer: @escaping @Sendable (_ kind: UInt16, _ connection: Int) -> HostileStep) throws {
        self.answer = answer
        folder = try EngineUnderTest.shortFolder()
        dataDirectory = folder.appendingPathComponent("d").path
        try FileManager.default.createDirectory(atPath: dataDirectory + "/run", withIntermediateDirectories: true)
        let path = dataDirectory + "/run/engine.sock"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SiloError.failed(.writeFailed, message: "socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw SiloError.failed(.writeFailed, message: "bind \(path): errno \(errno)")
        }
        listener = fd
        done.enter()
        let acceptor = Thread { [self] in acceptLoop() }
        acceptor.start()
    }

    private func acceptLoop() {
        defer { done.leave() }
        while true {
            if lock.withLock({ stopped }) { return }
            var p = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 20) > 0 else { continue }
            let conn = accept(listener, nil, nil)
            guard conn >= 0 else { continue }
            var one: Int32 = 1
            setsockopt(conn, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let n = lock.withLock { () -> Int in
                accepted += 1
                return accepted
            }
            done.enter()
            let t = Thread { [self] in
                serve(conn, n)
                Darwin.close(conn)
                done.leave()
            }
            t.start()
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            if lock.withLock({ stopped }) { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 20) >= 0 else { return nil }
            if p.revents == 0 { continue }
            let r = out.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + got, count - got) }
            if r <= 0 { return nil }
            got += r
        }
        return out
    }

    private func send(_ fd: Int32, _ bytes: [UInt8]) {
        var sent = 0
        while sent < bytes.count {
            let r = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + sent, bytes.count - sent) }
            if r <= 0 { return }
            sent += r
        }
    }

    private func serve(_ fd: Int32, _ n: Int) {
        while let header = readExactly(fd, 64) {
            let kind = UInt16(header[6]) | UInt16(header[7]) << 8
            let size = Int(UInt32(header[8]) | UInt32(header[9]) << 8 | UInt32(header[10]) << 16 | UInt32(header[11]) << 24)
            if size > 0, readExactly(fd, size) == nil { return }
            switch answer(kind, n) {
            case .send(let bytes): send(fd, bytes)
            case .sendAndClose(let bytes):
                send(fd, bytes)
                return
            case .close: return
            }
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        done.wait()
        Darwin.close(listener)
        try? FileManager.default.removeItem(at: folder)
    }
}

/// The usual answers of an engine to a handshake, for a script that breaks what comes after.
func handshake(_ kind: UInt16) -> HostileStep? {
    switch kind {
    case HostileWire.hello: .send(HostileWire.frame(HostileWire.welcome, HostileWire.welcomeBody()))
    case HostileWire.register: .send(HostileWire.frame(HostileWire.registered, HostileWire.le(UInt64(1))))
    default: nil
    }
}

/// Codes that say the library itself broke: a caller of the header never sees them from a
/// well-behaved library, whatever the engine sends.
let libraryBugCodes: Set<SiloErrorCode> = [.invalidBuffer, .invalidArgument, .leftOpen, .outOfMemory, .invalidHandle]

func isLibraryBug(_ e: SiloError) -> Bool {
    e.code.map { libraryBugCodes.contains($0) } ?? false
}

/// What threads found, for a test to read once they ended.
final class Collector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

/// A random value no other memory holds, kept masked so the test's own copy is not the value.
struct MaskedSecret {
    let masked: [UInt8]
    let mask: [UInt8]

    init(count: Int) {
        masked = (0..<count).map { _ in UInt8.random(in: 0...255) }
        mask = (0..<count).map { _ in UInt8.random(in: 1...255) }
    }

    /// The value, written straight into new `SecretBytes`.
    func secretBytes() -> SecretBytes {
        let s = SecretBytes(count: masked.count)
        s.withMutableBytes { out in
            for i in 0..<masked.count { out[i] = masked[i] ^ mask[i] }
        }
        return s
    }

    /// The value in a buffer of its own, which the search leaves out; freed by the caller.
    func needle() -> UnsafeMutableRawBufferPointer {
        let n = UnsafeMutableRawBufferPointer.allocate(byteCount: masked.count, alignment: 1)
        for i in 0..<masked.count { n[i] = masked[i] ^ mask[i] }
        return n
    }

    func copies(excluding: [UnsafeRawBufferPointer] = []) -> Int {
        let n = needle()
        defer {
            memset_s(n.baseAddress!, n.count, 0, n.count)
            n.deallocate()
        }
        return copiesInOwnMemory(of: UnsafeRawBufferPointer(n), excluding: excluding + [UnsafeRawBufferPointer(n)])
    }
}

extension FFI {
    /// Wave 3: the library and its Swift wrapper attacked from the engine's side of the socket,
    /// from many threads at once, and through a secret's whole life.
    @Suite struct Wave3 {
        // -------------------------------------------------------------------------------------
        // A hostile engine
        // -------------------------------------------------------------------------------------

        /// What the hostile engine answers the hello with, at the very first frame.
        enum OpenScript: String, CaseIterable, Sendable {
            case eofAtOnce, badMagic, oversizedBody, truncatedBody, crcMismatch, garbageWelcome, welcomeWithNuls
            case wrongVersion, wrongKind, errorUnknownCode, welcomeThenEOF, registeredGarbage, endlessBytes

            func step(_ kind: UInt16) -> HostileStep {
                let W = HostileWire.self
                switch self {
                case .eofAtOnce: return .close
                case .badMagic: return .sendAndClose(W.header(kind: W.welcome, size: 0, crc: 0, magic: Array("EVIL".utf8)))
                case .oversizedBody: return .sendAndClose(W.header(kind: W.welcome, size: 0xFFFF_FFFF, crc: 0))
                case .truncatedBody:
                    let body = W.welcomeBody()
                    return .sendAndClose(W.header(kind: W.welcome, size: 4000, crc: W.crc32c(body)) + body)
                case .crcMismatch:
                    let body = W.welcomeBody()
                    return .sendAndClose(W.header(kind: W.welcome, size: UInt32(body.count), crc: W.crc32c(body) ^ 1) + body)
                case .garbageWelcome: return .sendAndClose(W.frame(W.welcome, [0xFF, 0xFE, 0x00, 0xC3, 0x28, 0xED, 0xA0, 0x80]))
                case .welcomeWithNuls: return .sendAndClose(W.frame(W.welcome, [UInt8](repeating: 0, count: 26 + 9)))
                case .wrongVersion:
                    var body = W.welcomeBody()
                    body[0] = 9
                    return .sendAndClose(W.frame(W.welcome, body))
                case .wrongKind: return .sendAndClose(W.frame(W.state, W.welcomeBody()))
                case .errorUnknownCode: return .sendAndClose(W.frame(W.errorMsg, W.le(UInt16(0xBEEF))))
                case .welcomeThenEOF:
                    return kind == W.hello ? .send(W.frame(W.welcome, W.welcomeBody())) : .close
                case .registeredGarbage:
                    if kind == W.hello { return .send(W.frame(W.welcome, W.welcomeBody())) }
                    return .sendAndClose(W.frame(W.registered, [0xFF, 0x00, 0xFF]))
                case .endlessBytes:
                    return .sendAndClose([UInt8](repeating: 0xA5, count: 1 << 20))
                }
            }
        }

        /// No frame an engine sends at the handshake crashes the process, hangs the open, or
        /// leaves a buffer the library holds: each is a failure the header names.
        @Test(arguments: OpenScript.allCases)
        func aHostileHandshakeFailsCleanly(_ script: OpenScript) throws {
            try FFI.startFresh()
            let engine = try HostileEngine { kind, _ in script.step(kind) }
            defer { engine.stop() }
            let started = Date()
            let opened = Result { () throws(SiloError) -> SiloClientHandle in
                try SiloClientHandle.open(dataDirectory: engine.dataDirectory)
            }
            let elapsed = Date().timeIntervalSince(started)
            switch opened {
            case .success(let h):
                h.close()
                Issue.record("\(script): a broken handshake opened a handle")
            case .failure(let e):
                #expect(!isLibraryBug(e), "\(script): \(e)")
                #expect(e.code.map { [.engineUnreachable, .protocolViolation, .versionUnsupported].contains($0) } == true, "\(script): \(e)")
            }
            #expect(elapsed < 10, "\(script): the open took \(elapsed) s")
            FFI.stopClean()
        }

        /// What the hostile engine answers a read with, once the handshake went as it should.
        enum ReadScript: String, CaseIterable, Sendable {
            case eof, garbageReply, emptyReply, oversizedReply, stateCountZero, stateIndexAhead, stateGarbageProjection
            case stateTextPastItsBound, stateThenEOF, unaskedRegistered

            func step(_ kind: UInt16, _ connection: Int) -> HostileStep {
                if let h = handshake(kind) { return h }
                let W = HostileWire.self
                switch self {
                case .eof: return .close
                case .garbageReply: return .sendAndClose(W.frame(W.reply, [0x07, 0xFF, 0x00, 0x00, 0xC0, 0xAF, 0x00]))
                case .emptyReply: return .sendAndClose(W.frame(W.reply, []))
                case .oversizedReply: return .sendAndClose(W.header(kind: W.reply, size: 65537, crc: 0))
                case .stateCountZero: return .sendAndClose(W.frame(W.state, W.stateChunk(index: 0, count: 0, bytes: [1, 2, 3])))
                case .stateIndexAhead: return .sendAndClose(W.frame(W.state, W.stateChunk(index: 3, count: 4, bytes: [1, 2, 3])))
                case .stateGarbageProjection:
                    let junk = (0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ 7) } + [0, 0xFF, 0xC3, 0x28]
                    return .sendAndClose(W.frame(W.state, W.stateChunk(index: 0, count: 1, bytes: junk)))
                case .stateTextPastItsBound:
                    return .sendAndClose(W.frame(W.state, W.stateChunk(index: 0, count: 1, bytes: [1, 2, 3], declaredLength: 0xFFFF)))
                case .stateThenEOF: return .sendAndClose(W.frame(W.state, W.stateChunk(index: 0, count: 2, bytes: [0xAB])))
                case .unaskedRegistered: return .sendAndClose(W.frame(W.registered, W.le(UInt64(7))))
                }
            }
        }

        /// A handle opened on the hostile engine: every read, the state and a follow fail as the
        /// header says, whatever the engine sends instead of an answer, and nothing is left open.
        @Test(arguments: ReadScript.allCases)
        func aHostileAnswerFailsEveryKindOfCallCleanly(_ script: ReadScript) throws {
            try FFI.startFresh()
            let engine = try HostileEngine { kind, n in script.step(kind, n) }
            defer { engine.stop() }
            let client = LiveSiloClient(handle: try SiloClientHandle.open(dataDirectory: engine.dataDirectory))
            let calls: [(String, () throws -> Void)] = [
                ("status", { _ = try client.engineStatus() }),
                ("snapshot", { _ = try client.snapshot() }),
                ("follow", { _ = try client.follow(timeoutMs: 0) }),
                ("computers", { _ = try client.computersList() }),
                ("record", { _ = try client.recordQuery(RecordQuery(computer: 1)) }),
                ("export", { _ = try client.receiptsExport(receipt: 1, format: .markdown, includeRecord: true, includeDiffs: true, destPath: nil) }),
            ]
            for (name, call) in calls {
                let started = Date()
                do {
                    try call()
                    // A follow on a broken follower may say `resync` or nothing: neither hands
                    // out a state the engine never had.
                    if name != "follow" { Issue.record("\(script) \(name): answered") }
                } catch let e as SiloError {
                    #expect(!isLibraryBug(e), "\(script) \(name): \(e)")
                    if case .unsupportedVersion = e { Issue.record("\(script) \(name): \(e)") }
                } catch {
                    Issue.record("\(script) \(name): \(error)")
                }
                let elapsed = Date().timeIntervalSince(started)
                #expect(elapsed < 15, "\(script) \(name): took \(elapsed) s")
            }
            client.close()
            FFI.stopClean()
        }

        /// A snapshot whose follower is still connecting, to an engine that took the connection
        /// and does not answer it, is woken by `close()` as every other call is. The header
        /// promises that a close wakes a call under way; the session loop closes its handle to
        /// connect again and to stop, and waits for the call to return.
        @Test func aCloseWakesASnapshotWhoseFollowerIsConnecting() throws {
            try FFI.startFresh()
            // The client's own connection is answered; every later one, the follower's, is
            // taken and never answered.
            let engine = try HostileEngine { kind, n in
                if n >= 2 { return .send([]) }
                return handshake(kind) ?? .close
            }
            defer { engine.stop() }
            let client = LiveSiloClient(handle: try SiloClientHandle.open(dataDirectory: engine.dataDirectory))
            let ended = DispatchSemaphore(value: 0)
            let returnedAt = Found<Date>()
            Thread.detachNewThread {
                _ = try? client.snapshot()
                returnedAt.set(Date())
                ended.signal()
            }
            let until = Date().addingTimeInterval(5)
            while engine.connections < 2, Date() < until { usleep(10_000) }
            #expect(engine.connections >= 2, "the follower never connected")
            usleep(200_000)
            let closedAt = Date()
            client.close()
            _ = ended.wait(timeout: .now() + 40)
            let waited = (returnedAt.get() ?? Date()).timeIntervalSince(closedAt)
            #expect(waited < 1, "the snapshot returned \(waited) s after its handle was closed")
            FFI.stopClean()
        }

        // -------------------------------------------------------------------------------------
        // Many threads on a real engine
        // -------------------------------------------------------------------------------------

        /// Failures that say only that the handle or the library went away under a call, or that
        /// the engine refused it: anything else is a bug of the library or its wrapper.
        static func expected(_ e: SiloError) -> Bool {
            switch e {
            case .decodingFailed, .unsupportedVersion: return false
            case .failed(let code, _): return !libraryBugCodes.contains(code) && code != .protocolViolation
            }
        }

        /// Follows, snapshots, reads, actions and secrets from many threads on several handles,
        /// while other threads close handles, drop them and open new ones. Every call ends with an
        /// answer or a failure the header names, and the library stops with nothing left open.
        @Test func manyThreadsCallCloseAndDropHandlesAtOnce() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            _ = try engine.connect().computersSetup(name: "stress", networkMode: .limited)

            let found = Collector()
            let note: @Sendable (String) -> Void = { found.add($0) }

            let deadline = Date().addingTimeInterval(3)
            let group = DispatchGroup()
            for round in 0..<6 {
                let client: LiveSiloClient
                do { client = try engine.connect() } catch {
                    note("connect \(round): \(error)")
                    continue
                }
                let box = ClientBox()
                box.set(client)
                for worker in 0..<4 {
                    group.enter()
                    Thread.detachNewThread {
                        defer { group.leave() }
                        var i = 0
                        while Date() < deadline {
                            guard let c = box.get() else { return }
                            i += 1
                            do {
                                switch (worker, i % 5) {
                                case (0, _):
                                    let r = try c.follow(timeoutMs: 20)
                                    if case .none = r {} else { _ = try c.snapshot() }
                                case (1, 0): _ = try c.engineStatus()
                                case (1, 1): _ = try c.snapshot()
                                case (1, 2): _ = try c.computersList()
                                case (1, 3): _ = try c.recordQuery(RecordQuery(computer: 1, limit: 50))
                                case (1, _): _ = try c.secretsList()
                                case (2, 0): _ = try c.checkpointsCreate(computer: 1, label: "s\(round)-\(i)")
                                case (2, 1): _ = try c.networkAllowHost(computer: 1, host: "h\(i).example.com")
                                case (2, 2): _ = try c.networkSetMode(computer: 1, mode: i % 2 == 0 ? .open : .limited)
                                case (2, _): _ = try c.checkpointsList(computer: 1)
                                default:
                                    let value = SecretBytes(copying: (0..<64).map { _ in UInt8.random(in: 0...255) })
                                    _ = try? c.secretsAdd(name: "s\(round)x\(i)", allowedHosts: ["api.example.com"], value: value)
                                    if !value.isWiped { note("a secret's value was not wiped") }
                                }
                            } catch let e as SiloError {
                                if !Self.expected(e) { note("worker \(worker): \(e)") }
                                if e.code == .handleClosed { return }
                            } catch {
                                note("worker \(worker): \(error)")
                            }
                        }
                    }
                }
                // Closes this handle from another thread at some point, and lets it go.
                group.enter()
                Thread.detachNewThread {
                    defer { group.leave() }
                    usleep(UInt32.random(in: 50_000...1_500_000))
                    if round % 2 == 0 { box.get()?.close() }
                    box.clear()
                }
            }
            #expect(group.wait(timeout: .now() + 60) == .success, "a thread never ended")
            #expect(found.all == [], "unexpected failures")
            FFI.stopClean()
        }

        /// The library stopped while follows wait for ever and reads run, again and again: the
        /// stop wakes them, waits for them, and leaves nothing; every call they made fails as the
        /// header says.
        @Test func stopsAndStartsWhileCallsWait() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            for round in 0..<4 {
                if !SiloLibrary.isInitialized { try SiloLibrary.initialize() }
                let clients = try (0..<3).map { _ in try engine.connect() }
                let group = DispatchGroup()
                let bad = Collector()
                for (n, c) in clients.enumerated() {
                    for kind in 0..<2 {
                        group.enter()
                        Thread.detachNewThread {
                            defer { group.leave() }
                            while true {
                                do {
                                    if kind == 0 { _ = try c.follow(timeoutMs: -1) } else { _ = try c.snapshot() }
                                } catch let e as SiloError {
                                    if !Self.expected(e) { bad.add("\(round)/\(n)/\(kind): \(e)") }
                                    if e.code == .handleClosed || e.code == .notInitialized { return }
                                } catch {
                                    bad.add("\(error)")
                                    return
                                }
                            }
                        }
                    }
                }
                usleep(UInt32.random(in: 20_000...200_000))
                let started = Date()
                #expect(throws: Never.self) { try SiloLibrary.shutdown() }
                #expect(Date().timeIntervalSince(started) < 5, "the stop waited \(Date().timeIntervalSince(started)) s")
                #expect(group.wait(timeout: .now() + 10) == .success, "a call outlived the stop")
                #expect(bad.all == [])
                #expect(clients.allSatisfy { $0.handle.isClosed })
            }
            try SiloLibrary.initialize()
            FFI.stopClean()
        }

        // -------------------------------------------------------------------------------------
        // A secret's life
        // -------------------------------------------------------------------------------------

        /// Values at every edge: the longest the engine takes, one byte more, none, bytes that are
        /// not UTF-8 and NUL bytes, on an open handle and on a closed one. Each is wiped whatever
        /// the engine answers, and the call fails only as the header says.
        @Test func aSecretAtEveryEdgeIsWipedWhateverTheAnswer() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            let client = try engine.connect()
            let values: [(String, [UInt8])] = [
                ("longest", [UInt8](repeating: 0x41, count: 4096)),
                ("one byte too long", [UInt8](repeating: 0x42, count: 4097)),
                ("far too long", [UInt8](repeating: 0x43, count: 70_000)),
                ("empty", []),
                ("not UTF-8", [0xFF, 0xFE, 0xC3, 0x28, 0xED, 0xA0, 0x80]),
                ("NUL bytes", [0x00, 0x61, 0x00, 0x00, 0x62]),
            ]
            for (n, (what, bytes)) in values.enumerated() {
                let value = SecretBytes(copying: bytes)
                let result = Result { () throws(SiloError) -> SiloAcceptedResult in
                    try client.secretsAdd(name: "edge\(n)", allowedHosts: ["api.example.com"], value: value)
                }
                if case .failure(let e) = result {
                    #expect(!isLibraryBug(e) || e.code == .invalidArgument, "\(what): \(e)")
                }
                if what.hasSuffix("too long"), case .success = result { Issue.record("\(what): taken") }
                #expect(value.isWiped, "\(what): not wiped")
                #expect(value.withUnsafeBytes { $0.allSatisfy { $0 == 0 } }, "\(what): a byte is left")
            }
            client.close()
            let late = SecretBytes(copying: Array("late".utf8))
            #expect(throws: SiloError.self) { try client.secretsAdd(name: "late", allowedHosts: ["a.example.com"], value: late) }
            #expect(late.isWiped && late.withUnsafeBytes { $0.allSatisfy { $0 == 0 } })
            FFI.stopClean()
        }

        /// After a secret is handed to the engine, taken or refused, no copy of its value is left
        /// anywhere in this process's writable memory: not in the wrapper, not in the library's
        /// buffers, not on a stack. The search first finds the value where it is, so it is known
        /// to read the memory that would hold one.
        @Test(.disabled(if: underASanitizer, "a sanitizer's shadow memory makes the search too slow")) func noCopyOfASecretIsLeftInTheProcess() throws {
            try FFI.startFresh()
            let engine = try EngineUnderTest()
            defer { engine.stop() }
            let client = try engine.connect()
            for (n, refuse) in [false, true, false].enumerated() {
                let secret = MaskedSecret(count: 48)
                let value = secret.secretBytes()
                let held = value.withUnsafeBytes { $0 }
                #expect(secret.copies() == 1, "the search did not find the value where it is")
                // An empty host list is refused by the engine after the value went through the
                // library's call: the refusal's way out is searched too.
                let hosts = refuse ? [String]() : ["api.example.com"]
                _ = try? client.secretsAdd(name: "scan\(n)", allowedHosts: hosts, value: value)
                #expect(value.isWiped)
                #expect(secret.copies(excluding: [held]) == 0, "a copy of the value is left in the process (round \(n))")
            }
            client.close()
            FFI.stopClean()
        }
    }
}

/// A client threads share until one lets it go.
final class ClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var client: LiveSiloClient?

    func set(_ c: LiveSiloClient) { lock.withLock { client = c } }
    func get() -> LiveSiloClient? { lock.withLock { client } }
    func clear() { lock.withLock { client = nil } }
}
