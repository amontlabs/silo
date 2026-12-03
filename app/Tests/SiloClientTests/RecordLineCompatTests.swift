import Foundation
import Testing

@testable import SiloClient

/// Runs `body` on a thread with the 512 KB stack of Swift's tasks and Dispatch's queues, and
/// returns what it returned. A stack overflow there stops the test process.
func onSmallStack<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T? {
    let found = Found<T>()
    let done = DispatchSemaphore(value: 0)
    let thread = Thread {
        found.set(body())
        done.signal()
    }
    thread.stackSize = 512 << 10
    thread.start()
    done.wait()
    return found.get()
}

@Suite struct RecordLineCompatTests {
    /// The four lines of `engine/test/fixtures/record-v1/000001.silorec`, the frozen segment of
    /// the first version, as `engine/test/record_version_test.zig` holds it.
    static let frozenV1 = """
    {"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2025-11-28T00:00:00.000000000Z","computer":"c1","source":{"engine_event":4},"is":"fact","kind":"computer_added","name":"main","role":"main"}
    {"v":1,"seq":2,"prev":"84b22e001ce7dce3a35566b05634a97aa2ffaafe02529fe76ab21a8ebe3db9ef","time":"2025-11-28T00:00:01.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"network","host":"pypi.org"}
    {"v":1,"seq":3,"prev":"8ce7bb2e91aa7180245052fa7bf0dffd1f0826b1ad69ff391d74ebd9fdb35176","time":"2025-11-28T00:00:02.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"Fixed the tests."}
    {"v":1,"seq":4,"prev":"a2d760ce5cda246360a397c46e60827e046a4fd2e46ee34d8a2935bad83ce8fa","time":"2025-11-28T00:00:03.000000000Z","computer":"c1","source":{"engine_event":9},"is":"fact","kind":"computer_checkpoint","label":"one"}
    """

    static let zeros = String(repeating: "0", count: 64)
    static let history = "0000000000000000000000000000abcd"

    static func line(scope: String = "c2", source: String, is isText: String = "fact", kind: String, fields: String = "") -> String {
        #"{"v":1,"seq":1,"prev":"\#(zeros)","time":"2026-11-28T10:00:00.000000000Z","computer":"\#(scope)","source":\#(source),"is":"\#(isText)","kind":"\#(kind)"\#(fields)}"#
    }

    /// Records keep their own version, 1, whatever the protocol's (`old-records-stay-readable`).
    @Test func recordsKeepTheirOwnVersion() {
        #expect(RecordLine.formatVersion == 1)
        #expect(SiloJSON.version == 3)
    }

    @Test func theFrozenFirstVersionStillReads() throws {
        let lines = try RecordLine.decodeLines(Data(Self.frozenV1.utf8))
        #expect(lines.map(\.seq) == [1, 2, 3, 4])
        #expect(lines[0].source == .engineEvent(seq: 4, history: nil))
        #expect(lines[0].kind == .event(.computerAdded))
        #expect(lines[0].fields == ["name": .string("main"), "role": .string("main")])
        #expect(lines[1].source == .outside("boundary") && lines[1].kind == .other("network"))
        // The agent's summary of itself: a kind this build no longer names, still a report.
        #expect(lines[2].is == .report && lines[2].kind == .other("agent_summary"))
        #expect(lines[3].source == .engineEvent(seq: 9, history: nil) && lines[3].label == "one")
        #expect(lines[3].timeNs == 1_764_288_003_000_000_000)
        // Its lines do not carry their events' fields: reading the event fails, the line does not.
        #expect(throws: SiloError.self) { try lines[0].engineEvent() }
        #expect(try lines[1].engineEvent() == nil)
    }

    @Test func aSourceIsExactlyOneOfItsForms() {
        for source in [
            #"{"engine_event":1,"history":"xyz"}"#,
            #"{"engine_event":1,"history":"0000000000000000000000000000ABCD"}"#,
            #"{"engine_event":1,"history":null}"#,
            #"{"engine_event":1,"history":"0000000000000000000000000000abcd","extra":1}"#,
            #"{"engine_event":1,"outside":"x"}"#,
            #"{"engine_event":-1}"#,
            #"{"outside":"x","history":"0000000000000000000000000000abcd"}"#,
            #"{}"#,
        ] {
            #expect(throws: SiloError.self, "\(source)") { try RecordLine.decode(line: Self.line(source: source, kind: "gap")) }
        }
    }

