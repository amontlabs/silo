import SiloClient

/// The state the app shows: what the engine handed out with `snapshot()`, with every whole input
/// that `follow()` delivered after it applied in order. It is never changed any other way, so it
/// is always a state the engine had (`app-shows-only-real-states`).
///
/// The rows of `SiloClient` are read-only; the rows here are the same fields, made writable so
/// that `SiloProjectionReducer` can apply an event to them as `engine/src/core/projection.zig`
/// does.
public struct ClientProjection: Hashable, Sendable {
    /// 32 lowercase hex digits.
    public var history: String
    public var seq: UInt64
    public var computers: [Computer]
    public var secrets: [Secret]
    public var attachments: [AttachmentRow]
    public var links: [LinkRow]
    public var ports: [Port]
    public var operations: [Operation]

    public init(
        history: String, seq: UInt64, computers: [Computer] = [], secrets: [Secret] = [],
        attachments: [AttachmentRow] = [], links: [LinkRow] = [], ports: [Port] = [], operations: [Operation] = []
    ) {
        self.history = history
        self.seq = seq
        self.computers = computers
        self.secrets = secrets
        self.attachments = attachments
        self.links = links
        self.ports = ports
        self.operations = operations
    }

    public init(_ p: SiloProjection) {
        self.init(
            history: p.history, seq: p.seq,
            computers: p.computers.map(Computer.init), secrets: p.secrets.map(Secret.init),
            attachments: p.attachments, links: p.links, ports: p.ports.map(Port.init),
            operations: p.operations.map(Operation.init))
    }

    public func computer(_ id: UInt64) -> Computer? {
        computers.first { $0.id == id }
    }

    public func secret(_ id: UInt64) -> Secret? {
        secrets.first { $0.id == id }
    }

    public func operation(_ id: UInt64) -> Operation? {
        operations.first { $0.id == id }
    }

    public struct Computer: Hashable, Sendable, Identifiable {
        public var id: UInt64
        public var name: String
        public var role: ComputerRole
        public var state: ComputerState
        public var networkMode: NetworkMode
        public var lastCheckpoint: UInt64?
        public var parentCheckpoint: UInt64?
        /// The operation that holds this computer, if any.
        public var op: UInt64?
        public var hosts: [String]

        public init(
            id: UInt64, name: String, role: ComputerRole, state: ComputerState, networkMode: NetworkMode,
            lastCheckpoint: UInt64? = nil, parentCheckpoint: UInt64? = nil, op: UInt64? = nil, hosts: [String] = []
        ) {
            self.id = id
            self.name = name
            self.role = role
            self.state = state
            self.networkMode = networkMode
            self.lastCheckpoint = lastCheckpoint
            self.parentCheckpoint = parentCheckpoint
            self.op = op
            self.hosts = hosts
        }

        public init(_ r: ComputerRow) {
            self.init(
                id: r.id, name: r.name, role: r.role, state: r.state, networkMode: r.networkMode,
                lastCheckpoint: r.lastCheckpoint, parentCheckpoint: r.parentCheckpoint, op: r.op, hosts: r.hosts)
        }
    }

    public struct Secret: Hashable, Sendable, Identifiable {
        public var id: UInt64
        public var name: String
        public var hosts: [String]

        public init(id: UInt64, name: String, hosts: [String] = []) {
            self.id = id
            self.name = name
            self.hosts = hosts
        }

        public init(_ r: SecretRow) {
            self.init(id: r.id, name: r.name, hosts: r.hosts)
        }
    }

    public struct Port: Hashable, Sendable, Identifiable {
        public var id: UInt64
        public var computer: UInt64
        public var guestPort: UInt16
        public var hostPort: UInt16
        public var kind: PortKind
        public var state: PortState

        public init(id: UInt64, computer: UInt64, guestPort: UInt16, hostPort: UInt16, kind: PortKind, state: PortState) {
            self.id = id
            self.computer = computer
            self.guestPort = guestPort
            self.hostPort = hostPort
            self.kind = kind
            self.state = state
        }

        public init(_ r: PortRow) {
            self.init(id: r.id, computer: r.computer, guestPort: r.guestPort, hostPort: r.hostPort, kind: r.kind, state: r.state)
        }
    }

    public struct Operation: Hashable, Sendable, Identifiable {
        public var id: UInt64
        public var computer: UInt64?
        public var kind: OperationKind

        public init(id: UInt64, computer: UInt64?, kind: OperationKind) {
            self.id = id
            self.computer = computer
            self.kind = kind
        }

        public init(_ r: OperationRow) {
            self.init(id: r.id, computer: r.computer, kind: r.kind)
        }
    }
}
