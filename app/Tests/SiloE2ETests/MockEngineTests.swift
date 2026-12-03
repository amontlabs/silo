import Foundation
import SiloClient
import Testing

@testable import SiloAppCore

// ---------------------------------------------------------------------------------------------
// The MVP's flows: `silo-e2e-engine`, the real loop and socket with a mock driver
// ---------------------------------------------------------------------------------------------

extension SiloE2ETests {
    @Suite struct MockEngine {
        /// A computer through its whole life, its network mode and its hosts; SSH says honestly
        /// that the MVP does not have it.
        @MainActor @Test func lifecycleAndNetwork() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main", mode: .limited)
                #expect(env.computer(main)?.parentComputer == nil && env.computer(main)?.parentCheckpoint == nil)
                #expect(env.computer(main)?.networkMode == .limited)

                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                try await env.act(.pause(computer: main), "pause") { env.computer(main)?.state == .paused }
                try await env.act(.resume(computer: main), "resume") { env.computer(main)?.state == .running }
                try await env.act(.stop(computer: main), "stop") { env.computer(main)?.state == .stopped }
                try await env.act(.start(computer: main), "start again") { env.computer(main)?.state == .running }

                for mode in [NetworkMode.open, .closed, .limited] {
                    try await env.act(.setNetworkMode(computer: main, mode: mode), "set the mode \(mode)") {
                        env.computer(main)?.networkMode == mode
                    }
                }

                try await env.act(.allowHost(computer: main, host: "api.example.com"), "allow a host") {
                    env.computer(main)?.hosts == ["api.example.com"]
                }
                #expect(await store.loadHosts(computer: main))
                #expect(store.hostsByComputer[main]?.value?.allowed == ["api.example.com"])
                try await env.act(.revokeHost(computer: main, host: "api.example.com"), "revoke the host") {
                    env.computer(main)?.hosts.isEmpty == true
                }
                #expect(await store.loadHosts(computer: main))
                #expect(store.hostsByComputer[main]?.value?.allowed == [])

