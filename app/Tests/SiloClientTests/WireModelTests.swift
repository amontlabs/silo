import Foundation
import Testing

@testable import SiloClient

/// The files of `Fixtures/` are the answers of a real `silo-engine` (history
/// `53fbea09739b7b597503424f062f8fc0`), taken through `libsilo_client` on a Mac with protocol
/// v1 and moved to the form of v3: `"v":3`, and a computer's `parent_computer` where its `role`
/// was. The record lines of `record_query.jsonl` stay as stored, of the record's version 1. Forms that
/// engine could not give there (its driver fails every effect a helper carries out) are written
/// below in the form `engine/src/io/json.zig` and `engine/src/recorder/recorder.zig` write.
func fixture(_ name: String) throws -> Data {
    let base = (name as NSString).deletingPathExtension
    let ext = (name as NSString).pathExtension
    guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "Fixtures") else {
        throw SiloError.decodingFailed("no fixture \(name)")
    }
    return try Data(contentsOf: url)
}

func json(_ text: String) -> Data { Data(text.utf8) }

@Suite struct ProjectionTests {
    /// Stop is offered of a computer that runs, is paused, or that the engine lost sight of: a
    /// stop is how one not observed comes back to a state the engine knows.
    @Test func stopIsOfferedOfAComputerNotObserved() {
        #expect(ComputerState.notObserved.canStop)
        let offered = Set(ComputerState.allCases.filter(\.canStop))
        #expect(offered == [.running, .paused, .notObserved])
    }

    @Test func aRealSnapshotDecodes() throws {
        let p = try SiloJSON.decode(SiloProjection.self, from: fixture("snapshot_after.json"))
        #expect(p.history == "53fbea09739b7b597503424f062f8fc0")
        #expect(p.seq == 13)
        #expect(p.secrets == [SecretRow(id: 1, name: "github", hosts: ["api.github.com"])])
        #expect(p.computers.isEmpty && p.attachments.isEmpty && p.links.isEmpty && p.ports.isEmpty && p.operations.isEmpty)
        #expect(p.historyId == HistoryId(hi: 0x53fb_ea09_739b_7b59, lo: 0x7503_424f_062f_8fc0))
        let empty = try SiloJSON.decode(SiloProjection.self, from: fixture("snapshot_empty.json"))
        #expect(empty.seq == 1)
    }

    @Test func everyRowOfAFullStateDecodes() throws {
        let p = try SiloJSON.decode(SiloProjection.self, from: json("""
        {"v":3,"history":"0000000000000000000000000000abcd","seq":40,
         "computers":[{"id":1,"name":"main","state":"running","network_mode":"limited",
           "last_checkpoint":3,"parent_computer":null,"parent_checkpoint":null,"op":7,"hosts":["api.github.com","pypi.org"]},
          {"id":2,"name":"try","state":"setting_up","network_mode":"closed",
           "last_checkpoint":null,"parent_computer":1,"parent_checkpoint":3,"op":null,"hosts":[]}],
         "secrets":[{"id":4,"name":"github","hosts":["api.github.com"]}],
         "attachments":[{"secret":4,"computer":1,"env_var":"GITHUB_TOKEN"}],
         "links":[{"id":5,"computer":1,"url":"https://github.com/login","callback_port":50946,"requested_awake_ns":1200}],
         "ports":[{"id":6,"computer":1,"guest_port":3000,"host_port":49152,"kind":"forward","state":"open"}],
         "operations":[{"id":7,"computer":1,"kind":"create_checkpoint"},{"id":8,"computer":null,"kind":"delete_secret"}]}
        """))
        #expect(p.computers[0].networkMode == .limited)
        #expect(p.computers[0].op == 7)
        #expect(p.computers[0].parentComputer == nil && p.computers[0].parentCheckpoint == nil)
        #expect(p.computers[1].state == .settingUp && p.computers[1].parentComputer == 1 && p.computers[1].parentCheckpoint == 3)
        #expect(p.attachments == [AttachmentRow(secret: 4, computer: 1, envVar: "GITHUB_TOKEN")])
        #expect(p.links[0].callbackPort == 50946)
        #expect(p.ports[0] == PortRow(id: 6, computer: 1, guestPort: 3000, hostPort: 49152, kind: .forward, state: .open))
        #expect(p.operations[1] == OperationRow(id: 8, computer: nil, kind: .deleteSecret))
    }

