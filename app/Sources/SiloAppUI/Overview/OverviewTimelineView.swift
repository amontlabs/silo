import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Timeline

/// Every computer on one shared time axis, in the order of their tabs: each a peer, its line
/// running from checkpoint to checkpoint along each checkpoint's parent, so a restore shows as
/// the line going on from the checkpoint gone back to, with what was left raised beside it, and a
/// fork's line coming down from the checkpoint it was made from (`first-screen-branching-timeline`,
/// `computers-are-peers`).
struct OverviewTimelineView: View {
    let store: SiloStore
    let flags: OverviewFlags
    let gaps: OverviewGapIndex
    /// Shows only the flagged computers.
    let onlyFlagged: Bool
    let onOpenNewComputer: () -> Void

    /// The width of the whole timeline, measured: it sets the width of the left column.
    @State private var width: CGFloat = 0
    /// The width of the graph, measured, so the scene is placed for it.
    @State private var graphWidth: CGFloat = 0
    @State private var heads = TimelineHeadMemory()
    @State private var sceneCache = TimelineSceneCache()

    @Environment(\.palette) private var palette

    var body: some View {
        if store.projection?.computers.isEmpty ?? true {
            zeroState
        } else {
            let railWidth = width < TimelineLayout.wideFrom ? TimelineLayout.narrowRail : TimelineLayout.wideRail
            // Reading the key reads everything the scene is built from, so any change to it
            // still reaches this view; the scene is built again only when the key differs.
            let key = TimelineSceneCache.Key(
                store: store, gaps: gaps, onlyFlagged: onlyFlagged, flags: flags, viewportWidth: graphWidth)
            let scene = sceneCache.scene(for: key) {
                TimelineScene(
                    store: store, gaps: gaps, heads: heads, onlyFlagged: onlyFlagged, flags: flags,
                    viewportWidth: graphWidth)
            }
            // The scene is built here and nowhere below: what the pointer, the pick and the
            // scrolling change lives below, so none of it builds the scene again.
            TimelineBody(
                store: store, scene: scene, flags: flags, railWidth: railWidth, graphWidth: graphWidth
            ) { new in
                if abs(new - graphWidth) > 0.5 { graphWidth = new }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { new in
                if abs(new - width) > 0.5 { width = new }
            }
        }
    }

    private var zeroState: some View {
        Surface(level: .elevated, radius: Metrics.Radius.floating) {
            VStack(spacing: 10) {
                Text("No computers yet")
                    .font(.silo(.title, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Text("Set up a computer to give an agent its own virtual machine.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                ActionButton(title: "New computer", symbol: "plus", role: .primary) {
                    onOpenNewComputer()
                }
                .padding(.top, 4)
            }
            .padding(24)
            .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(OverviewLayout.gutter)
    }
}

// MARK: - Layout

enum TimelineLayout {
    /// The left column is narrower below this width of the timeline, so the graph keeps room.
    static let wideFrom: CGFloat = 1100
    static let narrowRail: CGFloat = 168
    static let wideRail: CGFloat = 188

    static let headerHeight: CGFloat = 24
    static let laneHeight: CGFloat = 56
    /// How far apart the rows of checkpoints a computer went back from sit above its line, and
    /// how much taller its lane is for each: room for a number between two rows.
    static let raise: CGFloat = 26
    /// From the top of a lane down to its line.
    static let lineOffset: CGFloat = 26
    static let bottomPad: CGFloat = 16
    /// The height a checkpoint's card may take: below that much room it opens above.
    static let cardRoom: CGFloat = 180

    static let leftPad: CGFloat = 28
    /// Room after the last checkpoint for the line of what a computer does now.
    static let tailRoom: CGFloat = 84
    static let tailEndPad: CGFloat = 18
    /// The least room between two checkpoints: their marks and numbers never touch.
    static let minStep: CGFloat = 32
    /// A stretch of time longer than this counts as no longer, so a quiet day does not push
    /// the busy minutes into a corner.
    static let longestCountedStretch: Double = 40 * 60
    static let minTickSpacing: CGFloat = 70
    static let originLead: CGFloat = 26

    static let lineWidth: CGFloat = 1.5
    static let tailWidth: CGFloat = 2.5
    static let nodeSize: CGFloat = 10
    static let scheduledSize: CGFloat = 5
    static let elbow: CGFloat = 8
    static let hitRadius: CGFloat = 10

    /// The centre of a line of this width that puts both its edges on device pixels.
    static func crisp(_ center: CGFloat, width: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = max(scale, 1)
        return ((center - width / 2) * scale).rounded() / scale + width / 2
    }
}

// MARK: - Selection

/// One checkpoint on one computer's line.
struct TimelineNodeKey: Hashable, Sendable {
    let lane: UInt64
    let checkpoint: UInt64
}

/// What the card of a picked checkpoint shows: its actions, the name of a fork, or the
/// confirmation of a restore.
enum TimelineCardStep: Equatable, Sendable {
    case actions, fork, restore
}

/// What the timeline has picked: a checkpoint, or a computer's line from the keyboard.
enum TimelineSelection: Equatable, Sendable {
    case checkpoint(TimelineNodeKey)
    case lane(UInt64)
}

/// A receipt being picked: its first checkpoint, then its second.
struct TimelineCompare: Equatable, Sendable {
    let anchor: TimelineNodeKey
    var target: TimelineNodeKey?
}

/// The receipt between two checkpoints, on the computer it is read from.
struct TimelineSpan: Equatable, Sendable {
    let computer: UInt64
    let span: ReceiptSpan
}

/// The checkpoint each computer was last seen at, among those read, for the moment between the
/// state naming a new one and its checkpoints being read again. It holds for one history.
@MainActor
final class TimelineHeadMemory {
    private var history: String?
    var heads: [UInt64: UInt64] = [:]

    func keep(history: String) {
        guard history != self.history else { return }
        self.history = history
        heads = [:]
    }
}

/// Where the graph is scrolled and what the pointer is on. Only the views that draw from it read
/// it, so scrolling and moving the pointer redraw the canvas and nothing else.
@MainActor
@Observable
final class TimelineViewport {
    var x: CGFloat = 0
    var y: CGFloat = 0
    var height: CGFloat = 0
    var hovered: TimelineScene.Target?
}

/// The scene last built and what it was built from. The store changes for many reasons the
/// timeline does not draw (a record read again, a notice, a pending action), and placing every
/// checkpoint again on each would cost a frame; the scene is built again only when something it
/// is placed from changes.
@MainActor
final class TimelineSceneCache {
    /// Everything `TimelineScene.init` reads, and nothing more.
    struct Key: Equatable {
        struct Computer: Equatable {
            let id: UInt64
            let name: String
            let state: ComputerState
            let networkMode: NetworkMode
            let lastCheckpoint: UInt64?
            let parentComputer: UInt64?
            let parentCheckpoint: UInt64?
            /// The checkpoints read, nil while none are. A list read again unchanged keeps its
            /// storage, so comparing it costs nothing.
            let checkpoints: [CheckpointRow]?
            /// The checkpoints could not be read, or the engine cannot read them yet.
            let checkpointsFailed: Bool
            let gaps: [Int64]
        }

        let history: String?
        let live: Bool
        let tabOrder: [UInt64]
        /// Every computer, shown or not: a fork is drawn from the lane that holds the checkpoint
        /// it was made from, up the line of the computers it came from.
        let computers: [Computer]
        /// The flagged computers, when only they are shown.
        let flagged: Set<UInt64>?
        let viewportWidth: CGFloat
        /// The times on the axis say the day when it is not today.
        let day: Date

        @MainActor
        init(store: SiloStore, gaps: OverviewGapIndex, onlyFlagged: Bool, flags: OverviewFlags, viewportWidth: CGFloat) {
            let p = store.projection
            history = p?.history
            live = store.connectionState.isLive
            tabOrder = store.peerTabOrder
            computers = (p?.computers ?? []).map { row in
                let state = store.checkpointsByComputer[row.id]
                return Computer(
                    id: row.id, name: row.name, state: row.state, networkMode: row.networkMode,
                    lastCheckpoint: row.lastCheckpoint, parentComputer: row.parentComputer,
                    parentCheckpoint: row.parentCheckpoint, checkpoints: state?.value,
                    checkpointsFailed: state?.error != nil || state?.unsupportedReason != nil,
                    gaps: gaps.gaps(row.id, in: store))
            }
            flagged = onlyFlagged ? Set(flags.reasons.keys) : nil
            self.viewportWidth = viewportWidth
            day = Calendar.current.startOfDay(for: .now)
        }
    }

    /// Stamped on each scene built, so what is drawn from a scene can tell one build from the next.
    private static var builds = 0

    private var key: Key?
    private var scene: TimelineScene?

    func scene(for key: Key, build: () -> TimelineScene) -> TimelineScene {
        if key == self.key, let scene { return scene }
        var built = build()
        Self.builds &+= 1
        built.generation = Self.builds
        self.key = key
        scene = built
        return built
    }
}

// MARK: - Scene

/// Everything the timeline draws, placed. The left column, the canvas and the hit test all read
/// this one value, so a row, its line and a click on it cannot disagree.
struct TimelineScene: Equatable, Sendable {
    struct Node: Equatable, Sendable, Identifiable {
        let key: TimelineNodeKey
        let point: CGPoint
        let trigger: CheckpointTrigger
        let name: String?
        let createdAtNs: Int64
        /// The checkpoint the computer is at now.
        let isHead: Bool
        /// Not on the way to where the computer is now: it went back past this checkpoint.
        let isRaised: Bool

        var id: TimelineNodeKey { key }
        var checkpoint: UInt64 { key.checkpoint }
    }

    /// The line into a checkpoint from its parent. `fromCheckpoint` is that parent, on this
    /// computer or, for a fork's first checkpoint, on the computer it was forked from; nil when
    /// the parent is not known, and then the line is no receipt.
    struct Edge: Equatable, Sendable {
        let to: TimelineNodeKey
        let from: CGPoint
        let end: CGPoint
        let fromCheckpoint: UInt64?
        /// The parent is a checkpoint drawn on the same line.
        let fromKey: TimelineNodeKey?

        var span: TimelineSpan? {
            fromCheckpoint.map { TimelineSpan(computer: to.lane, span: ReceiptSpan(from: $0, to: to.checkpoint)) }
        }

        /// Where the line levels out onto the row of the checkpoint it leads to.
        var run: CGFloat {
            from.y == end.y ? 0 : min(24, max(end.x - from.x, 0) / 2)
        }
    }

    struct Lane: Equatable, Sendable, Identifiable {
        let id: UInt64
        let index: Int
        let name: String
        let state: ComputerState
        let networkMode: NetworkMode
        let top: CGFloat
        let height: CGFloat
        /// The line of where the computer is now and how it got there.
        let lineY: CGFloat
        /// Where the computer's line starts.
        let originX: CGFloat
        /// Where what it does now starts: the checkpoint it is at, or the start of its line.
        let tailStartX: CGFloat
        let endX: CGFloat
        /// Oldest first.
        let nodes: [Node]
        /// Each checkpoint's parent, as the engine names it.
        let parents: [UInt64: UInt64]
        let parentCheckpoint: UInt64?
        /// The lane a fork is drawn from: of the computer it was forked from, or of the one up its
        /// line that took the checkpoint it was made from, when that is shown and read.
        let parentLane: UInt64?
        /// Whether a line is drawn to it from the checkpoint it was made from.
        let isConnected: Bool
        /// Where gaps in the record fall on the line.
        let gapXs: [CGFloat]
        /// Where a faint lead into the line starts, for a gap before its first checkpoint.
        let leadInX: CGFloat?
        let checkpointCount: Int
        let checkpointsRead: Bool
        let checkpointsLoading: Bool
        let checkpointsFailed: Bool

        var bottom: CGFloat { top + height }
    }

    /// The way down (or up) from a checkpoint to the fork made from it.
    struct Connector: Equatable, Sendable {
        let source: TimelineNodeKey
        let lane: UInt64
        let from: CGPoint
        let to: CGPoint
    }

    /// A fork whose parent checkpoint is on no computer shown: a short lead tagged with it.
    struct Origin: Equatable, Sendable {
        let lane: UInt64
        let point: CGPoint
        let parent: UInt64
    }

    struct Tick: Equatable, Sendable {
        let x: CGFloat
        let text: String
    }

    enum Target: Equatable, Sendable {
        case node(TimelineNodeKey)
        /// The line into a checkpoint from its parent: the receipt between the two.
        case span(TimelineNodeKey)
        case tail(UInt64)
    }

    private(set) var lanes: [Lane] = []
    private(set) var edges: [Edge] = []
    private(set) var connectors: [Connector] = []
    private(set) var origins: [Origin] = []
    private(set) var ticks: [Tick] = []
    private(set) var width: CGFloat = 0
    private(set) var height: CGFloat = 0
    /// Changes whenever a computer or a checkpoint shown, or a fork's tie, does.
    private(set) var signature = 0
    /// Which build of `TimelineSceneCache` this scene is: it changes with every scene built, even
    /// one whose places alone changed, so what holds indexes into `edges` is worked out again.
    fileprivate(set) var generation = 0
    private var nodesByKey: [TimelineNodeKey: Node] = [:]
    private var edgeInto: [TimelineNodeKey: Int] = [:]
    private var connectorInto: [UInt64: Int] = [:]
    private var laneIndex: [UInt64: Int] = [:]

    @MainActor
    init(
        store: SiloStore, gaps: OverviewGapIndex, heads: TimelineHeadMemory, onlyFlagged: Bool, flags: OverviewFlags,
        viewportWidth: CGFloat
    ) {
        guard let p = store.projection else { return }
        heads.keep(history: p.history)
        let live = store.connectionState.isLive
        let byId = Dictionary(p.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let rows = store.peerTabOrder.compactMap { byId[$0] }
            .filter { !onlyFlagged || flags.reason($0.id) != nil }
        let shown = Set(rows.map(\.id))

        struct Item {
            let row: ComputerRow
            let parentLane: UInt64?
            /// Each once, oldest first.
            let checkpoints: [CheckpointRow]
            let state: LoadState<[CheckpointRow]>?
        }
        var items: [Item] = []
        for row in rows {
            let state = store.checkpointsByComputer[row.id]
            // A fork is drawn from the lane that holds the checkpoint it was made from, walking up
            // from the computer it was forked from.
            let parentLane = ForkSource.lane(
                parentComputer: row.parentComputer, parentCheckpoint: row.parentCheckpoint, of: row.id, shown: shown,
                parentOf: { byId[$0]?.parentComputer },
                holds: { lane, cp in store.checkpointsByComputer[lane]?.value?.contains { $0.id == cp } == true })
            var seen = Set<UInt64>()
            let list = (state?.value ?? [])
                .filter { seen.insert($0.id).inserted }
                // The checkpoint a fork was made from is drawn on the computer it belongs to.
                .filter { parentLane == nil || $0.id != row.parentCheckpoint }
                .sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
            items.append(Item(row: row, parentLane: parentLane, checkpoints: list, state: state))
        }

        // The columns of the axis: one per moment, and one more per checkpoint a computer took
        // at the same moment as another of its own.
        struct Column: Hashable, Comparable {
            let ns: Int64
            let rank: Int
            static func < (a: Column, b: Column) -> Bool { (a.ns, a.rank) < (b.ns, b.rank) }
        }
        var columnOf: [TimelineNodeKey: Column] = [:]
        var columns = Set<Column>()
        for item in items {
            var lastNs: Int64?
            var rank = 0
            for cp in item.checkpoints {
                rank = cp.createdAtNs == lastNs ? rank + 1 : 0
                lastNs = cp.createdAtNs
                let column = Column(ns: cp.createdAtNs, rank: rank)
                columnOf[TimelineNodeKey(lane: item.row.id, checkpoint: cp.id)] = column
                columns.insert(column)
            }
        }
        let sorted = columns.sorted()
        let axis = TimelineAxis(times: sorted.map(\.ns), viewportWidth: viewportWidth)
        var xOf: [Column: CGFloat] = [:]
        for (column, x) in zip(sorted, axis.positions) { xOf[column] = x }
        width = axis.width
        ticks = axis.ticks
        let endX = width - TimelineLayout.tailEndPad

        // First pass: each lane's rows and its checkpoints placed. The line of a lane runs from
        // the checkpoint the computer is at back along the parents; any other checkpoint is one
        // it went back from, and sits raised above the line, each branch it left on a row of its
        // own wherever two would overlap.
        struct Placed {
            let item: Item
            let top: CGFloat
            let height: CGFloat
            let lineY: CGFloat
            let nodes: [Node]
            let parents: [UInt64: UInt64]
            let head: UInt64?
            /// The newest checkpoint on the line, when the computer names none it is at.
            let lineEnd: UInt64?
        }
        var placed: [Placed] = []
        var top: CGFloat = 0
        for item in items {
            let row = item.row
            let inLane = Dictionary(item.checkpoints.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var parents: [UInt64: UInt64] = [:]
            for cp in item.checkpoints { if let parent = cp.parent { parents[cp.id] = parent } }

            var start: UInt64?
            var head: UInt64?
            if let last = row.lastCheckpoint, inLane[last] != nil {
                start = last
                head = last
                heads.heads[row.id] = last
            } else if row.lastCheckpoint != nil, row.lastCheckpoint == row.parentCheckpoint {
                // A fork at the checkpoint it was made from: its line is the fork's own start.
                start = nil
            } else if let remembered = heads.heads[row.id], inLane[remembered] != nil {
                // A checkpoint named that the list read does not hold yet: the line stays where
                // it was until the list catches up, so what a restore left stays raised.
                start = remembered
            } else {
                // No checkpoint named, or one the list read does not hold yet: the newest read
                // stands for it until the list catches up, so the line does not jump meanwhile.
                start = item.checkpoints.max { $0.id < $1.id }?.id
            }
            var onLine = Set<UInt64>()
            var walk = start
            while let id = walk, inLane[id] != nil, onLine.insert(id).inserted {
                walk = parents[id]
            }

            func xOfCheckpoint(_ id: UInt64) -> CGFloat {
                columnOf[TimelineNodeKey(lane: row.id, checkpoint: id)].flatMap { xOf[$0] } ?? TimelineLayout.leftPad
            }
            // Each branch left by a restore: from a leaf back to where it leaves the line, or
            // another branch. Branches take the lowest raised row they do not overlap on.
            var levelOf: [UInt64: Int] = [:]
            var rowEnds: [CGFloat] = []
            let raisedParents = Set(item.checkpoints.filter { !onLine.contains($0.id) }.compactMap(\.parent))
            let leaves = item.checkpoints.filter { !onLine.contains($0.id) && !raisedParents.contains($0.id) }
            for leaf in leaves {
                var path: [UInt64] = []
                var current: UInt64? = leaf.id
                while let c = current, inLane[c] != nil, !onLine.contains(c), levelOf[c] == nil, !path.contains(c) {
                    path.append(c)
                    current = parents[c]
                }
                guard !path.isEmpty else { continue }
                let xs = path.map(xOfCheckpoint)
                let attachX = current.flatMap { inLane[$0] != nil ? xOfCheckpoint($0) : nil } ?? ((xs.min() ?? 0) - 12)
                let low = min(attachX, xs.min() ?? attachX)
                let high = xs.max() ?? attachX
                var level = rowEnds.firstIndex { $0 + 14 < low } ?? rowEnds.count
                if level == rowEnds.count { rowEnds.append(high) } else { rowEnds[level] = high }
                level += 1
                for c in path { levelOf[c] = level }
            }
            let levels = CGFloat(rowEnds.count)
            let height = TimelineLayout.laneHeight + TimelineLayout.raise * levels
            let lineY = top + TimelineLayout.lineOffset + TimelineLayout.raise * levels
            let nodes = item.checkpoints.map { cp -> Node in
                let key = TimelineNodeKey(lane: row.id, checkpoint: cp.id)
                let level = CGFloat(onLine.contains(cp.id) ? 0 : levelOf[cp.id] ?? 1)
                return Node(
                    key: key, point: CGPoint(x: xOfCheckpoint(cp.id), y: lineY - TimelineLayout.raise * level),
                    trigger: cp.trigger, name: cp.label.flatMap { $0.isEmpty ? nil : $0 },
                    createdAtNs: cp.createdAtNs, isHead: head == cp.id, isRaised: level > 0)
            }
            for node in nodes { nodesByKey[node.key] = node }
            placed.append(Placed(
                item: item, top: top, height: height, lineY: lineY, nodes: nodes, parents: parents, head: head,
                lineEnd: head == nil ? start : nil))
            top += height
        }

        // Second pass: where each line starts, the lines between checkpoints, forks and gaps.
        for (index, lanePlaced) in placed.enumerated() {
            let item = lanePlaced.item
            let row = item.row
            let lineY = lanePlaced.lineY
            let firstX = lanePlaced.nodes.first?.point.x
            var originX = firstX ?? TimelineLayout.leftPad
            if let parent = row.parentCheckpoint {
                if let parentLane = item.parentLane,
                   let source = nodesByKey[TimelineNodeKey(lane: parentLane, checkpoint: parent)] {
                    originX = source.point.x
                    connectorInto[row.id] = connectors.count
                    connectors.append(Connector(
                        source: source.key, lane: row.id, from: source.point, to: CGPoint(x: source.point.x, y: lineY)))
                } else {
                    originX = max((firstX ?? TimelineLayout.leftPad + TimelineLayout.originLead) - TimelineLayout.originLead, 6)
                    origins.append(Origin(lane: row.id, point: CGPoint(x: originX, y: lineY), parent: parent))
                }
            }

            for node in lanePlaced.nodes {
                let parent = lanePlaced.parents[node.checkpoint]
                let edge: Edge?
                if let parent, let from = nodesByKey[TimelineNodeKey(lane: row.id, checkpoint: parent)] {
                    edge = Edge(to: node.key, from: from.point, end: node.point, fromCheckpoint: parent, fromKey: from.key)
                } else if originX < node.point.x - 1 {
                    // From the start of the line: the checkpoint the computer was forked from,
                    // when it is the parent, or a parent not known.
                    let fromFork = parent != nil && parent == row.parentCheckpoint
                    edge = Edge(
                        to: node.key, from: CGPoint(x: originX, y: lineY), end: node.point,
                        fromCheckpoint: fromFork ? parent : nil, fromKey: nil)
                } else {
                    edge = nil
                }
                if let edge {
                    edgeInto[node.key] = edges.count
                    edges.append(edge)
                }
            }

            let tailStart: CGFloat = if let head = lanePlaced.head ?? lanePlaced.lineEnd,
                                        let node = nodesByKey[TimelineNodeKey(lane: row.id, checkpoint: head)] {
                node.point.x
            } else {
                originX
            }
            var gapXs: [CGFloat] = []
            for ns in gaps.gaps(row.id, in: store) {
                let x = axis.x(ns, endX: endX).rounded()
                if gapXs.last != x { gapXs.append(x) }
            }
            // A gap before the line starts gets a faint lead into it, so no tick floats alone.
            let leadIn = gapXs.min().flatMap { $0 < originX - 1 ? $0 : nil }
            let state = item.state
            laneIndex[row.id] = index
            lanes.append(Lane(
                id: row.id, index: index, name: row.name, state: row.state, networkMode: row.networkMode,
                top: lanePlaced.top, height: lanePlaced.height, lineY: lineY, originX: originX, tailStartX: tailStart,
                endX: endX, nodes: lanePlaced.nodes, parents: lanePlaced.parents, parentCheckpoint: row.parentCheckpoint,
                parentLane: item.parentLane, isConnected: connectorInto[row.id] != nil, gapXs: Array(Set(gapXs)).sorted(), leadInX: leadIn,
                checkpointCount: Set((state?.value ?? []).map(\.id)).count,
                checkpointsRead: state?.value != nil,
                checkpointsLoading: live && state?.value == nil && state?.error == nil && state?.unsupportedReason == nil,
                checkpointsFailed: state?.value == nil && (state?.error != nil || state?.unsupportedReason != nil)))
        }

        height = top + TimelineLayout.bottomPad
        var hasher = Hasher()
        for lane in lanes {
            hasher.combine(lane.id)
            hasher.combine(lane.parentLane)
            for node in lane.nodes { hasher.combine(node.checkpoint) }
        }
        signature = hasher.finalize()
    }

    func node(_ key: TimelineNodeKey) -> Node? { nodesByKey[key] }

    func lane(_ id: UInt64) -> Lane? { laneIndex[id].map { lanes[$0] } }

    func edge(into key: TimelineNodeKey) -> Edge? { edgeInto[key].map { edges[$0] } }

    func connector(into lane: UInt64) -> Connector? { connectorInto[lane].map { connectors[$0] } }

    /// The lanes whose rows cross `rangeY`.
    func lanes(in rangeY: ClosedRange<CGFloat>) -> ArraySlice<Lane> {
        let first = lanes.firstIndex { $0.bottom >= rangeY.lowerBound } ?? lanes.count
        let last = lanes.lastIndex { $0.top <= rangeY.upperBound } ?? -1
        return first <= last ? lanes[first...last] : []
    }

    /// What is under a point of the graph: a checkpoint, the line from one checkpoint to the
    /// next, or the line of what a computer does now.
    func target(at point: CGPoint) -> Target? {
        guard let lane = lanes.first(where: { point.y >= $0.top && point.y < $0.bottom }) else { return nil }
        let near = lane.nodes.min { hypot($0.point.x - point.x, $0.point.y - point.y) < hypot($1.point.x - point.x, $1.point.y - point.y) }
        if let near, hypot(near.point.x - point.x, near.point.y - point.y) <= TimelineLayout.hitRadius {
            return .node(near.key)
        }
        for node in lane.nodes {
            guard let edge = edge(into: node.key), edge.fromCheckpoint != nil else { continue }
            if abs(point.y - edge.end.y) <= 6, point.x > edge.from.x + max(edge.run, 7), point.x < edge.end.x - 7 {
                return .span(node.key)
            }
        }
        if abs(point.y - lane.lineY) <= 10, point.x > lane.tailStartX + 7, point.x <= lane.endX + 8 {
            return .tail(lane.id)
        }
        return nil
    }

    /// The computers `lane` was forked from, nearest first, as far as they are shown.
    func ancestors(of lane: UInt64) -> [UInt64] {
        var chain: [UInt64] = []
        var current = self.lane(lane)?.parentLane
        while let c = current, c != lane, !chain.contains(c) {
            chain.append(c)
            current = self.lane(c)?.parentLane
        }
        return chain
    }

    /// Whether `ancestor` is `checkpoint` or one it was taken after, along its computer's parents.
    func isAncestor(_ ancestor: UInt64, of checkpoint: UInt64, on lane: UInt64) -> Bool {
        guard let parents = self.lane(lane)?.parents else { return false }
        var current: UInt64? = checkpoint
        var steps = 0
        while let c = current, steps <= parents.count {
            if c == ancestor { return true }
            current = parents[c]
            steps += 1
        }
        return false
    }

    /// The receipt between two checkpoints: any two of one computer, older first, or from a
    /// checkpoint of a computer to one of a fork made from it, when the first is the checkpoint
    /// the fork was made from or one before it. nil for any other two.
    func span(_ a: TimelineNodeKey, _ b: TimelineNodeKey) -> TimelineSpan? {
        guard a != b, a.checkpoint != b.checkpoint, let na = node(a), let nb = node(b) else { return nil }
        if a.lane == b.lane {
            let (from, to) = (na.createdAtNs, a.checkpoint) <= (nb.createdAtNs, b.checkpoint) ? (a, b) : (b, a)
            return TimelineSpan(computer: a.lane, span: ReceiptSpan(from: from.checkpoint, to: to.checkpoint))
        }
        if forkSpanHolds(from: a, to: b) {
            return TimelineSpan(computer: b.lane, span: ReceiptSpan(from: a.checkpoint, to: b.checkpoint))
        }
        if forkSpanHolds(from: b, to: a) {
            return TimelineSpan(computer: a.lane, span: ReceiptSpan(from: b.checkpoint, to: a.checkpoint))
        }
        return nil
    }

    /// Whether `ancestor`, on a computer `fork` was forked from (or from a fork of it, and so
    /// on), is at or before the checkpoint that line of forks leaves its computer from.
    private func forkSpanHolds(from ancestor: TimelineNodeKey, to fork: TimelineNodeKey) -> Bool {
        var current = fork.lane
        var seen = Set<UInt64>()
        while seen.insert(current).inserted, let lane = self.lane(current),
              let parentLane = lane.parentLane, let forkPoint = lane.parentCheckpoint {
            if parentLane == ancestor.lane {
                return isAncestor(ancestor.checkpoint, of: forkPoint, on: parentLane)
            }
            current = parentLane
        }
        return false
    }

    /// The pieces of line from checkpoint `a` to a later checkpoint `b` that comes from it: back
    /// along `b`'s parents and up the forks to `a`. nil when `b` does not come from `a`.
    func trail(from a: TimelineNodeKey, to b: TimelineNodeKey) -> [TimelinePiece]? {
        var pieces: [TimelinePiece] = []
        var current = b
        var steps = 0
        while current != a, steps < 10_000 {
            steps += 1
            guard let index = edgeInto[current] else { break }
            pieces.append(.edge(index))
            let edge = edges[index]
            if let fromKey = edge.fromKey {
                current = fromKey
            } else if let lane = lane(current.lane), let parentLane = lane.parentLane,
                      let parent = lane.parentCheckpoint, edge.fromCheckpoint == parent,
                      let connector = connectorInto[current.lane] {
                pieces.append(.connector(connector))
                current = TimelineNodeKey(lane: parentLane, checkpoint: parent)
            } else {
                return nil
            }
        }
        return current == a ? pieces : nil
    }
}

/// A piece of line in a scene.
enum TimelinePiece: Equatable, Sendable {
    case edge(Int)
    case connector(Int)
}

// MARK: - Axis

/// Where each moment sits across the timeline. Every column gets at least `minStep`, so two
/// checkpoints never touch however close in time; what is left of the width is shared by time,
/// a long quiet stretch counting as no longer than `longestCountedStretch`. When the columns
/// need more than the width there is, the timeline is wider and scrolls.
struct TimelineAxis {
    let times: [Int64]
    let positions: [CGFloat]
    let width: CGFloat
    let ticks: [TimelineScene.Tick]

    init(times: [Int64], viewportWidth: CGFloat) {
        self.times = times
        let left = TimelineLayout.leftPad
        let steps = max(times.count - 1, 0)
        let needed = left + TimelineLayout.minStep * CGFloat(steps) + TimelineLayout.tailRoom
        width = max(viewportWidth, needed).rounded(.up)
        let right = width - TimelineLayout.tailRoom

        guard times.count > 1 else {
            positions = times.isEmpty ? [] : [left]
            ticks = times.first.map { [TimelineScene.Tick(x: left, text: Self.text(for: $0, after: nil))] } ?? []
            return
        }
        let stretches = zip(times, times.dropFirst()).map { Self.span($0, $1) / 1_000_000_000 }
        let counted = stretches.map { CGFloat(min(max($0, 0), TimelineLayout.longestCountedStretch)) }
        let total = counted.reduce(0, +)
        let spare = max(right - left - TimelineLayout.minStep * CGFloat(steps), 0)
        var x = left
        var placed = [left]
        for c in counted {
            x += TimelineLayout.minStep + (total > 0 ? spare * c / total : spare / CGFloat(steps))
            placed.append(x.rounded())
        }
        positions = placed

        var ticks: [TimelineScene.Tick] = []
        var lastX = -CGFloat.infinity
        var lastTime: Int64?
        for (time, x) in zip(times, placed) where x - lastX >= TimelineLayout.minTickSpacing {
            ticks.append(TimelineScene.Tick(x: x, text: Self.text(for: time, after: lastTime)))
            lastX = x
            lastTime = time
        }
        self.ticks = ticks
    }

    /// The x of any moment: between the two columns around it by its time, a little before the
    /// first, or on the line of what a computer does now after the last.
    func x(_ ns: Int64, endX: CGFloat) -> CGFloat {
        guard let first = times.first, let last = times.last, let firstX = positions.first,
              let lastX = positions.last
        else { return TimelineLayout.leftPad }
        if ns < first { return max(firstX - 10, 4) }
        if ns > last { return min(lastX + 16, endX - 10) }
        var low = 0
        var high = times.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if times[mid] <= ns { low = mid } else { high = mid }
        }
        guard times[high] > times[low] else { return positions[low] }
        let part = CGFloat(Self.span(times[low], ns) / Self.span(times[low], times[high]))
        return positions[low] + (positions[high] - positions[low]) * part
    }

    /// `to - from` in nanoseconds. Two times an engine sends may lie further apart than an
    /// `Int64` holds, about 292 years: such a difference is taken in `Double`, which never traps.
    static func span(_ from: Int64, _ to: Int64) -> Double {
        let (difference, overflow) = to.subtractingReportingOverflow(from)
        return overflow ? Double(to) - Double(from) : Double(difference)
    }

    /// `14:05`, or `Nov 30` when the day changed since the tick before.
    static func text(for ns: Int64, after previous: Int64?) -> String {
        let date = TimelineTime.date(ns)
        let calendar = Calendar.current
        let sameDay = previous.map { calendar.isDate(TimelineTime.date($0), inSameDayAs: date) }
            ?? calendar.isDateInToday(date)
        return sameDay
            ? date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
            : date.formatted(.dateTime.month(.abbreviated).day())
    }
}

enum TimelineTime {
    static func date(_ ns: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ns) / 1_000_000_000)
    }

    static func text(_ ns: Int64) -> String {
        date(ns).formatted(date: .abbreviated, time: .shortened)
    }
}

extension CheckpointTrigger {
    var title: String {
        switch self {
        case .asked: "Asked"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}

// MARK: - Body

/// The time axis, pinned, over the left column and the graph, which scroll together; the bar of
/// a receipt being picked above them while one is.
private struct TimelineBody: View {
    let store: SiloStore
    let scene: TimelineScene
    let flags: OverviewFlags
    let railWidth: CGFloat
    let graphWidth: CGFloat
    let setGraphWidth: (CGFloat) -> Void

    /// The pick and the receipt being picked, each kept with the history it was made in: a new
    /// history numbers its computers and checkpoints from 1 again, so a pick of the one before
    /// is read as none, even where the numbers match.
    @State private var picked = HistoryPick<TimelineSelection>()
    @State private var comparing = HistoryPick<TimelineCompare>()
    /// What the card of the picked checkpoint shows. While it asks for a name or a
    /// confirmation, the keys belong to it.
    @State private var cardStep = TimelineCardStep.actions
    /// The checkpoints a receipt being picked cannot end on, worked out once per first
    /// checkpoint and per change of what is shown.
    @State private var ineligible: Set<TimelineNodeKey> = []
    @State private var viewport = TimelineViewport()
    @State private var horizontal = ScrollPosition(edge: .trailing)
    @State private var vertical = ScrollPosition(edge: .top)
    @FocusState private var focused: Bool

    @Environment(\.palette) private var palette

    private var contentHeight: CGFloat { max(scene.height, viewport.height) }

    private var history: String? { store.projection?.history }

    private var selection: TimelineSelection? {
        get { picked.value(in: history) }
        nonmutating set { picked.set(newValue, in: history) }
    }

    private var compare: TimelineCompare? {
        get { comparing.value(in: history) }
        nonmutating set { comparing.set(newValue, in: history) }
    }

    private var selectionBinding: Binding<TimelineSelection?> {
        Binding(get: { selection }, set: { selection = $0 })
    }

    private var compareBinding: Binding<TimelineCompare?> {
        Binding(get: { compare }, set: { compare = $0 })
    }

    var body: some View {
        let contentHeight = contentHeight

        VStack(spacing: 0) {
            if compare != nil {
                TimelineCompareBar(scene: scene, compare: compareBinding, open: openCompare)
                Hairline()
            }
            HStack(spacing: 0) {
                SectionHeader("Computers")
                    .padding(.horizontal, 12)
                    .frame(width: railWidth, height: TimelineLayout.headerHeight)
                    .background(palette.plane)
                Hairline(vertical: true)
                TimelineAxisHeader(scene: scene, viewport: viewport)
                    .frame(maxWidth: .infinity)
            }
            .frame(height: TimelineLayout.headerHeight)
            Hairline()
            ScrollView(.vertical) {
                HStack(alignment: .top, spacing: 0) {
                    TimelineRail(store: store, scene: scene, flags: flags, selectedLane: selectedLane)
                        .frame(width: railWidth)
                    Hairline(vertical: true)
                        .frame(height: contentHeight)
                    TimelineGraph(
                        store: store, scene: scene, viewport: viewport, viewportWidth: graphWidth,
                        contentHeight: contentHeight, selection: selectionBinding, compare: compareBinding,
                        cardStep: $cardStep, position: $horizontal, focused: $focused)
                        .frame(maxWidth: .infinity)
                        .frame(height: contentHeight)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { setGraphWidth($0) }
                }
            }
            .scrollPosition($vertical)
            .onScrollGeometryChange(for: CGRect.self) { g in
                CGRect(origin: g.contentOffset, size: g.containerSize)
            } action: { _, frame in
                if viewport.y != frame.minY { viewport.y = frame.minY }
                if viewport.height != frame.height { viewport.height = frame.height }
            }
            .background(alignment: .topLeading) {
                HStack(spacing: 0) {
                    palette.plane.frame(width: railWidth)
                    Hairline(vertical: true)
                    TimelineCanvas(
                        scene: scene, viewport: viewport, viewportWidth: graphWidth, selection: selection, compare: compare,
                        dimmed: compare?.target == nil ? ineligible : [], focused: focused)
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            // While the card asks for a name or a confirmation, arrows and Return go to it.
            .onKeyPress(.leftArrow) { typing ? .ignored : step(columns: -1, lanes: 0) }
            .onKeyPress(.rightArrow) { typing ? .ignored : step(columns: 1, lanes: 0) }
            .onKeyPress(.upArrow) { typing ? .ignored : step(columns: 0, lanes: -1) }
            .onKeyPress(.downArrow) { typing ? .ignored : step(columns: 0, lanes: 1) }
            .onKeyPress(.return) { !typing && openPicked() ? .handled : .ignored }
            .onKeyPress(.escape) {
                if typing {
                    cardStep = .actions
                    focused = true
                } else if compare != nil {
                    compare = nil
                } else if selection != nil {
                    // The card goes, and with it any of its buttons that held the keys.
                    selection = nil
                    focused = true
                } else {
                    return .ignored
                }
                return .handled
            }
        }
        .siloAnimation(Motion.select, value: compare != nil)
        .onChange(of: scene.signature) {
            revalidate()
            computeIneligible()
        }
        .onChange(of: compare?.anchor) { computeIneligible() }
        .onChange(of: selection) { cardStep = .actions }
    }

    private var typing: Bool { cardStep != .actions }

    private func computeIneligible() {
        guard let anchor = compare?.anchor else {
            if !ineligible.isEmpty { ineligible = [] }
            return
        }
        ineligible = Set(scene.lanes.flatMap(\.nodes).map(\.key).filter { $0 != anchor && scene.span(anchor, $0) == nil })
    }

    private var selectedLane: UInt64? {
        switch selection {
        case .checkpoint(let key): key.lane
        case .lane(let id): id
        case nil: nil
        }
    }

    /// A pick, or a receipt being picked, whose checkpoints are no longer shown or no longer
    /// make a receipt ends.
    private func revalidate() {
        if case .checkpoint(let key)? = selection, scene.node(key) == nil { selection = nil }
        if case .lane(let id)? = selection, scene.lane(id) == nil { selection = nil }
        if let c = compare {
            if scene.node(c.anchor) == nil {
                compare = nil
            } else if let target = c.target, scene.span(c.anchor, target) == nil {
                compare?.target = nil
            }
        }
    }

    private func openCompare(_ span: TimelineSpan) {
        if store.openReceipt(computer: span.computer, span: span.span) { compare = nil }
    }

    private func openPicked() -> Bool {
        if let compare {
            guard let target = compare.target, let span = scene.span(compare.anchor, target) else { return false }
            openCompare(span)
            return true
        }
        switch selection {
        case .checkpoint(let key):
            return store.openReceipt(computer: key.lane, span: ReceiptSpan(endingAt: key.checkpoint))
        case .lane(let id):
            store.openComputer(id)
            return true
        case nil:
            return false
        }
    }

    // MARK: Keyboard

    /// Moves the pick: along a computer's checkpoints, or to the nearest checkpoint of the
    /// computer above or below. With nothing picked, the newest checkpoint is. While a receipt
    /// is being picked, the arrows move its second checkpoint among those it can end on.
    private func step(columns: Int, lanes: Int) -> KeyPress.Result {
        if compare != nil { return stepCompare(columns: columns, lanes: lanes) }

        let current: (lane: TimelineScene.Lane, x: CGFloat, index: Int?)?
        switch selection {
        case .checkpoint(let key):
            if let lane = scene.lane(key.lane), let node = scene.node(key) {
                current = (lane, node.point.x, lane.nodes.firstIndex { $0.key == key })
            } else {
                current = nil
            }
        case .lane(let id):
            current = scene.lane(id).map { ($0, $0.endX, nil) }
        case nil:
            current = nil
        }

        guard let current else {
            let newest = scene.lanes.flatMap(\.nodes).max { ($0.createdAtNs, $0.checkpoint) < ($1.createdAtNs, $1.checkpoint) }
            if let newest {
                pick(.checkpoint(newest.key), at: newest.point)
            } else if let first = scene.lanes.first {
                pick(.lane(first.id), at: CGPoint(x: first.endX, y: first.lineY))
            } else {
                return .ignored
            }
            return .handled
        }

        if columns != 0 {
            let nodes = current.lane.nodes
            let next: Int? = if let index = current.index {
                nodes.indices.contains(index + columns) ? index + columns : nil
            } else {
                columns < 0 ? nodes.indices.last : nil
            }
            if let next {
                pick(.checkpoint(nodes[next].key), at: nodes[next].point)
            } else if columns > 0, current.index != nil {
                pick(.lane(current.lane.id), at: CGPoint(x: current.lane.endX, y: current.lane.lineY))
            }
            return .handled
        }

        let target = current.lane.index + lanes
        guard scene.lanes.indices.contains(target) else { return .handled }
        let lane = scene.lanes[target]
        if current.index != nil, let nearest = lane.nodes.min(by: { abs($0.point.x - current.x) < abs($1.point.x - current.x) }) {
            pick(.checkpoint(nearest.key), at: nearest.point)
        } else {
            pick(.lane(lane.id), at: CGPoint(x: lane.endX, y: lane.lineY))
        }
        return .handled
    }

    private func stepCompare(columns: Int, lanes: Int) -> KeyPress.Result {
        guard let c = compare, let from = scene.node(c.target ?? c.anchor), let lane = scene.lane(from.key.lane) else {
            return .ignored
        }
        let valid = { (node: TimelineScene.Node) in scene.span(c.anchor, node.key) != nil }
        var next: TimelineScene.Node?
        if columns != 0 {
            let others = lane.nodes.filter { valid($0) && ($0.point.x - from.point.x) * CGFloat(columns) > 0 }
            next = others.min { abs($0.point.x - from.point.x) < abs($1.point.x - from.point.x) }
        } else {
            var index = lane.index + lanes
            while scene.lanes.indices.contains(index), next == nil {
                next = scene.lanes[index].nodes.filter(valid)
                    .min { abs($0.point.x - from.point.x) < abs($1.point.x - from.point.x) }
                index += lanes
            }
        }
        if let next {
            compare?.target = next.key
            reveal(next.point)
        }
        return .handled
    }

    /// Picks, and scrolls what is picked into view both ways.
    private func pick(_ new: TimelineSelection, at point: CGPoint) {
        selection = new
        reveal(point)
    }

    private func reveal(_ point: CGPoint) {
        if point.x < viewport.x + 40 || point.x > viewport.x + graphWidth - 40 {
            horizontal.scrollTo(x: max(min(point.x - graphWidth / 2, scene.width - graphWidth), 0))
        }
        let height = viewport.height
        if height > 0, point.y - 30 < viewport.y || point.y + 40 > viewport.y + height {
            vertical.scrollTo(y: max(min(point.y - height / 2, contentHeight - height), 0))
        }
    }
}

/// The times over the graph, following it as it scrolls sideways.
private struct TimelineAxisHeader: View {
    let scene: TimelineScene
    let viewport: TimelineViewport

    @Environment(\.palette) private var palette

    var body: some View {
        let offset = viewport.x
        let ticks = scene.ticks
        let color = palette.ink2
        Canvas { context, size in
            for tick in ticks {
                let x = tick.x - offset
                guard x > -60, x < size.width + 60 else { continue }
                context.draw(
                    Text(verbatim: tick.text).font(.siloMono(.caption)).foregroundStyle(color),
                    at: CGPoint(x: x, y: size.height / 2), anchor: .center)
            }
        }
        .background(palette.canvas)
        .clipped()
        .accessibilityHidden(true)
    }
}

// MARK: - Left column

/// One row per computer, level with its line: its state, its name (a click opens it live), its
/// network mode, and how many checkpoints it has.
private struct TimelineRail: View {
    let store: SiloStore
    let scene: TimelineScene
    let flags: OverviewFlags
    let selectedLane: UInt64?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(scene.lanes) { lane in
                TimelineLaneCell(
                    store: store, lane: lane, flag: flags.reason(lane.id), selected: lane.id == selectedLane)
            }
            Spacer(minLength: 0)
        }
    }
}

private struct TimelineLaneCell: View {
    let store: SiloStore
    let lane: TimelineScene.Lane
    let flag: String?
    let selected: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        Button {
            store.openComputer(lane.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    ComputerStatusMark(state: lane.state)
                    Text(verbatim: lane.name)
                        .font(.silo(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let flag {
                        Circle()
                            .fill(palette.amber)
                            .frame(width: 6, height: 6)
                            .help(flag)
                    }
                }
                HStack(spacing: 6) {
                    NetworkModeBadge(mode: lane.networkMode, compact: true)
                    // The line drawn from the checkpoint a fork was made from says where it
                    // came from; a fork with no such line says it here.
                    if let parent = lane.parentCheckpoint,
                       let label = ForkSource.originLabel(parentCheckpoint: parent, connected: lane.isConnected) {
                        Text(verbatim: label)
                            .font(.siloMono(.small))
                            .foregroundStyle(palette.ink2)
                            .lineLimit(1)
                            .help("Forked from checkpoint #\(parent)")
                    }
                    Spacer(minLength: 0)
                    count
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .buttonStyle(OverviewRowButtonStyle(selected: selected))
        .focusEffectDisabled()
        .frame(height: lane.height)
        .overlay(alignment: .bottom) { Hairline(color: palette.line.opacity(0.5)) }
        .help("Open \(lane.name)")
        .accessibilityLabel(accessibilityText)
        .accessibilityHint("Opens the computer live")
    }

    private var accessibilityText: String {
        var parts = [lane.name, lane.state.title, "network \(lane.networkMode.title.lowercased())"]
        if lane.checkpointsRead { parts.append(lane.checkpointCount == 1 ? "1 checkpoint" : "\(lane.checkpointCount) checkpoints") }
        if let flag { parts.append(flag) }
        return parts.joined(separator: ", ")
    }

    /// How many checkpoints the computer has: the timeline's checkpoint mark and the number.
    @ViewBuilder private var count: some View {
        if lane.checkpointsFailed {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.ink2)
                .help("Checkpoints could not be read")
        } else if lane.checkpointsLoading {
            BusySpinner(size: 9, color: palette.ink2)
                .help("Reading checkpoints")
        } else if lane.checkpointsRead {
            HStack(spacing: 4) {
                Circle()
                    .fill(palette.ink2)
                    .frame(width: 5, height: 5)
                Text(verbatim: "\(lane.checkpointCount)")
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                    .monospacedDigit()
            }
            .fixedSize()
            .help(lane.checkpointCount == 1 ? "1 checkpoint" : "\(lane.checkpointCount) checkpoints")
        }
    }
}

// MARK: - Graph

/// What takes the pointer over the graph: hover, clicks, the card of the picked checkpoint, the
/// pulsing end of a computer changing state. The canvas behind it draws the lines. Its body reads
/// nothing of the viewport: the parts that follow the scrolling and the pointer are views of
/// their own, so scrolling never builds it again.
private struct TimelineGraph: View {
    let store: SiloStore
    let scene: TimelineScene
    let viewport: TimelineViewport
    let viewportWidth: CGFloat
    let contentHeight: CGFloat
    @Binding var selection: TimelineSelection?
    @Binding var compare: TimelineCompare?
    @Binding var cardStep: TimelineCardStep
    @Binding var position: ScrollPosition
    var focused: FocusState<Bool>.Binding

    var body: some View {
        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                TimelineHitSurface(
                    scene: scene, viewport: viewport, contentHeight: contentHeight, compare: compare,
                    click: click(at:))
                transitionMarks
                TimelineCardLayer(
                    store: store, scene: scene, viewport: viewport, viewportWidth: viewportWidth,
                    contentHeight: contentHeight, selection: $selection, compare: $compare, cardStep: $cardStep,
                    focused: focused)
            }
            .frame(width: scene.width, height: contentHeight, alignment: .topLeading)
        }
        .scrollPosition($position)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, new in
            if viewport.x != new { viewport.x = new }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Timeline")
        .accessibilityChildren {
            ForEach(scene.lanes) { lane in
                ForEach(lane.nodes) { node in
                    Button {
                        selection = .checkpoint(node.key)
                    } label: {
                        Text(verbatim: "\(lane.name), checkpoint \(node.checkpoint), \(node.trigger.title), \(TimelineTime.text(node.createdAtNs))")
                    }
                }
            }
        }
    }

    /// The pulsing end of the line of a computer whose state is changing. A view of its own, so
    /// it can move without the canvas drawing again.
    private var transitionMarks: some View {
        ForEach(scene.lanes.filter { $0.state.isTransitional }) { lane in
            ComputerStatusMark(state: lane.state)
                .position(x: lane.endX, y: lane.lineY)
                .allowsHitTesting(false)
        }
    }

    private func click(at point: CGPoint) {
        focused.wrappedValue = true
        let target = scene.target(at: point)

        if let current = compare {
            // Only a checkpoint answers a click while a receipt is being picked: the first one
            // gives the pick up, one the receipt can end on ends it, any other is left alone.
            guard case .node(let key)? = target else { return }
            if key == current.anchor {
                compare = nil
            } else if scene.span(current.anchor, key) != nil {
                compare?.target = key
            }
            return
        }

        // The second click of a double click on a checkpoint opens the receipt ending there.
        if case .node(let key)? = target, (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
            store.openReceipt(computer: key.lane, span: ReceiptSpan(endingAt: key.checkpoint))
            return
        }

        switch target {
        case .node(let key):
            selection = selection == .checkpoint(key) ? nil : .checkpoint(key)
        case .span(let key):
            if let span = scene.edge(into: key)?.span {
                store.openReceipt(computer: span.computer, span: span.span)
            }
        case .tail(let id):
            store.openComputer(id)
        case nil:
            selection = nil
        }
    }
}

/// The surface of the graph that takes hover and clicks. It reads what the pointer is on, so a
/// change of it builds this view again and nothing else of the graph.
private struct TimelineHitSurface: View {
    let scene: TimelineScene
    let viewport: TimelineViewport
    let contentHeight: CGFloat
    let compare: TimelineCompare?
    let click: @MainActor (CGPoint) -> Void

    var body: some View {
        Color.clear
            .frame(width: scene.width, height: contentHeight)
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point):
                    let target = scene.target(at: point)
                    if target != viewport.hovered { viewport.hovered = target }
                case .ended:
                    viewport.hovered = nil
                }
            }
            .onTapGesture(coordinateSpace: .local) { point in
                click(point)
            }
            // The pointing hand over what a click acts on, as over a link.
            .pointerStyle(clickable ? .link : .default)
    }

    /// Whether a click acts on what the pointer is on: anything that lights, except while a
    /// receipt is being picked, when only its first checkpoint and those it can end on answer.
    private var clickable: Bool {
        guard let hovered = viewport.hovered else { return false }
        guard let compare else { return true }
        guard case .node(let key) = hovered else { return false }
        return key == compare.anchor || scene.span(compare.anchor, key) != nil
    }
}

/// The card of the picked checkpoint: under it, or over it near the bottom, kept inside what
/// shows. It follows the checkpoint sideways, and hides while the checkpoint is scrolled out of
/// view. It reads where the graph is scrolled, so scrolling builds this view again and nothing
/// else of the graph.
private struct TimelineCardLayer: View {
    @FocusedValue(\.timelineCardHasFocus) private var cardHasFocus

    let store: SiloStore
    let scene: TimelineScene
    let viewport: TimelineViewport
    let viewportWidth: CGFloat
    let contentHeight: CGFloat
    @Binding var selection: TimelineSelection?
    @Binding var compare: TimelineCompare?
    @Binding var cardStep: TimelineCardStep
    var focused: FocusState<Bool>.Binding

    var body: some View {
        let shown = shownNode
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: 0, height: 0)
            if let node = shown, let history = store.projection?.history {
                card(node, history: history)
            }
        }
        // A card scrolled out of view gives up its name field or confirmation. The keys come
        // back to the timeline only when the card held them, never from a panel on top.
        .onChange(of: shown != nil) { _, shows in
            if !shows, cardStep != .actions {
                cardStep = .actions
                if cardHasFocus == true { focused.wrappedValue = true }
            }
        }
    }

