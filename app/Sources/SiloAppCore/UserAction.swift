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

    /// Which action it is, without any value it carries.
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case setUpComputer, start, stop, pause, resume, drop
        case setNetworkMode, allowHost, revokeHost
        case addSecret, attachSecret, detachSecret, deleteSecret
        case createCheckpoint, restoreCheckpoint, fork
        case approveLink, denyLink, openPort, closePort
    }

    public var kind: Kind {
        switch self {
        case .setUpComputer: .setUpComputer
        case .start: .start
        case .stop: .stop
        case .pause: .pause
        case .resume: .resume
        case .drop: .drop
        case .setNetworkMode: .setNetworkMode
        case .allowHost: .allowHost
        case .revokeHost: .revokeHost
        case .addSecret: .addSecret
        case .attachSecret: .attachSecret
        case .detachSecret: .detachSecret
        case .deleteSecret: .deleteSecret
        case .createCheckpoint: .createCheckpoint
        case .restoreCheckpoint: .restoreCheckpoint
        case .fork: .fork
        case .approveLink: .approveLink
        case .denyLink: .denyLink
        case .openPort: .openPort
        case .closePort: .closePort
        }
    }

    /// What the action acts on: one action at a time per key.
    public var key: ActionKey {
        switch self {
        case .start(let c), .stop(let c), .pause(let c), .resume(let c), .drop(let c):
            .computer(c)
        case .createCheckpoint(let c, _), .restoreCheckpoint(let c, _):
            .computer(c)
        case .setUpComputer(let name, _), .fork(_, _, let name):
            .newComputer(name: name)
        case .setNetworkMode(let c, _):
            .networkMode(computer: c)
        case .allowHost(let c, let host), .revokeHost(let c, let host):
            .host(computer: c, host: host)
        case .addSecret(let name, _, _):
            .newSecret(name: name)
        case .attachSecret(let s, let c, _), .detachSecret(let s, let c):
            .attachment(secret: s, computer: c)
        case .deleteSecret(let s):
            .secret(s)
        case .approveLink(let l), .denyLink(let l):
            .link(l)
        case .openPort(let c, let port, _):
            .newPort(computer: c, guestPort: port)
        case .closePort(let p):
            .port(p)
        }
    }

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

    /// The secret's value the action holds, if any.
    var secretValue: SecretBytes? {
        if case .addSecret(_, _, let value) = self { return value }
        return nil
    }

    /// Wipes a secret's value the action holds: once its call returned, or when it is not sent.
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

extension UserAction.Kind {
    /// Whether it ends or erases something that cannot be undone (`kinds-of-action`).
    public var isDestructive: Bool {
        switch self {
        case .stop, .restoreCheckpoint, .drop:
            true
        case .setUpComputer, .start, .pause, .resume, .setNetworkMode, .allowHost, .revokeHost, .addSecret, .attachSecret,
             .detachSecret, .deleteSecret, .createCheckpoint, .fork, .approveLink, .denyLink, .openPort, .closePort:
            false
        }
    }

    /// The action in a few words, as a person asks for it.
    public var title: String {
        switch self {
        case .setUpComputer: "Set up computer"
        case .start: "Start"
        case .stop: "Stop"
        case .pause: "Pause"
        case .resume: "Resume"
        case .drop: "Drop"
        case .setNetworkMode: "Change network mode"
        case .allowHost: "Allow host"
        case .revokeHost: "Revoke host"
        case .addSecret: "Add secret"
        case .attachSecret: "Attach secret"
        case .detachSecret: "Detach secret"
        case .deleteSecret: "Delete secret"
        case .createCheckpoint: "Take checkpoint"
        case .restoreCheckpoint: "Restore checkpoint"
        case .fork: "Fork"
        case .approveLink: "Approve link"
        case .denyLink: "Deny link"
        case .openPort: "Open port"
        case .closePort: "Close port"
        }
    }

    /// The action while it is under way.
    public var progressText: String {
        switch self {
        case .setUpComputer: "Setting up computer"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setNetworkMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .addSecret: "Adding secret"
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .approveLink: "Approving link"
        case .denyLink: "Denying link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        }
    }
}

// TEMP-COMPAT: remove in Stage 2 UI migration, with `UserAction.summary`.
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

// TEMP-COMPAT: remove in Stage 2 UI migration. The views' view of `SiloStore.actions`.
/// An action the person asked for that has not ended, as `SiloStore.pendingActions` derives it
/// from `SiloStore.actions`.
public struct PendingAction: Hashable, Sendable, Identifiable {
    public enum Phase: Hashable, Sendable {
        /// The call is on its way to the engine.
        case sending
        /// The engine accepted it and started operation `op`.
        case waitingOp(UInt64)
        /// The engine accepted it with no operation: it waits for the state shown to hold it.
        case waitingState
        /// Its outcome is unknown until a connection opened after `connection` is live.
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
        if case .waitingOp(let op) = phase { return op }
        return nil
    }
}
