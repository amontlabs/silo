import SiloClient

/// Every change the person can ask for from the app: one mutating call of the engine each.
public enum UserAction: Sendable {
    case setUpComputer(name: String, networkMode: NetworkMode)
    case start(computer: UInt64)
    case stop(computer: UInt64)
    case pause(computer: UInt64)
    case resume(computer: UInt64)
    case drop(computer: UInt64)
    case setNetworkMode(computer: UInt64, mode: NetworkMode)
    case allowHost(computer: UInt64, host: String)
    case revokeHost(computer: UInt64, host: String)
    /// The value is wiped once it is handed to the engine, whatever the outcome.
    case addSecret(name: String, allowedHosts: [String], value: SecretBytes)
    case attachSecret(secret: UInt64, computer: UInt64, envVar: String)
    case detachSecret(secret: UInt64, computer: UInt64)
    case deleteSecret(secret: UInt64)
    case createCheckpoint(computer: UInt64, name: String? = nil)
    case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
    case fork(computer: UInt64, checkpoint: UInt64, name: String)
    case approveLink(link: UInt64)
    case denyLink(link: UInt64)
    case openPort(computer: UInt64, guestPort: UInt16, kind: PortKind)
    case closePort(port: UInt64)

    /// What the action is, without any value it carries: what a pending action keeps.
    public var summary: ActionSummary {
        switch self {
        case .setUpComputer(let name, _): ActionSummary(kind: .setup, computer: nil, subject: name)
        case .start(let c): ActionSummary(kind: .start, computer: c)
        case .stop(let c): ActionSummary(kind: .stop, computer: c)
        case .pause(let c): ActionSummary(kind: .pause, computer: c)
        case .resume(let c): ActionSummary(kind: .resume, computer: c)
        case .drop(let c): ActionSummary(kind: .drop, computer: c)
        case .setNetworkMode(let c, let mode): ActionSummary(kind: .setMode, computer: c, subject: mode.rawValue)
        case .allowHost(let c, let host): ActionSummary(kind: .allowHost, computer: c, subject: host)
        case .revokeHost(let c, let host): ActionSummary(kind: .revokeHost, computer: c, subject: host)
        case .addSecret(let name, _, _): ActionSummary(kind: .addSecret, computer: nil, subject: name)
        case .attachSecret(_, let c, let env): ActionSummary(kind: .attachSecret, computer: c, subject: env)
        case .detachSecret(_, let c): ActionSummary(kind: .detachSecret, computer: c)
        case .deleteSecret: ActionSummary(kind: .deleteSecret, computer: nil)
        case .createCheckpoint(let c, _): ActionSummary(kind: .createCheckpoint, computer: c)
        case .restoreCheckpoint(let c, let cp): ActionSummary(kind: .restoreCheckpoint, computer: c, subject: "#\(cp)")
        case .fork(let c, _, let name): ActionSummary(kind: .fork, computer: c, subject: name)
        case .approveLink: ActionSummary(kind: .approveLink, computer: nil)
        case .denyLink: ActionSummary(kind: .denyLink, computer: nil)
        case .openPort(let c, let port, _): ActionSummary(kind: .openPort, computer: c, subject: "\(port)")
        case .closePort(let p): ActionSummary(kind: .closePort, computer: nil, subject: "#\(p)")
        }
    }