    private var cardWidth: CGFloat {
        min(392, max(viewportWidth - 16, 240))
    }

    /// The picked checkpoint while its card shows: it is in view sideways, and its row is within
    /// what shows of the timeline's height.
    private var shownNode: TimelineScene.Node? {
        guard compare == nil, case .checkpoint(let key)? = selection, let node = scene.node(key) else { return nil }
        let left = viewport.x
        let inHeight = viewport.height <= 0
            || (node.point.y >= viewport.y - 20 && node.point.y <= viewport.y + viewport.height + 20)
        let shows = node.point.x >= left - 4 && node.point.x <= left + viewportWidth + 4 && inHeight
        return shows ? node : nil
    }

    /// The card of `node`, picked in `history`: a card of another history is another card, with
    /// nothing typed in it.
    private func card(_ node: TimelineScene.Node, history: String) -> some View {
        let left = viewport.x
        let width = cardWidth
        let low = left + width / 2 + 8
        let high = left + viewportWidth - width / 2 - 8
        let center = high >= low ? min(max(node.point.x, low), high) : left + viewportWidth / 2
        let below = node.point.y + 14 + TimelineLayout.cardRoom <= contentHeight
        return Color.clear
            .frame(width: 1, height: 1)
            .overlay(alignment: below ? .top : .bottom) {
                TimelineCheckpointCard(
                    store: store, node: node, history: history, selection: $selection, compare: $compare,
                    step: $cardStep, focused: focused)
                    .frame(width: width)
                    .padding(below ? .top : .bottom, 14)
                    .id(TimelineCardIdentity(history: history, key: node.key))
            }
            .offset(x: center, y: node.point.y)
    }
}