                #expect(await store.loadSshInfo(computer: main))
                let ssh = try #require(store.sshInfoByComputer[main])
                #expect(ssh.unsupportedReason == SiloErrorCode.notSupportedInMvp.userMessage)
                #expect(ssh.value == nil)
                #expect(store.actions.isEmpty)
            }
        }

        /// One action under way per key, against the real loop: two submits of one computer in
        /// one turn start one call, one of another key starts its own, and each ends `done` once
        /// the state shown holds it. A secret's value is wiped once its call returned, and the
        /// acceptance it ends with names the secret the state holds. A refusal ends `refused`.
        @MainActor @Test func oneActionPerKeyEndsOnceTheStateShowsIt() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-keys")
                let start = store.submit(.start(computer: main))
                let stop = store.submit(.stop(computer: main))
                let host = store.submit(.allowHost(computer: main, host: "api.example.com"))
                guard case .started(let started) = start, case .started(let allowed) = host else {
                    throw E2EFailure("not started: \(start), \(host)")
                }
                #expect(stop == .notStarted(.alreadyUnderWay(started)))
                #expect(store.blocked(.computer(main)) == .alreadyUnderWay(started))
                try await env.waitUntil("both actions to end") { store.actions.isEmpty }
                for id in [started, allowed] {
                    guard case .ended(let ended) = store.actions[id], case .done = ended.end else {
                        throw E2EFailure("action \(id.value) is \(String(describing: store.actions[id]))")
                    }
                }
                #expect(env.computer(main)?.state == .running, "the stop asked in the same turn was sent")
                #expect(env.computer(main)?.hosts == ["api.example.com"])

                let value = SecretBytes(copying: Array("e2e-keys-value-5521".utf8))
                let submitted = store.submit(.addSecret(name: "e2e-keys", allowedHosts: ["api.example.com"], value: value))
                guard case .started(let added) = submitted else { throw E2EFailure("not started: \(submitted)") }
                try await env.waitUntil("the secret's action to end") { store.actions[.newSecret(name: "e2e-keys")] == nil }
                #expect(value.isWiped)
                guard case .ended(let ended) = store.actions[added], case .done(let accepted) = ended.end else {
                    throw E2EFailure("the secret's action is \(String(describing: store.actions[added]))")
                }
                #expect(store.projection?.secrets.contains { $0.id == accepted.secret } == true)
                #expect(accepted.secretDetails?.secretName == "e2e-keys")

                let unknown = store.submit(.start(computer: 999_999))
                guard case .started(let refused) = unknown else { throw E2EFailure("not started: \(unknown)") }
                try await env.waitUntil("the refusal") { store.actions[.computer(999_999)] == nil }
                guard case .ended(let end) = store.actions[refused], case .refused(let error) = end.end else {
                    throw E2EFailure("the refused action is \(String(describing: store.actions[refused]))")
                }
                #expect(error.code == .unknownComputer)
            }
        }

        /// A secret added, attached, detached and deleted: the computer is handed its placeholder,
        /// and its value is never on disk nor in what the engine prints, before and after a crash.
        @MainActor @Test func secretsPlaceholderAndRedaction() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                let secretValue = "e2e-secret-value-xyz-7741"
                let secretName = "e2e-api-key"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(.addSecret(name: secretName, allowedHosts: ["api.example.com"], value: bytes), "add a secret") {
                    store.projection?.secrets.contains { $0.name == secretName } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == secretName })
                #expect(secret.hosts == ["api.example.com"])

                let before = Set(store.toasts.items.map(\.id))
                try await env.act(.attachSecret(secret: secret.id, computer: main, envVar: "API_KEY"), "attach the secret") {
                    store.projection?.attachments.contains { $0.secret == secret.id && $0.computer == main } == true
                }
                let attached = try #require(try env.projection.attachments.first { $0.secret == secret.id })
                #expect(attached.envVar == "API_KEY")
                let notice = try #require(store.toasts.items.first { !before.contains($0.id) && $0.detail != nil })
                #expect(notice.kind == .success)
                #expect(notice.detail?.text == "silo-secret-\(secret.id)")
                for toast in store.toasts.items {
                    #expect(!toast.message.contains(secretValue))
                    #expect(toast.detail?.text.contains(secretValue) != true)
                }
                // A receipt over the attaching, exported in every format next to the data.
                let cp = try await env.checkpoint(main, label: "with-secret")
                let receiptQuery = ReceiptQueryKey(computer: main)
                #expect(await store.loadReceipts(receiptQuery))
                let receipt = try #require(store.receiptsByQuery[receiptQuery]?.value?.first { $0.to == cp }).id
                for (format, file) in [(ExportFormat.markdown, "secret.md"), (.jsonl, "secret.jsonl"), (.bundle, "secret-bundle")] {
                    let path = env.folder.exports + "/" + file
                    try written(await store.exportReceipt(receipt, format: format, destPath: path), at: path)
                }
                try env.expectSecretNowhere(value: secretValue, name: secretName, "once attached and exported", exports: true)

                // A crash writes nothing more of it.
                env.killEngine()
                try env.expectSecretNowhere(value: secretValue, name: secretName, "after SIGKILL", exports: true)
                try await env.waitUntil("the store to lose the engine") { !store.connectionState.isLive }
                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.attachments.contains { $0.secret == secret.id && $0.computer == main })

                try await env.act(.detachSecret(secret: secret.id, computer: main), "detach the secret") {
                    store.projection?.attachments.isEmpty == true
                }
                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    store.projection?.secrets.isEmpty == true
                }
                try env.expectSecretNowhere(value: secretValue, name: secretName, "at the end", exports: true)
            }
        }

        /// Checkpoints, a fork and its lineage, a restore and its revert from History, a diff
        /// the MVP does not have, a fork dropped and main kept.
        @MainActor @Test func checkpointsForksRestoresAndDrops() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                let cp1 = try await env.checkpoint(main, label: "before-work")
                let cp2 = try await env.checkpoint(main, label: "after-work")
                #expect(cp2 > cp1)
                #expect(await store.loadCheckpoints(computer: main))
                let listed = try #require(store.checkpointsByComputer[main]?.value)
                #expect(Set(listed.map(\.id)).isSuperset(of: [cp1, cp2]))

                // A fork of main at the first checkpoint, and the lineage the app reads from it.
                try await env.act(.fork(computer: main, checkpoint: cp1, name: "e2e-fork"), "fork") {
                    env.computer(named: "e2e-fork")?.state == .stopped
                }
                let fork = try #require(env.computer(named: "e2e-fork"))
                #expect(fork.parentComputer == main)
                #expect(fork.parentCheckpoint == cp1)

                // Main goes back to the first checkpoint; History lists the restore, and its
                // revert goes back to where main was: the checkpoint the restore took first.
                try await env.act(.restoreCheckpoint(computer: main, checkpoint: cp1), "restore") {
                    env.computer(main)?.lastCheckpoint == cp1 && env.computer(main)?.state == .stopped
                }
                try await env.waitUntil("History to list the restore") {
                    store.historyEntries.contains { $0.category == .restore && $0.computer == main }
                }
                let restore = try #require(store.historyEntries.first { $0.category == .restore && $0.computer == main })
                #expect(restore.kind == .fact)
                let history = try env.projection.history
                let revert = try #require(restore.revert)
                guard case .restoreCheckpoint(let reverting, let saved) = revert.call else {
                    Issue.record("a restore's revert is not a restore")
                    return
                }
                #expect(revert.history == history && reverting == main && saved > cp2)
                // The two asked for, and the save the restore took.
                let checkpointEntries = store.historyEntries.filter { $0.category == .checkpoint && $0.computer == main }
                #expect(checkpointEntries.count == 3)
                let reverted = await store.submitRevertAnswered(revert)
                #expect(reverted != nil)
                try await env.waitUntil("the revert to bring main back to where it was before the restore") {
                    env.computer(main)?.lastCheckpoint == saved && store.actions.isEmpty
                }
                #expect(env.errorToasts.isEmpty)
                // A revert offered in a history the engine no longer has is refused by the app.
                #expect(await store.submitRevertAnswered(HistoryRevertAction(history: String(repeating: "0", count: 32), call: revert.call)) == nil)

                // Diffs come with a later feature: the app says so instead of showing none.
                #expect(await store.loadDiff(DiffKey(computer: main, from: cp1, to: cp2)))
                let diff = try #require(store.diffCache[DiffKey(computer: main, from: cp1, to: cp2)])
                #expect(diff.unsupportedReason == SiloErrorCode.notSupportedInMvp.userMessage)
                #expect(diff.value == nil)

                try await env.act(.drop(computer: fork.id), "drop the fork") { env.computer(fork.id) == nil }
                // Computers are peers: the first one set up drops as any other does.
                try await env.act(.drop(computer: main), "drop main") { env.computer(main) == nil }
                #expect(store.actions.isEmpty)
            }
        }

        /// A program inside asks to open links: one approved with its one-shot callback port,
        /// which is then closed, and one denied.
        @MainActor @Test func linkAsksAndCallbackPorts() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }

                // The callback port is the one the link's own `redirect_uri` names.
                let oauth = "https://auth.example.com/oauth?redirect_uri=http://localhost:8484/cb"
                #expect(try env.command("link \(main) \(oauth)") == "ok")
                try await env.waitUntil("the link ask to show") { store.projection?.links.count == 1 }
                let link = try #require(try env.projection.links.first)
                #expect(link.computer == main)
                #expect(link.url == oauth)
                #expect(link.callbackPort == 8484)
                try await env.act(.approveLink(link: link.id), "approve the link") {
                    store.projection?.links.isEmpty == true
                        && store.projection?.ports.contains { $0.guestPort == 8484 && $0.state == .open } == true
                }
                let port = try #require(try env.projection.ports.first { $0.guestPort == 8484 })
                #expect(port.computer == main)
                #expect(port.kind == .oneshotCallback)
                #expect(port.hostPort == 8484)
                try await env.act(.closePort(port: port.id), "close the port") { store.projection?.ports.isEmpty == true }

                #expect(try env.command("link \(main) https://auth.example.com/second") == "ok")
                try await env.waitUntil("the second link ask to show") { store.projection?.links.count == 1 }
                let second = try #require(try env.projection.links.first)
                #expect(second.url == "https://auth.example.com/second")
                #expect(second.callbackPort == nil)
                try await env.act(.denyLink(link: second.id), "deny the link") { store.projection?.links.isEmpty == true }
                #expect(try env.projection.ports.isEmpty)

                try await env.waitUntil("History to list both answers") {
                    store.historyEntries.contains { $0.title == "Approved a browser sign-in link" }
                        && store.historyEntries.contains { $0.title == "Denied a browser sign-in link" }
                }
            }
        }

        /// Lines from outside the engine in a computer's record: facts, a gap, and a program's
        /// reports, among them a report named as a model call and an agent's summary. Each is
        /// shown as what it is and no report is ever shown as a fact (`never-shown-as-a-fact`);
        /// the record verifies whole; receipts hold the facts alone; and every export written to
        /// a file is the text handed back, byte for byte, with the receipt's own record lines.
        @MainActor @Test func recordReceiptsAndExports() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }
                let cp1 = try await env.checkpoint(main, label: "before-work")

                let outside: [(is: String, kind: String, payload: String)] = [
                    ("fact", "model_call", #"{"model":"e2e-model","tokens_in":12,"tokens_out":34}"#),
                    ("fact", "tool_call", #"{"tool":"e2e-tool","command":"ls"}"#),
                    ("fact", "file_change", #"{"path":"/work/e2e.txt","bytes":5}"#),
                    ("fact", "host_reached", #"{"host":"api.example.com","bytes_out":10,"bytes_in":20}"#),
                    ("fact", "gap", #"{"text":"e2e-gap-lost-lines"}"#),
                    ("report", "agent_note", #"{"text":"e2e-report-all-done"}"#),
                    // Reports that claim the names of facts: still reports.
                    ("report", "model_call", #"{"model":"e2e-report-fake-model","tokens_in":1}"#),
                    ("report", "agent_summary", #"{"text":"e2e-report-summary-claims"}"#),
                ]
                for line in outside {
                    #expect(try env.command("record \(main) \(line.is) \(line.kind) \(line.payload)") == "ok", "\(line.is) \(line.kind)")
                }
                let cp2 = try await env.checkpoint(main, label: "after-work")

                // The whole record, verified line for line, once the recorder has written it all.
                var lines: [RecordLine] = []
                var verified: RecordVerify?
                var head: RecordHead?
                let deadline = ContinuousClock.now + .seconds(10)
                repeat {
                    #expect(await store.loadRecords(computer: main, full: true))
                    #expect(await store.verifyRecord(computer: main))
                    #expect(await store.loadRecordHead(computer: main))
                    lines = store.recordsByComputer[main]?.value?.lines ?? []
                    verified = store.recordVerifyByComputer[main]?.value
                    head = store.recordHeadByComputer[main]?.value
                    if verified?.checkedLines == UInt64(lines.count), head?.seq == lines.last?.seq { break }
                    try await Task.sleep(for: .milliseconds(50))
                } while ContinuousClock.now < deadline
                let verify = try #require(verified)
                #expect(verify.ok)
                #expect(verify.firstBadSeq == nil)
                #expect(verify.checkedLines == UInt64(lines.count))
                #expect(head?.seq == lines.last?.seq)
                #expect(head?.hash.count == 64)
                try #require(!lines.isEmpty, "the record was not read")
                #expect(lines.map(\.seq) == lines.indices.map { UInt64($0 + 1) })

                // Each line shown as what Silo knows of it.
                // The mock engine writes a fact as the boundary sees it, and a report as a probe
                // inside the computer tells it: the source alone makes a line one or the other.
                let fromOutside = lines.filter { $0.source == .outside("boundary") || $0.source == .inside("probe") }
                #expect(fromOutside.allSatisfy { ($0.source == .inside("probe")) == ($0.is == .report) })
                #expect(fromOutside.count == outside.count)
                for line in fromOutside {
                    let shown = PresentedRecordLine(line)
                    switch (line.is, line.kind) {
                    case (.report, _):
                        #expect(shown.kind == .report, "\(line.kind)")
                        #expect(!shown.visual.isVerifiedFact)
                        #expect(shown.visual.usesItalicText)
                        #expect(shown.visual.badgeText == "UNVERIFIED REPORT")
                    case (.fact, .gap):
                        #expect(shown.kind == .gap)
                        #expect(!shown.visual.isVerifiedFact)
                    case (.fact, let kind):
                        #expect([RecordLineKind.modelCall, .toolCall, .fileChange, .hostReached].contains(kind))
                        #expect(shown.kind == .fact, "\(kind)")
                        #expect(shown.visual.isVerifiedFact)
                    }
                }
                #expect(fromOutside.contains { $0.is == .report && $0.kind == .modelCall })
                #expect(fromOutside.contains { $0.is == .report && $0.kind == .other("agent_summary") })

                // Receipts: what Silo saw between the checkpoints, never a report.
                let query = ReceiptQueryKey(computer: main)
                #expect(await store.loadReceipts(query))
                let receipts = try #require(store.receiptsByQuery[query]?.value)
                let summary = try #require(receipts.first { $0.to == cp2 })
                #expect(summary.from == cp1)
                var facts: [PresentedFact] = []
                for key in [ReceiptKey.receipt(summary.id), .between(computer: main, from: cp1, to: cp2)] {
                    #expect(await store.loadReceipt(key), "\(key)")
                    let shownReceipt = try #require(store.receiptPresentation(key), "\(key)")
                    let kinds = shownReceipt.verifiedFacts.map(\.factKind)
                    #expect(kinds.sorted { $0.rawValue < $1.rawValue } == [.fileChange, .gap, .hostReached, .modelCall, .toolCall], "\(key): \(kinds)")
                    for fact in shownReceipt.verifiedFacts {
                        #expect(fact.kind == (fact.factKind == .gap ? .gap : .fact))
                        #expect(!fact.text.contains("e2e-report-"), "\(key): a report is shown as a fact: \(fact.text)")
                    }
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .gap && $0.text.contains("e2e-gap-lost-lines") })
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .modelCall && $0.text.contains("e2e-model") })
                    facts = shownReceipt.verifiedFacts
                }

                // Markdown: every fact under Facts, the gap under its own heading, and every
                // report, the agent's summary among them, only under Reports.
                let receipt = summary.id
                let markdown = try inline(await store.exportReceipt(receipt, format: .markdown))
                let factsSection = try section(of: markdown, from: "\n## Facts\n", to: "\n## Reports (unverified)\n")
                let reportsSection = try section(of: markdown, from: "\n## Reports (unverified)\n", to: "\n## ")
                for fact in facts {
                    if fact.factKind == .hostReached {
                        #expect(factsSection.contains("| `api.example.com` | 10 | 20 |"), "the host is not under Facts")
                    } else {
                        #expect(factsSection.contains(fact.text), "\(fact.factKind) is not under Facts: \(fact.text)")
                    }
                }
                let gaps = try section(of: String(factsSection), from: "\n### Gaps in the record\n", to: "\n### ")
                #expect(gaps.contains("e2e-gap-lost-lines"))
                #expect(!factsSection.contains("e2e-report-"), "a report is under Facts")
                for text in ["e2e-report-all-done", "e2e-report-fake-model", "e2e-report-summary-claims"] {
                    #expect(reportsSection.contains(text), "\(text) is not under Reports")
                }
                #expect(!markdown.contains("Agent summary"), "the agent's summary has a heading of its own")
                #expect(markdown.components(separatedBy: "e2e-report-summary-claims").count == 3, "the summary is shown once and kept once in the record")

                // Every file written is the text handed back.
                let mdPath = env.folder.exports + "/receipt.md"
                try written(await store.exportReceipt(receipt, format: .markdown, destPath: mdPath), at: mdPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: mdPath)) == Data(markdown.utf8))
                let jsonl = try inline(await store.exportReceipt(receipt, format: .jsonl))
                let jsonlPath = env.folder.exports + "/receipt.jsonl"
                try written(await store.exportReceipt(receipt, format: .jsonl, destPath: jsonlPath), at: jsonlPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: jsonlPath)) == Data(jsonl.utf8))

                // A bundle: its Markdown is the receipt's alone, and its record is a run of the
                // record's own lines, the same as the JSONL export's and the Markdown's.
                let bundlePath = env.folder.exports + "/bundle"
                try written(await store.exportReceipt(receipt, format: .bundle, destPath: bundlePath), at: bundlePath)
                let bareMarkdown = try inline(await store.exportReceipt(receipt, format: .markdown, includeRecord: false, includeDiffs: false))
                #expect(try Data(contentsOf: URL(fileURLWithPath: bundlePath + "/receipt.md")) == Data(bareMarkdown.utf8))
                let bundleRecord = try String(contentsOfFile: bundlePath + "/record.jsonl", encoding: .utf8)
                #expect(bundleRecord.hasSuffix("\n"))
                let bundleLines = bundleRecord.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(bundleLines.count >= outside.count)
                let raws = lines.map(\.raw)
                let start = try #require(raws.firstIndex(of: bundleLines.first ?? ""), "the bundle's first line is not in the record")
                #expect(Array(raws[start..<min(start + bundleLines.count, raws.count)]) == bundleLines)
                #expect(bundleLines.filter { $0.contains(#""outside":"boundary""#) || $0.contains(#""inside":"probe""#) }.count == outside.count)
                let jsonlLines = jsonl.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(jsonl.hasSuffix("\n"))
                #expect(jsonlLines.count == bundleLines.count + 2)
                #expect(Array(jsonlLines.dropFirst().prefix(bundleLines.count)) == bundleLines)
                #expect(jsonlLines.last?.contains(#""kind":"diffs""#) == true)
                #expect(markdown.contains("\n## Record\n\n```jsonl\n" + bundleRecord + "```\n"))

                // A read that goes on from the lines held brings the line written since, after
                // the last one held, and every line stays held once, in order.
                #expect(try env.command("record \(main) report agent_note " + #"{"text":"e2e-after-held"}"#) == "ok")
                var later: [RecordLine] = []
                let laterDeadline = ContinuousClock.now + .seconds(10)
                repeat {
                    #expect(await store.loadRecords(computer: main))
                    later = store.recordsByComputer[main]?.value?.lines ?? []
                    if later.contains(where: { $0.raw.contains("e2e-after-held") }) { break }
                    try await Task.sleep(for: .milliseconds(50))
                } while ContinuousClock.now < laterDeadline
                #expect(later.contains { $0.raw.contains("e2e-after-held") })
                #expect(later.map(\.seq) == later.indices.map { UInt64($0 + 1) })
                #expect(Array(later.prefix(lines.count)) == lines)
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// Computers are peers: several are set up, and a fork names the computer it was made
        /// from. A receipt that starts on that computer and ends on the fork reads and exports as
        /// the engine makes it, byte for byte, and the app cuts the same lines from the records it
        /// holds. The computer forked from drops like any other, and the receipt stays.
        @MainActor @Test func peersAndReceiptsAcrossAFork() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let base = try await env.setUp("e2e-base")
                let peer = try await env.setUp("e2e-peer")
                #expect(env.computer(base)?.parentComputer == nil && env.computer(peer)?.parentComputer == nil)
                let peerCp = try await env.checkpoint(peer, label: "peer-only")

                try await env.act(.start(computer: base), "start base") { env.computer(base)?.state == .running }
                let cp0 = try await env.checkpoint(base, label: "base-start")
                #expect(try env.command(#"record \#(base) fact file_change {"path":"/work/e2e-base.txt","bytes":4}"#) == "ok")
                let cp1 = try await env.checkpoint(base, label: "base-fork-point")
                #expect(try env.command(#"record \#(base) fact file_change {"path":"/work/e2e-base-after.txt","bytes":4}"#) == "ok")
                let cpAfter = try await env.checkpoint(base, label: "base-after-fork")
                try await env.act(.stop(computer: base), "stop base") { env.computer(base)?.state == .stopped }

                try await env.act(.fork(computer: base, checkpoint: cp1, name: "e2e-fork"), "fork") {
                    env.computer(named: "e2e-fork")?.state == .stopped
                }
                let fork = try #require(env.computer(named: "e2e-fork")).id
                #expect(env.computer(fork)?.parentComputer == base)
                #expect(env.computer(fork)?.parentCheckpoint == cp1)
                try await env.act(.start(computer: fork), "start the fork") { env.computer(fork)?.state == .running }
                #expect(try env.command(#"record \#(fork) fact file_change {"path":"/work/e2e-fork.txt","bytes":4}"#) == "ok")
                let forkCp = try await env.checkpoint(fork, label: "fork-done")

                // The receipt from base's #cp0 to the fork's checkpoint holds what base did before
                // the fork point and what the fork did, and nothing base did after.
                let span = ReceiptSpan(from: cp0, to: forkCp)
                let key = ReceiptKey.between(computer: fork, from: cp0, to: forkCp)
                #expect(await store.loadReceipt(key))
                let shown = try #require(store.receiptPresentation(key))
                let paths = shown.verifiedFacts.filter { $0.factKind == .fileChange }.map(\.text)
                #expect(paths.contains { $0.contains("/work/e2e-base.txt") }, "\(paths)")
                #expect(paths.contains { $0.contains("/work/e2e-fork.txt") }, "\(paths)")
                #expect(!paths.contains { $0.contains("/work/e2e-base-after.txt") }, "\(paths)")

                // Copy and Export give the engine's own bytes.
                for format in [ExportFormat.markdown, .jsonl] {
                    let fromApp = try inline(await store.exportReceiptBetween(computer: fork, from: cp0, to: forkCp, format: format))
                    let fromEngine = try env.withOwnClient { client -> String in
                        guard case .inlineText(let text) = try client.receiptsExportBetween(
                            computer: fork, from: cp0, to: forkCp, format: format, includeRecord: true, includeDiffs: true,
                            destPath: nil)
                        else { throw E2EFailure("the engine wrote the export") }
                        return text
                    }
                    #expect(fromApp == fromEngine, "\(format)")
                    let path = env.folder.exports + "/span.\(format.rawValue)"
                    try written(
                        await store.exportReceiptBetween(computer: fork, from: cp0, to: forkCp, format: format, destPath: path), at: path)
                    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(fromApp.utf8), "\(format)")
                }

                // The app cuts the same lines from the records it holds: base's after #cp0 up to
                // the fork point, then the fork's.
                #expect(await store.loadRecords(computer: base, full: true))
                #expect(await store.loadRecords(computer: fork, full: true))
                guard case .cut(let cut) = ReceiptCut.of(span: span, computer: fork, store: store) else {
                    throw E2EFailure("the app could not cut the receipt")
                }
                #expect(cut.segments.map(\.computer) == [base, fork])
                let cutLines = cut.segments.flatMap { segment in
                    (store.recordsByComputer[segment.computer]?.value?.lines ?? []).filter(segment.contains).map(\.raw)
                }
                let jsonl = try inline(await store.exportReceiptBetween(computer: fork, from: cp0, to: forkCp, format: .jsonl))
                let jsonlLines = jsonl.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
                #expect(Array(jsonlLines.dropFirst().dropLast()) == cutLines)

                // A checkpoint of a peer, or one base took after the fork, is on no way to the fork.
                #expect(ReceiptCut.of(span: ReceiptSpan(from: peerCp, to: forkCp), computer: fork, store: store) == .notOnTheWay)
                #expect(ReceiptCut.of(span: ReceiptSpan(from: cpAfter, to: forkCp), computer: fork, store: store) == .notOnTheWay)
                for from in [peerCp, cpAfter] {
                    let refused = ReceiptKey.between(computer: fork, from: from, to: forkCp)
                    #expect(await store.loadReceipt(refused))
                    #expect(store.receiptDetailCache[refused]?.error?.code == .unknownCheckpoint, "#\(from)")
                }

                // Base drops like any computer; the fork still names it, and the receipt stays.
                try await env.act(.drop(computer: base), "drop base") { env.computer(base) == nil }
                #expect(env.computer(fork)?.parentComputer == base)
                let afterDrop = ReceiptKey.between(computer: fork, from: cp0, to: forkCp)
                #expect(await store.loadReceipt(afterDrop))
                #expect(store.receiptPresentation(afterDrop) == shown)
                let markdownAfter = try inline(await store.exportReceiptBetween(computer: fork, from: cp0, to: forkCp, format: .markdown))
                #expect(markdownAfter.contains("/work/e2e-base.txt"))
                // The engine keeps the dropped base's record: read again, the app keeps it while
                // the fork is there and cuts the same lines from it.
                #expect(await store.loadRecords(computer: base, full: true))
                #expect(ReceiptCut.origin(of: base, store: store) == .setUp)
                guard case .cut(let after) = ReceiptCut.of(span: span, computer: fork, store: store) else {
                    throw E2EFailure("the app could not cut the receipt across the dropped base")
                }
                #expect(after == cut)
                _ = try await env.checkpoint(fork, label: "fork-later")
                #expect(store.recordsByComputer[base]?.value != nil, "the dropped base's record was let go")
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// A secret added before the app started is in History once the app starts again: the
        /// engine's own record holds its events, and History is whole.
        @MainActor @Test func historyHoldsWhatCameBeforeTheAppStarted() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let main = try await env.setUp("e2e-main")
                try await env.act(
                    .addSecret(name: "e2e-early", allowedHosts: ["api.example.com"], value: SecretBytes(copying: Array("e2e-early-value".utf8))),
                    "add a secret"
                ) { env.store.projection?.secrets.contains { $0.name == "e2e-early" } == true }
                await env.store.stop()

                // The app starts again: a store that never saw the secret's events.
                let store = env.newStore()
                store.start()
                do {
                    try await env.waitUntil("the new store to be live") { store.connectionState == .live }
                    try await env.waitUntil("History to be whole") { !store.historyIsPartial }
                    #expect(store.engineRecord.value?.lines.isEmpty == false)
                    #expect(store.historyEntries.contains { $0.title == "Added secret e2e-early" })
                    #expect(store.historyEntries.contains { $0.computer == main && $0.category == .lifecycle })

                    // Deleting it is read from the engine's own record as it happens.
                    let secret = try #require(store.projection?.secrets.first { $0.name == "e2e-early" })
                    #expect(await store.submitAnswered(.deleteSecret(secret: secret.id)) != nil)
                    try await env.waitUntil("History to list the delete") {
                        store.historyEntries.contains { $0.title == "Deleted secret e2e-early" } && !store.historyIsPartial
                    }
                } catch {
                    await store.stop()
                    throw error
                }
                await store.stop()
            }
        }

        /// The engine killed and started again on its data: the store comes back live with the
        /// engine's whole state, as another client reads it (`EventuallyConverges`). Then a new
        /// engine on wiped data, whose first computer reuses main's number: the store follows the
        /// new history and keeps nothing of the old one (`EngineRebuildNewHistory`).
        @MainActor @Test func crashRecoveryAndRebuildNewHistory() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                let cp1 = try await env.checkpoint(main, label: "before-crash")
                store.openComputer(main)
                #expect(store.activeView == .computer(main))
                let history = try env.projection.history

                env.killEngine()
                try await env.waitUntil("the store to lose the engine") { !store.connectionState.isLive }
                try env.startEngine()
                try await env.waitLive()
                #expect(try env.projection.history == history)
                #expect(env.computer(main)?.name == "e2e-main")
                #expect(env.computer(main)?.lastCheckpoint == cp1)
                #expect(store.activeView == .computer(main))
                let shown = ShownStates(store)
                let engineState = try env.withOwnClient { try $0.snapshot() }
                try await env.waitUntil("the store to show the engine's whole state") {
                    store.projection == engineState || shown.projections.contains(engineState)
                }
                try await env.waitUntil("the checkpoints to be read again") {
                    store.checkpointsByComputer[main]?.value?.contains { $0.id == cp1 } == true
                }
                // The engine takes actions again once it is back.
                let cp2 = try await env.checkpoint(main, label: "after-crash")
                #expect(cp2 > cp1)

                // Reads of the old history, so there is something for the new one to wipe.
                #expect(await store.loadRecords(computer: main, full: true))
                #expect(await store.loadReceipts(ReceiptQueryKey(computer: main)))
                #expect(await store.loadReceipt(.receipt(cp2)))
                #expect(!store.receiptsByQuery.isEmpty)
                #expect(store.receiptDetailCache.count > 0)
                #expect(store.recordsByComputer[main]?.value?.lines.isEmpty == false)

                // A new history whose first computer reuses main's number and is already there
                // when the store, still running, reconnects on its own: it is set up on an engine
                // in a folder of its own, which then takes the wiped data's place.
                env.stopEngine()
                try await env.waitUntil("the store to lose the engine") { !store.connectionState.isLive }
                try env.folder.wipeData()
                let staging = try EngineProcess(.mock, dataDirectory: env.folder.staging)
                let made = Result { () throws -> (String, UInt64) in
                    try env.withOwnClient(dataDirectory: env.folder.staging) { client -> (String, UInt64) in
                        let accepted = try client.computersSetup(name: "e2e-rebuilt", networkMode: .limited)
                        let id = try #require(accepted.computer)
                        let until = Date().addingTimeInterval(10)
                        while try client.computersGet(computer: id).state != .stopped {
                            guard Date() < until else { throw E2EFailure("e2e-rebuilt was not set up") }
                            usleep(20_000)
                        }
                        return (try client.snapshot().history, id)
                    }
                }
                staging.terminate()
                let (newHistory, rebuilt) = try made.get()
                #expect(newHistory != history)
                #expect(rebuilt == main, "the new history's first computer has another number")
                #expect(store.activeView == .computer(main))
                #expect(!store.connectionState.isLive)
                try FileManager.default.moveItem(atPath: env.folder.staging, toPath: env.data)
                try env.startEngine()

                try await env.waitUntil("the store to follow the new history on its own") {
                    store.connectionState == .live && store.projection?.history == newHistory
                        && env.computer(rebuilt)?.name == "e2e-rebuilt"
                }
                #expect(store.activeView == .overview)
                #expect(store.observedComputerNames == [rebuilt: "e2e-rebuilt"])
                #expect(store.receiptsByQuery.isEmpty)
                #expect(store.receiptDetailCache.count == 0)
                #expect(store.actions.isEmpty)
                try await env.waitUntil("the new computer's checkpoints and record to be read") {
                    store.checkpointsByComputer[rebuilt]?.value != nil && store.recordsByComputer[rebuilt]?.value != nil
                }
                #expect(store.checkpointsByComputer[rebuilt]?.value == [], "checkpoints of the old main are shown")
                let newLines = store.recordsByComputer[rebuilt]?.value?.lines ?? []
                #expect(!newLines.isEmpty)
                for line in newLines {
                    #expect(!line.raw.contains("crash"), "a line of the old main is shown: \(line.raw)")
                    if case .engineEvent(_, let h) = line.source { #expect(h == newHistory) }
                }
                // History, built from the new record, holds the new computer and nothing older.
                try await env.waitUntil("History to list e2e-rebuilt") {
                    store.historyEntries.contains { $0.computer == rebuilt && $0.category == .lifecycle }
                }
                #expect(store.historyEntries.allSatisfy { $0.id.hasPrefix(newHistory + ":") }, "History holds entries of the old history")
                #expect(!store.historyEntries.contains { $0.title.contains("e2e-main") }, "History names the old main")

                // The new history takes actions as the first did.
                try await env.act(.start(computer: rebuilt), "start e2e-rebuilt") { env.computer(rebuilt)?.state == .running }
            }
        }

        /// One handle pinned to the history it opened on (`ClientHistoryPinning`), on the real
        /// engine and library. The engine is rebuilt under a store whose follow is held, so the
        /// store still shows the old history on its open handle, and the new history's first
        /// computer reuses main's number. An action and a read asked in the old history meet the
        /// new engine: neither is carried out or answered there (`NoCrossHistoryMutation`,
        /// `NoCrossHistoryReadCommit`). The store connects again at once, keeps nothing of the old
        /// history and converges to the new one (`EventuallyConverges`).
        @MainActor @Test func aPinnedHandleNeverActsOnARebuiltEngine() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let main = try await env.setUp("e2e-main")
                let data = env.data
                let gate = FollowGate()
                let store = SiloStore(
                    clientFactory: { () throws(SiloError) -> any SiloClientProtocol in
                        GatedFollowClient(try LiveSiloClient.open(dataDirectory: data), gate: gate)
                    },
                    followTimeoutMs: 200,
                    reconnectBackoff: ReconnectPolicy(initial: .milliseconds(50), maximum: .milliseconds(200)),
                    defaults: nil)
                var shown: [ConnectionState] = []
                store.connectionObserver = { shown.append($0) }
                store.start()
                do {
                    try await env.waitUntil("the second store to show main") {
                        store.connectionState == .live && store.projection?.computer(main) != nil
                    }
                    let oldHistory = try #require(store.projection?.history)
                    #expect(await store.loadRecordHead(computer: main))
                    let firstConnection = store.session.activeConnectionId

                    // The follow is held from here: the store cannot see the engine go.
                    gate.hold()
                    try await env.waitUntil("no follow on its way") { gate.idle }

                    env.stopEngine()
                    try env.folder.wipeData()
                    let staging = try EngineProcess(.mock, dataDirectory: env.folder.staging)
                    let made = Result { () throws -> (String, UInt64) in
                        try env.withOwnClient(dataDirectory: env.folder.staging) { client -> (String, UInt64) in
                            let accepted = try client.computersSetup(name: "e2e-rebuilt", networkMode: .limited)
                            let id = try #require(accepted.computer)
                            let until = Date().addingTimeInterval(10)
                            while try client.computersGet(computer: id).state != .stopped {
                                guard Date() < until else { throw E2EFailure("e2e-rebuilt was not set up") }
                                usleep(20_000)
                            }
                            return (try client.snapshot().history, id)
                        }
                    }
                    staging.terminate()
                    let (newHistory, rebuilt) = try made.get()
                    #expect(newHistory != oldHistory)
                    #expect(rebuilt == main, "the new history's first computer has another number")
                    try FileManager.default.moveItem(atPath: env.folder.staging, toPath: env.data)
                    try env.startEngine()

                    // The store still shows the old history, live, on its first handle.
                    #expect(store.connectionState == .live)
                    #expect(store.projection?.history == oldHistory)
                    #expect(store.session.activeConnectionId == firstConnection)

                    // Both are asked in the old history, on the old handle, at once.
                    async let started = store.submitAnswered(.start(computer: main))
                    async let read = store.loadRecordHead(computer: main)
                    let (startId, kept) = await (started, read)
                    #expect(startId != nil, "the start was not sent")
                    #expect(!kept, "a read of the new engine was kept in the old history")
                    // The library refused the start before sending it: it resolved as not carried out,
                    // never as unknown.
                    let refusals = [UserText.otherHistory, UserText.connectionReplacedForAction]
                    #expect(store.toasts.items.contains { refusals.contains($0.message) }, "\(store.toasts.items.map(\.message))")

                    // Neither touched the new history's computer of main's number.
                    let engineNow = try env.withOwnClient { client in try client.snapshot() }
                    #expect(engineNow.history == newHistory)
                    #expect(engineNow.computer(main)?.state == .stopped, "the old history's start ran in the new one")
                    #expect(engineNow.operations.isEmpty, "the old history's start ran in the new one")

                    // The calls alone made the store connect again: the follow is still held.
                    try await env.waitUntil("the second store to follow the new history with its follow held") {
                        store.connectionState == .live && store.projection?.history == newHistory
                    }
                    #expect((store.session.activeConnectionId ?? 0) > (firstConnection ?? 0))
                    #expect(shown.contains(.resyncing(reason: .historyMismatch)))
                    #expect(store.actions.isEmpty)
                    #expect(store.observedComputerNames == [rebuilt: "e2e-rebuilt"])
                    #expect(store.recordHeadByComputer[main] == nil, "a record head of the old history was kept")
                    #expect(store.projection?.computer(rebuilt)?.state == .stopped)

                    // Once it follows again, it acts in the new history as it did in the first.
                    gate.release()
                    #expect(await store.submitAnswered(.start(computer: rebuilt)) != nil)
                    try await env.waitUntil("e2e-rebuilt to run, as the second store shows it") {
                        store.projection?.computer(rebuilt)?.state == .running
                    }
                    #expect(try env.withOwnClient { try $0.snapshot().history } == newHistory)
                } catch {
                    await store.stop()
                    throw error
                }
                await store.stop()
            }
        }
    }
}

