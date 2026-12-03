import Foundation

/// The name of each case of `api.Event`, as the engine writes it in `"kind"`.
public enum SiloEventKind: String, Codable, Sendable, CaseIterable {
    case sessionRegistered = "session_registered"
    case sessionEvicted = "session_evicted"
    case callRefused = "call_refused"
    case computerAdded = "computer_added"
    case computerState = "computer_state"
    case computerDropped = "computer_dropped"
    case computerCheckpoint = "computer_checkpoint"
    case networkMode = "network_mode"
    case hostAllowed = "host_allowed"
    case hostRevoked = "host_revoked"
    case secretAdded = "secret_added"
    case secretHost = "secret_host"
    case secretAttached = "secret_attached"
    case secretDetached = "secret_detached"
    case secretDeleted = "secret_deleted"
    case linkRequested = "link_requested"
    case linkResolved = "link_resolved"
    case portOpening = "port_opening"
    case portState = "port_state"
    case portClosed = "port_closed"
    case operationStarted = "operation_started"
    case operationFinished = "operation_finished"
    case computerEpochs = "computer_epochs"
}

/// What happened: every change of the state a client sees is one of these.
public enum SiloEvent: Hashable, Sendable, Decodable {
    case sessionRegistered(session: UInt64)
    case sessionEvicted(session: UInt64)
    case callRefused(CallRefused)
    case computerAdded(ComputerAdded)
    case computerState(computer: UInt64, state: ComputerState)
    case computerDropped(computer: UInt64)
    case computerCheckpoint(ComputerCheckpoint)
    case networkMode(computer: UInt64, mode: NetworkMode)
    case hostAllowed(computer: UInt64, host: String)
    case hostRevoked(computer: UInt64, host: String)
    case secretAdded(secret: UInt64, name: String)
    case secretHost(secret: UInt64, host: String)
    case secretAttached(AttachmentRow)
    case secretDetached(secret: UInt64, computer: UInt64)
    case secretDeleted(secret: UInt64)
    case linkRequested(LinkRow)
    /// `computer` in these four is the computer the link, port or operation is about; only an
    /// operation about no computer, such as deleting a secret, has none.
    case linkResolved(link: UInt64, outcome: LinkOutcome, computer: UInt64)
    case portOpening(PortRow)
    case portState(port: UInt64, state: PortState, computer: UInt64)
    case portClosed(port: UInt64, computer: UInt64)
    case operationStarted(OperationStarted)
    case operationFinished(op: UInt64, outcome: OperationOutcome, computer: UInt64?)
    /// The computer's helper generation, the number of the last policy asked for and the number
    /// of the last one its helper confirmed.
    case computerEpochs(computer: UInt64, helperGen: UInt32, policyEpoch: UInt64, ackedEpoch: UInt64)

    public struct CallRefused: Hashable, Sendable, Decodable {
        public let session: UInt64
        public let number: UInt64
        public let code: SiloErrorCode

