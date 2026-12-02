import Foundation
@testable import SiloAppCore
import SiloClient
import SwiftUI
import Testing

@testable import SiloAppUI

/// The checkpoint line, the record's rows and the check of its chain say what the record and
/// the receipt cut hold, no more.
@MainActor
@Suite struct WorkspaceReviewTests {
    // MARK: Checkpoint line

    static func checkpoint(_ id: UInt64, parent: UInt64?) -> CheckpointRow {
        Wire.decode(CheckpointRow.self, [
            "id": id, "created_at_ns": Int64(id) * 1_000, "trigger": "asked", "label": NSNull(), "parent": Wire.null(parent),
        ])
    }

    /// #1, #2, #3, then #4 taken after a restore to #1, so #4's parent is #1.
    static func line(base: UInt64? = nil) -> SpineLine {
        let checkpoints = [checkpoint(1, parent: nil), checkpoint(2, parent: 1), checkpoint(3, parent: 2), checkpoint(4, parent: 1)]
        return SpineLine(layout: SpineLayout(width: 600, count: checkpoints.count, origin: base), checkpoints: checkpoints, base: base)
    }

    /// The receipt ending at #4 is cut from #3, the checkpoint before it in the record, as
    /// `ReceiptCut` and the engine's export cut it: the line paints #3 → #4, not #1 → #4.
    @Test func aReceiptEndingAtACheckpointStartsAtTheOneBeforeIt() {
        let line = Self.line()
        #expect(line.region(of: .receipt(ReceiptSpan(endingAt: 4))) == SpineRegion(start: 2, end: 3))
        #expect(line.region(of: .receipt(ReceiptSpan(endingAt: 2))) == SpineRegion(start: 0, end: 1))
        #expect(line.region(of: .receipt(ReceiptSpan(endingAt: 1))) == SpineRegion(start: -1, end: 0), "from where it began")
        #expect(line.region(of: .receipt(ReceiptSpan(from: 1, to: 4))) == SpineRegion(start: 0, end: 3))
        #expect(line.region(of: .live) == nil)
    }

    /// An edge trimmed onto the other end stops one node short, so the receipt never becomes
    /// the one ending there, whose start the fixed end is not.
    @Test func aTrimmedEdgeNeverMeetsTheOtherEnd() {
        let line = Self.line()
        let open = SpineRegion(start: 0, end: 3)
        let start = SpineDrag.trimmed(fixed: 3, original: open, held: .start, position: 3, movingStart: true, on: line)
        #expect(start?.region == SpineRegion(start: 2, end: 3))
        #expect(start?.grip == .start)
        let end = SpineDrag.trimmed(fixed: 0, original: open, held: .end, position: 0, movingStart: false, on: line)
        #expect(end?.region == SpineRegion(start: 0, end: 1))
        #expect(end?.grip == .end)
        // The start, swapped past an end at the last checkpoint and brought back onto it, has no
        // node after it: the edge stops before it.
        let swapped = SpineDrag.trimmed(
            fixed: 3, original: SpineRegion(start: 1, end: 3), held: .start, position: 3, movingStart: false, on: line)
        #expect(swapped?.region == SpineRegion(start: 2, end: 3))
        // Swapped and brought back onto the end it passed, the edge does not snap the region back.
        let returned = SpineDrag.trimmed(
            fixed: 2, original: SpineRegion(start: 1, end: 2), held: .start, position: 2, movingStart: false, on: line)
        #expect(returned?.region == SpineRegion(start: 2, end: 3))
        // Past the other end the two swap.
        let past = SpineDrag.trimmed(fixed: 1, original: SpineRegion(start: 1, end: 3), held: .end, position: 0, movingStart: false, on: line)
        #expect(past?.region == SpineRegion(start: 0, end: 1))
        #expect(past?.grip == .start)
        // An edge back where it was held keeps the receipt as it is.
        let first = SpineRegion(start: -1, end: 0)
        let back = SpineDrag.trimmed(fixed: 0, original: first, held: .end, position: 0, movingStart: false, on: line)
        #expect(back?.region == first)
        #expect(line.span(of: first, scope: .receipt(ReceiptSpan(endingAt: 1))) == ReceiptSpan(endingAt: 1))
        // A trimmed region is a receipt between its two ends.
        #expect(line.span(of: SpineRegion(start: 2, end: 3), scope: .receipt(ReceiptSpan(from: 1, to: 4))) == ReceiptSpan(from: 3, to: 4))
    }

