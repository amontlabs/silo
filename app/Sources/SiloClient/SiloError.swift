import Foundation

/// A named failure of `silo_client.h`: 1 to 34 are the engine's own, 1001 to 1011 the client's.
/// 13 and 18 name nothing in protocol v2, so no number ever names two failures.
public enum SiloErrorCode: Hashable, Sendable, CaseIterable {
    case engineUnreachable
    case versionUnsupported
    case unauthenticated
    case invalidInput
    case sessionEvicted
    case numberTooLow
    case contentDiffers
    case sourceFull
    case tableFull
    case recordBehind
    case outcomeUnknown
    case notAllowed
    case diskTooSmall
    case unknownComputer
    case invalidState
    case operationUnderWay
    case computerRunning
    case invalidHost
    case duplicateSecretName
    case emptyHosts
    case unknownSecret
    case unknownCheckpoint
    case unknownLink
    case portBusy
    case expired
    case unknownPort
    case notSupportedInMvp
    case unknownReceipt
    case writeFailed
    case stateDamaged
    case logDamaged
    case driverFailed

    case invalidHandle
    case handleClosed
    case invalidArgument
    case outOfMemory
    case notInitialized
    case alreadyInitialized
    case leftOpen
    case protocolViolation
    case invalidBuffer
    case socketPathTooLong
    case historyChanged

    /// A number this build does not name. Only `init(rawCode:)` makes one, so a number this
    /// build names is always its own case, never `unknown`.
    case unknown(UnknownCode)

    /// A number no case of this build names.
    public struct UnknownCode: Hashable, Sendable {
        public let rawCode: Int32

        fileprivate init(_ rawCode: Int32) {
            self.rawCode = rawCode
        }
    }

    /// Every named code, without `unknown`.
    public static var allCases: [SiloErrorCode] {
        table.map(\.code)
    }

    /// Each named code, its number in the header and its name as the engine writes it.
    static let table: [(code: SiloErrorCode, raw: Int32, name: String)] = [
        (.engineUnreachable, 1, "engine_unreachable"),
        (.versionUnsupported, 2, "version_unsupported"),
        (.unauthenticated, 3, "unauthenticated"),
        (.invalidInput, 4, "invalid_input"),
        (.sessionEvicted, 5, "session_evicted"),
        (.numberTooLow, 6, "number_too_low"),
        (.contentDiffers, 7, "content_differs"),
        (.sourceFull, 8, "source_full"),
        (.tableFull, 9, "table_full"),
        (.recordBehind, 10, "record_behind"),
        (.outcomeUnknown, 11, "outcome_unknown"),
        (.notAllowed, 12, "not_allowed"),
        (.diskTooSmall, 14, "disk_too_small"),
        (.unknownComputer, 15, "unknown_computer"),
        (.invalidState, 16, "invalid_state"),
        (.operationUnderWay, 17, "operation_under_way"),
        (.computerRunning, 19, "computer_running"),
        (.invalidHost, 20, "invalid_host"),
        (.duplicateSecretName, 21, "duplicate_secret_name"),
        (.emptyHosts, 22, "empty_hosts"),
        (.unknownSecret, 23, "unknown_secret"),
        (.unknownCheckpoint, 24, "unknown_checkpoint"),
        (.unknownLink, 25, "unknown_link"),
        (.portBusy, 26, "port_busy"),
        (.expired, 27, "expired"),
        (.unknownPort, 28, "unknown_port"),
        (.notSupportedInMvp, 29, "not_supported_in_mvp"),
        (.unknownReceipt, 30, "unknown_receipt"),
        (.writeFailed, 31, "write_failed"),
        (.stateDamaged, 32, "state_damaged"),
        (.logDamaged, 33, "log_damaged"),
        (.driverFailed, 34, "driver_failed"),
        (.invalidHandle, 1001, "invalid_handle"),
        (.handleClosed, 1002, "handle_closed"),
        (.invalidArgument, 1003, "invalid_argument"),
        (.outOfMemory, 1004, "out_of_memory"),
        (.notInitialized, 1005, "not_initialized"),
        (.alreadyInitialized, 1006, "already_initialized"),
        (.leftOpen, 1007, "left_open"),
        (.protocolViolation, 1008, "protocol_violation"),
        (.invalidBuffer, 1009, "invalid_buffer"),
        (.socketPathTooLong, 1010, "socket_path_too_long"),
        (.historyChanged, 1011, "history_changed"),
    ]

