import Foundation

/// Which of the two levels of the app is shown (`mac-app-design`).
public enum ActiveView: Hashable, Sendable {
    case overview
    case computer(UInt64)
}

/// The two modes of Overview (`first-screen-branching-timeline`).
public enum OverviewMode: String, Hashable, Sendable, CaseIterable {
    case timeline
    case history

    public var title: String {
        switch self {
        case .timeline: "Timeline"
        case .history: "History"
        }
    }
}

/// The span of a receipt: between two checkpoints, or ending at one (`from` nil: the receipt
/// that ends at `to`, as clicking a single checkpoint opens it).
///
/// Two spans are the same span when they have the same checkpoints, whatever their title.
public struct ReceiptSpan: Hashable, Sendable {
    public let from: UInt64?
    public let to: UInt64
    public let title: String?

    /// The receipt that ends at checkpoint `to`.
    public init(endingAt to: UInt64, title: String? = nil) {
        self.from = nil
        self.to = to
        self.title = title
    }

    /// The receipt between two checkpoints. `from` may be an ancestor checkpoint on the base
    /// computer of a fork.
    public init(from: UInt64, to: UInt64, title: String? = nil) {
        self.from = from
        self.to = to
        self.title = title
    }

    public static func == (a: ReceiptSpan, b: ReceiptSpan) -> Bool {
        a.from == b.from && a.to == b.to
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(from)
        hasher.combine(to)
    }

    /// Whether it names checkpoints at all, and two different ones.
    public var isValid: Bool {
        to != 0 && from != 0 && from != to
    }

    /// `#A → #B`, or `#B` for a receipt ending at one checkpoint.
    public var spanText: String {
        if let from { return "#\(from) → #\(to)" }
        return "#\(to)"
    }
}

/// The two modes of a computer's workspace: live, or scoped to a receipt.
public enum ComputerScope: Hashable, Sendable {
    case live
    case receipt(ReceiptSpan)

    public var isLive: Bool { self == .live }
}

/// The four core lenses of a computer's workspace. Extensions add theirs beside these; none is
/// built yet.
public enum ComputerLens: String, Hashable, Sendable, CaseIterable {
    case record
    case diff
    case network
    case traffic

    public var title: String {
        switch self {
        case .record: "Record"
        case .diff: "Diff"
        case .network: "Network"
        case .traffic: "Model & tools"
        }
    }
}
