import SwiftUI
import AppKit

// MARK: - Overview

/// The asks that hold a computer back, while one waits, above a bar that switches between the
/// two ways to look at every computer: one branching timeline, or History.
struct OverviewTimelineView: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    /// What the pointer is on. It lives here and not in the store: moving the pointer changes
    /// nothing the rest of the app reads.
    @State private var hovered: OverviewTarget? = nil
    /// The computer whose row in the left column the pointer is on.
    @State private var hoveredLaneID: String? = nil
    /// True while the timeline is narrowed to the computers that hold a flagged span.
    @State private var flaggedOnly = false
    /// Width of the timeline stage. Measured independently of height so expanding or collapsing
    /// asks above never rebuilds the timeline header or lanes.
    @State private var timelineWidth: CGFloat = 0

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let asks = store.openLinkAsks
        let flagged = store.overviewMode == .timeline ? store.flaggedSpans() : []
        // The narrowing ends with the last flagged span, like the button that asked for it.
        let narrowed = flaggedOnly && !flagged.isEmpty

        VStack(spacing: 0) {
            if !asks.isEmpty {
                OverviewAsksStrip(store: store, palette: palette, asks: asks)
                    .zIndex(2)
                    .transition(.opacity)
            }
            OverviewModeBar(
                store: store, palette: palette, flaggedCount: flagged.count,
                auditOnly: !flagged.contains { $0.hasCoreAlerts }, flaggedOnly: $flaggedOnly
            )
            .geometryGroup()
            .zIndex(1)
            Hairline(color: palette.line)
                .zIndex(1)
            switch store.overviewMode {
            case .timeline:
                timeline(width: timelineWidth, narrowedTo: narrowed ? flagged.map(\.ref) : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { newWidth in
                        if newWidth > 0, abs(newWidth - timelineWidth) > 0.5 {
                            timelineWidth = newWidth
                        }
                    }
                    .zIndex(0)
            case .history:
                OverviewHistoryView(store: store, palette: palette)
            }
        }
        .background(palette.canvas)
        .animation(Motion.select, value: asks.count)
        .onChange(of: store.overviewMode) {
            // The timeline leaves without telling where the pointer went.
            hovered = nil
            hoveredLaneID = nil
        }
        .onChange(of: store.computers.count) { old, new in
            // A computer that was just made holds no flagged span: it shows only once the
            // timeline shows every computer again.
            if new > old { flaggedOnly = false }
        }
    }

    /// The header and the lanes. Both depend only on `width`, never on viewport height, so
    /// vertical height changes above the timeline never re-layout or flicker the axis header.
    private func timeline(width: CGFloat, narrowedTo flaggedRefs: [SpanRef]?) -> some View {
        let divider = 1 / max(displayScale, 1)
        let graphWidth = max(width - OverviewLayout.railColumnWidth - divider, 0)
        let scene = OverviewScene(
            store: store, graphWidth: graphWidth, only: flaggedRefs.map { Set($0.map(\.computerID)) }
        )

        return VStack(spacing: 0) {
            OverviewAxisHeader(
                palette: palette, axis: scene.axis, graphWidth: graphWidth,
                shown: scene.lanes.count, total: store.computers.count
            )
            .geometryGroup()
            Hairline(color: palette.line)
            if scene.lanes.isEmpty {
                Text("No computers.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    HStack(alignment: .top, spacing: 0) {
                        VStack(spacing: 0) {
                            ForEach(scene.lanes) { lane in
                                OverviewLaneCell(store: store, lane: lane, palette: palette, hoveredLaneID: $hoveredLaneID)
                            }
                        }
                        .frame(width: OverviewLayout.railColumnWidth)
                        Hairline(color: palette.line, vertical: true)
                            .frame(height: scene.height)
                        OverviewGraph(
                            store: store, palette: palette, scene: scene,
                            hovered: $hovered, hoveredLaneID: hoveredLaneID,
                            flaggedRefs: flaggedRefs ?? [],
                            size: CGSize(width: graphWidth, height: scene.height)
                        )
                        .overlay(alignment: .topLeading) {
                            if store.compareAnchor == nil, let selection = store.timelineSelection {
                                OverviewSelectionCard(
                                    store: store, palette: palette, scene: scene,
                                    selection: selection, graphWidth: graphWidth
                                )
                            } else if store.compareAnchor == nil, store.timelineSelection == nil, let hovered {
                                OverviewHoverCallout(
                                    store: store, palette: palette, scene: scene,
                                    target: hovered, graphWidth: graphWidth
                                )
                            }
                        }
                    }
                    .frame(minHeight: scene.height, alignment: .top)
                    .padding(.bottom, 130)
                }
                .background {
                    HStack(spacing: 0) {
                        palette.plane
                            .frame(width: OverviewLayout.railColumnWidth)
                        Hairline(color: palette.line, vertical: true)
                        OverviewGridBackdrop(axis: scene.axis, palette: palette)
                            .frame(width: graphWidth)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                .overlay(alignment: .top) {
                    if let anchor = store.compareAnchor {
                        OverviewCompareBanner(
                            store: store, palette: palette, anchor: anchor, hovered: hovered
                        )
                        .padding(.top, 10)
                        .transition(.offset(y: -6).combined(with: .opacity))
                    }
                }
                .animation(Motion.select, value: store.compareAnchor != nil)
            }
        }
    }
}

/// Vertical time grid lines drawn behind the scroll view so they extend cleanly to the bottom of
/// the window without coupling the timeline canvas height to viewport height.
private struct OverviewGridBackdrop: View {
    let axis: TimelineAxis
    let palette: Palette

