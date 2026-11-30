import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// The protocol of the `## Protocol model` notes of `plan/views/features/mac-app.md`, checked on
// the real store against `FakeEngine`. Each row of its table has a test below, and the seeded
// model-based test runs every fault in random order, checking every row after every step.

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// A store following a fake engine, and every projection and connection state it showed.
@MainActor
final class Harness {
    let engine = FakeEngine()
    let store: SiloStore
    private(set) var shownStates: [ConnectionState] = []
    private(set) var shownCount = 0
    /// Each projection shown that was not a state the engine had, or went back within a history.
    private(set) var violations: [String] = []
    private var last: ClientProjection?

    init(
        followTimeoutMs: Int32 = 25,
        backoff: ReconnectPolicy = ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)),
        defaults: UserDefaults? = nil
    ) {
        let engine = engine
        store = SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try engine.connect() },
            followTimeoutMs: followTimeoutMs, reconnectBackoff: backoff, defaults: defaults)
        store.projectionObserver = { [unowned self] p in
            shownCount += 1
            engine.noteShown(p)
            // AppShowsOnlyRealStates and NeverAheadOfEngine: every projection shown is a whole
            // state the engine had, at an event it had reached.
            if !engine.hadState(p) { violations.append("shown \(p.history):\(p.seq), a state the engine never had") }
            // NeverAheadOfEngine: within one history the event number never goes back.
            if let last, last.history == p.history, p.seq < last.seq {
                violations.append("went back from \(last.seq) to \(p.seq)")
            }
            last = p
        }
        store.connectionObserver = { [unowned self] s in shownStates.append(s) }
    }

    func start() async throws {
        store.start()
        try await converge("first sync")
    }

    var converged: Bool {
        store.connectionState == .live && store.projection == engine.currentState
    }

    /// EventuallyConverges: the store is live and shows the engine's state.
    func converge(_ what: String, timeout: Duration = .seconds(5)) async throws {
        try await eventually(what, timeout: timeout) { self.converged }
    }

    func eventually(_ what: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now > deadline {
                throw TimedOut(description: "\(what): store \(store.connectionState) at \(store.projection.map { "\($0.history):\($0.seq)" } ?? "none"), engine at \(engine.currentState.seq)")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Every rule of the protocol that holds whenever the store is converged.
    func checkConverged() {
        #expect(violations.isEmpty, "\(violations)")
        let running = Set(engine.runningOps)
        for action in store.pendingActions {
            switch action.phase {
            case .waitingOp(let op):
                // NoStuckCompletedOp: an action waits only on an operation still running.
                #expect(running.contains(op), "action \(action.id) waits on op \(op), which is not running")
                #expect(store.completedOpsInHistory[op] == nil, "action waits on op \(op), which finished")
            case .unknownOutcome:
                // ClientMutationLost: resolved by the whole state read since.
                Issue.record("action \(action.id) still unknown after a whole state read")
            case .sending:
                Issue.record("action \(action.id) still sending after its call returned")
            }
        }
        checkCaches()
    }

    /// AuxCacheMatchesHistory: every read kept is of the history shown.
    func checkCaches() {
        guard let p = store.projection else { return }
        if let status = store.engineStatus.value {
            #expect(status.history == p.history, "engine status of \(status.history) kept in \(p.history)")
        }
        for (c, head) in store.recordHeadByComputer {
            if let head = head.value {
                #expect(head.hash.hasPrefix(p.history), "record head of computer \(c) from another history")
            }
        }
        let generation = engine.generation
        for (c, rows) in store.checkpointsByComputer {
            for row in rows.value ?? [] {
                #expect(row.id >> 32 == generation, "checkpoint \(row.id) of computer \(c) from another history")
            }
        }
    }

    func stop() async {
        await store.stop()
        #expect(engine.openClients == 0, "a connection was left open")
    }
}

// ---------------------------------------------------------------------------------------------
// The reducer
// ---------------------------------------------------------------------------------------------

@Suite struct ProjectionReducerTests {
    /// The answers of a real engine (`SiloClientTests/Fixtures`): its events, applied to its
    /// snapshot, give the state it handed out.
    @Test func realEventsAppliedToARealSnapshotGiveTheEnginesState() throws {
        var p = ClientProjection(try Wire.fixtureProjection("snapshot_empty.json"))
        for i in 1...4 {
            p = try SiloProjectionReducer.apply(try Wire.fixtureEvents("follow_events_\(i).json"), to: p)
        }
        #expect(p.seq == 11)
        #expect(p.computers.isEmpty && p.operations.isEmpty)
        #expect(p.secrets == [.init(id: 1, name: "github", hosts: ["api.github.com"])])

        // Events 12 and 13 were not kept as files; the engine's snapshot at 13 goes on from there.
        let after = ClientProjection(try Wire.fixtureProjection("snapshot_after.json"))
        #expect(after.secrets == p.secrets && after.computers == p.computers)
        var q = try SiloProjectionReducer.apply(try Wire.fixtureEvents("follow_events_5.json"), to: after)
        #expect(q.operations.map(\.kind) == [.deleteSecret])
        q = try SiloProjectionReducer.apply(try Wire.fixtureEvents("follow_events_6.json"), to: q)
        #expect(q.seq == 17 && q.secrets.isEmpty && q.operations.isEmpty)
    }

    /// A dropped computer's operation stays until it finishes, as in `projection.zig`: the real
    /// engine sends `computer_dropped` before the setup's `operation_finished`.
    @Test func aDroppedComputersOperationStaysUntilItFinishes() throws {
        let start = ClientProjection(try Wire.fixtureProjection("snapshot_empty.json"))
        let events = try Wire.fixtureEvents("follow_events_1.json") + Wire.fixtureEvents("follow_events_2.json")
        var p = start
        try SiloProjectionReducer.apply(events[0], to: &p)
        try SiloProjectionReducer.apply(events[1], to: &p)
        try SiloProjectionReducer.apply(events[2], to: &p)
        #expect(p.computers.isEmpty)
        #expect(p.operations.map(\.id) == [1])
        try SiloProjectionReducer.apply(events[3], to: &p)
        #expect(p.operations.isEmpty)
    }

    static let h = Wire.historyHex(7)

    /// One event of each of the 22 kinds, each with what it must change.
    @Test func everyEventKindChangesWhatProjectionZigChanges() throws {
        var covered = Set<SiloEventKind>()
        var p = ClientProjection(history: Self.h, seq: 0)
        func step(_ kind: SiloEventKind, _ data: [String: Any], ends: Bool = true) throws {
            let r = Wire.record(p.seq + 1, ends: ends, kind, data)
            try SiloProjectionReducer.apply(r, to: &p)
            covered.insert(kind)
        }

        try step(.sessionRegistered, ["session": 1])
        try step(.computerAdded, [
            "computer": 1, "name": "dev-box", "role": "main", "state": "setting_up", "network_mode": "open",
            "parent_checkpoint": NSNull(), "op": NSNull(),
        ])
        #expect(p.computers == [.init(id: 1, name: "dev-box", role: .main, state: .settingUp, networkMode: .open)])
        try step(.operationStarted, ["op": 10, "computer": 1, "kind": "setup", "holds_computer": true])
        #expect(p.computer(1)?.op == 10 && p.operations == [.init(id: 10, computer: 1, kind: .setup)])
        try step(.operationStarted, ["op": 11, "computer": 1, "kind": "set_mode", "holds_computer": false])
        #expect(p.computer(1)?.op == 10, "an operation that does not hold the computer leaves its op")
        try step(.computerState, ["computer": 1, "state": "stopped"])
        #expect(p.computer(1)?.state == .stopped)
        try step(.operationFinished, ["op": 11, "outcome": ["kind": "done"]])
        #expect(p.computer(1)?.op == 10, "finishing another operation leaves the computer's op")
        try step(.operationFinished, ["op": 10, "outcome": ["kind": "failed", "data": "driver_failed"]])
        #expect(p.computer(1)?.op == nil && p.operations.isEmpty)
        try step(.computerCheckpoint, ["computer": 1, "checkpoint": 5, "parent": NSNull()])
        #expect(p.computer(1)?.lastCheckpoint == 5)
        try step(.networkMode, ["computer": 1, "mode": "limited"])
        #expect(p.computer(1)?.networkMode == .limited)
        try step(.hostAllowed, ["computer": 1, "host": "api.github.com"])
        try step(.hostAllowed, ["computer": 1, "host": "pypi.org"])
        #expect(p.computer(1)?.hosts == ["api.github.com", "pypi.org"])
        try step(.hostRevoked, ["computer": 1, "host": "api.github.com"])
        #expect(p.computer(1)?.hosts == ["pypi.org"])
        try step(.secretAdded, ["secret": 2, "name": "github"], ends: false)
        try step(.secretHost, ["secret": 2, "host": "api.github.com"])
        #expect(p.secrets == [.init(id: 2, name: "github", hosts: ["api.github.com"])])
        try step(.secretAttached, ["secret": 2, "computer": 1, "env_var": "GITHUB_TOKEN"])
        #expect(p.attachments.map(\.envVar) == ["GITHUB_TOKEN"])
        try step(.secretDetached, ["secret": 2, "computer": 1])
        #expect(p.attachments.isEmpty)
        try step(.secretAttached, ["secret": 2, "computer": 1, "env_var": "GITHUB_TOKEN"])
        try step(.secretDeleted, ["secret": 2])
        #expect(p.secrets.isEmpty && p.attachments.isEmpty, "deleting a secret removes its attachments")
        try step(.linkRequested, ["id": 3, "computer": 1, "url": "https://x.example/a", "callback_port": 8400, "requested_awake_ns": 9])
        #expect(p.links.map(\.id) == [3])
        try step(.linkResolved, ["link": 3, "outcome": "approved"])
        #expect(p.links.isEmpty)
        try step(.portOpening, ["id": 4, "computer": 1, "guest_port": 3000, "host_port": 41000, "kind": "forward", "state": "opening"])
        try step(.portState, ["port": 4, "state": "open"])
        #expect(p.ports.map(\.state) == [.open])
        try step(.portClosed, ["port": 4])
        #expect(p.ports.isEmpty)
        try step(.callRefused, ["session": 1, "number": 3, "code": "operation_under_way"])

        // A drop removes the computer's attachments, links and ports, and leaves its operations.
        try step(.secretAdded, ["secret": 6, "name": "npm"])
        try step(.secretAttached, ["secret": 6, "computer": 1, "env_var": "NPM_TOKEN"])
        try step(.linkRequested, ["id": 7, "computer": 1, "url": "https://x.example/b", "callback_port": NSNull(), "requested_awake_ns": 9])
        try step(.portOpening, ["id": 8, "computer": 1, "guest_port": 22, "host_port": 41001, "kind": "forward", "state": "opening"])
        try step(.operationStarted, ["op": 12, "computer": 1, "kind": "drop", "holds_computer": true])
        try step(.computerDropped, ["computer": 1])
        #expect(p.computers.isEmpty && p.attachments.isEmpty && p.links.isEmpty && p.ports.isEmpty)
        #expect(p.operations.map(\.id) == [12])
        try step(.operationFinished, ["op": 12, "outcome": ["kind": "done"]])
        #expect(p.operations.isEmpty && p.secrets.map(\.id) == [6])
        try step(.sessionEvicted, ["session": 1])

        #expect(covered == Set(SiloEventKind.allCases), "not covered: \(Set(SiloEventKind.allCases).subtracting(covered))")
        #expect(SiloEventKind.allCases.count == 22)
    }

    @Test func anEventThatDoesNotFollowIsAGap() {
        let p = ClientProjection(history: Self.h, seq: 4)
        #expect(throws: SiloProjectionReducer.Failure.gap(expected: 5, got: 6)) {
            try SiloProjectionReducer.apply([Wire.record(6, ends: true, .sessionRegistered, ["session": 1])], to: p)
        }
        #expect(throws: SiloProjectionReducer.Failure.gap(expected: 5, got: 4)) {
            try SiloProjectionReducer.apply([Wire.record(4, ends: true, .sessionRegistered, ["session": 1])], to: p)
        }
        let top = ClientProjection(history: Self.h, seq: .max)
        #expect(throws: SiloProjectionReducer.Failure.self) {
            try SiloProjectionReducer.apply([Wire.record(0, ends: true, .sessionRegistered, ["session": 1])], to: top)
        }
    }

    /// Every event that names a row fails on a projection without it, as `UnknownRow`.
    @Test func everyEventNamingAMissingRowFails() {
        let p = ClientProjection(history: Self.h, seq: 0)
        let cases: [(SiloEventKind, [String: Any])] = [
            (.computerState, ["computer": 9, "state": "running"]),
            (.computerDropped, ["computer": 9]),
            (.computerCheckpoint, ["computer": 9, "checkpoint": 1, "parent": NSNull()]),
            (.networkMode, ["computer": 9, "mode": "closed"]),
            (.hostAllowed, ["computer": 9, "host": "a.example"]),
            (.hostRevoked, ["computer": 9, "host": "a.example"]),
            (.secretHost, ["secret": 9, "host": "a.example"]),
            (.secretDetached, ["secret": 9, "computer": 9]),
            (.secretDeleted, ["secret": 9]),
            (.linkResolved, ["link": 9, "outcome": "denied"]),
            (.portState, ["port": 9, "state": "open"]),
            (.portClosed, ["port": 9]),
            (.operationStarted, ["op": 1, "computer": 9, "kind": "start", "holds_computer": true]),
            (.operationFinished, ["op": 9, "outcome": ["kind": "done"]]),
        ]
        for (kind, data) in cases {
            #expect(throws: SiloProjectionReducer.Failure.unknownRow(seq: 1, kind: kind)) {
                try SiloProjectionReducer.apply([Wire.record(1, ends: true, kind, data)], to: p)
            }
        }
    }

    /// A batch applies whole or not at all, and only when its last event ends an input.
    @Test func aBatchAppliesWholeOrNotAtAll() throws {
        let p = ClientProjection(history: Self.h, seq: 0)
        let added = Wire.record(1, ends: false, .secretAdded, ["secret": 1, "name": "a"])
        #expect(throws: SiloProjectionReducer.Failure.partialInput(lastSeq: 1)) {
            try SiloProjectionReducer.apply([added], to: p)
        }
        let bad = Wire.record(2, ends: true, .secretHost, ["secret": 2, "host": "a.example"])
        #expect(throws: SiloProjectionReducer.Failure.unknownRow(seq: 2, kind: .secretHost)) {
            try SiloProjectionReducer.apply([added, bad], to: p)
        }
        let good = Wire.record(2, ends: true, .secretHost, ["secret": 1, "host": "a.example"])
        let q = try SiloProjectionReducer.apply([added, good], to: p)
        #expect(q.seq == 2 && q.secrets.first?.hosts == ["a.example"])
        #expect(try SiloProjectionReducer.apply([], to: p) == p)
    }
}

