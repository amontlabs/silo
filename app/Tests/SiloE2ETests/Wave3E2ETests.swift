import Darwin
import Foundation
import SiloTestSupport
import Testing

@testable import SiloAppCore
@testable import SiloClient

// ---------------------------------------------------------------------------------------------
// Wave 3: the store, the client and the library against `silo-e2e-engine`, attacked through
// rebuilt and killed engines and through a secret's whole way out
// ---------------------------------------------------------------------------------------------

extension SiloE2ETests {
    @Suite struct Wave3 {
        /// Rebuilds the engine on the test's data as a new history: one computer of main's number,
        /// running, with one link waiting at `url`. Returns the new history and its computer.
        @MainActor
        static func rebuild(_ env: E2EEnvironment, linkURL url: String) throws -> (history: String, computer: UInt64) {
            env.stopEngine()
            try env.folder.wipeData()
            let staging = try EngineProcess(.mock, dataDirectory: env.folder.staging)
            let made = Result { () throws -> (String, UInt64) in
                try env.withOwnClient(dataDirectory: env.folder.staging) { client -> (String, UInt64) in
                    let accepted = try client.computersSetup(name: "e2e-rebuilt", networkMode: .limited)
                    let id = try #require(accepted.computer)
                    func wait(_ state: ComputerState) throws {
                        let until = Date().addingTimeInterval(10)
                        while try client.computersGet(computer: id).state != state {
                            guard Date() < until else { throw E2EFailure("e2e-rebuilt is not \(state)") }
                            usleep(20_000)
                        }
                    }
                    try wait(.stopped)
                    _ = try client.computersStart(computer: id)
                    try wait(.running)
                    guard try staging.command("link \(id) \(url)") == "ok" else { throw E2EFailure("no link in the new history") }
                    let until = Date().addingTimeInterval(10)
                    while try client.linksListPending().isEmpty {
                        guard Date() < until else { throw E2EFailure("the new history's link never waited") }
                        usleep(20_000)
                    }
                    return (try client.snapshot().history, id)
                }
            }
            staging.terminate()
            let result = try made.get()
            try FileManager.default.moveItem(atPath: env.folder.staging, toPath: env.data)
            try env.startEngine()
            return result
        }

        /// W3-1. A view draws a link and a computer in one history, and its click reaches the
        /// store once the store shows the engine's next history, whose link and computer have the
        /// same numbers. The view passes the history it drew in, as the links' rows and the
        /// workspace's forms already keep it: the store must refuse to send the call. Before the
        /// fix the store sent it on the new history's connection, which approved a link the owner
        /// never saw, and dropped a computer the owner never picked.
        @MainActor @Test func wave3_1_anActionAskedInAHistoryBeforeIsNotSentInTheNextOne() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                #expect(try env.command("link \(main) https://auth.example.com/seen") == "ok")
                try await env.waitUntil("the link to show") { store.projection?.links.count == 1 }
                // What the row and the workspace hold when the owner clicks.
                let drawnIn = try env.projection.history
                let link = try #require(try env.projection.links.first).id

                let (newHistory, rebuilt) = try Self.rebuild(env, linkURL: "https://never-shown.example/oauth")
                #expect(rebuilt == main)
                try await env.waitUntil("the store to show the new history and its link") {
                    store.connectionState == .live && store.projection?.history == newHistory
                        && store.projection?.links.count == 1
                }
                let newLink = try #require(try env.projection.links.first)
                #expect(newLink.id == link, "the new history's link has another number")

                let approved = await store.submitAnswered(.approveLink(link: link), history: drawnIn)
                let dropped = await store.submitAnswered(.drop(computer: main), history: drawnIn)
                #expect(approved == nil, "an approval given in the history before was sent in the new one")
                #expect(dropped == nil, "a drop asked in the history before was sent in the new one")
                #expect(store.toasts.items.contains { $0.message == UserText.otherHistory }, "\(store.toasts.items.map(\.message))")

                // The engine still holds the new history's link, waiting, and its computer.
                try await Task.sleep(for: .milliseconds(300))
                let engineNow = try env.withOwnClient { try $0.snapshot() }
                #expect(engineNow.history == newHistory)
                #expect(engineNow.links.map(\.url) == ["https://never-shown.example/oauth"], "the link was answered")
                #expect(engineNow.computer(rebuilt) != nil, "the new history's computer was dropped")

