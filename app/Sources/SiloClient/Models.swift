import Foundation

// The words of the state and the rows a client sees, as `engine/src/protocol/api.zig` names them
// and `engine/src/io/json.zig` writes them: ids as numbers (absent as null), words as their
// snake_case names, texts as strings.

public enum NetworkMode: String, Codable, Sendable, CaseIterable {
    case open
    case limited
    case closed

    /// Its number in `silo_client.h`.
    var rawCode: Int32 {
        switch self {
        case .open: 1
        case .limited: 2
        case .closed: 3
        }
    }
}

public enum ComputerState: String, Codable, Sendable, CaseIterable {
    case settingUp = "setting_up"
    case stopped
    case starting
    case running
    case stopping
    case pausing
    case paused
    case resuming
    case dropping
    case restoring
    /// A start or a stop gave up on its deadline: whether the computer runs is not known until a
    /// stop proves it stopped or its helper is seen gone.
    case notObserved = "not_observed"
}

extension ComputerState {
    /// Whether a stop may be asked of a computer in this state: one that runs or is paused, and
    /// one the engine lost sight of, which a stop brings back to a state it knows. Every place
    /// that offers Stop asks this.
    public var canStop: Bool {
        switch self {
        case .running, .paused, .notObserved: true
        case .settingUp, .stopped, .starting, .stopping, .pausing, .resuming, .dropping, .restoring: false
        }
    }
}

public enum PortKind: String, Codable, Sendable, CaseIterable {
    case oneshotCallback = "oneshot_callback"
    case forward

    var rawCode: Int32 {
        switch self {
        case .oneshotCallback: 1
        case .forward: 2
        }
    }
}

public enum PortState: String, Codable, Sendable, CaseIterable {
    case opening
    case open
    case closing
}

public enum LinkOutcome: String, Codable, Sendable, CaseIterable {
    case approved
    case denied
    case expired
    /// The run that asked ended first: its computer stopped, was restored, exited or was closed.
    case cancelled
}

public enum OperationKind: String, Codable, Sendable, CaseIterable {
    case setup
    case start
    case stop
    case pause
    case resume
    case drop
    case setMode = "set_mode"
    case allowHost = "allow_host"
    case revokeHost = "revoke_host"
    case attachSecret = "attach_secret"
    case detachSecret = "detach_secret"
    case deleteSecret = "delete_secret"
    case createCheckpoint = "create_checkpoint"
    case restoreCheckpoint = "restore_checkpoint"
    case fork
    case openLink = "open_link"
    case openPort = "open_port"
    case closePort = "close_port"
}

/// How an operation ended: `{"kind":"done"}`, or `{"kind":"failed","data":"<code>"}`.
public enum OperationOutcome: Hashable, Sendable, Decodable {
    case done
    case failed(SiloErrorCode)

    private enum Keys: String, CodingKey { case kind, data }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "done":
            self = .done
        case "failed":
            let name = try c.decode(String.self, forKey: .data)
            guard let code = SiloErrorCode(engineName: name), code.isEngineCode else {
                throw DecodingError.dataCorruptedError(forKey: .data, in: c, debugDescription: "unknown failure")
            }
            self = .failed(code)
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown outcome")
        }
    }
}

public struct ComputerRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let lastCheckpoint: UInt64?
    /// The computer this one was forked from and the checkpoint of it the fork was made from;
    /// both nil for a computer set up from nothing. The source may have been dropped since.
    public let parentComputer: UInt64?
    public let parentCheckpoint: UInt64?
    /// The operation that holds this computer, if any.
    public let op: UInt64?
    public let hosts: [String]
}

extension ComputerRow {
    private enum Keys: String, CodingKey { case id, name, state, networkMode, lastCheckpoint, op, hosts }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        lastCheckpoint = try c.decodeIfPresent(UInt64.self, forKey: .lastCheckpoint)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
        hosts = try c.decode([String].self, forKey: .hosts)
    }
}

/// Reads `parent_computer` and `parent_checkpoint`. The engine writes both for a fork and neither
/// for a computer set up from nothing (`engine/src/core/invariants.zig`): one without the other
/// is refused, so no computer read names half a parent.
///
/// A decoder whose `userInfo` sets `firstVersionForks` also reads the `computer_added` lines a
/// record kept from protocol v1, which name a fork's checkpoint and leave out `parent_computer`
/// (`engine/src/loop/server.zig`, `originOf`). Only that shape is let through: a parent computer
/// without its checkpoint, or one named as null beside a checkpoint, was never written.
enum ParentFields {
    private enum Keys: String, CodingKey { case parentComputer, parentCheckpoint }

    static let firstVersionForks = CodingUserInfoKey(rawValue: "silo.parentFields.firstVersionForks")!

