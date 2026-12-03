import Darwin
import Foundation
import Observation
import Testing

@testable import SiloAppCore
@testable import SiloClient

/// A failure of the end-to-end harness itself, with what to do about it.
struct E2EFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// ---------------------------------------------------------------------------------------------
// The engine programs
// ---------------------------------------------------------------------------------------------

/// Which engine a test runs: the real one, whose driver fails every effect on a Mac with no
/// helper, or the test-only one, whose mock driver completes every effect.
enum EngineKind: Sendable, CustomStringConvertible {
    /// `silo-engine`, with its `LocalDriver`.
    case local
    /// `silo-e2e-engine`, the real loop with a `MockDriver`, driven on standard input.
    case mock

    var program: String {
        switch self {
        case .local: "silo-engine"
        case .mock: "silo-e2e-engine"
        }
    }

    /// What the program prints on standard error once its socket listens.
    var readyMarker: String {
        switch self {
        case .local: "silo-engine: running, data at "
        case .mock: "silo-e2e-engine: ready "
        }
    }

    /// The commands that build the program, from the repository's root.
    var buildCommand: String {
        switch self {
        case .local: "app/Scripts/build-engine-lib.sh"
        case .mock: "(cd engine && ${ZIG:-zig} build e2e-engine --prefix ../app/.zig-out)"
        }
    }

    var description: String { program }

    /// The program's path: the one built beside the app's library, else the one of the engine's
    /// own build. A missing program fails the test and names the command that builds it: these
    /// tests never pass by not running.
    func path() throws -> String {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SiloE2ETests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // app
        let candidates = [
            app.appendingPathComponent(".zig-out/bin/\(program)").path,
            app.deletingLastPathComponent().appendingPathComponent("engine/zig-out/bin/\(program)").path,
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return found }
        throw E2EFailure(
            "\(program) is not built: looked at \(candidates.joined(separator: " and ")). Build it with \(buildCommand).")
    }
}

// ---------------------------------------------------------------------------------------------
// The folder of one test
// ---------------------------------------------------------------------------------------------

/// A new private folder, its links resolved, removed at the end: in `$ATELIER_TMP` when the run
/// has one whose real path is short, else in `/private/tmp`. Its path is short, so the engine's
/// socket under it stays within the 104 bytes macOS allows, and the engine is never handed a link
/// such as `/tmp`. It holds the engine's data in `d` and the exports in `out`, apart from the
/// data, as the engine requires.
final class E2EFolder: Sendable {
    /// Where the engine listens, under its data directory (`engine/src/client/client.zig`).
    static let socketName = "/run/engine.sock"
    /// The longest socket path macOS takes, without its ending zero.
    static let socketPathMax = 103

    let root: String
    let data: String
    let exports: String
    /// Data an engine makes apart, to take `data`'s place.
    let staging: String