// MARK: - Canvas

/// What the pointer, the pick and a receipt being picked light.
struct TimelinePaintState: Equatable {
    var hovered: TimelineScene.Target?
    var selected: TimelineNodeKey?
    var selectedLane: UInt64?
    var anchor: TimelineNodeKey?
    var target: TimelineNodeKey?
    /// The pieces of line of the receipt being picked, or of the one a click would end on.
    var trail: [TimelinePiece] = []
    var dimmed: Set<TimelineNodeKey> = []
    /// The ring round the whole pane: Tab reached the timeline.
    var focused = false
    /// The ring round the selected checkpoint: Tab reached the timeline with it picked.
    var selectionFocused = false

    var hoveredNode: TimelineNodeKey? {
        if case .node(let key)? = hovered { return key }
        return nil
    }
}

/// The paint state last worked out and what it was worked out from. Following a receipt's trail
/// walks the graph, so it is done once per change of what lights, never per frame drawn.
@MainActor
final class TimelinePaintCache {
    struct Key: Equatable {
        let generation: Int
        let selection: TimelineSelection?
        let compare: TimelineCompare?
        let hovered: TimelineScene.Target?
        let dimmed: Set<TimelineNodeKey>
        let ring: Bool
        let selectionRing: Bool
    }

    private var key: Key?
    private var state = TimelinePaintState()

