import Foundation
import Observation
import SiloClient
import Testing

@testable import SiloAppCore

// The protocol of the `## Protocol model` notes of `plan/views/features/mac-app.md`, checked on
// the real store against `FakeEngine`: the store's model, and the model of one handle pinned to
// the history it opened on (`ClientHistoryPinning`). Each row of their tables has a test below,
// and the seeded model-based test runs every fault in random order, checking every row after
// every step.

struct TimedOut: Error, CustomStringConvertible {
    let description: String
}

/// A store following a fake engine, and every projection and connection state it showed.
@MainActor
final class Harness {
    let engine: FakeEngine
    let store: SiloStore
    private(set) var shownStates: [ConnectionState] = []
    private(set) var shownCount = 0
    /// Each projection shown that was not a state the engine had, or went back within a history.
    private(set) var violations: [String] = []
    private var last: SiloProjection?

    init(
        engine: FakeEngine = FakeEngine(),
        followTimeoutMs: Int32 = 25,
        backoff: ReconnectPolicy = ReconnectPolicy(initial: .milliseconds(2), maximum: .milliseconds(20)),
        defaults: UserDefaults? = nil,
        tracer: AppTracer? = nil
    ) {
        self.engine = engine
        store = SiloStore(
            clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try engine.connect() },
            followTimeoutMs: followTimeoutMs, reconnectBackoff: backoff, defaults: defaults, tracer: tracer)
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
        store.connectionState == .live && store.projection == engine.currentProjection
    }

    /// EventuallyConverges: the store is live and shows the engine's state, and History, built
    /// off the main actor, holds it.
    func converge(_ what: String, timeout: Duration = .seconds(5)) async throws {
        try await eventually(what, timeout: timeout) { self.converged }
        await store.historySettled()
    }

    func eventually(_ what: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now > deadline {
                throw TimedOut(description: "\(what): store \(store.connectionState) at \(store.projection.map { "\($0.history):\($0.seq)" } ?? "none"), engine at \(engine.currentState.history):\(engine.currentState.seq)")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    var disconnected: Bool {
        if case .disconnected = store.connectionState { return true }
        return false
    }

    /// Every rule of the protocol that holds whenever the store is converged and no call is
    /// on its way.
    func checkConverged() {
        #expect(violations.isEmpty, "\(violations)")
        checkNoCrossHistoryMutation()
        let running = Set(engine.runningOps)
        for action in store.actions.underWay {
            let id = action.id.value
            switch action.phase {
            case .waitingOp(let op, _, _):
                // NoStuckCompletedOp: an action waits only on an operation still running.
                #expect(running.contains(op), "action \(id) waits on op \(op), which is not running")
                #expect(store.completedOpsInHistory[op] == nil, "action waits on op \(op), which finished")
            case .waitingState:
                // DoneMeansShown and EveryActionEnds: the state shown is the engine's, which holds it.
                Issue.record("action \(id) still waits for a state that holds it")
            case .unknownOutcome:
                // ClientMutationLost: settled by the connection made since.
                Issue.record("action \(id) still unknown on a new connection")
            case .sending:
                Issue.record("action \(id) still sending after its call returned")
            }
        }
        checkCaches()
    }

    /// NoCrossHistoryMutation: no call of the store was carried out in another history than the
    /// one its connection was opened in, the one the store showed when it was asked.
    func checkNoCrossHistoryMutation() {
        #expect(engine.crossHistoryCalls == 0, "a call was carried out in another history")
    }

    /// AuxCacheMatchesHistory and NoCrossHistoryReadCommit: every read kept is of the history
    /// shown.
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
        for (c, rows) in store.checkpointsByComputer {
            for row in rows.value ?? [] {
                // A checkpoint's id holds the number of the history it was taken in.
                #expect(Wire.historyHex(row.id >> 32) == p.history, "checkpoint \(row.id) of computer \(c) from another history")
            }
        }
        for (c, log) in store.recordsByComputer {
            for line in log.value?.lines ?? [] {
                if case .engineEvent(_, let h) = line.source {
                    #expect(h == p.history, "record line of computer \(c) from another history")
                }
            }
        }
        for line in store.engineRecord.value?.lines ?? [] {
            if case .engineEvent(_, let h) = line.source {
                #expect(h == p.history, "line of the engine's own record from another history")
            }
        }
    }

    func stop() async {
        engine.locked {
            engine.holdReads = false
            engine.holdRecordReads = false
            engine.holdActions = false
            engine.holdFollow = false
        }
        engine.releaseReads()
        engine.releaseActions()
        await store.stop()
        #expect(engine.openClients == 0, "a connection was left open")
        #expect(!store.session.isRunning)
    }
}

