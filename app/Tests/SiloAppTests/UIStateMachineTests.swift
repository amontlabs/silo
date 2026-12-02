import AppKit
import SiloClient
import Testing

@testable import SiloAppCore
@testable import SiloAppUI

// The states of the app's views that must never be held: a panel and the list of computers
// showing together, a panel closing another, two views of one action showing it differently, a
// destructive action sent without its confirmation, a copy written for a receipt no longer
// shown, and a quit answered twice.

// ---------------------------------------------------------------------------------------------
// The shell
// ---------------------------------------------------------------------------------------------

@MainActor
struct ShellStateTests {
    /// Every way the shell can change, as the views and menus call it.
    enum Step: CaseIterable {
        case open(ShellPanel), toggle(ShellPanel), close(ShellPanel)
        case openSwitcher, toggleSwitcher, closeSwitcher, closeAll

        static let panels: [ShellPanel] = [.newComputer, .secrets, .jumpTo]
        static var allCases: [Step] {
            panels.map(Step.open) + panels.map(Step.toggle) + panels.map(Step.close)
                + [.openSwitcher, .toggleSwitcher, .closeSwitcher, .closeAll]
        }

        @MainActor func apply(_ shell: ShellState) {
            switch self {
            case .open(let p): shell.open(p)
            case .toggle(let p): shell.toggle(p)
            case .close(let p): shell.close(p)
            case .openSwitcher: shell.openSwitcher()
            case .toggleSwitcher: shell.toggleSwitcher()
            case .closeSwitcher: shell.closeSwitcher()
            case .closeAll: shell.close()
            }
        }

        /// What the step leaves, from `overlay`.
        func expected(from overlay: ShellOverlay) -> ShellOverlay {
            switch self {
            case .open(let p): .panel(p)
            case .toggle(let p): overlay == .panel(p) ? .none : .panel(p)
            case .close(let p): overlay == .panel(p) ? .none : overlay
            case .openSwitcher: .switcher
            case .toggleSwitcher: overlay == .switcher ? .none : .switcher
            case .closeSwitcher: overlay == .switcher ? .none : overlay
            case .closeAll: .none
            }
        }
    }

    /// Every sequence of three steps from every overlay: each step does what it says, and a
    /// panel and the list never show together.
    @Test func everyStepLeavesOneOverlayAtMost() {
        let starts: [Step?] = [nil, .openSwitcher] + Step.panels.map { Step.open($0) }
        for start in starts {
            for a in Step.allCases {
                for b in Step.allCases {
                    for c in Step.allCases {
                        let shell = ShellState()
                        start?.apply(shell)
                        for step in [a, b, c] {
                            let before = shell.overlay
                            step.apply(shell)
                            #expect(shell.overlay == step.expected(from: before), "\(step) from \(before)")
                            #expect(!(shell.panel != nil && shell.showsSwitcher), "\(step) from \(before)")
                        }
                    }
                }
            }
        }
    }

    @Test func closingEverythingClosesTheList() {
        let shell = ShellState()
        shell.openSwitcher()
        shell.close()
        #expect(!shell.showsSwitcher)
        #expect(shell.overlay == .none)
    }

    @Test func openingThePanelOrTheListReplacesTheOther() {
        let shell = ShellState()
        shell.open(.secrets)
        shell.openSwitcher()
        #expect(shell.panel == nil && shell.showsSwitcher)
        shell.toggle(.jumpTo)
        #expect(shell.panel == .jumpTo && !shell.showsSwitcher)
    }

    /// A setup that ends after New computer closed and Secrets opened closes New computer only.
    @Test func aPanelClosingLateLeavesAnotherOpen() {
        let shell = ShellState()
        shell.open(.secrets)
        shell.close(.newComputer)
        #expect(shell.panel == .secrets)
        shell.close(.jumpTo)
        #expect(shell.panel == .secrets)
        shell.close(.secrets)
        #expect(shell.overlay == .none)
    }

    @Test func closingTheListLeavesAPanelOpen() {
        let shell = ShellState()
        shell.open(.newComputer)
        shell.closeSwitcher()
        #expect(shell.panel == .newComputer)
    }
}

// ---------------------------------------------------------------------------------------------
// Actions, as the views read them from the store
// ---------------------------------------------------------------------------------------------

