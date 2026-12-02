import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// `never-shown-as-a-fact`: a report or an opinion is never shown as a fact.
// `kinds-look-different`: facts, reports, opinions and gaps look different on screen.

@Suite struct EpistemicTests {
    static let h = Wire.historyHex(3)

    static func line(_ seq: UInt64, kind: String, is isText: String, outside: String? = "probe") -> RecordLine {
        Wire.recordLine(
            seq: seq, history: h, eventSeq: seq, computer: 1, timeNs: 1_764_000_000_000_000_000 + Int64(seq),
            kind: kind, is: isText, fields: ["text": "line \(seq)"], outside: outside)
    }

    /// Every kind looks unlike every other, on every attribute a person can see or hear.
    @Test func noTwoKindsLookAlike() {
        let specs = EpistemicKind.allCases.map(EpistemicVisualSpec.of)
        for (i, a) in specs.enumerated() {
            #expect(a.kind == EpistemicKind.allCases[i])
            for b in specs[(i + 1)...] {
                #expect(a.railStyle != b.railStyle, "\(a.kind) and \(b.kind) share a rail")
                #expect(a.badgeText != b.badgeText, "\(a.kind) and \(b.kind) share a badge")
                #expect(a.accessibilityPrefix != b.accessibilityPrefix, "\(a.kind) and \(b.kind) read the same")
            }
        }
        #expect(Set(specs.map(\.railStyle)).count == RailStyle.allCases.count)
    }

    /// Only a fact reads as one: no badge, a solid rail. Everything else is marked.
    @Test func onlyAFactIsShownAsAFact() {
        for kind in EpistemicKind.allCases {
            let spec = EpistemicVisualSpec.of(kind)
            #expect(spec.isVerifiedFact == (kind == .fact))
            #expect((spec.badgeText == nil) == (kind == .fact))
            #expect((spec.railStyle == .solid) == (kind == .fact))
            #expect(spec.usesItalicText == (kind == .report))
            #expect(spec.accessibilityText("x").hasPrefix(spec.accessibilityPrefix))
        }
        #expect(EpistemicVisualSpec.of(.report).badgeText == "UNVERIFIED REPORT")
        #expect(EpistemicVisualSpec.of(.opinion).badgeText == "OPINION")
        #expect(EpistemicVisualSpec.of(.gap).badgeText == "RECORD GAP")
    }

    /// A line is a fact only when the recorder says it is one and it is neither a gap nor a
    /// report of any kind. A report stays a report whatever kind it names, `gap` too.
    @Test func recordLinesAreClassifiedByWhatTheRecorderSays() {
        let kinds = ["model_call", "tool_call", "file_change", "host_reached", "control", "gap", "report", "agent_summary", "something_new"]
        var seq: UInt64 = 1
        for kind in kinds {
            for isText in ["fact", "report"] {
                let line = Self.line(seq, kind: kind, is: isText)
                seq += 1
                let got = EpistemicClassifier.classify(recordLine: line)
                let presented = PresentedRecordLine(line)
                #expect(presented.kind == got)
                if isText == "report" || kind == "report" || kind == "agent_summary" {
                    #expect(got == .report, "\(kind) is \(isText) shown as \(got)")
                    #expect(!presented.visual.isVerifiedFact)
                } else if kind == "gap" {
                    #expect(got == .gap)
                } else {
                    #expect(got == .fact)
                }
            }
        }
        // An engine event the recorder wrote is a fact.
        let event = Wire.recordLine(
            seq: 99, history: Self.h, eventSeq: 4, computer: 1, timeNs: 1_764_000_000_000_000_000,
            kind: "computer_state", fields: ["computer_id": 1, "state": "running"])
        #expect(EpistemicClassifier.classify(recordLine: event) == .fact)
    }

    /// A receipt shows what Silo saw: facts, and gaps where it saw nothing, and nothing beside
    /// them (`agent-summary-beside-receipt` was dropped).
    @Test func aReceiptShowsOnlyWhatSiloSaw() {
        let detail = Wire.decode(ReceiptDetail.self, [
            "summary": ["id": 1, "computer": 1, "from": 3, "to": 4, "started_ns": 1, "ended_ns": 2, "title": "Fix login"] as [String: Any],
            "facts": [
                ["kind": "model_call", "text": "anthropic: 12 calls"],
                ["kind": "file_change", "text": "wrote src/login.ts"],
                ["kind": "gap", "text": "no line from 10:01 to 10:02"],
            ],
            "omitted_facts": 3,
        ] as [String: Any])
        let presentation = ReceiptPresentation(detail: detail)
        #expect(presentation.verifiedFacts.map(\.kind) == [.fact, .fact, .gap])
        #expect(presentation.verifiedFacts.allSatisfy { $0.kind != .report && $0.kind != .opinion })
        #expect(presentation.verifiedFacts.last?.visual.badgeText == "RECORD GAP")
        // The facts the engine left out are counted, never shown as a fact or a gap.
        #expect(presentation.omittedFacts == 3)
        #expect(Mirror(reflecting: presentation).children.map(\.label) == ["summary", "verifiedFacts", "omittedFacts"])
    }