    init() throws {
        let base = Self.base()
        var template = Array("\(base)/silo-e2e-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
        guard made != nil else { throw E2EFailure("mkdtemp failed under \(base): errno \(errno)") }
        let madePath = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard let resolved = realpath(madePath, nil) else {
            let failure = E2EFailure("realpath failed for \(madePath): errno \(errno)")
            try FileManager.default.removeItem(atPath: madePath)
            throw failure
        }
        root = String(cString: resolved)
        free(resolved)
        data = root + "/d"
        exports = root + "/out"
        staging = root + "/s"
        do {
            let socket = data + Self.socketName
            guard socket.utf8.count <= Self.socketPathMax else {
                throw E2EFailure("the engine's socket \(socket) would be longer than \(Self.socketPathMax) bytes")
            }
            guard root.hasPrefix(base + "/silo-e2e-") else {
                throw E2EFailure("the test folder \(root) is not under \(base)")
            }
            try FileManager.default.createDirectory(atPath: exports, withIntermediateDirectories: false)
        } catch {
            try FileManager.default.removeItem(atPath: root)
            throw error
        }
    }

    /// `$ATELIER_TMP`'s real path when it is set and shorter than 64 bytes, else `/private/tmp`.
    private static func base() -> String {
        guard let tmp = ProcessInfo.processInfo.environment["ATELIER_TMP"], !tmp.isEmpty,
              let resolved = realpath(tmp, nil)
        else { return "/private/tmp" }
        defer { free(resolved) }
        let path = String(cString: resolved)
        return path.utf8.count < 64 ? path : "/private/tmp"
    }

    /// Removes the engine's data, for an engine that starts a new history in the same place.
    func wipeData() throws {
        if FileManager.default.fileExists(atPath: data) { try FileManager.default.removeItem(atPath: data) }
    }

    func remove() throws {
        try FileManager.default.removeItem(atPath: root)
        guard !FileManager.default.fileExists(atPath: root) else { throw E2EFailure("\(root) is still there") }
    }

    // -----------------------------------------------------------------------------------------
    // Looking for a secret's value
    // -----------------------------------------------------------------------------------------

    /// The forms a value can be written in: as it is, as hex in either case, in UTF-16, and in
    /// base64 and base64url, alone or inside a longer encoded text.
    static func encodings(of text: String) -> [(name: String, bytes: Data)] {
        let utf8 = Data(text.utf8)
        let hex = utf8.map { String(format: "%02x", $0) }.joined()
        var utf16 = Data()
        for unit in text.utf16 { utf16.append(contentsOf: [UInt8(unit & 0xff), UInt8(unit >> 8)]) }
        var forms: [(name: String, bytes: Data)] = [
            ("UTF-8", utf8),
            ("hex", Data(hex.utf8)),
            ("HEX", Data(hex.uppercased().utf8)),
            ("UTF-16LE", utf16),
        ]
        for (offset, run) in base64Runs(of: utf8).enumerated() {
            forms.append(("base64 at byte \(offset)", Data(run.utf8)))
            let url = run.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            if url != run { forms.append(("base64url at byte \(offset)", Data(url.utf8))) }
        }
        return forms
    }

    /// What base64 always writes for `bytes`, wherever they start in a longer text: for each of
    /// the three places they can start in a group of three bytes, the characters of the groups
    /// that hold only bytes of `bytes`. Bytes before or after change only the groups at the ends,
    /// and so does padding.
    static func base64Runs(of bytes: Data) -> [String] {
        (0..<3).map { offset in
            let encoded = (Data(repeating: 0, count: offset) + bytes).base64EncodedString()
            let firstWhole = offset == 0 ? 0 : 1
            let wholeGroups = (offset + bytes.count) / 3
            let chars = Array(encoded)
            guard wholeGroups > firstWhole else { return "" }
            return String(chars[(4 * firstWhole)..<(4 * wholeGroups)])
        }.filter { !$0.isEmpty }
    }

    /// Where `text`, in any of its `encodings`, is in a regular file under the test's folder or
    /// in `extra`, and which files were read, with something in them. A file that cannot be read
    /// fails the scan.
    func scan(for text: String, extra: [(name: String, bytes: Data)] = []) throws -> (found: [String], filesRead: [String]) {
        let needles = Self.encodings(of: text)
        var found: [String] = []
        var read: [String] = []
        func look(_ bytes: Data, _ name: String) {
            for needle in needles where bytes.range(of: needle.bytes) != nil {
                found.append("\(name) (\(needle.name))")
            }
        }
        guard let walk = FileManager.default.enumerator(atPath: root) else { throw E2EFailure("cannot walk \(root)") }
        while let relative = walk.nextObject() as? String {
            let path = root + "/" + relative
            var info = stat()
            guard lstat(path, &info) == 0 else { throw E2EFailure("lstat \(path) failed: errno \(errno)") }
            // Folders are walked; the engine's socket holds no bytes.
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            look(bytes, relative)
            if !bytes.isEmpty { read.append(relative) }
        }
        for blob in extra { look(blob.bytes, blob.name) }
        return (found, read)
    }
}

// ---------------------------------------------------------------------------------------------
// One engine process
// ---------------------------------------------------------------------------------------------

/// The lines a pipe delivered, for a reader that waits for the next one, and every byte it
/// delivered.
final class LineCollector: @unchecked Sendable {
    private let cond = NSCondition()
    private var buffer = Data()
    private var lines: [String] = []
    private var closed = false
    private var everything = Data()