    /// A drag that would open nothing yet shows the receipt open, never the computer live.
    @Test func aDragThatOpensNothingShowsTheOpenReceipt() {
        let scope = ComputerScope.receipt(ReceiptSpan(endingAt: 3))
        let line = Self.line(base: 9).signature
        let nothing = SpineDrag(kind: .sweep(fixed: -1), takenOn: line, region: SpineRegion(start: -1, end: -1), grip: .end, preview: nil)
        #expect(SpineDrag.shown(nothing, scope: scope) == scope)
        let some = SpineDrag(
            kind: .sweep(fixed: 0), takenOn: line, region: SpineRegion(start: 0, end: 1), grip: .end, preview: ReceiptSpan(from: 1, to: 2))
        #expect(SpineDrag.shown(some, scope: scope) == .receipt(ReceiptSpan(from: 1, to: 2)))
        #expect(SpineDrag.shown(nil, scope: scope) == scope)
    }

    // MARK: Check of the chain

    static func verify(ok: Bool, lines: UInt64, bad: UInt64? = nil) -> RecordVerify {
        Wire.decode(RecordVerify.self, ["ok": ok, "checked_lines": lines, "first_bad_seq": Wire.null(bad)])
    }

    static func head(_ seq: UInt64) -> RecordHead {
        Wire.decode(RecordHead.self, ["seq": seq, "hash": String(repeating: "ab", count: 32), "time_ns": 1])
    }

    /// A check that failed to answer is said over the older answer its state still holds.
    @Test func aFailedRecheckIsNotShownAsIntact() {
        let error = SiloError.decodingFailed("log_damaged")
        let state = LoadState(answer: .failed(error, kept: Self.verify(ok: true, lines: 12)))
        #expect(RecordVerifyStatus.of(state, head: Self.head(12)) == .unreadable(text: error.userMessage, help: RecordVerifyStatus.unreadableHelp))
    }

    /// A check that gave no answer says the engine's message under the row and keeps its
    /// tooltip to six words, however long that message is.
    @Test func aCheckWithoutAnAnswerKeepsItsTooltipShort() {
        let long = String(repeating: "the engine said something long ", count: 8)
        let unsupported = LoadState<RecordVerify>(answer: .unsupported(reason: long))
        let failed = LoadState<RecordVerify>(answer: .failed(SiloError.decodingFailed(long), kept: nil))
        for state in [unsupported, failed] {
            switch RecordVerifyStatus.of(state, head: nil) {
            case .unsupported(let text, let help)?, .unreadable(let text, let help)?:
                #expect(text.count > help.count, "the full message stays on the line")
                #expect(help.split(separator: " ").count <= 6, "\(help)")
            default:
                Issue.record("no status for \(state)")
            }
        }
    }