    var body: some View {
        Canvas { context, size in
            let scale = max(context.environment.displayScale, 1)
            let hair = 1 / scale
            let nowX = axis.nowX
            for x in axis.positions where x != nowX {
                context.fill(Path(CGRect(x: x, y: 0, width: hair, height: size.height)), with: .color(palette.line.opacity(0.45)))
            }
            if !axis.positions.isEmpty {
                context.fill(Path(CGRect(x: nowX, y: 0, width: hair, height: size.height)), with: .color(palette.lineStrong.opacity(0.7)))
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Layout

/// The sizes the left column and the graph share, so that a computer's row and its line are
/// one row.
private enum OverviewLayout {
    static let railColumnWidth: CGFloat = 272
    static let headerHeight: CGFloat = 28
    /// The bar that switches between the timeline and History.
    static let modeBarHeight: CGFloat = 36
    /// A row of the asks strip: two lines of text.
    static let askRowHeight: CGFloat = 52

    static let laneHeight: CGFloat = 64
    /// A lane that keeps a checkpoint saved before a restore: taller, with the room above its
    /// line, so the kept work never reaches into the lane above.
    static let stubLaneHeight: CGFloat = 82
    /// From the top of a plain lane down to its line.
    static let railOffset: CGFloat = 24
    /// How far above its lane's line a checkpoint saved before a restore sits.
    static let stubRise: CGFloat = 20
    /// From the name of a computer down to the line of text under it.
    static let secondRowOffset: CGFloat = 22

    static let lineWidth: CGFloat = 1.5
    /// The line of a lit span that crosses computers, drawn over the lines it follows.
    static let trailWidth: CGFloat = 2.5
    /// How much is left of a checkpoint a comparison cannot end on.
    static let dimmedOpacity: Double = 0.28
    static let nodeSize: CGFloat = 9
    static let litNodeSize: CGFloat = 11
    static let squareNodeSize: CGFloat = 8
    static let centerDotSize: CGFloat = 3.5
    static let elbowRadius: CGFloat = 8
    static let bandHeight: CGFloat = 16
    /// How far before its first checkpoint the dashed lead of a fork with no parent lane starts.
    static let originLead: CGFloat = 20

    static let barWidth: CGFloat = 2
    static let barPitch: CGFloat = 3
    static let barMaxHeight: CGFloat = 13

    /// The width of one character of the 10pt mono text the graph is annotated in.
    static let monoAdvance: CGFloat = 6.1

    /// The left column: where its content starts, and how far each fork level moves it in.
    static let cellLeading: CGFloat = 16
    static let indentStep: CGFloat = 14

    static func laneHeight(hasStub: Bool) -> CGFloat {
        hasStub ? stubLaneHeight : laneHeight
    }

    static func railOffset(hasStub: Bool) -> CGFloat {
        hasStub ? railOffset + stubLaneHeight - laneHeight : railOffset
    }

    /// The centre of a line of this width that puts both its edges on device pixels.
    static func crisp(_ center: CGFloat, width: CGFloat, scale: CGFloat) -> CGFloat {
        let scale = max(scale, 1)
        return ((center - width / 2) * scale).rounded() / scale + width / 2
    }
}

// MARK: - Axis

/// Where each moment sits across the graph.
///
/// Every stop gets at least `minStep`, so two checkpoints two minutes apart never touch. What
/// is left of the width is shared by time, and a stretch longer than `longestCountedStretch`
/// counts as no longer than that: a quiet hour and a half does not push the busy minutes into
/// a corner. Such a stretch is listed in `breaks`, and the header marks it.
struct TimelineAxis: Equatable, Sendable {
    static let leftPad: CGFloat = 28
    /// Room after "Now" for half its label and the open end of a line.
    static let rightPad: CGFloat = 36
    static let minStep: CGFloat = 46
    static let longestCountedStretch = 40 * 60

    /// Seconds since midnight, oldest first, each once. The last one is now.
    let stops: [Int]
    /// The x of each stop, on whole points.
    let positions: [CGFloat]
    /// The middle of each stretch that is drawn shorter than its time.
    let breaks: [CGFloat]

    init(stops: [Int], width: CGFloat) {
        let left = Self.leftPad
        let right = max(width - Self.rightPad, left)
        self.stops = stops

        guard stops.count > 1 else {
            positions = stops.isEmpty ? [] : [right.rounded()]
            breaks = []
            return
        }

        let stretches = zip(stops, stops.dropFirst()).map { $1 - $0 }
        let counted = stretches.map { CGFloat(min($0, Self.longestCountedStretch)) }
        let total = max(counted.reduce(0, +), 1)
        let step = min(Self.minStep, (right - left) / CGFloat(stretches.count))
        let spare = max(right - left - step * CGFloat(stretches.count), 0)

        var x = left
        var positions = [left]
        var breaks: [CGFloat] = []
        for (index, stretch) in stretches.enumerated() {
            let next = x + step + spare * counted[index] / total
            if stretch > Self.longestCountedStretch {
                breaks.append(((x + next) / 2).rounded())
            }
            positions.append(next)
            x = next
        }
        self.positions = positions.map { $0.rounded() }
        self.breaks = breaks
    }

    var nowX: CGFloat {
        positions.last ?? Self.leftPad
    }

    /// The x of a moment. A moment between two stops sits between them by its time.
    func x(_ seconds: Int) -> CGFloat {
        guard let first = stops.first, let last = stops.last else { return Self.leftPad }
        if seconds <= first { return positions[0] }
        if seconds >= last { return positions[positions.count - 1] }
        let upper = stops.firstIndex { $0 >= seconds } ?? stops.count - 1
        if stops[upper] == seconds { return positions[upper] }
        let lower = upper - 1
        let part = CGFloat(seconds - stops[lower]) / CGFloat(stops[upper] - stops[lower])
        return (positions[lower] + (positions[upper] - positions[lower]) * part).rounded()
    }
}

// MARK: - Scene

/// What the pointer is on, or what a click picked.
private enum OverviewTarget: Equatable, Sendable {
    case checkpoint(computerID: String, id: Int)
    case span(SpanRef)
    /// The open end of a computer's line: what happened since its last checkpoint.
    case live(String)

    var computerID: String {
        switch self {
        case .checkpoint(let computerID, _): computerID
        case .span(let ref): ref.computerID
        case .live(let computerID): computerID
        }
    }
}

/// Everything the timeline draws, placed. The left column, the graph and the hit test all read
/// this one value, so a row, its line and a click on it cannot disagree.
private struct OverviewScene: Equatable, Sendable {
    /// Where a computer hangs in the tree of forks, for the lines of the left column.
    struct Lineage: Equatable, Sendable {
        let depth: Int
        /// For each level above the computer's own: true when a later computer hangs from it,
        /// so its line passes through this row.
        let passes: [Bool]
        let hasNextSibling: Bool
        let hasChildren: Bool
    }

    struct Lane: Identifiable, Equatable, Sendable {
        let id: String
        let index: Int
        let computer: ComputerItem
        let lineage: Lineage
        let top: CGFloat
        let height: CGFloat
        let railY: CGFloat
        /// `nil` in a lane with no checkpoint saved before a restore.
        let stubY: CGFloat?
        /// Where the lane's first checkpoint sits, and where its line ends.
        let originX: CGFloat
        let endX: CGFloat
        /// Where the lane's line starts: under the checkpoint a fork was made from, or at the
        /// lane's own first checkpoint.
        var lineStartX: CGFloat
        /// What happened since the last checkpoint. `nil` when the line stops at a checkpoint.
        let tail: LiveTail?
        /// True when the lane under this one starts another family: a computer that hangs
        /// from none of the lanes above it.
        let endsFamily: Bool

        var bottom: CGFloat { top + height }
        var railOffset: CGFloat { railY - top }
        var reachesNow: Bool { tail != nil }
        var isRunning: Bool { computer.state == .running }
    }

    struct Node: Identifiable, Equatable, Sendable {
        let mark: CheckpointMark
        let laneID: String
        let point: CGPoint
        /// The span that ends at the checkpoint.
        let ref: SpanRef?
        /// True for the first checkpoint of its computer. No line of its own leads into it.
        let isFirst: Bool
        /// Where that span starts on the graph. `nil` for a span with no start.
        var fromX: CGFloat? = nil
        /// True when a fork was made from the checkpoint, so a line leaves it downwards.
        var isForkSource = false

        var id: Int { mark.id }
        var isStub: Bool { mark.isPreRewindStub }
    }

    /// The line from the checkpoint a fork was made from down to the fork's own lane.
    struct Connector: Equatable, Sendable {
        let childID: String
        let sourceID: Int
        let from: CGPoint
        let to: CGPoint
        /// The y of each line of another lane the way down crosses. The connector breaks there.
        var gaps: [CGFloat] = []
    }

    /// Where a fork comes from when the timeline has no lane for its parent: the parent was
    /// dropped, or the lanes are narrowed to other computers. The lane says it in words, since
    /// there is no checkpoint to draw a line from.
    struct Origin: Equatable, Sendable {
        let laneID: String
        /// The fork's first checkpoint, on its own line.
        let point: CGPoint
        /// `from dev-box #40`.
        let text: String
    }

    /// The way up from a lane's line to a checkpoint saved before a restore.
    struct StubBranch: Equatable, Sendable {
        let from: CGPoint
        let to: CGPoint
    }

    /// From a checkpoint saved before a restore to the checkpoint the computer continues at.
    struct RestoreArc: Equatable, Sendable {
        let from: CGPoint
        let to: CGPoint
    }

    /// One line on the way from a checkpoint to one that descends from it.
    enum TrailPiece: Equatable, Sendable {
        /// Along a computer's line.
        case rail(fromX: CGFloat, toX: CGFloat, y: CGFloat)
        /// Up to a checkpoint saved before a restore.
        case rise(StubBranch)
        /// Down from a checkpoint to the line of the fork made from it.
        case descent(Connector)
    }

    let axis: TimelineAxis
    let lanes: [Lane]
    let nodes: [Node]
    let connectors: [Connector]
    let origins: [Origin]
    let stubBranches: [StubBranch]
    let restoreArcs: [RestoreArc]
    let height: CGFloat

    /// With `only`, the lanes are those of the computers it names. The axis stays the one of
    /// every computer, so a checkpoint keeps its x when the lanes are narrowed.
    @MainActor
    init(store: SiloStore, graphWidth: CGFloat, only: Set<String>? = nil) {
        let axis = TimelineAxis(stops: store.timelineStops, width: graphWidth)
        let tree = only.map { ids in store.computerTree(of: store.computers.filter { ids.contains($0.id) }) }
            ?? store.computerTree

        var lanes: [Lane] = []
        var nodes: [Node] = []
        var top: CGFloat = 0

        for (index, entry) in tree.enumerated() {
            let computer = entry.computer
            let marks = store.checkpoints(for: computer.id).sorted { ($0.timeSeconds, $0.id) < ($1.timeSeconds, $1.id) }
            let hasStub = marks.contains(where: \.isPreRewindStub)
            let height = OverviewLayout.laneHeight(hasStub: hasStub)
            let railY = top + OverviewLayout.railOffset(hasStub: hasStub)
            let stubY = hasStub ? railY - OverviewLayout.stubRise : nil

            for (position, mark) in marks.enumerated() {
                nodes.append(Node(
                    mark: mark,
                    laneID: computer.id,
                    point: CGPoint(x: axis.x(mark.timeSeconds), y: mark.isPreRewindStub ? (stubY ?? railY) : railY),
                    ref: store.spanRef(endingAt: mark.id),
                    isFirst: position == 0
                ))
            }

            let onLine = marks.filter { !$0.isPreRewindStub }
            let originX = axis.x(onLine.first?.timeSeconds ?? computer.createdAtSeconds)
            let tail = store.liveTail(for: computer.id)
            // A paused computer that worked since its last checkpoint still has an open end.
            let reachesNow = computer.state == .running || tail?.hasWork == true
            let endX = reachesNow ? axis.nowX : axis.x(onLine.last?.timeSeconds ?? computer.createdAtSeconds)

            let later = tree[(index + 1)...]
            let lineage = Lineage(
                depth: entry.depth,
                passes: (1..<max(entry.depth, 1)).map { level in
                    later.first { $0.depth <= level }?.depth == level
                },
                hasNextSibling: entry.depth > 0 && later.first { $0.depth <= entry.depth }?.depth == entry.depth,
                hasChildren: later.first.map { $0.depth > entry.depth } ?? false
            )

            lanes.append(Lane(
                id: computer.id, index: index, computer: computer, lineage: lineage,
                top: top, height: height, railY: railY, stubY: stubY,
                originX: originX, endX: endX, lineStartX: originX,
                tail: reachesNow ? tail : nil,
                endsFamily: later.first?.depth == 0
            ))
            top += height
        }

        let points = Dictionary(nodes.map { ($0.id, $0.point) }, uniquingKeysWith: { first, _ in first })
        for index in nodes.indices {
            nodes[index].fromX = nodes[index].ref?.fromID.flatMap { points[$0]?.x }
        }

        var connectors: [Connector] = []
        var origins: [Origin] = []
        for index in lanes.indices {
            let lane = lanes[index]
            guard let sourceID = lane.computer.parentCheckpointID,
                  let parentID = lane.computer.parentComputerID else { continue }
            guard let from = points[sourceID] else {
                // No lane holds the checkpoint the fork was made from.
                let parent = store.computer(parentID) ?? store.droppedComputers.first { $0.id == parentID }
                origins.append(Origin(
                    laneID: lane.id, point: CGPoint(x: lane.originX, y: lane.railY),
                    text: "from \(parent?.name ?? parentID) #\(sourceID)"
                ))
                continue
            }
            guard from.y < lane.railY, from.x <= lane.originX else { continue }
            connectors.append(Connector(
                childID: lane.id, sourceID: sourceID, from: from, to: CGPoint(x: lane.originX, y: lane.railY)
            ))
            lanes[index].lineStartX = from.x
            if let source = nodes.firstIndex(where: { $0.id == sourceID }) {
                nodes[source].isForkSource = true
            }
        }

        var stubBranches: [StubBranch] = []
        var restoreArcs: [RestoreArc] = []
        for lane in lanes {
            let own = nodes.filter { $0.laneID == lane.id }
            for node in own where node.isStub {
                let startX = node.mark.parentID.flatMap { points[$0]?.x } ?? lane.originX
                stubBranches.append(StubBranch(from: CGPoint(x: startX, y: lane.railY), to: node.point))
            }
            for node in own where node.mark.restoredFromID != nil {
                let saved = own.last {
                    $0.isStub && ($0.mark.timeSeconds, $0.mark.id) < (node.mark.timeSeconds, node.mark.id)
                }
                if let saved {
                    restoreArcs.append(RestoreArc(from: saved.point, to: node.point))
                }
            }
        }

        // A connector on its way down breaks where it crosses the line of a lane in between.
        var crossings: [(y: CGFloat, from: CGFloat, to: CGFloat)] = lanes.map { ($0.railY, $0.lineStartX, $0.endX) }
        crossings += stubBranches.map { ($0.to.y, $0.from.x, $0.to.x) }
        for index in connectors.indices {
            let connector = connectors[index]
            connectors[index].gaps = crossings
                .filter { $0.y > connector.from.y + 4 && $0.y < connector.to.y - 4 }
                .filter { $0.from - 1 <= connector.from.x && connector.from.x <= $0.to + 1 }
                .map(\.y)
                .sorted()
        }

        self.axis = axis
        self.lanes = lanes
        self.nodes = nodes
        self.connectors = connectors
        self.origins = origins
        self.stubBranches = stubBranches
        self.restoreArcs = restoreArcs
        self.height = top
    }

    func lane(_ id: String) -> Lane? {
        lanes.first { $0.id == id }
    }

    func node(_ id: Int) -> Node? {
        nodes.first { $0.id == id }
    }

    /// The checkpoints of one computer, left to right.
    func nodes(on laneID: String) -> [Node] {
        nodes.filter { $0.laneID == laneID }.sorted { ($0.point.x, $0.id) < ($1.point.x, $1.id) }
    }

    /// The checkpoint one descends from: the one before it on its own computer, or, for the
    /// first checkpoint of a fork, the checkpoint the fork was made from.
    func parentID(of node: Node) -> Int? {
        node.mark.parentID ?? lane(node.laneID)?.computer.parentCheckpointID
    }

    /// The lines that lead from one checkpoint to one that descends from it, in order: along
    /// the line of each computer on the way, and down each line that joins a checkpoint to the
    /// fork made from it. `nil` when the second does not descend from the first.
    func trail(from fromID: Int, to toID: Int) -> [TrailPiece]? {
        // From the later checkpoint back to the earlier one.
        var chain: [Node] = []
        var current = node(toID)
        while let node = current, !chain.contains(where: { $0.id == node.id }) {
            chain.append(node)
            if node.id == fromID { break }
            current = parentID(of: node).flatMap { self.node($0) }
        }
        guard chain.count > 1, chain.last?.id == fromID else { return nil }

        var pieces: [TrailPiece] = []
        for (child, parent) in zip(chain, chain.dropFirst()).reversed() {
            guard let lane = lane(child.laneID) else { continue }
            if parent.laneID != child.laneID {
                // Down the line that joins the two computers. Where the scene drew none, straight
                // down and across.
                let drawn = connectors.first { $0.childID == child.laneID && $0.sourceID == parent.id }
                let connector = drawn ?? Connector(
                    childID: child.laneID, sourceID: parent.id, from: parent.point, to: child.point
                )
                pieces.append(.descent(connector))
                if child.point.x > connector.to.x {
                    pieces.append(.rail(fromX: connector.to.x, toX: child.point.x, y: lane.railY))
                }
            } else if child.isStub {
                pieces.append(.rise(StubBranch(from: CGPoint(x: parent.point.x, y: lane.railY), to: child.point)))
            } else {
                pieces.append(.rail(fromX: parent.point.x, toX: child.point.x, y: lane.railY))
            }
        }
        return pieces
    }

    /// What a point of the graph is on: a checkpoint within 14pt comes first, then the open
    /// end of a line within 12pt, then the span whose stretch of line the point is over.
    func target(at point: CGPoint) -> OverviewTarget? {
        let near = nodes
            .map { (node: $0, distance: hypot($0.point.x - point.x, $0.point.y - point.y)) }
            .filter { $0.distance <= 14 }
            .min { $0.distance < $1.distance }
        if let near {
            return .checkpoint(computerID: near.node.laneID, id: near.node.id)
        }

        for lane in lanes where lane.reachesNow {
            if hypot(lane.endX - point.x, lane.railY - point.y) <= 12 { return .live(lane.id) }
        }

        guard let lane = lanes.first(where: { point.y >= $0.top && point.y < $0.bottom }) else { return nil }
        let own = nodes(on: lane.id)

        if let stubY = lane.stubY, abs(point.y - stubY) <= 9 {
            let stub = own.first { $0.isStub && point.x <= $0.point.x && point.x >= ($0.fromX ?? .infinity) }
            if let ref = stub?.ref { return .span(ref) }
        }

        guard point.y >= lane.railY - 16, point.y <= lane.railY + 12, point.x >= lane.lineStartX else { return nil }
        // On the line, a point belongs to the span that ends at the next checkpoint.
        if let next = own.first(where: { !$0.isStub && $0.point.x >= point.x }) {
            guard let ref = next.ref, let fromX = next.fromX, point.x >= fromX else { return nil }
            return .span(ref)
        }
        return lane.reachesNow && point.x <= lane.endX + 6 ? .live(lane.id) : nil
    }
}

/// A highlight along a lane's line, between the two checkpoints of a span.
private struct OverviewBand: Equatable, Sendable {
    enum Tone: Sendable { case plain, alert, opinion }

    let rect: CGRect
    let tone: Tone
    /// False for the span under the pointer, true for the one that is picked.
    let selected: Bool
}

/// How strongly a span is lit.
private enum OverviewEmphasis: Sendable {
    /// The pointer is on the span.
    case hover
    /// A click would end a comparison on the span.
    case candidate
    /// The span is picked.
    case selected
}

/// A highlight along the lines that join the two checkpoints of a span that starts on one
/// computer and ends on a fork of it.
private struct OverviewTrail: Equatable, Sendable {
    let pieces: [OverviewScene.TrailPiece]
    let fromID: Int
    let toID: Int
    /// True when a fact or a report of the span is an alert.
    let alert: Bool
    let emphasis: OverviewEmphasis

    /// True when the trail draws its line and fills the checkpoints at its two ends. Under the
    /// pointer alone it is a wash, like any other span.
    var drawsLine: Bool { emphasis != .hover }

    func ends(at nodeID: Int) -> Bool {
        drawsLine && (nodeID == fromID || nodeID == toID)
    }
}

/// What the graph lights, apart from what the scene places.
private struct OverviewGraphState: Equatable, Sendable {
    var hoveredNodeID: Int? = nil
    var selectedNodeID: Int? = nil
    /// The first checkpoint of a comparison, while the owner picks the second.
    var anchorNodeID: Int? = nil
    /// The checkpoints that comparison cannot end on.
    var dimmedNodeIDs: Set<Int> = []
    var hoveredLaneIDs: Set<String> = []
    var selectedLaneID: String? = nil
    var bands: [OverviewBand] = []
    var trails: [OverviewTrail] = []
    var showsAudit = true
}

// MARK: - Asks

/// The asks that hold a computer back until the owner answers, one row each. The strip is there
/// only while one waits: an alert on a past span is marked on the timeline and asks for nothing.
private struct OverviewAsksStrip: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let asks: [BrowserLinkAsk]

    @State private var expandedID: UUID? = nil

    /// More rows than this scroll, and half a row shows that they do.
    private static let visibleRows = 3

    var body: some View {
        VStack(spacing: 0) {
            if asks.count > Self.visibleRows {
                ScrollView(.vertical) { rows }
                    .frame(height: (CGFloat(Self.visibleRows) - 0.5) * OverviewLayout.askRowHeight)
            } else {
                rows
            }
            Hairline(color: palette.lineStrong)
        }
        .background(palette.plane)
        .clipped()
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(asks) { link in
                OverviewAskRow(store: store, link: link, palette: palette, expandedID: $expandedID)
            }
        }
    }
}

/// A program inside a computer asked to open a link in the owner's browser. The row says which
/// command on which computer wants what, and under it what opening the link does. A click on
/// the text shows the whole link and the process that asked.
private struct OverviewAskRow: View {
    @ObservedObject var store: SiloStore
    let link: BrowserLinkAsk
    let palette: Palette
    @Binding var expandedID: UUID?

    @State private var hovering = false

    private static let barHelp = "Waits for your answer"

    private var expanded: Bool { expandedID == link.id }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    HStack(spacing: 10) {
                        Rectangle()
                            .fill(palette.amber)
                            .frame(width: 2, height: 32)
                            .help(Self.barHelp)
                            .accessibilityElement()
                            .accessibilityLabel(Self.barHelp)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                SiloBadge(text: link.computer, palette: palette)
                                Text(verbatim: link.command)
                                    .font(.siloMono(.label, weight: .medium))
                                    .foregroundStyle(palette.ink)
                                    .layoutPriority(1)
                                Text(verbatim: link.actionSummary)
                                    .font(.silo(.body))
                                    .foregroundStyle(palette.ink)
                            }
                            Text(verbatim: link.callbackSummary)
                                .font(.silo(.label))
                                .foregroundStyle(palette.ink2)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 8)
                    }
                }
                .buttonStyle(OverviewRowStyle(palette: palette))
                .focusEffectDisabled()
                .accessibilityValue(expanded ? "Details shown" : "Details hidden")

                Button("Deny") {
                    store.decideLink(link.id, decision: .denied)
                }
                .actionButton(palette, .subtle, compact: true)

                Button("Open in browser") {
                    store.decideLink(link.id, decision: .allowed)
                }
                .actionButton(palette, .attention, compact: true)

                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .actionButton(palette, .ghost, compact: true, iconOnly: true)
                .help(expanded ? "Hide link details" : "Show link details")
                .accessibilityLabel(expanded ? "Hide link details" : "Show link details")
            }
            .padding(.leading, 16)
            .padding(.trailing, 12)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    detail("URL", link.fullURL, color: palette.ink)
                    detail("Process", link.processPath, color: palette.ink2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Under the row's text, past its bar.
                .padding(.leading, 28)
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .geometryGroup()
                .transition(.opacity)
            }
        }
        .background(hovering ? palette.hover : .clear)
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
    }

    private func detail(_ name: String, _ value: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(name)
                .font(.silo(.caption))
                .foregroundStyle(palette.ink2)
                .frame(width: 52, alignment: .leading)
            Text(verbatim: value)
                .font(.siloMono(.label))
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func toggle() {
        withAnimation(Motion.select) {
            expandedID = expanded ? nil : link.id
        }
    }
}