    private static let byRaw: [Int32: SiloErrorCode] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.raw, $0.code) })
    private static let byName: [String: SiloErrorCode] = Dictionary(
        uniqueKeysWithValues: table.map { ($0.name, $0.code) })

    /// The code of a failed status. 0 is success and is no failure: it maps to `unknown(0)`.
    public init(rawCode: Int32) {
        self = Self.byRaw[rawCode] ?? .unknown(UnknownCode(rawCode))
    }

    /// The code the engine names in its JSON (`"driver_failed"`), or nil for a name it does not
    /// use.
    public init?(engineName: String) {
        guard let code = Self.byName[engineName] else { return nil }
        self = code
    }

    public var rawCode: Int32 {
        if case .unknown(let unknown) = self { return unknown.rawCode }
        return Self.table.first { $0.code == self }?.raw ?? 0
    }

    /// The name the header and the engine give this code, without `SILO_`, in lower case.
    public var engineName: String? {
        Self.table.first { $0.code == self }?.name
    }

    /// Whether the engine or the transport named it (1 to 34), rather than the client library.
    public var isEngineCode: Bool {
        (1...34).contains(rawCode)
    }

    /// What the person reads: what happened, and what to do next.
    public var userMessage: String {
        switch self {
        case .engineUnreachable: "Silo's engine is not running. Start it, then try again."
        case .versionUnsupported: "This app and Silo's engine are different versions. Install the same release of both."
        case .unauthenticated: "Silo's engine did not accept this app. Restart the engine, then try again."
        case .invalidInput: "Silo's engine refused one of the values. Check them, then try again."
        case .sessionEvicted: "Silo's engine closed this app's connection. Reconnect, then try again."
        case .numberTooLow: "Silo's engine already handled a call with this number. Check the current state before trying again."
        case .contentDiffers: "Silo's engine already handled a different call with this number. Reconnect, then try again."
        case .sourceFull: "Silo's engine has too much to send at once. Narrow what you asked for, then try again."
        case .tableFull: "Silo holds as many of these as it can. Remove one, then try again."
        case .recordBehind: "The record has not caught up with the engine yet. Try again in a moment."
        case .outcomeUnknown: "The connection dropped before Silo's engine answered. Check the current state before trying again."
        case .notAllowed: "This action is not allowed from here."
        case .diskTooSmall: "There is not enough disk space. Free some space, then try again."
        case .unknownComputer: "No computer matches this ID."
        case .invalidState: "The computer cannot do this in its current state. Wait for it to settle, then try again."
        case .operationUnderWay: "Another action is still running on this computer. Wait for it to finish, then try again."
        case .computerRunning: "Stop the computer first, then try again."
        case .invalidHost: "This host name is not valid. Use a name such as api.example.com."
        case .duplicateSecretName: "A secret with this name already exists. Choose another name."
        case .emptyHosts: "A secret needs at least one allowed host. Add one, then try again."
        case .unknownSecret: "No secret matches this ID."
        case .unknownCheckpoint: "No checkpoint of this computer matches this ID."
        case .unknownLink: "No link with this ID is waiting."
        case .portBusy: "This port is already in use on your Mac. Choose another port."
        case .expired: "This link waited too long and expired. Ask for it again from the computer."
        case .unknownPort: "No open port matches this ID."
        case .notSupportedInMvp: "This version of Silo cannot do this yet."
        case .unknownReceipt: "No receipt matches this ID."
        case .writeFailed: "Silo could not write to disk. Check free space, then try again."
        case .stateDamaged: "Silo's saved state could not be read. Restart the engine."
        case .logDamaged: "Silo's log could not be read. Restart the engine."
        case .driverFailed: "Silo could not carry out this action on the computer."
        case .invalidHandle: "This connection to Silo's engine is not valid. Reconnect, then try again."
        case .handleClosed: "This connection to Silo's engine is closed. Reconnect, then try again."
        case .invalidArgument: "The app passed a value Silo cannot use. This is a bug in the app."
        case .outOfMemory: "Silo ran out of memory. Quit other apps, then try again."
        case .notInitialized: "Silo's client is not started. Quit and reopen the app."
        case .alreadyInitialized: "Silo's client is already started."
        case .leftOpen: "Silo's client closed connections that were still open."
        case .protocolViolation: "Silo's engine sent an answer this app cannot read. Install the same release of both."
        case .invalidBuffer: "The app gave back memory Silo did not hand out. This is a bug in the app."
        case .socketPathTooLong: "The path to Silo's data folder is too long. Choose a shorter folder."
        case .historyChanged: "Silo's engine started a new history. Reconnecting to read the new state."
        case .unknown(let unknown): "Silo failed with code \(unknown.rawCode)."
        }
    }
}

/// Every way a call of the client fails.
public enum SiloError: Error, LocalizedError, Sendable, Equatable {
    /// The library returned a failed status: its code, and the short text it came with (the
    /// code's name, or what argument was wrong). The text never holds a secret's value.
    case failed(SiloErrorCode, message: String)
    /// An answer was not the JSON its call promises.
    case decodingFailed(String)
    /// An answer of a version of its form this build does not read.
    case unsupportedVersion(Int)

    /// The library's code, when the library returned one.
    public var code: SiloErrorCode? {
        if case .failed(let code, _) = self { return code }
        return nil
    }

    public var userMessage: String {
        switch self {
        case .failed(let code, _): code.userMessage
        case .decodingFailed: "Silo's engine sent an answer this app cannot read. Install the same release of both."
        case .unsupportedVersion(let v): "Silo's engine answered in form \(v), which this app cannot read. Install the same release of both."
        }
    }

    public var errorDescription: String? { userMessage }
}
