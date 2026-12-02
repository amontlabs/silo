import SiloClient
import Testing

@testable import SiloAppCore
@testable import SiloAppUI

// The states of the app's views that must never be held: a panel and the list of computers
// showing together, a panel closing another, an action's end read from another action's
// notice or from the form as it was edited since, a copy written for a receipt no longer shown,
// and a quit answered twice.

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
// An action sent from a form
// ---------------------------------------------------------------------------------------------

@MainActor
struct ActionSendTests {
    typealias Send = ActionSend<String>

    private func pending(_ id: UInt64, _ summary: ActionSummary = ActionSummary(kind: .start, computer: 1)) -> PendingAction {
        PendingAction(id: id, summary: summary, phase: .sending)
    }

    private func end(
        _ send: Send, pending: [PendingAction] = [], outcome: ActionOutcome?, reached: (String) -> Bool = { _ in false }
    ) -> SiloAppUI.ActionEnd? {
        send.end(pending: pending, outcome: { _ in outcome }, reached: reached)
    }

    @Test func itEndsAsTheStoreSaysForItsOwnId() {
        let send = Send.pending(id: 7, "web", wasReached: false)
        let refusal = SiloError.failed(.invalidInput, message: "invalid_input")
        #expect(end(send, pending: [pending(7)], outcome: .pending) == nil)
        #expect(end(send, pending: [pending(7)], outcome: .unknown) == nil)
        #expect(end(send, outcome: .succeeded) == .succeeded)
        #expect(end(send, outcome: .failed(refusal)) == .refused(refusal))
        #expect(end(send, outcome: .unknown) == .unknown)
        #expect(end(send, outcome: nil) == .unknown)
        // The state settles an outcome the store cannot tell, unless it showed it already.
        #expect(end(send, outcome: .unknown, reached: { _ in true }) == .succeeded)
        #expect(end(.pending(id: 7, "web", wasReached: true), outcome: .unknown, reached: { _ in true }) == .unknown)
        #expect(end(.unsent, outcome: nil) == .notSent)
        #expect(end(.idle, outcome: .succeeded) == nil)
        #expect(end(.sending(SendToken.next(), "web", wasReached: false), outcome: .succeeded) == nil)
    }

    /// Another action of the store, waiting or ended, says nothing of this one.
    @Test func anotherActionNeverEndsIt() {
        let send = Send.pending(id: 7, "web", wasReached: false)
        let ids: [UInt64: ActionOutcome] = [7: .succeeded, 8: .failed(.failed(.invalidInput, message: "x"))]
        #expect(send.end(pending: [pending(8)], outcome: { ids[$0] }, reached: { _ in false }) == .succeeded)
        #expect(send.isBusy(pending: [pending(8)]) == false)
    }

    /// What is checked against the state is what was sent, never the form as edited since.
    @Test func theStateIsCheckedAgainstWhatWasSent() throws {
        var send = Send.idle
        let tokenBegan = send.begin("web", wasReached: false, pending: [], next: nil)
        let token = try #require(tokenBegan)
        send.storeAnswered(token: token, id: 7)
        var checked: [String] = []
        let ended = send.end(pending: [], outcome: { _ in .unknown }, reached: { checked.append($0); return $0 == "web" })
        #expect(checked == ["web"])
        #expect(ended == .succeeded)
    }

    @Test func itIsBusyFromTheClickUntilTheStoreNoLongerHoldsIt() throws {
        var send = Send.idle
        #expect(!send.isBusy(pending: []))
        let tokenBegan = send.begin("web", wasReached: false, pending: [], next: nil)
        let token = try #require(tokenBegan)
        #expect(send.isBusy(pending: []))
        // A second click while it is on its way sends nothing.
        let againOnItsWay = send.begin("other", wasReached: false, pending: [], next: nil)
        #expect(againOnItsWay == nil)
        #expect(send.asked == "web")
        send.storeAnswered(token: token, id: 7)
        #expect(send == .pending(id: 7, "web", wasReached: false))
        #expect(send.isBusy(pending: [pending(7)]))
        let againPending = send.begin("other", wasReached: false, pending: [pending(7)], next: nil)
        #expect(againPending == nil)
        #expect(!send.isBusy(pending: []))
    }

    /// A form reopened while the action it would send waits is busy, and sends nothing.
    @Test func theSameActionWaitingFromAClosedFormMakesItBusy() {
        let setup = ActionSummary(kind: .setup, computer: nil, subject: "web")
        let other = ActionSummary(kind: .setup, computer: nil, subject: "db")
        var send = Send.idle
        #expect(send.isBusy(pending: [pending(3, setup)], next: setup))
        let same = send.begin("web", wasReached: false, pending: [pending(3, setup)], next: setup)
        #expect(same == nil)
        #expect(send == .idle)
        #expect(!send.isBusy(pending: [pending(3, setup)], next: other))
        let another = send.begin("db", wasReached: false, pending: [pending(3, setup)], next: other)
        #expect(another != nil)
    }

