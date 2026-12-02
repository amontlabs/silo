import SiloClient

/// Why the app is reading the whole state again.
public enum ResyncReason: Hashable, Sendable, CaseIterable {
    /// `follow` answered `SILO_FOLLOW_RESYNC`: the engine was rebuilt, or events could not be
    /// handed out.
    case followResync
    /// The engine closed this app's session.
    case sessionEvicted
    /// Events came for another history than the one shown.
    case historyMismatch
    /// Events did not directly follow the last one shown.
    case gap
    /// A call's outcome is unknown: the state may have changed without an event reaching the app.
    case outcomeUnknown
    /// The connection was made again after it dropped.
    case reconnected

    public var userMessage: String {
        switch self {
        case .followResync: "Silo's engine has new state for this app. Reading it again."
        case .sessionEvicted: "Silo's engine closed this app's connection. Reconnecting."
        case .historyMismatch: "Silo's engine started a new history. Reading it again."
        case .gap: "Some events did not reach this app. Reading the state again."
        case .outcomeUnknown: "An action's outcome is unknown. Reading the state again."
        case .reconnected: "Connected to Silo's engine again. Reading the state again."
        }
    }
}

/// Where the app's connection to the engine stands.
public enum ConnectionState: Equatable, Sendable {
    /// No connection; the app tries again on its own. `lastError` is why the last one ended.
    case disconnected(lastError: SiloError?)
    /// Connected, reading the whole state for the first time.
    case syncing
    /// Following the engine: what is shown is the engine's state.
    case live
    /// Connected, reading the whole state again.
    case resyncing(reason: ResyncReason)

    public var isLive: Bool { self == .live }

    /// Whether the app holds a connection, live or reading the state. Disconnected, nothing is
    /// being read, so nothing should turn as if it were.
    public var isConnected: Bool {
        if case .disconnected = self { return false }
        return true
    }

    public var userMessage: String {
        switch self {
        case .disconnected(let error): error?.userMessage ?? UserText.notConnected
        case .syncing: "Reading Silo's state."
        case .live: "Connected to Silo's engine."
        case .resyncing(let reason): reason.userMessage
        }
    }
}

/// The texts of the store that are not an engine's failure, in one place so that
/// `TerminologyTests` reads them all.
public enum UserText {
    public static let notConnected = "Silo's engine is not connected. The app connects again on its own."
    public static let notConnectedForAction = "Silo's engine is not connected. Try again once the app is connected."
    public static let otherHistory = "Silo's engine started a new history since this was shown. Nothing was changed."
    public static let connectionReplacedForAction = "The connection changed before this action was sent. Nothing was changed."
    /// An action ended without the app knowing whether the engine carried it out.
    public static let unknownActionOutcome = "The app could not tell whether this was done. The state shown is the engine's."
    /// A secret's value is already on its way with another secret.
    public static let secretValueInUse = "This value is already being sent with another secret. Nothing was changed."
    public static let exportWritten = "Receipt exported."
    public static let exportCopied = "Receipt copied."
    public static let exportPathNotAbsolute = "Choose a full path for the export, starting with /."
    public static let exportPathGoesUp = "Choose a path for the export without \"..\" in it."
    public static let exportFolderMissing = "The folder for the export does not exist. Choose another one."
    public static let exportFileIsLink = "The export would be written through a link. Choose another file name."

    /// A secret was added or attached: what the computer sees in its place.
    public static func placeholderReady(name: String?) -> String {
        if let name {
            return "Secret \(name) is ready. A computer sees only its placeholder, never its value."
        }
        return "The secret is ready. A computer sees only its placeholder, never its value."
    }

    public static func outcomeUnknown(_ error: SiloError) -> String {
        "\(error.userMessage) The app is reading the current state again."
    }

    public static func operationFailed(_ code: SiloErrorCode) -> String {
        code.userMessage
    }

    /// Every fixed text above, with a sample of each one that takes a value.
    public static var all: [String] {
        [
            notConnected, notConnectedForAction, otherHistory, connectionReplacedForAction, unknownActionOutcome,
            secretValueInUse,
            exportWritten, exportCopied,
            exportPathNotAbsolute, exportPathGoesUp, exportFolderMissing, exportFileIsLink,
            placeholderReady(name: "github"), placeholderReady(name: nil),
            outcomeUnknown(.failed(.outcomeUnknown, message: "outcome_unknown")),
        ]
    }
}

/// A short notice at the edge of the window.
public struct ToastItem: Hashable, Sendable, Identifiable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case info
        case success
        case warning
        case error
    }

    /// A text the person can copy from the notice, such as a secret's placeholder. Never a
    /// secret's value.
    public struct CopyableDetail: Hashable, Sendable {
        public let title: String
        public let text: String
    }

    public let id: UInt64
    public let kind: Kind
    public let message: String
    public let detail: CopyableDetail?
}

/// The notices shown, newest last, at most `capacity`.
public struct ToastQueue: Equatable, Sendable {
    public static let capacity = 5

    public private(set) var items: [ToastItem] = []
    private var nextId: UInt64 = 1

    public init() {}

    @discardableResult
    public mutating func push(_ kind: ToastItem.Kind, _ message: String, detail: ToastItem.CopyableDetail? = nil) -> UInt64 {
        let id = nextId
        nextId += 1
        items.append(ToastItem(id: id, kind: kind, message: message, detail: detail))
        if items.count > Self.capacity { items.removeFirst(items.count - Self.capacity) }
        return id
    }

    public mutating func dismiss(_ id: UInt64) {
        items.removeAll { $0.id == id }
    }
}
