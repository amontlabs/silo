import Foundation
import SiloClient

extension SiloProjection {
    public func computer(_ id: UInt64) -> ComputerRow? {
        computers.first { $0.id == id }
    }

    public func operation(_ id: UInt64) -> OperationRow? {
        operations.first { $0.id == id }
    }
}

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
/// that applies to the state shown now, in the history `history`; the store refuses it once the
/// engine has another.
public struct HistoryRevertAction: Hashable, Sendable {
    public enum Call: Hashable, Sendable {
        case restoreCheckpoint(computer: UInt64, checkpoint: UInt64)
        case revokeHost(computer: UInt64, host: String)
        case setNetworkMode(computer: UInt64, mode: NetworkMode)
        case detachSecret(secret: UInt64, computer: UInt64)
    }

    public let history: String
    public let call: Call

    public init(history: String, call: Call) {
        self.history = history
        self.call = call
    }

    public var action: UserAction {
        switch call {
        case .restoreCheckpoint(let c, let cp): .restoreCheckpoint(computer: c, checkpoint: cp)
        case .revokeHost(let c, let host): .revokeHost(computer: c, host: host)
        case .setNetworkMode(let c, let mode): .setNetworkMode(computer: c, mode: mode)
        case .detachSecret(let s, let c): .detachSecret(secret: s, computer: c)
        }
    }

