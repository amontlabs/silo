import SiloAppCore
import SiloClient
import Synchronization
import SwiftUI

/// How an action a form sent ended, as the store says.
enum ActionEnd: Equatable {
    /// The engine carried it out, or the engine's state now shows what was asked.
    case succeeded
    /// The engine or the library refused it.
    case refused(SiloError)
    /// The store cannot say whether it was carried out, and the engine's state does not show
    /// what was asked.
    case unknown
    /// It was never sent: the app was not connected.
    case notSent

    static let unknownText = "Its outcome is not known, and the engine's state does not show it."

    /// What a form that stays open says of an end that is not a success.
    var text: String? {
        switch self {
        case .succeeded: nil
        case .refused(let error): Self.refusalText(error)
        case .unknown: Self.unknownText
        case .notSent: UserText.notConnectedForAction
        }
    }

    /// What a refusal says: the store's own notice for a call the library refused before
    /// sending it, which changed nothing, and the error's message for any other.
    private static func refusalText(_ error: SiloError) -> String {
        switch error.code {
        case .handleClosed: UserText.connectionReplacedForAction
        case .historyChanged: UserText.otherHistory
        default: error.userMessage
        }
    }
}

/// The number of one send of a form, never given twice while the app runs: a call's answer is
/// taken only by the send that made the call.
struct SendToken: Hashable, Sendable {
    let value: UInt64

    private static let last = Atomic<UInt64>(0)

    static func next() -> SendToken {
        SendToken(value: last.add(1, ordering: .relaxed).newValue)
    }
}

/// An action a form sends, from the click until its end.
///
/// What was asked is frozen in it when it is sent, so a form edited meanwhile changes nothing of
/// how its end is read. Its end is the store's outcome for its own id, never a notice about
/// something else. It is busy from the click until the store no longer holds it pending: while
/// the call is on its way, while its operation runs, and while its outcome is unknown.
enum ActionSend<Asked: Equatable>: Equatable {
    case idle
    /// The call is on its way: the store has not handed back the action's id. `token` is this
    /// send's own, which the call's answer must name. `wasReached`: the engine's state already
    /// showed what was asked when it was sent, so showing it after says nothing of the action.
    case sending(SendToken, Asked, wasReached: Bool)
    /// The store made pending action `id` for it.
    case pending(id: UInt64, Asked, wasReached: Bool)
    /// The store did not send it.
    case unsent

    /// What was asked, while it is on its way or pending.
    var asked: Asked? {
        switch self {
        case .sending(_, let asked, _), .pending(_, let asked, _): asked
        case .idle, .unsent: nil
        }
    }

    /// The pending action's id, once the store handed it back.
    var id: UInt64? {
        if case .pending(let id, _, _) = self { return id }
        return nil
    }

    /// Whether this form's own action waits: on its way, or pending in the store.
    func isBusy(pending: [PendingAction]) -> Bool {
        switch self {
        case .idle, .unsent: false
        case .sending: true
        case .pending(let id, _, _): pending.contains { $0.id == id }
        }
    }

    /// Whether the form is busy: its own action waits, or the action it would send now, `next`,
    /// already waits in the store, sent from a form that has closed since.
    func isBusy(pending: [PendingAction], next: ActionSummary?) -> Bool {
        if isBusy(pending: pending) { return true }
        guard let next else { return false }
        return pending.contains { $0.summary == next }
    }

    /// Starts sending what was asked, unless the form is busy. Returns the send's token, which
    /// its call's answer names, or nil when it did not start.
    mutating func begin(_ asked: Asked, wasReached: Bool, pending: [PendingAction], next: ActionSummary?) -> SendToken? {
        guard !isBusy(pending: pending, next: next) else { return nil }
        let token = SendToken.next()
        self = .sending(token, asked, wasReached: wasReached)
        return token
    }

    /// The store answered the call of send `token` with the pending action's id, or nil when it
    /// did not send it. Only that send, still on its way, takes the answer: a form reset
    /// meanwhile ignores it, and so does a send begun since.
    mutating func storeAnswered(token: SendToken, id: UInt64?) {
        guard case .sending(let own, let asked, let wasReached) = self, own == token else { return }
        self = id.map { .pending(id: $0, asked, wasReached: wasReached) } ?? .unsent
    }

    /// How the action ended, or nil while it waits or when nothing was sent. `outcome` is the
    /// store's outcome by id. The engine's state settles an outcome the store does not know: it
    /// succeeded if the state shows what was asked and did not before.
    func end(
        pending: [PendingAction], outcome: (UInt64) -> ActionOutcome?, reached: (Asked) -> Bool
    ) -> ActionEnd? {
        switch self {
        case .idle, .sending:
            return nil
        case .unsent:
            return .notSent
        case .pending(let id, let asked, let wasReached):
            guard !pending.contains(where: { $0.id == id }) else { return nil }
            switch outcome(id) {
            case .succeeded:
                return .succeeded
            case .failed(let error):
                return .refused(error)
            case .unknown, .pending, nil:
                // No longer pending, so `.pending` is only an outcome the store has not written:
                // it is read like one it cannot tell.
                return !wasReached && reached(asked) ? .succeeded : .unknown
            }
        }
    }
}

extension ActionSend {
    /// Sends the action `make` builds, if the form is not busy. `make` runs only once the send
    /// started, so a value it takes leaves its field only to be sent; it returns nil to send
    /// nothing. The action is sent in the history shown at the click, the one the form was
    /// drawn in: one that reaches the store after the engine was rebuilt is not sent in the new
    /// history (`SiloStore.perform`). Returns the task that hands the action's id back, for a
    /// form that stops following it when it goes.
    @MainActor @discardableResult
    static func run(
        _ asked: Asked, store: SiloStore, state: Binding<Self>, next: ActionSummary?,
        reached: (Asked) -> Bool = { _ in false }, action make: () -> UserAction?
    ) -> Task<Void, Never>? {
        guard let token = state.wrappedValue.begin(
            asked, wasReached: reached(asked), pending: store.pendingActions, next: next)
        else { return nil }
        guard let action = make() else {
            state.wrappedValue = .idle
            return nil
        }
        let history = store.projection?.history
        return Task { @MainActor in
            let id = await store.perform(action, history: history)
            guard !Task.isCancelled else { return }
            state.wrappedValue.storeAnswered(token: token, id: id)
        }
    }

    /// Sends `action`, if the form is not busy and no action like it waits.
    @MainActor @discardableResult
    static func run(
        _ action: UserAction, asked: Asked, store: SiloStore, state: Binding<Self>,
        reached: (Asked) -> Bool = { _ in false }
    ) -> Task<Void, Never>? {
        run(asked, store: store, state: state, next: action.summary, reached: reached) { action }
    }
}

extension View {
    /// Runs `ended` once the action sent through `state` ends, with what was asked, and makes
    /// the form idle again. Only a form on screen hears its end.
    func onActionEnd<Asked: Equatable>(
        _ state: Binding<ActionSend<Asked>>, store: SiloStore, reached: @escaping @MainActor (Asked) -> Bool = { _ in false },
        ended: @escaping @MainActor (ActionEnd, Asked?) -> Void
    ) -> some View {
        let check = { @MainActor in
            let send = state.wrappedValue
            guard let end = send.end(pending: store.pendingActions, outcome: store.actionOutcome(for:), reached: reached)
            else { return }
            state.wrappedValue = .idle
            ended(end, send.asked)
        }
        return onChange(of: state.wrappedValue) { check() }
            .onChange(of: store.pendingActions.map(\.id)) { check() }
    }
}
