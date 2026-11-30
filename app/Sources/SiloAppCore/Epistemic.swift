import SiloClient

/// What Silo knows of one thing it shows, which sets how it looks (`kinds-look-different`). A
/// report, an opinion or a gap is never shown as a fact (`never-shown-as-a-fact`).
public enum EpistemicKind: String, Hashable, Sendable, CaseIterable {
    /// Something Silo saw itself, from outside the computer.
    case fact
    /// Something a program inside the computer told Silo. Unverified.
    case report
    /// What a classifier, or you, think about facts and reports.
    case opinion
    /// Facts or reports that were lost, or that a source could not see, recorded as missing.
    case gap
}

/// The rail drawn beside an item, one per kind (`mac-app-design`).
public enum RailStyle: String, Hashable, Sendable, CaseIterable {
    case solid
    case dotted
    case diamond
    case amberGap
}

/// How an item of one kind looks. The views draw from this and nothing else, and
/// `EpistemicTests` checks that no two kinds look alike and that only a fact reads as one.
public struct EpistemicVisualSpec: Hashable, Sendable {
    public let kind: EpistemicKind
    public let railStyle: RailStyle
    public let usesItalicText: Bool
    /// The badge beside the item. A fact has none.
    public let badgeText: String?
    /// What VoiceOver reads before the item.
    public let accessibilityPrefix: String
    public let isVerifiedFact: Bool

    public static func of(_ kind: EpistemicKind) -> EpistemicVisualSpec {
        switch kind {
        case .fact:
            EpistemicVisualSpec(
                kind: .fact, railStyle: .solid, usesItalicText: false, badgeText: nil,
                accessibilityPrefix: "Fact", isVerifiedFact: true)
        case .report:
            EpistemicVisualSpec(
                kind: .report, railStyle: .dotted, usesItalicText: true, badgeText: "UNVERIFIED REPORT",
                accessibilityPrefix: "Unverified report", isVerifiedFact: false)
        case .opinion:
            EpistemicVisualSpec(
                kind: .opinion, railStyle: .diamond, usesItalicText: false, badgeText: "OPINION",
                accessibilityPrefix: "Opinion", isVerifiedFact: false)
        case .gap:
            EpistemicVisualSpec(
                kind: .gap, railStyle: .amberGap, usesItalicText: false, badgeText: "RECORD GAP",
                accessibilityPrefix: "Gap in the record", isVerifiedFact: false)
        }
    }

    /// The text VoiceOver reads for an item of this kind.
    public func accessibilityText(_ text: String) -> String {
        "\(accessibilityPrefix): \(text)"
    }
}

/// Sorts what the engine hands out into its kind.
public enum EpistemicClassifier {
    /// A line of the record: a gap, a report (anything a program inside told Silo, or an
    /// agent's summary of itself), or a fact. Anything that is not plainly a fact is not one.
    public static func classify(recordLine line: RecordLine) -> EpistemicKind {
        if line.kind == .gap { return .gap }
        if line.is == .report || line.kind == .report || line.kind == .agentSummary { return .report }
        return .fact
    }

    /// A fact of a receipt: a gap, or something Silo saw.
    public static func classify(receiptFact fact: ReceiptFact) -> EpistemicKind {
        fact.kind == .gap ? .gap : .fact
    }
}

/// One item of a receipt as the app shows it.
public struct PresentedFact: Hashable, Sendable {
    public let kind: EpistemicKind
    public let factKind: ReceiptFactKind
    public let text: String

    public var visual: EpistemicVisualSpec { .of(kind) }
}

/// The agent's own summary of a receipt's span: a report, unverified, shown apart from the facts.
public struct UnverifiedReportBlock: Hashable, Sendable {
    public let text: String
    public var kind: EpistemicKind { .report }
    public var visual: EpistemicVisualSpec { .of(.report) }
}

/// A receipt as the app shows it: what Silo saw (each item a fact, or a gap where it saw
/// nothing), and apart from it the agent's own summary, which is never among them.
public struct ReceiptPresentation: Hashable, Sendable {
    public let summary: ReceiptSummary
    /// Facts Silo saw, and gaps where it saw nothing. Never a report.
    public let verifiedFacts: [PresentedFact]
    public let unverifiedAgentSummary: UnverifiedReportBlock?

    public init(detail: ReceiptDetail) {
        summary = detail.summary
        verifiedFacts = detail.facts.map {
            PresentedFact(kind: EpistemicClassifier.classify(receiptFact: $0), factKind: $0.kind, text: $0.text)
        }
        unverifiedAgentSummary = detail.unverifiedSummary.flatMap {
            $0.isEmpty ? nil : UnverifiedReportBlock(text: $0)
        }
    }
}

/// One line of the record as the app shows it.
public struct PresentedRecordLine: Hashable, Sendable, Identifiable {
    public let line: RecordLine
    public let kind: EpistemicKind

    public init(_ line: RecordLine) {
        self.line = line
        kind = EpistemicClassifier.classify(recordLine: line)
    }

    public var id: UInt64 { line.seq }
    public var visual: EpistemicVisualSpec { .of(kind) }
}