    static func decode(_ decoder: any Decoder) throws -> (computer: UInt64?, checkpoint: UInt64?) {
        let c = try decoder.container(keyedBy: Keys.self)
        let computer = try c.decodeIfPresent(UInt64.self, forKey: .parentComputer)
        let checkpoint = try c.decodeIfPresent(UInt64.self, forKey: .parentCheckpoint)
        if decoder.userInfo[firstVersionForks] as? Bool == true, checkpoint != nil, !c.contains(.parentComputer) {
            return (nil, checkpoint)
        }
        guard (computer == nil) == (checkpoint == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .parentCheckpoint, in: c, debugDescription: "parent computer and checkpoint differ in presence")
        }
        return (computer, checkpoint)
    }
}

public struct SecretRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let hosts: [String]
}

public struct AttachmentRow: Hashable, Sendable, Decodable {
    public let secret: UInt64
    public let computer: UInt64
    public let envVar: String
}

public struct LinkRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let url: String
    public let callbackPort: UInt16?
    public let requestedAwakeNs: UInt64
}

public struct PortRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let guestPort: UInt16
    public let hostPort: UInt16
    public let kind: PortKind
    public let state: PortState
}

public struct OperationRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64?
    public let kind: OperationKind
}

/// The whole state the client holds, at one event of one history: what
/// `silo_engine_snapshot` hands out.
public struct SiloProjection: Hashable, Sendable, Decodable {
    /// 32 lowercase hex digits.
    public let history: String
    public let seq: UInt64
    public let computers: [ComputerRow]
    public let secrets: [SecretRow]
    public let attachments: [AttachmentRow]
    public let links: [LinkRow]
    public let ports: [PortRow]
    public let operations: [OperationRow]

    public var historyId: HistoryId? { HistoryId(hex: history) }
}

// ---------------------------------------------------------------------------------------------
// Replies to reads
// ---------------------------------------------------------------------------------------------

public enum RecorderState: String, Codable, Sendable, CaseIterable {
    case running
    case behind
    case stopped
}

public struct EngineStatus: Hashable, Sendable, Decodable {
    public let version: UInt16
    public let history: String
    public let eventSeq: UInt64
    public let recorderAckedSeq: UInt64
    public let recorderState: RecorderState
    public let computersCount: UInt16
}

/// A computer without its hosts.
public struct ComputerSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let state: ComputerState
    public let networkMode: NetworkMode
    public let sshAlias: String
    public let lastCheckpoint: UInt64?
    /// As `ComputerRow.parentComputer`.
    public let parentComputer: UInt64?
    public let parentCheckpoint: UInt64?
    public let op: UInt64?
}

extension ComputerSummary {
    private enum Keys: String, CodingKey { case id, name, state, networkMode, sshAlias, lastCheckpoint, op }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(UInt64.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(ComputerState.self, forKey: .state)
        networkMode = try c.decode(NetworkMode.self, forKey: .networkMode)
        sshAlias = try c.decode(String.self, forKey: .sshAlias)
        lastCheckpoint = try c.decodeIfPresent(UInt64.self, forKey: .lastCheckpoint)
        let parent = try ParentFields.decode(decoder)
        parentComputer = parent.computer
        parentCheckpoint = parent.checkpoint
        op = try c.decodeIfPresent(UInt64.self, forKey: .op)
    }
}

public struct SshInfo: Hashable, Sendable, Decodable {
    public let sshAlias: String
    public let user: String
    public let configInstalled: Bool
    public let sshCommand: String
}

public struct HostLists: Hashable, Sendable, Decodable {
    public let allowed: [String]
    public let seen: [String]
    public let denied: [String]
}

public struct SecretSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let name: String
    public let allowedHosts: [String]
    public let attachedComputers: [UInt64]
}

public enum CheckpointTrigger: String, Codable, Sendable, CaseIterable {
    case asked
    case scheduled
    case beforeRestore = "before_restore"
    case beforeDrop = "before_drop"
}

public struct CheckpointRow: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let createdAtNs: Int64
    public let trigger: CheckpointTrigger
    public let label: String?
    public let parent: UInt64?
}

public enum DiffKind: String, Codable, Sendable, CaseIterable {
    case added
    case removed
    case changed
}

public struct DiffRow: Hashable, Sendable, Decodable {
    public let path: String
    public let kind: DiffKind
    public let sizeBefore: UInt64?
    public let sizeAfter: UInt64?
}

public struct RecordHead: Hashable, Sendable, Decodable {
    public let seq: UInt64
    /// 64 lowercase hex digits.
    public let hash: String
    public let timeNs: Int64
}

