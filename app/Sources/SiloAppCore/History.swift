import Foundation
import SiloClient

/// The kinds of change History lists (`first-screen-branching-timeline`).
public enum HistoryCategory: String, Hashable, Sendable, CaseIterable {
    case checkpoint
    case fork
    case restore
    /// A change of what can cross a computer's boundary: network mode, hosts, secrets, links,
    /// ports.
    case boundary
    /// A computer set up, started, stopped, paused or dropped.
    case lifecycle

    public var title: String {
        switch self {
        case .checkpoint: "Checkpoints"
        case .fork: "Forks"
        case .restore: "Restores"
        case .boundary: "Network and secrets"
        case .lifecycle: "Computers"
        }
    }
}

/// A call that undoes or goes back past one entry of History. Each is a real call of the engine
/// that applies to the state shown now; an entry with nothing to offer has none.
public enum HistoryRevertAction: Hashable, Sendable {
    case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
    case revokeHost(computer: UInt64, host: String)
    case setNetworkMode(computer: UInt64, mode: NetworkMode)
    case detachSecret(secret: UInt64, computer: UInt64)

    public var action: UserAction {
        switch self {
        case .restoreCheckpoint(let c, let cp): .restoreCheckpoint(computer: c, checkpoint: cp)
        case .revokeHost(let c, let host): .revokeHost(computer: c, host: host)
        case .setNetworkMode(let c, let mode): .setNetworkMode(computer: c, mode: mode)
        case .detachSecret(let s, let c): .detachSecret(secret: s, computer: c)
        }
    }

    public var title: String {
        switch self {
        case .restoreCheckpoint(_, let cp): "Restore #\(cp)"
        case .revokeHost: "Revoke"
        case .setNetworkMode(_, let mode): "Set back to \(mode.rawValue)"
        case .detachSecret: "Detach"
        }
    }
}

/// Where an entry of History comes from.
public enum HistorySource: Hashable, Sendable {
    /// A line of the record, which carries the time the recorder wrote it.
    case record(lineSeq: UInt64)
    /// An event `follow` delivered that no record line read yet holds. It has no time.
    case liveEvent
}

/// One entry of History: one event of the engine, as the record or `follow` gave it.
public struct HistoryEntry: Hashable, Sendable, Identifiable {
    /// The history and the event's number in it.
    public let id: String
    public let eventSeq: UInt64
    public let time: Date?
    public let computer: UInt64?
    public let category: HistoryCategory
    public let title: String
    public let kind: EpistemicKind
    public let source: HistorySource
    public let revert: HistoryRevertAction?
}

/// Builds History from what the app read: record lines first, and events `follow` delivered
/// for what no line read yet holds. Nothing in it is made up: each entry is one engine event.
public enum HistoryBuilder {
    struct Item: Sendable {
        let event: SiloEvent
        let eventSeq: UInt64
        let history: String
        let time: Date?
        let timeNs: Int64?
        let scope: UInt64?
        let taken: Bool?
        let label: String?
        let kind: EpistemicKind
        let source: HistorySource
    }

    /// The entries' sources read from record lines: only lines of engine events, oldest
    /// first, each event once. Decoding them is the costly part, so the store keeps this until
    /// it reads the record again.
    public struct RecordItems: Sendable {
        let items: [Item]
    }

    public static func recordItems(_ recordLines: [RecordLine]) -> RecordItems {
        var items: [Item] = []
        var seen = Set<String>()
        let sortedLines = recordLines.sorted { ($0.timeNs, $0.seq) < ($1.timeNs, $1.seq) }
        for line in sortedLines {
            guard case .engineEvent(let eventSeq, let history) = line.source,
                  let event = try? line.engineEvent()
            else { continue }
            guard seen.insert("\(history):\(eventSeq)").inserted else { continue }
            var scope: UInt64?
            if case .computer(let id) = line.computer { scope = id }
            items.append(Item(
                event: event, eventSeq: eventSeq, history: history, time: line.time, timeNs: line.timeNs,
                scope: scope, taken: line.taken, label: line.label,
                kind: EpistemicClassifier.classify(recordLine: line), source: .record(lineSeq: line.seq)))
        }
        return RecordItems(items: items)
    }

    /// `names` holds the name of every computer seen in this history, dropped ones too.
    /// Entries come newest first.
    public static func build(
        recordLines: [RecordLine], liveEvents: [EventRecord], projection: ClientProjection?,
        names: [UInt64: String]
    ) -> [HistoryEntry] {
        build(recordItems: recordItems(recordLines), liveEvents: liveEvents, projection: projection, names: names)
    }

    public static func build(
        recordItems: RecordItems, liveEvents: [EventRecord], projection: ClientProjection?,
        names: [UInt64: String]
    ) -> [HistoryEntry] {
        var items = recordItems.items
        var seen = Set(items.map { "\($0.history):\($0.eventSeq)" })
        if let current = projection?.history {
            for record in liveEvents.sorted(by: { $0.seq < $1.seq }) {
                guard seen.insert("\(current):\(record.seq)").inserted else { continue }
                items.append(Item(
                    event: record.event, eventSeq: record.seq, history: current, time: nil, timeNs: nil,
                    scope: nil, taken: nil, label: nil, kind: .fact, source: .liveEvent))
            }
        }
        var walk = Walk(projection: projection, names: names)
        var entries: [HistoryEntry] = []
        for item in items {
            if let entry = walk.entry(for: item) { entries.append(entry) }
        }
        return entries.reversed()
    }

