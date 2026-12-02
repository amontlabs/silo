internal import CSiloClient
import Foundation

/// The client that calls the engine through `libsilo_client`.
///
/// Every buffer the library hands out is copied and freed once, before the call's status is
/// read, so a failed call frees its buffers as a successful one does. Calls run on the caller's
/// thread: the library fits in the 512 KiB stack of a secondary thread, so any thread will do.
public final class LiveSiloClient: SiloClientProtocol {
    public let handle: SiloClientHandle

    public init(handle: SiloClientHandle) {
        self.handle = handle
    }

    /// Starts the library if needed, then connects to the engine at `dataDirectory`.
    public static func open(dataDirectory: String = SiloPaths.defaultDataDirectory()) throws(SiloError) -> LiveSiloClient {
        try SiloLibrary.ensureInitialized()
        return LiveSiloClient(handle: try SiloClientHandle.open(dataDirectory: dataDirectory))
    }

    public func close() {
        handle.close()
    }

    // -----------------------------------------------------------------------------------------
    // The three shapes of a call
    // -----------------------------------------------------------------------------------------
    //
    // Each first checks the handle is open, so every call after `close()` is `handleClosed`
    // whatever its arguments. Then, as one active call of `SiloLibrary`: the call, and the
    // copying and freeing of every buffer it returned.

    /// A read: its JSON, its buffer freed whatever the status.
    private func read(_ call: (UInt64, UnsafeMutablePointer<SiloBuf>) -> SiloStatus) throws(SiloError) -> Data {
        try read(raw: handle.openRaw(), call)
    }

    private func read(raw: UInt64, _ call: (UInt64, UnsafeMutablePointer<SiloBuf>) -> SiloStatus) throws(SiloError) -> Data {
        try SiloLibrary.withActiveCall { () throws(SiloError) -> Data in
            var out = emptyBuf
            let status = call(raw, &out)
            SiloLibrary.afterCall()
            let data = consumeBuffer(&out)
            try checkStatus(status)
            return data
        }
    }

    /// A mutating call: its fields, `details_json` freed whatever the status.
    private func mutate(_ call: (UInt64, UnsafeMutablePointer<SiloAccepted>) -> SiloStatus) throws(SiloError) -> SiloAcceptedResult {
        let raw = try handle.openRaw()
        return try mutate(raw: raw, call)
    }

    private func mutate(raw: UInt64, _ call: (UInt64, UnsafeMutablePointer<SiloAccepted>) -> SiloStatus) throws(SiloError) -> SiloAcceptedResult {
        let (out, details) = try SiloLibrary.withActiveCall { () throws(SiloError) -> (SiloAccepted, Data) in
            var out = SiloAccepted()
            let status = call(raw, &out)
            SiloLibrary.afterCall()
            let details = consumeBuffer(&out.details_json)
            try checkStatus(status)
            return (out, details)
        }
        func id(_ raw: UInt64) -> UInt64? { raw == 0 ? nil : raw }
        let secretDetails: SecretAcceptedDetails? = details.isEmpty
            ? nil : try SiloJSON.decode(SecretAcceptedDetails.self, from: details)
        return SiloAcceptedResult(
            op: id(out.op), computer: id(out.computer), secret: id(out.secret),
            checkpoint: id(out.checkpoint), link: id(out.link), port: id(out.port),
            hostPort: out.host_port == 0 ? nil : out.host_port, secretDetails: secretDetails)
    }

    private func optI64(_ v: Int64?) -> SiloOptI64 {
        SiloOptI64(present: v != nil, value: v ?? 0)
    }

    // -----------------------------------------------------------------------------------------
    // engine
    // -----------------------------------------------------------------------------------------

    public func engineStatus() throws(SiloError) -> EngineStatus {
        try SiloJSON.decode(EngineStatus.self, from: read { silo_engine_status($0, $1) })
    }

    /// The whole state. Handed out whole, it clears a `resync` this client owed before it
    /// began; one the library handed out and this client could not read leaves one owed, since
    /// the library counts it as handed out.
    public func snapshot() throws(SiloError) -> SiloProjection {
        let generation = handle.resyncGeneration()
        let data = try read { silo_engine_snapshot($0, $1) }
        return try finishSnapshot(data, generationBefore: generation)
    }

    func finishSnapshot(_ data: Data, generationBefore: UInt64) throws(SiloError) -> SiloProjection {
        let projection: SiloProjection
        do {
            projection = try SiloJSON.decode(SiloProjection.self, from: data)
        } catch {
            handle.markOwesResync()
            throw error
        }
        handle.clearResyncIfUnchanged(since: generationBefore)
        return projection
    }