        private enum Keys: String, CodingKey { case session, number, code }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            session = try c.decode(UInt64.self, forKey: .session)
            number = try c.decode(UInt64.self, forKey: .number)
            let name = try c.decode(String.self, forKey: .code)
            guard let code = SiloErrorCode(engineName: name), code.isEngineCode else {
                throw DecodingError.dataCorruptedError(forKey: .code, in: c, debugDescription: "unknown failure")
            }
            self.code = code
        }
    }

    public struct ComputerAdded: Hashable, Sendable, Decodable {
        public let computer: UInt64
        public let name: String
        public let state: ComputerState
        public let networkMode: NetworkMode
        /// As `ComputerRow.parentComputer`.
        public let parentComputer: UInt64?
        public let parentCheckpoint: UInt64?
        public let op: UInt64?
    }

    /// A computer is now at `checkpoint`; `parent` is the one it was at before, if any. `taken`
    /// says the checkpoint was just taken, rather than gone back to; `label` is the text a
    /// checkpoint just taken was asked for with.
    public struct ComputerCheckpoint: Hashable, Sendable, Decodable {
        public let computer: UInt64
        public let checkpoint: UInt64
        public let parent: UInt64?
        public let taken: Bool
        public let label: String?
    }

    public struct OperationStarted: Hashable, Sendable, Decodable {
        public let op: UInt64
        public let computer: UInt64?
        public let kind: OperationKind
        /// Whether the operation holds its computer until it finishes.
        public let holdsComputer: Bool
    }

    public var kind: SiloEventKind {
        switch self {
        case .sessionRegistered: .sessionRegistered
        case .sessionEvicted: .sessionEvicted
        case .callRefused: .callRefused
        case .computerAdded: .computerAdded
        case .computerState: .computerState
        case .computerDropped: .computerDropped
        case .computerCheckpoint: .computerCheckpoint
        case .networkMode: .networkMode
        case .hostAllowed: .hostAllowed
        case .hostRevoked: .hostRevoked
        case .secretAdded: .secretAdded
        case .secretHost: .secretHost
        case .secretAttached: .secretAttached
        case .secretDetached: .secretDetached
        case .secretDeleted: .secretDeleted
        case .linkRequested: .linkRequested
        case .linkResolved: .linkResolved
        case .portOpening: .portOpening
        case .portState: .portState
        case .portClosed: .portClosed
        case .operationStarted: .operationStarted
        case .operationFinished: .operationFinished
        case .computerEpochs: .computerEpochs
        }
    }

    private enum Keys: String, CodingKey { case kind, data }

    private struct SessionRef: Decodable { let session: UInt64 }
    private struct ComputerRef: Decodable { let computer: UInt64 }
    private struct ComputerStateChanged: Decodable { let computer: UInt64; let state: ComputerState }
    private struct SetMode: Decodable { let computer: UInt64; let mode: NetworkMode }
    private struct HostChange: Decodable { let computer: UInt64; let host: String }
    private struct SecretAdded: Decodable { let secret: UInt64; let name: String }
    private struct SecretHost: Decodable { let secret: UInt64; let host: String }
    private struct Detach: Decodable { let secret: UInt64; let computer: UInt64 }
    private struct SecretRef: Decodable { let secret: UInt64 }
    private struct LinkResolved: Decodable { let link: UInt64; let outcome: LinkOutcome; let computer: UInt64 }
    private struct PortStateChanged: Decodable { let port: UInt64; let state: PortState; let computer: UInt64 }
    private struct PortClosed: Decodable { let port: UInt64; let computer: UInt64 }
    private struct OperationFinished: Decodable { let op: UInt64; let outcome: OperationOutcome; let computer: UInt64? }
    private struct ComputerEpochs: Decodable { let computer: UInt64; let helperGen: UInt32; let policyEpoch: UInt64; let ackedEpoch: UInt64 }

    /// `{"kind":"<case>","data":{...}}`.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let name = try c.decode(String.self, forKey: .kind)
        guard let kind = SiloEventKind(rawValue: name) else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown event")
        }
        func data<T: Decodable>(_ type: T.Type) throws -> T {
            try c.decode(T.self, forKey: .data)
        }
        switch kind {
        case .sessionRegistered: self = .sessionRegistered(session: try data(SessionRef.self).session)
        case .sessionEvicted: self = .sessionEvicted(session: try data(SessionRef.self).session)
        case .callRefused: self = .callRefused(try data(CallRefused.self))
        case .computerAdded: self = .computerAdded(try data(ComputerAdded.self))
        case .computerState:
            let d = try data(ComputerStateChanged.self)
            self = .computerState(computer: d.computer, state: d.state)
        case .computerDropped: self = .computerDropped(computer: try data(ComputerRef.self).computer)
        case .computerCheckpoint: self = .computerCheckpoint(try data(ComputerCheckpoint.self))
        case .networkMode:
            let d = try data(SetMode.self)
            self = .networkMode(computer: d.computer, mode: d.mode)
        case .hostAllowed:
            let d = try data(HostChange.self)
            self = .hostAllowed(computer: d.computer, host: d.host)
        case .hostRevoked:
            let d = try data(HostChange.self)
            self = .hostRevoked(computer: d.computer, host: d.host)
        case .secretAdded:
            let d = try data(SecretAdded.self)
            self = .secretAdded(secret: d.secret, name: d.name)
        case .secretHost:
            let d = try data(SecretHost.self)
            self = .secretHost(secret: d.secret, host: d.host)
        case .secretAttached: self = .secretAttached(try data(AttachmentRow.self))
        case .secretDetached:
            let d = try data(Detach.self)
            self = .secretDetached(secret: d.secret, computer: d.computer)
        case .secretDeleted: self = .secretDeleted(secret: try data(SecretRef.self).secret)
        case .linkRequested: self = .linkRequested(try data(LinkRow.self))
        case .linkResolved:
            let d = try data(LinkResolved.self)
            self = .linkResolved(link: d.link, outcome: d.outcome, computer: d.computer)
        case .portOpening: self = .portOpening(try data(PortRow.self))
        case .portState:
            let d = try data(PortStateChanged.self)
            self = .portState(port: d.port, state: d.state, computer: d.computer)
        case .portClosed:
            let d = try data(PortClosed.self)
            self = .portClosed(port: d.port, computer: d.computer)
        case .operationStarted: self = .operationStarted(try data(OperationStarted.self))
        case .operationFinished:
            let d = try data(OperationFinished.self)
            self = .operationFinished(op: d.op, outcome: d.outcome, computer: d.computer)
        case .computerEpochs:
            let d = try data(ComputerEpochs.self)
            self = .computerEpochs(computer: d.computer, helperGen: d.helperGen, policyEpoch: d.policyEpoch, ackedEpoch: d.ackedEpoch)
        }
    }
}