/// A row of the strip that is a button. The row draws its own fill, since the buttons beside
/// the text keep it lit; the style adds the height, the hit area and the focus ring.
private struct OverviewRowStyle: ButtonStyle {
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        OverviewRowBody(configuration: configuration, palette: palette)
    }
}

private struct OverviewRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: OverviewLayout.askRowHeight)
            .contentShape(Rectangle())
            .overlay {
                Rectangle()
                    .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                    .padding(.vertical, 4)
                    .opacity(isFocused ? 1 : 0)
            }
    }
}

// MARK: - Mode bar

/// The bar under the asks: the switch between the timeline and History. Beside it, for the
/// timeline, the narrowing to the computers that hold a flagged span, and at the far end the
/// Audit extension's switch.
private struct OverviewModeBar: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    /// How many spans are flagged. The narrowing is offered only while there are some.
    let flaggedCount: Int
    /// True when no flagged span holds an alert among its facts and reports: only the Audit
    /// extension found something.
    let auditOnly: Bool
    @Binding var flaggedOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            SlidingControl(
                options: OverviewMode.allCases,
                selection: $store.overviewMode,
                label: { $0.rawValue },
                palette: palette,
                compact: true
            )
            if store.overviewMode == .timeline {
                if flaggedCount > 0 {
                    flaggedSwitch
                        .transition(.opacity)
                }
                Spacer(minLength: 8)
                OverviewAuditSwitch(store: store, palette: palette)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .frame(height: OverviewLayout.modeBarHeight)
        .background(palette.plane)
    }

    private var flaggedSwitch: some View {
        Button {
            withAnimation(Motion.select) { flaggedOnly.toggle() }
        } label: {
            HStack(spacing: 6) {
                OverviewFlagMark(auditOnly: auditOnly, palette: palette)
                Text(verbatim: "Flagged (\(flaggedCount))")
            }
        }
        .buttonStyle(OverviewSwitchStyle(palette: palette, isOn: flaggedOnly, tone: .neutral))
        .focusEffectDisabled()
        .help(flaggedOnly ? "Show all computers" : "Show flagged computers only")
        .accessibilityLabel("Flagged computers only")
        .accessibilityValue(flaggedOnly ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

/// What flags a span, by shape as well as by colour: a crimson dot for an alert among its facts
/// and reports, and the hollow indigo diamond of an opinion when only the Audit extension found
/// something.
private struct OverviewFlagMark: View {
    let auditOnly: Bool
    let palette: Palette

    var body: some View {
        Group {
            if auditOnly {
                Rectangle()
                    .strokeBorder(palette.opinion, lineWidth: 1.25)
                    .padding(0.75)
                    .rotationEffect(.degrees(45))
            } else {
                Circle().fill(palette.crimson)
            }
        }
        .frame(width: 6, height: 6)
        .accessibilityHidden(true)
    }
}

// MARK: - Copy

/// The counts the overview writes out, each with its noun in the singular or the plural.
private enum OverviewCopy {
    /// `2 outside repo`, `2 harness edits`, `340 dropped packets`: one entry per kind there is.
    static func alertParts(outsideRepo: Int, harnessEdits: Int, droppedPackets: Int) -> [String] {
        var parts: [String] = []
        if outsideRepo > 0 { parts.append("\(outsideRepo) outside repo") }
        if harnessEdits > 0 { parts.append(SpanLedger.count(harnessEdits, "startup file")) }
        if droppedPackets > 0 { parts.append(SpanLedger.count(droppedPackets, "dropped packet")) }
        return parts
    }

    static func alertParts(of ledger: SpanLedger) -> [String] {
        alertParts(
            outsideRepo: ledger.outsideRepoCount,
            harnessEdits: ledger.harnessEditCount,
            droppedPackets: ledger.droppedPacketsCount
        )
    }

    /// `14 files · 48 model calls`.
    static func work(files: Int, modelCalls: Int) -> String {
        "\(SpanLedger.count(files, "file")) · \(SpanLedger.count(modelCalls, "model call"))"
    }

    /// `14 files · 48 model calls · 340 dropped packets · 1 gap`: the work of a span, then the
    /// dropped packets and the gaps when there are any.
    static func counts(of ledger: SpanLedger) -> String {
        var parts = [work(files: ledger.filesCount, modelCalls: ledger.modelCalls)]
        if ledger.droppedPacketsCount > 0 { parts.append(SpanLedger.count(ledger.droppedPacketsCount, "dropped packet")) }
        if ledger.gaps > 0 { parts.append(SpanLedger.count(ledger.gaps, "gap")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Header

/// The bar above the lanes: the count of computers over the left column, and over the graph
/// the time of every stop, at the x the graph puts it.
private struct OverviewAxisHeader: View {
    let palette: Palette
    let axis: TimelineAxis
    let graphWidth: CGFloat
    /// The computers that have a lane, and the computers there are. They differ while the
    /// lanes are narrowed.
    let shown: Int
    let total: Int

    private struct Tick: Identifiable {
        let x: CGFloat
        let text: String
        let isNow: Bool
        var id: CGFloat { x }
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 6) {
                CapsLabel(text: "Computers", palette: palette)
                Text(verbatim: shown == total ? "\(total)" : "\(shown) of \(total)")
                    .font(.siloMono(.caption))
                    .foregroundStyle(palette.ink3)
                Spacer(minLength: 0)
            }
            .padding(.leading, OverviewLayout.cellLeading)
            .padding(.trailing, 8)
            .frame(width: OverviewLayout.railColumnWidth)

            Hairline(color: palette.line, vertical: true)

            ticks
                .frame(width: graphWidth, height: OverviewLayout.headerHeight)
        }
        .frame(height: OverviewLayout.headerHeight)
        .background(palette.plane)
    }

    private var ticks: some View {
        let middle = OverviewLayout.headerHeight / 2

        return ZStack {
            ForEach(visibleTicks) { tick in
                Text(tick.text)
                    .font(.siloMono(.caption, weight: tick.isNow ? .semibold : .regular))
                    .foregroundStyle(tick.isNow ? palette.ink : palette.ink3)
                    .lineLimit(1)
                    .fixedSize()
                    .position(x: tick.x, y: middle)
            }
            ForEach(axis.breaks, id: \.self) { x in
                OverviewBreakMark(palette: palette)
                    .position(x: x, y: middle)
            }
        }
    }

    /// One time per stop, newest first, leaving out a time that would touch the one after it.
    private var visibleTicks: [Tick] {
        var out: [Tick] = []
        var limit = CGFloat.infinity
        for index in axis.positions.indices.reversed() {
            let isNow = index == axis.positions.count - 1
            let text = isNow ? "Now" : DayClock.text(axis.stops[index], seconds: false)
            let half = CGFloat(text.count) * OverviewLayout.monoAdvance / 2
            let x = axis.positions[index]
            guard x + half + 8 <= limit else { continue }
            out.append(Tick(x: x, text: text, isNow: isNow))
            limit = x - half
        }
        return out
    }
}

/// Three dots where the axis draws a quiet stretch shorter than its time.
private struct OverviewBreakMark: View {
    let palette: Palette

    private static let help = "Quiet stretch, drawn shorter"

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { _ in
                Circle()
                    .fill(palette.ink3)
                    .frame(width: 2, height: 2)
            }
        }
        .frame(width: 16, height: 16)
        .contentShape(Rectangle())
        .help(Self.help)
        .accessibilityElement()
        .accessibilityLabel(Self.help)
    }
}

/// Turns the Audit extension on and off from the mode bar. Indigo while it is on, since every
/// mark it adds to the timeline is an opinion.
private struct OverviewAuditSwitch: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    var body: some View {
        Button {
            store.toggleAuditExtension()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "diamond")
                    .font(.system(size: 9, weight: .semibold))
                Text("Audit")
            }
        }
        .buttonStyle(OverviewSwitchStyle(palette: palette, isOn: store.auditExtensionEnabled, tone: .opinion))
        .focusEffectDisabled()
        .help(store.auditExtensionEnabled ? "Turn Audit extension off" : "Turn Audit extension on")
        .accessibilityLabel("Audit extension")
        .accessibilityValue(store.auditExtensionEnabled ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

/// A switch of the mode bar: a compact button that stays filled while it is on.
private struct OverviewSwitchStyle: ButtonStyle {
    /// What the switch is filled with while on: the indigo of an opinion for the Audit
    /// extension, and plain ink for a way to look at the timeline.
    enum Tone: Sendable { case neutral, opinion }

    let palette: Palette
    let isOn: Bool
    let tone: Tone

    func makeBody(configuration: Configuration) -> some View {
        OverviewSwitchBody(configuration: configuration, palette: palette, isOn: isOn, tone: tone)
    }
}

private struct OverviewSwitchBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let isOn: Bool
    let tone: OverviewSwitchStyle.Tone

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    private var onText: Color { tone == .opinion ? palette.opinionText : palette.ink }
    private var onFill: Color { tone == .opinion ? palette.opinionWash : palette.activeFill }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let lit = hovering || configuration.isPressed

        configuration.label
            .font(.silo(.label, weight: .medium))
            .foregroundStyle(isOn ? onText : (lit ? palette.ink : palette.ink2))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: Metrics.compactHeight)
            .background {
                shape
                    .fill(isOn ? onFill : .clear)
                    .overlay(shape.fill(configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear)))
            }
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
            .animation(Motion.select, value: isOn)
    }
}

