import Foundation

/// Every call the app makes to the engine. `LiveSiloClient` makes them through
/// `libsilo_client`; tests of the app's store and views pass a client of their own.
///
/// Every call blocks until the engine answers, and `follow` until events come or the time runs
/// out: call them off the main thread. A client holds no state of its own and keeps nothing
/// between calls: what it returns is what the engine said.
public protocol SiloClientProtocol: Sendable {
    // engine
    func engineStatus() throws(SiloError) -> EngineStatus
    /// The whole state, at the history and event number `follow` then goes on from.
    func snapshot() throws(SiloError) -> SiloProjection
    /// Waits up to `timeoutMs` (-1: no limit) for the engine's next events.
    func follow(timeoutMs: Int32) throws(SiloError) -> FollowResult

    // computers
    func computersSetup(name: String, networkMode: NetworkMode) throws(SiloError) -> SiloAcceptedResult
    func computersList() throws(SiloError) -> [ComputerSummary]
    func computersGet(computer: UInt64) throws(SiloError) -> ComputerSummary
    func computersStart(computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func computersStop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func computersPause(computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func computersResume(computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func computersDrop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func computersSshInfo(computer: UInt64) throws(SiloError) -> SshInfo

    // network
    func networkSetMode(computer: UInt64, mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult
    func networkAllowHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult
    func networkRevokeHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult
    func networkListHosts(computer: UInt64) throws(SiloError) -> HostLists

    // secrets
    /// `value` is wiped before this returns, whatever the outcome.
    func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(SiloError) -> SiloAcceptedResult
    func secretsList() throws(SiloError) -> [SecretSummary]
    func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(SiloError) -> SiloAcceptedResult
    func secretsDetach(secret: UInt64, computer: UInt64) throws(SiloError) -> SiloAcceptedResult
    func secretsDelete(secret: UInt64) throws(SiloError) -> SiloAcceptedResult

    // checkpoints
    /// A nil `label` is no label; an empty one is passed on as it is.
    func checkpointsCreate(computer: UInt64, label: String?) throws(SiloError) -> SiloAcceptedResult
    func checkpointsList(computer: UInt64) throws(SiloError) -> [CheckpointRow]
    func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(SiloError) -> SiloAcceptedResult
    func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(SiloError) -> SiloAcceptedResult
    func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> [DiffRow]

    // links
    func linksListPending() throws(SiloError) -> [LinkRow]
    func linksApprove(link: UInt64) throws(SiloError) -> SiloAcceptedResult
    func linksDeny(link: UInt64) throws(SiloError) -> SiloAcceptedResult

    // ports
    /// nil lists the ports of every computer.
    func portsList(computer: UInt64?) throws(SiloError) -> [PortRow]
    func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(SiloError) -> SiloAcceptedResult
    func portsClose(port: UInt64) throws(SiloError) -> SiloAcceptedResult

    // record
    // A nil computer reads the engine's own record, which holds every event.
    /// Every line the query answers, a line this build cannot read kept in its place.
    func recordEntries(_ query: RecordQuery) throws(SiloError) -> [RecordEntry]
    /// The same lines, handed to `onPage` page by page as the engine answers them, so a caller
    /// that keeps only what it needs never holds the whole record. A failure after some pages
    /// is thrown: the pages handed out before it belong to no whole answer.
    func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(SiloError)
    func recordHead(computer: UInt64?) throws(SiloError) -> RecordHead
    func recordVerify(computer: UInt64?) throws(SiloError) -> RecordVerify

    // receipts
    func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(SiloError) -> [ReceiptSummary]
    func receiptsGet(receipt: UInt64) throws(SiloError) -> ReceiptDetail
    /// The span from checkpoint `from` to checkpoint `to`, taken of `computer`. `from` is taken
    /// of `computer` before `to`, or of a computer `computer` descends from by forks, at or before
    /// the checkpoint the fork on the way down was made from.
    func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> ReceiptDetail
    /// With no `destPath` the export's text comes back; with one, the engine writes it there.
    func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(SiloError) -> ExportOutput
    /// The span `receiptsGetBetween` reads, exported as `receiptsExport` does.
    func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(SiloError) -> ExportOutput

    /// Closes the connection. Every later call fails with `handleClosed`.
    func close()
}

/// Where the engine keeps its data, as `silo-engine` finds it without `--data`.
public enum SiloPaths {
    /// `$SILO_DATA` when it is set and not empty. Otherwise `Library/Application Support/Silo`
    /// under `$HOME`, as `silo-engine` finds it; an app opened from the Finder may have no
    /// `$HOME`, and then the user's home folder (`NSHomeDirectory()`) stands in for it.
    public static func defaultDataDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let data = environment["SILO_DATA"], !data.isEmpty { return data }
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Library/Application Support/Silo")
    }
}

extension SiloClientProtocol {
    /// One page holding every line, for a client that does not read in pages.
    public func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(SiloError) {
        onPage(try recordEntries(query))
    }

    /// The lines the query answers; fails at the first line this build cannot read.
    public func recordQuery(_ query: RecordQuery) throws(SiloError) -> [RecordLine] {
        var lines: [RecordLine] = []
        for entry in try recordEntries(query) {
            switch entry {
            case .line(let line): lines.append(line)
            case .unreadable(let u): throw .decodingFailed(u.reason)
            }
        }
        return lines
    }
}
