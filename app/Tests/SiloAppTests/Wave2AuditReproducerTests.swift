import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// The reproducers of the report `research/2026-12-01-mac-app-wave2-deep-audit/README.md`, kept on
// the branch `audit/mac-app-wave2-deep-audit`: one per confirmed bug, each named by its letter
// there, and the counter-audit of `LinkHost.plain(of:)`.

@MainActor
@Suite(.serialized) struct Wave2AuditReproducerTests {
    /// Sets up one stopped computer through the store.
    func computer(_ h: Harness, _ name: String = "dev-box") async throws -> UInt64 {
        h.engine.autoFinish = true
        await h.store.submitAnswered(.setUpComputer(name: name, networkMode: .open))
        h.engine.autoFinish = false
        try await h.converge("setup of \(name)")
        guard let c = h.store.projection?.computers.first(where: { $0.name == name })?.id else {
            throw TimedOut(description: "no computer \(name)")
        }
        return c
    }

    /// Runs `action` and waits until the store shows the state it leads to.
    func run(_ h: Harness, _ action: UserAction, _ what: String) async throws {
        h.engine.autoFinish = true
        await h.store.submitAnswered(action)
        h.engine.autoFinish = false
        try await h.converge(what)
    }

    private static let h = Wire.historyHex(1)

    /// WAVE2-E. The Network lens shows the hosts a computer may reach "now". The store keeps a
    /// read of them and reads it again after the events that change them; a whole state read
    /// again, which skips those events, must not leave the read of before standing.
    @Test func wave2E_aHostListReadBeforeTheStateWasReadAgainIsReadAgain() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        let host = "api.example.com"
        try await run(h, .allowHost(computer: c, host: host), "allow \(host)")
        #expect(await h.store.loadHosts(computer: c))
        #expect(h.store.hostsByComputer[c]?.value?.allowed == [host])

        // The host is revoked, and more inputs come than the follower can catch up with: it
        // reads the whole state again and never sees the revoke as an event.
        h.engine.locked {
            h.engine.ringCapacity = 1
            if let i = h.engine.index(c) { h.engine.state.computers[i].hosts.removeAll { $0 == host } }
            h.engine.input([(.hostRevoked, ["computer": c, "host": host])])
            for _ in 0..<3 {
                let s = h.engine.id()
                h.engine.state.secrets.append(.init(id: s, name: "burst\(s)", hosts: []))
                h.engine.input([(.secretAdded, ["secret": s, "name": "burst\(s)"])])
            }
            h.engine.ringCapacity = 4_096
        }
        try await h.converge("after the resync")
        #expect(h.shownStates.contains(.resyncing(reason: .followResync)))
        #expect(h.store.projection?.computer(c)?.hosts == [])