@MainActor
@Suite(.serialized) struct StoreActionViewTests {
    /// Sets up and starts one computer through the store.
    func runningComputer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        try await h.converge("setup of \(name)")
        let c = try #require(h.store.projection?.computers.first { $0.name == name }?.id)
        await h.store.submitAnswered(.start(computer: c))
        try await h.eventually("\(name) running") { h.store.projection?.computer(c)?.state == .running && h.store.actions.isEmpty }
        h.engine.autoFinish = false
        return c
    }

    /// Overview's row and the menu bar's row of one link read one answer from the
    /// store, so both show it under way, and both say why the last one was not done once it
    /// ends. Neither keeps it: a row drawn again reads the same.
    @Test func everyViewOfALinkShowsTheSameAnswer() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let link = try #require(h.engine.requestLink(c))
        try await h.converge("link asked")
        #expect(LinkAnswer(store: h.store, link: link) == LinkAnswer(store: h.store, link: link))
        #expect(LinkAnswer(store: h.store, link: link).underWay == nil)

        h.engine.locked { h.engine.holdActions = true }
        _ = try started(h.store.submit(.approveLink(link: link)))
        let overview = LinkAnswer(store: h.store, link: link)
        let menuBar = LinkAnswer(store: h.store, link: link)
        #expect(overview == menuBar)
        #expect(overview.underWay == .approveLink)
        #expect(overview.isDisabled(live: true), "a second answer could be sent")
        #expect(h.store.submit(.denyLink(link: link)) == .notStarted(.alreadyUnderWay(h.store.actions[.link(link)]!.id)))
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()

        let missing: UInt64 = 9_999
        let refused = try started(h.store.submit(.denyLink(link: missing)))
        try await h.eventually("refused") { endOf(h, refused) != nil }
        let answer = LinkAnswer(store: h.store, link: missing)
        #expect(answer.underWay == nil)
        #expect(answer.problem == endOf(h, refused)?.text)
        #expect(answer.problem != nil)
        #expect(!answer.isDisabled(live: true))
        await h.stop()
    }

    /// A secret's attach, detach and delete are busy for as long as the store holds
    /// them under way, on the keys the rows read, whatever row or panel sent them.
    @Test func aSecretRowReadsItsBusyStateFromTheStore() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        await h.store.submitAnswered(.addSecret(name: "github", allowedHosts: ["a.example"], value: SecretBytes(copying: [1])))
        try await h.converge("secret added")
        let s = try #require(h.store.projection?.secrets.first { $0.name == "github" }?.id)

        h.engine.locked { h.engine.holdActions = true }
        let attach = try started(h.store.submit(.attachSecret(secret: s, computer: c, envVar: "TOKEN")))
        #expect(h.store.underWay(.attachment(secret: s, computer: c), kind: .attachSecret)?.id == attach)
        #expect(h.store.underWay(.attachment(secret: s, computer: c), kind: .detachSecret) == nil)
        let delete = try started(h.store.submit(.deleteSecret(secret: s)))
        #expect(h.store.actions[.secret(s)]?.id == delete)
        // A second attach from a row drawn again finds the first under way.
        #expect(h.store.blocked(.attachment(secret: s, computer: c)) == .alreadyUnderWay(attach))
        h.engine.autoFinish = true
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        try await h.eventually("both ended") { endOf(h, attach) != nil && endOf(h, delete) != nil }
        #expect(h.store.actions[.attachment(secret: s, computer: c)] == nil)
        await h.stop()
    }

    /// Escape on `RecorderTableView` clears a visible selection first; with nothing selected (or
    /// while hidden behind another lens), it hands Escape to the shell.
    @Test func recorderTableEscapeClearsVisibleSelectionThenCallsShell() {
        final class OneRowSource: NSObject, NSTableViewDataSource {
            func numberOfRows(in tableView: NSTableView) -> Int { 1 }
        }
        let source = OneRowSource()
        let table = RecorderTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record")))
        table.allowsEmptySelection = true
        table.dataSource = source
        table.reloadData()

        var escapes = 0
        table.onEscape = { escapes += 1 }

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.cancelOperation(nil)
        #expect(table.selectedRow == -1)
        #expect(escapes == 0)

        table.cancelOperation(nil)
        #expect(escapes == 1)

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.isInteractive = false
        table.cancelOperation(nil)
        #expect(table.selectedRow == 0)
        #expect(escapes == 2)
    }

    /// A Stop picked in Jump to or the menu bar waits for its confirmation only while
    /// it can still be sent as it was asked: in the history it was picked in, while the computer
    /// is there, not held, and running or paused.
    @Test func aConfirmationHoldsOnlyWhileItsActionCanBeSentAsAsked() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let history = h.store.projection?.history
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: history)
        #expect(stop.holds(in: h.store))
        #expect(stop.action.map { $0.key == .computer(c) && $0.kind == .stop } == true)
        #expect(!DestructiveConfirmation(kind: .stop, computer: c, history: "another").holds(in: h.store))
        #expect(!DestructiveConfirmation(kind: .stop, computer: 9_999, history: history).holds(in: h.store))
        #expect(DestructiveConfirmation(kind: .start, computer: c, history: history).action == nil)
        #expect(!DestructiveConfirmation(kind: .start, computer: c, history: history).holds(in: h.store))

        // Held by a pause under way: the confirmation goes.
        h.engine.locked { h.engine.holdActions = true }
        let pause = try started(h.store.submit(.pause(computer: c)))
        #expect(!stop.holds(in: h.store))
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, pause)
        h.engine.finishAll()
        try await h.eventually("paused") { h.store.projection?.computer(c)?.state == .paused && h.store.actions.isEmpty }
        #expect(stop.holds(in: h.store), "a paused computer can be stopped")

        // Stopped: nothing to stop.
        h.engine.autoFinish = true
        await h.store.submitAnswered(.resume(computer: c))
        try await h.eventually("running") { h.store.projection?.computer(c)?.state == .running && h.store.actions.isEmpty }
        await h.store.submitAnswered(.stop(computer: c))
        try await h.eventually("stopped") { h.store.projection?.computer(c)?.state == .stopped && h.store.actions.isEmpty }
        #expect(!stop.holds(in: h.store))
        await h.stop()
    }

    /// What a form says of its own action is the store's end: an unknown outcome is
    /// said to be unknown, never that the action was not done; a refusal says why; nothing is
    /// said of one done.
    @Test func aFormSaysTheEndTheStoreHolds() async throws {
        let refusal = SiloError.failed(.unknownComputer, message: "unknown_computer")
        #expect(SentAction.ended(.unknown).text == UserText.unknownActionOutcome)
        #expect(SentAction.ended(.refused(refusal)).text == refusal.userMessage)
        #expect(SentAction.ended(.failed(.driverFailed)).text == UserText.operationFailed(.driverFailed))
        #expect(SentAction.ended(.done(SiloAcceptedResult(link: 1))).text == nil)
        #expect(SentAction.ended(.done(SiloAcceptedResult(link: 1))).isDone)
        #expect(SentAction.notStarted(.notConnected).text == UserText.notConnectedForAction)
        #expect(SentAction.notStarted(.otherHistory).text == UserText.otherHistory)
        #expect(SentAction.notStarted(.alreadyUnderWay(ActionID(value: 1))).text == nil)
        for end in [ActionEnd.unknown, .refused(refusal), .failed(.driverFailed)] {
            #expect(SentAction.ended(end).text?.contains("not dropped") == false)
        }

        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let refusedDrop = h.store.submit(.drop(computer: 9_999))
        let id = try started(refusedDrop)
        try await h.eventually("refused") { endOf(h, id) != nil }
        #expect(h.store.sent(refusedDrop) == .ended(.refused(refusal)))
        #expect(h.store.sent(nil) == nil)

        h.engine.locked { h.engine.holdActions = true }
        let stop = h.store.submit(.stop(computer: c))
        let stopId = try started(stop)
        #expect(h.store.sent(stop)?.isBusy == true)
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, stopId)
        // Accepted and waiting for its operation: busy, not done, nothing to say yet.
        #expect(h.store.sent(stop)?.isBusy == true)
        #expect(h.store.sent(stop)?.isDone == false)
        #expect(h.store.sent(stop)?.text == nil)
        h.engine.finishAll()
        try await h.eventually("stopped") { h.store.sent(stop)?.isDone == true }
        await h.stop()
    }

    /// Why the last change of a host, the mode or a port was not done is said beside
    /// its control, read from the store, and only while no other change of it is under way.
    @Test func aRefusalInTheSettingsSheetIsSaidBesideItsControl() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let port = try started(h.store.submit(.closePort(port: 9_999)))
        let mode = try started(h.store.submit(.setNetworkMode(computer: 9_999, mode: .limited)))
        try await h.eventually("refused") { endOf(h, port) != nil && endOf(h, mode) != nil }
        #expect(h.store.lastProblem(.port(9_999)) == endOf(h, port)?.text)
        #expect(h.store.lastProblem(.port(9_999)) != nil)
        #expect(h.store.lastProblem(.networkMode(computer: 9_999)) == endOf(h, mode)?.text)

        h.engine.locked { h.engine.holdActions = true }
        let changed = try started(h.store.submit(.setNetworkMode(computer: c, mode: .limited)))
        #expect(h.store.lastProblem(.networkMode(computer: c)) == nil)
        h.engine.locked { h.engine.holdActions = false }
        h.engine.releaseActions()
        _ = try await answered(h, changed)
        #expect(h.store.lastProblem(.networkMode(computer: c)) == nil, "a change under way or done says no problem")
        await h.stop()
    }

    /// A Stop, Drop or Restore asked in one history is sent in that history only.
    /// After a rebuild whose computer and checkpoint have the same numbers, confirming it
    /// sends nothing.
    @Test func aWorkspaceConfirmationIsSentOnlyInTheHistoryItWasAskedIn() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        h.engine.autoFinish = true
        await h.store.submitAnswered(.createCheckpoint(computer: c))
        try await h.eventually("checkpoint") { h.store.projection?.computer(c)?.lastCheckpoint != nil && h.store.actions.isEmpty }
        let cp = try #require(h.store.projection?.computer(c)?.lastCheckpoint)
        let asked = h.store.projection?.history
        let confirmations = [
            DestructiveConfirmation(kind: .stop, computer: c, history: asked),
            DestructiveConfirmation(kind: .drop, computer: c, history: asked),
            DestructiveConfirmation(kind: .restoreCheckpoint, computer: c, history: asked, checkpoint: cp),
        ]
        h.engine.autoFinish = false
        h.engine.rebuild()
        try await h.eventually("new history") { h.store.projection?.history != asked && h.converged }
        #expect(h.store.projection?.computer(c) != nil, "the new history has no computer \(c)")
        let calls = h.engine.locked { h.engine.clientCalls }
        for confirmation in confirmations {
            #expect(!confirmation.holds(in: h.store))
            #expect(confirmation.send(in: h.store) == .notStarted(.otherHistory), "\(confirmation.kind)")
        }
        #expect(h.engine.locked { h.engine.clientCalls } == calls, "a confirmation of the history before reached the engine")
        await h.stop()
    }

    /// A confirmation does not hold while the engine is not connected, so its button
    /// is off instead of sending into nothing.
    @Test func aConfirmationNeedsALiveConnection() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let stop = DestructiveConfirmation(kind: .stop, computer: c, history: h.store.projection?.history)
        #expect(stop.holds(in: h.store))
        h.engine.crash()
        try await h.eventually("disconnected") { h.disconnected }
        #expect(!stop.holds(in: h.store))
        h.engine.restart()
        await h.stop()
    }

    /// A second activation of a form that finds its own action under way leaves that
    /// action recorded, so the form still follows it.
    @Test func aSecondActivationKeepsTheFormsOwnAction() {
        let own = ActionID(value: 7)
        var mine: Submission? = .started(own)
        mine.record(.notStarted(.alreadyUnderWay(own)))
        #expect(mine == .started(own))
        var other: Submission?
        other.record(.notStarted(.alreadyUnderWay(own)))
        #expect(other == .notStarted(.alreadyUnderWay(own)))
        other.record(.started(ActionID(value: 8)))
        #expect(other == .started(ActionID(value: 8)))
    }

    /// A secret's value held by another key's call is said as such.
    @Test func aSecretValueInUseIsSaid() {
        #expect(SentAction.notStarted(.secretValueInUse(ActionID(value: 1))).text != nil)
        #expect(SentAction.notStarted(.alreadyUnderWay(ActionID(value: 1))).text == nil)
    }

    /// The new computer panel opens the computer the engine said it made, in the
    /// history it was asked in only, and finds it by its name when the answer names none.
    @Test func theNewComputerPanelOpensOnlyWhatItMadeInItsHistory() async throws {
        let h = Harness()
        try await h.start()
        let c = try await runningComputer(h)
        let history = h.store.projection?.history
        let named = SiloAcceptedResult(op: nil, computer: c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: history, store: h.store) == c)
        #expect(NewComputerPanel.computerToOpen(after: named, name: "dev-box", askedIn: "another", store: h.store) == nil)
        #expect(NewComputerPanel.computerToOpen(after: SiloAcceptedResult(), name: "dev-box", askedIn: history, store: h.store) == c)
        #expect(NewComputerPanel.computerToOpen(after: SiloAcceptedResult(), name: "nowhere", askedIn: history, store: h.store) == nil)
        await h.stop()
    }

    func started(_ submission: Submission) throws -> ActionID {
        guard case .started(let id) = submission else { throw TimedOut(description: "not started: \(submission)") }
        return id
    }

    /// Waits until the engine answered the call of action `id`.
    func answered(_ h: Harness, _ id: ActionID) async throws -> ActionID {
        try await h.eventually("answered") { underWayOf(h, id).map { $0.phase != .sending } ?? true }
        return id
    }
}