@MainActor
@Suite(.serialized) struct StoreStateMachineTests {
    /// Sets up one stopped computer through the store.
    func computer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        h.engine.autoFinish = false
        try await h.converge("setup of \(name)")
        guard let c = h.store.projection?.computers.first(where: { $0.name == name })?.id else {
            throw TimedOut(description: "no computer \(name)")
        }
        return c
    }

    func checkpoint(_ h: Harness, _ c: UInt64) async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        h.engine.autoFinish = false
        try await h.converge("checkpoint")
        guard let cp = h.store.projection?.computer(c)?.lastCheckpoint else { throw TimedOut(description: "no checkpoint") }
        return cp
    }

    func started(_ submission: Submission) throws -> ActionID {
        guard case .started(let id) = submission else { throw TimedOut(description: "not started: \(submission)") }
        return id
    }

    /// Waits until the engine accepted the call of action `id`, and returns the event number the
    /// store read right after the acceptance.
    func answered(_ h: Harness, _ id: ActionID) async throws -> UInt64 {
        try await h.eventually("answered") { underWayOf(h, id).map { $0.phase != .sending } ?? true }
        switch underWayOf(h, id)?.phase {
        case .waitingOp(_, _, let reaching?), .waitingState(_, let reaching?): return reaching
        default: throw TimedOut(description: "action \(id.value): \(String(describing: h.store.actions[id]))")
        }
    }

    /// Events the follower can no longer catch up with: the next `follow` says RESYNC.
    func ringBurst(_ h: Harness) {
        h.engine.locked {
            h.engine.ringCapacity = 1
            for _ in 0..<3 {
                let s = h.engine.id()
                h.engine.state.secrets.append(.init(id: s, name: "burst\(s)", hosts: []))
                h.engine.input([(.secretAdded, ["secret": s, "name": "burst\(s)"])])
            }
            h.engine.ringCapacity = 4_096
        }
    }

    // -----------------------------------------------------------------------------------------
    // One rule at a time
    // -----------------------------------------------------------------------------------------

    /// The first state is read before the first `follow`: one sync, never two.
    @Test func connectsReadsTheWholeStateOnceAndGoesLive() async throws {
        let h = Harness()
        try await h.start()
        #expect(Array(h.shownStates.prefix(2)) == [.syncing, .live])
        #expect(!h.shownStates.contains { if case .resyncing = $0 { true } else { false } })
        h.checkConverged()
        await h.stop()
    }

    /// AppShowsOnlyRealStates: an action changes nothing shown; only the engine's state does.
    @Test func anActionNeverChangesTheShownState() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let before = h.store.projection
        let id = await h.store.submitAnswered(.start(computer: c))
        guard let id, let op = h.store.actions.underWay.first(where: { $0.id == id })?.waitingOp else {
            Issue.record("the action resolved before its operation finished")
            return
        }
        try await h.converge("start accepted")
        // The engine says `starting`; the app never shows `running` before the engine does.
        #expect(h.store.projection?.computer(c)?.state == .starting)
        #expect(before?.computer(c)?.state == .stopped)
        h.engine.finish(op)
        try await h.converge("start finished")
        #expect(h.store.projection?.computer(c)?.state == .running)
        #expect(h.store.actions.isEmpty)
        #expect(h.violations.isEmpty, "\(h.violations)")
        await h.stop()
    }

    /// NoStuckCompletedOp: the store shows the operation's end before the call returns; the
    /// action resolves the moment the call returns, and a failure says so.
    @Test func anOperationFinishedBeforeItsCallReturnedResolvesAtOnce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked { h.engine.armFollowBeatsAccepted = true }
        await h.store.submitAnswered(.setNetworkMode(computer: c, mode: .closed))
        #expect(h.store.actions.isEmpty)
        #expect(h.store.projection?.computer(c)?.networkMode == .closed)
        #expect(h.store.completedOpsInHistory.values.contains(.done))

        h.engine.locked {
            h.engine.armFollowBeatsAccepted = true
            h.engine.autoOutcome = .failed(.driverFailed)
        }
        await h.store.submitAnswered(.allowHost(computer: c, host: "api.github.com"))
        #expect(h.store.actions.isEmpty)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.driverFailed.userMessage)
        h.checkConverged()
        await h.stop()
    }

    /// `DoneMeansShown`, with the reply before the events: an accepted call with no operation
    /// ends `done` only once the state shown is at the event number the engine had right after
    /// it, and a secret's placeholder is shown then, not at the acceptance. `unchanged` ends the
    /// same way, behind an event of another client the follower has not handed over yet.
    @Test func anAcceptanceWithNoOperationEndsDoneOnlyOnceTheStateShowsIt() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let toastsBefore = h.store.toasts.items.count
        h.engine.locked { h.engine.holdFollow = true }
        let value = SecretBytes(copying: Array("value".utf8))
        let added = try started(h.store.submit(.addSecret(name: "github", allowedHosts: ["api.github.com"], value: value)))
        let reaching = try await answered(h, added)
        let shown = try #require(h.store.projection?.seq)
        #expect(reaching > shown, "the engine's number after the acceptance is past the state shown")
        #expect(value.isWiped)
        #expect(h.store.toasts.items.count == toastsBefore, "the placeholder was shown before the state held the secret")
        #expect(h.store.projection?.secrets.isEmpty == true)

        // `unchanged`, asked while another client's change is not handed over yet.
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.allowHost(c, "other.example") }
        h.engine.finishAll()
        let mode = try #require(h.store.projection?.computer(c)?.networkMode)
        let unchanged = try started(h.store.submit(.setNetworkMode(computer: c, mode: mode)))
        let unchangedReaching = try await answered(h, unchanged)
        #expect(unchangedReaching > shown)

        h.engine.releaseFollow()
        try await h.converge("the state with the secret")
        guard case .done(let accepted) = endOf(h, added) else {
            Issue.record("the secret's action did not end done: \(String(describing: endOf(h, added)))")
            await h.stop()
            return
        }
        #expect(accepted.secret == h.store.projection?.secrets.first?.id)
        #expect(endOf(h, unchanged) == .done(SiloAcceptedResult()))
        #expect(h.store.actions.lastEnd(.newSecret(name: "github"))?.id == added)
        let toast = h.store.toasts.items.last { $0.kind == .success }
        #expect(toast?.message == UserText.placeholderReady(name: "github"))
        h.checkConverged()
        await h.stop()
    }

    /// `DoneMeansShown`, with the reply after the events: a link denied while its answer is late
    /// ends `done` as soon as the answer comes, since the state shown already holds the denial.
    @Test func anAcceptanceWithNoOperationWhoseStateCameFirstEndsDoneAtItsAnswer() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let link = try #require(h.engine.requestLink(c))
        try await h.converge("link asked")
        h.engine.locked {
            h.engine.holdActions = true
            h.engine.lateAnswers = true
        }
        let denied = try started(h.store.submit(.denyLink(link: link)))
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        try await h.converge("the denial shown before its answer")
        #expect(h.store.projection?.links.isEmpty == true)
        #expect(underWayOf(h, denied)?.phase == .sending)
        h.engine.locked {
            h.engine.holdActions = false
            h.engine.lateAnswers = false
        }
        h.engine.releaseActions()
        try await h.eventually("ended") { endOf(h, denied) != nil }
        #expect(endOf(h, denied) == .done(SiloAcceptedResult(link: link)))
        h.checkConverged()
        await h.stop()
    }

    /// A secret attached: its placeholder shows once its operation ended `done`, never at the
    /// acceptance, and never for an operation that failed.
    @Test func anAttachedSecretIsReadyOnlyOnceItsOperationEndedDone() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.submitAnswered(.addSecret(name: "github", allowedHosts: ["api.github.com"], value: SecretBytes(copying: [1])))
        try await h.converge("secret added")
        let s = try #require(h.store.projection?.secrets.first?.id)
        let ready = { h.store.toasts.items.filter { $0.message == UserText.placeholderReady(name: nil) }.count }

        let failing = try started(h.store.submit(.attachSecret(secret: s, computer: c, envVar: "GITHUB_TOKEN")))
        _ = try await answered(h, failing)
        let op = try #require(underWayOf(h, failing)?.waitingOp)
        #expect(ready() == 0, "ready at the acceptance")
        h.engine.finish(op, outcome: .failed(.driverFailed))
        try await h.eventually("failed") { endOf(h, failing) != nil }
        #expect(endOf(h, failing) == .failed(.driverFailed))
        #expect(ready() == 0, "ready though its operation failed")
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.driverFailed.userMessage)

        let attached = try started(h.store.submit(.attachSecret(secret: s, computer: c, envVar: "GITHUB_TOKEN")))
        _ = try await answered(h, attached)
        #expect(ready() == 0, "ready at the acceptance")
        h.engine.finishAll()
        try await h.eventually("attached") { endOf(h, attached) != nil }
        guard case .done = endOf(h, attached) else {
            Issue.record("the attach did not end done")
            await h.stop()
            return
        }
        #expect(ready() == 1)
        #expect(h.store.toasts.items.last?.detail?.text == "silo-secret-\(s)")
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
        await h.store.submitAnswered(.drop(computer: c))
        #expect(h.store.actions.isEmpty)
        #expect(h.store.toasts.items.last?.kind == .error)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.operationUnderWay.userMessage)
        try await h.converge("after the refusal")
        // Only the refusal's own event came: every row is as it was.
        let now = h.store.projection
        #expect(now?.computers == shown?.computers && now?.operations == shown?.operations)
        #expect(now?.secrets == shown?.secrets && now?.ports == shown?.ports)
        await h.stop()
    }

    /// ClientMutationLost: the call's outcome is unknown; the store connects again and the
    /// action resolves once the new connection is live.
    @Test func aLostCallIsUnknownUntilANewConnectionIsLive() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let before = h.store.session.activeConnectionId
        h.engine.locked { h.engine.armOutcomeUnknown = true }
        let id = await h.store.submitAnswered(.createCheckpoint(computer: c))
        if let action = h.store.actions.underWay.first(where: { $0.id == id }) {
            #expect(action.isUnknown)
        }
        #expect(h.store.toasts.items.last?.kind == .warning)
        #expect(h.store.connectionState == .resyncing(reason: .outcomeUnknown))
        try await h.converge("after the lost call")
        #expect(h.store.actions.isEmpty)
        #expect((h.store.session.activeConnectionId ?? 0) > (before ?? 0))
        // The call did reach the engine: its operation shows.
        #expect(h.store.projection?.computer(c)?.op != nil)
        await h.stop()
    }

    /// An outcome that becomes unknown after a replacement connection was already open settles
    /// only on a connection opened after it; one that becomes unknown while the engine is down,
    /// as the crash closes the connection under the call, waits for the next connection.
    @Test func anOutcomeUnknownDuringReconnectionResolvesOnTheNewConnection() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        // The answer, that the outcome is unknown, comes back only after the replacement is live.
        h.engine.locked {
            h.engine.holdActions = true
            h.engine.lateAnswers = true
        }
        let store = h.store
        let first = Task { @MainActor in await store.submitAnswered(.createCheckpoint(computer: c)) }
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        let old = h.store.session.activeConnectionId
        h.engine.evictSessions()
        try await h.eventually("replaced") { h.store.isLiveOn(newerThan: old) }
        let replacement = h.store.session.activeConnectionId
        h.engine.locked { h.engine.armOutcomeUnknown = true }
        h.engine.releaseActions()
        _ = await first.value
        // The replacement may have read its state before the call landed: it settles nothing.
        #expect(h.store.actions.underWay.first?.isUnknown == true)
        try await h.eventually("a connection after the answer") { h.store.isLiveOn(newerThan: replacement) }
        #expect(h.store.actions.isEmpty)
        try await h.converge("after the late answer")

        // The engine goes down while the call waits for its answer: the crash closes the
        // connection, which wakes the call with an unknown outcome.
        h.engine.finishAll()
        try await h.converge("first checkpoint finished")
        h.engine.locked { h.engine.lateAnswers = false }
        let second = Task { @MainActor in await store.submitAnswered(.createCheckpoint(computer: c)) }
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        h.engine.crash()
        _ = await second.value
        try await h.eventually("disconnected") { h.disconnected }
        #expect(h.store.actions.underWay.first?.isUnknown == true)
        h.engine.locked { h.engine.holdActions = false }
        h.engine.restart()
        try await h.converge("back")
        #expect(h.store.actions.isEmpty)
        h.checkConverged()
        await h.stop()
    }

    /// An operation accepted after the state was read again in the same history still waits,
    /// and its failure still shows.
    @Test func anOperationAcceptedAcrossAResyncWaitsAndShowsItsFailure() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked { h.engine.holdActions = true }
        let store = h.store
        let call = Task { @MainActor in await store.submitAnswered(.start(computer: c)) }
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        let epoch = h.store.epoch
        ringBurst(h)
        try await h.converge("after the resync")
        #expect(h.store.epoch > epoch)
        #expect(h.shownStates.contains(.resyncing(reason: .followResync)))
        h.engine.releaseActions()
        _ = await call.value
        guard let op = h.store.actions.underWay.first?.waitingOp else {
            Issue.record("the accepted operation was dropped")
            await h.stop()
            return
        }
        h.engine.finish(op, outcome: .failed(.driverFailed))
        try await h.converge("failed")
        #expect(h.store.actions.isEmpty)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.driverFailed.userMessage)
        await h.stop()
    }

    /// `UnknownIsEarned`, finding 1 of the `ActionKey` trial: the operation starts and ends while
    /// the follower lags, the follow says RESYNC, and the store shows that whole state before
    /// the call's answer comes. The operation is not running and no event of it was handed over:
    /// the action ends `unknown`, never waits for ever.
    @Test func anOperationThatEndedInsideAWholeStateShownBeforeItsAnswerEndsUnknown() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked {
            h.engine.holdFollow = true
            h.engine.holdActions = true
        }
        let store = h.store
        let call = Task { @MainActor in await store.submitAnswered(.createCheckpoint(computer: c)) }
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        let op = try #require(h.engine.runningOps.last)
        h.engine.finish(op)
        ringBurst(h)
        h.engine.releaseFollow()
        try await h.converge("the whole state, without the operation")
        #expect(h.shownStates.contains(.resyncing(reason: .followResync)))
        #expect(h.store.completedOpsInHistory[op] == nil, "the store was told how the operation ended")
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        let id = try #require(await call.value)
        try await h.eventually("the action ended", timeout: .seconds(2)) { h.store.actions.isEmpty }
        #expect(endOf(h, id) == .unknown)
        #expect(h.store.toasts.items.last?.message == UserText.unknownActionOutcome, "an unknown end was not told")
        h.checkConverged()
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // One action under way per key: the rows of the table of `One action under way per key`
    // in `mac-app`
    // -----------------------------------------------------------------------------------------

    /// `OneCallPerKey`: two submits of one key in one main-actor turn start one call, and one
    /// of another key starts its own.
    @Test func twoSubmitsOfOneKeyInOneTurnStartOneCall() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let callsBefore = h.engine.locked { h.engine.clientCalls }
        let first = h.store.submit(.start(computer: c))
        let second = h.store.submit(.drop(computer: c))
        let other = h.store.submit(.allowHost(computer: c, host: "a.example"))
        let id = try started(first)
        #expect(second == .notStarted(.alreadyUnderWay(id)))
        let host = try started(other)
        #expect(h.store.blocked(.computer(c)) == .alreadyUnderWay(id))
        #expect(h.store.computerIsHeld(c))
        #expect(h.store.actions.underWay.map(\.id) == [id, host])
        #expect(h.store.actions.underWay.map(\.key) == [.computer(c), .host(computer: c, host: "a.example")])
        try await h.eventually("both answered") { h.store.actions.underWay.allSatisfy { $0.phase != .sending } }
        #expect(h.engine.locked { h.engine.clientCalls } == callsBefore + 2, "the second submit of the key reached the engine")
        h.engine.finishAll()
        try await h.converge("both finished")
        try await h.eventually("both ended") { h.store.actions.isEmpty }
        #expect(h.store.blocked(.computer(c)) == nil)
        #expect(!h.store.computerIsHeld(c))
        h.checkConverged()
        await h.stop()
    }

    /// `NotStartedSendsNothing`: a submit while no connection is live, of a key under way, or
    /// naming a number of another history sends nothing, says why, and wipes a secret's value
    /// at once. One started has its value wiped once its call returned.
    @Test func aSubmitThatStartsNothingSendsNothingAndSaysWhy() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let calls = { h.engine.locked { h.engine.clientCalls } }
        let before = calls()

        #expect(h.store.submit(.drop(computer: c), history: Wire.historyHex(99)) == .notStarted(.otherHistory))
        #expect(h.store.toasts.items.last?.message == UserText.otherHistory)

        h.engine.locked { h.engine.holdActions = true }
        let sent = SecretBytes(copying: Array("first".utf8))
        let first = try started(h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: sent)))
        let again = SecretBytes(copying: Array("second".utf8))
        let twice = h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: again))
        #expect(twice == .notStarted(.alreadyUnderWay(first)))
        #expect(again.isWiped, "the value of an action not sent was kept")
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await h.eventually("answered") { underWayOf(h, first)?.phase != .sending }
        #expect(sent.isWiped, "the value of an action sent was kept once its call returned")
        #expect(calls() == before + 1)

        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        let lost = SecretBytes(copying: Array("third".utf8))
        #expect(h.store.blocked(.newSecret(name: "other")) == .notConnected)
        #expect(h.store.submit(.addSecret(name: "other", allowedHosts: ["a.example"], value: lost)) == .notStarted(.notConnected))
        #expect(lost.isWiped, "the value of an action not sent was kept")
        #expect(h.store.toasts.items.last?.message == UserText.notConnectedForAction)
        #expect(calls() == before + 1, "an action not started reached the engine")
        h.engine.restart()
        try await h.converge("back")
        await h.stop()
    }

    /// `NoGapAfterAccept` and `EndIsFinal`: from `submit` to its end an action is under way, at
    /// every state shown, and its end is never written again, by a later action of its key or
    /// in a new history. `EngineRebuild`: a new history ends every action under way `unknown`,
    /// empties `underWay` and forgets the last end of every key.
    @Test func anActionIsUnderWayUntilItsEndAndItsEndIsFinal() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        final class Tracked {
            var ids: [ActionID] = []
            var gaps: [String] = []
        }
        let tracked = Tracked()
        let check = h.store.projectionObserver
        h.store.projectionObserver = { [unowned store = h.store] p in
            check?(p)
            for id in tracked.ids where store.actions[id] == nil {
                tracked.gaps.append("action \(id.value) neither under way nor ended at \(p.seq)")
            }
        }
        let checkpoint = try started(h.store.submit(.createCheckpoint(computer: c)))
        tracked.ids.append(checkpoint)
        #expect(underWayOf(h, checkpoint)?.phase == .sending)
        _ = try await answered(h, checkpoint)
        let op = try #require(underWayOf(h, checkpoint)?.waitingOp)
        h.engine.finish(op)
        try await h.eventually("checkpoint ended") { endOf(h, checkpoint) != nil }
        let ended = try #require(h.store.actions[checkpoint])
        #expect(h.store.actions.lastEnd(.computer(c))?.id == checkpoint)

        let start = try started(h.store.submit(.start(computer: c)))
        tracked.ids.append(start)
        #expect(start.value == checkpoint.value + 1)
        #expect(h.store.actions.lastEnd(.computer(c)) == nil, "the last end of a key stayed once another action started on it")
        #expect(h.store.actions[checkpoint] == ended)
        _ = try await answered(h, start)

        let old = h.store.projection?.history
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(h.store.projection?.history != old)
        #expect(endOf(h, start) == .unknown)
        #expect(h.store.actions.underWay.isEmpty)
        #expect(h.store.actions.lastEnd(.computer(c)) == nil)
        #expect(h.store.actions[checkpoint] == ended, "an end was written again in a new history")
        #expect(h.store.toasts.items.filter { $0.message == UserText.unknownActionOutcome }.count == 1)
        #expect(tracked.gaps.isEmpty, "\(tracked.gaps)")
        h.checkConverged()
        await h.stop()
    }

    /// `EndsAreTrue`: the engine's refusal ends `refused` with its code, an operation that
    /// failed ends `failed`, and `done` comes only after an acceptance and its operation's end.
    @Test func everyEndSaysWhatHappened() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let refused = try started(h.store.submit(.start(computer: 999)))
        try await h.eventually("refused") { endOf(h, refused) != nil }
        #expect(endOf(h, refused)?.refusedCode == .unknownComputer)
        #expect(h.store.toasts.items.last?.message == SiloErrorCode.unknownComputer.userMessage)

        let failing = try started(h.store.submit(.createCheckpoint(computer: c)))
        _ = try await answered(h, failing)
        h.engine.finish(try #require(underWayOf(h, failing)?.waitingOp), outcome: .failed(.driverFailed))
        try await h.eventually("failed") { endOf(h, failing) != nil }
        #expect(endOf(h, failing) == .failed(.driverFailed))
        #expect(endOf(h, failing)?.text == SiloErrorCode.driverFailed.userMessage)

        let taken = try started(h.store.submit(.createCheckpoint(computer: c)))
        _ = try await answered(h, taken)
        #expect(endOf(h, taken) == nil, "done before its operation ended")
        h.engine.finishAll()
        try await h.eventually("taken") { endOf(h, taken) != nil }
        guard case .done(let accepted) = endOf(h, taken) else {
            Issue.record("the checkpoint did not end done")
            await h.stop()
            return
        }
        #expect(accepted.op != nil && endOf(h, taken)?.text == nil)
        h.checkConverged()
        await h.stop()
    }

    /// Finding 2 of the trial: the event number could not be read, as the connection the call
    /// went on was already replaced, and the newer connection's state was shown before the
    /// answer. The action ends on that state, and the newer connection is never replaced for it.
    @Test func anAcceptanceWithNoNumberEndsOnANewerConnectionShownBeforeItsAnswer() async throws {
        let tracer = Self.readTracer()
        let h = Harness(tracer: tracer)
        try await h.start()
        h.engine.locked {
            h.engine.holdActions = true
            h.engine.lateAnswers = true
        }
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        let old = h.store.session.activeConnectionId
        h.engine.evictSessions()
        try await h.eventually("replaced") { h.store.isLiveOn(newerThan: old) }
        try await h.converge("the newer connection's state")
        let newer = h.store.session.activeConnectionId
        let marked = h.shownStates.count
        h.engine.releaseActions()
        try await h.eventually("ended") { endOf(h, added) != nil }
        h.engine.locked {
            h.engine.holdActions = false
            h.engine.lateAnswers = false
        }
        guard case .done = endOf(h, added) else {
            Issue.record("ended \(String(describing: endOf(h, added)))")
            await h.stop()
            return
        }
        #expect(h.store.session.activeConnectionId == newer, "the newer connection was replaced")
        #expect(!h.shownStates.dropFirst(marked).contains { if case .resyncing = $0 { true } else { false } })
        // The answer was an acceptance whose event number could not be read.
        let answers = tracer.capturedEvents.filter { $0.name == "store.action.answer" && $0.fields["action"] == String(added.value) }
        #expect(answers.map { $0.fields["answer"] } == ["accepted"])
        #expect(answers.map { $0.fields["reaching"] } == ["none"])
        h.checkConverged()
        await h.stop()
    }

    /// Finding 2, with the newer connection's state shown after the answer: the engine went down
    /// with the call's answer on its way, so the event number could not be read. The action
    /// waits with no number and ends on the first state of the connection made once it is back.
    @Test func anAcceptanceWithNoNumberEndsOnANewerConnectionShownAfterItsAnswer() async throws {
        let h = Harness()
        try await h.start()
        h.engine.locked {
            h.engine.holdActions = true
            h.engine.lateAnswers = true
        }
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.releaseActions()
        try await h.eventually("answered with no number") {
            if case .waitingState(_, reaching: nil) = underWayOf(h, added)?.phase { true } else { false }
        }
        h.engine.locked {
            h.engine.holdActions = false
            h.engine.lateAnswers = false
        }
        h.engine.restart()
        try await h.converge("back")
        try await h.eventually("ended") { endOf(h, added) != nil }
        guard case .done = endOf(h, added) else {
            Issue.record("ended \(String(describing: endOf(h, added)))")
            await h.stop()
            return
        }
        #expect(h.store.projection?.secrets.contains { $0.name == "github" } == true)
        h.checkConverged()
        await h.stop()
    }

    /// `EveryActionEnds` and `EveryKeyFrees` with no event number on the connection still open:
    /// the store replaces the call's own connection, and the action ends on the next one's state.
    @Test func anAcceptanceWithNoNumberReplacesItsOwnConnection() async throws {
        let h = Harness()
        try await h.start()
        let old = h.store.session.activeConnectionId
        h.engine.locked { h.engine.failNextRead["status"] = .failed(.engineUnreachable, message: "engine_unreachable") }
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await h.eventually("ended") { endOf(h, added) != nil }
        guard case .done = endOf(h, added) else {
            Issue.record("ended \(String(describing: endOf(h, added)))")
            await h.stop()
            return
        }
        #expect(h.store.isLiveOn(newerThan: old), "the call's connection was not replaced")
        #expect(h.shownStates.contains(.resyncing(reason: .reconnected)))
        #expect(h.store.blocked(.newSecret(name: "github")) == nil)
        try await h.converge("after the replacement")
        h.checkConverged()
        await h.stop()
    }

    /// The rule that gives an action with no event number the state of a newer connection
    /// holds only if a connection's handle is closed before a newer one opens. A `stop()` and
    /// a `start()` that come while the session retires a connection whose follow failed never
    /// break it: the old handle is closed before the new run opens its connection, so a call
    /// still queued on it is never carried out after the new connection's state was read.
    @Test func aConnectionBeingRetiredIsClosedBeforeAStopAndStartOpenTheNext() async throws {
        let h = Harness()
        try await h.start()
        try await drainReads(h)
        let store = h.store
        let engine = h.engine
        // A read held on the old connection keeps an action queued behind it.
        h.engine.locked { h.engine.gateReads = true }
        let read = Task { @MainActor in await store.loadEngineStatus() }
        let gate = try await gated(h, "status")
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        // The follow fails, and the session retires the connection: its close is held.
        h.engine.locked {
            h.engine.holdNextClose = true
            h.engine.failNextFollow = .failed(.protocolViolation, message: "protocol_violation")
        }
        try await h.eventually("the retiring close held") { h.engine.locked { h.engine.closesWaiting } == 1 }
        h.engine.locked { h.engine.holdFollow = true }
        let connectsBefore = h.engine.locked { h.engine.connects }
        // `stop()` closes the same handle on the main actor, and that close waits for the held
        // one: the close is released from off the main actor, once it waits.
        let release = Task.detached { () -> Int in
            let deadline = Date().addingTimeInterval(5)
            while engine.locked({ engine.closesQueued }) == 0, Date() < deadline { usleep(1_000) }
            let connects = engine.locked { engine.connects }
            engine.releaseClose()
            return connects
        }
        let stopping: Task<Void, Never>
        if #available(macOS 26, *) {
            stopping = Task.immediate { @MainActor in await store.stop() }
        } else {
            stopping = Task { @MainActor in await store.stop() }
            try await h.eventually("stopping") { h.disconnected }
        }
        h.store.start()
        try await h.eventually("live on a new connection") { h.store.connectionState == .live && h.engine.locked { h.engine.connects } > connectsBefore }
        #expect(await release.value == connectsBefore, "a connection opened before the retiring handle closed")
        h.engine.releaseRead(gate.id)
        try await h.eventually("the action ended") { endOf(h, added) != nil }
        // The old handle was closed before the new connection opened: the queued call met the
        // closed handle and never reached the engine.
        #expect(endOf(h, added)?.refusedCode == .handleClosed)
        #expect(!h.engine.currentState.secrets.contains { $0.name == "github" })
        h.engine.locked { h.engine.gateReads = false }
        h.engine.releaseFollow()
        _ = await read.value
        await stopping.value
        try await h.converge("following again")
        await h.stop()
    }

    /// The same rule when `EngineSessionController.stop()` is called off the main actor and a
    /// `start()` comes while its close of the handle is held: the new run opens no connection
    /// before that close ended.
    @Test func aDirectStopRacingAStartOpensNoConnectionBeforeTheCloseEnds() async throws {
        let h = Harness()
        try await h.start()
        let session = h.store.session
        let connectsBefore = h.engine.locked { h.engine.connects }
        h.engine.locked { h.engine.holdNextClose = true }
        let stopping = Task.detached { await session.stop() }
        try await h.eventually("the close held") { h.engine.locked { h.engine.closesWaiting } == 1 }
        h.store.start()
        // Long enough for a run that does not wait to open its connection many times over.
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.engine.locked { h.engine.connects } == connectsBefore, "a connection opened before the old handle closed")
        h.engine.releaseClose()
        await stopping.value
        try await h.converge("live on the new connection")
        #expect(h.engine.locked { h.engine.connects } == connectsBefore + 1)
        await h.stop()
    }

    /// A `stop()` that ends a call's read of the event number leaves nothing under way: once
    /// every call of the run answered, each action still under way ends `unknown`, and the
    /// person is told. One whose outcome was already said to be unknown is not told twice.
    @Test func aStopEndsEveryActionStillUnderWayUnknown() async throws {
        let h = Harness()
        try await h.start()
        h.engine.locked { h.engine.holdReads = true }
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await h.eventually("the event number's read held") { h.engine.locked { h.engine.readsWaiting } == 1 }
        await h.store.stop()
        #expect(h.store.actions.underWay.isEmpty)
        #expect(endOf(h, added) == .unknown)
        #expect(h.store.toasts.items.last?.message == UserText.unknownActionOutcome)
        await h.stop()

        let k = Harness()
        try await k.start()
        k.engine.locked { k.engine.holdActions = true }
        let lost = try started(
            k.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await k.eventually("call held") { k.engine.locked { k.engine.actionsWaiting } == 1 }
        k.engine.crash()
        try await k.eventually("unknown") { underWayOf(k, lost)?.isUnknown == true }
        await k.store.stop()
        #expect(k.store.actions.underWay.isEmpty)
        #expect(endOf(k, lost) == .unknown)
        #expect(!k.store.toasts.items.contains { $0.message == UserText.unknownActionOutcome }, "an unknown outcome was told twice")
        k.engine.restart()
        await k.stop()
    }

    /// A caller that passes the same `SecretBytes` again while the call that holds it is queued
    /// gets `alreadyUnderWay`, and the queued call still sends the value whole. A value of its
    /// own passed with an action not started is wiped at once.
    @Test func aSecretValuePassedAgainWhileItsCallIsQueuedIsSentWhole() async throws {
        let h = Harness()
        try await h.start()
        try await drainReads(h)
        let store = h.store
        h.engine.locked { h.engine.gateReads = true }
        let read = Task { @MainActor in await store.loadEngineStatus() }
        let gate = try await gated(h, "status")
        let value = SecretBytes(copying: Array("shared-value".utf8))
        let first = try started(h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: value)))
        #expect(h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: value)) == .notStarted(.alreadyUnderWay(first)))
        #expect(!value.isWiped, "the value of the queued call was wiped")
        let own = SecretBytes(copying: Array("own-value".utf8))
        #expect(h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: own)) == .notStarted(.alreadyUnderWay(first)))
        #expect(own.isWiped)
        h.engine.locked { h.engine.gateReads = false }
        h.engine.releaseRead(gate.id)
        try await h.eventually("ended") { endOf(h, first) != nil }
        #expect(h.engine.locked { h.engine.secretValuesReceived } == ["shared-value"])
        #expect(value.isWiped)
        _ = await read.value
        await h.stop()
    }

    /// A secret's value is held by one queued call at most, whatever the key: a second action
    /// that passes the same `SecretBytes` under another name is not started, and leaves the
    /// value to the first, which sends it whole and then wipes it.
    @Test func aSecretValueQueuedUnderOneNameIsNotSentUnderAnother() async throws {
        let h = Harness()
        try await h.start()
        try await drainReads(h)
        let store = h.store
        h.engine.locked { h.engine.gateReads = true }
        let read = Task { @MainActor in await store.loadEngineStatus() }
        let gate = try await gated(h, "status")
        let value = SecretBytes(copying: Array("shared-value".utf8))
        let first = try started(h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: value)))
        #expect(h.store.submit(.addSecret(name: "gitlab", allowedHosts: ["a.example"], value: value)) == .notStarted(.secretValueInUse(first)))
        #expect(h.store.blocked(.newSecret(name: "gitlab")) == nil, "the other name's key was taken")
        #expect(!value.isWiped, "the value of the queued call was wiped")
        h.engine.locked { h.engine.gateReads = false }
        h.engine.releaseRead(gate.id)
        try await h.eventually("ended") { endOf(h, first) != nil }
        #expect(h.engine.locked { h.engine.secretValuesReceived } == ["shared-value"])
        #expect(value.isWiped)
        _ = await read.value
        await h.stop()
    }

    /// A new history forgets how the last action of every key ended even when nothing is under
    /// way: the same key names another thing in it.
    @Test func aNewHistoryForgetsLastEndsWhenNoActionIsUnderWay() async throws {
        let h = Harness()
        try await h.start()
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: [], value: SecretBytes(copying: [1]))))
        try await h.eventually("ended") { endOf(h, added) != nil }
        #expect(endOf(h, added)?.refusedCode == .emptyHosts)
        #expect(h.store.actions.isEmpty)
        #expect(h.store.actions.lastEnd(.newSecret(name: "github")) != nil)
        h.engine.rebuild()
        try await h.eventually("the new history shown") { h.store.projection?.history == h.engine.currentState.history }
        #expect(h.store.actions.lastEnd(.newSecret(name: "github")) == nil, "an end of the old history is kept in the new one")
        await h.stop()
    }

    /// A call whose answer `stop()` loses ends `unknown` with one notice that says so, never
    /// one that says the app reads the state again: the session is stopped and reads nothing.
    @Test func aCallLostToAStopPromisesNoRead() async throws {
        let h = Harness()
        try await h.start()
        h.engine.locked { h.engine.holdActions = true }
        let lost = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        try await h.eventually("call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        await h.store.stop()
        #expect(endOf(h, lost) == .unknown)
        let messages = h.store.toasts.items.map(\.message)
        #expect(!messages.contains { $0.hasSuffix("The app is reading the current state again.") }, "\(messages)")
        #expect(messages.filter { $0 == UserText.unknownActionOutcome }.count == 1, "\(messages)")
        await h.stop()
    }

    /// How the last action on a key ended is forgotten once the state shown changes what the key
    /// names: a refusal of a host, said beside it, goes once another client allowed it. A key
    /// whose thing did not change keeps its end.
    @Test func aLastEndGoesOnceTheStateChangesWhatItsKeyNames() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        // Another client's allow of a host runs: the app's allow of another host is refused.
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.allowHost(c, "a.example") }
        try await h.converge("the other allow running")
        let refused = try started(h.store.submit(.allowHost(computer: c, host: "b.example")))
        let port = try started(h.store.submit(.closePort(port: 9_999)))
        try await h.eventually("refused") { endOf(h, refused) != nil && endOf(h, port) != nil }
        #expect(endOf(h, refused)?.refusedCode == .operationUnderWay)
        let hostKey = ActionKey.host(computer: c, host: "b.example")
        #expect(h.store.actions.lastEnd(hostKey) != nil)

        // Another host is allowed: the refusal of b.example still stands.
        h.engine.finishAll()
        try await h.converge("a.example allowed")
        #expect(h.store.actions.lastEnd(hostKey) != nil, "an end was forgotten for a change of another host")

        // b.example is allowed by another client: its refusal no longer says anything true.
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.allowHost(c, "b.example") }
        h.engine.finishAll()
        try await h.converge("b.example allowed")
        #expect(h.store.actions.lastEnd(hostKey) == nil, "a refusal outlived the change it was about")
        #expect(h.store.actions.lastEnd(.port(9_999)) != nil, "an unrelated end was forgotten")

        // A port refusal while opening goes once that port finishes opening, and a port_busy
        // refusal on openPort goes once the blocking port is closed.
        h.engine.autoFinish = false
        let open = try h.engine.mutate(nil) { e throws(SiloError) in try e.openPort(c, 8080, .forward) }
        let portId = try #require(open.port)
        try await h.converge("port opening")
        let closeWhileOpening = try started(h.store.submit(.closePort(port: portId)))
        let openBusy = try started(h.store.submit(.openPort(computer: c, guestPort: 8080, kind: .forward)))
        try await h.eventually("port refusals") { endOf(h, closeWhileOpening) != nil && endOf(h, openBusy) != nil }
        #expect(h.store.actions.lastEnd(.port(portId)) != nil)
        #expect(h.store.actions.lastEnd(.newPort(computer: c, guestPort: 8080)) != nil)
        h.engine.finishAll()
        try await h.converge("port open")
        #expect(h.store.actions.lastEnd(.port(portId)) == nil, "port refusal outlived port becoming open")
        #expect(h.store.actions.lastEnd(.newPort(computer: c, guestPort: 8080)) != nil)
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.closePort(portId) }
        h.engine.finishAll()
        try await h.converge("port closed")
        #expect(h.store.actions.lastEnd(.newPort(computer: c, guestPort: 8080)) == nil, "openPort refusal outlived port removal")

        // An action that ends on the state that changes its thing keeps that end.
        h.engine.autoFinish = true
        h.engine.locked { h.engine.armOutcomeUnknown = true }
        let lost = try started(h.store.submit(.setNetworkMode(computer: c, mode: .limited)))
        try await h.eventually("ended") { endOf(h, lost) != nil }
        try await h.converge("the mode changed")
        #expect(endOf(h, lost) == .unknown)
        #expect(h.store.actions.lastEnd(.networkMode(computer: c))?.end == .unknown)
        await h.stop()
    }

    /// A secret another client deleted, or an attachment it detached, before the state showed
    /// the app's call: the action ends `done`, and the secret is never said to be ready.
    @Test func aSecretGoneBeforeTheStateShowedItIsNeverSaidReady() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let ready = { (name: String?) in h.store.toasts.items.filter { $0.message == UserText.placeholderReady(name: name) }.count }

        h.engine.locked { h.engine.holdFollow = true }
        let added = try started(
            h.store.submit(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1]))))
        _ = try await answered(h, added)
        let s = try #require(h.engine.currentState.secrets.first { $0.name == "github" }?.id)
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.deleteSecret(s) }
        h.engine.finishAll()
        h.engine.releaseFollow()
        try await h.converge("the secret added and deleted")
        try await h.eventually("added") { endOf(h, added) != nil }
        guard case .done = endOf(h, added) else {
            Issue.record("the add ended \(String(describing: endOf(h, added)))")
            await h.stop()
            return
        }
        #expect(ready("github") == 0, "a deleted secret was said to be ready")

        await h.store.submitAnswered(.addSecret(name: "token", allowedHosts: ["a.example"], value: SecretBytes(copying: [2])))
        try await h.converge("the second secret")
        let t = try #require(h.store.projection?.secrets.first { $0.name == "token" }?.id)
        h.engine.locked { h.engine.holdFollow = true }
        let attached = try started(h.store.submit(.attachSecret(secret: t, computer: c, envVar: "TOKEN")))
        _ = try await answered(h, attached)
        h.engine.finish(try #require(underWayOf(h, attached)?.waitingOp))
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.detach(t, c) }
        h.engine.finishAll()
        h.engine.releaseFollow()
        try await h.converge("attached and detached")
        try await h.eventually("attached") { endOf(h, attached) != nil }
        guard case .done = endOf(h, attached) else {
            Issue.record("the attach ended \(String(describing: endOf(h, attached)))")
            await h.stop()
            return
        }
        #expect(ready(nil) == 0, "a detached secret was said to be ready")
        await h.stop()
    }

    /// Finding 3 of the trial: `follow` said RESYNC with the follower's own state, one event
    /// short of the acceptance. That state ends nothing; the next one that holds it does.
    @Test func aWholeStateOneEventShortOfTheAcceptanceEndsNothing() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let link = try #require(h.engine.requestLink(c))
        try await h.converge("link asked")
        h.engine.locked { h.engine.holdFollow = true }
        let denied = try started(h.store.submit(.denyLink(link: link)))
        let reaching = try await answered(h, denied)
        let short = try #require(h.store.projection)
        #expect(reaching == short.seq + 1)
        let connection = try #require(h.store.session.activeConnectionId)
        h.store.sessionResynced(
            connection: connection, snapshot: short, events: [])
        #expect(h.store.connectionState == .live)
        #expect(underWayOf(h, denied)?.phase == .waitingState(accepted: SiloAcceptedResult(link: link), reaching: reaching))
        h.engine.releaseFollow()
        try await h.converge("the denial shown")
        #expect(endOf(h, denied) == .done(SiloAcceptedResult(link: link)))
        h.checkConverged()
        await h.stop()
    }

    /// EngineCrash: the connection drops and stays shown as dropped while the engine cannot be
    /// reached; the store connects again once the engine is back and converges, and a waiting
    /// action resolves.
    @Test func aCrashedEngineIsFollowedAgainOnceItIsBack() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.submitAnswered(.start(computer: c))
        #expect(h.store.actions.underWay.first?.waitingOp != nil)
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        let shownBefore = h.shownStates.count
        try await Task.sleep(for: .milliseconds(60))
        #expect(h.shownStates.dropFirst(shownBefore).allSatisfy {
            if case .disconnected = $0 { true } else { false }
        }, "shown as connecting while the engine cannot be reached")
        let value = SecretBytes(copying: Array("v".utf8))
        #expect(await h.store.submitAnswered(.addSecret(name: "x", allowedHosts: ["a.example"], value: value)) == nil)
        #expect(value.isWiped)
        h.engine.restart()
        try await h.converge("after restart")
        #expect(h.shownStates.contains(.resyncing(reason: .reconnected)))
        h.engine.finishAll()
        try await h.converge("finished")
        #expect(h.store.actions.isEmpty)
        h.checkConverged()
        await h.stop()
    }

    /// EngineRebuildNewHistory: a new history wipes everything read in the old one.
    @Test func aNewHistoryWipesEveryReadOfTheOldOne() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        _ = try await checkpoint(h, c)
        #expect(await h.store.loadEngineStatus())
        try await h.eventually("auto-loaded") { h.store.checkpointsByComputer[c]?.value?.isEmpty == false }
        await h.store.submitAnswered(.start(computer: c))
        h.store.openComputer(c)
        await h.store.historySettled()
        #expect(!h.store.actions.isEmpty && !h.store.historyEntries.isEmpty)
        let old = h.store.projection?.history
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(h.store.projection?.history != old)
        #expect(h.store.activeView == .overview)
        #expect(h.store.engineStatus == .idle && h.store.actions.isEmpty)
        #expect(h.store.completedOpsInHistory.isEmpty)
        #expect(h.shownStates.contains(.resyncing(reason: .historyMismatch)))
        try await h.eventually("history of the new one") {
            h.store.historyEntries.allSatisfy { $0.id.hasPrefix(h.engine.history) || $0.revert == nil }
        }
        h.checkConverged()
        await h.stop()
    }

    /// After a rebuild that keeps computer numbers, while the follower still shows the old
    /// history: dropping a computer of the old history never drops the new history's computer
    /// of that number. The library refuses the call before sending it, so it resolves at once
    /// as not carried out, and the store replaces the connection at once, though the follow it
    /// would learn of the rebuild from is held.
    @Test func anActionOfTheOldHistoryNeverActsOnTheNewOne() async throws {
        let h = Harness()
        try await h.start()
        _ = try await computer(h, "a")
        let b = try await computer(h, "b")
        let oldHistory = h.store.projection?.history
        let old = h.store.session.activeConnectionId
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.rebuild()
        #expect(h.store.projection?.history == oldHistory)
        // Were the drop carried out, it would finish at once.
        h.engine.autoFinish = true
        let dropped = try #require(await h.store.submitAnswered(.drop(computer: b)))
        h.engine.autoFinish = false
        #expect(h.engine.currentState.computers.contains { $0.id == b }, "the new history's computer was dropped")
        // EndsAreTrue: refused, with the library's reason.
        #expect(endOf(h, dropped)?.refusedCode == .historyChanged)
        h.checkNoCrossHistoryMutation()
        #expect(h.store.toasts.items.last?.message == UserText.otherHistory)
        #expect(h.store.actions.isEmpty || h.store.projection?.history != oldHistory)
        #expect(h.shownStates.contains(.resyncing(reason: .historyMismatch)))
        try await h.converge("new history, with the follow still held")
        #expect(h.store.isLiveOn(newerThan: old))
        #expect(h.store.projection?.history != oldHistory)
        #expect(h.store.projection?.computer(b) != nil)
        #expect(h.store.actions.isEmpty)
        h.engine.releaseFollow()
        try await h.converge("following again")
        h.checkConverged()
        await h.stop()
    }

    /// ClientHistoryPinning, its planted fault: two actions queued on one handle while the
    /// engine is rebuilt with the same computer numbers. The first was sent before the rebuild
    /// and its outcome is unknown; the second, on the same handle, reaches the library before
    /// the store hears of the first, and is refused with `historyChanged`: it never acts on the
    /// new history's computer of its number. The store connects again and converges, and both
    /// actions resolve (`NoCrossHistoryMutation`, `ActionsEventuallyResolve`,
    /// `EventuallyConverges`).
    @Test func twoQueuedActionsRacingARebuildNeverActOnTheNewHistory() async throws {
        let h = Harness()
        try await h.start()
        let race = try await queuedActionsAcrossARebuild(h)
        #expect(race.secondReachedTheEngine)
        let engine = h.engine.currentState
        #expect(engine.computers.contains { $0.id == race.b }, "the second action dropped the new history's computer")
        #expect(h.engine.locked { h.engine.carriedOut.count } == race.callsBefore + 1, "the second call was carried out")
        h.checkNoCrossHistoryMutation()
        // The calls alone make the store connect again: the follow is held.
        #expect(h.shownStates.contains { $0 == .resyncing(reason: .outcomeUnknown) || $0 == .resyncing(reason: .historyMismatch) })
        try await h.converge("new history, with the follow still held")
        #expect(h.store.projection?.history != race.oldHistory)
        #expect(h.store.projection?.computer(race.b) != nil)
        #expect(h.store.actions.isEmpty)
        h.engine.releaseFollow()
        try await h.converge("following again")
        h.checkConverged()
        await h.stop()
    }

    /// The same race against the library before pinning, which registered the handle again in
    /// the new history: the second action then drops the new history's computer, and the check
    /// above catches it.
    @Test func theRaceCatchesALibraryThatIsNotPinned() async throws {
        let h = Harness()
        h.engine.unpinned = true
        try await h.start()
        let race = try await queuedActionsAcrossARebuild(h)
        #expect(race.secondReachedTheEngine)
        #expect(!h.engine.currentState.computers.contains { $0.id == race.b })
        #expect(h.engine.crossHistoryCalls == 1)
        h.engine.releaseFollow()
        await h.stop()
    }

    struct QueuedRace {
        let b: UInt64
        let oldHistory: String?
        let callsBefore: Int
        let secondReachedTheEngine: Bool
    }

    /// Starts computer `a` and drops computer `b` on one handle; the start is carried out and
    /// held, the engine is rebuilt with the follow held, then the start answers. The test holds
    /// the main actor until the drop reached the engine, so the store has not closed the handle
    /// yet: the drop meets the library exactly as the planted fault's trace has it.
    func queuedActionsAcrossARebuild(_ h: Harness) async throws -> QueuedRace {
        let a = try await computer(h, "a")
        let b = try await computer(h, "b")
        let oldHistory = h.store.projection?.history
        let (callsBefore, reachedBefore) = h.engine.locked { (h.engine.carriedOut.count, h.engine.clientCalls) }
        h.engine.locked { h.engine.holdActions = true }
        let store = h.store
        let first = Task { @MainActor in await store.submitAnswered(.start(computer: a)) }
        try await h.eventually("first call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        // The drop is asked while the store still shows the old history, and waits behind.
        let second = Task { @MainActor in await store.submitAnswered(.drop(computer: b)) }
        try await h.eventually("second asked") { h.store.actions.underWay.count == 2 }
        try await Task.sleep(for: .milliseconds(20))
        h.engine.locked {
            h.engine.holdFollow = true
            h.engine.autoFinish = true
        }
        h.engine.rebuild()
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        let reached = h.engine.waitForClientCalls(reachedBefore + 2)
        _ = await first.value
        _ = await second.value
        h.engine.locked { h.engine.autoFinish = false }
        return QueuedRace(b: b, oldHistory: oldHistory, callsBefore: callsBefore, secondReachedTheEngine: reached)
    }

    /// NoCrossHistoryReadCommit: a read asked in the old history while the follower has not
    /// seen the rebuild fails with `historyChanged`. Nothing of the new history is kept as the
    /// old one's, and the store replaces the connection at once, though the follow is held.
    @Test func aReadThatFindsANewHistoryIsDroppedAndReconnects() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        #expect(await h.store.loadRecordHead(computer: c))
        let oldHistory = h.store.projection?.history ?? ""
        #expect(h.store.recordHeadByComputer[c]?.value?.hash.hasPrefix(oldHistory) == true)
        let old = h.store.session.activeConnectionId
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.rebuild()
        // Both are asked in the old history, on the old handle, at once: an answer of the new
        // history would be kept under the old one here.
        let store = h.store
        async let head = store.loadRecordHead(computer: c)
        async let status = store.loadEngineStatus()
        let (headKept, statusKept) = await (head, status)
        #expect(!headKept, "a record head of the new history was kept")
        #expect(!statusKept, "an engine status of the new history was kept")
        #expect(h.store.engineStatus.value == nil)
        h.checkCaches()
        #expect(h.shownStates.contains(.resyncing(reason: .historyMismatch)))
        try await h.converge("new history, with the follow still held")
        #expect(h.store.isLiveOn(newerThan: old))
        #expect(h.store.recordHeadByComputer[c] == nil)
        #expect(await h.store.loadRecordHead(computer: c))
        #expect(h.store.recordHeadByComputer[c]?.value?.hash.hasPrefix(h.engine.history) == true)
        h.engine.releaseFollow()
        try await h.converge("following again")
        h.checkConverged()
        await h.stop()
    }

    /// CloseCore: an action that waited behind a close gets `handleClosed`, which the library
    /// returns only for a call it never sent. The first action already has its answer when the
    /// engine closes the session; the store replaces the connection, closing the handle the
    /// second waits on, and the first's answer comes back only then. The second then meets the
    /// closed handle: it resolves at once as not carried out, with a warning, and the connection
    /// that replaced the closed one stays, with no state read again.
    @Test func anActionQueuedBehindAClosedHandleLeavesTheReplacementAlone() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked {
            h.engine.holdActions = true
            h.engine.lateAnswers = true
        }
        let store = h.store
        let first = Task { @MainActor in await store.submitAnswered(.createCheckpoint(computer: c)) }
        try await h.eventually("first call held") { h.engine.locked { h.engine.actionsWaiting } == 1 }
        // Of another key: one of the same computer would not be sent while the first is under way.
        let second = Task { @MainActor in await store.submitAnswered(.setNetworkMode(computer: c, mode: .closed)) }
        try await h.eventually("second asked") { h.store.actions.underWay.count == 2 }
        let old = h.store.session.activeConnectionId
        let callsBefore = h.engine.locked { h.engine.carriedOut.count }
        h.engine.evictSessions()
        try await h.eventually("replaced") { h.store.isLiveOn(newerThan: old) }
        let replacement = h.store.session.activeConnectionId
        let marked = h.shownStates.count
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        let firstId = await first.value
        let secondId = try #require(await second.value)
        #expect(h.store.actions.underWay.first { $0.id == firstId }?.waitingOp != nil, "the first action's answer was lost")
        #expect(!h.store.actions.underWay.contains { $0.id == secondId }, "the action behind the close is still pending")
        #expect(endOf(h, secondId)?.refusedCode == .handleClosed)
        #expect(h.engine.locked { h.engine.carriedOut.count } == callsBefore, "the action behind the close was carried out")
        #expect(h.store.toasts.items.last?.kind == .warning)
        #expect(h.store.toasts.items.last?.message == UserText.connectionReplacedForAction)
        #expect(h.store.session.activeConnectionId == replacement, "the replacement was closed")
        #expect(h.store.connectionState == .live)
        #expect(!h.shownStates.dropFirst(marked).contains { if case .resyncing = $0 { true } else { false } })
        h.engine.locked { h.engine.lateAnswers = false }
        h.engine.finishAll()
        try await h.converge("after the close")
        try await h.eventually("nothing pending") { h.store.actions.isEmpty }
        h.checkConverged()
        await h.stop()
    }

    /// ClientFollowResync: events the engine could no longer hand out make it say RESYNC; the
    /// store takes the state read again and converges.
    @Test func ringEvictionResyncsAndConverges() async throws {
        let h = Harness(followTimeoutMs: 200)
        try await h.start()
        ringBurst(h)
        try await h.converge("after the burst")
        #expect(h.shownStates.contains(.resyncing(reason: .followResync)))
        #expect(h.store.projection?.secrets.count == 3)
        h.checkConverged()
        await h.stop()
    }

    /// A follower that takes one input at a time still converges, through states the engine had.
    @Test func aLaggingFollowerConvergesThroughRealStates() async throws {
        let h = Harness()
        h.engine.inputsPerFollow = 1
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        for host in ["a.example", "b.example", "c.example"] {
            await h.store.submitAnswered(.allowHost(computer: c, host: host))
        }
        try await h.converge("caught up")
        #expect(h.store.projection?.computer(c)?.hosts == ["a.example", "b.example", "c.example"])
        h.checkConverged()
        await h.stop()
    }

    @Test func anEvictedSessionConnectsAgain() async throws {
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
        _ = try await checkpoint(h, c)
        try await h.eventually("auto reads done") { h.store.checkpointsByComputer[c]?.value?.isEmpty == false }
        let kept = h.store.checkpointsByComputer[c]?.value
        h.engine.locked { h.engine.holdReads = true }
        let store = h.store
        let reads = Task { @MainActor in
            async let a = store.loadCheckpoints(computer: c)
            async let b = store.loadEngineStatus()
            async let d = store.loadRecordHead(computer: c)
            return await [a, b, d]
        }
        try await h.eventually("reads started") { h.store.checkpointsByComputer[c]?.isLoading == true }
        h.engine.rebuild()
        try await h.converge("new history")
        h.engine.locked { h.engine.holdReads = false }
        h.engine.releaseReads()
        #expect(await reads.value == [false, false, false])
        #expect(h.store.checkpointsByComputer[c]?.value != kept)
        h.checkCaches()

        // The same within one history: a read that crosses a new connection is dropped, and
        // shows as not loading any more.
        h.engine.locked { h.engine.holdReads = true }
        let again = Task { @MainActor in await store.loadEngineStatus() }
        try await h.eventually("read started") { h.store.engineStatus.isLoading }
        h.engine.evictSessions()
        try await h.converge("after eviction")
        #expect(!h.store.engineStatus.isLoading)
        h.engine.locked { h.engine.holdReads = false }
        h.engine.releaseReads()
        #expect(await again.value == false)

        // Live and unchanged, a read is kept, and a refresh keeps the value while it runs.
        #expect(await h.store.loadEngineStatus())
        #expect(h.store.engineStatus.value?.history == h.engine.history)
        await h.stop()
    }

    /// States that arrive late or from a connection replaced are never shown.
    @Test func staleStatesAreRejected() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        _ = c
        guard let shown = h.store.projection, let id = h.store.session.activeConnectionId else {
            throw TimedOut(description: "not live")
        }
        var older = h.engine.currentState
        older.seq = 1
        older.computers = []
        let stale = Wire.projection(older)
        h.store.sessionResynced(connection: id, snapshot: stale, events: [])
        #expect(h.store.projection == shown)
        var newer = h.engine.currentState
        newer.seq += 50
        h.store.sessionResynced(connection: id + 7, snapshot: Wire.projection(newer), events: [])
        let batch = try #require(EventBatch([Wire.record(newer.seq, ends: true, .sessionRegistered, ["session": 99])]))
        h.store.sessionFollowed(connection: id + 7, events: batch, snapshot: Wire.projection(newer))
        #expect(h.store.projection == shown)
        var other = h.engine.currentState
        other.history = Wire.historyHex(99)
        h.store.sessionResynced(connection: id, snapshot: Wire.projection(other), events: [])
        #expect(h.store.projection == shown)
        #expect(h.violations.isEmpty)
        await h.stop()
    }

    /// A `start` that comes while a `stop` waits for its loop to end leaves a running store,
    /// 200 times over.
    @Test func aStopRacingAStartLeavesTheNewRunAlone() async throws {
        let h = Harness()
        try await h.start()
        let store = h.store
        for round in 0..<200 {
            // The stop runs at once up to its first wait; the start comes right then.
            let stopping: Task<Void, Never>
            if #available(macOS 26, *) {
                stopping = Task.immediate { @MainActor in await store.stop() }
            } else {
                stopping = Task { @MainActor in await store.stop() }
                try await h.eventually("round \(round): stopping") { h.disconnected }
            }
            h.store.start()
            await stopping.value
            try await h.converge("round \(round): running again")
            #expect(h.store.session.isRunning)
        }
        await h.stop()
    }

    /// Actions queued behind one that fails because the engine was rebuilt never reach the new
    /// history: the handle is pinned to the old one (`client.zig`). A secret's value queued
    /// behind them is still wiped.
    @Test func actionsQueuedBehindALostOneNeverReachTheNewHistory() async throws {
        let h = Harness()
        try await h.start()
        let a = try await computer(h, "a")
        let b = try await computer(h, "b")
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.rebuild()
        h.engine.autoFinish = true
        let value = SecretBytes(copying: Array("queued-value".utf8))
        let store = h.store
        let calls = [
            Task { @MainActor in _ = await store.submitAnswered(.drop(computer: a)) },
            Task { @MainActor in _ = await store.submitAnswered(.drop(computer: b)) },
            Task { @MainActor in _ = await store.submitAnswered(.addSecret(name: "late", allowedHosts: ["a.example"], value: value)) },
        ]
        for call in calls { await call.value }
        let engine = h.engine.currentState
        #expect(engine.computers.contains { $0.id == a } && engine.computers.contains { $0.id == b },
                "a call of the old history dropped a computer of the new one")
        #expect(engine.secrets.isEmpty)
        #expect(value.isWiped)
        h.engine.autoFinish = false
        h.engine.releaseFollow()
        try await h.converge("new history")
        #expect(h.store.actions.isEmpty)
        await h.stop()
    }

    /// A read the engine cannot do yet shows as unsupported, never as empty data.
    @Test func unsupportedReadsShowAsUnsupported() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        await h.store.loadSshInfo(computer: c)
        let key = DiffKey(computer: c, from: 1, to: 2)
        await h.store.loadDiff(key)
        let message = SiloErrorCode.notSupportedInMvp.userMessage
        #expect(h.store.sshInfoByComputer[c]?.unsupportedReason == message)
        #expect(h.store.sshInfoByComputer[c]?.value == nil)
        #expect(h.store.diffCache[key]?.unsupportedReason == message)
        await h.stop()
    }

    @Test func stopClosesTheConnectionAndWakesAWaitingFollow() async throws {
        let h = Harness(followTimeoutMs: 60_000)
        try await h.start()
        let clock = ContinuousClock()
        let started = clock.now
        await h.stop()
        #expect(clock.now - started < .seconds(5))
        #expect(h.disconnected)
    }

    @Test func reconnectNowSkipsTheBackoff() async throws {
        let h = Harness(backoff: ReconnectPolicy(initial: .seconds(60), maximum: .seconds(60)))
        try await h.start()
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        h.engine.restart()
        h.store.reconnectNow()
        try await h.converge("reconnected at once", timeout: .seconds(10))
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // Exports
    // -----------------------------------------------------------------------------------------

    @Test func anExportChecksItsPathAndItsHistory() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("silo-export-\(UUID().uuidString)")
        let real = base.appendingPathComponent("real")
        let link = base.appendingPathComponent("link")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        try fm.createSymbolicLink(at: real.appendingPathComponent("leaf.md"), withDestinationURL: real.appendingPathComponent("elsewhere.md"))
        guard let resolved = realpath(real.path, nil) else { throw TimedOut(description: "no realpath") }
        let realPath = String(cString: resolved)
        free(resolved)

        let h = Harness()
        try await h.start()
        #expect(await h.store.exportReceipt(1, format: .markdown) == .success(.inlineText("# Receipt 1\n")))
        #expect(await h.store.exportReceipt(1, format: .markdown, destPath: link.path + "/r.md")
            == .success(.written(path: realPath + "/r.md")))
        #expect(await h.store.exportReceipt(1, format: .markdown, destPath: real.path + "/leaf.md") == .failure(.fileIsLink))
        #expect(await h.store.exportReceipt(1, format: .markdown, destPath: base.path + "/none/r.md") == .failure(.folderMissing))
        #expect(await h.store.exportReceipt(1, format: .markdown, destPath: "r.md") == .failure(.pathNotAbsolute))
        #expect(await h.store.exportReceipt(1, format: .markdown, destPath: real.path + "/../r.md") == .failure(.pathGoesUp))
        #expect(h.store.toasts.items.last?.message == UserText.exportPathGoesUp)
        // A span between two checkpoints goes through the same checks and the engine's own call.
        #expect(await h.store.exportReceiptBetween(computer: 3, from: 1, to: 2, format: .markdown)
            == .success(.inlineText("# Receipt #1 to #2 of computer 3\n")))
        #expect(await h.store.exportReceiptBetween(computer: 3, from: 1, to: 2, format: .jsonl, destPath: link.path + "/s.jsonl")
            == .success(.written(path: realPath + "/s.jsonl")))
        #expect(await h.store.exportReceiptBetween(computer: 3, from: 1, to: 2, format: .markdown, destPath: "s.md")
            == .failure(.pathNotAbsolute))
        // The engine has a new history the follower has not seen: receipt 1 is not this one's.
        // The export fails with `historyChanged`, and the store connects again at once.
        h.engine.locked { h.engine.holdFollow = true }
        h.engine.rebuild()
        #expect(await h.store.exportReceipt(1, format: .markdown) == .failure(.otherHistory))
        try await h.converge("new history, with the follow still held")
        h.engine.rebuild()
        #expect(await h.store.exportReceiptBetween(computer: 3, from: 1, to: 2, format: .markdown) == .failure(.otherHistory))
        h.engine.releaseFollow()
        try await h.converge("new history")

        // The engine is rebuilt while a text export is made: its answer is lost with the old
        // engine. The follower is held, so the export's connection stays open and the export
        // itself finds the new history; a follower that saw it first would close the connection
        // under the export.
        h.engine.locked {
            h.engine.holdReads = true
            h.engine.holdFollow = true
        }
        let store = h.store
        let inline = Task { @MainActor in await store.exportReceipt(2, format: .markdown) }
        try await h.eventually("export held") { h.engine.locked { h.engine.readsWaiting } == 1 }
        h.engine.rebuild()
        h.engine.locked { h.engine.holdReads = false }
        h.engine.releaseReads()
        #expect(await inline.value == .failure(.otherHistory))
        h.engine.releaseFollow()
        try await h.converge("new history after the export")
        await h.stop()
        #expect(await h.store.exportReceipt(1, format: .markdown) == .failure(.notConnected))
    }

    // -----------------------------------------------------------------------------------------
    // View models
    // -----------------------------------------------------------------------------------------

    @Test func peerTabsFollowTheComputersAndAreKeptPerHistory() async throws {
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
        let key = "silo.peerTabOrder.\(h.engine.history)"
        #expect((defaults.array(forKey: key) as? [NSNumber])?.map(\.uint64Value) == [b, c, a])
        h.engine.autoFinish = true
        await h.store.submitAnswered(.drop(computer: c))
        try await h.converge("drop")
        #expect(h.store.peerTabOrder == [b, a])
        await h.stop()

        // A store opened again on the same history finds its order.
        let again = Harness(engine: h.engine, defaults: defaults)
        try await again.start()
        #expect(again.store.peerTabOrder == [b, a])
        // A new history starts from its own order.
        again.engine.rebuild()
        try await again.converge("new history")
        #expect(again.store.peerTabOrder == [a, b])
        await again.stop()
    }

    @Test func aForkNamesTheComputerItWasForkedFrom() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let cp = try await checkpoint(h, c)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.fork(computer: c, checkpoint: cp, name: "try-bun"))
        try await h.converge("fork")
        guard let fork = h.store.projection?.computers.first(where: { $0.name == "try-bun" }) else {
            throw TimedOut(description: "no fork")
        }
        // The state names the computer a fork was made from, and the checkpoint of it.
        #expect(fork.parentComputer == c && fork.parentCheckpoint == cp)
        #expect(h.store.openReceipt(computer: fork.id, span: ReceiptSpan(from: cp, to: cp)) == false)
        #expect(h.store.openReceipt(computer: fork.id, span: ReceiptSpan(endingAt: 0)) == false)
        #expect(h.store.openReceipt(computer: 999, span: ReceiptSpan(endingAt: cp)) == false)
        #expect(h.store.openReceipt(computer: fork.id, span: ReceiptSpan(endingAt: cp, title: "x")))
        #expect(h.store.activeView == .computer(fork.id))
        #expect(h.store.scope(of: fork.id) == .receipt(ReceiptSpan(endingAt: cp, title: "another title")))
        h.store.returnToLive(computer: fork.id)
        #expect(h.store.scope(of: fork.id) == .live)
        await h.stop()
    }

    /// A computer dropped after a fork was made from it: its record, read again, is kept while
    /// the fork is there, names where it came from, and cuts a receipt that starts on it.
    @Test func aDroppedAncestorsRecordIsKeptForReceiptsAcrossIt() async throws {
        let h = Harness()
        try await h.start()
        let base = try await computer(h, "base")
        let cp0 = try await checkpoint(h, base)
        let cp1 = try await checkpoint(h, base)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.fork(computer: base, checkpoint: cp1, name: "fork"))
        try await h.converge("fork")
        let fork = try #require(h.store.projection?.computers.first { $0.name == "fork" }).id
        await h.store.submitAnswered(.drop(computer: base))
        try await h.converge("base dropped")
        #expect(h.store.projection?.computer(base) == nil)
        h.engine.autoFinish = false
        let forkCp = try await checkpoint(h, fork)

        #expect(await h.store.loadRecords(computer: base, full: true))
        #expect(await h.store.loadRecords(computer: fork, full: true))
        #expect(ReceiptCut.origin(of: base, store: h.store) == .setUp)
        #expect(ReceiptCut.origin(of: fork, store: h.store) == .fork(computer: base, checkpoint: cp1))
        guard case .cut(let cut) = ReceiptCut.of(span: ReceiptSpan(from: cp0, to: forkCp), computer: fork, store: h.store) else {
            throw TimedOut(description: "no cut across the dropped base")
        }
        #expect(cut.segments.map(\.computer) == [base, fork])

        // Later states keep it while the fork is there.
        _ = try await checkpoint(h, fork)
        #expect(h.store.recordsByComputer[base]?.value != nil)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.drop(computer: fork))
        try await h.converge("fork dropped")
        #expect(h.store.recordsByComputer[base] == nil && h.store.recordsByComputer[fork] == nil)
        await h.stop()
    }

    /// A read of a computer answered after the computer is dropped keeps nothing of it: the
    /// answer does not bring back what the drop removed, and a read asked after the drop holds
    /// nothing either.
    @Test func aReadAnsweredAfterItsComputerIsDroppedKeepsNothing() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let cp = try await checkpoint(h, c)
        let store = h.store
        // The reads the checkpoint started have landed: none is left to answer once reads are held.
        try await h.eventually("the reads after the checkpoint") {
            let records = store.recordsByComputer[c], checkpoints = store.checkpointsByComputer[c]
            return records?.isLoading == false && checkpoints?.isLoading == false
                && records?.value?.lines.count == h.engine.locked { h.engine.recordLines(c).count }
                && checkpoints?.value?.contains { $0.id == cp } == true
        }
        func holdsNothing() -> Bool {
            store.recordsByComputer[c] == nil && store.checkpointsByComputer[c] == nil
                && store.recordHeadByComputer[c] == nil
        }
        h.engine.locked {
            h.engine.holdReads = true
            h.engine.holdRecordReads = true
        }
        let reads = Task { @MainActor in
            async let records = store.loadRecords(computer: c)
            async let checkpoints = store.loadCheckpoints(computer: c)
            async let head = store.loadRecordHead(computer: c)
            return await [records, checkpoints, head]
        }
        // The connection carries out one call at a time: the first read is held in the engine,
        // the others wait in the queue behind it.
        try await h.eventually("reads held") {
            h.engine.locked { h.engine.readsWaiting } >= 1 && store.recordsByComputer[c]?.isLoading == true
                && store.checkpointsByComputer[c]?.isLoading == true && store.recordHeadByComputer[c]?.isLoading == true
        }
        // Another client drops it: the store's own action would wait behind the held read.
        h.engine.autoFinish = true
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.lifecycle(c, .drop) }
        try await h.converge("dropped")
        #expect(holdsNothing())
        h.engine.locked {
            h.engine.holdReads = false
            h.engine.holdRecordReads = false
        }
        h.engine.releaseReads()
        #expect(await reads.value == [false, false, false], "a read dropped with its computer was kept")
        #expect(holdsNothing())

        _ = await h.store.loadRecords(computer: c)
        _ = await h.store.loadCheckpoints(computer: c)
        _ = await h.store.loadRecordHead(computer: c)
        #expect(holdsNothing())
        await h.stop()
    }

    /// A computer's record version changes when a read brings other lines, stays when a read
    /// brings nothing new, never comes back to a number given before, and goes with the record.
    @Test func theRecordVersionFollowsTheLinesHeld() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let store = h.store
        func settled() -> Bool {
            let records = store.recordsByComputer[c]
            return records?.isLoading == false
                && records?.value?.lines.count == h.engine.locked { h.engine.recordLines(c).count }
        }
        try await h.eventually("the record read after the setup") { settled() }
        let first = store.recordVersion(of: c)
        #expect(first > 0, "a record that holds lines has a version")

        #expect(await store.loadRecords(computer: c))
        #expect(store.recordVersion(of: c) == first, "a read that brings nothing new keeps the version")

        _ = try await checkpoint(h, c)
        #expect(await store.loadRecords(computer: c))
        try await h.eventually("the record read after the checkpoint") { settled() }
        let second = store.recordVersion(of: c)
        #expect(second > first, "new lines give a new version")

        // Replacing a held line at the same seq with canonically equivalent Unicode (different
        // UTF-8 bytes) still bumps the version so caches rebuild with the new bytes. A read that
        // goes on after the last line held does not read that line again, so a whole read does.
        let replacedSeq: UInt64 = 9001
        let replacedNs: Int64 = (store.recordsByComputer[c]?.value?.lines.last?.timeNs ?? 1_764_000_000_000_000_000) + 1_000_000
        let historyHex = h.engine.history
        let composedLine = Wire.recordLine(
            seq: replacedSeq, history: historyHex, eventSeq: replacedSeq, computer: c,
            timeNs: replacedNs, kind: "model_request", fields: ["model": "caf\u{00E9}"])
        let decomposedLine = Wire.recordLine(
            seq: replacedSeq, history: historyHex, eventSeq: replacedSeq, computer: c,
            timeNs: replacedNs, kind: "model_request", fields: ["model": "cafe\u{0301}"])
        #expect(composedLine == decomposedLine, "Swift String equality treats both accents as equal")
        #expect(!composedLine.raw.utf8.elementsEqual(decomposedLine.raw.utf8))
        h.engine.locked {
            h.engine.extraRecordLines[c, default: []].append(composedLine)
        }
        #expect(await store.loadRecords(computer: c))
        let third = store.recordVersion(of: c)
        #expect(third > second)
        h.engine.locked {
            h.engine.extraRecordLines[c] = (h.engine.extraRecordLines[c] ?? []).filter { $0.seq != replacedSeq } + [decomposedLine]
        }
        #expect(await store.loadRecords(computer: c, full: true))
        let fourth = store.recordVersion(of: c)
        #expect(fourth > third, "a re-read changing only UTF-8 encoding gives a new version")
        let storedRaw = store.recordsByComputer[c]?.value?.lines.first { $0.seq == replacedSeq }?.raw
        #expect(storedRaw?.utf8.elementsEqual(decomposedLine.raw.utf8) == true)

        h.engine.autoFinish = true
        await store.submitAnswered(.drop(computer: c))
        try await h.converge("dropped")
        #expect(store.recordVersion(of: c) == 0 && store.recordVersionByComputer[c] == nil, "the version goes with the record")

        let other = try await computer(h, "other")
        try await h.eventually("the other record read") {
            store.recordsByComputer[other]?.value?.lines.isEmpty == false
        }
        #expect(store.recordVersion(of: other) > fourth, "a number is never given twice")
        await h.stop()
    }

    /// History lists each engine event once, with only real calls as reverts, bound to the
    /// history they were offered in.
    @Test func historyComesFromRealEventsWithRealReverts() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.allowHost(computer: c, host: "api.github.com"))
        await h.store.submitAnswered(.setNetworkMode(computer: c, mode: .limited))
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        try await h.converge("changes")
        guard let cp = h.store.projection?.computer(c)?.lastCheckpoint else { throw TimedOut(description: "no checkpoint") }
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        // One action at a time on a computer: the restore is asked once the checkpoint ended.
        try await h.eventually("checkpoint taken") { h.store.actions[.computer(c)] == nil }
        await h.store.submitAnswered(.restoreCheckpoint(computer: c, checkpoint: cp))
        try await h.converge("restore")
        try await h.eventually("records read") { !h.store.historyIsPartial }
        await h.store.historySettled()

        let history = h.engine.history
        let entries = h.store.historyEntries
        #expect(Set(entries.map(\.category)).isSuperset(of: [.lifecycle, .boundary, .checkpoint, .restore]))
        #expect(Set(entries.map(\.id)).count == entries.count)
        #expect(entries.allSatisfy { $0.kind == .fact })
        let seqs = entries.map(\.eventSeq)
        #expect(seqs == seqs.sorted(by: >), "newest first")
        let allowed = entries.first { $0.title.hasPrefix("Allowed api.github.com") }
        #expect(allowed?.revert == HistoryRevertAction(history: history, call: .revokeHost(computer: c, host: "api.github.com")))
        let mode = entries.first { $0.title.contains("to limited") }
        #expect(mode?.revert?.call == .setNetworkMode(computer: c, mode: .open))
        let restore = entries.first { $0.category == .restore }
        #expect(restore?.title.contains("#\(cp)") == true)
        #expect(entries.filter { $0.category == .checkpoint }.count == 3, "two asked for and one saved before the restore")
        #expect(!entries.contains { $0.title.hasPrefix("Finished") })

        h.store.historyFilter = 999
        #expect(h.store.visibleHistory.isEmpty)
        h.store.historyFilter = nil

        // A revert is a real call.
        guard let revoke = allowed?.revert else { throw TimedOut(description: "no revert") }
        await h.store.submitRevertAnswered(revoke)
        try await h.converge("revoked")
        #expect(h.store.projection?.computer(c)?.hosts == [])
        #expect(!h.store.historyEntries.contains { $0.revert == revoke })
        // One offered in another history is refused.
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(await h.store.submitRevertAnswered(HistoryRevertAction(history: history, call: .revokeHost(computer: c, host: "x.example"))) == nil)
        #expect(h.store.toasts.items.last?.message == UserText.otherHistory)
        await h.stop()
    }

    /// A secret added before the app connected is in the engine's own record, which the app reads:
    /// History lists it and is whole. When that record cannot be read, History says it may lack
    /// entries. One added while the app follows is explained either way. History may lack
    /// entries while that record is being read, so it is checked once no read is running and
    /// History is built from what was read: it is built off the main actor, after the read.
    @Test func historyIsPartialWhenTheStateHoldsWhatNoEventExplains() async throws {
        func early(failing: Bool) async throws -> Harness {
            let h = Harness()
            h.engine.locked {
                h.engine.failEngineRecord = failing
                let s = h.engine.id()
                h.engine.state.secrets.append(.init(id: s, name: "early", hosts: []))
                h.engine.input([(.secretAdded, ["secret": s, "name": "early"])])
            }
            try await h.start()
            return h
        }
        func engineRecordRead(_ h: Harness) -> Bool {
            h.store.engineRecord.value != nil && !h.store.engineRecord.isLoading
        }
        let read = try await early(failing: false)
        try await read.eventually("the engine's own record") { engineRecordRead(read) }
        await read.store.historySettled()
        #expect(!read.store.historyIsPartial)
        #expect(read.store.historyEntries.contains { $0.title == "Added secret early" })
        await read.stop()

        let unread = try await early(failing: true)
        try await unread.eventually("the engine's own record to fail") { unread.store.engineRecord.error != nil }
        #expect(unread.store.historyIsPartial)
        await unread.stop()

        let followed = Harness()
        try await followed.start()
        try await followed.eventually("the engine's own record") { engineRecordRead(followed) }
        await followed.store.historySettled()
        #expect(!followed.store.historyIsPartial)
        await followed.store.submitAnswered(.addSecret(name: "late", allowedHosts: ["a.example"], value: SecretBytes(copying: [1])))
        try await followed.converge("secret added")
        // The event followed explains it before the engine's own record is read again.
        #expect(followed.store.historyEntries.contains { $0.title == "Added secret late" })
        try await followed.eventually("the engine's own record read again") {
            engineRecordRead(followed) && followed.store.engineRecord.value?.lines.count == followed.engine.locked {
                followed.engine.recordLines(nil).count
            }
        }
        await followed.store.historySettled()
        #expect(!followed.store.historyIsPartial)
        await followed.stop()
    }

    /// A line of the engine's own record the app cannot read may be an event History needs:
    /// here the change of a computer's network to limited. Its record is not whole, so what came
    /// before that line is not carried past it, and the change to closed offers no revert to
    /// open, which would be wrong: the network was limited.
    @Test func anUnreadableLineOfTheEngineRecordOffersNoRevertPastIt() async throws {
        // Another app makes the changes, before this one connects: only the records tell them.
        let before = Harness()
        try await before.start()
        before.engine.autoFinish = true
        await before.store.submitAnswered(.setUpComputer(name: "c3", networkMode: .open))
        try await before.converge("setup")
        guard let c = before.store.projection?.computers.first(where: { $0.name == "c3" })?.id else {
            throw TimedOut(description: "no computer")
        }
        await before.store.submitAnswered(.setNetworkMode(computer: c, mode: .limited))
        try await before.converge("limited")
        await before.store.submitAnswered(.setNetworkMode(computer: c, mode: .closed))
        try await before.converge("closed")
        await before.stop()
        let engine = before.engine
        let limited = try #require(engine.locked {
            engine.recordLines(nil).last { $0.kind == .event(.networkMode) && $0.fields["mode"]?.stringValue == "limited" }?.seq
        })
        engine.locked {
            engine.autoFinish = false
            // The computer's own record cannot be read, and the line of the change to limited in
            // the engine's own record is one the app cannot read.
            engine.failComputerRecords = true
            engine.unreadableEngineRecordLineAt = limited
        }

        let h = Harness(engine: engine)
        try await h.start()
        try await h.eventually("the engine's own record") {
            h.store.engineRecord.value != nil && !h.store.engineRecord.isLoading
        }
        _ = await h.store.loadRecords(computer: c)
        await h.store.historySettled()
        #expect(h.store.recordsByComputer[c]?.value == nil, "the computer's own record was read")
        #expect(h.store.engineRecord.value?.unreadable.map(\.seq) == [limited])
        let closed = try #require(h.store.historyEntries.first { $0.title.contains("to closed") })
        #expect(closed.revert == nil, "offered \(String(describing: closed.revert?.call)) past a line the app cannot read")
        #expect(h.store.historyIsPartial)
        // Read whole again, the change is offered back to limited.
        engine.locked { engine.unreadableEngineRecordLineAt = nil }
        #expect(await h.store.loadEngineRecord(full: true))
        await h.store.historySettled()
        let again = try #require(h.store.historyEntries.first { $0.title.contains("to closed") })
        #expect(again.revert?.call == .setNetworkMode(computer: c, mode: .limited))
        await h.stop()
    }

    /// Ruling 2.12: a record is read page by page, each page merged as it comes, so what the
    /// read holds stays within the bounds of a record and a page; a read that fails after some
    /// pages drops what it merged and keeps the lines held before it.
    @Test func aRecordReadPageByPageStaysInItsBoundsAndAFailedOneKeepsWhatWasHeld() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        #expect(await h.store.loadRecords(computer: c))
        let mib = 1024 * 1024
        // 14 lines of 5 MiB: 70 MiB, past the bound, one a page.
        h.engine.locked {
            h.engine.extraRecordLines[c] = (1000..<1014).map { RecordLogBoundsTests.line($0, bytes: 5 * mib) }
            h.engine.recordPageLines = 1
            h.engine.recordPagesServed = []
        }
        #expect(await h.store.loadRecords(computer: c))
        let log = try #require(h.store.recordsByComputer[c]?.value)
        #expect(h.engine.locked { h.engine.recordPagesServed } == [14])
        #expect(log.byteCount <= RecordLog.byteCapacity)
        #expect(log.isTruncated)
        #expect(log.lastSeq == 1013)
        #expect(log.lines.last?.seq == 1013)

        // The next read fails after one page of three: nothing of it is kept.
        h.engine.locked {
            h.engine.extraRecordLines[c]?.append(contentsOf: (1014..<1017).map { RecordLogBoundsTests.line($0, bytes: 1_000) })
            h.engine.failRecordAfterPages = 1
            h.engine.recordPagesServed = []
        }
        _ = await h.store.loadRecords(computer: c)
        let after = try #require(h.store.recordsByComputer[c])
        #expect(h.engine.locked { h.engine.recordPagesServed } == [1])
        #expect(after.error != nil, "the failure is not shown")
        #expect(after.value?.lastSeq == 1013, "a page of a read that failed was kept")
        #expect(after.value?.lines.map(\.seq) == log.lines.map(\.seq))
        h.engine.locked { h.engine.extraRecordLines[c] = nil }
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
        #expect(log.lines.map(\.seq) == [1, 2, 3] && !log.isTruncated)
        log.merge((1...UInt64(RecordLog.capacity + 5)).map(line))
        #expect(log.lines.count == RecordLog.capacity && log.isTruncated)
        #expect(log.lines.first?.seq == 6 && log.lines.last?.seq == UInt64(RecordLog.capacity + 5))

        var cache = LRUCache<Int, LoadState<Int>>(capacity: SiloStore.detailCacheCapacity)
        for i in 0..<100 { cache.set(i, LoadState(value: i)) }
        #expect(cache.count == 64 && cache.keys.first == 36 && !cache.keys.contains(35))
        // Reading 36 makes it the most recently used: 37 goes first.
        #expect(cache[36]?.value == 36)
        cache.set(100, LoadState(value: 100))
        #expect(cache.keys.contains(36) && !cache.keys.contains(37) && cache.keys.last == 100)

        var ops = CompletedOps()
        for op in 1...UInt64(CompletedOps.capacity + 10) { ops.record(op, .done) }
        #expect(ops.count == CompletedOps.capacity && ops[1] == nil && ops[UInt64(CompletedOps.capacity + 10)] == .done)

        // A copy changes on its own.
        var first = LRUCache<Int, LoadState<Int>>(capacity: 2)
        first.set(1, LoadState(value: 1))
        first.set(2, LoadState(value: 2))
        var second = first
        second.set(3, LoadState(value: 3))
        #expect(first.keys == [1, 2] && first[1]?.value == 1)
        #expect(second.keys == [2, 3] && second[1] == nil)

        var toasts = ToastQueue()
        for i in 0..<9 { toasts.push(.info, "notice \(i)") }
        #expect(toasts.items.count == ToastQueue.capacity && toasts.items.first?.message == "notice 4")

        var state = LoadState<Int>(value: 1)
        let asked = state.ask(full: false) { ReadNumber(value: 1) }
        #expect(state.value == 1 && state.isLoading)
        #expect(state.settle(asked.number, .failure(.failed(.writeFailed, message: ""))) == .done)
        #expect(state.value == 1 && state.error != nil && !state.isLoading)
    }

    // -----------------------------------------------------------------------------------------
    // Reads: the protocol model of the store's reads
    // -----------------------------------------------------------------------------------------

    /// Waits until the store reads nothing and no read waits at the gate, releasing every read
    /// that comes to it.
    func drainReads(_ h: Harness) async throws {
        try await h.eventually("every read answered") {
            let gated = h.engine.locked { h.engine.gatedReads }
            for g in gated { h.engine.releaseRead(g.id) }
            return gated.isEmpty && h.store.readsInFlight.byEntry.isEmpty && h.store.readsInFlight.waitedOn.isEmpty
        }
    }

    /// The read waiting at the gate that `matches`, releasing on the way every other read of
    /// the connection shown that comes to the gate before it, but `kept`.
    func gated(
        _ h: Harness, _ what: String, releasingOthers: Bool = true, keeping kept: FakeEngine.GatedRead? = nil,
        _ matches: (FakeEngine.GatedRead) -> Bool
    ) async throws -> FakeEngine.GatedRead {
        var found: FakeEngine.GatedRead?
        try await h.eventually("\(what) at the gate") {
            let gated = h.engine.locked { h.engine.gatedReads }
            found = gated.first(where: matches)
            if found == nil, releasingOthers {
                for g in gated where g.id != kept?.id { h.engine.releaseRead(g.id) }
            }
            return found != nil
        }
        return try #require(found)
    }

    func gated(_ h: Harness, _ key: String, releasingOthers: Bool = true) async throws -> FakeEngine.GatedRead {
        try await gated(h, key, releasingOthers: releasingOthers) { $0.key == key }
    }

    /// EveryAskSettles and OneLiveReadPerKey, as they hold at any moment: each read number is
    /// held by one entry only, and everyone waiting waits on a read an entry holds.
    func checkReads(_ h: Harness, _ when: String = "") {
        let (byEntry, waitedOn) = h.store.readsInFlight
        let held = byEntry.values.flatMap { $0 }
        #expect(Set(held).count == held.count, "\(when): a read number held twice: \(byEntry)")
        #expect(waitedOn.isSubset(of: Set(held)), "\(when): a waiter waits on a read no entry holds")
        for (entry, numbers) in byEntry {
            #expect(numbers.count <= 2, "\(when): \(entry) holds more than a read and the next")
        }
    }

    /// OneLiveReadPerKey: reads asked while one runs join one read after it, of every entry
    /// asked; each shows as loading until the last read asked of it ends.
    @Test func overlappingReadsStayLoadingUntilTheLastEnds() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        h.engine.locked { h.engine.gateReads = true }
        let store = h.store
        let headsBefore = h.engine.reads(of: "head:\(c)").count
        let first = Task { @MainActor in await store.loadRecordHead(computer: c) }
        let g1 = try await gated(h, "head:\(c)")
        let asked = Counter()
        let second = Task { @MainActor in asked.count += 1; return await store.loadRecordHead(computer: c) }
        let third = Task { @MainActor in asked.count += 1; return await store.loadRecordHead(computer: c) }
        let checkpoints = Task { @MainActor in asked.count += 1; return await store.loadCheckpoints(computer: c) }
        try await h.eventually("asked") { asked.count == 3 }
        #expect(h.store.readsInFlight.byEntry["head:\(c)"]?.count == 2)
        checkReads(h)
        h.engine.releaseRead(g1.id)
        #expect(await first.value)
        #expect(h.store.recordHeadByComputer[c]?.isLoading == true, "loading ended with a read still asked")
        let g2 = try await gated(h, "checkpoints:\(c)", releasingOthers: false)
        h.engine.releaseRead(g2.id)
        #expect(await checkpoints.value)
        #expect(h.store.checkpointsByComputer[c]?.isLoading == false)
        #expect(h.store.recordHeadByComputer[c]?.isLoading == true)
        let g3 = try await gated(h, "head:\(c)", releasingOthers: false)
        h.engine.releaseRead(g3.id)
        let (secondKept, thirdKept) = (await second.value, await third.value)
        #expect(secondKept && thirdKept)
        #expect(h.store.recordHeadByComputer[c]?.isLoading == false)
        #expect(h.engine.reads(of: "head:\(c)").count == headsBefore + 2, "two asks made two reads after the first")
        h.engine.locked { h.engine.gateReads = false }
        try await drainReads(h)
        await h.stop()
    }

    /// A read of a record goes on after the last line held, by its seq. The Mac's wall clock
    /// can step back, so a line written after it can hold an older time than the last line
    /// held: the read still brings it, and does not bring the last line held again. A whole
    /// read brings every line.
    @Test func aRecordReadGoesOnAfterTheLastLineHeldWhateverItsTime() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        let store = h.store
        let key = "records:\(c)"
        func lastAnswer() -> [UInt64]? { h.engine.locked { h.engine.recordAnswers[key]?.last } }
        #expect(await store.loadRecords(computer: c))
        let held = try #require(store.recordsByComputer[c]?.value?.lines)
        let last = try #require(held.last)
        // Two lines written once the clock stepped back an hour: older than the last one held.
        let history = h.engine.history
        let stepped = [UInt64(9001), 9002].map { seq in
            Wire.recordLine(
                seq: seq, history: history, eventSeq: seq, computer: c,
                timeNs: last.timeNs - 3_600_000_000_000 + Int64(seq), kind: "model_request", fields: ["model": "m"])
        }
        h.engine.locked { h.engine.extraRecordLines[c, default: []].append(contentsOf: stepped) }

        #expect(await store.loadRecords(computer: c))
        let lines = store.recordsByComputer[c]?.value?.lines.map(\.seq) ?? []
        #expect(lines == held.map(\.seq) + [9001, 9002], "the lines past the last one held are all there")
        #expect(lastAnswer() == [9001, 9002], "only the lines past the last one held were read")

        #expect(await store.loadRecords(computer: c))
        #expect(lastAnswer() == [], "a read that brings nothing new reads no line")

        #expect(await store.loadRecords(computer: c, full: true))
        #expect(lastAnswer() == lines, "a whole read reads every line")
        #expect(store.recordsByComputer[c]?.value?.lines.map(\.seq) == lines)
        await h.stop()
    }

    /// FullReadNeverUndone: a whole read of a record asked while a read of it runs is not
    /// undone by a part read asked after it. Three asks make two reads, the second whole.
    @Test func aWholeRecordReadIsNeverUndoneByAPartOne() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        let key = "records:\(c)"
        let readsBefore = h.engine.reads(of: key).count
        h.engine.locked { h.engine.gateReads = true }
        let store = h.store
        let part = Task { @MainActor in await store.loadRecords(computer: c) }
        let g1 = try await gated(h, key)
        let asked = Counter()
        let whole = Task { @MainActor in asked.count += 1; return await store.loadRecords(computer: c, full: true) }
        let partAgain = Task { @MainActor in asked.count += 1; return await store.loadRecords(computer: c) }
        try await h.eventually("asked") { asked.count == 2 }
        h.engine.releaseRead(g1.id)
        #expect(await part.value)
        let g2 = try await gated(h, key, releasingOthers: false)
        h.engine.releaseRead(g2.id)
        let (wholeKept, partKept) = (await whole.value, await partAgain.value)
        #expect(wholeKept && partKept)
        let reads = Array(h.engine.reads(of: key).dropFirst(readsBefore))
        #expect(reads.count == 2, "\(reads)")
        #expect(reads.first?.afterSeq != .some(nil), "the first read was asked as a part read")
        #expect(reads.last?.afterSeq == .some(nil), "the whole read asked was undone")
        #expect(h.store.recordsByComputer[c]?.value?.lines.count == h.engine.locked { h.engine.recordLines(c).count })
        h.engine.locked { h.engine.gateReads = false }
        try await drainReads(h)
        await h.stop()
    }

    /// NoOlderAnswerKept and AuxCacheMatchesHistory: a read of a replaced connection that
    /// answers after the new connection's read of the same entry changes nothing, and the ask
    /// that waited on it was told at once.
    @Test func aLateAnswerOfAReplacedConnectionNeverReplacesANewerOne() async throws {
        let tracer = Self.readTracer()
        let h = Harness(tracer: tracer)
        try await h.start()
        _ = try await computer(h)
        try await drainReads(h)
        h.engine.locked {
            h.engine.gateReads = true
            h.engine.lateAnswers = true
        }
        let store = h.store
        let old = Task { @MainActor in await store.loadEngineStatus() }
        let g1 = try await gated(h, "status")
        let oldConnection = h.store.session.activeConnectionId
        // Only one read of an entry is under way at a time, and none starts on a connection no
        // longer shown: the next answer of this connection's status read is g1's.
        let taken = Self.answers(tracer, "engineStatus", on: oldConnection).count
        // The engine moves on before the new connection reads: its answer counts two computers.
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.setup(name: "second", mode: .open) }
        h.engine.evictSessions()
        try await h.eventually("a new connection") { h.store.isLiveOn(newerThan: oldConnection) }
        #expect(await old.value == false, "the ask waited on a read of a replaced connection")
        let fresh = Task { @MainActor in await store.loadEngineStatus() }
        let g2 = try await gated(h, "status (new)", keeping: g1) { $0.key == "status" && $0.session != g1.session }
        h.engine.releaseRead(g2.id)
        #expect(await fresh.value)
        #expect(h.store.engineStatus.value?.computersCount == 2)
        h.engine.releaseRead(g1.id)
        try await h.eventually("the old read's answer taken in") {
            Self.answers(tracer, "engineStatus", on: oldConnection).count > taken
        }
        #expect(Self.answers(tracer, "engineStatus", on: oldConnection).dropFirst(taken) == ["dropped"])
        #expect(h.store.engineStatus.value?.computersCount == 2, "the older answer replaced the newer one")
        checkReads(h)
        h.engine.locked {
            h.engine.gateReads = false
            h.engine.lateAnswers = false
        }
        try await drainReads(h)
        await h.stop()
    }

    /// NoOrphanedWaiter: a new connection, or a computer dropped, tells both the ask waiting on
    /// the read under way and the one waiting on the read after it, at once, while that read is
    /// still in the engine.
    @Test func droppedReadsTellEveryWaiterAtOnce() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        h.engine.locked {
            h.engine.gateReads = true
            h.engine.lateAnswers = true
        }
        let store = h.store
        let asked = Counter()
        let current = Task { @MainActor in await store.loadRecordHead(computer: c) }
        let g1 = try await gated(h, "head:\(c)")
        let next = Task { @MainActor in asked.count += 1; return await store.loadRecordHead(computer: c) }
        try await h.eventually("asked") { asked.count == 1 }
        let oldConnection = h.store.session.activeConnectionId
        h.engine.evictSessions()
        try await h.eventually("replaced") { h.store.isLiveOn(newerThan: oldConnection) }
        let (currentKept, nextKept) = (await current.value, await next.value)
        #expect(!currentKept && !nextKept)
        #expect(h.engine.locked { h.engine.gatedReads.contains(g1) }, "the read was not still in the engine")
        checkReads(h, "after the new connection")

        // The same when its computer is dropped, by another client.
        let onNew = Task { @MainActor in await store.loadRecordHead(computer: c) }
        let g2 = try await gated(h, "head:\(c) on the new connection") { $0.key == "head:\(c)" && $0.id != g1.id }
        let nextOnNew = Task { @MainActor in asked.count += 1; return await store.loadRecordHead(computer: c) }
        try await h.eventually("asked") { asked.count == 2 }
        h.engine.autoFinish = true
        _ = try h.engine.mutate(nil) { e throws(SiloError) in try e.lifecycle(c, .drop) }
        try await h.eventually("dropped") { h.store.projection?.computer(c) == nil }
        let (onNewKept, nextOnNewKept) = (await onNew.value, await nextOnNew.value)
        #expect(!onNewKept && !nextOnNewKept)
        #expect(h.engine.locked { h.engine.gatedReads.contains(g2) })
        #expect(h.store.recordHeadByComputer[c] == nil)
        checkReads(h, "after the drop")
        h.engine.locked {
            h.engine.gateReads = false
            h.engine.lateAnswers = false
        }
        try await drainReads(h)
        await h.stop()
    }

    /// An answer of a replaced connection that says the history changed is dropped as it is:
    /// it never replaces the connection that replaced it.
    @Test func aLateHistoryChangeOfAnOldConnectionLeavesTheNewOneAlone() async throws {
        let tracer = Self.readTracer()
        let h = Harness(tracer: tracer)
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        h.engine.locked {
            h.engine.gateReads = true
            h.engine.lateAnswers = true
        }
        let store = h.store
        let read = Task { @MainActor in await store.loadRecordHead(computer: c) }
        let g = try await gated(h, "head:\(c)")
        let oldConnection = h.store.session.activeConnectionId
        let taken = Self.answers(tracer, "recordHead", on: oldConnection).count
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(await read.value == false)
        try await drainReadsExcept(h, g)
        let connection = h.store.session.activeConnectionId
        let marked = h.shownStates.count
        h.engine.releaseRead(g.id)
        try await h.eventually("the old read's answer taken in") {
            Self.answers(tracer, "recordHead", on: oldConnection).count > taken
        }
        #expect(Self.answers(tracer, "recordHead", on: oldConnection).dropFirst(taken) == ["dropped"])
        #expect(h.store.session.activeConnectionId == connection, "the new connection was replaced")
        #expect(h.shownStates.count == marked, "\(h.shownStates.dropFirst(marked))")
        #expect(h.store.connectionState == .live)
        h.engine.locked {
            h.engine.gateReads = false
            h.engine.lateAnswers = false
        }
        try await drainReads(h)
        await h.stop()
    }

    /// A tracer that keeps the store's events, for a test that waits until the store took in an
    /// answer it drops, which changes nothing it shows.
    static func readTracer() -> AppTracer {
        AppTracer(config: TracerConfig(enabled: true, categories: [.store], enableStepCapture: true, retainInMemory: true))
    }

    /// How each answer of a read named `read` that came on `connection` was taken, in order.
    static func answers(_ tracer: AppTracer, _ read: String, on connection: UInt64?) -> [String] {
        tracer.capturedEvents.compactMap { e in
            guard e.name == "store.read.answer", e.fields["read"] == read,
                  e.fields["connection"] == connection.map({ String($0) }) else { return nil }
            return e.fields["taken"]
        }
    }

    /// Releases every read at the gate but `kept`, until the store reads nothing else.
    func drainReadsExcept(_ h: Harness, _ kept: FakeEngine.GatedRead) async throws {
        try await h.eventually("every other read answered") {
            let gated = h.engine.locked { h.engine.gatedReads }.filter { $0.id != kept.id }
            for g in gated { h.engine.releaseRead(g.id) }
            return gated.isEmpty && h.store.readsInFlight.byEntry.isEmpty
        }
    }

    /// M5: the state read again on the same connection keeps the reads on it, the one under
    /// way and the one asked after it, and both are kept.
    @Test func aResyncOnTheSameConnectionKeepsItsReads() async throws {
        let h = Harness(followTimeoutMs: 200)
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        h.engine.locked { h.engine.gateReads = true }
        let store = h.store
        let key = "records:\(c)"
        let first = Task { @MainActor in await store.loadRecords(computer: c) }
        let g1 = try await gated(h, key)
        let asked = Counter()
        let second = Task { @MainActor in asked.count += 1; return await store.loadRecords(computer: c) }
        try await h.eventually("asked") { asked.count == 1 }
        let connection = h.store.session.activeConnectionId
        let marked = h.shownStates.count
        ringBurst(h)
        try await h.eventually("resynced") {
            h.shownStates.dropFirst(marked).contains(.resyncing(reason: .followResync)) && h.converged
        }
        #expect(h.store.session.activeConnectionId == connection)
        #expect(h.store.readsInFlight.byEntry[key]?.count == 2, "the reads of the connection were dropped")
        h.engine.releaseRead(g1.id)
        #expect(await first.value)
        // The reads the resync asked of other entries went in the queue before the next one.
        let g2 = try await gated(h, key)
        h.engine.releaseRead(g2.id)
        #expect(await second.value)
        h.engine.locked { h.engine.gateReads = false }
        try await drainReads(h)
        await h.stop()
    }

    /// M2: a read that fails while its connection is live, with an answer that cannot be read,
    /// shows its error over the value it read before, and the connection stays.
    @Test func aLiveReadErrorIsShownNotDropped() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        #expect(await h.store.loadRecordHead(computer: c))
        let before = try #require(h.store.recordHeadByComputer[c]?.value)
        let connection = h.store.session.activeConnectionId
        let garbled = SiloError.decodingFailed("garbled")
        h.engine.locked { h.engine.failNextRead["head:\(c)"] = garbled }
        #expect(await h.store.loadRecordHead(computer: c))
        #expect(h.store.recordHeadByComputer[c]?.error == garbled)
        #expect(h.store.recordHeadByComputer[c]?.value == before)
        #expect(h.store.session.activeConnectionId == connection && h.store.connectionState == .live)
        h.engine.locked { h.engine.failNextRead["status"] = .failed(.protocolViolation, message: "protocol_violation") }
        #expect(await h.store.loadEngineStatus())
        #expect(h.store.engineStatus.error?.code == .protocolViolation)
        #expect(await h.store.loadRecordHead(computer: c))
        #expect(h.store.recordHeadByComputer[c]?.error == nil)
        await h.stop()
    }

    /// A read that failed because its connection dropped and could not be opened again (the
    /// library's reconnect, in `ReadClient.reconnect`, met another engine) says nothing of what
    /// it asked: no error is shown, and the connection is replaced.
    @Test func aReadThatCouldNotConnectAgainReplacesTheConnection() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        #expect(await h.store.loadRecordHead(computer: c))
        for code: SiloErrorCode in [.versionUnsupported, .unauthenticated, .socketPathTooLong] {
            try await h.converge("live before \(code)")
            let connection = h.store.session.activeConnectionId
            h.engine.locked { h.engine.failNextRead["head:\(c)"] = .failed(code, message: "\(code)") }
            #expect(await h.store.loadRecordHead(computer: c) == false, "\(code)")
            #expect(h.store.recordHeadByComputer[c]?.error == nil, "\(code) shown as the read's answer")
            try await h.eventually("replaced after \(code)") { h.store.isLiveOn(newerThan: connection) }
        }
        #expect(await h.store.loadRecordHead(computer: c))
        #expect(h.store.recordHeadByComputer[c]?.value != nil)
        await h.stop()
    }

    /// An action asked while reads wait on the connection goes before them.
    @Test func anActionGoesBeforeTheReadsWaiting() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        try await drainReads(h)
        h.engine.locked { h.engine.gateReads = true }
        let store = h.store
        let held = Task { @MainActor in await store.loadRecordHead(computer: c) }
        let g = try await gated(h, "head:\(c)")
        let reads = Task { @MainActor in
            async let status = store.loadEngineStatus()
            async let verify = store.verifyRecord(computer: c)
            return await [status, verify]
        }
        let queue = try #require(h.store.phase.connection?.calls)
        try await h.eventually("reads queued") { queue.waitingCount == 2 }
        h.engine.autoFinish = true
        let action = Task { @MainActor in await store.submitAnswered(.allowHost(computer: c, host: "a.example")) }
        try await h.eventually("action queued") { queue.waitingCount == 3 }
        let marked = h.engine.locked { h.engine.callOrder.count }
        h.engine.releaseRead(g.id)
        #expect(await held.value)
        h.engine.locked { h.engine.gateReads = false }
        try await drainReads(h)
        #expect(await reads.value == [true, true])
        _ = await action.value
        let order = h.engine.locked { Array(h.engine.callOrder.dropFirst(marked)) }
        #expect(order.first == "action", "\(order)")
        await h.stop()
    }

    /// Each action sent is known by its id: under way until it ends, then how it ended.
    @Test func everyActionsOutcomeIsKnownByItsId() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)

        h.engine.autoFinish = true
        let allowed = try #require(await h.store.submitAnswered(.allowHost(computer: c, host: "a.example")))
        try await h.eventually("allowed") { endOf(h, allowed)?.isDone == true }

        let refused = try #require(await h.store.submitAnswered(.start(computer: 999)))
        #expect(endOf(h, refused)?.refusedCode == .unknownComputer)

        h.engine.autoFinish = false
        let checkpoint = try #require(await h.store.submitAnswered(.createCheckpoint(computer: c)))
        #expect(underWayOf(h, checkpoint) != nil)
        let op = try #require(h.store.actions.underWay.first { $0.id == checkpoint }?.waitingOp)
        h.engine.finish(op, outcome: .failed(.driverFailed))
        try await h.eventually("checkpoint failed") { endOf(h, checkpoint) != nil }
        #expect(endOf(h, checkpoint) == .failed(.driverFailed))

        h.engine.locked { h.engine.armOutcomeUnknown = true }
        let lost = try #require(await h.store.submitAnswered(.allowHost(computer: c, host: "b.example")))
        #expect(underWayOf(h, lost)?.isUnknown == true)
        try await h.converge("after the lost call")
        try await h.eventually("resolved") { h.store.actions.isEmpty }
        #expect(endOf(h, lost) == .unknown, "an unknown outcome became known")
        h.engine.finishAll()

        // One pending when the history changes never resolves: unknown.
        try await h.converge("all finished")
        let pending = try #require(await h.store.submitAnswered(.start(computer: c)))
        #expect(underWayOf(h, pending) != nil)
        h.engine.rebuild()
        try await h.converge("new history")
        #expect(endOf(h, pending) == .unknown)
        #expect(endOf(h, allowed)?.isDone == true, "an end was written again in the new history")
        #expect(h.store.actions[ActionID(value: 12_345)] == nil)
        await h.stop()
    }

    // -----------------------------------------------------------------------------------------
    // Model-based
    // -----------------------------------------------------------------------------------------

    /// Random histories of every fault of the protocol model against the real store, checking
    /// every row of its table after every step: the shown state is always one the engine had
    /// (`AppShowsOnlyRealStates`, `NeverAheadOfEngine`), the store converges after each step
    /// (`EventuallyConverges`), no action waits on a finished or lost operation
    /// (`NoStuckCompletedOp`), unknown and refused actions resolve (`ClientMutationLost`,
    /// `ClientMutationRefused`, `ActionsEventuallyResolve`), no read of another history or
    /// epoch is kept (`AuxCacheMatchesHistory`, `NoCrossHistoryReadCommit`), and no call is
    /// carried out in another history than the one shown when it was asked
    /// (`NoCrossHistoryMutation`).
    @Test(arguments: [UInt64(1), 2, 3, 4, 5, 6])
    func randomHistoriesKeepEveryRule(seed: UInt64) async throws {
        var rng = SplitMix64(seed: seed)
        let h = Harness()
        // Half the seeds follow one input at a time, so the state shown lags the engine's.
        if seed % 2 == 0 { h.engine.inputsPerFollow = 1 }
        try await h.start()
        var counts: [String: Int] = [:]
        for step in 0..<70 {
            let name = try await randomStep(h, &rng)
            counts[name, default: 0] += 1
            do {
                try await h.converge("seed \(seed) step \(step) (\(name))")
                try await h.eventually("seed \(seed) step \(step): no unknown outcome") {
                    !h.store.actions.underWay.contains { $0.isUnknown } && h.converged
                }
            } catch {
                Issue.record("\(error)")
                break
            }
            h.checkConverged()
        }
        h.engine.finishAll()
        try await h.converge("seed \(seed): all finished")
        try await h.eventually("seed \(seed): nothing pending") { h.store.actions.isEmpty }
        h.checkConverged()
        #expect(h.shownCount > 0)
        await h.stop()
        #expect(counts.count >= 8, "seed \(seed) ran only \(counts)")
        #expect(counts["gated-asks", default: 0] > 0, "seed \(seed) never asked reads at once")
    }

    private func randomStep(_ h: Harness, _ rng: inout SplitMix64) async throws -> String {
        let p = h.engine.currentState
        let computers = p.computers.map(\.id)
        let anyComputer = computers.isEmpty ? nil : computers[Int(rng.next() % UInt64(computers.count))]
        switch rng.next() % 21 {
        case 0, 1, 2:
            guard let action = randomAction(p, anyComputer, &rng) else {
                await h.store.submitAnswered(.setUpComputer(name: "c\(rng.next() % 1000)", networkMode: .limited))
                return "setup"
            }
            await h.store.submitAnswered(action)
            return "action"
        case 3:
            // Calls at once, with a fault while they are on their way.
            var actions: [UserAction] = []
            for _ in 0..<3 {
                if let a = randomAction(p, anyComputer, &rng) { actions.append(a) }
            }
            let fault = rng.next() % 3
            let store = h.store
            var calls: [Task<Void, Never>] = []
            for a in actions {
                calls.append(Task { @MainActor in _ = await store.submitAnswered(a) })
            }
            await Task.yield()
            switch fault {
            case 0: h.engine.evictSessions()
            case 1: ringBurst(h)
            default: h.engine.rebuild()
            }
            for call in calls { await call.value }
            return "concurrent"
        case 4:
            guard let action = randomAction(p, anyComputer, &rng) else { return "none" }
            h.engine.locked { h.engine.armFollowBeatsAccepted = true }
            await h.store.submitAnswered(action)
            h.engine.locked { h.engine.armFollowBeatsAccepted = false }
            return "follow-beats-accepted"
        case 5:
            guard let action = randomAction(p, anyComputer, &rng) else { return "none" }
            h.engine.locked { h.engine.armOutcomeUnknown = true }
            await h.store.submitAnswered(action)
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
            if rng.next() % 3 == 0 { _ = h.engine.requestLink(c) }
            return "external"
        case 8, 9:
            let running = h.engine.runningOps
            guard !running.isEmpty else { return "none" }
            let op = running[Int(rng.next() % UInt64(running.count))]
            h.engine.finish(op, outcome: rng.next() % 4 == 0 ? .failed(.driverFailed) : .done)
            return "finish"
        case 10:
            h.engine.crash()
            try await h.eventually("disconnected") { h.disconnected }
            h.engine.restart()
            return "crash-restart"
        case 11:
            h.engine.rebuild()
            return "rebuild"
        case 12:
            // The engine has a new history the follower does not see yet; an action and a
            // read go to it meanwhile.
            h.engine.locked { h.engine.holdFollow = true }
            h.engine.rebuild()
            if let c = anyComputer {
                await h.store.submitAnswered(.drop(computer: c))
                await h.store.loadCheckpoints(computer: c)
            }
            h.engine.releaseFollow()
            return "split-history"
        case 13:
            h.engine.evictSessions()
            return "evict"
        case 14:
            ringBurst(h)
            return "ring-burst"
        case 15:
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
        case 16:
            // Two actions on one handle, the first sent and held when the engine is rebuilt.
            guard let first = randomAction(p, anyComputer, &rng), let second = randomAction(p, anyComputer, &rng) else {
                return "none"
            }
            h.engine.locked { h.engine.holdActions = true }
            let store = h.store
            let returned = Counter()
            let calls = [
                Task { @MainActor in _ = await store.submitAnswered(first); returned.count += 1 },
                Task { @MainActor in _ = await store.submitAnswered(second); returned.count += 1 },
            ]
            try await h.eventually("an action held, or both returned") {
                h.engine.locked { h.engine.actionsWaiting } == 1 || returned.count == 2
            }
            // Held, the follow cannot tell the store of the rebuild: the held call must.
            let held = h.engine.locked { h.engine.actionsWaiting } == 1
            let holdFollow = held && rng.next() % 2 == 0
            h.engine.locked { h.engine.holdFollow = holdFollow }
            h.engine.rebuild()
            h.engine.locked { h.engine.holdActions = false }
            h.engine.releaseActions()
            for call in calls { await call.value }
            h.checkNoCrossHistoryMutation()
            if holdFollow {
                // The store learns of the rebuild from the calls alone.
                try await h.converge("after the calls found the rebuild")
                h.engine.releaseFollow()
            }
            return "queued-across-rebuild"
        case 17:
            // A read is what finds the rebuild.
            guard let c = anyComputer else { return "none" }
            h.engine.locked { h.engine.holdFollow = true }
            h.engine.rebuild()
            switch rng.next() % 3 {
            case 0: await h.store.loadRecordHead(computer: c)
            case 1: await h.store.loadEngineStatus()
            default: await h.store.loadRecords(computer: c)
            }
            h.checkCaches()
            try await h.converge("after the read found the rebuild")
            h.engine.releaseFollow()
            return "read-finds-rebuild"
        case 19, 20:
            guard let c = anyComputer else { return "none" }
            return try await gatedAsks(h, c, &rng)
        default:
            guard let c = anyComputer else { return "none" }
            await h.store.loadCheckpoints(computer: c)
            await h.store.loadEngineStatus()
            await h.store.loadRecordHead(computer: c)
            await h.store.loadRecords(computer: c)
            return "reads"
        }
    }

    /// Reads asked at once and answered in a random order, some on a connection replaced or a
    /// history gone meanwhile, checking the rules of the reads after every answer: each ask
    /// ends, an older answer is never kept, and once nothing is asked nothing is loading.
    private func gatedAsks(_ h: Harness, _ c: UInt64, _ rng: inout SplitMix64) async throws -> String {
        let late = rng.next() % 2 == 0
        h.engine.locked {
            h.engine.gateReads = true
            h.engine.lateAnswers = late
        }
        let store = h.store
        let ended = Counter()
        var asks: [Task<Bool, Never>] = []
        let count = 2 + Int(rng.next() % 5)
        for _ in 0..<count {
            let pick = rng.next() % 6
            let full = rng.next() % 2 == 0
            asks.append(Task { @MainActor in
                defer { ended.count += 1 }
                switch pick {
                case 0: return await store.loadRecords(computer: c, full: full)
                case 1: return await store.loadRecordHead(computer: c)
                case 2: return await store.loadEngineStatus()
                case 3: return await store.loadCheckpoints(computer: c)
                case 4: return await store.loadEngineRecord(full: full)
                default: return await store.verifyRecord(computer: c)
                }
            })
        }
        let fault = rng.next() % 4
        let faultAt = Int(rng.next() % 4)
        var faulted = false
        var released = 0
        for round in 0..<2_000 {
            try await Task.sleep(for: .milliseconds(1))
            checkReads(h, "gated asks, round \(round)")
            if !faulted && released >= faultAt {
                faulted = true
                switch fault {
                case 0: h.engine.evictSessions()
                case 1: ringBurst(h)
                case 2: h.engine.rebuild()
                default: break
                }
            }
            let gated = h.engine.locked { h.engine.gatedReads }
            if gated.isEmpty {
                if faulted && ended.count == count { break }
                continue
            }
            h.engine.releaseRead(gated[Int(rng.next() % UInt64(gated.count))].id)
            released += 1
        }
        h.engine.locked {
            h.engine.gateReads = false
            h.engine.lateAnswers = false
        }
        try await drainReads(h)
        for ask in asks { _ = await ask.value }
        checkReads(h, "gated asks, quiet")
        let (byEntry, waitedOn) = h.store.readsInFlight
        #expect(byEntry.isEmpty && waitedOn.isEmpty, "loading with nothing asked: \(byEntry)")
        return "gated-asks"
    }

    private func randomAction(_ p: FakeState, _ c: UInt64?, _ rng: inout SplitMix64) -> UserAction? {
        guard let c, let row = p.computers.first(where: { $0.id == c }) else { return nil }
        let secret = p.secrets.first?.id
        switch rng.next() % 14 {
        case 0: return .start(computer: c)
        case 1: return .stop(computer: c)
        case 2: return .setNetworkMode(computer: c, mode: NetworkMode.allCases[Int(rng.next() % 3)])
        case 3: return .allowHost(computer: c, host: "h\(rng.next() % 4).example")
        case 4: return row.hosts.first.map { .revokeHost(computer: c, host: $0) } ?? .allowHost(computer: c, host: "x.example")
        case 5: return .addSecret(name: "s\(rng.next() % 5)", allowedHosts: ["a.example"], value: SecretBytes(copying: [1, 2, 3]))
        case 6: return secret.map { .attachSecret(secret: $0, computer: c, envVar: "TOKEN") } ?? .createCheckpoint(computer: c)
        case 7: return secret.map { .detachSecret(secret: $0, computer: c) } ?? .createCheckpoint(computer: c)
        case 8: return .createCheckpoint(computer: c)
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

    /// Live on a connection newer than `old`.
    func isLiveOn(newerThan old: UInt64?) -> Bool {
        connectionState.isLive && (session.activeConnectionId ?? 0) > (old ?? 0)
    }
}

@MainActor
final class Counter {
    var count = 0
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

/// Action `id` of the store, while it is under way.
@MainActor
func underWayOf(_ h: Harness, _ id: ActionID) -> ActionUnderWay? {
    if case .underWay(let action) = h.store.actions[id] { return action }
    return nil
}

/// How action `id` of the store ended, once it did.
@MainActor
func endOf(_ h: Harness, _ id: ActionID) -> ActionEnd? {
    if case .ended(let ended) = h.store.actions[id] { return ended.end }
    return nil
}

extension ActionEnd {
    var isDone: Bool {
        if case .done = self { return true }
        return false
    }

    var refusedCode: SiloErrorCode? {
        if case .refused(let error) = self { return error.code }
        return nil
    }
}
