import Darwin
import Foundation
import SiloAppCore
import Testing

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

/// A new private folder under `/private/tmp`, its links resolved, removed at the end. Its path is
/// short, so the engine's socket under it stays well within the 104 bytes macOS allows, and the
/// engine is never handed the link `/tmp`. It holds the engine's data in `d` and the exports in
/// `out`, apart from the data, as the engine requires.
final class E2EFolder: Sendable {
    let root: String
    let data: String
    let exports: String

    init() throws {
        var template = Array("/private/tmp/silo-e2e-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress) }
        guard made != nil else { throw E2EFailure("mkdtemp failed: errno \(errno)") }
        let madePath = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard let resolved = realpath(madePath, nil) else {
            try? FileManager.default.removeItem(atPath: madePath)
            throw E2EFailure("realpath failed for \(madePath): errno \(errno)")
        }
        root = String(cString: resolved)
        free(resolved)
        data = root + "/d"
        exports = root + "/out"
        guard root.utf8.count < 70, root.hasPrefix("/private/tmp/silo-e2e-") else {
            try? FileManager.default.removeItem(atPath: root)
            throw E2EFailure("the test folder \(root) is not a short path under /private/tmp")
        }
        try FileManager.default.createDirectory(atPath: exports, withIntermediateDirectories: false)
    }

    /// Removes the engine's data, for an engine that starts a new history in the same place.
    func wipeData() throws {
        if FileManager.default.fileExists(atPath: data) { try FileManager.default.removeItem(atPath: data) }
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Every regular file under `folder` whose bytes hold `text`, and how many files were read.
    static func filesHolding(_ text: String, under folder: String) throws -> (holding: [String], read: Int) {
        let needle = Data(text.utf8)
        var holding: [String] = []
        var read = 0
        guard let walk = FileManager.default.enumerator(atPath: folder) else {
            throw E2EFailure("cannot walk \(folder)")
        }
        while let relative = walk.nextObject() as? String {
            let path = folder + "/" + relative
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            read += 1
            if bytes.range(of: needle) != nil { holding.append(relative) }
        }
        return (holding, read)
    }
}

// ---------------------------------------------------------------------------------------------
// One engine process
// ---------------------------------------------------------------------------------------------

/// The lines a pipe delivered, for a reader that waits for the next one.
final class LineCollector: @unchecked Sendable {
    private let cond = NSCondition()
    private var buffer = Data()
    private var lines: [String] = []
    private var closed = false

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

    /// Every line delivered so far and not taken, for a failure's message.
    var pending: [String] {
        cond.lock()
        defer { cond.unlock() }
        return lines
    }
}

/// One engine program run on a data directory of a test's own. It is always stopped and waited
/// for: `terminate()` sends SIGTERM and SIGKILL after 5 seconds, `kill()` sends SIGKILL. The test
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
        // A write to the standard input of an engine that has exited fails instead of killing
        // the test runner.
        signal(SIGPIPE, SIG_IGN)
        self.kind = kind
        self.dataDirectory = dataDirectory
        process.executableURL = URL(fileURLWithPath: try kind.path())
        process.arguments = ["--data", dataDirectory] + (kind == .mock ? ["--exit-on-eof"] : [])
        // Only what the engine needs: never `$SILO_DATA`, so nothing can lead it to other data.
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
        terminate()
        throw E2EFailure("\(kind) on \(dataDirectory) did not get ready within 10 s; it said: \(said)")
    }

    var pid: pid_t { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    /// Sends one command to the test engine and returns its answer, `ok` or `err <reason>`.
    func command(_ line: String) throws -> String {
        guard kind == .mock else { throw E2EFailure("only \(EngineKind.mock) takes commands") }
        try input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
        guard let answer = answers.next(before: Date().addingTimeInterval(10)) else {
            throw E2EFailure("\(kind) did not answer \(line.split(separator: " ").first ?? "")")
        }
        return answer
    }

    /// Stops the engine cleanly with SIGTERM, as the app does, and waits for it to exit. One
    /// that has not exited after 5 seconds is killed.
    func terminate() {
        guard process.isRunning else { return reap() }
        process.terminate()
        if !waitForExit(seconds: 5) { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
    }

    /// Kills the engine with SIGKILL, as a crash would, and waits for it to exit.
    func kill() {
        if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        reap()
    }

    private func waitForExit(seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning {
            if Date() >= deadline { return false }
            usleep(10_000)
        }
        return true
    }

    /// Waits until the process has exited and been reaped, and closes its standard input.
    private func reap() {
        process.waitUntilExit()
        try? input.fileHandleForWriting.close()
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

    private init(kind: EngineKind, folder: E2EFolder) {
        self.kind = kind
        self.folder = folder
        let data = folder.data
        store = SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in
                try LiveSiloClient.open(dataDirectory: data)
            },
            followTimeoutMs: 200,
            reconnectBackoff: ReconnectPolicy(initial: .milliseconds(50), maximum: .milliseconds(200)),
            defaults: nil)
    }

    /// Runs `body` against a fresh engine of `kind` with a store following it live. Whatever
    /// `body` does, the store is stopped, the engine stopped and waited for, the library stopped
    /// with nothing left open, and the folder removed.
    static func run(_ kind: EngineKind, _ body: (E2EEnvironment) async throws -> Void) async throws {
        if SiloLibrary.isInitialized { try SiloLibrary.shutdown() }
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
        #expect(SiloLibrary.refusedFrees.load(ordering: .relaxed) == 0)
        folder.remove()
        if let failure { throw failure }
    }

    var data: String { folder.data }

    func startEngine() throws {
        precondition(engine?.isRunning != true, "an engine already runs on \(folder.data)")
        engine = try EngineProcess(kind, dataDirectory: folder.data)
    }

    /// Stops the engine cleanly and waits for it to exit.
    func stopEngine() {
        engine?.terminate()
        engine = nil
    }

    /// Kills the engine with SIGKILL and waits for it to exit.
    func killEngine() {
        engine?.kill()
        engine = nil
    }

    func command(_ line: String) throws -> String {
        guard let engine else { throw E2EFailure("no engine runs") }
        return try engine.command(line)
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
                        + "pending \(store.pendingActions.map(\.summary.kind.rawValue)), toasts \(store.toasts.items.map(\.message))")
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

    // -----------------------------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------------------------

    /// Sends `action` and waits until it resolved and `settled` holds. It must not raise an error
    /// notice.
    func act(
        _ action: UserAction, _ what: String, sourceLocation: SourceLocation = #_sourceLocation,
        until settled: () -> Bool = { true }
    ) async throws {
        let toastIdsBefore = Set(store.toasts.items.map(\.id))
        guard let id = await store.perform(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil(what, sourceLocation: sourceLocation) {
            !store.pendingActions.contains { $0.id == id } && settled()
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
        guard let id = await store.perform(action) else {
            throw E2EFailure("\(what) was not sent (\(sourceLocation.fileName):\(sourceLocation.line))")
        }
        try await waitUntil("\(what) to fail with \(code)", sourceLocation: sourceLocation) {
            !store.pendingActions.contains { $0.id == id }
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
