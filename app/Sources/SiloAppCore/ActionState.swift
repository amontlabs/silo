import SiloClient

/// The number of one action the store started. Given in order, and never twice while the app
/// runs.
public struct ActionID: Hashable, Sendable, Comparable {
    public let value: UInt64

    public init(value: UInt64) {
        self.value = value
    }

    public static func < (a: ActionID, b: ActionID) -> Bool { a.value < b.value }
}

/// What an action acts on. At most one action is under way per key: a second one asked while
/// the first is under way is not sent (`OneCallPerKey`).
public enum ActionKey: Hashable, Sendable {
    /// `start`, `stop`, `pause`, `resume`, `drop`, `restoreCheckpoint`, `createCheckpoint`.
    case computer(UInt64)
    /// `setUpComputer` and `fork`: the computer they make, by its name.
    case newComputer(name: String)
    /// `setNetworkMode`.
    case networkMode(computer: UInt64)
    /// `allowHost` and `revokeHost`.
    case host(computer: UInt64, host: String)
    /// `addSecret`: the secret it makes, by its name.
    case newSecret(name: String)
    /// `attachSecret` and `detachSecret`.
    case attachment(secret: UInt64, computer: UInt64)
    /// `deleteSecret`.
    case secret(UInt64)
    /// `approveLink` and `denyLink`.
    case link(UInt64)
    /// `openPort`: the port it opens, by the computer's port.
    case newPort(computer: UInt64, guestPort: UInt16)
    /// `closePort`.
    case port(UInt64)
}

/// Where an action under way stands.
public enum ActionPhase: Equatable, Sendable {
    /// The call is on its way to the engine.
    case sending
    /// The engine accepted the call and started operation `op`. `reaching` is the engine's event
    /// number read right after the acceptance, on the same handle; nil until a state that surely
    /// holds the acceptance gives it one. It ends when `follow` says how the operation ended, or
    /// `unknown` once a state at `reaching` or later shows it not running.
    case waitingOp(UInt64, accepted: SiloAcceptedResult, reaching: UInt64?)
    /// The engine accepted the call and started no operation: it ends `done` once the state
    /// shown is at `reaching` or later, so the state shows what it did (`DoneMeansShown`).
    case waitingState(accepted: SiloAcceptedResult, reaching: UInt64?)
    /// The call may or may not have been carried out. It ends `unknown` once a connection opened
    /// after connection `lostAfter` is live.
    case unknownOutcome(lostAfter: UInt64)
}

/// How an action ended. Once written, an end is never written again (`EndIsFinal`).
public enum ActionEnd: Equatable, Sendable {
    /// The engine carried it out, and the state shown holds it.
    case done(SiloAcceptedResult)
    /// The engine or the library refused it: nothing was changed.
    case refused(SiloError)
    /// Its operation ended with this failure.
    case failed(SiloErrorCode)
    /// It may or may not have been carried out: the state shown is the engine's.
    case unknown

    /// What the person reads of the end: nil for `done`.
    public var text: String? {
        switch self {
        case .done:
            nil
        case .refused(let error):
            switch error.code {
            case .handleClosed: UserText.connectionReplacedForAction
            case .historyChanged: UserText.otherHistory
            default: error.userMessage
            }
        case .failed(let code):
            UserText.operationFailed(code)
        case .unknown:
            UserText.unknownActionOutcome
        }
    }
}

/// An action the store sent and that has not ended. The state shown never changes for it: only
/// the engine's states change it (`AppShowsOnlyRealStates`).
public struct ActionUnderWay: Equatable, Sendable, Identifiable {
    public let id: ActionID
    public let key: ActionKey
    public let kind: UserAction.Kind
    /// The connection its call went on.
    public let connectionId: UInt64
    public internal(set) var phase: ActionPhase

    public var isUnknown: Bool {
        if case .unknownOutcome = phase { return true }
        return false
    }

    /// The operation it waits for, once the engine accepted it with one.
    public var waitingOp: UInt64? {
        if case .waitingOp(let op, _, _) = phase { return op }
        return nil
    }
}

/// An action that ended.
public struct ActionEnded: Equatable, Sendable, Identifiable {
    public let id: ActionID
    public let key: ActionKey
    public let kind: UserAction.Kind
    public let end: ActionEnd
}

public enum ActionState: Equatable, Sendable {
    case underWay(ActionUnderWay)
    case ended(ActionEnded)
}

/// Why `submit` sent nothing.
public enum NotStarted: Equatable, Sendable {
    /// No connection is live.
    case notConnected
    /// The action names something by a number of another history than the one shown.
    case otherHistory
    /// Action `ActionID` is under way on the same key.
    case alreadyUnderWay(ActionID)
    /// The secret's value passed is held by the queued call of action `ActionID`, on another
    /// key, which sends it and then wipes it.
    case secretValueInUse(ActionID)
}

/// What `submit` did.
public enum Submission: Equatable, Sendable {
    case started(ActionID)
    case notStarted(NotStarted)
}