    func state(for key: Key, build: () -> TimelinePaintState) -> TimelinePaintState {
        if key == self.key { return state }
        state = build()
        self.key = key
        return state
    }
}

/// The canvas behind the graph, as large as what shows and never larger: it draws the part of
/// the timeline scrolled into view. This view works out what lights and reads only what the
/// pointer is on; the layer below it reads where the graph is scrolled, so scrolling draws again
/// without working anything out.
struct TimelineCanvas: View {
    let scene: TimelineScene
    let viewport: TimelineViewport
    /// The width of the graph on screen.
    let viewportWidth: CGFloat
    let selection: TimelineSelection?
    let compare: TimelineCompare?
    /// The checkpoints a receipt being picked cannot end on.
    let dimmed: Set<TimelineNodeKey>
    let focused: Bool

    @State private var cache = TimelinePaintCache()

    var body: some View {
        let hovered = viewport.hovered
        // While the keyboard moves focus, Tab reaching the timeline shows where the keys act: a
        // ring round the selected checkpoint when one is picked, else round the whole pane. A
        // click never draws either.
        let keyboard = KeyboardFocusTracker.shared.isKeyboardNavigating
        let cue = TimelineCanvas.focusCue(
            focused: focused, selection: selection, isKeyboardNavigating: keyboard,
            selectionInView: selectionInView(keyboard: keyboard))
        let key = TimelinePaintCache.Key(
            generation: scene.generation, selection: selection, compare: compare, hovered: hovered,
            dimmed: dimmed, ring: cue.pane, selectionRing: cue.checkpoint)
        let state = cache.state(for: key) { paintState(hovered: hovered, ring: cue.pane, selectionRing: cue.checkpoint) }
        TimelineCanvasLayer(scene: scene, state: state, viewport: viewport)
    }