/// Holds every `follow` of the handles it gates: a held follow waits as one with nothing new
/// would and never reaches the library, so the engine can go and come back unseen.
final class FollowGate: @unchecked Sendable {
    private let cond = NSCondition()
    private var held = false
    private var running = 0

    func hold() {
        cond.lock()
        held = true
        cond.unlock()
    }

    func release() {
        cond.lock()
        held = false
        cond.broadcast()
        cond.unlock()
    }

    /// No `follow` is in the library.
    var idle: Bool {
        cond.lock()
        defer { cond.unlock() }
        return running == 0
    }

    /// Whether a `follow` may go to the library now; if so, `leave()` is called once it returned.
    func enter() -> Bool {
        cond.lock()
        defer { cond.unlock() }
        if held { return false }
        running += 1
        return true
    }

    func leave() {
        cond.lock()
        running -= 1
        cond.unlock()
    }

    /// Waits up to `ms` for a release or for `closed()` to hold.
    func wait(ms: Int32, closed: () -> Bool) {
        cond.lock()
        defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(Double(max(ms, 0)) / 1000)
        while held && !closed() {
            if !cond.wait(until: min(deadline, Date().addingTimeInterval(0.01))) && Date() >= deadline { return }
        }
    }
}

/// A handle of the library whose `follow` a `FollowGate` can hold. Every other call goes to the
/// handle as it is.
final class GatedFollowClient: SiloClientProtocol, @unchecked Sendable {
    private let inner: LiveSiloClient
    private let gate: FollowGate
    private let lock = NSLock()
    /// Where the state handed out last was, for a held follow to say.
    private var last: (history: HistoryId, seq: UInt64)?
    private var isClosed = false