    /// Starts reading `handle` until its end.
    func read(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self else { return }
            self.cond.lock()
            defer {
                self.cond.broadcast()
                self.cond.unlock()
            }
            if chunk.isEmpty {
                h.readabilityHandler = nil
                self.closed = true
                return
            }
            self.everything.append(chunk)
            self.buffer.append(chunk)
            while let newline = self.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = self.buffer[self.buffer.startIndex..<newline]
                self.lines.append(String(decoding: line, as: UTF8.self))
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
            }
        }
    }

    /// Takes the next line, waiting until `deadline`. nil once the pipe ended or the time ran out.
    func next(before deadline: Date) -> String? {
        cond.lock()
        defer { cond.unlock() }
        while lines.isEmpty {
            if closed || !cond.wait(until: deadline) { return nil }
        }
        return lines.removeFirst()
    }

    /// Waits until the pipe ended, for at most `seconds`.
    func waitClosed(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        cond.lock()
        defer { cond.unlock() }
        while !closed, cond.wait(until: deadline) {}
    }

    /// Every byte delivered so far.
    var bytes: Data {
        cond.lock()
        defer { cond.unlock() }
        return everything
    }
}

/// One engine program run on a data directory of a test's own. It is always stopped and waited
/// for: `terminate()` sends SIGTERM and expects a clean exit, `kill()` sends SIGKILL. The test
/// engine also runs with `--exit-on-eof`, so it stops on its own if the test runner dies.
final class EngineProcess: @unchecked Sendable {
    let kind: EngineKind
    let dataDirectory: String
    private let process = Process()
    private let input = Pipe()
    private let answers = LineCollector()
    private let errors = LineCollector()

    /// Starts the program and returns once its socket listens.
    init(_ kind: EngineKind, dataDirectory: String) throws {
        self.kind = kind
        self.dataDirectory = dataDirectory
        // A write to the standard input of an engine that has exited fails with EPIPE on this
        // pipe alone, instead of raising SIGPIPE in the test runner. The process keeps SIGPIPE,
        // so a socket of `libsilo_client` that would raise it still shows.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw E2EFailure("F_SETNOSIGPIPE failed: errno \(errno)")
        }
        process.executableURL = URL(fileURLWithPath: try kind.path())
        // `silo-engine` keeps secrets' values in its memory: a test never reaches this Mac's
        // Keychain. The mock engine's are in its memory already.
        process.arguments = ["--data", dataDirectory] + (kind == .mock ? ["--exit-on-eof"] : ["--keychain-in-memory"])
        // Never `$SILO_DATA`, so nothing can lead the engine to other data.
        var environment = ProcessInfo.processInfo.environment
        environment["SILO_DATA"] = nil
        process.environment = environment
        let output = Pipe()
        let errorOutput = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errorOutput
        answers.read(output.fileHandleForReading)
        errors.read(errorOutput.fileHandleForReading)
        try process.run()

