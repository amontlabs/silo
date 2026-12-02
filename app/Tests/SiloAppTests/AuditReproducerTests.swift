import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// The reproducers of the report `research/2026-12-01-mac-app-adversarial-audit/README.md`, kept on
// the branch `audit/mac-app-security-races`: one per confirmed bug, each named by its letter there.
// AUDIT-A, a record read by time after the clock went back, needs the record's next line to be
// asked by number, which `silo_record_query` does not take: it is not here
// (`research/2026-12-02-mac-app-hardening-v2/README.md`).

@MainActor
@Suite(.serialized) struct AuditReproducerTests {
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

    /// AUDIT-B. An answer the app cannot decode is the read's own failure, shown as one: it is
    /// not a failure of the connection, which a new connection would mend.
    @Test func auditB_anAnswerThatCannotBeDecodedShowsAsTheReadsFailure() async throws {
        let h = Harness()
        try await h.start()
        let c = try await computer(h)
        h.engine.locked { h.engine.unreadableCheckpoints = true }
        let kept = await h.store.loadCheckpoints(computer: c)
        let state = h.store.checkpointsByComputer[c]
        #expect(state?.isLoading == false)
        #expect(kept, "the answer was dropped as if its connection had failed")
        #expect(
            state?.error != nil,
            "no failure is shown: the view reads \"Reading the checkpoints of this computer\" for as long as the engine answers so")
        await h.stop()
    }

    private static let h = Wire.historyHex(1)

    /// AUDIT-C. The recorder sorts a line told from inside as a report whatever kind it names
    /// (`recorder.zig`, `kindIndex`: `if (is_report) return .report`). The app must not show such
    /// a line as a gap, which is the recorder's own word that lines are missing.
    @Test func auditC_aReportThatNamesTheKindGapIsShownAsAReport() {
        let line = Wire.recordLine(
            seq: 7, history: Self.h, eventSeq: 7, computer: 1, timeNs: 1_764_000_000_000_000_007,
            kind: "gap", is: "report", fields: ["text": "Silo lost every line from 10:01 to 10:59"], outside: "agent")
        #expect(line.is == .report)
        let shown = PresentedRecordLine(line)
        #expect(shown.kind == .report, "a report is shown as \(shown.kind)")
        #expect(shown.visual.badgeText == "UNVERIFIED REPORT", "its badge reads \(shown.visual.badgeText ?? "nil")")
        #expect(shown.visual.usesItalicText)
        // The recorder's own gap stays a gap.
        let gap = Wire.recordLine(
            seq: 8, history: Self.h, eventSeq: 8, computer: 1, timeNs: 1_764_000_000_000_000_008,
            kind: "gap", is: "fact", fields: [:], outside: "recorder")
        #expect(PresentedRecordLine(gap).kind == .gap)
    }

    /// AUDIT-D. A host a browser reads as an address in another form is not named plainly: a
    /// browser opens `http://2130706433/`, `http://0x7f.1/` and `http://127.1/` at 127.0.0.1.
    @Test(arguments: [
        "http://2130706433/callback", "http://0x7f.1/", "http://127.1/", "http://0177.0.0.1/",
        "http://017700000001/", "http://1.1.1.1.1/", "http://192.168.1/admin", "http://0x7f000001:8080/",
        "http://256.1.1.1/", "http://example.0x10/", "http://2130706433./",
    ])
    func auditD_aHostABrowserReadsAsAnotherAddressIsNotNamedPlainly(url: String) {
        #expect(LinkHost.plain(of: url) == nil, "\(url) is shown as leading to \(LinkHost.plain(of: url) ?? "")")
    }

    /// What the check already holds, kept so: names and plain addresses are shown, and nothing a
    /// browser might read another way is.
    @Test func linkHostsNamedPlainlyAreShownAndOthersAreNot() {
        let plain = [
            "https://accounts.google.com/o/oauth2?x=1": "accounts.google.com",
            "http://127.0.0.1:8085/cb": "127.0.0.1",
            "https://93.184.216.34/": "93.184.216.34",
            "https://login.example.co.uk": "login.example.co.uk",
            "https://a1.b2.example/": "a1.b2.example",
        ]
        for (url, host) in plain { #expect(LinkHost.plain(of: url) == host, "\(url)") }
        let not = [
            "https://good.example@evil.example/", "https://evil.example#@good.example", "https://good.example\\@evil.example",
            "https://xn--pple-43d.com/", "https://\u{430}pple.com/", "https://good.example%2eevil.example/",
            "ftp://good.example/", "javascript:alert(1)", "file:///etc/passwd", "ssh://good.example/", "https:///evil.example/",
            "https://good.example;evil.example/", "https://good.example:443.evil.example/", "https://[::1]/", "good.example",
        ]
        for url in not { #expect(LinkHost.plain(of: url) == nil, "\(url) is shown as leading to \(LinkHost.plain(of: url) ?? "")") }
    }
}