// MARK: - Left column

private extension BoundaryPosture {
    /// The symbol of a boundary in a lane's chip and in the list the chip opens.
    var laneSymbol: String {
        switch self {
        case .open: "globe"
        case .limited: "shield.lefthalf.filled"
        case .closed: "lock.fill"
        }
    }
}

/// One computer in the left column, as tall as its lane. Its name is on the lane's line, and
/// under it what the computer holds; the pointer or the keyboard brings its actions there. A
/// click on the row opens the computer as it is now, and a secondary click lists everything
/// that can be done to it.
private struct OverviewLaneCell: View {
    @ObservedObject var store: SiloStore
    let lane: OverviewScene.Lane
    let palette: Palette
    @Binding var hoveredLaneID: String?

    @State private var hovering = false
    /// The action that holds the keyboard, from 0. The actions stay shown while one does.
    @FocusState private var focusedAction: Int?
    /// True while the list behind the last action is open.
    @State private var showsMore = false
    /// True while that list asks whether to drop the computer.
    @State private var confirmsDrop = false

    private static let rowHeight = Metrics.compactHeight
    private static let actionsWidth: CGFloat = 5 * Metrics.compactHeight + 4 * 2

    private var computer: ComputerItem { lane.computer }
    private var showsActions: Bool { hovering || focusedAction != nil || showsMore }
    /// True only while a computer is running; paused, idle and stopped computers can be started or resumed.
    private var isOn: Bool { computer.state == .running }
    /// What brings a computer back to running: `Resume` from a pause, `Start` from idle or stopped.
    private var wakeTitle: String { computer.state == .paused ? "Resume" : "Start" }

    private var indent: CGFloat {
        OverviewLayout.cellLeading + CGFloat(lane.lineage.depth) * OverviewLayout.indentStep
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
                .frame(height: lane.railOffset - Self.rowHeight / 2)
            nameRow
                .frame(height: Self.rowHeight)
            summaryRow
                .frame(height: Self.rowHeight)
            Spacer(minLength: 0)
        }
        .frame(width: OverviewLayout.railColumnWidth, height: lane.height, alignment: .top)
        .background {
            OverviewLineageMark(lineage: lane.lineage, railOffset: lane.railOffset, palette: palette)
        }
        .background(hovering ? palette.hover : .clear)
        .overlay(alignment: .bottom) {
            // A full line where the next computer hangs from none above it.
            Hairline(color: lane.endsFamily ? palette.lineStrong : palette.line.opacity(0.5))
        }
        .contentShape(Rectangle())
        // The controls of the row take their own clicks.
        .onTapGesture {
            store.openComputer(computer.id, scope: .live)
        }
        .contextMenu { menuItems }
        .onChange(of: showsMore) { _, open in
            if !open { confirmsDrop = false }
        }
        .onHover { inside in
            hovering = inside
            if inside {
                hoveredLaneID = lane.id
            } else if hoveredLaneID == lane.id {
                hoveredLaneID = nil
            }
        }
        // A fork that is taken back under the pointer is not told that the pointer left.
        .onDisappear {
            if hoveredLaneID == lane.id { hoveredLaneID = nil }
        }
        .animation(Motion.hover, value: hovering)
        .animation(Motion.hover, value: showsActions)
    }

    private var nameRow: some View {
        HStack(spacing: 8) {
            ComputerStatusMark(status: computer.state, palette: palette)
            Button {
                store.openComputer(computer.id, scope: .live)
            } label: {
                Text(verbatim: computer.name)
            }
            .buttonStyle(OverviewNameStyle(palette: palette))
            .focusEffectDisabled()
            .help("Open computer")
            Spacer(minLength: 6)
            OverviewPostureChip(store: store, computer: computer, palette: palette)
        }
        .padding(.leading, indent)
        .padding(.trailing, 8)
    }

    private var summaryRow: some View {
        ZStack(alignment: .trailing) {
            Text(verbatim: summary)
                .font(.silo(.caption))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The text gives way to the actions instead of running under them.
                .padding(.trailing, showsActions ? Self.actionsWidth + 6 : 0)
            actions
                .opacity(showsActions ? 1 : 0)
        }
        // Under the name, past the state mark.
        .padding(.leading, indent + 14)
        .padding(.trailing, 8)
    }

    private var actions: some View {
        HStack(spacing: 2) {
            action(0, symbol: "plus", help: "Save checkpoint") {
                store.saveCheckpoint(on: computer.id)
            }
            action(1, symbol: "arrow.triangle.branch", help: "Fork computer") {
                store.forkComputer(computer.id)
            }
            action(2, symbol: isOn ? "pause.fill" : "play.fill", help: isOn ? "Pause computer" : "\(wakeTitle) computer") {
                store.setComputerState(isOn ? .paused : .running, for: computer.id)
            }
            action(3, symbol: "terminal", help: "Copy SSH command") {
                copySSH()
            }
            action(4, symbol: "ellipsis", help: "More actions") {
                showsMore.toggle()
            }
            .popover(isPresented: $showsMore, arrowEdge: .trailing) {
                Group {
                    if confirmsDrop {
                        dropConfirmation
                    } else {
                        moreList
                    }
                }
                .popoverSurface(palette)
            }
        }
    }

    private func action(_ slot: Int, symbol: String, help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
        }
        .actionButton(palette, .ghost, compact: true, iconOnly: true)
        .focused($focusedAction, equals: slot)
        .help(help)
        .accessibilityLabel(help)
    }

    private func copySSH() {
        store.copy(computer.sshCommand, toastMessage: "Copied SSH for \(computer.name)")
    }

    // MARK: Everything a computer can be asked

    /// The list a secondary click on the row opens. Dropping asks first, in the list behind
    /// the last action of the row.
    @ViewBuilder
    private var menuItems: some View {
        Button("Open") {
            store.openComputer(computer.id, scope: .live)
        }
        Divider()
        if isOn {
            Button("Pause") { store.setComputerState(.paused, for: computer.id) }
        } else {
            Button(wakeTitle) { store.setComputerState(.running, for: computer.id) }
        }
        if computer.state != .stopped {
            Button("Stop") { store.setComputerState(.stopped, for: computer.id) }
        }
        Divider()
        Button("Save checkpoint") { store.saveCheckpoint(on: computer.id) }
        Button("Fork") { store.forkComputer(computer.id) }
        Button("Copy SSH command", action: copySSH)
        Divider()
        Button("Drop…", role: .destructive) {
            confirmsDrop = true
            showsMore = true
        }
    }

    /// The same list behind the last action of the row, without what the row already offers.
    private var moreList: some View {
        VStack(spacing: 0) {
            if isOn {
                moreRow("Pause", symbol: "pause.fill") { store.setComputerState(.paused, for: computer.id) }
            } else {
                moreRow(wakeTitle, symbol: "play.fill") { store.setComputerState(.running, for: computer.id) }
            }
            if computer.state != .stopped {
                moreRow("Stop", symbol: "stop.fill") { store.setComputerState(.stopped, for: computer.id) }
            }
            Hairline(color: palette.line)
                .padding(.vertical, 4)
            Button {
                withAnimation(Motion.select) { confirmsDrop = true }
            } label: {
                moreLabel("Drop…", symbol: "trash", danger: true)
            }
            .buttonStyle(PopoverRowStyle(palette: palette))
            .focusEffectDisabled()
        }
        .frame(width: 168)
    }

    private func moreRow(_ title: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button {
            showsMore = false
            perform()
        } label: {
            moreLabel(title, symbol: symbol, danger: false)
        }
        .buttonStyle(PopoverRowStyle(palette: palette))
        .focusEffectDisabled()
    }

    private func moreLabel(_ title: String, symbol: String, danger: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(danger ? palette.crimsonText : palette.ink2)
                .frame(width: 14)
            Text(title)
                .foregroundStyle(danger ? palette.crimsonText : palette.ink)
            Spacer(minLength: 0)
        }
    }

    /// Dropping asks first, in place, and says what is kept.
    private var dropConfirmation: some View {
        let checkpoints = store.checkpoints(for: computer.id).count
        let forks = store.computers.count { $0.parentComputerID == computer.id }
        let asks = store.openLinkAsks.count { $0.computer == computer.id }

        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Drop \(computer.name)?")
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            Group {
                Text(checkpoints == 0
                    ? "It waits in the bin."
                    : "It waits in the bin with its \(SpanLedger.count(checkpoints, "checkpoint")).")
                if forks > 0 {
                    Text(forks == 1 ? "Its fork stays." : "Its \(forks) forks stay.")
                }
                if asks > 0 {
                    Text(asks == 1 ? "Its waiting ask will be cleared." : "Its \(asks) waiting asks will be cleared.")
                }
            }
            .font(.silo(.label))
            .monospacedDigit()
            .foregroundStyle(palette.ink2)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") {
                    showsMore = false
                }
                .actionButton(palette, .subtle, compact: true)
                Button("Drop") {
                    showsMore = false
                    store.dropComputer(computer.id)
                }
                .actionButton(palette, .danger, compact: true)
            }
            .padding(.top, 8)
        }
        .padding(8)
        .frame(width: 280, alignment: .leading)
    }

    /// The agent at work, or where a fork comes from, then the files the computer's diff shows.
    /// A fork whose parent was dropped still names it.
    private var summary: String {
        var parts: [String] = []
        if let agent = computer.activeAgentSummary {
            parts.append(agent)
        } else if let parentID = computer.parentComputerID, let checkpointID = computer.parentCheckpointID {
            if let parent = store.computer(parentID) {
                parts.append("fork of \(parent.name) #\(checkpointID)")
            } else {
                let name = store.droppedComputers.first { $0.id == parentID }?.name ?? parentID
                parts.append("from \(name) #\(checkpointID), dropped")
            }
        } else if computer.modelCalls > 0 {
            parts.append(SpanLedger.count(computer.modelCalls, "model call"))
        }
        parts.append(SpanLedger.count(store.scopedDiffs(for: computer.id, scope: .live).count, "file"))
        return parts.joined(separator: " · ")
    }
}