        let deadline = Date().addingTimeInterval(10)
        var said: [String] = []
        while let line = errors.next(before: deadline) {
            said.append(line)
            if line.hasPrefix(kind.readyMarker) { return }
        }
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
        throw E2EFailure("\(kind) on \(dataDirectory) did not get ready within 10 s; it said: \(said)")
    }

    var isRunning: Bool { process.isRunning }

    /// Everything the engine wrote on its standard output and error.
    var output: Data { answers.bytes + errors.bytes }

    /// Sends one command to the test engine and returns its answer, `ok` or `err <reason>`.
    func command(_ line: String) throws -> String {
        guard kind == .mock else { throw E2EFailure("only \(EngineKind.mock) takes commands") }
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
        guard let answer = answers.next(before: Date().addingTimeInterval(10)) else {
            throw E2EFailure("\(kind) did not answer \(line.split(separator: " ").first ?? "")")
        }
        return answer
    }

    /// Stops the engine with SIGTERM, as the app does, waits for it to exit, and expects it to
    /// exit cleanly with 0 within 5 seconds. One that does not is killed, and that fails the test.
    func terminate(sourceLocation: SourceLocation = #_sourceLocation) {
        guard process.isRunning else {
            reap()
            Issue.record("\(kind) had exited before it was stopped: \(exitText)", sourceLocation: sourceLocation)
            return
        }
        process.terminate()
        if !waitForExit(seconds: 5) {
            Issue.record("\(kind) did not exit within 5 s of SIGTERM: killed", sourceLocation: sourceLocation)
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
        reap()
        #expect(
            process.terminationReason == .exit && process.terminationStatus == 0,
            "\(kind) did not exit cleanly on SIGTERM: \(exitText)", sourceLocation: sourceLocation)
    }

    /// Kills the engine with SIGKILL, as a crash would, and waits until it is gone.
    func kill(sourceLocation: SourceLocation = #_sourceLocation) {
        let wasRunning = process.isRunning
        if wasRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
        #expect(wasRunning, "\(kind) had exited before it was killed: \(exitText)", sourceLocation: sourceLocation)
        #expect(
            process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL,
            "\(kind) did not end by SIGKILL: \(exitText)", sourceLocation: sourceLocation)
    }

    private var exitText: String {
        "\(process.terminationReason == .exit ? "exit" : "signal") \(process.terminationStatus)"
    }

    private func waitForExit(seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning {
            if Date() >= deadline { return false }
            usleep(10_000)
        }
        return true
    }

    /// Waits until the process has exited and been reaped, closes its standard input, and lets
    /// its output pipes drain.
    private func reap() {
        process.waitUntilExit()
        try? input.fileHandleForWriting.close()
        answers.waitClosed(seconds: 2)
        errors.waitClosed(seconds: 2)
    }

    deinit {
        // A test that lost track of its engine still leaves none running.
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}

// ---------------------------------------------------------------------------------------------
// A store following a real engine
// ---------------------------------------------------------------------------------------------

/// A test's folder, engine and store. `run` sets them up and always tears them down.
@MainActor
final class E2EEnvironment {
    let kind: EngineKind
    let folder: E2EFolder
    private(set) var engine: EngineProcess?
    let store: SiloStore
    /// What every engine of this test that has stopped wrote on its standard output and error.
    private var pastOutput = Data()

    private init(kind: EngineKind, folder: E2EFolder) {
        self.kind = kind
        self.folder = folder
        store = Self.makeStore(data: folder.data)
    }