    /// Whether the checkpoint picked is in the part of the graph on screen. Where the graph is
    /// scrolled is read only while the ring could go round that checkpoint, so scrolling works
    /// nothing out here otherwise.
    private func selectionInView(keyboard: Bool) -> Bool {
        guard focused, keyboard, case .checkpoint(let picked)? = selection, let node = scene.node(picked) else { return true }
        let visible = CGRect(x: viewport.x, y: viewport.y, width: viewportWidth, height: viewport.height)
        return TimelineCanvas.isInView(node.point, visible: visible)
    }

    /// Which keyboard focus ring the timeline draws: round the selected checkpoint, or round
    /// the whole pane when nothing or a computer is picked, or when the checkpoint picked is
    /// scrolled out of view, so the focus always shows. None unless the timeline has the focus
    /// and the person moves with the keyboard.
    static func focusCue(
        focused: Bool, selection: TimelineSelection?, isKeyboardNavigating: Bool, selectionInView: Bool = true
    ) -> (pane: Bool, checkpoint: Bool) {
        guard focused, isKeyboardNavigating else { return (false, false) }
        if case .checkpoint? = selection, selectionInView { return (false, true) }
        return (true, false)
    }

    /// Whether a checkpoint at `point` is in the part of the graph on screen, `visible`. A side
    /// not measured yet (0 or less) counts as showing it.
    static func isInView(_ point: CGPoint, visible: CGRect) -> Bool {
        let inWidth = visible.width <= 0 || (point.x >= visible.minX && point.x <= visible.maxX)
        let inHeight = visible.height <= 0 || (point.y >= visible.minY && point.y <= visible.maxY)
        return inWidth && inHeight
    }