/// The lines that hang a fork under the computer it was made from, in the left column.
private struct OverviewLineageMark: View {
    let lineage: OverviewScene.Lineage
    let railOffset: CGFloat
    let palette: Palette

    var body: some View {
        let lineage = lineage
        let railOffset = railOffset
        let color = palette.lineStrong

        Canvas { context, size in
            let scale = context.environment.displayScale
            // Under the centre of the state mark of the computer at this level.
            func column(_ level: Int) -> CGFloat {
                let x = OverviewLayout.cellLeading + CGFloat(level) * OverviewLayout.indentStep + 3
                return OverviewLayout.crisp(x, width: 1, scale: scale)
            }

            var path = Path()
            for (level, passes) in lineage.passes.enumerated() where passes {
                path.move(to: CGPoint(x: column(level), y: 0))
                path.addLine(to: CGPoint(x: column(level), y: size.height))
            }
            if lineage.depth > 0 {
                let x = column(lineage.depth - 1)
                let y = OverviewLayout.crisp(railOffset, width: 1, scale: scale)
                let radius: CGFloat = 4
                let markStart = OverviewLayout.cellLeading + CGFloat(lineage.depth) * OverviewLayout.indentStep
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: y - radius))
                path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: CGPoint(x: x + radius, y: y), radius: radius)
                path.addLine(to: CGPoint(x: markStart - 3, y: y))
                if lineage.hasNextSibling {
                    path.move(to: CGPoint(x: x, y: y - radius))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                }
            }
            if lineage.hasChildren {
                let x = column(lineage.depth)
                path.move(to: CGPoint(x: x, y: railOffset + 7))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            context.stroke(path, with: .color(color), lineWidth: 1)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The name of a computer in the left column. It opens the computer.
private struct OverviewNameStyle: ButtonStyle {
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        OverviewNameBody(configuration: configuration, palette: palette)
    }
}

private struct OverviewNameBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)

        configuration.label
            .font(.silo(.body, weight: .medium))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 4)
            .frame(height: Metrics.compactHeight)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear)))
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.badge, palette: palette)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
            // The fill reaches past the text, and the text stays on the column's edge.
            .padding(.horizontal, -4)
    }
}

/// A computer's boundary, in its lane. It opens the three choices in place, so that one stray
/// click cannot change what the computer may reach.
private struct OverviewPostureChip: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette

    @State private var showsChoices = false

    var body: some View {
        Button {
            showsChoices.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: computer.posture.laneSymbol)
                    .font(.system(size: 9, weight: .medium))
                    .frame(width: 11)
                Text(computer.posture.rawValue)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
        }
        .actionButton(palette, .ghost, compact: true)
        .help("Change network boundary")
        .accessibilityLabel("Network boundary")
        .accessibilityValue(computer.posture.rawValue)
        .popover(isPresented: $showsChoices, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                ForEach(BoundaryPosture.allCases) { posture in
                    Button {
                        showsChoices = false
                        store.setPosture(posture, for: computer.id)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: posture.laneSymbol)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.ink2)
                                .frame(width: 14)
                            Text(posture.rawValue)
                            Spacer(minLength: 16)
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .opacity(posture == computer.posture ? 1 : 0)
                        }
                    }
                    .buttonStyle(PopoverRowStyle(palette: palette, selected: posture == computer.posture))
                    .focusEffectDisabled()
                    .accessibilityAddTraits(posture == computer.posture ? .isSelected : [])
                }
            }
            .frame(width: 168)
            .popoverSurface(palette)
        }
    }
}

// MARK: - Graph