    public var title: String {
        switch call {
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

/// Builds History from what the app read: record lines, and the events `follow` delivered for
/// what no line read yet holds. Nothing in it is made up: each entry is one engine event, and an
/// event whose meaning is not certain from what was read makes no entry.
public enum HistoryBuilder {
    /// One engine event, from a record line or from `follow`.
    public struct Item: Sendable {
        let event: SiloEvent
        let eventSeq: UInt64
        /// nil for a line of the first version of the record, which names no history.
        let history: String?
        let time: Date?
        let timeNs: Int64?
        let scope: UInt64?
        let taken: Bool?
        let label: String?
        let kind: EpistemicKind
        let source: HistorySource

        var key: String {
            if let history { return "\(history):\(eventSeq)" }
            // A line of the first version names no history; its number counts within its
            // computer's record only.
            if case .record(let line) = source { return "line:\(scope.map { "c\($0)" } ?? "engine"):\(line)" }
            return "event:\(eventSeq)"
        }
    }

    /// The items of record lines: only facts that are engine events. Decoding them is the
    /// costly part: call it off the main actor, when the record is read.
    public static func recordItems(_ lines: [RecordLine]) -> [Item] {
        lines.compactMap { line -> Item? in
            guard case .engineEvent(let eventSeq, let history) = line.source,
                  let event = try? line.engineEvent()
            else { return nil }
            var scope: UInt64?
            if case .computer(let id) = line.computer { scope = id }
            return Item(
                event: event, eventSeq: eventSeq, history: history, time: line.time, timeNs: line.timeNs,
                scope: scope, taken: line.taken, label: line.label,
                kind: EpistemicClassifier.classify(recordLine: line), source: .record(lineSeq: line.seq))
        }
    }

    /// `names` holds the name of every computer seen in this history, dropped ones too.
    /// Entries come newest first: the shown history's in the engine's order, and before them,
    /// oldest at the end, what the record holds of earlier histories, by time.
    /// `completeComputers` are those whose record was read whole: every event naming them is in
    /// `recordItems`.
    public static func build(
        recordItems: [Item], liveEvents: [EventRecord], projection: SiloProjection?, names: [UInt64: String],
        completeComputers: Set<UInt64> = []
    ) -> [HistoryEntry] {
        let current = projection?.history
        var seen = Set<String>()
        var mine: [Item] = []
        var older: [Item] = []
        for item in recordItems where seen.insert(item.key).inserted {
            if item.history != nil, item.history == current { mine.append(item) } else { older.append(item) }
        }
        if let current {
            for record in liveEvents {
                let item = Item(
                    event: record.event, eventSeq: record.seq, history: current, time: nil, timeNs: nil,
                    scope: nil, taken: nil, label: nil, kind: .fact, source: .liveEvent)
                if seen.insert(item.key).inserted { mine.append(item) }
            }
        }
        // The engine's order is its event numbers; the clock may step, so it comes second.
        mine.sort { ($0.eventSeq, $0.timeNs ?? .max) < ($1.eventSeq, $1.timeNs ?? .max) }
        older.sort { ($0.timeNs ?? 0, $0.eventSeq) < ($1.timeNs ?? 0, $1.eventSeq) }

        var entries: [HistoryEntry] = []
        // Earlier histories: each walked on its own, offering no revert.
        var groups: [String: [Item]] = [:]
        var groupOrder: [String] = []
        for item in older {
            let g = item.history ?? "-"
            if groups[g] == nil { groupOrder.append(g) }
            groups[g, default: []].append(item)
        }
        for g in groupOrder {
            var walk = Walk(projection: nil, names: [:])
            for item in groups[g] ?? [] {
                if let e = walk.entry(for: item) { entries.append(e) }
            }
        }
        var walk = Walk(projection: projection, names: names)
        var previous: UInt64?
        for item in mine {
            // Events are missing before this one: what was known of a computer whose record is
            // not read whole may have changed unseen.
            if let previous, item.eventSeq > previous + 1 { walk.forget(except: completeComputers) }
            previous = item.eventSeq
            if let e = walk.entry(for: item) { entries.append(e) }
        }
        return entries.reversed()
    }

    /// Walks one history's events oldest first, keeping what an entry's text and revert need.
    struct Walk {
        let projection: SiloProjection?
        var names: [UInt64: String]
        var secretNames: [UInt64: String] = [:]
        var modes: [UInt64: NetworkMode] = [:]
        var states: [UInt64: ComputerState] = [:]
        /// The kind of operation holding each computer.
        var holding: [UInt64: OperationKind] = [:]
        var operationComputer: [UInt64: UInt64] = [:]
        /// The highest checkpoint number seen: a checkpoint just taken has a higher one.
        var maxCheckpoint: UInt64 = 0
        /// Every checkpoint number seen.
        var knownCheckpoints = Set<UInt64>()
        /// The computers whose holding operation already moved them to a checkpoint.
        var movedInOperation = Set<UInt64>()
        var portComputers: [UInt64: (computer: UInt64, guestPort: UInt16)] = [:]

        init(projection: SiloProjection?, names: [UInt64: String]) {
            self.projection = projection
            self.names = names
            for s in projection?.secrets ?? [] { secretNames[s.id] = s.name }
        }

        /// Forgets what was known of each computer but those in `keep`.
        mutating func forget(except keep: Set<UInt64>) {
            states = states.filter { keep.contains($0.key) }
            modes = modes.filter { keep.contains($0.key) }
            holding = holding.filter { keep.contains($0.key) }
            operationComputer = operationComputer.filter { keep.contains($0.value) }
            movedInOperation = movedInOperation.filter { keep.contains($0) }
        }

        func name(_ c: UInt64) -> String { names[c] ?? "computer \(c)" }
        func secretName(_ s: UInt64) -> String { secretNames[s] ?? "secret \(s)" }

        /// The computer as shown now, when it can take a call: no operation holds it and it is
        /// in a settled state.
        func settled(_ c: UInt64) -> ComputerRow? {
            guard let row = projection?.computer(c), row.op == nil,
                  [.stopped, .running, .paused].contains(row.state)
            else { return nil }
            return row
        }

        func revert(_ call: HistoryRevertAction.Call) -> HistoryRevertAction? {
            projection.map { HistoryRevertAction(history: $0.history, call: call) }
        }

        mutating func entry(for item: Item) -> HistoryEntry? {
            func make(_ category: HistoryCategory, _ computer: UInt64?, _ title: String, _ revert: HistoryRevertAction? = nil) -> HistoryEntry {
                HistoryEntry(
                    id: item.key, eventSeq: item.eventSeq, time: item.time, computer: computer ?? item.scope,
                    category: category, title: title, kind: item.kind, source: item.source, revert: revert)
            }
            switch item.event {
            case .computerAdded(let e):
                names[e.computer] = e.name
                modes[e.computer] = e.networkMode
                states[e.computer] = e.state
                if let cp = e.parentCheckpoint {
                    maxCheckpoint = max(maxCheckpoint, cp)
                    knownCheckpoints.insert(cp)
                    return make(.fork, e.computer, "Forked \(e.name) from checkpoint #\(cp)")
                }
                return make(.lifecycle, e.computer, "Set up \(e.name)")
            case .computerDropped(let c):
                let before = states.removeValue(forKey: c)
                if before == .settingUp { return make(.lifecycle, c, "Setup failed for \(name(c))") }
                return make(.lifecycle, c, "Dropped \(name(c))")
            case .computerState(let c, let state):
                let before = states[c]
                states[c] = state
                // Nothing is said of a state whose state before is not known, or that follows
                // a restore, which its own entry covers.
                guard let before, before != .restoring else { return nil }
                switch (before, state) {
                case (.starting, .running): return make(.lifecycle, c, "Started \(name(c))")
                case (.resuming, .running): return make(.lifecycle, c, "Resumed \(name(c))")
                case (.pausing, .paused): return make(.lifecycle, c, "Paused \(name(c))")
                case (.stopping, .stopped): return make(.lifecycle, c, "Stopped \(name(c))")
                default: return nil
                }
            case .operationStarted(let e):
                if let c = e.computer {
                    operationComputer[e.op] = c
                    if e.holdsComputer {
                        holding[c] = e.kind
                        movedInOperation.remove(c)
                    }
                }
                return nil
            case .operationFinished(let op, _, _):
                if let c = operationComputer.removeValue(forKey: op) {
                    holding[c] = nil
                    movedInOperation.remove(c)
                }
                return nil
            case .computerCheckpoint(let e):
                let taken: Bool
                if let flag = item.taken {
                    taken = flag
                } else if holding[e.computer] == .createCheckpoint {
                    taken = true
                } else if holding[e.computer] == .restoreCheckpoint {
                    // A restore may first save the state it leaves, a checkpoint never seen,
                    // then go back to one that exists: a checkpoint seen before, or the second
                    // one of the operation, is the one gone back to.
                    taken = !knownCheckpoints.contains(e.checkpoint) && !movedInOperation.contains(e.computer)
                        && e.checkpoint > maxCheckpoint
                } else {
                    // No operation says: a checkpoint just taken has a number higher than any
                    // before it; one gone back to has been seen, or is older.
                    taken = e.checkpoint > maxCheckpoint && e.checkpoint > (e.parent ?? 0)
                }
                if holding[e.computer] != nil { movedInOperation.insert(e.computer) }
                maxCheckpoint = max(maxCheckpoint, e.checkpoint, e.parent ?? 0)
                knownCheckpoints.insert(e.checkpoint)
                if let parent = e.parent { knownCheckpoints.insert(parent) }
                let row = settled(e.computer)
                if taken {
                    let named = item.label.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
                    let back = row.flatMap { $0.lastCheckpoint == e.checkpoint ? nil : revert(.restoreCheckpoint(computer: e.computer, checkpoint: e.checkpoint)) }
                    return make(.checkpoint, e.computer, "Checkpoint #\(e.checkpoint) of \(name(e.computer))\(named)", back)
                }
                var back: HistoryRevertAction?
                if let parent = e.parent, parent != e.checkpoint, let row, row.lastCheckpoint != parent {
                    back = revert(.restoreCheckpoint(computer: e.computer, checkpoint: parent))
                }
                return make(.restore, e.computer, "Restored \(name(e.computer)) to checkpoint #\(e.checkpoint)", back)
            case .networkMode(let c, let mode):
                let before = modes[c]
                modes[c] = mode
                var back: HistoryRevertAction?
                if let before, before != mode, let row = settled(c), row.networkMode != before {
                    back = revert(.setNetworkMode(computer: c, mode: before))
                }
                return make(.boundary, c, "Set the network of \(name(c)) to \(mode.rawValue)", back)
            case .hostAllowed(let c, let host):
                let still = projection?.computer(c)?.hosts.contains(host) ?? false
                return make(.boundary, c, "Allowed \(host) on \(name(c))", still ? revert(.revokeHost(computer: c, host: host)) : nil)
            case .hostRevoked(let c, let host):
                return make(.boundary, c, "Revoked \(host) on \(name(c))")
            case .secretAdded(let s, let n):
                secretNames[s] = n
                return make(.boundary, nil, "Added secret \(n)")
            case .secretDeleted(let s):
                return make(.boundary, nil, "Deleted secret \(secretName(s))")
            case .secretAttached(let row):
                let attached = projection?.attachments.contains(row) ?? false
                let present = projection?.computer(row.computer) != nil
                return make(
                    .boundary, row.computer, "Gave secret \(secretName(row.secret)) to \(name(row.computer)) as \(row.envVar)",
                    attached && present ? revert(.detachSecret(secret: row.secret, computer: row.computer)) : nil)
            case .secretDetached(let s, let c):
                return make(.boundary, c, "Took secret \(secretName(s)) back from \(name(c))")
            case .linkResolved(_, let outcome, _):
                switch outcome {
                case .approved: return make(.boundary, nil, "Approved a browser sign-in link")
                case .denied: return make(.boundary, nil, "Denied a browser sign-in link")
                case .expired: return nil
                }
            case .portOpening(let row):
                portComputers[row.id] = (row.computer, row.guestPort)
                return make(.boundary, row.computer, "Opened port \(row.guestPort) of \(name(row.computer))")
            case .portClosed(let p, _):
                guard let port = portComputers[p] else { return make(.boundary, nil, "Closed a port") }
                return make(.boundary, port.computer, "Closed port \(port.guestPort) of \(name(port.computer))")
            case .sessionRegistered, .sessionEvicted, .callRefused, .secretHost, .linkRequested, .portState:
                return nil
            }
        }
    }
}