    private func paintState(hovered: TimelineScene.Target?, ring: Bool, selectionRing: Bool) -> TimelinePaintState {
        var state = TimelinePaintState()
        state.hovered = hovered
        state.focused = ring
        state.selectionFocused = selectionRing
        switch selection {
        case .checkpoint(let key): state.selected = key
        case .lane(let id): state.selectedLane = id
        case nil: break
        }
        if let compare {
            state.anchor = compare.anchor
            state.target = compare.target
            let end: TimelineNodeKey? = compare.target ?? {
                if case .node(let key)? = hovered, scene.span(compare.anchor, key) != nil { return key }
                return nil
            }()
            if let end, let span = scene.span(compare.anchor, end) {
                // The receipt runs from the older checkpoint to the one that comes from it.
                let (fromKey, toKey) = span.span.from == compare.anchor.checkpoint ? (compare.anchor, end) : (end, compare.anchor)
                state.trail = scene.trail(from: fromKey, to: toKey) ?? []
            }
            state.dimmed = dimmed
        }
        return state
    }
}

/// Draws the paint state it is given where the graph is scrolled. Kept as simple as a canvas
/// can be: it runs on every frame of scrolling.
private struct TimelineCanvasLayer: View {
    let scene: TimelineScene
    let state: TimelinePaintState
    let viewport: TimelineViewport

    @Environment(\.palette) private var palette