    public func follow(timeoutMs: Int32) throws(SiloError) -> FollowResult {
        let raw = try handle.openRaw()
        // The library asserts it: anything below -1 would stop the process.
        guard timeoutMs >= -1 else { throw .failed(.invalidArgument, message: "timeoutMs must be >= -1") }
        // A batch the library applied and this client could not hand out whole: the caller
        // reads the whole state again before anything else.
        let pending = handle.pendingResync
        if pending.owed {
            return .resync(at: pending.at)
        }
        let (out, events) = try SiloLibrary.withActiveCall { () throws(SiloError) -> (SiloFollow, Data) in
            var out = SiloFollow()
            let status = silo_engine_follow(raw, timeoutMs, &out)
            SiloLibrary.afterCall()
            let events = consumeBuffer(&out.events_json)
            try checkStatus(status)
            return (out, events)
        }
        return try interpretFollow(
            kind: out.kind, history: HistoryId(hi: out.history_hi, lo: out.history_lo), seq: out.seq,
            announced: out.events, eventsJSON: events)
    }

    /// What one follow of the library says. When the library handed out events this client
    /// cannot read whole, or a kind it does not know, the library has already moved its state
    /// past them: the next `follow` says `resync`, until a `snapshot` succeeds.
    func interpretFollow(kind: Int32, history: HistoryId, seq: UInt64, announced: UInt32, eventsJSON: Data) throws(SiloError) -> FollowResult {
        let at = FollowPosition(history: history, seq: seq)
        handle.noteFollow(at)
        switch kind {
        case Int32(SILO_FOLLOW_NONE.rawValue):
            return .none(at: at)
        case Int32(SILO_FOLLOW_RESYNC.rawValue):
            return .resync(at: at)
        case Int32(SILO_FOLLOW_EVENTS.rawValue):
            do throws(SiloError) {
                let events = try FollowResult.decodeEvents(eventsJSON)
                guard events.count == Int(announced) else {
                    throw .decodingFailed("SiloFollow: \(events.count) events where \(announced) were announced")
                }
                // The library hands out events only when some were applied.
                guard let batch = EventBatch(events) else {
                    throw .decodingFailed("SiloFollow: events announced with none handed out")
                }
                return .events(at: at, batch)
            } catch {
                handle.markOwesResync()
                throw error
            }
        default:
            handle.markOwesResync()
            throw .decodingFailed("SiloFollow: kind \(kind)")
        }
    }

    // -----------------------------------------------------------------------------------------
    // computers
    // -----------------------------------------------------------------------------------------

    public func computersSetup(name: String, networkMode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try mutate { h, out in withSiloStr(name) { silo_computers_setup(h, $0, networkMode.rawCode, out) } }
    }

    public func computersList() throws(SiloError) -> [ComputerSummary] {
        try SiloJSON.rows(ComputerSummary.self, from: read { silo_computers_list($0, $1) })
    }

    public func computersGet(computer: UInt64) throws(SiloError) -> ComputerSummary {
        try SiloJSON.decode(ComputerSummary.self, from: read { silo_computers_get($0, computer, $1) })
    }