    private static func makeStore(data: String) -> SiloStore {
        SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in
                try LiveSiloClient.open(dataDirectory: data)
            },
            followTimeoutMs: 200,
            reconnectBackoff: ReconnectPolicy(initial: .milliseconds(50), maximum: .milliseconds(200)),
            defaults: nil)
    }

    /// Another store on the test's engine, not started, as the app has once it starts again.
    /// The test stops it before it ends.
    func newStore() -> SiloStore {
        Self.makeStore(data: folder.data)
    }

    /// Runs `body` against a fresh engine of `kind` with a store following it live. Whatever
    /// `body` does, the store is stopped, the engine stopped and waited for, the library stopped
    /// with nothing left open and no free refused meanwhile, and the folder removed.
    static func run(_ kind: EngineKind, _ body: (E2EEnvironment) async throws -> Void) async throws {
        if SiloLibrary.isInitialized { try SiloLibrary.shutdown() }
        let refusedBefore = SiloLibrary.refusedFrees.load(ordering: .relaxed)
        let folder = try E2EFolder()
        let env = E2EEnvironment(kind: kind, folder: folder)
        var failure: (any Error)?
        do {
            try env.startEngine()
            env.store.start()
            try await env.waitLive()
            try await body(env)
        } catch {
            failure = error
        }
        await env.store.stop()
        env.engine?.terminate()
        env.engine = nil
        if SiloLibrary.isInitialized {
            #expect(throws: Never.self, "the library found a handle or a buffer left open") { try SiloLibrary.shutdown() }
        }
        #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == refusedBefore, "the library refused a free")
        #expect(throws: Never.self, "the test folder was not removed") { try folder.remove() }
        if let failure { throw failure }
    }

    var data: String { folder.data }

    func startEngine() throws {
        precondition(engine?.isRunning != true, "an engine already runs on \(folder.data)")
        engine = try EngineProcess(kind, dataDirectory: folder.data)
    }

    /// Stops the engine cleanly and waits for it to exit.
    func stopEngine(sourceLocation: SourceLocation = #_sourceLocation) {
        engine?.terminate(sourceLocation: sourceLocation)
        if let engine { pastOutput.append(engine.output) }
        engine = nil
    }

    /// Kills the engine with SIGKILL and waits for it to exit.
    func killEngine(sourceLocation: SourceLocation = #_sourceLocation) {
        engine?.kill(sourceLocation: sourceLocation)
        if let engine { pastOutput.append(engine.output) }
        engine = nil
    }

    func command(_ line: String) throws -> String {
        guard let engine else { throw E2EFailure("no engine runs") }
        return try engine.command(line)
    }

    /// Everything every engine of this test wrote on its standard output and error.
    var engineOutput: Data { pastOutput + (engine?.output ?? Data()) }

    /// Checks a secret's value is nowhere: in no file of the test's folder (the engine's data and
    /// the exports) and not in what the engines wrote, in any encoding. Its name, which the
    /// engine keeps, must be found, so the scan is known to read the engine's files.
    /// With `exports`, the test wrote exports, and the scan must have read them.
    func expectSecretNowhere(
        value: String, name: String, _ when: String, exports: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let output = engineOutput
        #expect(!output.isEmpty, "\(when): nothing the engines printed was captured", sourceLocation: sourceLocation)
        let scan = try folder.scan(for: value, extra: [("engine output", output)])
        #expect(scan.filesRead.contains { $0.hasPrefix("d/") }, "\(when): the scan read no file of the engine", sourceLocation: sourceLocation)
        if exports {
            #expect(scan.filesRead.contains { $0.hasPrefix("out/") }, "\(when): the scan read no export", sourceLocation: sourceLocation)
        }
        #expect(scan.found.isEmpty, "\(when): the secret's value is in \(scan.found)", sourceLocation: sourceLocation)
        let control = try folder.scan(for: name)
        #expect(
            control.found.contains { $0.hasPrefix("d/") }, "\(when): the scan did not find the secret's name in the engine's data",
            sourceLocation: sourceLocation)
    }

    // -----------------------------------------------------------------------------------------
    // Waiting on the store
    // -----------------------------------------------------------------------------------------

    /// Waits until `condition` holds of the store, checking it every 20 ms for at most `timeout`.
    func waitUntil(
        _ what: String, timeout: Duration = .seconds(10), sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else {
                let p = store.projection
                throw E2EFailure(
                    "timed out after \(timeout) waiting for \(what) (\(sourceLocation.fileName):\(sourceLocation.line)); "
                        + "connection \(store.connectionState), computers \(p?.computers.map { "\($0.name)=\($0.state.rawValue)" } ?? []), "
                        + "pending \(store.actions.underWay.map(\.kind.rawValue)), toasts \(store.toasts.items.map(\.message))")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func waitLive(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil("the store to be live", sourceLocation: sourceLocation) {
            store.connectionState == .live && store.projection != nil
        }
    }

    var projection: SiloProjection {
        get throws {
            guard let p = store.projection else { throw E2EFailure("no state is shown") }
            return p
        }
    }

    func computer(named name: String) -> ComputerRow? {
        store.projection?.computers.first { $0.name == name }
    }

    func computer(_ id: UInt64) -> ComputerRow? {
        store.projection?.computer(id)
    }

    /// A client of its own on the engine, apart from the store's, for what a test checks the
    /// store against: on the test's data, or on `dataDirectory`. It is closed before this returns.
    func withOwnClient<T>(dataDirectory: String? = nil, _ body: (LiveSiloClient) throws -> T) throws -> T {
        let client = try LiveSiloClient.open(dataDirectory: dataDirectory ?? folder.data)
        defer { client.close() }
        return try body(client)
    }

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` and waits until it ended and `settled` holds. It must end done, and raise
    /// no error notice.
    func act(
        _ action: UserAction, _ what: String, sourceLocation: SourceLocation = #_sourceLocation,
        until settled: () -> Bool = { true }
    ) async throws {
        let toastIdsBefore = Set(store.toasts.items.map(\.id))
        guard let id = await store.submitAnswered(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil(what, sourceLocation: sourceLocation) {
            if case .ended? = store.actions[id] { return settled() }
            return false
        }
        if case .ended(let ended)? = store.actions[id], case .done = ended.end {} else {
            Issue.record("\(what) ended \(String(describing: store.actions[id]))", sourceLocation: sourceLocation)
        }
        let newErrors = store.toasts.items.filter { $0.kind == .error && !toastIdsBefore.contains($0.id) }
        #expect(newErrors.isEmpty, "\(what) raised \(newErrors.map(\.message))", sourceLocation: sourceLocation)
    }

    /// Sends `action`, which the engine must refuse or fail with `code`, and waits until it
    /// resolved with that error's notice.
    func actFails(
        _ action: UserAction, with code: SiloErrorCode, _ what: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = Set(store.toasts.items.map(\.id))
        guard let id = await store.submitAnswered(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil("\(what) to fail with \(code)", sourceLocation: sourceLocation) {
            !store.actions.underWay.contains { $0.id == id }
                && store.toasts.items.contains { $0.kind == .error && !before.contains($0.id) && $0.message == code.userMessage }
        }
    }

    var errorToasts: [ToastItem] { store.toasts.items.filter { $0.kind == .error } }

    /// Sets up a computer and waits until it is stopped.
    func setUp(_ name: String, mode: NetworkMode = .limited) async throws -> UInt64 {
        try await act(.setUpComputer(name: name, networkMode: mode), "set up \(name)") {
            computer(named: name)?.state == .stopped
        }
        guard let id = computer(named: name)?.id else { throw E2EFailure("\(name) is not shown") }
        return id
    }

    /// Takes a checkpoint and returns its number, read back from the engine's list.
    func checkpoint(_ computer: UInt64, label: String) async throws -> UInt64 {
        let before = self.computer(computer)?.lastCheckpoint
        try await act(.createCheckpoint(computer: computer, name: label), "checkpoint \(label)") {
            let last = self.computer(computer)?.lastCheckpoint
            return last != nil && last != before
        }
        #expect(await store.loadCheckpoints(computer: computer))
        guard let row = store.checkpointsByComputer[computer]?.value?.first(where: { $0.label == label }) else {
            throw E2EFailure("checkpoint \(label) is not listed")
        }
        #expect(row.trigger == .asked)
        #expect(self.computer(computer)?.lastCheckpoint == row.id)
        return row.id
    }
}

extension SiloStore {
    /// `submit`, then waits until the engine answered the call, or the action ended without its
    /// answer: for a test that needs the call taken before it goes on. Nil when it was not
    /// started.
    @discardableResult
    func submitAnswered(_ action: UserAction, history: String? = nil) async -> ActionID? {
        await answered(submit(action, history: history))
    }

    /// `submitRevert`, then waits as `submitAnswered` does.
    @discardableResult
    func submitRevertAnswered(_ revert: HistoryRevertAction) async -> ActionID? {
        await answered(submitRevert(revert))
    }

    private func answered(_ submission: Submission) async -> ActionID? {
        guard case .started(let id) = submission else { return nil }
        // Woken by each change of `actions`, so the call's answer is seen in the turn after the
        // one that took it, before the session can do anything more.
        while case .underWay(let action)? = actions[id], action.phase == .sending {
            await withCheckedContinuation { (woken: CheckedContinuation<Void, Never>) in
                withObservationTracking { _ = self.actions } onChange: { woken.resume() }
            }
        }
        return id
    }
}