// ---------------------------------------------------------------------------------------------
// Copying a receipt
// ---------------------------------------------------------------------------------------------

struct ReceiptCopyTests {
    let first = ReceiptKey.receipt(1)
    let second = ReceiptKey.receipt(2)

    @Test func aCopyOfTheReceiptShownIsWritten() throws {
        var copy = ReceiptCopy()
        let roundBegun = copy.begin(first, format: .markdown)
        let round = try #require(roundBegun)
        #expect(copy.isCopying)
        let again = copy.begin(first, format: .markdown)
        #expect(again == nil)
        var written: [String] = []
        let wrote = copy.deliver("text", key: first, round: round, cancelled: false) { written.append($0) }
        #expect(wrote)
        #expect(written == ["text"])
        #expect(copy.showsCopied(.markdown))
        copy.settle(round: round)
        #expect(copy.phase == .idle)
    }

    /// The strip moved to another receipt, and copied it, before the first export ended.
    @Test func aStaleCopyNeverWritesTheClipboard() throws {
        var copy = ReceiptCopy()
        let oldBegun = copy.begin(first, format: .markdown)
        let old = try #require(oldBegun)
        copy.reset()
        let newBegun = copy.begin(second, format: .markdown)
        let new = try #require(newBegun)
        var written: [String] = []
        let wroteOld = copy.deliver("old text", key: first, round: old, cancelled: false) { written.append($0) }
        #expect(!wroteOld)
        #expect(written.isEmpty)
        #expect(copy.phase == .copying(second, format: .markdown, round: new))
        let wroteNew = copy.deliver("new text", key: second, round: new, cancelled: false) { written.append($0) }
        #expect(wroteNew)
        #expect(written == ["new text"])
        // The old copy's "Copied" mark does not clear the new one's.
        copy.settle(round: old)
        #expect(copy.showsCopied(.markdown))
    }