    public func computersStart(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_computers_start($0, computer, $1) }
    }

    public func computersStop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_computers_stop($0, computer, $1) }
    }

    public func computersPause(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_computers_pause($0, computer, $1) }
    }

    public func computersResume(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_computers_resume($0, computer, $1) }
    }

    public func computersDrop(computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_computers_drop($0, computer, $1) }
    }

    public func computersSshInfo(computer: UInt64) throws(SiloError) -> SshInfo {
        try SiloJSON.decode(SshInfo.self, from: read { silo_computers_ssh_info($0, computer, $1) })
    }

    // -----------------------------------------------------------------------------------------
    // network
    // -----------------------------------------------------------------------------------------

    public func networkSetMode(computer: UInt64, mode: NetworkMode) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_network_set_mode($0, computer, mode.rawCode, $1) }
    }

    public func networkAllowHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try mutate { h, out in withSiloStr(host) { silo_network_allow_host(h, computer, $0, out) } }
    }

    public func networkRevokeHost(computer: UInt64, host: String) throws(SiloError) -> SiloAcceptedResult {
        try mutate { h, out in withSiloStr(host) { silo_network_revoke_host(h, computer, $0, out) } }
    }

    public func networkListHosts(computer: UInt64) throws(SiloError) -> HostLists {
        try SiloJSON.decode(HostLists.self, from: read { silo_network_list_hosts($0, computer, $1) })
    }

    // -----------------------------------------------------------------------------------------
    // secrets
    // -----------------------------------------------------------------------------------------

    public func secretsAdd(name: String, allowedHosts: [String], value: SecretBytes) throws(SiloError) -> SiloAcceptedResult {
        // The bytes are wiped on every way out: here when the handle is closed, else inside
        // `consumeAndWipe`, under its lock, whatever the call does.
        let raw: UInt64
        do {
            raw = try handle.openRaw()
        } catch {
            value.wipe()
            throw error
        }
        return try value.consumeAndWipe { (bytes) throws(SiloError) -> SiloAcceptedResult in
            try mutate(raw: raw) { h, out in
                withSiloStr(name) { nameStr in
                    withSiloStrs(allowedHosts) { hosts in
                        silo_secrets_add(
                            h, nameStr, hosts.baseAddress, hosts.count,
                            bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, out)
                    }
                }
            }
        }
    }

    public func secretsList() throws(SiloError) -> [SecretSummary] {
        try SiloJSON.rows(SecretSummary.self, from: read { silo_secrets_list($0, $1) })
    }

    public func secretsAttach(secret: UInt64, computer: UInt64, envVar: String) throws(SiloError) -> SiloAcceptedResult {
        try mutate { h, out in withSiloStr(envVar) { silo_secrets_attach(h, secret, computer, $0, out) } }
    }

    public func secretsDetach(secret: UInt64, computer: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_secrets_detach($0, secret, computer, $1) }
    }

    public func secretsDelete(secret: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_secrets_delete($0, secret, $1) }
    }

    // -----------------------------------------------------------------------------------------
    // checkpoints
    // -----------------------------------------------------------------------------------------

    public func checkpointsCreate(computer: UInt64, label: String?) throws(SiloError) -> SiloAcceptedResult {
        guard let label else {
            // `{NULL, 0}` is no label; an empty text is a label of no bytes.
            return try mutate { silo_checkpoints_create($0, computer, SiloStr(ptr: nil, len: 0), $1) }
        }
        return try mutate { h, out in withSiloStr(label) { silo_checkpoints_create(h, computer, $0, out) } }
    }

    public func checkpointsList(computer: UInt64) throws(SiloError) -> [CheckpointRow] {
        try SiloJSON.rows(CheckpointRow.self, from: read { silo_checkpoints_list($0, computer, $1) })
    }

    public func checkpointsRestore(computer: UInt64, checkpoint: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_checkpoints_restore($0, computer, checkpoint, $1) }
    }

    public func checkpointsFork(computer: UInt64, checkpoint: UInt64, name: String) throws(SiloError) -> SiloAcceptedResult {
        try mutate { h, out in withSiloStr(name) { silo_checkpoints_fork(h, computer, checkpoint, $0, out) } }
    }

    public func checkpointsDiff(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> [DiffRow] {
        try SiloJSON.rows(DiffRow.self, from: read { silo_checkpoints_diff($0, computer, from, to, $1) })
    }

    // -----------------------------------------------------------------------------------------
    // links
    // -----------------------------------------------------------------------------------------

    public func linksListPending() throws(SiloError) -> [LinkRow] {
        try SiloJSON.rows(LinkRow.self, from: read { silo_links_list_pending($0, $1) })
    }

    public func linksApprove(link: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_links_approve($0, link, $1) }
    }

    public func linksDeny(link: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_links_deny($0, link, $1) }
    }

    // -----------------------------------------------------------------------------------------
    // ports
    // -----------------------------------------------------------------------------------------

    public func portsList(computer: UInt64?) throws(SiloError) -> [PortRow] {
        try SiloJSON.rows(PortRow.self, from: read { silo_ports_list($0, computer ?? 0, $1) })
    }

    public func portsOpen(computer: UInt64, guestPort: UInt16, kind: PortKind) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_ports_open($0, computer, guestPort, kind.rawCode, $1) }
    }

    public func portsClose(port: UInt64) throws(SiloError) -> SiloAcceptedResult {
        try mutate { silo_ports_close($0, port, $1) }
    }

    // -----------------------------------------------------------------------------------------
    // record
    // -----------------------------------------------------------------------------------------

    public func recordEntries(_ query: RecordQuery) throws(SiloError) -> [RecordEntry] {
        let kinds = SiloOptU64(present: query.kindBits != nil, value: query.kindBits ?? 0)
        let limit = SiloOptU32(present: query.limit != nil, value: query.limit ?? 0)
        let afterSeq = SiloOptU64(present: query.afterSeq != nil, value: query.afterSeq ?? 0)
        let data = try read {
            silo_record_query(
                $0, query.computer ?? 0, optI64(query.sinceNs), optI64(query.untilNs), kinds,
                query.filter.rawCode, limit, afterSeq, $1)
        }
        return RecordLine.decodeEntries(data, after: query.afterSeq)
    }

    public func recordEntries(_ query: RecordQuery, onPage: ([RecordEntry]) -> Void) throws(SiloError) {
        let raw = try handle.openRaw()
        let kinds = SiloOptU64(present: query.kindBits != nil, value: query.kindBits ?? 0)
        let limit = SiloOptU32(present: query.limit != nil, value: query.limit ?? 0)
        let afterSeq = SiloOptU64(present: query.afterSeq != nil, value: query.afterSeq ?? 0)
        let since = optI64(query.sinceNs)
        let until = optI64(query.untilNs)
        let status = withoutActuallyEscaping(onPage) { onPage -> Result<SiloStatus, SiloError> in
            let sink = RecordPageSink(after: query.afterSeq, onPage: onPage)
            let context = Unmanaged.passUnretained(sink).toOpaque()
            return Result { () throws(SiloError) -> SiloStatus in
                try SiloLibrary.withActiveCall { () throws(SiloError) -> SiloStatus in
                    let status = withExtendedLifetime(sink) {
                        silo_record_query_pages(
                            raw, query.computer ?? 0, since, until, kinds, query.filter.rawCode, limit, afterSeq,
                            { lines, len, ctx in
                                guard let ctx else { return }
                                Unmanaged<RecordPageSink>.fromOpaque(ctx).takeUnretainedValue().take(lines, len)
                            }, context)
                    }
                    SiloLibrary.afterCall()
                    return status
                }
            }
        }
        try checkStatus(try status.get())
    }

    public func recordHead(computer: UInt64?) throws(SiloError) -> RecordHead {
        try SiloJSON.decode(RecordHead.self, from: read { silo_record_head($0, computer ?? 0, $1) })
    }

    public func recordVerify(computer: UInt64?) throws(SiloError) -> RecordVerify {
        try SiloJSON.decode(RecordVerify.self, from: read { silo_record_verify($0, computer ?? 0, $1) })
    }

    // -----------------------------------------------------------------------------------------
    // receipts
    // -----------------------------------------------------------------------------------------

    public func receiptsList(computer: UInt64, sinceNs: Int64?, untilNs: Int64?) throws(SiloError) -> [ReceiptSummary] {
        try SiloJSON.rows(ReceiptSummary.self, from: read {
            silo_receipts_list($0, computer, optI64(sinceNs), optI64(untilNs), $1)
        })
    }

    public func receiptsGet(receipt: UInt64) throws(SiloError) -> ReceiptDetail {
        try SiloJSON.decode(ReceiptDetail.self, from: read { silo_receipts_get($0, receipt, $1) })
    }

    public func receiptsGetBetween(computer: UInt64, from: UInt64, to: UInt64) throws(SiloError) -> ReceiptDetail {
        try SiloJSON.decode(ReceiptDetail.self, from: read { silo_receipts_get_between($0, computer, from, to, $1) })
    }

    public func receiptsExport(
        receipt: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool, destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try export(destPath) { h, dest, out in
            silo_receipts_export(h, receipt, format.rawCode, includeRecord, includeDiffs, dest, out)
        }
    }

    public func receiptsExportBetween(
        computer: UInt64, from: UInt64, to: UInt64, format: ExportFormat, includeRecord: Bool, includeDiffs: Bool,
        destPath: String?
    ) throws(SiloError) -> ExportOutput {
        try export(destPath) { h, dest, out in
            silo_receipts_export_between(h, computer, from, to, format.rawCode, includeRecord, includeDiffs, dest, out)
        }
    }

    /// An export, to `destPath` or, when it is nil, back as text. The library reads a path of no
    /// bytes as no destination, so an empty `destPath` is refused here rather than sent: an
    /// export asked for a file never comes back as text. A closed handle is reported first.
    private func export(
        _ destPath: String?, _ call: (UInt64, SiloStr, UnsafeMutablePointer<SiloBuf>) -> SiloStatus
    ) throws(SiloError) -> ExportOutput {
        let raw = try handle.openRaw()
        guard let destPath else {
            let data = try read(raw: raw) { h, out in call(h, SiloStr(ptr: nil, len: 0), out) }
            return try ExportOutput.decode(data, wroteToPath: false)
        }
        guard !destPath.isEmpty else { throw .failed(.invalidArgument, message: "destPath is empty") }
        let data = try read(raw: raw) { h, out in withSiloStr(destPath) { call(h, $0, out) } }
        return try ExportOutput.decode(data, wroteToPath: true)
    }
}

/// Where `silo_record_query_pages` hands each page: decoded there, from a copy of its bytes, and
/// handed on. The page is the library's only for the call; nothing decoded keeps it.
private final class RecordPageSink {
    private var decoder: RecordEntryDecoder
    private let onPage: ([RecordEntry]) -> Void

    init(after: UInt64?, onPage: @escaping ([RecordEntry]) -> Void) {
        decoder = RecordEntryDecoder(after: after)
        self.onPage = onPage
    }

    func take(_ lines: UnsafePointer<CChar>?, _ len: Int) {
        guard let lines, len > 0 else { return }
        autoreleasepool {
            let page = Data(bytes: lines, count: len)
            onPage(decoder.decode(page))
        }
    }
}