    /// The strip counts facts and gaps apart, and says when the engine left facts out: never a
    /// count that reads as all of them, and never a fact left out shown as a gap.
    @Test func aReceiptsFactsAreCountedWithThoseLeftOut() {
        func facts(_ kinds: [String], omitted: Int) -> WorkspaceReceiptFacts {
            let detail = Wire.decode(ReceiptDetail.self, [
                "summary": ["id": 1, "computer": 1, "from": 3, "to": 4, "started_ns": 1, "ended_ns": 2, "title": "t"] as [String: Any],
                "facts": kinds.map { ["kind": $0, "text": "t"] },
                "omitted_facts": omitted,
            ] as [String: Any])
            return WorkspaceReceiptFacts(ReceiptPresentation(detail: detail))
        }
        let none = facts([], omitted: 0)
        #expect(none.items.isEmpty && none.leftOut == nil && none.gapCount == 0)
        #expect(none.countText == "0 facts")
        let one = facts(["model_call"], omitted: 0)
        #expect(one.leftOut == nil && one.countText == "1 fact")
        let mixed = facts(["model_call", "gap", "file_change", "gap"], omitted: 0)
        #expect(mixed.gapCount == 2 && mixed.countText == "2 facts · 2 gaps")
        // Facts left out: counted apart, the count marked as a floor, the gaps those sent.
        let cut = facts(["model_call", "gap"], omitted: 5)
        #expect(cut.leftOut == 5 && cut.gapCount == 1)
        #expect(cut.countText == "1+ facts · 1 gap")
        let onlyLeftOut = facts([], omitted: 1)
        #expect(onlyLeftOut.items.isEmpty && onlyLeftOut.leftOut == 1)
        #expect(onlyLeftOut.countText == "0+ facts")
    }

    /// History is made of engine events, which are facts; a report never enters it.
    @Test func historyHoldsNoReport() {
        let report = Self.line(1, kind: "report", is: "report")
        let summary = Self.line(2, kind: "agent_summary", is: "report")
        let event = Wire.recordLine(
            seq: 3, history: Self.h, eventSeq: 7, computer: 1, timeNs: 1_764_000_000_000_000_003,
            kind: "host_allowed", fields: ["computer_id": 1, "host": "a.example"])
        let entries = HistoryBuilder.build(
            recordItems: HistoryBuilder.recordItems([report, summary, event]), liveEvents: [], projection: Wire.projection(FakeState(history: Self.h, seq: 7)),
            names: [1: "dev-box"])
        #expect(entries.count == 1)
        #expect(entries.allSatisfy { $0.kind == .fact })
    }

    /// A secret's value is in nothing the store keeps or shows.
    @Test @MainActor func aSecretsValueIsNowhereInTheStore() async throws {
        let h = Harness()
        try await h.start()
        let secret = "hunter2-value-never-shown"
        let value = SecretBytes(copying: Array(secret.utf8))
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: "dev-box", networkMode: .open))
        await h.store.submitAnswered(.addSecret(name: "github", allowedHosts: ["api.github.com"], value: value))
        try await h.converge("secret added")
        guard let c = h.store.projection?.computers.first?.id, let s = h.store.projection?.secrets.first?.id else {
            throw TimedOut(description: "no rows")
        }
        await h.store.submitAnswered(.attachSecret(secret: s, computer: c, envVar: "GITHUB_TOKEN"))
        try await h.converge("attached")
        await h.store.loadRecords(computer: c)
        await h.store.loadCheckpoints(computer: c)
        await h.store.loadHosts(computer: c)
        await h.store.loadReceipt(.receipt(1))
        await h.store.loadReceipts(ReceiptQueryKey(computer: c))
        await h.store.loadDiff(DiffKey(computer: c, from: 1, to: 2))
        await h.store.loadEngineStatus()
        #expect(value.isWiped)
        value.withUnsafeBytes { #expect($0.allSatisfy { $0 == 0 }) }

        var everything = ""
        dump(h.store.projection, to: &everything)
        dump(h.store.toasts, to: &everything)
        dump(h.store.actions.underWay, to: &everything)
        dump(h.store.historyEntries, to: &everything)
        dump(h.store.recordsByComputer, to: &everything)
        dump(h.store.checkpointsByComputer, to: &everything)
        dump(h.store.hostsByComputer, to: &everything)
        dump(h.store.receiptDetailCache, to: &everything)
        dump(h.store.receiptsByQuery, to: &everything)
        dump(h.store.diffCache, to: &everything)
        dump(h.store.engineStatus, to: &everything)
        dump(h.store.completedOpsInHistory, to: &everything)
        dump(h.store.connectionState, to: &everything)
        dump(UserAction.addSecret(name: "n", allowedHosts: [], value: SecretBytes(copying: Array(secret.utf8))), to: &everything)
        #expect(!everything.contains(secret))
        #expect(everything.contains("silo-secret-"), "the placeholder can be copied")
        #expect(UserAction.addSecret(name: "n", allowedHosts: [], value: value).key == .newSecret(name: "n"))
        await h.stop()
    }
}