    @Test func largeIdsKeepEveryBit() throws {
        let p = try SiloJSON.decode(OperationRow.self, from: json(#"{"v":3,"id":18446744073709551615,"computer":9007199254740993,"kind":"fork"}"#))
        #expect(p.id == UInt64.max)
        #expect(p.computer == 9_007_199_254_740_993)
    }
}

@Suite struct HistoryIdTests {
    @Test func hiAndLoWriteAsTheProjectionsHistory() {
        #expect(HistoryId.hex(hi: 0x53fb_ea09_739b_7b59, lo: 0x7503_424f_062f_8fc0) == "53fbea09739b7b597503424f062f8fc0")
        #expect(HistoryId(hi: 0, lo: 0xabc).hex == "00000000000000000000000000000abc")
        #expect(HistoryId(hi: 1, lo: 0).hex == "00000000000000010000000000000000")
        #expect(HistoryId(hi: .max, lo: .max).hex == String(repeating: "f", count: 32))
    }

    @Test func randomHistoriesRoundTrip() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<1000 {
            let id = HistoryId(hi: rng.next(), lo: rng.next())
            #expect(id.hex.count == 32)
            #expect(HistoryId(hex: id.hex) == id)
        }
    }

    @Test func onlyThirtyTwoLowercaseHexDigitsRead() {
        #expect(HistoryId(hex: "53FBEA09739B7B597503424F062F8FC0") == nil)
        #expect(HistoryId(hex: "53fbea09739b7b597503424f062f8fc") == nil)
        #expect(HistoryId(hex: "53fbea09739b7b597503424f062f8fc00") == nil)
        #expect(HistoryId(hex: "+3fbea09739b7b597503424f062f8fc0") == nil)
        #expect(HistoryId(hex: "") == nil)
    }
}

@Suite struct EventTests {
    @Test func realEventsDecode() throws {
        var all: [EventRecord] = []
        for i in 1...6 {
            all += try FollowResult.decodeEvents(fixture("follow_events_\(i).json"))
        }
        #expect(all.map(\.seq) == [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 14, 15, 16, 17])
        #expect(all[0] == EventRecord(seq: 2, endsInput: false, event: .computerAdded(.init(
            computer: 1, name: "main", state: .settingUp, networkMode: .open, parentComputer: nil, parentCheckpoint: nil, op: nil))))
        #expect(all[1].event == .operationStarted(.init(op: 1, computer: 1, kind: .setup, holdsComputer: true)))
        #expect(all[2].event == .computerDropped(computer: 1))
        #expect(all[3].event == .operationFinished(op: 1, outcome: .failed(.driverFailed), computer: 1))
        #expect(all[4].event == .callRefused(Self.refused(1, 2, "unknown_computer")))
        if case .callRefused(let r) = all[4].event {
            #expect(r.session == 1 && r.number == 2 && r.code == .unknownComputer)
        }
        #expect(all[7].event == .secretAdded(secret: 1, name: "github"))
        #expect(all[8].event == .secretHost(secret: 1, host: "api.github.com"))
        #expect(all[11].event == .operationStarted(.init(op: 2, computer: nil, kind: .deleteSecret, holdsComputer: false)))
        #expect(all[12].event == .secretDeleted(secret: 1))
        #expect(all[13].event == .operationFinished(op: 2, outcome: .done, computer: nil))
        #expect(all.filter(\.endsInput).map(\.seq) == [3, 5, 6, 7, 8, 10, 11, 14, 15, 17])
    }

    /// One of each of the 22 cases, in the engine's form.
    static let everyEvent: [(String, SiloEvent)] = [
        (#"{"kind":"session_registered","data":{"session":3}}"#, .sessionRegistered(session: 3)),
        (#"{"kind":"session_evicted","data":{"session":3}}"#, .sessionEvicted(session: 3)),
        (#"{"kind":"call_refused","data":{"session":3,"number":9,"code":"port_busy"}}"#, .callRefused(refused(3, 9, "port_busy"))),
        (#"{"kind":"computer_added","data":{"computer":2,"name":"try","state":"setting_up","network_mode":"closed","parent_computer":1,"parent_checkpoint":4,"op":8}}"#,
         .computerAdded(.init(computer: 2, name: "try", state: .settingUp, networkMode: .closed, parentComputer: 1, parentCheckpoint: 4, op: 8))),
        (#"{"kind":"computer_state","data":{"computer":2,"state":"restoring"}}"#, .computerState(computer: 2, state: .restoring)),
        (#"{"kind":"computer_dropped","data":{"computer":2}}"#, .computerDropped(computer: 2)),
        (#"{"kind":"computer_checkpoint","data":{"computer":2,"checkpoint":5,"parent":null,"taken":true,"label":"before tests"}}"#,
         .computerCheckpoint(.init(computer: 2, checkpoint: 5, parent: nil, taken: true, label: "before tests"))),
        (#"{"kind":"network_mode","data":{"computer":2,"mode":"limited"}}"#, .networkMode(computer: 2, mode: .limited)),
        (#"{"kind":"host_allowed","data":{"computer":2,"host":"pypi.org"}}"#, .hostAllowed(computer: 2, host: "pypi.org")),
        (#"{"kind":"host_revoked","data":{"computer":2,"host":"pypi.org"}}"#, .hostRevoked(computer: 2, host: "pypi.org")),
        (#"{"kind":"secret_added","data":{"secret":1,"name":"github"}}"#, .secretAdded(secret: 1, name: "github")),
        (#"{"kind":"secret_host","data":{"secret":1,"host":"api.github.com"}}"#, .secretHost(secret: 1, host: "api.github.com")),
        (#"{"kind":"secret_attached","data":{"secret":1,"computer":2,"env_var":"GITHUB_TOKEN"}}"#, .secretAttached(AttachmentRow(secret: 1, computer: 2, envVar: "GITHUB_TOKEN"))),
        (#"{"kind":"secret_detached","data":{"secret":1,"computer":2}}"#, .secretDetached(secret: 1, computer: 2)),
        (#"{"kind":"secret_deleted","data":{"secret":1}}"#, .secretDeleted(secret: 1)),
        (#"{"kind":"link_requested","data":{"id":6,"computer":2,"url":"https://github.com/login/device","callback_port":null,"requested_awake_ns":42}}"#,
         .linkRequested(LinkRow(id: 6, computer: 2, url: "https://github.com/login/device", callbackPort: nil, requestedAwakeNs: 42))),
        (#"{"kind":"link_resolved","data":{"link":6,"outcome":"expired","computer":2}}"#, .linkResolved(link: 6, outcome: .expired, computer: 2)),
        (#"{"kind":"port_opening","data":{"id":7,"computer":2,"guest_port":8080,"host_port":0,"kind":"oneshot_callback","state":"opening"}}"#,
         .portOpening(PortRow(id: 7, computer: 2, guestPort: 8080, hostPort: 0, kind: .oneshotCallback, state: .opening))),
        (#"{"kind":"port_state","data":{"port":7,"state":"closing","computer":2}}"#, .portState(port: 7, state: .closing, computer: 2)),
        (#"{"kind":"port_closed","data":{"port":7,"computer":2}}"#, .portClosed(port: 7, computer: 2)),
        (#"{"kind":"operation_started","data":{"op":8,"computer":2,"kind":"restore_checkpoint","holds_computer":true}}"#,
         .operationStarted(.init(op: 8, computer: 2, kind: .restoreCheckpoint, holdsComputer: true))),
        (#"{"kind":"operation_finished","data":{"op":8,"outcome":{"kind":"failed","data":"disk_too_small"},"computer":2}}"#,
         .operationFinished(op: 8, outcome: .failed(.diskTooSmall), computer: 2)),
        (#"{"kind":"computer_epochs","data":{"computer":2,"helper_gen":3,"policy_epoch":5,"acked_epoch":4}}"#,
         .computerEpochs(computer: 2, helperGen: 3, policyEpoch: 5, ackedEpoch: 4)),
    ]

    static func refused(_ session: UInt64, _ number: UInt64, _ code: String) -> SiloEvent.CallRefused {
        // Made through the decoder, the type's only way in.
        let d = json(#"{"session":\#(session),"number":\#(number),"code":"\#(code)"}"#)
        guard let r = try? SiloJSON.decoder().decode(SiloEvent.CallRefused.self, from: d) else {
            preconditionFailure("the test's own JSON")
        }
        return r
    }

    @Test func everyEventCaseDecodes() throws {
        #expect(Self.everyEvent.count == SiloEventKind.allCases.count)
        #expect(Set(Self.everyEvent.map(\.1.kind)) == Set(SiloEventKind.allCases))
        for (text, expected) in Self.everyEvent {
            let event = try SiloJSON.decoder().decode(SiloEvent.self, from: json(text))
            #expect(event == expected, "\(text)")
        }
    }

    @Test func outcomesDecode() throws {
        let d = SiloJSON.decoder()
        #expect(try d.decode(OperationOutcome.self, from: json(#"{"kind":"done"}"#)) == .done)
        #expect(try d.decode(OperationOutcome.self, from: json(#"{"kind":"failed","data":"driver_failed"}"#)) == .failed(.driverFailed))
        for bad in [#"{"kind":"failed"}"#, #"{"kind":"failed","data":"handle_closed"}"#, #"{"kind":"failed","data":"nope"}"#, #"{"kind":"maybe"}"#, #"{}"#] {
            #expect(throws: DecodingError.self, "\(bad)") { try d.decode(OperationOutcome.self, from: json(bad)) }
        }
    }

    @Test func malformedEventsAreRefusedWithoutACrash() {
        let d = SiloJSON.decoder()
        let bad = [
            #"{"kind":"computer_teleported","data":{"computer":1}}"#,
            #"{"kind":"computer_state","data":{"computer":1,"state":"flying"}}"#,
            #"{"kind":"computer_state","data":{"computer":-1,"state":"running"}}"#,
            #"{"kind":"computer_state"}"#,
            #"{"data":{"computer":1}}"#,
            #"{"kind":"call_refused","data":{"session":1,"number":2,"code":"invalid_handle"}}"#,
            // A link's or a port's event that names no computer.
            #"{"kind":"link_resolved","data":{"link":6,"outcome":"expired"}}"#,
            #"{"kind":"port_state","data":{"port":7,"state":"closing"}}"#,
            #"{"kind":"port_closed","data":{"port":7}}"#,
            #"[1,2]"#, "", "{", "null",
        ]
        for text in bad {
            #expect(throws: (any Error).self, "\(text)") { try d.decode(SiloEvent.self, from: json(text)) }
        }
        #expect(throws: SiloError.self) { try FollowResult.decodeEvents(json(#"{"v":3,"events":[{"seq":1,"event":{"kind":"port_closed","data":{"port":1}}}]}"#)) }
        #expect(throws: SiloError.unsupportedVersion(1)) { try FollowResult.decodeEvents(json(#"{"v":1,"events":[]}"#)) }
    }

    /// A batch of events is never empty, and a result says where the state is only when it
    /// knows.
    @Test func aFollowResultHoldsOnlyWhatTheLibrarySaid() throws {
        #expect(EventBatch([]) == nil)
        let events = try FollowResult.decodeEvents(json(#"{"v":3,"events":[{"seq":4,"ends_input":false,"event":{"kind":"session_registered","data":{"session":1}}},{"seq":5,"ends_input":true,"event":{"kind":"session_evicted","data":{"session":1}}}]}"#))
        let batch = try #require(EventBatch(events))
        #expect(batch.records.last?.seq == 5)
        let at = FollowPosition(history: HistoryId(hi: 1, lo: 2), seq: 5)
        #expect(FollowResult.events(at: at, batch).position == at)
        #expect(FollowResult.resync(at: nil).position == nil)
    }
}

@Suite struct ReadModelTests {
    @Test func realReadsDecode() throws {
        let status = try SiloJSON.decode(EngineStatus.self, from: fixture("engine_status.json"))
        #expect(status == EngineStatus(version: 3, history: "53fbea09739b7b597503424f062f8fc0", eventSeq: 1, recorderAckedSeq: 1, recorderState: .running, computersCount: 0))
        #expect(try SiloJSON.rows(ComputerSummary.self, from: fixture("computers_list.json")).isEmpty)
        #expect(try SiloJSON.rows(CheckpointRow.self, from: fixture("checkpoints_list.json")).isEmpty)
        #expect(try SiloJSON.rows(LinkRow.self, from: fixture("links_list_pending.json")).isEmpty)
        #expect(try SiloJSON.rows(PortRow.self, from: fixture("ports_list.json")).isEmpty)
        #expect(try SiloJSON.rows(ReceiptSummary.self, from: fixture("receipts_list.json")).isEmpty)
        #expect(try SiloJSON.rows(SecretSummary.self, from: fixture("secrets_list.json"))
            == [SecretSummary(id: 1, name: "github", allowedHosts: ["api.github.com"], attachedComputers: [])])
        let head = try SiloJSON.decode(RecordHead.self, from: fixture("record_head.json"))
        #expect(head.seq == 4 && head.hash.count == 64 && head.timeNs == 1_796_069_523_815_942_000)
        #expect(try SiloJSON.decode(RecordVerify.self, from: fixture("record_verify.json")) == RecordVerify(ok: true, checkedLines: 4, firstBadSeq: nil))
    }

    /// `ok` is true exactly when no line is bad, as the engine writes it.
    @Test func aVerifyNamesABadLineExactlyWhenItFails() throws {
        let failed = try SiloJSON.decode(RecordVerify.self, from: json(#"{"v":3,"ok":false,"checked_lines":3,"first_bad_seq":4}"#))
        #expect(!failed.ok && failed.firstBadSeq == 4)
        for text in [
            #"{"v":3,"ok":true,"checked_lines":3,"first_bad_seq":4}"#,
            #"{"v":3,"ok":false,"checked_lines":3,"first_bad_seq":null}"#,
            #"{"v":3,"ok":false,"checked_lines":3}"#,
        ] {
            #expect(throws: SiloError.self, "\(text)") { try SiloJSON.decode(RecordVerify.self, from: json(text)) }
        }
    }

    /// A fork names both the computer and the checkpoint it came from, and a computer set up
    /// from nothing names neither: one without the other is refused.
    @Test func aParentIsBothFieldsOrNeither() throws {
        for (computer, checkpoint) in [("1", "null"), ("null", "4")] {
            let parent = #""parent_computer":\#(computer),"parent_checkpoint":\#(checkpoint)"#
            let row = #"{"v":3,"id":2,"name":"b","state":"stopped","network_mode":"closed","last_checkpoint":null,\#(parent),"op":null,"hosts":[]}"#
            #expect(throws: SiloError.self, "\(parent)") { try SiloJSON.decode(ComputerRow.self, from: json(row)) }
            let summary = #"{"v":3,"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"silo-b","last_checkpoint":null,\#(parent),"op":null}"#
            #expect(throws: SiloError.self, "\(parent)") { try SiloJSON.decode(ComputerSummary.self, from: json(summary)) }
            let added = #"{"seq":3,"ends_input":true,"event":{"kind":"computer_added","data":{"computer":2,"name":"b","state":"setting_up","network_mode":"open",\#(parent),"op":8}}}"#
            #expect(throws: SiloError.self, "\(parent)") { try FollowResult.decodeEvents(json(#"{"v":3,"events":[\#(added)]}"#)) }
        }
        let missing = #"{"v":3,"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"silo-b","last_checkpoint":null,"parent_computer":1,"op":null}"#
        #expect(throws: SiloError.self) { try SiloJSON.decode(ComputerSummary.self, from: json(missing)) }
    }

    @Test func everyOtherReadDecodes() throws {
        let computer = try SiloJSON.decode(ComputerSummary.self, from: json("""
        {"v":3,"id":1,"name":"main","state":"paused","network_mode":"open","ssh_alias":"silo-main",
         "last_checkpoint":4,"parent_computer":null,"parent_checkpoint":null,"op":null}
        """))
        #expect(computer.sshAlias == "silo-main" && computer.state == .paused && computer.lastCheckpoint == 4)
        #expect(computer.parentComputer == nil)
        let list = try SiloJSON.rows(ComputerSummary.self, from: json(#"{"v":3,"rows":[{"id":2,"name":"b","state":"stopped","network_mode":"closed","ssh_alias":"silo-b","last_checkpoint":null,"parent_computer":1,"parent_checkpoint":4,"op":9}]}"#))
        #expect(list.first?.op == 9 && list.first?.parentComputer == 1 && list.first?.parentCheckpoint == 4)

        let ssh = try SiloJSON.decode(SshInfo.self, from: json(#"{"v":3,"ssh_alias":"silo-main","user":"agent","config_installed":false,"ssh_command":"ssh silo-main"}"#))
        #expect(ssh == SshInfo(sshAlias: "silo-main", user: "agent", configInstalled: false, sshCommand: "ssh silo-main"))

        let hosts = try SiloJSON.decode(HostLists.self, from: json(#"{"v":3,"allowed":["pypi.org"],"seen":["pypi.org","evil.example"],"denied":["evil.example"]}"#))
        #expect(hosts.denied == ["evil.example"] && hosts.seen.count == 2)

        let secrets = try SiloJSON.rows(SecretSummary.self, from: json(#"{"v":3,"rows":[{"id":3,"name":"npm","allowed_hosts":["registry.npmjs.org"],"attached_computers":[1,2]}]}"#))
        #expect(secrets.first?.attachedComputers == [1, 2])

        let checkpoints = try SiloJSON.rows(CheckpointRow.self, from: json("""
        {"v":3,"rows":[{"id":1,"created_at_ns":10,"trigger":"asked","label":"before tests","parent":null},
         {"id":2,"created_at_ns":20,"trigger":"scheduled","label":null,"parent":1},
         {"id":3,"created_at_ns":30,"trigger":"before_restore","label":null,"parent":2},
         {"id":4,"created_at_ns":40,"trigger":"before_drop","label":null,"parent":3}]}
        """))
        #expect(checkpoints.map(\.trigger) == [.asked, .scheduled, .beforeRestore, .beforeDrop])
        #expect(checkpoints[0].label == "before tests" && checkpoints[1].parent == 1)

        let diffs = try SiloJSON.rows(DiffRow.self, from: json("""
        {"v":3,"rows":[{"path":"/home/agent/a.py","kind":"added","size_before":null,"size_after":12},
         {"path":"/home/agent/b.py","kind":"removed","size_before":7,"size_after":null},
         {"path":"/etc/hosts","kind":"changed","size_before":100,"size_after":120}]}
        """))
        #expect(diffs.map(\.kind) == [.added, .removed, .changed])
        #expect(diffs[0].sizeBefore == nil && diffs[0].sizeAfter == 12)

        let links = try SiloJSON.rows(LinkRow.self, from: json(#"{"v":3,"rows":[{"id":1,"computer":2,"url":"https://x.example/a","callback_port":8976,"requested_awake_ns":5}]}"#))
        #expect(links.first?.callbackPort == 8976)

        let ports = try SiloJSON.rows(PortRow.self, from: json(#"{"v":3,"rows":[{"id":1,"computer":2,"guest_port":8976,"host_port":50946,"kind":"oneshot_callback","state":"opening"}]}"#))
        #expect(ports.first?.kind == .oneshotCallback)

        let status = try SiloJSON.decode(EngineStatus.self, from: json(#"{"v":3,"version":1,"history":"0000000000000000000000000000abcd","event_seq":9,"recorder_acked_seq":7,"recorder_state":"behind","computers_count":2}"#))
        #expect(status.recorderState == .behind)

        let verify = try SiloJSON.decode(RecordVerify.self, from: json(#"{"v":3,"ok":false,"checked_lines":12,"first_bad_seq":7}"#))
        #expect(verify.firstBadSeq == 7 && !verify.ok)
    }

    @Test func receiptsDecodeAsTheFactsSiloSaw() throws {
        let list = try SiloJSON.rows(ReceiptSummary.self, from: json(#"{"v":3,"rows":[{"id":4,"computer":1,"from":null,"to":4,"started_ns":-5,"ended_ns":100,"title":"main #4"}]}"#))
        #expect(list == [ReceiptSummary(id: 4, computer: 1, from: nil, to: 4, startedNs: -5, endedNs: 100, title: "main #4")])

        let detail = try SiloJSON.decode(ReceiptDetail.self, from: json("""
        {"v":3,"summary":{"id":4,"computer":1,"from":3,"to":4,"started_ns":1,"ended_ns":2,"title":"main #3 to #4"},
         "facts":[{"kind":"model_call","text":"claude, 1200 tokens"},{"kind":"tool_call","text":"pytest"},
          {"kind":"file_change","text":"src/a.py"},{"kind":"host_reached","text":"pypi.org"},{"kind":"gap","text":"no record 10:01 to 10:02"}],
         "omitted_facts":7}
        """))
        #expect(detail.facts.map(\.kind) == ReceiptFactKind.allCases)
        // The facts left out are a count beside the facts, never a fact.
        #expect(detail.omittedFacts == 7)
        let none = try SiloJSON.decode(ReceiptDetail.self, from: json(#"{"v":3,"summary":{"id":4,"computer":1,"from":null,"to":null,"started_ns":1,"ended_ns":2,"title":""},"facts":[],"omitted_facts":0}"#))
        #expect(none.facts.isEmpty && none.omittedFacts == 0)
    }

    @Test func anExportIsItsTextOrWhereItWasWritten() throws {
        let markdown = "# main #4\n\n## Model calls\n"
        #expect(try ExportOutput.decode(json(markdown), wroteToPath: false) == .inlineText(markdown))
        // An export of JSON lines is text even though each line looks like an answer.
        let jsonl = #"{"v":1,"seq":1,"kind":"written","data":"x"}"# + "\n"
        #expect(try ExportOutput.decode(json(jsonl), wroteToPath: false) == .inlineText(jsonl))
        #expect(try ExportOutput.decode(json(#"{"v":3,"kind":"written","data":"/Users/me/receipt-4"}"#), wroteToPath: true) == .written(path: "/Users/me/receipt-4"))
        #expect(throws: SiloError.self) { try ExportOutput.decode(json(#"{"v":3,"kind":"text","data":"x"}"#), wroteToPath: true) }
        #expect(throws: SiloError.self) { try ExportOutput.decode(Data([0xff, 0xfe]), wroteToPath: false) }
    }

    @Test func secretDetailsDecodeWithoutAValue() throws {
        let add = try SiloJSON.decode(SecretAcceptedDetails.self, from: fixture("accepted_secrets_add.json"))
        #expect(add == SecretAcceptedDetails(op: nil, computer: nil, secret: 1, secretName: "github", allowedHosts: ["api.github.com"], placeholder: nil))
        let attach = try SiloJSON.decode(SecretAcceptedDetails.self, from: json(#"{"v":3,"op":7,"computer":2,"secret":3,"checkpoint":null,"link":null,"port":null,"host_port":null,"secret_name":null,"allowed_hosts":null,"placeholder":"silo-secret-3"}"#))
        #expect(attach.placeholder == "silo-secret-3" && attach.op == 7 && attach.secretName == nil)
    }

    @Test func malformedAnswersAreRefusedWithoutACrash() {
        // Protocol v1's and v2's answers, and a later version's, are not read.
        #expect(throws: SiloError.unsupportedVersion(1)) { try SiloJSON.decode(EngineStatus.self, from: json(#"{"v":1,"version":1,"history":"0000000000000000000000000000abcd","event_seq":9,"recorder_acked_seq":7,"recorder_state":"behind","computers_count":2}"#)) }
        #expect(throws: SiloError.unsupportedVersion(2)) { try SiloJSON.decode(EngineStatus.self, from: json(#"{"v":2}"#)) }
        #expect(throws: SiloError.unsupportedVersion(4)) { try SiloJSON.decode(EngineStatus.self, from: json(#"{"v":4}"#)) }
        #expect(throws: SiloError.unsupportedVersion(0)) { try SiloJSON.rows(PortRow.self, from: json(#"{"v":0,"rows":[]}"#)) }
        let bad = [
            "", "{", "[]", "null", #"{"rows":[]}"#, #"{"v":"1","rows":[]}"#, #"{"v":3}"#,
            #"{"v":3,"rows":[{"id":1}]}"#,
            #"{"v":3,"rows":[{"id":1,"computer":2,"guest_port":70000,"host_port":1,"kind":"forward","state":"open"}]}"#,
            #"{"v":3,"rows":[{"id":1,"computer":2,"guest_port":1,"host_port":1,"kind":"tunnel","state":"open"}]}"#,
            #"{"v":3,"rows":[{"id":-1,"computer":2,"guest_port":1,"host_port":1,"kind":"forward","state":"open"}]}"#,
        ]
        for text in bad {
            #expect(throws: SiloError.self, "\(text)") { try SiloJSON.rows(PortRow.self, from: json(text)) }
        }
        do {
            _ = try SiloJSON.rows(PortRow.self, from: json(#"{"v":3,"rows":[{"id":1}]}"#))
        } catch {
            if case .decodingFailed(let why) = error { #expect(why.contains("missing key")) }
        }
    }
}

@Suite struct RecordLineTests {
    @Test func realLinesDecode() throws {
        let lines = try RecordLine.decodeLines(fixture("record_query.jsonl"))
        #expect(lines.map(\.seq) == [1, 2, 3, 4])
        let first = lines[0]
        #expect(first.v == 1)
        #expect(first.prev == String(repeating: "0", count: 64))
        #expect(first.timeString == "2026-11-30T20:12:03.772407000Z")
        #expect(first.timeNs == 1_796_069_523_772_407_000)
        #expect(first.computer == .computer(1))
        #expect(first.source == .engineEvent(seq: 2, history: "53fbea09739b7b597503424f062f8fc0"))
        #expect(first.is == .fact)
        #expect(first.kind == .event(.computerAdded))
        #expect(first.computerId == 1)
        #expect(first.fields["name"] == .string("main"))
        #expect(first.fields["parent_checkpoint"] == .null)
        #expect(first.fields["v"] == nil && first.fields["kind"] == nil)
        // A line of a record written with protocol v1 names a role and no parent computer: the role
        // is left out, and no parent computer is read as none.
        #expect(try first.engineEvent() == .computerAdded(.init(computer: 1, name: "main", state: .settingUp, networkMode: .open, parentComputer: nil, parentCheckpoint: nil, op: nil)))
        #expect(lines[1].operationKind == .setup)
        #expect(try lines[1].engineEvent() == .operationStarted(.init(op: 1, computer: 1, kind: .setup, holdsComputer: true)))
        #expect(try lines[2].engineEvent() == .computerDropped(computer: 1))
        // A line of `operation_finished` does not hold its computer: the scope it is in names it.
        #expect(try lines[3].engineEvent() == .operationFinished(op: 1, outcome: .failed(.driverFailed), computer: 1))
        // The time, to the microsecond a Date holds.
        #expect(abs(first.time.timeIntervalSince1970 - 1_796_069_523.772407) < 0.000_001)
        #expect(first.raw.hasPrefix(#"{"v":1,"seq":1,"#))
    }

    @Test func renamedFieldsOfPortsAndCheckpointsReadBack() throws {
        let port = try RecordLine.decode(line: #"{"v":1,"seq":5,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c2","source":{"engine_event":9,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"port_opening","id":7,"computer_id":2,"guest_port":3000,"host_port":49152,"port_kind":"forward","state":"opening"}"#)
        #expect(port.portKind == .forward && port.computerId == 2)
        #expect(try port.engineEvent() == .portOpening(PortRow(id: 7, computer: 2, guestPort: 3000, hostPort: 49152, kind: .forward, state: .opening)))

        let checkpoint = try RecordLine.decode(line: #"{"v":1,"seq":6,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c2","source":{"engine_event":10,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"computer_checkpoint","computer_id":2,"checkpoint":4,"parent":3,"taken":true,"label":"before tests"}"#)
        #expect(checkpoint.taken == true && checkpoint.label == "before tests")
        #expect(try checkpoint.engineEvent() == .computerCheckpoint(.init(computer: 2, checkpoint: 4, parent: 3, taken: true, label: "before tests")))

        let engine = try RecordLine.decode(line: #"{"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"engine","source":{"engine_event":1,"history":"0000000000000000000000000000abcd"},"is":"fact","kind":"session_registered","session":1}"#)
        #expect(engine.computer == .engine)
        #expect(try engine.engineEvent() == .sessionRegistered(session: 1))
    }

    @Test func factsReportsAndGapsFromOutsideTheEngineKeepEveryField() throws {
        // As engine/src/receipts/export.zig's tests write them.
        let text = """
        {"v":1,"seq":2,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:01:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"host_reached","host":"pypi.org","bytes_out":10,"bytes_in":2000}

        {"v":1,"seq":3,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:02:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"agent_summary","text":"I fixed the tests."}
        {"v":1,"seq":4,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:03:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"progress","text":"half way","nested":{"a":[1,-2,1.5,true,null]}}
        {"v":1,"seq":5,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:04:00.000000000Z","computer":"c1","source":{"outside":"recorder"},"is":"fact","kind":"gap","from_ns":1,"to_ns":18446744073709551615}
        {"v":1,"seq":6,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:05:00.000000000Z","computer":"c1","source":{"outside":"proxy"},"is":"fact","kind":"model_call","model":"claude","tokens_in":10}
        {"v":1,"seq":7,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:06:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"tool_call","tool":"pytest"}
        {"v":1,"seq":8,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:07:00.000000000Z","computer":"c1","source":{"outside":"boundary"},"is":"fact","kind":"file_change","path":"/a"}
        {"v":1,"seq":9,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:08:00.000000000Z","computer":"c1","source":{"outside":"app"},"is":"fact","kind":"control","action":"pause"}
        {"v":1,"seq":10,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:09:00.000000000Z","computer":"c1","source":{"outside":"probe"},"is":"report","kind":"report","text":"x"}
        """
        let lines = try RecordLine.decodeLines(json(text))
        #expect(lines.count == 9)
        #expect(lines[0].source == .outside("boundary") && lines[0].is == .fact && lines[0].kind == .hostReached)
        #expect(lines[0].fields == ["host": .string("pypi.org"), "bytes_out": .int(10), "bytes_in": .int(2000)])
        // An agent's summary of itself, which only older records hold, is a report of a kind
        // this build no longer names.
        #expect(lines[1].is == .report && lines[1].kind == .other("agent_summary"))
        #expect(lines[2].kind == .other("progress") && lines[2].kind.rawValue == "progress")
        #expect(lines[2].fields["nested"] == .object(["a": .array([.int(1), .int(-2), .double(1.5), .bool(true), .null])]))
        #expect(lines[3].kind == .gap && lines[3].fields["to_ns"] == .uint(.max))
        #expect(lines.map(\.kind).suffix(5) == [.modelCall, .toolCall, .fileChange, .control, .report])
        for line in lines { #expect(try line.engineEvent() == nil) }
        // Every field outside the common ones is kept as written.
        let bytes = try JSONEncoder().encode(lines[2].fields)
        #expect(try JSONDecoder().decode([String: JSONValue].self, from: bytes) == lines[2].fields)
    }

    @Test func everyKindReadsBackAsItsName() {
        for kind in SiloEventKind.allCases {
            #expect(RecordLineKind(rawValue: kind.rawValue) == .event(kind))
        }
        for name in ["model_call", "tool_call", "file_change", "host_reached", "control", "gap", "report", "agent_summary", "something_new"] {
            #expect(RecordLineKind(rawValue: name).rawValue == name)
        }
    }

    @Test func malformedLinesAreRefusedWithoutACrash() throws {
        let good = #"{"v":1,"seq":1,"prev":"0000000000000000000000000000000000000000000000000000000000000000","time":"2026-11-28T10:00:00.000000000Z","computer":"c1","source":{"outside":"x"},"is":"fact","kind":"gap"}"#
        #expect((try? RecordLine.decode(line: good)) != nil)
        let bad: [String] = [
            "", "{", "[]", "not json",
            good.replacingOccurrences(of: #""v":1"#, with: #""v":"1""#),
            good.replacingOccurrences(of: #""seq":1"#, with: #""seq":-1"#),
            good.replacingOccurrences(of: "2026-11-28T10:00:00.000000000Z", with: "2026-11-28T10:00:00Z"),
            good.replacingOccurrences(of: "2026-11-28T10:00:00.000000000Z", with: "2026-02-30T10:00:00.000000000Z"),
            good.replacingOccurrences(of: #""c1""#, with: #""c0""#),
            good.replacingOccurrences(of: #""c1""#, with: #""c01""#),
            good.replacingOccurrences(of: #""c1""#, with: #""computer""#),
            good.replacingOccurrences(of: #""fact""#, with: #""opinion""#),
            good.replacingOccurrences(of: #"{"outside":"x"}"#, with: #"{"engine_event":1,"history":"xyz"}"#),
            good.replacingOccurrences(of: #","kind":"gap""#, with: ""),
            good.replacingOccurrences(of: String(repeating: "0", count: 64), with: "00"),
        ]
        for line in bad {
            #expect(throws: SiloError.self, "\(line)") { try RecordLine.decode(line: line) }
        }
        // Version 2 is read for a source inside the computer alone; a version past it is not read.
        #expect(throws: SiloError.self) { try RecordLine.decode(line: good.replacingOccurrences(of: #""v":1"#, with: #""v":2"#)) }
        #expect(throws: SiloError.unsupportedVersion(3)) { try RecordLine.decode(line: good.replacingOccurrences(of: #""v":1"#, with: #""v":3"#)) }
        #expect(throws: SiloError.self) { try RecordLine.decodeLines(Data([0xff])) }
        #expect(try RecordLine.decodeLines(Data()).isEmpty)
    }

    @Test func timesReadOnlyInTheEnginesForm() {
        #expect(parseRFC3339("1970-01-01T00:00:00.000000000Z") == 0)
        #expect(parseRFC3339("2000-02-29T00:00:00.000000000Z") == 951_782_400_000_000_000)
        #expect(parseRFC3339("2025-11-28T19:20:41.123456789Z") == 1_764_357_641_123_456_789)
        #expect(parseRFC3339("2262-04-11T23:47:16.854775807Z") == Int64.max)
        for bad in ["2262-04-11T23:47:16.854775808Z", "2555-01-01T00:00:00.000000000Z", "2025-02-29T00:00:00.000000000Z",
                    "2026-01-01T24:00:00.000000000Z", "1969-12-31T23:59:59.999999999Z", "+202-01-01T00:00:00.000000000Z",
                    "2026-01-01T00:00:00.-00000000Z", "2026-13-01T00:00:00.000000000Z", ""] {
            #expect(parseRFC3339(bad) == nil, "\(bad)")
        }
    }

    @Test func theEnginesOwnRecordIsComputerNil() {
        #expect(RecordQuery(computer: nil).computer == nil)
        #expect(RecordQuery(computer: 4).computer == 4)
    }

    @Test func queryKindsAreTheHeadersBits() {
        #expect(RecordQuery(computer: 1).kindBits == nil)
        #expect(RecordQuery(computer: 1, kinds: []).kindBits == 0)
        #expect(RecordQuery(computer: 1, kinds: Set(RecordQueryKind.allCases)).kindBits == 0x7f)
        #expect(RecordQuery(computer: 1, kinds: [.gap, .report]).kindBits == (1 << 5) | (1 << 6))
    }
}

@Suite struct JSONValueTests {
    @Test func numbersKeepTheirKind() throws {
        let v = try JSONDecoder().decode(JSONValue.self, from: json(#"[0,1,-1,9223372036854775807,9223372036854775808,0.5,true,false,"1",null]"#))
        #expect(v == .array([.int(0), .int(1), .int(-1), .int(.max), .uint(9_223_372_036_854_775_808), .double(0.5), .bool(true), .bool(false), .string("1"), .null]))
        #expect(JSONValue.uint(5).int64Value == 5 && JSONValue.int(-1).uint64Value == nil)
    }
}

@Suite struct PathTests {
    @Test func theDataDirectoryIsTheEnginesDefault() {
        #expect(SiloPaths.defaultDataDirectory(environment: ["SILO_DATA": "/s", "HOME": "/h"]) == "/s")
        #expect(SiloPaths.defaultDataDirectory(environment: ["SILO_DATA": "", "HOME": "/h"]) == "/h/Library/Application Support/Silo")
        #expect(SiloPaths.defaultDataDirectory(environment: ["HOME": "/h"]) == "/h/Library/Application Support/Silo")
        #expect(SiloPaths.defaultDataDirectory(environment: [:]).hasSuffix("/Library/Application Support/Silo"))
    }
}