// ---------------------------------------------------------------------------------------------
// The store, one rule at a time
// ---------------------------------------------------------------------------------------------

@MainActor
@Suite(.serialized) struct StoreStateMachineTests {
    /// Sets up one stopped computer through the store.
    func computer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.perform(.setUpComputer(name: name, networkMode: .open))
        h.engine.autoFinish = false
        try await h.converge("setup of \(name)")
        guard let c = h.store.projection?.computers.first(where: { $0.name == name })?.id else {
            throw TimedOut(description: "no computer \(name)")
        }
        return c
    }

    @Test func connectsReadsTheWholeStateAndGoesLive() async throws {
        let h = Harness()
        try await h.start()
        #expect(h.shownStates.first == .syncing)
        #expect(h.store.epoch >= 2)
        #expect(h.store.connectionState.isLive)
        h.checkConverged()
        await h.stop()
    }

    /// AppShowsOnlyRealStates: an action changes nothing shown; only the engine's events do.
    @Test func anActionNeverChangesTheShownState() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let before = h.store.projection
        h.engine.holdReads = false
        let id = await h.store.perform(.start(computer: c))
        guard let id, let action = h.store.pendingActions.first(where: { $0.id == id }) else {
            Issue.record("the action resolved before its operation finished")
            return
        }
        guard case .waitingOp(let op) = action.phase else {
            Issue.record("phase \(action.phase)")
            return
        }
        try await h.converge("start accepted")
        // The engine says `starting`; the app never shows `running` before the engine does.
        #expect(h.store.projection?.computer(c)?.state == .starting)
        #expect(before?.computer(c)?.state == .stopped)
        h.engine.finish(op)
        try await h.converge("start finished")
        #expect(h.store.projection?.computer(c)?.state == .running)
        #expect(h.store.pendingActions.isEmpty)
        #expect(h.violations.isEmpty, "\(h.violations)")
        await h.stop()
    }

    /// NoStuckCompletedOp: `follow` delivers the operation's end before the call returns; the
    /// action resolves the moment the call returns.
    @Test func anOperationFinishedBeforeItsCallReturnedResolvesAtOnce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked { h.engine.armFollowBeatsAccepted = true }
        await h.store.perform(.setNetworkMode(computer: c, mode: .closed))
        #expect(h.store.pendingActions.isEmpty)
        #expect(h.store.projection?.computer(c)?.networkMode == .closed)
        #expect(h.store.completedOpsInHistory.values.contains(.done))

        // The same race with a failure shows the failure.
        h.engine.locked {
            h.engine.armFollowBeatsAccepted = true
            h.engine.autoOutcome = .failed(.driverFailed)
        }
        await h.store.perform(.allowHost(computer: c, host: "api.github.com"))
        #expect(h.store.pendingActions.isEmpty)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.driverFailed.userMessage)
        h.checkConverged()
        await h.stop()
    }

    /// An accepted call that started nothing, or no operation, resolves at once.
    @Test func anUnchangedOrOperationlessCallResolvesAtOnce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.perform(.setNetworkMode(computer: c, mode: .open))
        #expect(h.store.pendingActions.isEmpty)
        let value = SecretBytes(copying: Array("value".utf8))
        await h.store.perform(.addSecret(name: "github", allowedHosts: ["api.github.com"], value: value))
        #expect(h.store.pendingActions.isEmpty)
        #expect(value.isWiped)
        let toast = h.store.toasts.items.last
        #expect(toast?.kind == .success)
        #expect(toast?.detail?.text.hasPrefix("silo-secret-") == true)
        try await h.converge("secret added")
        #expect(h.store.projection?.secrets.map(\.name) == ["github"])
        await h.stop()
    }

    /// ExternalStartOp / ClientMutationRefused: another client holds the computer; the app's
    /// call is refused, resolves at once, says why, and changes nothing shown.
    @Test func aRefusedCallResolvesAtOnceAndChangesNothing() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.lifecycle(c, .start) }
        try await h.converge("the other client's start")
        let shown = h.store.projection
        await h.store.perform(.drop(computer: c))
        #expect(h.store.pendingActions.isEmpty)
        #expect(h.store.toasts.items.last?.kind == .error)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.operationUnderWay.userMessage)
        try await h.converge("after the refusal")
        // Only the refusal's own event came: the state is what it was.
        var expected = shown
        expected?.seq = h.engine.currentState.seq
        #expect(h.store.projection == expected)
        await h.stop()
    }

    /// EngineCrash / ClientMutationLost: the call's outcome is unknown; the action says so,
    /// the store reads the whole state again, and the action resolves once it lands.
    @Test func aLostCallIsUnknownUntilTheWholeStateIsReadAgain() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let epoch = h.store.epoch
        h.engine.locked { h.engine.armOutcomeUnknown = true }
        let id = await h.store.perform(.createCheckpoint(computer: c))
        if let action = h.store.pendingActions.first(where: { $0.id == id }) {
            #expect(action.phase == .unknownOutcome)
        }
        #expect(h.store.toasts.items.last?.kind == .warning)
        #expect(h.store.epoch > epoch)
        try await h.converge("after the lost call")
        #expect(h.store.pendingActions.isEmpty)
        #expect(h.shownStates.contains(.resyncing(reason: .outcomeUnknown)))
        // The call did reach the engine: its operation shows.
        #expect(h.store.projection?.computer(c)?.op != nil)
        await h.stop()
    }

    /// EngineCrash: the connection drops, waiting actions become unknown, the store connects
    /// again once the engine is back and converges.
    @Test func aCrashedEngineIsFollowedAgainOnceItIsBack() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.perform(.start(computer: c))
        #expect(h.store.pendingActions.first?.phase != nil)
        h.engine.crash()
        try await h.eventually("disconnected") {
            if case .disconnected = h.store.connectionState { return true }
            return false
        }
        #expect(h.store.pendingActions.allSatisfy { $0.phase == .unknownOutcome })
        // Nothing can be sent while disconnected; a secret's value is still wiped.
        let value = SecretBytes(copying: Array("v".utf8))
        #expect(await h.store.perform(.addSecret(name: "x", allowedHosts: ["a.example"], value: value)) == nil)
        #expect(value.isWiped)
        h.engine.restart()
        try await h.converge("after restart")
        #expect(h.shownStates.contains(.resyncing(reason: .reconnected)))
        #expect(h.store.pendingActions.isEmpty)
        h.checkConverged()
        await h.stop()
    }

    /// EngineRebuildNewHistory: a new history wipes everything read in the old one.
    @Test func aNewHistoryWipesEveryReadOfTheOldOne() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        await h.store.perform(.createCheckpoint(computer: c))
        h.engine.autoFinish = false
        try await h.converge("checkpoint")
        #expect(await h.store.loadCheckpoints(computer: c))
        #expect(await h.store.loadEngineStatus())
        #expect(await h.store.loadRecords(computer: c))
        await h.store.perform(.start(computer: c))
        #expect(!h.store.checkpointsByComputer.isEmpty && !h.store.pendingActions.isEmpty)
        #expect(!h.store.completedOpsInHistory.isEmpty && !h.store.historyEntries.isEmpty)
        let old = h.store.projection?.history
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(h.store.projection?.history != old)
        #expect(h.store.checkpointsByComputer.isEmpty && h.store.recordsByComputer.isEmpty)
        #expect(h.store.engineStatus == .idle && h.store.pendingActions.isEmpty)
        #expect(h.store.completedOpsInHistory.isEmpty)
        #expect(h.store.historyEntries.allSatisfy { $0.id.hasPrefix(h.engine.history) })
        h.checkConverged()
        await h.stop()
    }

    /// ClientFollowResync: events the engine could no longer hand out make it say RESYNC; the
    /// store reads the whole state again and converges.
    @Test func ringEvictionResyncsAndConverges() async throws {
        let h = Harness(followTimeoutMs: 200)
        try await h.start()
        let c = try await computer(h)
        h.engine.locked {
            h.engine.ringCapacity = 2
            for _ in 0..<6 {
                guard let i = h.engine.index(c) else { return }
                _ = i
                let l = h.engine.id()
                let row: [String: Any] = [
                    "id": l, "computer": c, "url": "https://example.com/a", "callback_port": NSNull(), "requested_awake_ns": 1,
                ]
                h.engine.state.links.append(Wire.decode(LinkRow.self, row))
                h.engine.input([(.linkRequested, row)])
            }
        }
        try await h.converge("after the burst")
        #expect(h.shownStates.contains(.resyncing(reason: .followResync)))
        #expect(h.store.projection?.links.count == 6)
        h.checkConverged()
        await h.stop()
    }

    /// The engine closes the app's session: the store connects again and reads the whole state.
    @Test func anEvictedSessionConnectsAgainAndResyncs() async throws {
        let h = Harness()
        try await h.start()
        h.engine.evictSessions()
        try await h.eventually("resyncing after eviction") {
            h.shownStates.contains(.resyncing(reason: .sessionEvicted))
        }
        try await h.converge("after eviction")
        h.checkConverged()
        await h.stop()
    }

    /// AuxCacheMatchesHistory: reads asked before a new history answer after it; none of their
    /// answers is kept.
    @Test func aSlowReadAcrossANewHistoryIsDropped() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        await h.store.perform(.createCheckpoint(computer: c))
        h.engine.autoFinish = false
        try await h.converge("checkpoint")
        h.engine.locked { h.engine.holdReads = true }
        let store = h.store
        let reads = Task { @MainActor in
            async let a = store.loadCheckpoints(computer: c)
            async let b = store.loadEngineStatus()
            async let d = store.loadRecordHead(computer: c)
            return await [a, b, d]
        }
        try await h.eventually("reads started") { h.store.checkpointsByComputer[c] == .loading }
        h.engine.rebuild()
        try await h.converge("new history")
        h.engine.locked { h.engine.holdReads = false }
        h.engine.releaseReads()
        #expect(await reads.value == [false, false, false])
        #expect(h.store.checkpointsByComputer[c] == nil)
        #expect(h.store.engineStatus == .idle)
        h.checkCaches()

        // The same within one history: a read that crosses a whole state read is dropped, and
        // shows as not loading any more.
        h.engine.locked { h.engine.holdReads = true }
        let again = Task { @MainActor in await store.loadEngineStatus() }
        try await h.eventually("read started") { h.store.engineStatus == .loading }
        h.engine.evictSessions()
        try await h.converge("after eviction")
        #expect(h.store.engineStatus == .idle)
        h.engine.locked { h.engine.holdReads = false }
        h.engine.releaseReads()
        #expect(await again.value == false)
        #expect(h.store.engineStatus == .idle)

        // Live and unchanged, a read is kept.
        #expect(await h.store.loadEngineStatus())
        #expect(h.store.engineStatus.value?.history == h.engine.history)
        await h.stop()
    }

    /// A read the engine cannot do yet shows as unsupported, never as empty data.
    @Test func unsupportedReadsShowAsUnsupported() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.loadSshInfo(computer: c)
        await h.store.loadDiff(DiffKey(computer: c, from: 1, to: 2))
        #expect(h.store.sshInfoByComputer[c] == .unsupported(SiloErrorCode.notSupportedInMvp.userMessage))
        #expect(h.store.diffCache[DiffKey(computer: c, from: 1, to: 2)] == .unsupported(SiloErrorCode.notSupportedInMvp.userMessage))
        await h.stop()
    }

    @Test func stopClosesTheConnectionAndWakesAWaitingFollow() async throws {
        let h = Harness(followTimeoutMs: 60_000)
        try await h.start()
        let clock = ContinuousClock()
        let started = clock.now
        await h.stop()
        #expect(clock.now - started < .seconds(5))
        #expect(!h.store.session.isRunning)
        if case .disconnected = h.store.connectionState {} else { Issue.record("still \(h.store.connectionState)") }
    }

    @Test func reconnectNowSkipsTheBackoff() async throws {
        let h = Harness(backoff: ReconnectPolicy(initial: .seconds(60), maximum: .seconds(60)))
        try await h.start()
        h.engine.crash()
        try await h.eventually("disconnected") {
            if case .disconnected = h.store.connectionState { return true }
            return false
        }
        h.engine.restart()
        h.store.reconnectNow()
        try await h.converge("reconnected at once", timeout: .seconds(10))
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // View models
    // -----------------------------------------------------------------------------------------

    @Test func peerTabsFollowTheComputersAndKeepTheirOrder() async throws {
        let suite = "silo.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { defaults.removePersistentDomain(forName: suite) }
        let h = Harness(defaults: defaults)
        try await h.start()
        let a = try await computer(h, "a")
        let b = try await computer(h, "b")
        let c = try await computer(h, "c")
        #expect(h.store.peerTabOrder == [a, b, c])
        h.store.movePeerTab(id: c, before: a)
        #expect(h.store.peerTabOrder == [c, a, b])
        h.store.movePeerTab(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(h.store.peerTabOrder == [a, b, c])
        h.store.movePeerTab(id: a, before: nil)
        #expect(h.store.peerTabOrder == [b, c, a])
        #expect((defaults.array(forKey: "silo.peerTabOrder") as? [NSNumber])?.map(\.uint64Value) == [b, c, a])
        h.engine.autoFinish = true
        await h.store.perform(.drop(computer: c))
        try await h.converge("drop")
        #expect(h.store.peerTabOrder == [b, a])
        await h.stop()

        let again = Harness(defaults: defaults)
        #expect(again.store.peerTabOrder == [b, a])
    }

    @Test func aForksParentIsFoundFromTheCheckpointsRead() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        await h.store.perform(.createCheckpoint(computer: c))
        try await h.converge("checkpoint")
        guard let cp = h.store.projection?.computer(c)?.lastCheckpoint else { throw TimedOut(description: "no checkpoint") }
        await h.store.perform(.fork(computer: c, checkpoint: cp, name: "try-bun"))
        try await h.converge("fork")
        guard let fork = h.store.projection?.computers.first(where: { $0.name == "try-bun" }) else {
            throw TimedOut(description: "no fork")
        }
        #expect(h.store.parentComputerId(for: fork) == nil)
        await h.store.loadCheckpoints(computer: c)
        #expect(h.store.parentComputerId(for: fork) == c)
        h.store.openReceipt(computer: fork.id, span: ReceiptSpan(from: cp, to: cp))
        #expect(h.store.activeView == .computer(fork.id) && !h.store.scope(of: fork.id).isLive)
        h.store.returnToLive(computer: fork.id)
        #expect(h.store.scope(of: fork.id) == .live)
        await h.stop()
    }

    /// History lists each engine event once, from the record once read, with only real calls
    /// as reverts.
    @Test func historyComesFromRealEventsWithRealReverts() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        await h.store.perform(.allowHost(computer: c, host: "api.github.com"))
        await h.store.perform(.setNetworkMode(computer: c, mode: .limited))
        await h.store.perform(.createCheckpoint(computer: c))
        try await h.converge("changes")
        guard let cp = h.store.projection?.computer(c)?.lastCheckpoint else { throw TimedOut(description: "no checkpoint") }
        await h.store.perform(.createCheckpoint(computer: c))
        await h.store.perform(.restoreCheckpoint(computer: c, checkpoint: cp))
        try await h.converge("restore")

        func check() {
            let entries = h.store.historyEntries
            let categories = Set(entries.map(\.category))
            #expect(categories.isSuperset(of: [.lifecycle, .boundary, .checkpoint, .restore]))
            #expect(Set(entries.map(\.id)).count == entries.count)
            #expect(entries.allSatisfy { $0.kind == .fact })
            let allowed = entries.first { $0.title.hasPrefix("Allowed api.github.com") }
            #expect(allowed?.revert == .revokeHost(computer: c, host: "api.github.com"))
            let mode = entries.first { $0.title.contains("to limited") }
            #expect(mode?.revert == .setNetworkMode(computer: c, mode: .open))
            let restore = entries.first { $0.category == .restore }
            #expect(restore?.title.contains("#\(cp)") == true)
            if case .restoreCheckpoint(let rc, _)? = restore?.revert { #expect(rc == c) } else { Issue.record("restore without revert") }
            // Newest first.
            let seqs = entries.map(\.eventSeq)
            #expect(seqs == seqs.sorted(by: >))
        }
        check()
        #expect(h.store.historyEntries.allSatisfy { $0.source == .liveEvent && $0.time == nil })
        await h.store.loadRecords(computer: c)
        check()
        #expect(h.store.historyEntries.filter { $0.computer == c }.allSatisfy { $0.time != nil })

        h.store.historyFilter = 999
        #expect(h.store.visibleHistory.isEmpty)
        h.store.historyFilter = nil

        // A revert is a real call: revoking the host takes it off the computer.
        guard let revoke = h.store.historyEntries.first(where: { $0.revert == .revokeHost(computer: c, host: "api.github.com") })?.revert else {
            throw TimedOut(description: "no revert")
        }
        await h.store.perform(revoke.action)
        try await h.converge("revoked")
        #expect(h.store.projection?.computer(c)?.hosts == [])
        #expect(!h.store.historyEntries.contains { $0.revert == .revokeHost(computer: c, host: "api.github.com") })
        await h.stop()
    }

    @Test func boundedCaches() {
        var log = RecordLog()
        let h = Wire.historyHex(1)
        func line(_ seq: UInt64) -> RecordLine {
            Wire.recordLine(seq: seq, history: h, eventSeq: seq, computer: 1, timeNs: 1_764_000_000_000_000_000 + Int64(seq),
                            kind: "tool_call", fields: [:], outside: "probe")
        }
        log.merge([line(3), line(1), line(2), line(2)])
        #expect(log.lines.map(\.seq) == [1, 2, 3])
        log.merge((1...UInt64(RecordLog.capacity + 5)).map(line))
        #expect(log.lines.count == RecordLog.capacity)
        #expect(log.lines.first?.seq == 6 && log.lines.last?.seq == UInt64(RecordLog.capacity + 5))

        var cache = LRUCache<Int, LoadState<Int>>(capacity: SiloStore.detailCacheCapacity)
        for i in 0..<100 { cache.set(i, .loaded(i)) }
        #expect(cache.count == 64 && cache[35] == nil && cache[36] == .loaded(36))
        cache.set(36, .loaded(-1))
        cache.set(100, .loaded(100))
        #expect(cache[36] == .loaded(-1) && cache[37] == nil)

        var toasts = ToastQueue()
        for i in 0..<9 { toasts.push(.info, "notice \(i)") }
        #expect(toasts.items.count == ToastQueue.capacity && toasts.items.first?.message == "notice 4")
    }

    @Test func exportResolvesTheLinksOfItsFolder() {
        #expect(SiloStore.resolvingParentLinks("/tmp/receipt.md") == "/private/tmp/receipt.md")
        #expect(SiloStore.resolvingParentLinks("/private/var/x/r.md").hasSuffix("/r.md"))
    }

    // -----------------------------------------------------------------------------------------
    // Model-based
    // -----------------------------------------------------------------------------------------

    /// Random histories of every fault of the protocol model against the real store, checking
    /// every row of its table after every step: the shown state is always one the engine had
    /// (`AppShowsOnlyRealStates`, `NeverAheadOfEngine`), the store converges after each step
    /// (`EventuallyConverges`), no action waits on a finished or lost operation
    /// (`NoStuckCompletedOp`), unknown and refused actions resolve (`ClientMutationLost`,
    /// `ClientMutationRefused`, `ActionsEventuallyResolve`), and no read of another history or
    /// epoch is kept (`AuxCacheMatchesHistory`).
    @Test(arguments: [UInt64(1), 2, 3, 4, 5, 6])
    func randomHistoriesKeepEveryRule(seed: UInt64) async throws {
        var rng = SplitMix64(seed: seed)
        let h = Harness()
        try await h.start()
        var counts: [String: Int] = [:]
        let steps = 70
        for step in 0..<steps {
            let name = try await randomStep(h, &rng)
            counts[name, default: 0] += 1
            do {
                try await h.converge("seed \(seed) step \(step) (\(name))")
            } catch {
                Issue.record("\(error)")
                break
            }
            h.checkConverged()
        }
        // ActionsEventuallyResolve: once every operation ends, nothing is pending.
        h.engine.finishAll()
        try await h.converge("seed \(seed): all finished")
        try await h.eventually("seed \(seed): nothing pending") { h.store.pendingActions.isEmpty }
        h.checkConverged()
        #expect(h.shownCount > 0)
        await h.stop()
        #expect(counts.count >= 8, "seed \(seed) ran only \(counts)")
    }

    private func randomStep(_ h: Harness, _ rng: inout SplitMix64) async throws -> String {
        let p = h.engine.currentState
        let computers = p.computers.map(\.id)
        let anyComputer = computers.isEmpty ? nil : computers[Int(rng.next() % UInt64(computers.count))]
        switch rng.next() % 16 {
        case 0, 1, 2, 3:
            guard let action = randomAction(p, anyComputer, &rng) else {
                await h.store.perform(.setUpComputer(name: "c\(rng.next() % 1000)", networkMode: .limited))
                return "setup"
            }
            await h.store.perform(action)
            return "action"
        case 4:
            guard let action = randomAction(p, anyComputer, &rng) else { return "none" }
            h.engine.locked { h.engine.armFollowBeatsAccepted = true }
            await h.store.perform(action)
            h.engine.locked { h.engine.armFollowBeatsAccepted = false }
            return "follow-beats-accepted"
        case 5:
            guard let action = randomAction(p, anyComputer, &rng) else { return "none" }
            h.engine.locked { h.engine.armOutcomeUnknown = true }
            await h.store.perform(action)
            h.engine.locked { h.engine.armOutcomeUnknown = false }
            return "outcome-unknown"
        case 6, 7:
            guard let c = anyComputer else { return "none" }
            _ = try? h.engine.mutate(nil) { e throws(SiloError) in
                switch rng.next() % 3 {
                case 0: try e.lifecycle(c, .start)
                case 1: try e.allowHost(c, "h\(rng.next() % 4).example")
                default: try e.createCheckpoint(c)
                }
            }
            return "external"
        case 8, 9:
            let running = h.engine.runningOps
            guard !running.isEmpty else { return "none" }
            let op = running[Int(rng.next() % UInt64(running.count))]
            h.engine.finish(op, outcome: rng.next() % 4 == 0 ? .failed(.driverFailed) : .done)
            return "finish"
        case 10:
            h.engine.crash()
            try await h.eventually("disconnected") {
                if case .disconnected = h.store.connectionState { return true }
                return false
            }
            h.engine.restart()
            return "crash-restart"
        case 11:
            h.engine.rebuild()
            return "rebuild"
        case 12:
            h.engine.evictSessions()
            return "evict"
        case 13:
            h.engine.locked {
                h.engine.ringCapacity = 1
                for _ in 0..<3 {
                    let s = h.engine.id()
                    h.engine.state.secrets.append(.init(id: s, name: "burst\(s)", hosts: []))
                    h.engine.input([(.secretAdded, ["secret": s, "name": "burst\(s)"])])
                }
                h.engine.ringCapacity = 4_096
            }
            return "ring-burst"
        case 14:
            guard let c = anyComputer else { return "none" }
            h.engine.locked { h.engine.holdReads = true }
            let store = h.store
            let reads = Task { @MainActor in
                async let a = store.loadCheckpoints(computer: c)
                async let b = store.loadEngineStatus()
                async let d = store.loadRecordHead(computer: c)
                _ = await (a, b, d)
            }
            try await Task.sleep(for: .milliseconds(3))
            if rng.next() % 2 == 0 { h.engine.rebuild() } else { h.engine.evictSessions() }
            try await h.converge("after the change under slow reads")
            h.engine.locked { h.engine.holdReads = false }
            h.engine.releaseReads()
            await reads.value
            return "slow-reads"
        default:
            guard let c = anyComputer else { return "none" }
            await h.store.loadCheckpoints(computer: c)
            await h.store.loadEngineStatus()
            await h.store.loadRecordHead(computer: c)
            await h.store.loadRecords(computer: c)
            return "reads"
        }
    }

    private func randomAction(_ p: ClientProjection, _ c: UInt64?, _ rng: inout SplitMix64) -> UserAction? {
        guard let c, let row = p.computer(c) else { return nil }
        let secret = p.secrets.first?.id
        switch rng.next() % 14 {
        case 0: return .start(computer: c)
        case 1: return .stop(computer: c)
        case 2: return .setNetworkMode(computer: c, mode: NetworkMode.allCases[Int(rng.next() % 3)])
        case 3: return .allowHost(computer: c, host: "h\(rng.next() % 4).example")
        case 4: return row.hosts.first.map { .revokeHost(computer: c, host: $0) } ?? .allowHost(computer: c, host: "x.example")
        case 5: return .addSecret(name: "s\(rng.next() % 5)", allowedHosts: ["a.example"], value: SecretBytes(copying: [1, 2, 3]))
        case 6: return secret.map { .attachSecret(secret: $0, computer: c, envVar: "TOKEN") } ?? .createCheckpoint(computer: c, name: nil)
        case 7: return secret.map { .detachSecret(secret: $0, computer: c) } ?? .createCheckpoint(computer: c, name: nil)
        case 8: return .createCheckpoint(computer: c, name: nil)
        case 9:
            guard let cp = row.lastCheckpoint else { return .createCheckpoint(computer: c, name: "first") }
            return rng.next() % 2 == 0 ? .restoreCheckpoint(computer: c, checkpoint: cp) : .fork(computer: c, checkpoint: cp, name: "f\(rng.next() % 100)")
        case 10: return .openPort(computer: c, guestPort: UInt16(3000 + rng.next() % 3), kind: .forward)
        case 11: return p.ports.first.map { .closePort(port: $0.id) } ?? .drop(computer: c)
        case 12: return p.links.first.map { rng.next() % 2 == 0 ? .approveLink(link: $0.id) : .denyLink(link: $0.id) } ?? .stop(computer: c)
        default: return secret.map { .deleteSecret(secret: $0) } ?? .drop(computer: c)
        }
    }
}

/// A small seeded generator, so a failing history can be run again.
struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