    @Test func theHeadIsNamedOnlyWhenTheCheckEndedAtIt() {
        let intact = LoadState(value: Self.verify(ok: true, lines: 12))
        guard case .intact(let text, let help)? = RecordVerifyStatus.of(intact, head: Self.head(12)) else {
            Issue.record("not intact")
            return
        }
        #expect(text == "Intact · 12 lines")
        #expect(help.contains("abababab"))
        guard case .intact(_, let other)? = RecordVerifyStatus.of(intact, head: Self.head(13)) else {
            Issue.record("not intact")
            return
        }
        #expect(!other.contains("abab"), "a head read apart from the check is not its head")
        for status in [RecordVerifyStatus.of(intact, head: Self.head(12)), RecordVerifyStatus.of(intact, head: nil)] {
            if case .intact(_, let help)? = status { #expect(help.split(separator: " ").count <= 6, "\(help)") }
        }
    }

    @Test func aFailedCheckIsWordedOneWay() {
        let atSeven = LoadState(value: Self.verify(ok: false, lines: 12, bad: 7))
        #expect(RecordVerifyStatus.of(atSeven, head: nil) == .failed(text: "Failed at seq 7", help: "Chain of hashes broken"))
        #expect(RecordVerifyStatus.of(nil, head: nil) == nil)
        var loading = LoadState<RecordVerify>()
        _ = loading.ask(full: false) { ReadNumber(value: 1) }
        #expect(RecordVerifyStatus.of(loading, head: nil) == nil)
    }

    // MARK: Record rows

    static func recordLine(_ seq: UInt64, timeNs: Int64 = 1_764_000_000_123_000_000, text: String = "a") -> RecordLine {
        Wire.recordLine(
            seq: seq, history: Wire.historyHex(1), eventSeq: seq, computer: 1, timeNs: timeNs, kind: "host_reached",
            fields: ["host": "\(text).example.com"])
    }

    static func key(_ lines: [RecordLine], search: String = "", pill: RecordPill = .all, version: UInt64 = 1) -> RecorderKey {
        RecorderKey(
            count: lines.count, firstSeq: lines.first?.seq, lastSeq: lines.last?.seq, shown: lines.count,
            versions: [version], epoch: 1, window: .live,
            pill: pill, search: search)
    }

    /// The clock is cut from the nanoseconds in whole numbers, as the record writes the time.
    @Test func theClockKeepsEveryMillisecond() {
        for (ns, ms) in [
            (Int64(1_764_000_000_123_000_000), ".123"), (1_764_000_000_999_999_999, ".999"), (1_764_000_000_000_000_000, ".000"),
            (1_764_000_000_290_000_000, ".290"), (1_764_000_000_001_000_000, ".001"),
        ] {
            let text = RecorderModel.clock(ns: ns)
            #expect(text.hasSuffix(ms), "\(ns) gave \(text)")
            #expect(text.count == 12)
        }
    }

    /// A line read again with other content at the same number changes the key through the
    /// record's version, not through the lines.
    @Test func theKeyFollowsTheRecordsVersion() {
        let lines = [Self.recordLine(1), Self.recordLine(2, text: "b")]
        #expect(Self.key(lines, version: 1) != Self.key(lines, version: 2))
        #expect(Self.key(lines, version: 3) == Self.key(lines, version: 3))
    }

    /// Texts that differ only in how an accent is written are equal as `String`s but are other
    /// bytes, and a row of one is never reused for the other.
    @Test func rowsAreReusedOnlyForTheSameBytes() async throws {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        #expect(composed == decomposed, "Swift's String equality is canonical")
        #expect(!RecorderModel.sameBytes(composed, decomposed))
        #expect(RecorderModel.sameBytes(composed, "caf\u{E9}"))

        let first = [Self.recordLine(1, text: composed)]
        let second = [Self.recordLine(1, text: decomposed), Self.recordLine(2)]
        try #require(!RecorderModel.sameBytes(first[0].raw, second[0].raw), "the line was read again with other bytes")
        let one = try #require(await RecorderModel.build(lines: first, key: Self.key(first), version: 1))
        let two = try #require(await RecorderModel.build(lines: second, key: Self.key(second, version: 2), version: 2, reusing: one.built))
        #expect(RecorderModel.sameBytes(two.rows[0].line.raw, second[0].raw), "the row shows the bytes read last")
        #expect(!RecorderModel.isAppend(old: one.rows, new: two.rows), "a row with other bytes is not an append")
    }

    /// A build keeps the rows of lines that did not change and works out the rest again.
    @Test func aBuildReusesRowsOfUnchangedLines() async throws {
        let first = [Self.recordLine(1), Self.recordLine(2, text: "b")]
        let one = try #require(await RecorderModel.build(lines: first, key: Self.key(first), version: 1))
        #expect(one.built.count == 2)

        let more = first + [Self.recordLine(3, text: "c")]
        let two = try #require(await RecorderModel.build(lines: more, key: Self.key(more), version: 2, reusing: one.built))
        #expect(two.rows.map(\.summary) == more.map(WorkspaceRecordText.summary))
        #expect(RecorderModel.isAppend(old: one.rows, new: two.rows))

        let changed = [Self.recordLine(1), Self.recordLine(2, text: "z"), Self.recordLine(3, text: "c")]
        let three = try #require(await RecorderModel.build(lines: changed, key: Self.key(changed), version: 3, reusing: two.built))
        #expect(three.rows[1].summary == WorkspaceRecordText.summary(changed[1]), "a changed line is worked out again")
        #expect(!RecorderModel.isAppend(old: Array(two.rows.prefix(2)), new: three.rows), "a changed row is not an append")

        // Lines a search hides keep their rows for the next build.
        let searched = try #require(await RecorderModel.build(lines: changed, key: Self.key(changed, search: "z.example"), version: 4, reusing: three.built))
        #expect(searched.rows.count == 1)
        #expect(searched.built.count == 3)
    }

    @Test func onlyRowsAddedAtTheEndAreAnAppend() async throws {
        let lines = (1...4).map { Self.recordLine($0, text: "h\($0)") }
        let all = try #require(await RecorderModel.build(lines: lines, key: Self.key(lines), version: 1)).rows
        #expect(RecorderModel.isAppend(old: Array(all.prefix(2)), new: all))
        #expect(!RecorderModel.isAppend(old: [all[0], all[2]], new: all), "a row in the middle moved")
        #expect(!RecorderModel.isAppend(old: [], new: all))
        #expect(!RecorderModel.isAppend(old: all, new: all))
    }

    /// Under Increase Contrast the edge of the receipt's region on the spine stands out from its
    /// wash at 3.5:1 or more, on either surface, in both schemes, held or not.
    @Test func theSpineRegionsEdgeHoldsUnderIncreaseContrast() {
        func over(_ top: Swatch, _ base: [Double]) -> [Double] {
            [top.red, top.green, top.blue].enumerated().map { $1 * top.alpha + base[$0] * (1 - top.alpha) }
        }
        func luminance(_ c: [Double]) -> Double {
            let l = c.map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * l[0] + 0.7152 * l[1] + 0.0722 * l[2]
        }
        func ratio(_ a: [Double], _ b: [Double]) -> Double {
            let (hi, lo) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
            return (hi + 0.05) / (lo + 0.05)
        }
        for scheme in [ColorScheme.light, .dark] {
            let palette = Palette(scheme: scheme, highContrast: true)
            for surface in [palette.swatch(.canvas), palette.swatch(.plane)] {
                for (body, held) in [(false, false), (true, false), (true, true)] {
                    let colors = SpineRegionColors(palette: palette, body: body, isHeld: held)
                    let wash = colors.fills.reduce([surface.red, surface.green, surface.blue]) { over($1, $0) }
                    let value = ratio(over(colors.edge, wash), wash)
                    #expect(value >= 3.5, "\(scheme) \(surface.hex) body \(body) held \(held): \(value)")
                }
            }
        }
    }

    /// The inspector is as wide as its widest line, wherever that line is.
    @Test func theInspectorIsAsWideAsItsWidestLine() {
        let lines = ["{", "  \"text\": \"" + String(repeating: "x", count: 200) + "\"", "}"]
        #expect(WorkspaceRecordText.width(of: lines, advance: 7) >= 7 * 212)
        #expect(WorkspaceRecordText.width(of: ["中文"], advance: 7) >= 28)
    }

    /// A record cut to its bounds that holds no line read, as when one line past 64 MiB took
    /// the place of all, still says lines may be missing, in every lens.
    @Test func aRecordCutToNoLineStillSaysItIsCut() {
        var log = RecordLog()
        log.merge([RecordLogBoundsTests.line(1, bytes: RecordLog.byteCapacity + 1)])
        #expect(log.isTruncated && log.lines.isEmpty)
        #expect(WorkspaceScoping.isCut(own: log, window: .live, ancestors: []))
        #expect(WorkspaceScoping.isCut(own: log, window: .seq(after: 5, through: 9), ancestors: []))
        // Not while the window is not known.
        #expect(!WorkspaceScoping.isCut(own: log, window: .unresolved, ancestors: []))
        // Nor for a record that holds every line.
        #expect(!WorkspaceScoping.isCut(own: RecordLog(), window: .live, ancestors: []))
        // A computer on the way whose record holds no line read.
        let segment = ReceiptCut.Segment(computer: 2, afterSeq: 3, throughSeq: 8)
        #expect(WorkspaceScoping.isCut(own: RecordLog(), window: .seq(after: nil, through: 4), ancestors: [(segment, log)]))
        // Only unreadable lines left after the cut: still cut.
        var unreadable = RecordLog()
        unreadable.merge(entries: [.line(RecordLogBoundsTests.line(1, bytes: RecordLog.byteCapacity - 10)),
                                   .unreadable(RecordLogBoundsTests.unreadable(2))])
        unreadable.merge(entries: [.unreadable(RecordLogBoundsTests.unreadable(3))])
        #expect(unreadable.isTruncated && unreadable.lines.isEmpty && !unreadable.unreadable.isEmpty)
        #expect(WorkspaceScoping.isCut(own: unreadable, window: .live, ancestors: []))
    }
}
