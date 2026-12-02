import SiloClient

/// The short word the record shows in front of a line, in its tag column.
public enum RecordLineTag {
    /// "Gap" is the recorder's own word that lines are missing: a report that names the kind
    /// `gap` is tagged as the report it is.
    public static func of(_ line: RecordLine) -> String {
        switch line.kind {
        case .event: "Engine"
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .control: "Control"
        case .gap: EpistemicClassifier.classify(recordLine: line) == .gap ? "Gap" : "Report"
        case .report: "Report"
        case .other(let name): line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "Report" : name
        }
    }
}