/// Every computer's line on one canvas, so that the line from a checkpoint to the fork made
/// from it runs down across the lanes in between without a seam.
private struct OverviewGraph: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let scene: OverviewScene
    @Binding var hovered: OverviewTarget?
    let hoveredLaneID: String?
    /// The flagged spans to light while the lanes are narrowed to them. Empty otherwise.
    let flaggedRefs: [SpanRef]
    let size: CGSize

    @FocusState private var focused: Bool

    var body: some View {
        let painter = OverviewPainter(scene: scene, state: state, palette: palette)

        Canvas { context, canvasSize in
            painter.draw(context, size: canvasSize)
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            liveMarks
        }
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let point):
                let target = scene.target(at: point)
                if target != hovered { hovered = target }
            case .ended:
                hovered = nil
            }
        }
        .onTapGesture(coordinateSpace: .local) { point in
            click(at: point)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.leftArrow) { step(columns: -1, lanes: 0) }
        .onKeyPress(.rightArrow) { step(columns: 1, lanes: 0) }
        .onKeyPress(.upArrow) { step(columns: 0, lanes: -1) }
        .onKeyPress(.downArrow) { step(columns: 0, lanes: 1) }
        .onKeyPress(.return) { openSelection() ? .handled : .ignored }
        .accessibilityLabel("Timeline")
        .accessibilityChildren {
            ForEach(scene.nodes) { node in
                Button {
                    store.timelineSelection = .checkpoint(computerID: node.laneID, checkpointID: node.id)
                } label: {
                    Text(verbatim: "\(node.laneID), checkpoint \(node.id), \(node.mark.label), \(node.mark.time)")
                }
            }
        }
    }

    /// The dot over the open end of each running computer's line. It is a view of its own, so
    /// that it can pulse without the canvas drawing again.
    private var liveMarks: some View {
        ZStack {
            ForEach(scene.lanes.filter { $0.reachesNow && $0.isRunning }) { lane in
                OverviewPulseDot(color: palette.emerald)
                    .position(x: lane.endX, y: lane.railY - 10)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // MARK: State

    private var state: OverviewGraphState {
        var state = OverviewGraphState(showsAudit: store.auditExtensionEnabled)
        let anchorID = store.compareAnchor?.checkpointID
        state.anchorNodeID = anchorID
        state.hoveredLaneIDs = Set([hoveredLaneID, hovered?.computerID].compactMap { $0 })

        // While a comparison waits for its second checkpoint, the checkpoints it cannot end on
        // step back: a receipt runs along one computer, or from a computer to a fork of it.
        if let anchorID {
            state.dimmedNodeIDs = Set(
                scene.nodes.map(\.id).filter { $0 != anchorID && !store.canCompare(anchorID, with: $0) }
            )
        }

        // Under what the pointer and the pick light, each flagged span keeps a wash of its own.
        for ref in flaggedRefs where store.timelineSelection != .span(ref) && hovered != .span(ref) {
            light(ref, as: .hover, in: &state)
        }

        switch hovered {
        case .checkpoint(let computerID, let id):
            if state.dimmedNodeIDs.contains(id) {
                // A checkpoint the comparison cannot end on lights nothing under the pointer.
                if computerID != hoveredLaneID { state.hoveredLaneIDs.remove(computerID) }
            } else {
                state.hoveredNodeID = id
            }
            // The pointer shows the span a click would end the comparison on.
            if let ref = store.compareSpan(to: id) { light(ref, as: .candidate, in: &state) }
        case .span(let ref):
            if anchorID == nil, store.timelineSelection != .span(ref) { light(ref, as: .hover, in: &state) }
        case .live(let computerID):
            let ref = liveRef(computerID)
            if anchorID == nil, store.timelineSelection != .span(ref) { light(ref, as: .hover, in: &state) }
        case nil:
            break
        }

        switch store.timelineSelection {
        case .checkpoint(let computerID, let id):
            state.selectedNodeID = id
            state.selectedLaneID = computerID
        case .span(let ref):
            state.selectedLaneID = ref.computerID
            light(ref, as: .selected, in: &state)
        case nil:
            break
        }
        return state
    }

    /// The stretch since a computer's last checkpoint, which no checkpoint ends yet.
    private func liveRef(_ computerID: String) -> SpanRef {
        SpanRef(computerID: computerID, fromID: store.headCheckpoint(for: computerID)?.id, toID: SpanRef.nowID)
    }

    /// Lights a span. One that starts on a computer and ends on a fork of it is lit along the
    /// lines that join its two checkpoints; any other along the one line both are on.
    private func light(_ ref: SpanRef, as emphasis: OverviewEmphasis, in state: inout OverviewGraphState) {
        if let fromID = ref.fromID, let from = scene.node(fromID), let to = scene.node(ref.toID),
           from.laneID != to.laneID, let pieces = scene.trail(from: fromID, to: ref.toID) {
            state.trails.append(OverviewTrail(
                pieces: pieces, fromID: fromID, toID: ref.toID,
                alert: store.spanLedger(for: ref).hasCoreAlerts, emphasis: emphasis
            ))
        } else if let band = band(for: ref, selected: emphasis == .selected) {
            state.bands.append(band)
        }
    }

    /// The highlight of a span on one line: along the line of the checkpoint it ends at, from
    /// the checkpoint it starts at, with both inside its rounded ends. A span that ends now
    /// runs from the computer's last checkpoint to the open end of its line.
    private func band(for ref: SpanRef, selected: Bool) -> OverviewBand? {
        var left: CGFloat
        let right: CGFloat
        let y: CGFloat
        if ref.endsNow {
            guard let lane = scene.lane(ref.computerID), lane.reachesNow else { return nil }
            left = scene.nodes(on: lane.id).last { !$0.isStub }?.point.x ?? lane.originX
            right = lane.endX
            y = lane.railY
        } else {
            guard let end = scene.node(ref.toID) else { return nil }
            let startX = ref.fromID.flatMap { scene.node($0)?.point.x } ?? end.point.x
            left = min(startX, end.point.x)
            right = max(startX, end.point.x)
            y = end.point.y
            // A checkpoint saved before a restore sits above the line: its span is lit from
            // where the way up levels out.
            if end.isStub, startX < end.point.x {
                left = min(left + 14, right)
            }
        }

        let ledger = store.spanLedger(for: ref)
        let tone: OverviewBand.Tone = ledger.hasCoreAlerts
            ? .alert
            : (store.auditExtensionEnabled && ledger.hasAuditFindings ? .opinion : .plain)
        let half = OverviewLayout.bandHeight / 2
        return OverviewBand(
            rect: CGRect(x: left - half, y: y - half, width: right - left + 2 * half, height: 2 * half),
            tone: tone,
            selected: selected
        )
    }

    // MARK: Pointer

    private func click(at point: CGPoint) {
        focused = true
        let target = scene.target(at: point)

        // While a comparison waits for its second checkpoint, only checkpoints answer a click:
        // one the receipt can end on ends the comparison, the first checkpoint itself gives it
        // up, and any other is left alone.
        if let anchor = store.compareAnchor {
            guard case .checkpoint(_, let id)? = target else { return }
            if id == anchor.checkpointID {
                store.cancelCompare()
            } else {
                store.completeCompare(to: id)
            }
            return
        }

        // The first click of a double click has already picked what is under the pointer.
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2, target != nil, openSelection() { return }

        switch target {
        case .checkpoint(let computerID, let id):
            // Shift and a click build the receipt between the picked checkpoint and this one.
            if NSEvent.modifierFlags.contains(.shift),
               case .checkpoint(_, let pickedID)? = store.timelineSelection,
               store.canCompare(pickedID, with: id) {
                store.beginCompare(from: pickedID)
                store.completeCompare(to: id)
            } else {
                store.timelineSelection = .checkpoint(computerID: computerID, checkpointID: id)
            }
        case .span(let ref):
            store.timelineSelection = .span(ref)
        case .live(let computerID):
            store.timelineSelection = .span(liveRef(computerID))
        case nil:
            store.timelineSelection = nil
        }
    }

    /// Opens what is picked: the receipt that ends at a checkpoint, the receipt of a span, or
    /// the computer as it is now for the open end of its line.
    private func openSelection() -> Bool {
        switch store.timelineSelection {
        case .span(let ref):
            if ref.endsNow {
                store.openComputer(ref.computerID, scope: .live)
            } else {
                store.openReceipt(ref)
            }
        case .checkpoint(_, let id):
            store.openCheckpoint(id)
        case nil:
            return false
        }
        return true
    }

    // MARK: Keyboard

    /// Moves the pick with the arrow keys: along a computer's checkpoints, or to the nearest
    /// checkpoint of the computer above or below. With nothing picked, the newest is.
    private func step(columns: Int, lanes: Int) -> KeyPress.Result {
        let currentID: Int? = switch store.timelineSelection {
        case .checkpoint(_, let id): id
        case .span(let ref): ref.endsNow ? scene.nodes(on: ref.computerID).last?.id : ref.toID
        case nil: nil
        }
        guard let current = currentID.flatMap({ scene.node($0) }) else {
            guard let newest = scene.nodes.max(by: { ($0.mark.timeSeconds, $0.id) < ($1.mark.timeSeconds, $1.id) }) else {
                return .ignored
            }
            store.timelineSelection = .checkpoint(computerID: newest.laneID, checkpointID: newest.id)
            return .handled
        }

        var next: OverviewScene.Node? = nil
        if columns != 0 {
            let own = scene.nodes(on: current.laneID)
            if let index = own.firstIndex(where: { $0.id == current.id }), own.indices.contains(index + columns) {
                next = own[index + columns]
            }
        } else if let lane = scene.lane(current.laneID), scene.lanes.indices.contains(lane.index + lanes) {
            next = scene.nodes(on: scene.lanes[lane.index + lanes].id)
                .min { abs($0.point.x - current.point.x) < abs($1.point.x - current.point.x) }
        }
        guard let next else { return .ignored }
        store.timelineSelection = .checkpoint(computerID: next.laneID, checkpointID: next.id)
        return .handled
    }
}

/// The 4pt dot over the open end of a running computer's line.
private struct OverviewPulseDot: View {
    let color: Color

    @State private var dimmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 4, height: 4)
            .opacity(dimmed ? 0.3 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

// MARK: - Painter

/// Draws a scene. It holds values only, so the canvas can draw it whenever it needs to.
private struct OverviewPainter {
    let scene: OverviewScene
    let state: OverviewGraphState
    let palette: Palette

    private static let labelFont = Font.siloMono(.caption)

    func draw(_ context: GraphicsContext, size: CGSize) {
        let scale = max(context.environment.displayScale, 1)
        drawGrid(context, size: size, scale: scale)
        drawBands(context, scale: scale)
        drawTrailWashes(context, scale: scale)
        drawConnectors(context, scale: scale)
        drawLines(context, scale: scale)
        drawTrails(context, scale: scale)
        drawActivity(context, scale: scale)
        drawAuditMarks(context, scale: scale)
        drawHeads(context, scale: scale)
        drawNodes(context, scale: scale)
        drawText(context, scale: scale)
    }

    /// The y a 1.5pt line is drawn at, so that it lands on device pixels. Everything that sits
    /// on a line is centred on the same y.
    private func lineY(_ y: CGFloat, _ scale: CGFloat) -> CGFloat {
        OverviewLayout.crisp(y, width: OverviewLayout.lineWidth, scale: scale)
    }

    private func isLit(_ node: OverviewScene.Node) -> Bool {
        node.id == state.hoveredNodeID || node.id == state.selectedNodeID || node.id == state.anchorNodeID
            || state.trails.contains { $0.ends(at: node.id) }
    }

    // MARK: Grid

    private func drawGrid(_ context: GraphicsContext, size: CGSize, scale: CGFloat) {
        let hair = 1 / scale
        for lane in scene.lanes {
            let rect = CGRect(x: 0, y: lane.bottom - hair, width: size.width, height: hair)
            // A full line where the next computer hangs from none above it.
            context.fill(Path(rect), with: .color(lane.endsFamily ? palette.lineStrong : palette.line.opacity(0.5)))
        }
    }

    // MARK: Bands

    private func drawBands(_ context: GraphicsContext, scale: CGFloat) {
        let hair = 1 / scale
        for band in state.bands {
            let radius = band.rect.height / 2
            let fill: Color
            let stroke: Color
            switch band.tone {
            case .plain:
                fill = band.selected ? palette.activeFill : palette.hover
                stroke = palette.lineStrong
            case .alert:
                fill = palette.crimsonWash.opacity(band.selected ? 1 : 0.6)
                stroke = palette.crimson.opacity(0.45)
            case .opinion:
                fill = palette.opinionWash.opacity(band.selected ? 1 : 0.6)
                stroke = palette.opinionRail
            }
            context.fill(Path(roundedRect: band.rect, cornerRadius: radius, style: .continuous), with: .color(fill))
            if band.selected {
                let inner = band.rect.insetBy(dx: hair / 2, dy: hair / 2)
                context.stroke(
                    Path(roundedRect: inner, cornerRadius: radius - hair / 2, style: .continuous),
                    with: .color(stroke), lineWidth: hair
                )
            }
        }
    }

    // MARK: Lines

    /// Lit for the fork that is picked or made from the picked checkpoint, and a step less
    /// for the one under the pointer. Neither is as strong as the checkpoints themselves: the
    /// way a fork came is context for what is picked, not the thing picked.
    private func color(of connector: OverviewScene.Connector) -> Color {
        if connector.childID == state.selectedLaneID || connector.sourceID == state.selectedNodeID {
            return palette.ink2
        }
        if state.hoveredLaneIDs.contains(connector.childID) || connector.sourceID == state.hoveredNodeID {
            return palette.ink3
        }
        return palette.lineStrong
    }

    private func drawConnectors(_ context: GraphicsContext, scale: CGFloat) {
        for connector in scene.connectors {
            context.stroke(
                path(of: connector, scale: scale, broken: true),
                with: .color(color(of: connector)),
                style: StrokeStyle(lineWidth: OverviewLayout.lineWidth, lineJoin: .round)
            )
        }
    }

    /// The line from a checkpoint to the fork made from it: straight down, then round the
    /// corner onto the fork's line. With `broken` it stops short of each line it crosses.
    private func path(of connector: OverviewScene.Connector, scale: CGFloat, broken: Bool) -> Path {
        let x = OverviewLayout.crisp(connector.from.x, width: OverviewLayout.lineWidth, scale: scale)
        let endY = lineY(connector.to.y, scale)
        let radius = min(OverviewLayout.elbowRadius, max(connector.to.x - x, 0), max(endY - connector.from.y, 0))

        var path = Path()
        path.move(to: CGPoint(x: x, y: connector.from.y))
        if broken {
            for gap in connector.gaps {
                let y = lineY(gap, scale)
                path.addLine(to: CGPoint(x: x, y: y - 3.5))
                path.move(to: CGPoint(x: x, y: y + 3.5))
            }
        }
        path.addLine(to: CGPoint(x: x, y: endY - radius))
        if radius > 0.5 {
            path.addArc(
                tangent1End: CGPoint(x: x, y: endY),
                tangent2End: CGPoint(x: x + radius, y: endY),
                radius: radius
            )
            path.addLine(to: CGPoint(x: connector.to.x, y: endY))
        } else {
            path.addLine(to: CGPoint(x: x, y: endY))
        }
        return path
    }

    /// The way up to a checkpoint saved before a restore: off the line, then level.
    private func addRise(_ branch: OverviewScene.StubBranch, to path: inout Path, scale: CGFloat) {
        let startY = lineY(branch.from.y, scale)
        let endY = lineY(branch.to.y, scale)
        let run = min(24, max(branch.to.x - branch.from.x, 0) / 2)
        path.move(to: CGPoint(x: branch.from.x, y: startY))
        path.addCurve(
            to: CGPoint(x: branch.from.x + run, y: endY),
            control1: CGPoint(x: branch.from.x + run / 2, y: startY),
            control2: CGPoint(x: branch.from.x + run / 2, y: endY)
        )
        path.addLine(to: CGPoint(x: branch.to.x, y: endY))
    }

    private func drawLines(_ context: GraphicsContext, scale: CGFloat) {
        let width = OverviewLayout.lineWidth

        var lines = Path()
        for lane in scene.lanes where lane.endX > lane.originX {
            let y = lineY(lane.railY, scale)
            lines.move(to: CGPoint(x: lane.originX, y: y))
            lines.addLine(to: CGPoint(x: lane.endX, y: y))
        }
        for branch in scene.stubBranches {
            addRise(branch, to: &lines, scale: scale)
        }
        context.stroke(lines, with: .color(palette.lineStrong), style: StrokeStyle(lineWidth: width, lineJoin: .round))

        // A fork with no lane for its parent: a short dashed lead into its first checkpoint,
        // in the place of the line that would come down from the checkpoint it was made from.
        var leads = Path()
        for origin in scene.origins {
            let y = lineY(origin.point.y, scale)
            leads.move(to: CGPoint(x: origin.point.x - OverviewLayout.originLead, y: y))
            leads.addLine(to: CGPoint(x: origin.point.x - OverviewLayout.nodeSize / 2 - 1, y: y))
        }
        context.stroke(leads, with: .color(palette.lineStrong), style: StrokeStyle(lineWidth: width, dash: [2, 3]))

        // The restore itself: from the checkpoint that kept the work, down to the checkpoint
        // the computer continues at.
        for arc in scene.restoreArcs {
            let start = CGPoint(x: arc.from.x + 6.5, y: lineY(arc.from.y, scale))
            let end = CGPoint(x: arc.to.x, y: lineY(arc.to.y, scale) - 8.5)
            guard end.x - start.x > 10, end.y > start.y else { continue }

            var curve = Path()
            curve.move(to: start)
            curve.addCurve(
                to: end,
                control1: CGPoint(x: start.x + (end.x - start.x) * 0.55, y: start.y),
                control2: CGPoint(x: end.x, y: end.y - (end.y - start.y) * 0.55)
            )
            context.stroke(curve, with: .color(palette.ink2), style: StrokeStyle(lineWidth: 1.25, dash: [3, 3]))

            var arrow = Path()
            arrow.move(to: CGPoint(x: end.x - 3, y: end.y - 3.5))
            arrow.addLine(to: end)
            arrow.addLine(to: CGPoint(x: end.x + 3, y: end.y - 3.5))
            context.stroke(arrow, with: .color(palette.ink2), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
        }
    }

    // MARK: Trails

    /// The lines of a trail as one path, on the same pixels as the lines it follows.
    private func path(of trail: OverviewTrail, scale: CGFloat, broken: Bool) -> Path {
        var path = Path()
        for piece in trail.pieces {
            switch piece {
            case .rail(let fromX, let toX, let y):
                let y = lineY(y, scale)
                path.move(to: CGPoint(x: fromX, y: y))
                path.addLine(to: CGPoint(x: toX, y: y))
            case .rise(let branch):
                addRise(branch, to: &path, scale: scale)
            case .descent(let connector):
                path.addPath(self.path(of: connector, scale: scale, broken: broken))
            }
        }
        return path
    }

    /// Ink for the span that is picked, amber for the one a click would end a comparison on.
    private func color(of trail: OverviewTrail) -> Color {
        trail.emphasis == .selected ? palette.ink : palette.amber
    }

    /// The wash under a trail, as wide as a band and round at both ends, so the two checkpoints
    /// sit inside it. Crimson when a fact or a report of the span is an alert, else amber.
    /// Under the pointer alone it is the wash of any other span.
    private func drawTrailWashes(_ context: GraphicsContext, scale: CGFloat) {
        for trail in state.trails {
            let wash: Color = switch trail.emphasis {
            case .hover: trail.alert ? palette.crimsonWash.opacity(0.6) : palette.hover
            case .candidate: (trail.alert ? palette.crimsonWash : palette.amberWash).opacity(0.6)
            case .selected: trail.alert ? palette.crimsonWash : palette.amberWash
            }
            context.stroke(
                path(of: trail, scale: scale, broken: false),
                with: .color(wash),
                style: StrokeStyle(lineWidth: OverviewLayout.bandHeight, lineCap: .round, lineJoin: .round)
            )
        }
    }

    /// The trail itself, over the lines it follows: one unbroken way from the first checkpoint
    /// to the second, across the computers in between.
    private func drawTrails(_ context: GraphicsContext, scale: CGFloat) {
        for trail in state.trails where trail.drawsLine {
            context.stroke(
                path(of: trail, scale: scale, broken: true),
                with: .color(color(of: trail)),
                style: StrokeStyle(lineWidth: OverviewLayout.trailWidth, lineJoin: .round)
            )
        }
    }

    /// What fills a checkpoint at either end of a trail: the colour of the trail, or crimson
    /// for a checkpoint whose own span holds an alert. `nil` for any other checkpoint.
    private func endTint(of node: OverviewScene.Node) -> Color? {
        let trails = state.trails.filter { $0.ends(at: node.id) }
        guard let trail = trails.first(where: { $0.emphasis == .selected }) ?? trails.first else { return nil }
        return node.mark.hasCoreAlert ? palette.crimson : color(of: trail)
    }

    // MARK: Activity

    private func drawActivity(_ context: GraphicsContext, scale: CGFloat) {
        for node in scene.nodes where !node.isFirst {
            guard let lane = scene.lane(node.laneID) else { continue }
            // Past the way up for a checkpoint above the line, past the checkpoint before
            // for one on it.
            let start = node.isStub
                ? (node.fromX ?? lane.originX) + 26
                : (node.fromX ?? lane.originX) + 8
            drawBars(
                context,
                values: node.mark.activityBars,
                from: start,
                to: node.point.x - 8,
                lineY: lineY(node.point.y, scale),
                flagged: node.mark.hasCoreAlert,
                hasGap: node.mark.gapCount > 0
            )
        }
        for lane in scene.lanes {
            guard let tail = lane.tail else { continue }
            let last = scene.nodes(on: lane.id).last { !$0.isStub }
            drawBars(
                context,
                values: tail.activityBars,
                from: (last?.point.x ?? lane.originX) + 8,
                to: lane.endX - 6,
                lineY: lineY(lane.railY, scale),
                flagged: false,
                hasGap: tail.gapCount > 0
            )
        }
    }

    /// Bars that stand on a line and end at `to`, newest last. A gap in the record is one amber
    /// bar after them, and the tallest bars of a flagged span are crimson.
    private func drawBars(
        _ context: GraphicsContext,
        values: [Double],
        from: CGFloat,
        to: CGFloat,
        lineY: CGFloat,
        flagged: Bool,
        hasGap: Bool
    ) {
        let pitch = OverviewLayout.barPitch
        let room = max(Int(((to - from) / pitch).rounded(.down)), 0)
        let shown = Array(values.suffix(max(room - (hasGap ? 1 : 0), 0)))

        var peaks: Set<Int> = []
        if flagged {
            let ranked = shown.indices.sorted { shown[$0] > shown[$1] }
            peaks = Set(ranked.prefix(shown.count >= 4 ? 2 : 1))
        }

        let base = lineY - OverviewLayout.lineWidth / 2 - 2
        let count = shown.count + (hasGap && room > 0 ? 1 : 0)
        var x = to - CGFloat(count) * pitch + (pitch - OverviewLayout.barWidth)
        for (index, value) in shown.enumerated() {
            let height = max(2, (CGFloat(value) * OverviewLayout.barMaxHeight).rounded())
            let rect = CGRect(x: x, y: base - height, width: OverviewLayout.barWidth, height: height)
            context.fill(Path(rect), with: .color(peaks.contains(index) ? palette.crimson : palette.color(.factRail)))
            x += pitch
        }
        if hasGap, room > 0 {
            let height = OverviewLayout.barMaxHeight
            let rect = CGRect(x: x, y: base - height, width: OverviewLayout.barWidth, height: height)
            context.fill(Path(rect), with: .color(palette.amber))
        }
    }

    /// A hollow indigo diamond under the middle of each span the Audit extension found
    /// something in. Never crimson: it is what an extension thinks, not what Silo saw.
    private func drawAuditMarks(_ context: GraphicsContext, scale: CGFloat) {
        guard state.showsAudit else { return }
        for node in scene.nodes where node.mark.auditFindingCount > 0 {
            guard let fromX = node.fromX else { continue }
            let center = CGPoint(x: ((fromX + node.point.x) / 2).rounded(), y: lineY(node.point.y, scale) + 11)
            let half: CGFloat = 3
            var path = Path()
            path.move(to: CGPoint(x: center.x, y: center.y - half))
            path.addLine(to: CGPoint(x: center.x + half, y: center.y))
            path.addLine(to: CGPoint(x: center.x, y: center.y + half))
            path.addLine(to: CGPoint(x: center.x - half, y: center.y))
            path.closeSubpath()
            context.stroke(path, with: .color(palette.opinion), style: StrokeStyle(lineWidth: 1.25, lineJoin: .miter))
        }
    }

    // MARK: Heads and checkpoints

    /// The open end of a line: emerald while the computer runs.
    private func drawHeads(_ context: GraphicsContext, scale: CGFloat) {
        for lane in scene.lanes where lane.reachesNow {
            let y = lineY(lane.railY, scale)
            let rect = CGRect(x: lane.endX - 1, y: y - 7, width: 2, height: 14)
            context.fill(Path(rect), with: .color(lane.isRunning ? palette.emerald : palette.ink2))
        }
    }

    private func drawNodes(_ context: GraphicsContext, scale: CGFloat) {
        let width = OverviewLayout.lineWidth
        for node in scene.nodes {
            let lit = isLit(node)
            let selected = node.id == state.selectedNodeID || node.id == state.anchorNodeID
            let center = CGPoint(x: node.point.x, y: lineY(node.point.y, scale))
            let trigger = node.mark.trigger
            let squared = trigger == .beforeRestore || trigger == .beforeDrop
            let endTint = endTint(of: node)
            let tint = endTint ?? (node.mark.hasCoreAlert
                ? palette.crimson
                : (trigger == .asked ? palette.ink : palette.ink2))

            if node.id == state.hoveredNodeID {
                let halo = CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)
                context.fill(Path(ellipseIn: halo), with: .color(palette.hover))
            }

            let grow = lit ? OverviewLayout.litNodeSize - OverviewLayout.nodeSize : 0
            let side = (squared ? OverviewLayout.squareNodeSize : OverviewLayout.nodeSize) + grow
            let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
            let outline = rect.insetBy(dx: width / 2, dy: width / 2)
            let shape = squared ? Path(roundedRect: rect, cornerRadius: 2.5) : Path(ellipseIn: rect)

            // The line stays hidden under every checkpoint. The mark on it fades for one a
            // comparison cannot end on.
            context.fill(shape, with: .color(palette.canvas))
            var mark = context
            if state.dimmedNodeIDs.contains(node.id) {
                mark.opacity = OverviewLayout.dimmedOpacity
            }

            if squared {
                // Saved by Silo before a restore or a drop: a square, filled once picked.
                if selected || endTint != nil {
                    mark.fill(shape, with: .color(tint))
                }
                mark.stroke(Path(roundedRect: outline, cornerRadius: 2), with: .color(tint), lineWidth: width)
            } else {
                // Filled at either end of a trail, so the span reads as one piece of history.
                if endTint != nil {
                    mark.fill(shape, with: .color(tint))
                }
                mark.stroke(Path(ellipseIn: outline), with: .color(tint), lineWidth: width)
                if trigger == .asked {
                    // Asked for by the owner or an agent: a dot in the ring.
                    let dot = OverviewLayout.centerDotSize
                    let inner = CGRect(x: center.x - dot / 2, y: center.y - dot / 2, width: dot, height: dot)
                    mark.fill(Path(ellipseIn: inner), with: .color(endTint == nil ? tint : palette.canvas))
                }
            }

            if selected {
                let ring = rect.insetBy(dx: -2.5, dy: -2.5)
                let path = squared ? Path(roundedRect: ring, cornerRadius: 4.5) : Path(ellipseIn: ring)
                context.stroke(path, with: .color(palette.focusRing), lineWidth: Metrics.focusRingWidth)
            }
        }
    }

    // MARK: Text

    /// The number under each checkpoint, and where a fork comes from on the line that leads to
    /// it. A text that would touch one already placed is left out; lit checkpoints go first,
    /// then the newest.
    private func drawText(_ context: GraphicsContext, scale: CGFloat) {
        let advance = OverviewLayout.monoAdvance
        // The way down to a fork is never written over.
        var taken: [CGRect] = scene.connectors.map {
            CGRect(x: $0.from.x - 2, y: $0.from.y, width: 4, height: max($0.to.y - $0.from.y, 0))
        }
        func place(_ rect: CGRect) -> Bool {
            let padded = rect.insetBy(dx: -3, dy: -1)
            guard !taken.contains(where: { $0.intersects(padded) }) else { return false }
            taken.append(rect)
            return true
        }
        func text(_ string: String, lit: Bool) -> Text {
            Text(verbatim: string)
                .font(Self.labelFont)
                .foregroundStyle(lit ? palette.ink : palette.ink3)
        }

        let ordered = scene.nodes.sorted { first, second in
            let (firstLit, secondLit) = (isLit(first), isLit(second))
            if firstLit != secondLit { return firstLit }
            return (first.mark.timeSeconds, first.id) > (second.mark.timeSeconds, second.id)
        }
        var faded = context
        faded.opacity = OverviewLayout.dimmedOpacity
        for node in ordered {
            let lit = isLit(node)
            let y = lineY(node.point.y, scale)
            // The number of a checkpoint a comparison cannot end on fades with it.
            let context = state.dimmedNodeIDs.contains(node.id) ? faded : context
            if node.isStub {
                // Up and to the side, clear of the line that leaves the checkpoint and of the
                // ring around it once it is picked.
                let string = "#\(node.id) saved"
                let rect = CGRect(x: node.point.x + 11, y: y - 13, width: CGFloat(string.count) * advance, height: 12)
                if place(rect) {
                    context.draw(text(string, lit: lit), at: CGPoint(x: rect.minX, y: rect.midY), anchor: .leading)
                }
                continue
            }
            let string = "#\(node.id)"
            let width = CGFloat(string.count) * advance
            if node.isForkSource {
                // Beside the line that runs down to the fork, not across it.
                let rect = CGRect(x: node.point.x - 7 - width, y: y + 8, width: width, height: 12)
                if place(rect) {
                    context.draw(text(string, lit: lit), at: CGPoint(x: rect.maxX, y: rect.midY), anchor: .trailing)
                }
            } else {
                let rect = CGRect(x: node.point.x - width / 2, y: y + 8, width: width, height: 12)
                if place(rect) {
                    context.draw(text(string, lit: lit), at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
                }
            }
        }

        for connector in scene.connectors {
            let string = "from #\(connector.sourceID)"
            let width = CGFloat(string.count) * advance
            let y = lineY(connector.to.y, scale) - 15
            let afterElbow = connector.from.x + 14
            let beforeOrigin = connector.to.x - 12 - width
            guard beforeOrigin >= afterElbow else { continue }
            for x in [afterElbow, beforeOrigin] {
                let rect = CGRect(x: x, y: y, width: width, height: 12)
                if place(rect) {
                    context.draw(text(string, lit: false), at: CGPoint(x: rect.minX, y: rect.midY), anchor: .leading)
                    break
                }
            }
        }

        // Where a fork with no lane for its parent comes from: on its line, before the dashed
        // lead into its first checkpoint. Where the graph starts too close for that, under the
        // line, past the checkpoint's own number.
        for origin in scene.origins {
            let width = CGFloat(origin.text.count) * advance
            let y = lineY(origin.point.y, scale)
            let before = CGRect(
                x: origin.point.x - OverviewLayout.originLead - 6 - width, y: y - 6, width: width, height: 12
            )
            let under = CGRect(x: origin.point.x + 22, y: y + 8, width: width, height: 12)
            for rect in [before, under] where rect.minX >= 4 {
                if place(rect) {
                    context.draw(text(origin.text, lit: false), at: CGPoint(x: rect.minX, y: rect.midY), anchor: .leading)
                    break
                }
            }
        }
    }
}

// MARK: - Inline floating cards (compare, selection, hover)

/// A short tag in a timeline floating card.
private struct OverviewTag: Identifiable {
    let text: String
    var tone: SiloBadge.Tone = .neutral
    var id: String { text }
}

private enum OverviewAnchor {
    static func point(for target: OverviewTarget, in scene: OverviewScene) -> CGPoint? {
        switch target {
        case .checkpoint(_, let id):
            return scene.node(id)?.point
        case .span(let ref):
            return point(for: ref, in: scene)
        case .live(let computerID):
            guard let lane = scene.lane(computerID) else { return nil }
            let startX = scene.nodes(on: lane.id).last { !$0.isStub }?.point.x ?? lane.originX
            return CGPoint(x: (startX + lane.endX) / 2, y: lane.railY)
        }
    }

    static func point(for selection: TimelineSelection, in scene: OverviewScene) -> CGPoint? {
        switch selection {
        case .checkpoint(_, let id):
            return scene.node(id)?.point
        case .span(let ref):
            return point(for: ref, in: scene)
        }
    }

    private static func point(for ref: SpanRef, in scene: OverviewScene) -> CGPoint? {
        if ref.endsNow {
            guard let lane = scene.lane(ref.computerID) else { return nil }
            let startX = scene.nodes(on: lane.id).last { !$0.isStub }?.point.x ?? lane.originX
            return CGPoint(x: (startX + lane.endX) / 2, y: lane.railY)
        }
        guard let to = scene.node(ref.toID) else { return nil }
        if let fromID = ref.fromID, let from = scene.node(fromID), from.laneID == to.laneID {
            return CGPoint(x: (from.point.x + to.point.x) / 2, y: to.point.y)
        }
        return to.point
    }

    @MainActor
    static func computerName(_ computerID: String, in store: SiloStore) -> String {
        (store.computer(computerID) ?? store.droppedComputers.first { $0.id == computerID })?.name ?? computerID
    }
}

/// Compact floating pill shown at the top of the timeline only while comparing two checkpoints.
private struct OverviewCompareBanner: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let anchor: CheckpointAnchor
    let hovered: OverviewTarget?

    var body: some View {
        HStack(spacing: 10) {
            if case .checkpoint(_, let id)? = hovered, let candidate = store.compareSpan(to: id) {
                let ledger = store.spanLedger(for: candidate)
                Text(verbatim: ledger.title)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Text(verbatim: OverviewCopy.work(files: ledger.filesCount, modelCalls: ledger.modelCalls))
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
            } else {
                Text(verbatim: "Pick a checkpoint to compare with \(OverviewAnchor.computerName(anchor.computerID, in: store)) #\(anchor.checkpointID)")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
            }
            Button("Cancel") {
                store.cancelCompare()
            }
            .actionButton(palette, .subtle, compact: true)
        }
        .lineLimit(1)
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .siloFloatingPanel(palette)
    }
}

/// Anchored floating action card shown right beside the clicked checkpoint or span on the timeline.
private struct OverviewSelectionCard: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let scene: OverviewScene
    let selection: TimelineSelection
    let graphWidth: CGFloat

    @State private var confirmsRestore = false

    private static let maxCardWidth: CGFloat = 396

    var body: some View {
        if let anchor = OverviewAnchor.point(for: selection, in: scene), graphWidth > 120 {
            let width = min(Self.maxCardWidth, max(graphWidth - 24, 240))
            let x = max(12, min(anchor.x - width / 2, graphWidth - width - 12))
            let y = anchor.y + 18

            VStack(alignment: .leading, spacing: 8) {
                switch selection {
                case .checkpoint(_, let id):
                    if let mark = store.checkpoint(id) {
                        checkpointCard(mark)
                    }
                case .span(let ref):
                    spanCard(ref)
                }
            }
            .padding(10)
            .frame(width: width, alignment: .leading)
            .siloFloatingPanel(palette)
            .offset(x: x, y: y)
            .onChange(of: selection) {
                confirmsRestore = false
            }
        }
    }

    @ViewBuilder
    private func checkpointCard(_ mark: CheckpointMark) -> some View {
        let computerName = OverviewAnchor.computerName(mark.computer, in: store)
        if confirmsRestore {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "Restore \(computerName) to #\(mark.id)?")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Text("Silo saves the current state as a checkpoint before restoring.")
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Cancel") {
                        confirmsRestore = false
                    }
                    .actionButton(palette, .subtle, compact: true)
                    Button("Restore") {
                        confirmsRestore = false
                        store.restoreComputer(mark.computer, toCheckpoint: mark.id)
                    }
                    .actionButton(palette, .primary, compact: true)
                }
                .padding(.top, 2)
            }
        } else {
            let findings = store.auditFindingCount(for: mark)
            let title = mark.isPreRewindStub
                ? "\(computerName) · #\(mark.id)"
                : "\(computerName) · #\(mark.id) · \(mark.label)"
            let tags = [OverviewTag(text: mark.trigger.title)]
                + OverviewCopy.alertParts(
                    outsideRepo: mark.outsideRepoCount,
                    harnessEdits: mark.harnessEditCount,
                    droppedPackets: mark.droppedPacketsCount
                ).map { OverviewTag(text: $0, tone: .alert) }
                + (findings > 0 ? [OverviewTag(text: "Audit: \(findings)", tone: .opinion)] : [])

            headerRow(title: title, time: mark.time)
            metaRow(detail: mark.delta, tags: tags)

            HStack(spacing: 6) {
                Button("Open receipt") {
                    store.openCheckpoint(mark.id)
                }
                .actionButton(palette, .primary, compact: true)
                .help(store.spanRef(endingAt: mark.id).map { "Receipt \($0.shortRangeText)" } ?? "")

                if mark.parentID != nil,
                   let whole = store.forkSpanRef(for: mark.computer, toCheckpointID: mark.id),
                   let fromComputerID = whole.fromComputerID, let fromID = whole.fromID {
                    Button {
                        store.openReceipt(whole)
                    } label: {
                        Text(verbatim: "Since \(OverviewAnchor.computerName(fromComputerID, in: store)) #\(fromID)")
                    }
                    .actionButton(palette, .subtle, compact: true)
                }

                Spacer(minLength: 4)

                Button("Compare") {
                    store.beginCompare(from: mark.id)
                }
                .actionButton(palette, .ghost, compact: true)
                .help("Compare with another checkpoint")

                Button("Fork") {
                    store.forkComputer(mark.computer, fromCheckpoint: mark.id)
                }
                .actionButton(palette, .ghost, compact: true)

                Button("Restore") {
                    confirmsRestore = true
                }
                .actionButton(palette, .ghost, compact: true)
            }
        }
    }

    @ViewBuilder
    private func spanCard(_ ref: SpanRef) -> some View {
        let ledger = store.spanLedger(for: ref)
        let findings = store.opinions(in: ledger).filter { $0.verdict.isFinding }.count
        let tags = OverviewCopy.alertParts(of: ledger).map { OverviewTag(text: $0, tone: .alert) }
            + (ledger.gaps > 0 ? [OverviewTag(text: SpanLedger.count(ledger.gaps, "gap"), tone: .attention)] : [])
            + (findings > 0 ? [OverviewTag(text: "Audit: \(findings)", tone: .opinion)] : [])

        headerRow(title: ledger.title, time: ledger.timeRange)
        metaRow(detail: OverviewCopy.work(files: ledger.filesCount, modelCalls: ledger.modelCalls), tags: tags)

        HStack(spacing: 6) {
            Button(ledger.isLive ? "Open live" : "Open receipt") {
                if ledger.isLive {
                    store.openComputer(ledger.ref.computerID, scope: .live)
                } else {
                    store.openReceipt(ledger.ref)
                }
            }
            .actionButton(palette, .primary, compact: true)

            Button("Copy Markdown") {
                store.copySpanMarkdown(ledger)
            }
            .actionButton(palette, .subtle, compact: true)
        }
    }

    private func headerRow(title: String, time: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: title)
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(verbatim: time)
                .font(.siloMono(.caption))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
            Button {
                store.timelineSelection = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .actionButton(palette, .ghost, compact: true, iconOnly: true)
            .help("Dismiss (Esc)")
            .accessibilityLabel("Dismiss")
        }
    }

    @ViewBuilder
    private func metaRow(detail: String, tags: [OverviewTag]) -> some View {
        if tags.count <= 1 {
            HStack(spacing: 6) {
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.silo(.label))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                ForEach(tags) { tag in
                    SiloBadge(text: tag.text, palette: palette, tone: tag.tone, mono: false)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.silo(.label))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                HStack(spacing: 5) {
                    ForEach(tags.prefix(3)) { tag in
                        SiloBadge(text: tag.text, palette: palette, tone: tag.tone, mono: false)
                            .fixedSize()
                    }
                }
            }
        }
    }
}