    /// A form cancelled while its call was on its way takes no id when the call returns.
    @Test func aFormResetMeanwhileIgnoresTheLateAnswer() throws {
        var send = Send.idle
        let tokenBegan = send.begin("web", wasReached: false, pending: [], next: nil)
        let token = try #require(tokenBegan)
        send = .idle
        send.storeAnswered(token: token, id: 7)
        #expect(send == .idle)
        #expect(send.id == nil)
        let unsentToken = SendToken.next()
        var unsent = Send.sending(unsentToken, "web", wasReached: false)
        unsent.storeAnswered(token: unsentToken, id: nil)
        #expect(unsent == .unsent)
    }

    /// Closing one port waits on that port only: another port's Close stays free and sends,
    /// while a second close of the same port is busy and sends nothing.
    @Test func closingOnePortLeavesAnotherFreeToClose() {
        let closeA = UserAction.closePort(port: 1).summary
        let closeB = UserAction.closePort(port: 2).summary
        let waiting = [pending(3, closeA)]
        var rowB = ActionSend<UInt64>.idle
        #expect(!rowB.isBusy(pending: waiting, next: closeB))
        let sentB = rowB.begin(2, wasReached: false, pending: waiting, next: closeB)
        #expect(sentB != nil)
        var rowA = ActionSend<UInt64>.idle
        #expect(rowA.isBusy(pending: waiting, next: closeA))
        let sentA = rowA.begin(1, wasReached: false, pending: waiting, next: closeA)
        #expect(sentA == nil)
        #expect(rowA == .idle)
    }

    /// A form says what the store's notice says when the connection changed or the engine
    /// started a new history before its action was sent: nothing was changed.
    @Test func aRefusalBeforeSendingReadsAsTheStoresNotice() {
        let closed = SiloError.failed(.handleClosed, message: "handle_closed")
        let otherHistory = SiloError.failed(.historyChanged, message: "history_changed")
        #expect(SiloAppUI.ActionEnd.refused(closed).text == UserText.connectionReplacedForAction)
        #expect(SiloAppUI.ActionEnd.refused(otherHistory).text == UserText.otherHistory)
        let refusal = SiloError.failed(.invalidInput, message: "invalid_input")
        #expect(SiloAppUI.ActionEnd.refused(refusal).text == refusal.userMessage)
    }

    /// A call of a send the form reset never answers a send begun since: its id is not taken.
    @Test func aLateAnswerOfAResetSendNeverAttachesToANewerOne() throws {
        var send = Send.idle
        let staleBegan = send.begin("web", wasReached: false, pending: [], next: nil)
        let stale = try #require(staleBegan)
        send = .idle
        let freshBegan = send.begin("db", wasReached: false, pending: [], next: nil)
        let fresh = try #require(freshBegan)
        #expect(fresh != stale)
        send.storeAnswered(token: stale, id: 7)
        #expect(send.id == nil, "the answer of the reset send was taken by the newer one")
        #expect(send.asked == "db")
        send.storeAnswered(token: fresh, id: 8)
        #expect(send == .pending(id: 8, "db", wasReached: false))
    }

    /// On the real store: an action that succeeds while another is refused, with its notice,
    /// ends as succeeded, and the refused one as refused.
    @Test func onTheStoreTheEndIsTheActionsOwn() async throws {
        let h = Harness()
        try await h.start()
        h.engine.autoFinish = true
        await h.store.perform(.setUpComputer(name: "web", networkMode: .open))
        try await h.converge("setup")
        let c = try #require(h.store.projection?.computers.first { $0.name == "web" }?.id)

        var started = Send.idle
        let startTokenBegan = started.begin("start", wasReached: false, pending: h.store.pendingActions, next: nil)
        let startToken = try #require(startTokenBegan)
        started.storeAnswered(token: startToken, id: await h.store.perform(.start(computer: c)))
        var refused = Send.idle
        let refusalTokenBegan = refused.begin("missing", wasReached: false, pending: h.store.pendingActions, next: nil)
        let refusalToken = try #require(refusalTokenBegan)
        refused.storeAnswered(token: refusalToken, id: await h.store.perform(.start(computer: 9_999)))
        try await h.converge("both answered")
        #expect(h.store.toasts.items.contains { $0.kind == .error })

        let outcome = { (id: UInt64) in h.store.actionOutcome(for: id) }
        #expect(started.end(pending: h.store.pendingActions, outcome: outcome, reached: { _ in false }) == .succeeded)
        guard case .refused = refused.end(pending: h.store.pendingActions, outcome: outcome, reached: { _ in false }) else {
            Issue.record("the start of a computer that is not there did not end refused")
            await h.stop()
            return
        }
        await h.stop()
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