/// Every action under way, at most one per key, and the most recent ends.
public struct ActionStates: Equatable, Sendable {
    /// How many ends are kept by id, and how many keys keep their last end.
    public static let endCapacity = 256

    private var byKey: [ActionKey: ActionUnderWay] = [:]
    private var keyOf: [ActionID: ActionKey] = [:]
    private var ends: [ActionID: ActionEnded] = [:]
    /// Oldest first.
    private var endOrder: [ActionID] = []
    private var lastEnds: [ActionKey: ActionEnded] = [:]
    /// The keys of `lastEnds`, the one that ended longest ago first.
    private var lastEndOrder: [ActionKey] = []

    public init() {}

    /// The action under way on `key`.
    public subscript(key: ActionKey) -> ActionUnderWay? { byKey[key] }

    /// Action `id`: under way, or its end while it is among the `endCapacity` most recent.
    public subscript(id: ActionID) -> ActionState? {
        if let key = keyOf[id], let action = byKey[key] { return .underWay(action) }
        return ends[id].map(ActionState.ended)
    }

    /// How the last action on `key` ended, until another starts on it or the history changes.
    public func lastEnd(_ key: ActionKey) -> ActionEnded? { lastEnds[key] }

    /// Every action under way, oldest first.
    public var underWay: [ActionUnderWay] { byKey.values.sorted { $0.id < $1.id } }

    public var isEmpty: Bool { byKey.isEmpty }

    /// Records `action` as under way and forgets how the last action on its key ended. Changes
    /// nothing and returns false when its key has an action under way, or its id was given.
    @discardableResult
    mutating func start(_ action: ActionUnderWay) -> Bool {
        guard byKey[action.key] == nil, keyOf[action.id] == nil, ends[action.id] == nil else { return false }
        byKey[action.key] = action
        keyOf[action.id] = action.key
        forgetLastEnd(action.key)
        return true
    }

    /// Moves action `id`, if it is under way, to `phase`.
    mutating func move(_ id: ActionID, to phase: ActionPhase) {
        guard let key = keyOf[id] else { return }
        byKey[key]?.phase = phase
    }

    /// Ends action `id` as `end`, if it is under way, and returns its end. An action that is not
    /// under way keeps the end it has.
    @discardableResult
    mutating func end(_ id: ActionID, _ end: ActionEnd) -> ActionEnded? {
        guard let key = keyOf.removeValue(forKey: id), let action = byKey.removeValue(forKey: key) else { return nil }
        let ended = ActionEnded(id: id, key: key, kind: action.kind, end: end)
        ends[id] = ended
        endOrder.append(id)
        if endOrder.count > Self.endCapacity {
            let dropped = endOrder.prefix(endOrder.count - Self.endCapacity)
            for old in dropped { ends[old] = nil }
            endOrder.removeFirst(dropped.count)
        }
        forgetLastEnd(key)
        lastEnds[key] = ended
        lastEndOrder.append(key)
        if lastEndOrder.count > Self.endCapacity {
            let dropped = lastEndOrder.prefix(lastEndOrder.count - Self.endCapacity)
            for old in dropped { lastEnds[old] = nil }
            lastEndOrder.removeFirst(dropped.count)
        }
        return ended
    }

    /// Forgets how the last action ended on each key `gone` names.
    mutating func forgetLastEnds(where gone: (ActionKey) -> Bool) {
        let keys = lastEndOrder.filter(gone)
        guard !keys.isEmpty else { return }
        for key in keys { lastEnds[key] = nil }
        lastEndOrder.removeAll { lastEnds[$0] == nil }
    }

    private mutating func forgetLastEnd(_ key: ActionKey) {
        guard lastEnds.removeValue(forKey: key) != nil else { return }
        lastEndOrder.removeAll { $0 == key }
    }

    /// Ends every action under way as `end`, oldest first, and returns their ends.
    @discardableResult
    mutating func endAll(_ end: ActionEnd) -> [ActionEnded] {
        underWay.compactMap { self.end($0.id, end) }
    }

    /// A new history: every action under way ends `unknown`, oldest first, and the last end of
    /// each key is forgotten, as its numbers name other things now. Ends stay known by id.
    @discardableResult
    mutating func newHistory() -> [ActionEnded] {
        let ended = endAll(.unknown)
        lastEnds = [:]
        lastEndOrder = []
        return ended
    }
}

extension ActionKey {
    /// The computer the key names, if any: what a trace says of an action besides its kind.
    public var computer: UInt64? {
        switch self {
        case .computer(let c), .networkMode(let c), .host(let c, _), .attachment(_, let c), .newPort(let c, _): c
        case .newComputer, .newSecret, .secret, .link, .port: nil
        }
    }

    /// The name, host or number the key names besides its computer, as a person reads it.
    public var subject: String? {
        switch self {
        case .newComputer(let name), .newSecret(let name): name
        case .host(_, let host): host
        case .newPort(_, let port): "\(port)"
        case .port(let p): "#\(p)"
        case .computer, .networkMode, .attachment, .secret, .link: nil
        }
    }
}