    var body: some View {
        let offset = CGPoint(x: viewport.x, y: viewport.y)
        let painter = TimelinePainter(scene: scene, state: state, palette: palette)
        Canvas(rendersAsynchronously: false) { context, size in
            painter.draw(context, size: size, offset: offset)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Draws a scene, in the part of it scrolled into view. It holds values only.
private struct TimelinePainter {
    let scene: TimelineScene
    let state: TimelinePaintState
    let palette: Palette

    func draw(_ context: GraphicsContext, size: CGSize, offset: CGPoint) {
        let scale = max(context.environment.displayScale, 1)
        var context = context
        context.translateBy(x: -offset.x, y: -offset.y)
        let visible = CGRect(x: offset.x - 60, y: offset.y - 40, width: size.width + 120, height: size.height + 80)
        let lanes = scene.lanes(in: visible.minY...visible.maxY)

        drawGrid(context, lanes: lanes, visible: visible, scale: scale)
        drawWashes(context, scale: scale)
        drawConnectors(context, visible: visible, scale: scale)
        drawEdges(context, lanes: lanes, scale: scale)
        drawTails(context, lanes: lanes, scale: scale)
        drawTrail(context, scale: scale)
        drawGaps(context, lanes: lanes, visible: visible, scale: scale)
        drawNodes(context, lanes: lanes, visible: visible, scale: scale)
        drawText(context, lanes: lanes, visible: visible)

        if state.focused {
            var ring = context
            ring.translateBy(x: offset.x, y: offset.y)
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
            ring.stroke(Path(rect), with: .color(palette.focusRing), lineWidth: Metrics.focusRingWidth)
        }
    }

    private func y(_ value: CGFloat, _ scale: CGFloat) -> CGFloat {
        TimelineLayout.crisp(value, width: TimelineLayout.lineWidth, scale: scale)
    }

    // MARK: Paths

    /// The line into a checkpoint from its parent: straight along a row, or rising off the line
    /// to the row of a checkpoint the computer went back from.
    private func path(of edge: TimelineScene.Edge, scale: CGFloat) -> Path {
        let from = CGPoint(x: edge.from.x, y: y(edge.from.y, scale))
        let end = CGPoint(x: edge.end.x, y: y(edge.end.y, scale))
        var path = Path()
        path.move(to: from)
        if from.y == end.y {
            path.addLine(to: end)
        } else {
            let run = edge.run
            path.addCurve(
                to: CGPoint(x: from.x + run, y: end.y),
                control1: CGPoint(x: from.x + run / 2, y: from.y),
                control2: CGPoint(x: from.x + run / 2, y: end.y))
            path.addLine(to: end)
        }
        return path
    }

    /// From a checkpoint straight down (or up) to the fork made from it, then onto its line.
    private func path(of connector: TimelineScene.Connector, scale: CGFloat) -> Path {
        let x = TimelineLayout.crisp(connector.from.x, width: TimelineLayout.lineWidth, scale: scale)
        let endY = y(connector.to.y, scale)
        let startY = y(connector.from.y, scale)
        let down: CGFloat = endY >= startY ? 1 : -1
        let r = min(TimelineLayout.elbow, abs(endY - startY) / 2)
        var path = Path()
        path.move(to: CGPoint(x: x, y: startY + down * TimelineLayout.nodeSize / 2))
        path.addLine(to: CGPoint(x: x, y: endY - down * r))
        path.addQuadCurve(to: CGPoint(x: x + r, y: endY), control: CGPoint(x: x, y: endY))
        return path
    }

    private func path(of piece: TimelinePiece, scale: CGFloat) -> Path {
        switch piece {
        case .edge(let i): path(of: scene.edges[i], scale: scale)
        case .connector(let i): path(of: scene.connectors[i], scale: scale)
        }
    }

    // MARK: Grid and washes

    private func drawGrid(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, visible: CGRect, scale: CGFloat) {
        let hair = 1 / scale
        let bottom = scene.lanes.last?.bottom ?? 0
        for tick in scene.ticks where tick.x >= visible.minX && tick.x <= visible.maxX {
            let x = (tick.x * scale).rounded() / scale
            context.fill(Path(CGRect(x: x, y: 0, width: hair, height: bottom)), with: .color(palette.line.opacity(0.5)))
        }
        for lane in lanes {
            let tailHovered = state.hovered == .tail(lane.id)
            if lane.id == state.selectedLane || tailHovered {
                let band = CGRect(x: lane.tailStartX, y: lane.lineY - 9, width: lane.endX - lane.tailStartX + 4, height: 18)
                context.fill(
                    Path(roundedRect: band, cornerRadius: 9, style: .continuous),
                    with: .color(lane.id == state.selectedLane ? palette.activeFill : palette.hover))
            }
            context.fill(
                Path(CGRect(x: visible.minX, y: lane.bottom - hair, width: visible.width, height: hair)),
                with: .color(palette.line.opacity(0.5)))
        }
    }

    /// The wash under the line the pointer is on, and under a receipt being picked.
    private func drawWashes(_ context: GraphicsContext, scale: CGFloat) {
        let style = StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round)
        if state.anchor == nil, case .span(let key)? = state.hovered, let edge = scene.edge(into: key) {
            context.stroke(path(of: edge, scale: scale), with: .color(palette.hover), style: style)
        }
        for piece in state.trail {
            context.stroke(path(of: piece, scale: scale), with: .color(palette.activeFill), style: style)
        }
    }

    // MARK: Lines

    private func drawConnectors(_ context: GraphicsContext, visible: CGRect, scale: CGFloat) {
        for connector in scene.connectors {
            let low = min(connector.from.y, connector.to.y)
            let high = max(connector.from.y, connector.to.y)
            guard high >= visible.minY, low <= visible.maxY,
                  connector.from.x >= visible.minX, connector.from.x <= visible.maxX
            else { continue }
            let lit = connector.lane == state.selectedLane || connector.source == state.selected
                || connector.lane == state.selected?.lane || state.hovered == .tail(connector.lane)
            context.stroke(
                path(of: connector, scale: scale), with: .color(lit ? palette.ink2 : palette.factRail),
                style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, lineCap: .round, lineJoin: .round))
        }
    }

    private func drawEdges(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, scale: CGFloat) {
        var lines = Path()
        var lit = Path()
        for lane in lanes {
            for node in lane.nodes {
                guard let edge = scene.edge(into: node.key) else { continue }
                if state.anchor == nil, state.hovered == .span(node.key) {
                    lit.addPath(path(of: edge, scale: scale))
                } else {
                    lines.addPath(path(of: edge, scale: scale))
                }
            }
        }
        let style = StrokeStyle(lineWidth: TimelineLayout.lineWidth, lineCap: .round, lineJoin: .round)
        context.stroke(lines, with: .color(palette.factRail), style: style)
        context.stroke(lit, with: .color(palette.ink), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

        // A fork whose parent checkpoint is on no computer shown: a dashed lead into its line.
        var leads = Path()
        for origin in scene.origins {
            let ly = y(origin.point.y, scale)
            leads.move(to: CGPoint(x: max(origin.point.x - TimelineLayout.originLead, 2), y: ly))
            leads.addLine(to: CGPoint(x: origin.point.x, y: ly))
        }
        context.stroke(leads, with: .color(palette.ink3), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, dash: [2, 3]))
    }

    /// What each computer does now, from the checkpoint it is at to the end of its line:
    /// emerald while it runs, muted while paused, ended by a cap while stopped, dashed while
    /// changing.
    private func drawTails(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, scale: CGFloat) {
        for lane in lanes {
            let ly = y(lane.lineY, scale)
            let fromNode = lane.nodes.contains { !$0.isRaised && $0.point.x == lane.tailStartX }
            let start = fromNode ? lane.tailStartX + TimelineLayout.nodeSize / 2 + 1 : lane.tailStartX
            var path = Path()
            path.move(to: CGPoint(x: start, y: ly))
            path.addLine(to: CGPoint(x: lane.endX, y: ly))
            switch lane.state {
            case .running:
                context.stroke(path, with: .color(palette.emerald), style: StrokeStyle(lineWidth: TimelineLayout.tailWidth))
                context.fill(Path(CGRect(x: lane.endX - 1, y: ly - 7, width: 2.5, height: 14)), with: .color(palette.emerald))
            case .paused:
                context.stroke(path, with: .color(palette.ink3), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth))
                for dx in [-3.0, 1.0] {
                    context.fill(Path(CGRect(x: lane.endX + dx, y: ly - 5, width: 1.5, height: 10)), with: .color(palette.ink2))
                }
            case .stopped:
                context.stroke(path, with: .color(palette.factRail), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth))
                context.fill(Path(CGRect(x: lane.endX - 0.75, y: ly - 5, width: 1.5, height: 10)), with: .color(palette.ink2))
            case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring, .notObserved:
                path = Path()
                path.move(to: CGPoint(x: start, y: ly))
                path.addLine(to: CGPoint(x: lane.endX - 8, y: ly))
                context.stroke(path, with: .color(palette.ink2), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, dash: [3, 3]))
            }
        }
    }

    /// The line of a receipt being picked, over the lines it follows.
    private func drawTrail(_ context: GraphicsContext, scale: CGFloat) {
        guard !state.trail.isEmpty else { return }
        var path = Path()
        for piece in state.trail { path.addPath(self.path(of: piece, scale: scale)) }
        context.stroke(path, with: .color(palette.ink), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
    }

    /// A gap in the record: an amber tick across the computer's line, where it fell in time.
    private func drawGaps(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, visible: CGRect, scale: CGFloat) {
        for lane in lanes {
            let ly = y(lane.lineY, scale)
            if let lead = lane.leadInX {
                var path = Path()
                path.move(to: CGPoint(x: lead, y: ly))
                path.addLine(to: CGPoint(x: lane.originX, y: ly))
                context.stroke(path, with: .color(palette.line), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, dash: [2, 3]))
            }
            for x in lane.gapXs where x >= visible.minX && x <= visible.maxX {
                let rect = CGRect(x: x - 1.25, y: ly - 7, width: 2.5, height: 14)
                context.fill(Path(rect.insetBy(dx: -1, dy: -1)), with: .color(palette.canvas))
                context.fill(Path(rect), with: .color(palette.amber))
            }
        }
    }

    // MARK: Checkpoints

    private func drawNodes(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, visible: CGRect, scale: CGFloat) {
        let width = TimelineLayout.lineWidth
        for lane in lanes {
            for node in lane.nodes where node.point.x >= visible.minX && node.point.x <= visible.maxX {
                let center = CGPoint(x: node.point.x, y: y(node.point.y, scale))
                let key = node.key
                let picked = key == state.selected || key == state.anchor || key == state.target
                let dimmed = state.dimmed.contains(key)
                var mark = context
                if dimmed { mark.opacity = 0.28 }

                if key == state.hoveredNode, !dimmed {
                    let halo = CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)
                    context.fill(Path(ellipseIn: halo), with: .color(palette.hover))
                }

                let ink = node.isRaised ? palette.ink2 : palette.ink
                switch node.trigger {
                case .asked:
                    // Asked for by someone: a solid checkpoint.
                    let side = TimelineLayout.nodeSize
                    let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                    mark.fill(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(palette.canvas))
                    mark.fill(Path(ellipseIn: rect), with: .color(picked ? palette.ink : ink))
                case .beforeRestore, .beforeDrop:
                    // Saved by Silo before a restore or a drop: a hollow diamond.
                    let half = TimelineLayout.nodeSize / 2 + 1
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: center.x, y: center.y - half))
                    diamond.addLine(to: CGPoint(x: center.x + half, y: center.y))
                    diamond.addLine(to: CGPoint(x: center.x, y: center.y + half))
                    diamond.addLine(to: CGPoint(x: center.x - half, y: center.y))
                    diamond.closeSubpath()
                    mark.fill(diamond, with: .color(picked ? palette.ink : palette.canvas))
                    mark.stroke(diamond, with: .color(picked ? palette.ink : palette.ink2), style: StrokeStyle(lineWidth: width, lineJoin: .miter))
                case .scheduled:
                    // Taken on a schedule: a small dot.
                    let side = TimelineLayout.scheduledSize + (picked ? 2 : 0)
                    let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                    mark.fill(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(palette.canvas))
                    mark.fill(Path(ellipseIn: rect), with: .color(picked ? palette.ink : palette.ink2))
                }

                if node.isHead {
                    // The checkpoint the computer is at now.
                    let ring = TimelineLayout.nodeSize + 7
                    let rect = CGRect(x: center.x - ring / 2, y: center.y - ring / 2, width: ring, height: ring)
                    mark.stroke(
                        Path(ellipseIn: rect), with: .color(lane.state == .running ? palette.emerald : palette.ink2),
                        lineWidth: 1.25)
                }
                if picked {
                    let ring = TimelineLayout.nodeSize + (node.isHead ? 13 : 7)
                    let rect = CGRect(x: center.x - ring / 2, y: center.y - ring / 2, width: ring, height: ring)
                    context.stroke(Path(ellipseIn: rect), with: .color(palette.focusRing), lineWidth: Metrics.focusRingWidth)
                    if state.selectionFocused, key == state.selected {
                        // The keyboard focus ring, a second ring clear of the selection's, so
                        // a selected checkpoint with the focus differs from one without it.
                        let outer = rect.insetBy(dx: -4, dy: -4)
                        context.stroke(Path(ellipseIn: outer), with: .color(palette.focusRing), lineWidth: Metrics.focusRingWidth)
                    }
                }
            }
        }
    }

    // MARK: Text

    /// The number of each checkpoint that has room, under it on the line and over it when
    /// raised, and the parent checkpoint of a fork whose parent is not shown. Lit checkpoints
    /// go first.
    private func drawText(_ context: GraphicsContext, lanes: ArraySlice<TimelineScene.Lane>, visible: CGRect) {
        let advance: CGFloat = 6.2
        for lane in lanes {
            // Numbers that would touch on one row: the first placed keeps its place.
            var taken: [CGFloat: [ClosedRange<CGFloat>]] = [:]
            let order = lane.nodes.filter { $0.point.x >= visible.minX && $0.point.x <= visible.maxX }.sorted { a, b in
                let la = a.key == state.selected || a.key == state.hoveredNode || a.key == state.target
                let lb = b.key == state.selected || b.key == state.hoveredNode || b.key == state.target
                return la != lb ? la : a.point.x > b.point.x
            }
            for node in order {
                let text = "#\(node.checkpoint)"
                let half = CGFloat(text.count) * advance / 2
                // Kept inside the graph when the checkpoint sits near its left edge.
                let x = max(node.point.x, half + 2)
                let span = (x - half - 3)...(x + half + 3)
                guard !(taken[node.point.y]?.contains { $0.overlaps(span) } ?? false) else { continue }
                taken[node.point.y, default: []].append(span)
                let lit = node.key == state.selected || node.key == state.hoveredNode || node.key == state.target
                    || node.key == state.anchor
                var label = context
                if state.dimmed.contains(node.key) { label.opacity = 0.28 }
                label.draw(
                    Text(verbatim: text).font(.siloMono(.caption, weight: lit ? .semibold : .regular))
                        .foregroundStyle(lit ? palette.ink : palette.ink2),
                    at: CGPoint(x: x, y: node.point.y + (node.isRaised ? -13 : 15)), anchor: .center)
            }
        }
        for origin in scene.origins where lanes.contains(where: { $0.id == origin.lane }) {
            context.draw(
                Text(verbatim: "from #\(origin.parent)").font(.siloMono(.caption)).foregroundStyle(palette.ink2),
                at: CGPoint(x: max(origin.point.x - TimelineLayout.originLead, 2), y: origin.point.y - 12), anchor: .leading)
        }
    }
}

