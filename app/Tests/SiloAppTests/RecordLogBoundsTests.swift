import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

/// What the app holds of one computer's record stays within both bounds, lines and bytes, and
/// keeps every line it cannot read in its place.
@Suite struct RecordLogBoundsTests {
    /// A line of about `bytes` bytes as stored.
    static func line(_ seq: UInt64, bytes: Int = 0, text: String = "x") -> RecordLine {
        let head = "{\"v\":1,\"seq\":\(seq),\"prev\":\"\(String(repeating: "0", count: 64))\",\"time\":\"2026-12-01T00:00:00.000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"report\",\"text\":\""
        let pad = max(bytes - head.utf8.count - text.utf8.count - 2, 0)
        return try! RecordLine.decode(line: head + text + String(repeating: "a", count: pad) + "\"}")
    }

    static func unreadable(_ seq: UInt64?, after: UInt64? = nil, ordinal: Int = 0, text: String = "{\"v\":9}") -> UnreadableRecordLine {
        UnreadableRecordLine(seq: seq, after: after, ordinal: ordinal, raw: text, reason: "RecordLine: no prev")
    }

    @Test func largeLinesStopAtTheByteBoundAndMarkTheLogCut() {
        let mib = 1024 * 1024
        var log = RecordLog()
        // Each line is 5 MiB: the 13th goes past 64 MiB, so the oldest goes.
        for seq in 1...12 { log.merge([Self.line(UInt64(seq), bytes: 5 * mib)]) }
        #expect(!log.isTruncated)
        #expect(log.byteCount == 12 * 5 * mib)
        log.merge([Self.line(13, bytes: 5 * mib)])
        #expect(log.isTruncated, "a log past 64 MiB is not marked cut")
        #expect(log.byteCount <= RecordLog.byteCapacity)
        #expect(log.lines.map(\.seq) == Array(2...13))
        #expect(log.lastSeq == 13)
        // One line larger than the bound is not held, and the read still goes on past it.
        log.merge([Self.line(14, bytes: RecordLog.byteCapacity + 1)])
        #expect(log.lines.isEmpty && log.byteCount == 0 && log.isTruncated)
        #expect(log.lastSeq == 14)
    }