                // The same calls, asked in the history shown, are sent.
                try await env.act(.denyLink(link: newLink.id), "deny the new link") { store.projection?.links.isEmpty == true }
                #expect(await store.submitAnswered(.stop(computer: rebuilt), history: newHistory) != nil)
            }
        }

        /// The engine is killed with SIGKILL and started again on new data, three times, while
        /// the store follows it and another task reads records, hosts and receipts, exports and
        /// acts without pause. The process never crashes, every action resolves, the store ends
        /// on the engine's own state with nothing read in an older history, and the library
        /// stops with nothing left open (`E2EEnvironment.run`).
        @MainActor @Test func killedAndRebuiltWhileTheStoreWorks() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let first = try await env.setUp("e2e-main")
                _ = try await env.checkpoint(first, label: "first")
                let histories = HistoryLog()
                histories.add(try env.projection.history)

                let work = WorkerState()
                let worker = Task { @MainActor in
                    while work.on {
                        if work.paused {
                            try? await Task.sleep(for: .milliseconds(10))
                            continue
                        }
                        work.busy = true
                        defer { work.busy = false }
                        work.rounds += 1
                        let rounds = work.rounds
                        guard let c = store.projection?.computers.first?.id else {
                            try? await Task.sleep(for: .milliseconds(10))
                            continue
                        }
                        let history = store.projection?.history
                        switch rounds % 6 {
                        case 0: _ = await store.loadRecords(computer: c, full: true)
                        case 1: _ = await store.loadHosts(computer: c)
                        case 2: _ = await store.loadReceipts(ReceiptQueryKey(computer: c))
                        case 3:
                            if let cp = store.projection?.computer(c)?.lastCheckpoint {
                                _ = await store.exportReceipt(cp, format: .jsonl)
                            }
                        case 4: _ = await store.submitAnswered(.createCheckpoint(computer: c, name: "w\(rounds)"), history: history)
                        default: _ = await store.submitAnswered(.allowHost(computer: c, host: "h\(rounds).example.com"), history: history)
                        }
                        await Task.yield()
                    }
                }

                for round in 0..<3 {
                    try await Task.sleep(for: .milliseconds(150))
                    env.killEngine()
                    try env.folder.wipeData()
                    try env.startEngine()
                    let before = histories.all
                    try await env.waitUntil("the store to follow the engine's new history \(round)") {
                        store.connectionState == .live
                            && store.projection.map { !before.contains($0.history) } == true
                    }
                    histories.add(try env.projection.history)
                    // The test's own actions check what they made: the worker waits meanwhile.
                    work.paused = true
                    try await env.waitUntil("the worker to pause") { !work.busy }
                    let c = try await env.setUp("e2e-\(round)")
                    _ = try await env.checkpoint(c, label: "r\(round)")
                    work.paused = false
                }
                work.on = false
                await worker.value
                #expect(work.rounds > 20, "the worker barely ran: \(work.rounds) rounds")

                try await env.waitUntil("every action to resolve") { store.actions.isEmpty }
                let engineState = try env.withOwnClient { try $0.snapshot() }
                try await env.waitUntil("the store to show the engine's state") {
                    store.projection?.history == engineState.history && store.projection?.seq ?? 0 >= engineState.seq
                }
                let now = try env.projection
                let present = Set(now.computers.map(\.id))
                #expect(Set(store.checkpointsByComputer.keys).isSubset(of: present))
                #expect(Set(store.hostsByComputer.keys).isSubset(of: present))
                for (c, state) in store.checkpointsByComputer {
                    guard let rows = state.value else { continue }
                    let engineRows = try env.withOwnClient { try $0.checkpointsList(computer: c) }
                    #expect(Set(rows.map(\.id)).isSubset(of: Set(engineRows.map(\.id))), "checkpoints of another history are kept")
                }
                for (_, state) in store.recordsByComputer {
                    for line in state.value?.lines ?? [] {
                        if case .engineEvent(_, let h) = line.source { #expect(h == now.history, "a line of an older history is shown") }
                    }
                }
                #expect(store.historyEntries.allSatisfy { $0.id.hasPrefix(now.history + ":") }, "History holds an older history")
                let broken = [SiloErrorCode.protocolViolation, .invalidBuffer, .invalidArgument, .leftOpen].map(\.userMessage)
                #expect(!store.toasts.items.contains { broken.contains($0.message) }, "\(store.toasts.items.map(\.message))")
            }
        }

        /// A secret sent by the store, taken and then refused as a name already used: once each
        /// call ends, no copy of its value is left anywhere in this process's writable memory, and
        /// none is in the engine's files or output. The search first finds the value where it is.
        @MainActor @Test(.disabled(if: underASanitizer, "a sanitizer's shadow memory makes the search too slow")) func noCopyOfASecretIsLeftAfterTheStoreSendsIt() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                for (n, name) in ["scan-token", "scan-token"].enumerated() {
                    let masked = (0..<48).map { _ in UInt8.random(in: 0...255) }
                    let mask = (0..<48).map { _ in UInt8.random(in: 1...255) }
                    let value = SecretBytes(count: 48)
                    value.withMutableBytes { out in for i in 0..<48 { out[i] = masked[i] ^ mask[i] } }
                    let held = value.withUnsafeBytes { $0 }
                    func copies(excluding extra: [UnsafeRawBufferPointer]) -> Int {
                        let needle = UnsafeMutableRawBufferPointer.allocate(byteCount: 48, alignment: 1)
                        defer {
                            memset_s(needle.baseAddress!, 48, 0, 48)
                            needle.deallocate()
                        }
                        for i in 0..<48 { needle[i] = masked[i] ^ mask[i] }
                        return copiesInOwnMemory(of: UnsafeRawBufferPointer(needle), excluding: extra + [UnsafeRawBufferPointer(needle)])
                    }
                    #expect(copies(excluding: []) == 1, "the search did not find the value where it is")
                    let id = await store.submitAnswered(.addSecret(name: name, allowedHosts: ["api.example.com"], value: value))
                    #expect(id != nil)
                    try await env.waitUntil("the add to resolve") { !store.actions.underWay.contains { $0.id == id } }
                    #expect(value.isWiped)
                    #expect(copies(excluding: [held]) == 0, "a copy of the value is left in the process (call \(n))")
                }
                #expect(env.store.projection?.secrets.count == 1)
            }
        }
    }
}

/// Whether the worker of a test still runs, and how many rounds it made.
@MainActor
final class WorkerState {
    var on = true
    var paused = false
    var busy = false
    var rounds = 0
}

/// The histories a test saw, in order.
final class HistoryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func add(_ h: String) { lock.withLock { items.append(h) } }
    var all: [String] { lock.withLock { items } }
}