        try? await h.eventually("the hosts read again", timeout: .seconds(2)) {
            h.store.hostsByComputer[c]?.value?.allowed == []
        }
        #expect(
            h.store.hostsByComputer[c]?.value?.allowed == [],
            "the store holds \(h.store.hostsByComputer[c]?.value?.allowed ?? []) as allowed, the engine holds none")
        await h.stop()
    }

    /// WAVE2-F. The Save panel of a receipt stays open for as long as the owner likes. If the
    /// engine is rebuilt meanwhile, the store shows a new history, whose receipt of the same
    /// number is another (`engine/src/loop/recording.zig`: ids "may be the same"). An export
    /// asked with the numbers of a receipt shown in the history before is refused.
    @Test func wave2F_aReceiptShownInAHistoryBeforeIsNotExported() async throws {
        let h = Harness()
        try await h.start()
        let shownIn = try #require(h.store.projection?.history)
        h.engine.rebuild()
        try await h.converge("new history")
        let now = try #require(h.store.projection?.history)
        #expect(now != shownIn)

        let path = FileManager.default.temporaryDirectory.appendingPathComponent("wave2f-receipt-1.md").path
        let written = await h.store.exportReceipt(1, format: .markdown, destPath: path, history: shownIn)
        #expect(written == .failure(.otherHistory), "receipt 1 of the new history was written as the one shown: \(written)")
        let copied = await h.store.exportReceipt(1, format: .markdown, history: shownIn)
        #expect(copied == .failure(.otherHistory), "receipt 1 of the new history was copied as the one shown: \(copied)")
        let between = await h.store.exportReceiptBetween(computer: 1, from: 1, to: 2, format: .markdown, history: shownIn)
        #expect(between == .failure(.otherHistory), "the span of the new history was exported as the one shown: \(between)")

        // A receipt of the history shown exports as before.
        #expect(await h.store.exportReceipt(1, format: .markdown, history: now) == .success(.inlineText("# Receipt 1\n")))
        #expect(await h.store.exportReceipt(1, format: .markdown) == .success(.inlineText("# Receipt 1\n")))
        await h.stop()
    }

    /// WAVE2-G. "Gap" is the recorder's own word that lines are missing (AUDIT-C). The record's
    /// tag column must not give it to a report that names the kind `gap`.
    @Test func wave2G_aReportThatNamesTheKindGapIsNotTaggedGap() {
        let report = Wire.recordLine(
            seq: 7, history: Self.h, eventSeq: 7, computer: 1, timeNs: 1_764_000_000_000_000_007,
            kind: "gap", is: "report", fields: ["text": "Silo lost every line from 10:01 to 10:59"], outside: "agent")
        #expect(PresentedRecordLine(report).kind == .report)
        #expect(RecordLineTag.of(report) == "Report", "a report is tagged \(RecordLineTag.of(report))")
        // The recorder's own gap keeps its word.
        let gap = Wire.recordLine(
            seq: 8, history: Self.h, eventSeq: 8, computer: 1, timeNs: 1_764_000_000_000_000_008,
            kind: "gap", is: "fact", fields: [:], outside: "recorder")
        #expect(RecordLineTag.of(gap) == "Gap")
    }

    /// WAVE2-H, what holds of it. One line of a computer's record the app cannot decode is held
    /// in its place as a line the app cannot read, apart from facts, reports, opinions and gaps;
    /// the lines before it and after it are read and shown, the read does not fail, and History
    /// says it may lack entries, since the line may hold an event.
    @Test func wave2H_aRecordWithAnUnreadableLineShowsItApartBetweenTheLinesAroundIt() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        #expect(await h.store.loadRecords(computer: c))
        let held = h.store.recordsByComputer[c]?.value?.lines.map(\.seq) ?? []
        let next = h.engine.locked { h.engine.state.seq + 1 }
        h.engine.locked { h.engine.unreadableRecordLineAt = next }

        try await run(h, .start(computer: c), "start")
        try await run(h, .stop(computer: c), "stop")
        _ = await h.store.loadRecords(computer: c)

        let inEngine = h.engine.locked { h.engine.recordLines(c).map(\.seq) }
        try #require(inEngine.contains(next), "the start wrote no line \(next) in the record of computer \(c)")
        let after = inEngine.filter { $0 > next }
        try #require(!after.isEmpty, "no line was written after line \(next)")
        let state = h.store.recordsByComputer[c]
        #expect(state?.isLoading == false)
        #expect(state?.error == nil, "one line the app cannot read failed the whole record")
        let log = try #require(state?.value)
        // The lines before the unreadable one and those after it are all shown.
        #expect(log.lines.map(\.seq) == inEngine.filter { $0 != next })
        #expect(Array(log.lines.map(\.seq).prefix(held.count)) == held)
        #expect(log.lines.map(\.seq).suffix(after.count) == ArraySlice(after))
        // The unreadable line is held in its place, as its own kind: never a fact or a gap.
        #expect(log.unreadable.map(\.seq) == [next])
        let order = log.entries.map(\.seq)
        #expect(order == inEngine.map(Optional.some), "the unreadable line is not in its place")
        let shown = PresentedUnreadableLine(try #require(log.unreadable.first), scope: .computer(c))
        #expect(shown.kind == .unreadable)
        #expect(shown.kind != .fact && shown.kind != .gap)
        #expect(!shown.visual.isVerifiedFact)
        #expect(shown.place == "Line \(next)")
        #expect(shown.text.contains("not a time"))
        #expect(!log.lines.contains { $0.seq == next }, "the unreadable line was read as a line")
        // History says it may lack what the line held.
        #expect(h.store.historyIsPartial, "History does not say it may lack entries")
        #expect(h.store.connectionState == .live, "the failure was taken as the connection's")
        await h.stop()
    }

    /// The counter-audit of AUDIT-D's fix: forms of a host a browser reads one way and the check
    /// another. A host is shown only when it is the host the browser opens.
    @Test func linkHostCounterAudit() {
        let shown: [String: String] = [
            // What it names is where it leads: a name under another, a path, a root dot.
            "http://github.com.evil.example/": "github.com.evil.example",
            "http://evil.example/github.com": "evil.example",
            "http://127.0.0.1.nip.io/": "127.0.0.1.nip.io",
            "http://localhost./": "localhost.",
            "http://LOCALHOST:8080/": "LOCALHOST",
            "https://0.0.0.0/": "0.0.0.0",
        ]
        for (url, host) in shown { #expect(LinkHost.plain(of: url) == host, "\(url)") }
        let not = [
            // IPv6, IPv4 inside IPv6, a zone.
            "http://[::ffff:127.0.0.1]/", "http://[0:0:0:0:0:ffff:7f00:1]/", "http://[fe80::1%25en0]/", "http://[127.0.0.1]/",
            // A user part a browser drops, with a port or a percent-encoded `@`.
            "https://github.com@127.0.0.1/", "https://github.com:443@evil.example/", "https://github.com%40127.0.0.1/",
            "http://user:@github.com/", "http://github.com?@evil.example",
            // An address in another form, a root dot after one, or a last label a browser reads as a number.
            "http://127.0.0.1./", "http://127.0.0.1../", "http://1e1/", "http://0x/", "http://127.0.0.0x1/", "http://example.1x/",
            "http://example.123/", "http://00.0.0.0/", "http://1.2.3.04/", "http://4294967296/",
            // No host in the text URLComponents reads, where a browser finds one.
            "http:github.com", "http:/github.com/", "http:///github.com/", "http://github.com%2e/", "http://XN--abc.example/",
        ]
        for url in not { #expect(LinkHost.plain(of: url) == nil, "\(url) is shown as leading to \(LinkHost.plain(of: url) ?? "")") }
    }
}