    /// Walks the events oldest first, keeping what an entry's text and revert need: names, the
    /// network mode and state each computer had before.
    struct Walk {
        let projection: ClientProjection?
        var names: [UInt64: String]
        var secretNames: [UInt64: String] = [:]
        var modes: [UInt64: NetworkMode] = [:]
        var states: [UInt64: ComputerState] = [:]
        var portComputers: [UInt64: (computer: UInt64, guestPort: UInt16)] = [:]

        init(projection: ClientProjection?, names: [UInt64: String]) {
            self.projection = projection
            self.names = names
            for s in projection?.secrets ?? [] { secretNames[s.id] = s.name }
        }

        func name(_ c: UInt64) -> String { names[c] ?? "computer \(c)" }
        func secretName(_ s: UInt64) -> String { secretNames[s] ?? "secret \(s)" }
        func live(_ c: UInt64) -> ClientProjection.Computer? { projection?.computer(c) }

        mutating func entry(for item: Item) -> HistoryEntry? {
            func make(_ category: HistoryCategory, _ computer: UInt64?, _ title: String, _ revert: HistoryRevertAction? = nil) -> HistoryEntry {
                HistoryEntry(
                    id: "\(item.history):\(item.eventSeq)", eventSeq: item.eventSeq, time: item.time,
                    computer: computer ?? item.scope, category: category, title: title, kind: item.kind,
                    source: item.source, revert: revert)
            }
            switch item.event {
            case .computerAdded(let e):
                names[e.computer] = e.name
                modes[e.computer] = e.networkMode
                states[e.computer] = e.state
                if let cp = e.parentCheckpoint {
                    return make(.fork, e.computer, "Forked \(e.name) from checkpoint #\(cp)")
                }
                return make(.lifecycle, e.computer, "Set up \(e.name)")
            case .computerDropped(let c):
                return make(.lifecycle, c, "Dropped \(name(c))")
            case .computerState(let c, let state):
                let before = states[c]
                states[c] = state
                switch state {
                case .running:
                    return make(.lifecycle, c, before == .resuming ? "Resumed \(name(c))" : "Started \(name(c))")
                case .paused:
                    return make(.lifecycle, c, "Paused \(name(c))")
                case .stopped:
                    if before == .settingUp { return make(.lifecycle, c, "Finished setting up \(name(c))") }
                    if before == .restoring { return nil }
                    return make(.lifecycle, c, "Stopped \(name(c))")
                default:
                    return nil
                }
            case .computerCheckpoint(let e):
                // A line of the record says whether the checkpoint was just taken. An event
                // alone does not: one just taken has a newer number than the one before it.
                let taken = item.taken ?? (e.parent.map { e.checkpoint > $0 } ?? true)
                let exists = live(e.computer) != nil
                if taken {
                    let named = item.label.map { $0.isEmpty ? "" : " (\($0))" } ?? ""
                    return make(
                        .checkpoint, e.computer, "Checkpoint #\(e.checkpoint) of \(name(e.computer))\(named)",
                        exists ? .restoreCheckpoint(computer: e.computer, checkpoint: e.checkpoint) : nil)
                }
                let back = exists ? e.parent.map { HistoryRevertAction.restoreCheckpoint(computer: e.computer, checkpoint: $0) } : nil
                return make(.restore, e.computer, "Restored \(name(e.computer)) to checkpoint #\(e.checkpoint)", back)
            case .networkMode(let c, let mode):
                let before = modes[c]
                modes[c] = mode
                var revert: HistoryRevertAction?
                if let before, before != mode, let now = live(c), now.networkMode != before {
                    revert = .setNetworkMode(computer: c, mode: before)
                }
                return make(.boundary, c, "Set the network of \(name(c)) to \(mode.rawValue)", revert)
            case .hostAllowed(let c, let host):
                let stillAllowed = live(c)?.hosts.contains(host) ?? false
                return make(.boundary, c, "Allowed \(host) on \(name(c))", stillAllowed ? .revokeHost(computer: c, host: host) : nil)
            case .hostRevoked(let c, let host):
                return make(.boundary, c, "Revoked \(host) on \(name(c))")
            case .secretAdded(let s, let n):
                secretNames[s] = n
                return make(.boundary, nil, "Added secret \(n)")
            case .secretDeleted(let s):
                return make(.boundary, nil, "Deleted secret \(secretName(s))")
            case .secretAttached(let row):
                let attached = projection?.attachments.contains(row) ?? false
                return make(
                    .boundary, row.computer, "Gave secret \(secretName(row.secret)) to \(name(row.computer)) as \(row.envVar)",
                    attached ? .detachSecret(secret: row.secret, computer: row.computer) : nil)
            case .secretDetached(let s, let c):
                return make(.boundary, c, "Took secret \(secretName(s)) back from \(name(c))")
            case .linkResolved(_, let outcome):
                switch outcome {
                case .approved: return make(.boundary, nil, "Approved a browser sign-in link")
                case .denied: return make(.boundary, nil, "Denied a browser sign-in link")
                case .expired: return make(.boundary, nil, "A browser sign-in link expired")
                }
            case .portOpening(let row):
                portComputers[row.id] = (row.computer, row.guestPort)
                return make(.boundary, row.computer, "Opened port \(row.guestPort) of \(name(row.computer))")
            case .portClosed(let p):
                guard let port = portComputers[p] else { return make(.boundary, nil, "Closed a port") }
                return make(.boundary, port.computer, "Closed port \(port.guestPort) of \(name(port.computer))")
            case .sessionRegistered, .sessionEvicted, .callRefused, .secretHost, .linkRequested, .portState,
                 .operationStarted, .operationFinished:
                return nil
            }
        }
    }
}
