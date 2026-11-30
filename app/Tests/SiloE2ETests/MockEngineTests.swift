import Foundation
import SiloAppCore
import SiloClient
import Testing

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
                #expect(env.computer(main)?.role == .main)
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
                #expect(store.pendingActions.isEmpty)
            }
        }

        /// A secret added, attached, detached and deleted: the computer is handed its placeholder,
        /// and its value is never on disk.
        @MainActor @Test func secretsPlaceholderAndRedaction() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                let secretValue = "e2e-secret-value-xyz-7741"
                let bytes = SecretBytes(copying: Array(secretValue.utf8))
                try await env.act(.addSecret(name: "e2e-api-key", allowedHosts: ["api.example.com"], value: bytes), "add a secret") {
                    store.projection?.secrets.contains { $0.name == "e2e-api-key" } == true
                }
                #expect(bytes.isWiped)
                let secret = try #require(try env.projection.secrets.first { $0.name == "e2e-api-key" })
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

                let scan = try E2EFolder.filesHolding(secretValue, under: env.data)
                #expect(scan.read > 0, "the engine wrote no file to scan")
                #expect(scan.holding.isEmpty, "the secret's value is on disk in \(scan.holding)")

                try await env.act(.detachSecret(secret: secret.id, computer: main), "detach the secret") {
                    store.projection?.attachments.isEmpty == true
                }
                try await env.act(.deleteSecret(secret: secret.id), "delete the secret") {
                    store.projection?.secrets.isEmpty == true
                }
                let after = try E2EFolder.filesHolding(secretValue, under: env.data)
                #expect(after.holding.isEmpty, "the secret's value is on disk in \(after.holding)")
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
                #expect(fork.role == .fork)
                #expect(fork.parentCheckpoint == cp1)
                #expect(store.parentComputerId(for: fork) == main)

                // Main goes back to the first checkpoint; History lists the restore, and its
                // revert goes back to where main was.
                try await env.act(.restoreCheckpoint(computer: main, checkpoint: cp1), "restore") {
                    env.computer(main)?.lastCheckpoint == cp1 && env.computer(main)?.state == .stopped
                }
                try await env.waitUntil("History to list the restore") {
                    store.historyEntries.contains { $0.category == .restore && $0.computer == main }
                }
                let restore = try #require(store.historyEntries.first { $0.category == .restore && $0.computer == main })
                #expect(restore.kind == .fact)
                let history = try env.projection.history
                #expect(restore.revert == HistoryRevertAction(history: history, call: .restoreCheckpoint(computer: main, checkpoint: cp2)))
                let checkpointEntries = store.historyEntries.filter { $0.category == .checkpoint && $0.computer == main }
                #expect(checkpointEntries.count == 2)
                let revert = try #require(restore.revert)
                let reverted = await store.performRevert(revert)
                #expect(reverted != nil)
                try await env.waitUntil("the revert to bring main back to the second checkpoint") {
                    env.computer(main)?.lastCheckpoint == cp2 && store.pendingActions.isEmpty
                }
                #expect(env.errorToasts.isEmpty)
                // A revert offered in a history the engine no longer has is refused by the app.
                #expect(await store.performRevert(HistoryRevertAction(history: String(repeating: "0", count: 32), call: revert.call)) == nil)

                // Diffs come with a later feature: the app says so instead of showing none.
                #expect(await store.loadDiff(DiffKey(computer: main, from: cp1, to: cp2)))
                let diff = try #require(store.diffCache[DiffKey(computer: main, from: cp1, to: cp2)])
                #expect(diff.unsupportedReason == SiloErrorCode.notSupportedInMvp.userMessage)
                #expect(diff.value == nil)

                try await env.act(.drop(computer: fork.id), "drop the fork") { env.computer(fork.id) == nil }
                try await env.actFails(.drop(computer: main), with: .cannotDropMain, "drop main")
                #expect(env.computer(main) != nil)
                #expect(store.pendingActions.isEmpty)
            }
        }

        /// A program inside asks to open links: one approved with its one-shot callback port,
        /// which is then closed, and one denied.
        @MainActor @Test func linkAsksAndCallbackPorts() async throws {
            try await E2EEnvironment.run(.mock) { env in
                let store = env.store
                let main = try await env.setUp("e2e-main")
                try await env.act(.start(computer: main), "start") { env.computer(main)?.state == .running }

                #expect(try env.command("link \(main) https://auth.example.com/oauth 8484") == "ok")
                try await env.waitUntil("the link ask to show") { store.projection?.links.count == 1 }
                let link = try #require(try env.projection.links.first)
                #expect(link.computer == main)
                #expect(link.url == "https://auth.example.com/oauth")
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

        /// Lines from outside the engine in a computer's record: facts, a gap and a program's
        /// report, each shown as what it is; the record verifies; receipts hold the facts, and
        /// every export written to a file is the text handed back, byte for byte.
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
                ]
                for line in outside {
                    #expect(try env.command("record \(main) \(line.is) \(line.kind) \(line.payload)") == "ok", "\(line.kind)")
                }
                let cp2 = try await env.checkpoint(main, label: "after-work")

                // The record, each line shown as what Silo knows of it.
                #expect(await store.loadRecords(computer: main, full: true))
                let lines = try #require(store.recordsByComputer[main]?.value?.lines)
                func shown(_ kind: RecordLineKind) throws -> PresentedRecordLine {
                    let line = try #require(lines.first { $0.kind == kind && $0.source == .outside("e2e") }, "\(kind)")
                    return PresentedRecordLine(line)
                }
                for kind in [RecordLineKind.modelCall, .toolCall, .fileChange, .hostReached] {
                    let line = try shown(kind)
                    #expect(line.kind == .fact, "\(kind)")
                    #expect(line.visual.isVerifiedFact)
                }
                let gap = try shown(.gap)
                #expect(gap.kind == .gap)
                #expect(!gap.visual.isVerifiedFact)
                let report = try shown(.other("agent_note"))
                #expect(report.line.is == .report)
                #expect(report.kind == .report)
                #expect(!report.visual.isVerifiedFact)
                #expect(report.visual.usesItalicText)
                #expect(report.visual.badgeText == "UNVERIFIED REPORT")

                #expect(await store.verifyRecord(computer: main))
                let verified = try #require(store.recordVerifyByComputer[main]?.value)
                #expect(verified.ok)
                #expect(verified.checkedLines > 0)
                #expect(verified.firstBadSeq == nil)
                #expect(await store.loadRecordHead(computer: main))
                let head = try #require(store.recordHeadByComputer[main]?.value)
                #expect(head.seq >= (lines.last?.seq ?? 0))
                #expect(head.hash.count == 64)

                // Receipts: what Silo saw between the checkpoints, never the report.
                let query = ReceiptQueryKey(computer: main)
                #expect(await store.loadReceipts(query))
                let receipts = try #require(store.receiptsByQuery[query]?.value)
                let summary = try #require(receipts.first { $0.to == cp2 })
                #expect(summary.from == cp1)
                for key in [ReceiptKey.receipt(summary.id), .between(computer: main, from: cp1, to: cp2)] {
                    #expect(await store.loadReceipt(key), "\(key)")
                    let shownReceipt = try #require(store.receiptPresentation(key), "\(key)")
                    let kinds = Set(shownReceipt.verifiedFacts.map(\.factKind))
                    #expect(kinds.isSuperset(of: [.modelCall, .toolCall, .fileChange, .hostReached, .gap]), "\(key): \(kinds)")
                    for fact in shownReceipt.verifiedFacts {
                        #expect(fact.kind == (fact.factKind == .gap ? .gap : .fact))
                        #expect(!fact.text.contains("e2e-report-all-done"), "a report is shown in a receipt")
                    }
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .gap && $0.text.contains("e2e-gap-lost-lines") })
                    #expect(shownReceipt.verifiedFacts.contains { $0.factKind == .modelCall && $0.text.contains("e2e-model") })
                }

                // Exports: a file written is the text handed back, byte for byte.
                let receipt = summary.id
                let markdown = try inline(await store.exportReceipt(receipt, format: .markdown))
                #expect(markdown.contains("e2e-model"))
                let mdPath = env.folder.exports + "/receipt.md"
                try written(await store.exportReceipt(receipt, format: .markdown, destPath: mdPath), at: mdPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: mdPath)) == Data(markdown.utf8))

                let jsonl = try inline(await store.exportReceipt(receipt, format: .jsonl))
                let jsonlPath = env.folder.exports + "/receipt.jsonl"
                try written(await store.exportReceipt(receipt, format: .jsonl, destPath: jsonlPath), at: jsonlPath)
                #expect(try Data(contentsOf: URL(fileURLWithPath: jsonlPath)) == Data(jsonl.utf8))

                // A bundle: its Markdown is the receipt's alone, and its record is the record's
                // own lines.
                let bundlePath = env.folder.exports + "/bundle"
                try written(await store.exportReceipt(receipt, format: .bundle, destPath: bundlePath), at: bundlePath)
                let bareMarkdown = try inline(await store.exportReceipt(receipt, format: .markdown, includeRecord: false, includeDiffs: false))
                #expect(try Data(contentsOf: URL(fileURLWithPath: bundlePath + "/receipt.md")) == Data(bareMarkdown.utf8))
                let bundleRecord = try String(contentsOfFile: bundlePath + "/record.jsonl", encoding: .utf8)
                let bundleLines = bundleRecord.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                #expect(!bundleLines.isEmpty)
                let rawBySeq = Dictionary(lines.map { ($0.seq, $0.raw) }, uniquingKeysWith: { a, _ in a })
                for raw in bundleLines {
                    let line = try RecordLine.decode(line: raw)
                    #expect(rawBySeq[line.seq] == raw, "line \(line.seq) of the bundle is not the record's")
                    #expect(jsonl.contains(raw), "line \(line.seq) of the bundle is not in the JSONL export")
                }
                #expect(bundleLines.contains { $0.contains("e2e-report-all-done") })
                #expect(env.errorToasts.isEmpty)
            }
        }

        /// The engine killed and started again on its data: the store comes back live on the same
        /// history, with what it showed. Then a new engine on wiped data: a new history, and
        /// nothing of the old one is kept (`EventuallyConverges`, `EngineRebuildNewHistory`).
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

                env.stopEngine()
                try await env.waitUntil("the store to lose the engine") { !store.connectionState.isLive }
                try env.folder.wipeData()
                try env.startEngine()
                try await env.waitUntil("the store to follow the new history") {
                    store.connectionState == .live && store.projection != nil && store.projection?.history != history
                }
                #expect(try env.projection.computers.isEmpty)
                #expect(store.activeView == .overview)
                #expect(store.checkpointsByComputer.isEmpty)
                #expect(store.recordsByComputer.isEmpty)
                #expect(store.receiptsByQuery.isEmpty)
                #expect(store.receiptDetailCache.count == 0)
                #expect(store.observedComputerNames.isEmpty)
                #expect(store.pendingActions.isEmpty)
                #expect(!store.historyEntries.contains { $0.computer == main })

                // The new history takes actions as the first did.
                let fresh = try await env.setUp("e2e-main")
                #expect(env.computer(fresh)?.role == .main)
            }
        }
    }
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