    /// A line of version 2: a source inside the computer, whose lines are reports and never
    /// facts, and are written in version 2 alone (`never-shown-as-a-fact`).
    @Test func aSourceInsideTheComputerReportsInVersionTwoAlone() throws {
        func versioned(_ v: Int, source: String, is isText: String) -> String {
            Self.line(source: source, is: isText, kind: "agent_note", fields: #","text":"done""#)
                .replacingOccurrences(of: #"{"v":1,"#, with: #"{"v":\#(v),"#)
        }
        let report = try RecordLine.decode(line: versioned(2, source: #"{"inside":"probe"}"#, is: "report"))
        #expect(report.v == 2 && report.source == .inside("probe") && report.is == .report)
        #expect(report.kind == .other("agent_note"))
        #expect(try report.engineEvent() == nil)
        for (v, source, isText) in [
            (2, #"{"inside":"probe"}"#, "fact"),
            (1, #"{"inside":"probe"}"#, "report"),
            (2, #"{"outside":"boundary"}"#, "fact"),
            (2, #"{"engine_event":3}"#, "fact"),
            (2, #"{"inside":"probe","outside":"x"}"#, "report"),
        ] {
            #expect(throws: SiloError.self, "v\(v) \(source) \(isText)") { try RecordLine.decode(line: versioned(v, source: source, is: isText)) }
        }
        #expect(throws: SiloError.self) { try RecordLine.decode(line: versioned(3, source: #"{"inside":"probe"}"#, is: "report")) }
    }

    @Test func onlyTheEngineNamesAnEngineEvent() throws {
        // A line from outside that names an engine event is not read as one.
        let outside = try RecordLine.decode(line: Self.line(source: #"{"outside":"probe"}"#, kind: "computer_state", fields: #","computer_id":2,"state":"running""#))
        #expect(outside.kind == .other("computer_state"))
        #expect(try outside.engineEvent() == nil)
        let fact = try RecordLine.decode(line: Self.line(source: #"{"engine_event":3,"history":"\#(Self.history)"}"#, kind: "computer_state", fields: #","computer_id":2,"state":"running""#))
        #expect(try fact.engineEvent() == .computerState(computer: 2, state: .running))
    }

    /// The recorder writes every engine event as a fact: a line that says an engine event is a
    /// report is refused, so no line read is both.
    @Test func anEngineEventIsAlwaysAFact() throws {
        let source = #"{"engine_event":3,"history":"\#(Self.history)"}"#
        #expect(throws: SiloError.decodingFailed("RecordLine: an engine event that is a report")) {
            try RecordLine.decode(line: Self.line(source: source, is: "report", kind: "computer_state", fields: #","computer_id":2,"state":"running""#))
        }
        #expect(throws: SiloError.self) {
            try RecordLine.decode(line: Self.line(source: #"{"engine_event":3}"#, is: "report", kind: "report"))
        }
        // From outside, a report stays a report.
        let report = try RecordLine.decode(line: Self.line(source: #"{"outside":"probe"}"#, is: "report", kind: "report"))
        #expect(report.is == .report && report.kind == .report)
    }

    /// A `computer_added` line of protocol v1 names a fork's checkpoint and never its parent
    /// computer (`engine/src/loop/server.zig`, `originOf`). The record still reads it as a fork;
    /// a live event with half a parent is still refused, and so is a record line naming the
    /// parent computer without its checkpoint, or naming it as null, which the engine never wrote.
    @Test func aFirstVersionForkNamesOnlyItsCheckpoint() throws {
        let source = #"{"engine_event":3,"history":"\#(Self.history)"}"#
        let base = #","computer_id":4,"name":"old","role":"fork","state":"setting_up","network_mode":"open","op":null"#
        let legacy = try RecordLine.decode(line: Self.line(source: source, kind: "computer_added", fields: base + #","parent_checkpoint":11"#))
        #expect(try legacy.engineEvent() == .computerAdded(.init(
            computer: 4, name: "old", state: .settingUp, networkMode: .open, parentComputer: nil, parentCheckpoint: 11, op: nil)))
        for parent in [#","parent_computer":1"#, #","parent_computer":1,"parent_checkpoint":null"#, #","parent_computer":null,"parent_checkpoint":11"#] {
            let line = try RecordLine.decode(line: Self.line(source: source, kind: "computer_added", fields: base + parent))
            #expect(throws: SiloError.self, "\(parent)") { try line.engineEvent() }
        }
        let live = #"{"seq":3,"ends_input":true,"event":{"kind":"computer_added","data":{"computer":4,"name":"old","state":"setting_up","network_mode":"open","parent_checkpoint":11,"op":null}}}"#
        #expect(throws: SiloError.self) { try FollowResult.decodeEvents(Data(#"{"v":3,"events":[\#(live)]}"#.utf8)) }
    }

    @Test func onlyAnEventsOwnKindFieldIsRenamedBack() throws {
        // `port_kind` on a line that is not `port_opening` is not taken for the event's kind.
        let started = try RecordLine.decode(line: Self.line(
            source: #"{"engine_event":3,"history":"\#(Self.history)"}"#, kind: "operation_started",
            fields: #","port_kind":"forward","op":1,"computer_id":2,"operation_kind":"stop","holds_computer":true"#))
        #expect(try started.engineEvent() == .operationStarted(.init(op: 1, computer: 2, kind: .stop, holdsComputer: true)))
        let opening = try RecordLine.decode(line: Self.line(
            source: #"{"engine_event":3,"history":"\#(Self.history)"}"#, kind: "port_opening",
            fields: #","operation_kind":"stop","id":7,"computer_id":2,"guest_port":1,"host_port":2,"port_kind":"oneshot_callback","state":"open""#))
        #expect(try opening.engineEvent() == .portOpening(PortRow(id: 7, computer: 2, guestPort: 1, hostPort: 2, kind: .oneshotCallback, state: .open)))
        // A line naming its kind only by the other's field does not decode as the event.
        let wrong = try RecordLine.decode(line: Self.line(
            source: #"{"engine_event":3,"history":"\#(Self.history)"}"#, kind: "operation_started",
            fields: #","op":1,"computer_id":2,"port_kind":"forward","holds_computer":true"#))
        #expect(throws: SiloError.self) { try wrong.engineEvent() }
    }

    /// `link_resolved`, `port_state`, `port_closed` and `operation_finished` name their computer
    /// in every scope. Older lines of a computer's record, written without it, take it from their
    /// scope; a line's own is never replaced.
    @Test func linkPortAndFinishedLinesNameTheirComputer() throws {
        let source = #"{"engine_event":3,"history":"\#(Self.history)"}"#
        let cases: [(kind: String, fields: String, event: (UInt64) -> SiloEvent)] = [
            ("link_resolved", #","link":5,"outcome":"approved""#, { .linkResolved(link: 5, outcome: .approved, computer: $0) }),
            ("port_state", #","port":6,"state":"open""#, { .portState(port: 6, state: .open, computer: $0) }),
            ("port_closed", #","port":6"#, { .portClosed(port: 6, computer: $0) }),
            ("operation_finished", #","op":4,"outcome":{"kind":"done"}"#, { .operationFinished(op: 4, outcome: .done, computer: $0) }),
        ]
        for c in cases {
            let named = c.fields + #","computer_id":2"#
            for (scope, fields) in [("c2", c.fields), ("c2", named), ("engine", named)] {
                let line = try RecordLine.decode(line: Self.line(scope: scope, source: source, kind: c.kind, fields: fields))
                #expect(try line.engineEvent() == c.event(2), "\(c.kind) in \(scope): \(fields)")
            }
            // A line that names another computer than its scope keeps the one it names.
            let other = try RecordLine.decode(line: Self.line(source: source, kind: c.kind, fields: c.fields + #","computer_id":3"#))
            #expect(try other.engineEvent() == c.event(3), "\(c.kind)")
        }
        // An operation about no computer names none, in the engine's own record.
        let none = try RecordLine.decode(line: Self.line(scope: "engine", source: source, kind: "operation_finished", fields: #","op":4,"outcome":{"kind":"done"},"computer_id":null"#))
        #expect(try none.engineEvent() == .operationFinished(op: 4, outcome: .done, computer: nil))
        // An older line of the engine's own record names no computer: a link's or a port's does
        // not read as its event.
        for c in cases.prefix(3) {
            let old = try RecordLine.decode(line: Self.line(scope: "engine", source: source, kind: c.kind, fields: c.fields))
            #expect(throws: SiloError.self, "\(c.kind)") { try old.engineEvent() }
        }
    }

    @Test func prevIsSixtyFourLowercaseHexDigits() {
        for prev in ["00", String(repeating: "A", count: 64), String(repeating: "g", count: 64), String(repeating: "0", count: 65)] {
            let text = Self.line(source: #"{"outside":"x"}"#, kind: "gap").replacingOccurrences(of: Self.zeros, with: prev)
            #expect(throws: SiloError.self, "\(prev)") { try RecordLine.decode(line: text) }
        }
    }

    @Test func deepNestingIsRefusedOnASmallStack() {
        let objects = String(repeating: #"{"a":"#, count: 500) + "1" + String(repeating: "}", count: 500)
        let arrays = String(repeating: "[", count: 500) + "1" + String(repeating: "]", count: 500)
        for deep in [objects, arrays] {
            let text = Self.line(source: #"{"outside":"x"}"#, kind: "gap", fields: #","deep":"# + deep)
            let error = onSmallStack { () -> SiloError? in
                do {
                    _ = try RecordLine.decode(line: text)
                    return nil
                } catch let error as SiloError {
                    return error
                } catch {
                    return nil
                }
            }
            #expect(error == Optional(Optional(SiloError.decodingFailed("JSON nesting too deep"))))
            #expect(throws: SiloError.decodingFailed("JSON nesting too deep")) { try SiloJSON.decode(EngineStatus.self, from: Data(deep.utf8)) }
        }
        // Brackets inside strings are text, not nesting.
        let text = Self.line(source: #"{"outside":"x"}"#, kind: "gap", fields: #","t":"\#(String(repeating: "[{", count: 200))\"]""#)
        #expect((try? RecordLine.decode(line: text)) != nil)
    }

    /// `JSONDecoder` reads bytes with 0s in them as UTF-16, whose brackets the depth check
    /// would not see: such bytes are refused before they are parsed.
    @Test func utf16IsRefusedBeforeItIsParsed() throws {
        let deep = String(repeating: "[", count: 300) + "1" + String(repeating: "]", count: 300)
        let text = #"{"a":"\#u{4122}","b":"# + deep + "}"
        let utf16 = try #require(text.data(using: .utf16LittleEndian))
        #expect(utf16.first == UInt8(ascii: "{") && utf16.contains(0x22) && utf16.contains(0))
        let error = onSmallStack { () -> SiloError? in
            do {
                _ = try RecordLine.decodeLines(utf16)
                return nil
            } catch let error as SiloError {
                return error
            } catch {
                return nil
            }
        }
        #expect(error == Optional(Optional(SiloError.decodingFailed("JSON is not UTF-8"))))
        let direct = onSmallStack { () -> Bool in
            (try? SiloJSON.decode(EngineStatus.self, from: utf16)) == nil
        }
        #expect(direct == true)
        for bytes in [Data([0xef, 0xbb, 0xbf]) + Data(#"{"v":1}"#.utf8), Data([0xff, 0xfe, 0x7b, 0x00])] {
            #expect(throws: SiloError.decodingFailed("JSON is not UTF-8")) { try SiloJSON.decode(EngineStatus.self, from: bytes) }
        }
    }

    @Test func aFailureNeverRepeatsWhatItRead() {
        let secretish = "sk-live-0123456789"
        let texts = [
            Self.line(source: #"{"outside":"x"}"#, kind: "gap").replacingOccurrences(of: #""v":1"#, with: #""v":"\#(secretish)""#),
            #"{"v":1,"\#(secretish)":["#,
        ]
        for text in texts {
            do {
                _ = try RecordLine.decode(line: text)
                Issue.record("read a broken line")
            } catch {
                #expect(!"\(error)".contains(secretish))
            }
        }
        do {
            _ = try SiloJSON.decode(SecretAcceptedDetails.self, from: Data(#"{"v":3,"\#(secretish)":{"x":[1,"#.utf8))
        } catch {
            #expect(!"\(error)".contains(secretish))
        }
        do {
            _ = try ExportOutput.decode(Data(#"{"v":3,"kind":"\#(secretish)","data":"p"}"#.utf8), wroteToPath: true)
        } catch {
            #expect(!"\(error)".contains(secretish))
        }
    }
}