// MARK: - Checkpoint card

/// Which card shows: one checkpoint, in one history.
private struct TimelineCardIdentity: Hashable {
    let history: String
    let key: TimelineNodeKey
}

/// The card of a picked checkpoint: what it is, and what can be done from it.
private struct TimelineCheckpointCard: View {
    let store: SiloStore
    let node: TimelineScene.Node
    /// The history the checkpoint was picked in, the only one a fork or a restore is sent in.
    let history: String
    @Binding var selection: TimelineSelection?
    @Binding var compare: TimelineCompare?
    @Binding var step: TimelineCardStep
    var focused: FocusState<Bool>.Binding

    @State private var forkName = ""
    /// The fork or the restore this card sent, kept per step so cancelling out of one never
    /// shows its spinner or failure in the other.
    @State private var forkMine: Submission?
    @State private var restoreMine: Submission?

    @Environment(\.palette) private var palette

    private var activeMine: Submission? {
        switch step {
        case .fork: forkMine
        case .restore: restoreMine
        case .actions: nil
        }
    }

    private var computer: UInt64 { node.key.lane }
    private var computerName: String {
        store.projection?.computer(computer)?.name ?? "Computer #\(computer)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            switch step {
            case .actions: actions
            case .fork: fork
            case .restore: restore
            }
        }
        .padding(10)
        .siloFloatingPanel()
        // Set while the keys are in the card, so the timeline knows to take them back when the
        // card goes.
        .focusedValue(\.timelineCardHasFocus, true)
        .siloAnimation(Motion.select, value: step)
        // The card closes once the shown step's fork or restore is done, and only if the
        // checkpoint is still the one picked; a failure of its operation is said in the card.
        .onChange(of: store.sent(activeMine)?.isDone == true) { _, done in
            guard done, selection == .checkpoint(node.key) else { return }
            selection = nil
            focused.wrappedValue = true
        }
        .onChange(of: step) {
            if store.sent(forkMine)?.isBusy != true { forkMine = nil }
            if store.sent(restoreMine)?.isBusy != true { restoreMine = nil }
        }
        .onChange(of: forkName) { forkMine = nil }
    }

    /// The card's own call for the step shown is under way, or the same fork or a restore of
    /// this computer sent from a card that has closed since.
    private var busy: Bool {
        if store.sent(activeMine)?.isBusy == true { return true }
        switch step {
        case .fork: return store.actions[.newComputer(name: trimmedName)] != nil
        case .restore: return store.underWay(.computer(computer), kind: .restoreCheckpoint) != nil
        case .actions: return false
        }
    }

    /// Why the shown step's call was not done, said in the card.
    @ViewBuilder private var problem: some View {
        if let text = store.sent(activeMine)?.text {
            Text(text)
                .font(.silo(.small))
                .foregroundStyle(palette.crimsonText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(node.checkpoint)")
                    .font(.siloMono(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                if let name = node.name {
                    Text(verbatim: name)
                        .font(.silo(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 4)
                IconButton(symbol: "xmark", title: "Close", compact: true) {
                    selection = nil
                    focused.wrappedValue = true
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    tags
                    Spacer(minLength: 4)
                    time
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) { tags }
                    time
                }
            }
        }
    }

    @ViewBuilder private var tags: some View {
        StatusBadge(text: node.trigger.title, mono: false)
        if node.isHead {
            StatusBadge(text: "Current", tone: .positive, mono: false)
                .help("The computer is at this checkpoint")
        }
        Text(verbatim: computerName)
            .font(.silo(.small))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    private var time: some View {
        Text(verbatim: TimelineTime.text(node.createdAtNs))
            .font(.siloMono(.small))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .fixedSize()
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                openButton
                Spacer(minLength: 4)
                secondaryButtons
            }
            VStack(alignment: .leading, spacing: 6) {
                openButton
                HStack(spacing: 6) { secondaryButtons }
            }
            VStack(alignment: .leading, spacing: 4) {
                openButton
                secondaryButtons
            }
        }
    }

    private var openButton: some View {
        ActionButton(title: "Open receipt #\(node.checkpoint)", role: .primary, size: .compact) {
            store.openReceipt(computer: computer, span: ReceiptSpan(endingAt: node.checkpoint))
        }
        .help("Double-click a checkpoint to open it")
    }

    @ViewBuilder private var secondaryButtons: some View {
        ActionButton(title: "Compare from here", role: .ghost, size: .compact) {
            compare = TimelineCompare(anchor: node.key)
            // The card goes; the keys go back to the timeline, where the arrows pick the second.
            focused.wrappedValue = true
        }
        .help("Pick a second checkpoint")
        ActionButton(title: "Fork…", role: .ghost, size: .compact) {
            step = .fork
        }
        ActionButton(title: "Restore #\(node.checkpoint)", role: .ghost, size: .compact) {
            step = .restore
        }
    }

    private var fork: some View {
        VStack(alignment: .leading, spacing: 8) {
            SiloTextField(
                placeholder: "Name of the new computer", text: $forkName, compact: true, focusOnAppear: true,
                onSubmit: submitFork)
            problem
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    step = .actions
                    focused.wrappedValue = true
                }
                .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, size: .compact, isBusy: busy) {
                    submitFork()
                }
                .disabled(trimmedName.isEmpty || !store.connectionState.isLive)
            }
        }
    }

    private var trimmedName: String {
        forkName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitFork() {
        let name = trimmedName
        guard !busy, !name.isEmpty else { return }
        forkMine.record(store.submit(.fork(computer: computer, checkpoint: node.checkpoint, name: name), history: history))
    }

    private var restore: some View {
        let kind = UserAction.Kind.restoreCheckpoint
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "Restore \(computerName) to #\(node.checkpoint)?")
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(2)
            if let consequence = kind.consequence {
                Text(consequence)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            problem
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    step = .actions
                    focused.wrappedValue = true
                }
                .keyboardShortcut(.cancelAction)
                ActionButton(title: "Restore", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: busy) {
                    guard !busy else { return }
                    restoreMine.record(store.submit(.restoreCheckpoint(computer: computer, checkpoint: node.checkpoint), history: history))
                }
                .disabled(!store.connectionState.isLive || (!busy && store.computerIsHeld(computer)))
            }
        }
    }
}

// MARK: - Compare bar

/// Above the timeline while a receipt is picked: which checkpoint it starts at, then the
/// receipt to open.
private struct TimelineCompareBar: View {
    let scene: TimelineScene
    @Binding var compare: TimelineCompare?
    let open: (TimelineSpan) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            if let compare, let target = compare.target, let span = scene.span(compare.anchor, target) {
                Text(verbatim: "Compare \(span.span.spanText)")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    self.compare = nil
                }
                .keyboardShortcut(.cancelAction)
                ActionButton(title: "Open receipt \(span.span.spanText)", role: .primary, size: .compact) {
                    open(span)
                }
            } else if let compare {
                Text(verbatim: "Pick a checkpoint to compare with #\(compare.anchor.checkpoint)")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    self.compare = nil
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, OverviewLayout.gutter)
        .frame(height: OverviewLayout.barHeight)
        .background(palette.plane)
    }
}

/// True while the keyboard focus is inside a checkpoint's card.
private struct TimelineCardHasFocusKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    fileprivate var timelineCardHasFocus: Bool? {
        get { self[TimelineCardHasFocusKey.self] }
        set { self[TimelineCardHasFocusKey.self] = newValue }
    }
}