/// Non-interactive hover callout anchored gently near the hovered checkpoint, span or live tail.
private struct OverviewHoverCallout: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let scene: OverviewScene
    let target: OverviewTarget
    let graphWidth: CGFloat

    private static let approxWidth: CGFloat = 290

    var body: some View {
        if let anchor = OverviewAnchor.point(for: target, in: scene), let info = summary, graphWidth > 120 {
            let x = max(12, min(anchor.x - Self.approxWidth / 2, graphWidth - Self.approxWidth - 12))
            let y = anchor.y + 18

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(verbatim: info.title)
                        .font(.silo(.label, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(verbatim: info.time)
                        .font(.siloMono(.caption))
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                }
                if !info.detail.isEmpty || !info.tags.isEmpty {
                    HStack(spacing: 6) {
                        if !info.detail.isEmpty {
                            Text(verbatim: info.detail)
                                .font(.silo(.caption))
                                .foregroundStyle(palette.ink2)
                                .lineLimit(1)
                        }
                        ForEach(info.tags.prefix(2)) { tag in
                            SiloBadge(text: tag.text, palette: palette, tone: tag.tone, mono: false)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: Self.approxWidth, alignment: .leading)
            .siloFloatingPanel(palette)
            .offset(x: x, y: y)
            .allowsHitTesting(false)
        }
    }

    private struct Summary {
        let title: String
        let time: String
        let detail: String
        let tags: [OverviewTag]
    }

    private var summary: Summary? {
        switch target {
        case .checkpoint(_, let id):
            guard let mark = store.checkpoint(id) else { return nil }
            let name = OverviewAnchor.computerName(mark.computer, in: store)
            let title = mark.isPreRewindStub ? "\(name) · #\(mark.id)" : "\(name) · #\(mark.id) · \(mark.label)"
            let findings = store.auditFindingCount(for: mark)
            let tags = OverviewCopy.alertParts(
                outsideRepo: mark.outsideRepoCount,
                harnessEdits: mark.harnessEditCount,
                droppedPackets: mark.droppedPacketsCount
            ).map { OverviewTag(text: $0, tone: .alert) }
                + (findings > 0 ? [OverviewTag(text: "Audit: \(findings)", tone: .opinion)] : [])
            return Summary(title: title, time: mark.time, detail: mark.delta, tags: tags)

        case .span(let ref):
            let ledger = store.spanLedger(for: ref)
            let findings = store.opinions(in: ledger).filter { $0.verdict.isFinding }.count
            let tags = OverviewCopy.alertParts(of: ledger).map { OverviewTag(text: $0, tone: .alert) }
                + (findings > 0 ? [OverviewTag(text: "Audit: \(findings)", tone: .opinion)] : [])
            return Summary(
                title: ledger.title, time: ledger.timeRange,
                detail: OverviewCopy.work(files: ledger.filesCount, modelCalls: ledger.modelCalls),
                tags: tags
            )

        case .live(let computerID):
            guard let tail = store.liveTail(for: computerID) else { return nil }
            let name = OverviewAnchor.computerName(computerID, in: store)
            let since = tail.sinceCheckpointID.map { "since #\($0)" } ?? "since start"
            return Summary(
                title: "\(name) · \(since)",
                time: "\(DayClock.text(tail.sinceSeconds, seconds: false)) → now",
                detail: OverviewCopy.work(files: tail.filesCount, modelCalls: tail.modelCalls),
                tags: tail.gapCount > 0 ? [OverviewTag(text: SpanLedger.count(tail.gapCount, "gap"), tone: .attention)] : []
            )
        }
    }
}