    /// Makes the call. Blocks: run it off the main actor.
    func call(on client: any SiloClientProtocol) throws(SiloError) -> SiloAcceptedResult {
        switch self {
        case .setUpComputer(let name, let mode): try client.computersSetup(name: name, networkMode: mode)
        case .start(let c): try client.computersStart(computer: c)
        case .stop(let c): try client.computersStop(computer: c)
        case .pause(let c): try client.computersPause(computer: c)
        case .resume(let c): try client.computersResume(computer: c)
        case .drop(let c): try client.computersDrop(computer: c)
        case .setNetworkMode(let c, let mode): try client.networkSetMode(computer: c, mode: mode)
        case .allowHost(let c, let host): try client.networkAllowHost(computer: c, host: host)
        case .revokeHost(let c, let host): try client.networkRevokeHost(computer: c, host: host)
        case .addSecret(let name, let hosts, let value): try client.secretsAdd(name: name, allowedHosts: hosts, value: value)
        case .attachSecret(let s, let c, let env): try client.secretsAttach(secret: s, computer: c, envVar: env)
        case .detachSecret(let s, let c): try client.secretsDetach(secret: s, computer: c)
        case .deleteSecret(let s): try client.secretsDelete(secret: s)
        case .createCheckpoint(let c, let name): try client.checkpointsCreate(computer: c, label: name)
        case .restoreCheckpoint(let c, let cp): try client.checkpointsRestore(computer: c, checkpoint: cp)
        case .fork(let c, let cp, let name): try client.checkpointsFork(computer: c, checkpoint: cp, name: name)
        case .approveLink(let l): try client.linksApprove(link: l)
        case .denyLink(let l): try client.linksDeny(link: l)
        case .openPort(let c, let port, let kind): try client.portsOpen(computer: c, guestPort: port, kind: kind)
        case .closePort(let p): try client.portsClose(port: p)
        }
    }

    /// Wipes a secret's value the action holds, for an action that is never sent.
    func discard() {
        if case .addSecret(_, _, let value) = self { value.wipe() }
    }

    /// Whether the action names something of the engine by its number: a computer, a secret, a
    /// checkpoint, a link or a port. Numbers belong to one history: a rebuilt engine numbers
    /// from 1 again, so the same number names another thing there. Setting up a computer and
    /// adding a secret name only what they make. Every case is named here, so a new one is
    /// classed when it is added.
    public var namesByNumber: Bool {
        switch self {
        case .setUpComputer, .addSecret:
            false
        case .start, .stop, .pause, .resume, .drop, .setNetworkMode, .allowHost, .revokeHost, .attachSecret, .detachSecret,
             .deleteSecret, .createCheckpoint, .restoreCheckpoint, .fork, .approveLink, .denyLink, .openPort, .closePort:
            true
        }
    }
}

/// What a pending action is, for the views: never a secret's value.
public struct ActionSummary: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case setup, start, stop, pause, resume, drop
        case setMode, allowHost, revokeHost
        case addSecret, attachSecret, detachSecret, deleteSecret
        case createCheckpoint, restoreCheckpoint, fork
        case approveLink, denyLink, openPort, closePort
    }

    public let kind: Kind
    public let computer: UInt64?
    /// A name, host or number the action is about.
    public let subject: String?

    public init(kind: Kind, computer: UInt64?, subject: String? = nil) {
        self.kind = kind
        self.computer = computer
        self.subject = subject
    }
}

/// An action the person asked for that has not resolved. The shown state never changes for it:
/// only the engine's events change it (`app-shows-only-real-states`).
public struct PendingAction: Hashable, Sendable, Identifiable {
    public enum Phase: Hashable, Sendable {
        /// The call is on its way to the engine.
        case sending
        /// The engine accepted it and started operation `op`. It resolves when `follow` says the
        /// op finished, when a later state shows it is no longer running, or when the engine
        /// read its whole state again after `acceptTicket` without it.
        case waitingOp(UInt64, acceptTicket: UInt64)
        /// The call failed in a way that leaves its outcome unknown. `connection` is the last
        /// connection opened when it did; it resolves once a later connection is live.
        case unknownOutcome(connection: UInt64)
    }

    public let id: UInt64
    public let summary: ActionSummary
    public var phase: Phase

    public var isUnknown: Bool {
        if case .unknownOutcome = phase { return true }
        return false
    }

    public var waitingOp: UInt64? {
        if case .waitingOp(let op, _) = phase { return op }
        return nil
    }
}
