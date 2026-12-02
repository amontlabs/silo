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
    /// A line of the record: a report (anything a program inside told Silo, such as the agent's
    /// summary of itself an older record may hold), a gap, or a fact. Anything that is not
    /// plainly a fact is not one.
    ///
    /// Who said it comes before the kind it names, as in the recorder (`recorder.zig`,
    /// `kindIndex`): a report that names the kind `gap` is a report. A gap is the recorder's own
    /// word that lines are missing, and a program inside never speaks in it.
    public static func classify(recordLine line: RecordLine) -> EpistemicKind {
        if line.is == .report || line.kind == .report || line.kind == agentSummaryOfOldRecords { return .report }
        if line.kind == .gap { return .gap }
        return .fact
    }

    /// The kind of an agent's summary of itself, which records of before protocol v2 may hold.
    /// It is a report whatever its line says.
    public static let agentSummaryOfOldRecords = RecordLineKind.other("agent_summary")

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

/// A receipt as the app shows it: what Silo saw, each item a fact or a gap where it saw nothing.
///
/// No summary by the agent is shown beside it: the owner dropped
/// `agent-summary-beside-receipt`, since a receipt spans any two checkpoints.
public struct ReceiptPresentation: Hashable, Sendable {
    public let summary: ReceiptSummary
    /// Facts Silo saw, and gaps where it saw nothing. Never a report.
    public let verifiedFacts: [PresentedFact]
    /// How many facts of the receipt come after `verifiedFacts`: an export holds them all.
    public let omittedFacts: Int

    public init(detail: ReceiptDetail) {
        summary = detail.summary
        verifiedFacts = detail.facts.map {
            PresentedFact(kind: EpistemicClassifier.classify(receiptFact: $0), factKind: $0.kind, text: $0.text)
        }
        omittedFacts = Int(detail.omittedFacts)
    }
}

/// A receipt's items as the strip counts them: the facts and gaps the engine sent, and how many
/// facts it left out of its answer, which an export holds.
public struct WorkspaceReceiptFacts: Sendable {
    public let presentation: ReceiptPresentation
    /// Facts and gaps.
    public let items: [PresentedFact]
    /// How many facts the engine left out, when it left any out.
    public let leftOut: Int?

    public init(_ presentation: ReceiptPresentation) {
        self.presentation = presentation
        items = presentation.verifiedFacts
        leftOut = presentation.omittedFacts > 0 ? presentation.omittedFacts : nil
    }

    public var gapCount: Int { items.filter { $0.kind == .gap }.count }

    public var countText: String {
        let facts = items.count - gapCount
        var text = facts == 1 ? "1 fact" : "\(facts) facts"
        if leftOut != nil { text = "\(facts)+ facts" }
        if gapCount > 0 { text += gapCount == 1 ? " · 1 gap" : " · \(gapCount) gaps" }
        return text
    }
}

/// A line of a record, named apart from the same number in another computer's record: a receipt
/// that starts on a computer this one was forked from shows lines of both.
public struct RecordLineID: Hashable, Sendable {
    public let scope: RecordScope
    public let seq: UInt64

    public init(scope: RecordScope, seq: UInt64) {
        self.scope = scope
        self.seq = seq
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

    public var id: RecordLineID { RecordLineID(scope: line.computer, seq: line.seq) }
    public var visual: EpistemicVisualSpec { .of(kind) }
}
