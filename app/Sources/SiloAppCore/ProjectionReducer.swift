import SiloClient

/// Applies the engine's events to a `ClientProjection` exactly as `Projection.apply` and
/// `Follower.receive` of `engine/src/core/projection.zig` do.
///
/// Events are applied one whole input at a time: a batch is applied to a copy, and the copy is
/// returned only if every event applied. A failure returns nothing, so the caller keeps the state
/// it had and reads the whole state again.
public enum SiloProjectionReducer {
    public enum Failure: Error, Hashable, Sendable {
        /// The event does not directly follow the last one applied.
        case gap(expected: UInt64, got: UInt64)
        /// The event names a row the projection does not hold.
        case unknownRow(seq: UInt64, kind: SiloEventKind)
        /// The batch's last event does not end an input: applying it would show part of one.
        case partialInput(lastSeq: UInt64)
    }

    /// Applies `records`, which must start right after `projection.seq` and end an input.
    public static func apply(_ records: [EventRecord], to projection: ClientProjection) throws(Failure) -> ClientProjection {
        guard let last = records.last else { return projection }
        guard last.endsInput else { throw .partialInput(lastSeq: last.seq) }
        var next = projection
        for record in records {
            try apply(record, to: &next)
        }
        return next
    }

    /// `Projection.apply`: one event, which must be the one right after `projection.seq`.
    public static func apply(_ record: EventRecord, to projection: inout ClientProjection) throws(Failure) {
        let (expected, overflow) = projection.seq.addingReportingOverflow(1)
        guard !overflow, record.seq == expected else {
            throw .gap(expected: overflow ? UInt64.max : expected, got: record.seq)
        }
        guard applyEvent(record.event, to: &projection) else {
            throw .unknownRow(seq: record.seq, kind: record.event.kind)
        }
        projection.seq = record.seq
    }

    /// `Projection.applyEvent`. False when the event names a row the projection does not hold;
    /// `projection` may then be half changed, which `apply` never hands out.
    static func applyEvent(_ event: SiloEvent, to p: inout ClientProjection) -> Bool {
        switch event {
        case .sessionRegistered, .sessionEvicted, .callRefused:
            return true
        case .computerAdded(let e):
            p.computers.append(.init(
                id: e.computer, name: e.name, role: e.role, state: e.state, networkMode: e.networkMode,
                lastCheckpoint: nil, parentCheckpoint: e.parentCheckpoint, op: e.op, hosts: []))
            return true
        case .computerState(let computer, let state):
            return withComputer(computer, in: &p) { $0.state = state }
        case .computerDropped(let computer):
            guard remove(&p.computers, id: computer) else { return false }
            p.attachments.removeAll { $0.computer == computer }
            p.links.removeAll { $0.computer == computer }
            p.ports.removeAll { $0.computer == computer }
            return true
        case .computerCheckpoint(let e):
            return withComputer(e.computer, in: &p) { $0.lastCheckpoint = e.checkpoint }
        case .networkMode(let computer, let mode):
            return withComputer(computer, in: &p) { $0.networkMode = mode }
        case .hostAllowed(let computer, let host):
            return withComputer(computer, in: &p) { $0.hosts.append(host) }
        case .hostRevoked(let computer, let host):
            guard let ci = p.computers.firstIndex(where: { $0.id == computer }),
                  let hi = p.computers[ci].hosts.firstIndex(of: host)
            else { return false }
            p.computers[ci].hosts.remove(at: hi)
            return true
        case .secretAdded(let secret, let name):
            p.secrets.append(.init(id: secret, name: name, hosts: []))
            return true
        case .secretHost(let secret, let host):
            guard let i = p.secrets.firstIndex(where: { $0.id == secret }) else { return false }
            p.secrets[i].hosts.append(host)
            return true
        case .secretAttached(let row):
            p.attachments.append(row)
            return true
        case .secretDetached(let secret, let computer):
            guard let i = p.attachments.firstIndex(where: { $0.secret == secret && $0.computer == computer }) else {
                return false
            }
            p.attachments.remove(at: i)
            return true
        case .secretDeleted(let secret):
            guard remove(&p.secrets, id: secret) else { return false }
            p.attachments.removeAll { $0.secret == secret }
            return true
        case .linkRequested(let row):
            p.links.append(row)
            return true
        case .linkResolved(let link, _):
            guard let i = p.links.firstIndex(where: { $0.id == link }) else { return false }
            p.links.remove(at: i)
            return true
        case .portOpening(let row):
            p.ports.append(.init(row))
            return true
        case .portState(let port, let state):
            guard let i = p.ports.firstIndex(where: { $0.id == port }) else { return false }
            p.ports[i].state = state
            return true
        case .portClosed(let port):
            return remove(&p.ports, id: port)
        case .operationStarted(let e):
            p.operations.append(.init(id: e.op, computer: e.computer, kind: e.kind))
            if e.holdsComputer, let computer = e.computer {
                return withComputer(computer, in: &p) { $0.op = e.op }
            }
            return true
        case .operationFinished(let op, _):
            guard let i = p.operations.firstIndex(where: { $0.id == op }) else { return false }
            let computer = p.operations[i].computer
            p.operations.remove(at: i)
            if let computer, let ci = p.computers.firstIndex(where: { $0.id == computer }), p.computers[ci].op == op {
                p.computers[ci].op = nil
            }
            return true
        }
    }

    private static func withComputer(
        _ id: UInt64, in p: inout ClientProjection, _ change: (inout ClientProjection.Computer) -> Void
    ) -> Bool {
        guard let i = p.computers.firstIndex(where: { $0.id == id }) else { return false }
        change(&p.computers[i])
        return true
    }

    private static func remove<Row: Identifiable>(_ rows: inout [Row], id: Row.ID) -> Bool {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return false }
        rows.remove(at: i)
        return true
    }
}