/// Whether a record holds together. `ok` is true exactly when no line is named bad.
public struct RecordVerify: Hashable, Sendable, Decodable {
    public let ok: Bool
    public let checkedLines: UInt64
    public let firstBadSeq: UInt64?
}

extension RecordVerify {
    private enum Keys: String, CodingKey { case ok, checkedLines, firstBadSeq }

    /// Refuses a verdict that says the record holds together and names a bad line, or says it
    /// does not and names none: `engine/src/loop/server.zig` writes `first_bad_seq` exactly when
    /// `ok` is false.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        ok = try c.decode(Bool.self, forKey: .ok)
        checkedLines = try c.decode(UInt64.self, forKey: .checkedLines)
        firstBadSeq = try c.decodeIfPresent(UInt64.self, forKey: .firstBadSeq)
        guard ok == (firstBadSeq == nil) else {
            throw DecodingError.dataCorruptedError(
                forKey: .firstBadSeq, in: c, debugDescription: "ok and first_bad_seq disagree")
        }
    }
}

public struct ReceiptSummary: Hashable, Sendable, Decodable {
    public let id: UInt64
    public let computer: UInt64
    public let from: UInt64?
    public let to: UInt64?
    public let startedNs: Int64
    public let endedNs: Int64
    public let title: String
}

public enum ReceiptFactKind: String, Codable, Sendable, CaseIterable {
    case modelCall = "model_call"
    case toolCall = "tool_call"
    case fileChange = "file_change"
    case hostReached = "host_reached"
    case gap
}

public struct ReceiptFact: Hashable, Sendable, Decodable {
    public let kind: ReceiptFactKind
    public let text: String
}

/// A receipt: the facts Silo saw, oldest first, as many as one answer holds.
public struct ReceiptDetail: Hashable, Sendable, Decodable {
    public let summary: ReceiptSummary
    public let facts: [ReceiptFact]
    /// How many facts of the receipt come after `facts`: an export holds them all.
    public let omittedFacts: UInt32
}

public enum ExportFormat: String, Sendable, CaseIterable {
    case markdown
    case jsonl
    case bundle

    var rawCode: Int32 {
        switch self {
        case .markdown: 1
        case .jsonl: 2
        case .bundle: 3
        }
    }
}

/// What `silo_receipts_export` and `silo_receipts_export_between` hand back: the export's text, or where the engine wrote it.
public enum ExportOutput: Hashable, Sendable {
    case inlineText(String)
    case written(path: String)

    /// Reads the answer of an export. Without a destination the answer is the export's own
    /// text; with one it is `{"v":3,"kind":"written","data":"<path>"}`.
    static func decode(_ data: Data, wroteToPath: Bool) throws(SiloError) -> ExportOutput {
        if !wroteToPath {
            guard let text = String(data: data, encoding: .utf8) else {
                throw .decodingFailed("ExportOutput: text is not UTF-8")
            }
            return .inlineText(text)
        }
        let w = try SiloJSON.decode(Written.self, from: data)
        guard w.kind == "written" else { throw .decodingFailed("ExportOutput: not a written export") }
        return .written(path: w.data)
    }

    private struct Written: Decodable {
        let kind: String
        let data: String
    }
}

// ---------------------------------------------------------------------------------------------
// Accepted calls
// ---------------------------------------------------------------------------------------------

/// What the engine holds of a secret after `secrets.add` or `secrets.attach`: its name, its
/// hosts, and the placeholder a computer sees. Never its value.
public struct SecretAcceptedDetails: Hashable, Sendable, Decodable {
    public let op: UInt64?
    public let computer: UInt64?
    public let secret: UInt64?
    public let secretName: String?
    public let allowedHosts: [String]?
    public let placeholder: String?
}

/// What an accepted mutating call returns. A field the call does not fill is nil.
public struct SiloAcceptedResult: Hashable, Sendable {
    public let op: UInt64?
    public let computer: UInt64?
    public let secret: UInt64?
    public let checkpoint: UInt64?
    public let link: UInt64?
    public let port: UInt64?
    public let hostPort: UInt16?
    public let secretDetails: SecretAcceptedDetails?

    public init(
        op: UInt64? = nil, computer: UInt64? = nil, secret: UInt64? = nil, checkpoint: UInt64? = nil,
        link: UInt64? = nil, port: UInt64? = nil, hostPort: UInt16? = nil,
        secretDetails: SecretAcceptedDetails? = nil
    ) {
        self.op = op
        self.computer = computer
        self.secret = secret
        self.checkpoint = checkpoint
        self.link = link
        self.port = port
        self.hostPort = hostPort
        self.secretDetails = secretDetails
    }

    /// The state already was what the call asked for: nothing was started.
    public var isUnchanged: Bool {
        op == nil && computer == nil && secret == nil && checkpoint == nil && link == nil && port == nil
    }
}
