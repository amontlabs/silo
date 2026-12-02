import SiloAppCore
import SiloClient

// Every view reads the actions from `SiloStore.actions`: at most one under way per `ActionKey`,
// and how the last one on each key ended. Two views of the same key show the same, and a view
// drawn again shows what the store holds. A view keeps only what was typed, a confirmation it
// asks for, and, for a form that closes once its own action is done, that action's
// `Submission`.

/// What a form shows of the action it sent, read from the store by the action's id.
enum SentAction: Equatable {
    /// The store sent nothing.
    case notStarted(NotStarted)
    case underWay(ActionUnderWay)
    case ended(ActionEnd)

    /// What a form says while the outcome of its action is not known.
    static let unknownText = "Outcome unknown until the engine's state shows it."

    var isBusy: Bool {
        if case .underWay = self { return true }
        return false
    }

    var isDone: Bool {
        if case .ended(.done) = self { return true }
        return false
    }

    /// What the form says under its buttons: why the action was not done, or that its outcome
    /// is not known yet. Nil while it is on its way, and once it is done.
    var text: String? {
        switch self {
        case .notStarted(let why): why.text
        case .underWay(let action): action.isUnknown ? Self.unknownText : nil
        case .ended(let end): end.text
        }
    }
}

extension NotStarted {
    /// Why nothing was sent, as a form says it. Nil when another action is under way on the
    /// same key: the form shows that one as busy.
    var text: String? {
        switch self {
        case .notConnected: UserText.notConnectedForAction
        case .otherHistory: UserText.otherHistory
        case .alreadyUnderWay: nil
        case .secretValueInUse: UserText.secretValueInUse
        }
    }
}

extension Optional where Wrapped == Submission {
    /// Records what a form's submit did. A second activation that found the form's own action
    /// under way, before the form was drawn busy, leaves that action recorded: the form goes on
    /// following it.
    mutating func record(_ new: Submission) {
        if case .started(let own)? = self, new == .notStarted(.alreadyUnderWay(own)) { return }
        self = new
    }
}

extension SiloStore {
    /// How the action a form sent stands: nil when it sent none, or when its end is too old to
    /// be kept.
    func sent(_ submission: Submission?) -> SentAction? {
        switch submission {
        case nil:
            return nil
        case .notStarted(let why):
            return .notStarted(why)
        case .started(let id):
            switch actions[id] {
            case nil: return nil
            case .underWay(let action): return .underWay(action)
            case .ended(let ended): return .ended(ended.end)
            }
        }
    }

    /// Why the last action on `key` was not done, while none is under way on it: what a control
    /// says beside itself, so a refusal inside a sheet is never only a notice behind it.
    func lastProblem(_ key: ActionKey) -> String? {
        guard actions[key] == nil else { return nil }
        return actions.lastEnd(key)?.end.text
    }

    /// The action under way on `key` when it is of `kind`: the one a button of that kind shows
    /// as busy.
    func underWay(_ key: ActionKey, kind: UserAction.Kind) -> ActionUnderWay? {
        guard let action = actions[key], action.kind == kind else { return nil }
        return action
    }

    /// What holds `computer` right now, in words: the engine's operation (including one started
    /// by another client), an action this app sent, or the computer's own state.
    func computerBusyTitle(_ computer: ComputerRow) -> String {
        if let op = computer.op, let kind = projection?.operation(op)?.kind {
            return kind.workspaceBusyTitle
        }
        if let action = actions[.computer(computer.id)] {
            return action.isUnknown ? "Outcome unknown" : action.kind.progressText
        }
        return computer.state.title
    }
}

/// A destructive action asked for, that waits for the person to confirm it: in Jump to or the
/// menu bar's row, or in the workspace's sheet or popover. What it acts on and the history it
/// was asked in are taken when it is asked, so a confirmation is sent in that history only.
struct DestructiveConfirmation: Equatable, Identifiable {
    let kind: UserAction.Kind
    let computer: UInt64
    /// The history the list showed when it was picked.
    let history: String?
    /// The checkpoint a restore goes back to.
    var checkpoint: UInt64?

    var id: String { "\(kind.rawValue)-\(computer)-\(checkpoint ?? 0)-\(history ?? "")" }

    /// The action, for a kind that acts on the computer alone: nil for any other, which no list
    /// offers.
    var action: UserAction? {
        switch kind {
        case .stop: .stop(computer: computer)
        case .drop: .drop(computer: computer)
        case .restoreCheckpoint: checkpoint.map { .restoreCheckpoint(computer: computer, checkpoint: $0) }
        default: nil
        }
    }

    /// Sends the action confirmed, in the history it was asked in: in another, the store sends
    /// nothing.
    @MainActor @discardableResult
    func send(in store: SiloStore) -> Submission {
        guard let action else { return .notStarted(.otherHistory) }
        return store.submit(action, history: history)
    }

    /// Whether it may still be confirmed: the engine is connected, the history it was asked in
    /// is shown, the computer is there and not held, and its state still offers the action.
    @MainActor
    func holds(in store: SiloStore) -> Bool {
        guard action != nil, store.connectionState.isLive, store.projection?.history == history,
              let row = store.projection?.computer(computer), !store.computerIsHeld(computer)
        else { return false }
        switch kind {
        case .stop: return row.state == .running || row.state == .paused
        default: return true
        }
    }
}