    init(_ inner: LiveSiloClient, gate: FollowGate) {
        self.inner = inner
        self.gate = gate
    }

    private var closed: Bool { lock.withLock { isClosed } }

    private func note(_ history: HistoryId, _ seq: UInt64) {
        lock.withLock { last = (history, seq) }
    }

    func snapshot() throws(SiloError) -> SiloProjection {
        let p = try inner.snapshot()
        if let h = HistoryId(hex: p.history) { note(h, p.seq) }
        return p
    }

    func follow(timeoutMs: Int32) throws(SiloError) -> FollowResult {
        if gate.enter() {
            defer { gate.leave() }
            let r = try inner.follow(timeoutMs: timeoutMs)
            if let at = r.position { note(at.history, at.seq) }
            return r
        }
        gate.wait(ms: timeoutMs) { closed }
        if closed { throw .failed(.handleClosed, message: "handle_closed") }
        guard let at = lock.withLock({ last }) else { return try inner.follow(timeoutMs: timeoutMs) }
        return .none(at: FollowPosition(history: at.history, seq: at.seq))
    }

    func close() {
        lock.withLock { isClosed = true }
        inner.close()
    }

    func engineStatus() throws(SiloError) -> EngineStatus { try inner.engineStatus() }
    func computersSetup(name: String, networkMode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try inner.computersSetup(name: name, networkMode: networkMode)
    }
    func computersList() throws(SiloError) -> [ComputerSummary] { try inner.computersList() }
    func computersGet(computer: UInt64) throws(SiloError) -> ComputerSummary { try inner.computersGet(computer: computer) }
    func computersStart(computer: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.computersStart(computer: computer) }
    func computersStop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.computersStop(computer: computer) }
    func computersPause(computer: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.computersPause(computer: computer) }
    func computersResume(computer: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.computersResume(computer: computer) }
    func computersDrop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.computersDrop(computer: computer) }
    func computersSshInfo(computer: UInt64) throws(SiloError) -> SshInfo { try inner.computersSshInfo(computer: computer) }
    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try inner.networkSetMode(computer: computer, mode: mode)
    }
    func networkAllowHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try inner.networkAllowHost(computer: computer, host: host)
    }
    func networkRevokeHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try inner.networkRevokeHost(computer: computer, host: host)
    }
    func networkListHosts(computer: UInt64) throws(SiloError) -> HostLists { try inner.networkListHosts(computer: computer) }
    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(SiloError) -> SiloAcceptedResult {
        try inner.secretsAdd(name: name, allowedHosts: allowedHosts, value: value)
    }
    func secretsList() throws(SiloError) -> [SecretSummary] { try inner.secretsList() }
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(SiloError) -> SiloAcceptedResult {
        try inner.secretsAttach(secret: secret, computer: computer, envVar: envVar)
    }
    func secretsDetach(secret: UInt64, computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try inner.secretsDetach(secret: secret, computer: computer)
    }
    func secretsDelete(secret: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.secretsDelete(secret: secret) }
    func checkpointsCreate(computer: UInt64, label: String?) throws(SiloError) -> SiloAcceptedResult {
        try inner.checkpointsCreate(computer: computer, label: label)
    }
    func checkpointsList(computer: UInt64) throws(SiloError) -> [CheckpointRow] { try inner.checkpointsList(computer: computer) }
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try inner.checkpointsRestore(computer: computer, checkpoint: checkpoint)
    }
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(SiloError) -> SiloAcceptedResult {
        try inner.checkpointsFork(computer: computer, checkpoint: checkpoint, name: name)
    }
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> [DiffRow] {
        try inner.checkpointsDiff(computer: computer, from: from, to: to)
    }
    func linksListPending() throws(SiloError) -> [LinkRow] { try inner.linksListPending() }
    func linksApprove(link: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.linksApprove(link: link) }
    func linksDeny(link: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.linksDeny(link: link) }
    func portsList(computer: UInt64?) throws(SiloError) -> [PortRow] { try inner.portsList(computer: computer) }
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(SiloError) -> SiloAcceptedResult {
        try inner.portsOpen(computer: computer, guestPort: guestPort, kind: kind)
    }
    func portsClose(port: UInt64) throws(SiloError) -> SiloAcceptedResult { try inner.portsClose(port: port) }
    func recordEntries(_ query: RecordQuery) throws(SiloError) -> [RecordEntry] { try inner.recordEntries(query) }
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(SiloError) {
        try inner.recordEntries(query, onPage: onPage)
    }
    func recordHead(computer: UInt64?) throws(SiloError) -> RecordHead { try inner.recordHead(computer: computer) }
    func recordVerify(computer: UInt64?) throws(SiloError) -> RecordVerify { try inner.recordVerify(computer: computer) }
    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(SiloError) -> [ReceiptSummary] {
        try inner.receiptsList(computer: computer, sinceNs: sinceNs, untilNs: untilNs)
    }
    func receiptsGet(receipt: UInt64) throws(SiloError) -> ReceiptDetail { try inner.receiptsGet(receipt: receipt) }
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> ReceiptDetail {
        try inner.receiptsGetBetween(computer: computer, from: from, to: to)
    }
    func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try inner.receiptsExport(receipt: receipt, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs, destPath: destPath)
    }
    func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try inner.receiptsExportBetween(
            computer: computer, from: from, to: to, format: format, includeRecord: includeRecord, includeDiffs: includeDiffs,
            destPath: destPath)
    }
}

/// The text of `text` after `from` and up to the next `to`.
private func section(of text: String, from: String, to: String) throws -> Substring {
    guard let begin = text.range(of: from) else { throw E2EFailure("no \(from.debugDescription) in the export") }
    let rest = text[begin.upperBound...]
    guard let end = rest.range(of: to) else { return rest }
    return rest[..<end.lowerBound]
}

/// The text of an export handed back.
private func inline(_ result: Result<ExportOutput, ExportFailure>, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
    switch result {
    case .success(.inlineText(let text)): return text
    case .success(.written(let path)): throw E2EFailure("the export was written to \(path), not handed back")
    case .failure(let f): throw E2EFailure("the export failed: \(f)")
    }
}

/// Checks an export was written where it was asked to be.
private func written(_ result: Result<ExportOutput, ExportFailure>, at path: String) throws {
    switch result {
    case .success(.written(let at)): #expect(at == path)
    case .success(.inlineText): throw E2EFailure("the export was handed back, not written to \(path)")
    case .failure(let f): throw E2EFailure("the export to \(path) failed: \(f)")
    }
}