    @Test func anUnreadableLineIsHeldInItsPlaceAndNeverAsALine() {
        let entries = RecordLine.decodeEntries(Data([
            Self.line(1).raw, #"{"v":1,"seq":2,"time":"not a time"}"#, "{\"seq\":", Self.line(3).raw,
            "\u{1B}[2Jnot json", Self.line(4).raw,
        ].joined(separator: "\n").utf8) + Data([0x0A, 0xFF, 0xFE, 0x0A]) + Data(Self.line(5).raw.utf8), after: nil)
        let log = RecordLog(entries: entries)
        #expect(log.lines.map(\.seq) == [1, 3, 4, 5], "the lines around an unreadable one are not all kept")
        #expect(log.unreadable.map(\.seq) == [2, nil, nil, nil])
        #expect(log.unreadable.map(\.position) == [
            RecordPosition(seq: 2, sub: 0), RecordPosition(seq: 2, sub: 1),
            RecordPosition(seq: 3, sub: 1), RecordPosition(seq: 4, sub: 1),
        ])
        #expect(log.mayLackLines)
        let order: [String] = log.entries.map {
            switch $0 {
            case .line(let l): "\(l.seq)"
            case .unreadable(let u): "?\(u.seq.map(String.init) ?? "")"
            }
        }
        #expect(order == ["1", "?2", "?", "3", "?", "4", "?", "5"])
        // Its bytes show as escapes, never as what they would do on screen.
        #expect(log.unreadable[2].escapedPrefix(maxCharacters: 100).text == #"\u{1b}[2Jnot json"#)
        #expect(log.unreadable[3].raw == "\u{FFFD}\u{FFFD}")
        // Two bytes that are not UTF-8 are held as two U+FFFD, six bytes: counted as six.
        #expect(log.unreadable[3].byteCount == 6)
        // It is shown as its own kind: never a fact, a report or a gap.
        for u in log.unreadable {
            let shown = PresentedUnreadableLine(u, scope: .computer(1))
            #expect(shown.kind == .unreadable)
            #expect(!shown.visual.isVerifiedFact)
            #expect(shown.visual.badgeText == "UNREADABLE LINE")
        }
        #expect(log.byteCount == entries.reduce(0) { $0 + $1.byteCount })
    }

    /// Bytes that are not UTF-8 grow to the three bytes of U+FFFD each when held: the bound
    /// counts what is held, so a megabyte of them cannot hold three.
    @Test func bytesThatAreNotUTF8CountAsTheyAreHeld() {
        let bad = Data(repeating: 0xFF, count: 1_000)
        let entries = RecordLine.decodeEntries(bad)
        guard case .unreadable(let u)? = entries.first, entries.count == 1 else {
            Issue.record("not one unreadable line")
            return
        }
        #expect(u.raw.utf8.count == 3_000)
        #expect(u.byteCount == 3_000)
        // Shown as the bytes they are, and the bytes left out counted as stored: 1,000, not 3,000.
        #expect(u.shownText.hasPrefix(#"\xff\xff"#))
        let shownBytes = UnreadableRecordLine.shownCharacters / 4
        #expect(u.shownText.hasSuffix("… (\((1_000 - shownBytes).formatted()) more bytes)"))
        #expect(RecordLog(entries: entries).byteCount == 3_000)
    }

    /// Every character `engine/src/io/printable.zig` does not show as itself is escaped.
    @Test func invisibleAndTurningCharactersAreEscaped() {
        let cases: [(String, String)] = [
            ("a\u{2028}b", #"a\u{2028}b"#), ("a\u{2029}b", #"a\u{2029}b"#), ("a\u{61C}b", #"a\u{61c}b"#),
            ("a\u{AD}b", #"a\u{ad}b"#), ("a\u{2060}b", #"a\u{2060}b"#), ("a\u{E0041}b", #"a\u{e0041}b"#),
            ("a\u{FE0F}b", #"a\u{fe0f}b"#), ("a\u{202E}b", #"a\u{202e}b"#), ("a\u{7F}\u{85}b", #"a\u{7f}\u{85}b"#),
            ("tab\there\\", #"tab\there\\"#), ("café ✓", "café ✓"),
        ]
        for (raw, shown) in cases {
            let u = Self.unreadable(1, text: raw)
            #expect(u.escapedPrefix(maxCharacters: 100).text == shown, "\(shown)")
        }
    }

    /// A large line shows only its start, worked out once, and says how much is left out.
    @Test func aLargeUnreadableLineShowsItsStart() {
        let u = Self.unreadable(1, text: String(repeating: "x", count: 1_048_576))
        let shown = PresentedUnreadableLine(u, scope: .computer(1))
        #expect(shown.text.count < UnreadableRecordLine.shownCharacters + 40)
        #expect(shown.text.hasSuffix("… (\((1_048_576 - UnreadableRecordLine.shownCharacters).formatted()) more bytes)"))
        #expect(shown.spokenText.count < UnreadableRecordLine.spokenCharacters + 40)
        // An escape is never cut in half.
        let escapes = Self.unreadable(1, text: String(repeating: "\u{1}", count: 100))
        #expect(escapes.escapedPrefix(maxCharacters: 13).text == #"\u{1}\u{1}"#)
    }

    @Test func anUnreadableLineReadAgainReplacesItself() {
        var log = RecordLog(entries: [.line(Self.line(1)), .unreadable(Self.unreadable(nil, after: 1))])
        // The read goes on after line 1, and hands the line with no number out again.
        let changed = log.merge(entries: [.unreadable(Self.unreadable(nil, after: 1)), .line(Self.line(2))])
        #expect(changed)
        #expect(log.unreadable.count == 1)
        #expect(log.lines.map(\.seq) == [1, 2])
        let again = log.merge(entries: [.unreadable(Self.unreadable(nil, after: 1))])
        #expect(!again, "the same line read again is taken as a change")
    }

    @Test func anUnreadableLineIsInTheWindowsThatMayHoldIt() {
        let log = RecordLog(entries: [
            .line(Self.line(1)), .unreadable(Self.unreadable(nil, after: 1)), .line(Self.line(2)),
            .unreadable(Self.unreadable(3)), .line(Self.line(4)),
        ])
        #expect(log.unreadable(after: nil, through: nil).count == 2)
        #expect(log.unreadable(after: 1, through: 2).map(\.seq) == [nil])
        #expect(log.unreadable(after: 2, through: 4).map(\.seq) == [3])
        #expect(log.unreadable(after: 3, through: 4).isEmpty)
        #expect(log.unreadable(after: nil, through: 1).isEmpty)
    }

    /// Random reads against a plain model of the log, checked after every step: both bounds
    /// hold, the bytes counted are those held, the newest lines are those kept, and a log that
    /// left a line out says so.
    @Test func everyReadKeepsBothBounds() {
        var rng = SplitMix64(seed: 0x5110_2012)
        var log = RecordLog()
        var model: [RecordPosition: (bytes: Int, raw: String)] = [:]
        var modelCut = false
        var next: UInt64 = 1
        let mib = 1024 * 1024
        for step in 0..<120 {
            var batch: [RecordEntry] = []
            for _ in 0..<Int(rng.next() % 40) {
                let roll = rng.next() % 100
                let seq: UInt64 = roll < 15 && next > 1 ? 1 + rng.next() % (next - 1) : { defer { next += 1 }; return next }()
                if roll % 11 == 0 {
                    let named = rng.next() % 2 == 0
                    batch.append(.unreadable(Self.unreadable(
                        named ? seq : nil, after: named ? nil : seq, text: "{\"bad\":\(rng.next() % 1000)}")))
                } else {
                    let big = rng.next() % 50 == 0
                    batch.append(.line(Self.line(seq, bytes: big ? Int(rng.next() % 12 + 1) * mib : 300, text: "s\(step)")))
                }
            }
            log.merge(entries: batch)
            for entry in batch {
                let raw: String
                switch entry {
                case .line(let l): raw = l.raw
                case .unreadable(let u): raw = u.raw
                }
                model[entry.position] = (entry.byteCount, raw)
            }
            var kept = model.keys.sorted()
            var bytes = kept.reduce(0) { $0 + model[$1]!.bytes }
            while kept.count > RecordLog.capacity || bytes > RecordLog.byteCapacity {
                bytes -= model.removeValue(forKey: kept.removeFirst())!.bytes
                modelCut = true
            }
            let held = log.entries
            #expect(held.count <= RecordLog.capacity, "step \(step)")
            #expect(log.byteCount <= RecordLog.byteCapacity, "step \(step)")
            #expect(log.byteCount == held.reduce(0) { $0 + $1.byteCount }, "step \(step)")
            #expect(held.map(\.position) == kept, "step \(step)")
            #expect(log.byteCount == bytes, "step \(step)")
            #expect(log.isTruncated == modelCut, "step \(step)")
            #expect(log.lines.allSatisfy { EpistemicClassifier.classify(recordLine: $0) != .unreadable })
        }
    }
}
