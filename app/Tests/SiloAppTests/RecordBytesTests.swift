import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

/// How the app tells whether a record read changed what it holds: by the bytes of the lines read,
/// never by the whole log, and never by `String ==`.
@Suite struct RecordBytesTests {
    static func line(_ seq: UInt64, _ text: String) -> RecordLine {
        let raw = "{\"v\":1,\"seq\":\(seq),\"prev\":\"\(String(repeating: "0", count: 64))\",\"time\":\"2026-12-01T00:00:0\(seq % 10).000000000Z\",\"computer\":\"c1\",\"source\":{\"outside\":\"probe\"},\"is\":\"report\",\"kind\":\"report\",\"text\":\"\(text)\"}"
        return try! RecordLine.decode(line: raw)
    }

    @Test func aReadOfTheSameBytesChangesNothing() {
        var log = RecordLog(lines: (1...5).map { Self.line($0, "line \($0)") })
        var changed: Bool
        changed = log.merge([Self.line(5, "line 5")])
        #expect(!changed, "the last line read again, byte for byte")
        changed = log.merge([])
        #expect(!changed)
        #expect(log.lines.count == 5)
    }

    @Test func aNewLineOrOtherBytesAreAChange() {
        var log = RecordLog(lines: (1...5).map { Self.line($0, "line \($0)") })
        var changed: Bool
        changed = log.merge([Self.line(5, "line 5"), Self.line(6, "line 6")])
        #expect(changed)
        changed = log.merge([Self.line(6, "other")])
        #expect(changed)
        #expect(log.lines.last?.raw.contains("other") == true)
        // The same text written another way: `String ==` takes it as equal, the bytes differ.
        var accents = RecordLog(lines: [Self.line(1, "caf\u{E9}")])
        changed = accents.merge([Self.line(1, "cafe\u{301}")])
        #expect(changed)
        #expect(accents.lines[0].raw.utf8.elementsEqual(Self.line(1, "cafe\u{301}").raw.utf8))
    }

    @Test func aLogFullAndReadAgainIsAChangeOnlyWhenALineCame() {
        var log = RecordLog(lines: (1...UInt64(RecordLog.capacity)).map { Self.line($0, "x") })
        var changed: Bool
        changed = log.merge([Self.line(UInt64(RecordLog.capacity), "x")])
        #expect(!changed)
        #expect(!log.isTruncated)
        changed = log.merge([Self.line(UInt64(RecordLog.capacity) + 1, "x")])
        #expect(changed)
        #expect(log.isTruncated && log.lines.count == RecordLog.capacity)
    }

    @Test func textsAreComparedByTheirBytes() {
        let long = String(repeating: "abc", count: 20_000)
        let copy = String(decoding: Array(long.utf8), as: UTF8.self)
        #expect(RecordLog.sameBytes(long, long), "one storage")
        #expect(RecordLog.sameBytes(long, copy), "two storages, the same bytes")
        #expect(!RecordLog.sameBytes(long, long + "d"))
        #expect(!RecordLog.sameBytes(long, String(long.dropLast()) + "d"))
        #expect(RecordLog.sameBytes("", ""))
        #expect(RecordLog.sameBytes("short", "short"))
        #expect(!RecordLog.sameBytes("caf\u{E9}", "cafe\u{301}"))
        // Text bridged from Foundation may hold no contiguous UTF-8.
        let bridged = NSString(string: "caf\u{E9} " + long) as String
        #expect(RecordLog.sameBytes(bridged, "caf\u{E9} " + long))
        #expect(!RecordLog.sameBytes(bridged, "cafe\u{301} " + long))
    }

    /// A log read again holds the lines it held: the comparison with the log before is the same
    /// as before, byte for byte.
    @Test func wholeLogsCompareByTheirLinesBytes() {
        let held = RecordLog(lines: (1...50).map { Self.line($0, "line \($0)") })
        var again = held
        again.merge([Self.line(50, "line 50")])
        #expect(again.sameBytes(as: held))
        var changed = held
        changed.merge([Self.line(10, "caf\u{E9}")])
        #expect(!changed.sameBytes(as: held))
        #expect(!held.sameBytes(as: nil))
    }
}