/// An event with its number. `endsInput` marks the last event of one input.
public struct EventRecord: Hashable, Sendable, Decodable {
    public let seq: UInt64
    public let endsInput: Bool
    public let event: SiloEvent
}

/// Where the client's state is: the history and the number of the last event applied.
public struct FollowPosition: Hashable, Sendable {
    public let history: HistoryId
    public let seq: UInt64

    public init(history: HistoryId, seq: UInt64) {
        self.history = history
        self.seq = seq
    }

    /// The history as `SiloProjection.history` writes it.
    public var historyHex: String { history.hex }
}

/// The events one `follow` handed out, in order: never empty, so an empty batch cannot be
/// written down.
public struct EventBatch: Hashable, Sendable {
    public let records: [EventRecord]

    /// Nil for no event.
    public init?(_ records: [EventRecord]) {
        guard !records.isEmpty else { return nil }
        self.records = records
    }
}

/// What one `follow` found.
public enum FollowResult: Hashable, Sendable {
    /// Nothing new before the time ran out; the state is still at `at`.
    case none(at: FollowPosition)
    /// Whole inputs' events were applied, and the state is now at `at`.
    case events(at: FollowPosition, EventBatch)
    /// The client's state is not the one last handed out: read it again with `snapshot()`.
    /// `at` is where the library says the state is, or nil when no `follow` reached the
    /// library yet, so no position is made up.
    case resync(at: FollowPosition?)

    /// Where the state is, when this result says.
    public var position: FollowPosition? {
        switch self {
        case .none(let at), .events(let at, _): at
        case .resync(let at): at
        }
    }

    private struct Events: Decodable {
        let events: [EventRecord]
    }

    /// `{"v":2,"events":[...]}`.
    static func decodeEvents(_ data: Data) throws(SiloError) -> [EventRecord] {
        try SiloJSON.decode(Events.self, from: data).events
    }
}

extension SiloEvent.ComputerAdded {
    private enum Keys: String, CodingKey { case computer, name, state, networkMode, op }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        computer = try c.decode(UInt64.self, forKey: .computer)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
    }
}