    @Test func aCancelledOrFailedCopyWritesNothing() throws {
        var copy = ReceiptCopy()
        let roundBegun = copy.begin(first, format: .markdown)
        let round = try #require(roundBegun)
        var written: [String] = []
        let wroteCancelled = copy.deliver("text", key: first, round: round, cancelled: true) { written.append($0) }
        #expect(!wroteCancelled)
        #expect(copy.isCopying)
        let wroteFailed = copy.deliver(nil, key: first, round: round, cancelled: false) { written.append($0) }
        #expect(!wroteFailed)
        #expect(written.isEmpty)
        #expect(copy.phase == .idle)
    }
}

// ---------------------------------------------------------------------------------------------
// Quitting
// ---------------------------------------------------------------------------------------------

struct TerminationPhaseTests {
    @Test func theFirstQuitWaitsAndAppKitIsAnsweredOnce() {
        var phase = TerminationPhase.running
        let first = phase.askToQuit()
        #expect(first == .waitForStore)
        #expect(phase == .stopping)
        // The store closed, then the wait ran out: one answer.
        let storeClosed = phase.reply()
        let waitRanOut = phase.reply()
        #expect(storeClosed && !waitRanOut)
        #expect(phase == .replied)
        let late = phase.askToQuit()
        #expect(late == .quitNow)
        #expect(phase == .replied)
    }

    /// A second Quit while the first waits quits at once, and no answer follows it.
    @Test func aSecondQuitQuitsAtOnce() {
        var phase = TerminationPhase.running
        let first = phase.askToQuit()
        let second = phase.askToQuit()
        let reply = phase.reply()
        #expect(first == .waitForStore && second == .quitNow && !reply)
    }

    @Test func nothingAnswersAQuitNeverAsked() {
        var phase = TerminationPhase.running
        let reply = phase.reply()
        #expect(!reply)
        #expect(phase == .running)
    }
}
