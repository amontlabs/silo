import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Timeline

/// Every computer on one shared time axis, in the order of their tabs: each a peer, its line
/// running through its checkpoints to what it does now, and a fork's line coming down from the
/// checkpoint it was made from (`first-screen-branching-timeline`, `computers-are-peers`).
struct OverviewTimelineView: View {
    let store: SiloStore
    let flags: OverviewFlags
    /// Shows only the flagged computers.
    let onlyFlagged: Bool
    let onOpenNewComputer: () -> Void

    /// The width of the whole timeline, measured: it sets the width of the left column.
    @State private var width: CGFloat = 0
    /// The width of the graph, measured, so the scene is placed for it.
    @State private var graphWidth: CGFloat = 0
    @State private var selection: TimelineSelection?
    @State private var compare: TimelineCompare?

    @Environment(\.palette) private var palette

    var body: some View {
        if store.projection?.computers.isEmpty ?? true {
            zeroState
        } else {
            timeline
        }
    }

    private var railWidth: CGFloat {
        width < TimelineLayout.wideFrom ? TimelineLayout.narrowRail : TimelineLayout.wideRail
    }

    private var timeline: some View {
        let scene = TimelineScene(store: store, onlyFlagged: onlyFlagged, flags: flags, viewportWidth: graphWidth)

        return ScrollView(.vertical) {
            HStack(alignment: .top, spacing: 0) {
                TimelineRail(store: store, scene: scene, flags: flags, selectedLane: selectedLane)
                    .frame(width: railWidth)
                Hairline(vertical: true)
                    .frame(height: scene.height)
                // The graph takes the width it is offered and measures it. Its width never comes
                // from what it holds: a scroll view with a visible scroll bar would otherwise
                // report a wider content each pass and never settle.
                TimelineGraph(
                    store: store, scene: scene, viewportWidth: graphWidth, selection: $selection, compare: $compare)
                    .frame(maxWidth: .infinity)
                    .frame(height: scene.height)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { new in
                        if abs(new - graphWidth) > 0.5 { graphWidth = new }
                    }
            }
            .frame(minHeight: scene.height, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(alignment: .leading) {
            HStack(spacing: 0) {
                palette.plane.frame(width: railWidth)
                Hairline(vertical: true)
                Spacer(minLength: 0)
            }
        }
        .overlay(alignment: .top) {
            if compare != nil {
                TimelineCompareBanner(store: store, scene: scene, compare: $compare)
                    .padding(.top, TimelineLayout.headerHeight + 8)
                    .padding(.leading, railWidth)
                    .transition(.opacity)
            }
        }
        .siloAnimation(Motion.select, value: compare)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { new in
            if abs(new - width) > 0.5 { width = new }
        }
        .onChange(of: scene.nodeKeys) {
            // A pick whose checkpoint is gone, or whose computer is no longer shown, ends.
            if case .checkpoint(let key)? = selection, scene.node(key) == nil { selection = nil }
            if case .lane(let id)? = selection, scene.lane(id) == nil { selection = nil }
            if let c = compare, scene.node(c.anchor) == nil || c.target.map({ scene.node($0) == nil }) == true {
                compare = nil
            }
        }
    }

    private var selectedLane: UInt64? {
        switch selection {
        case .checkpoint(let key): key.lane
        case .lane(let id): id
        case nil: nil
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
    /// From the top of a lane down to its line.
    static let lineOffset: CGFloat = 26
    /// Room under the last lane for the card of a checkpoint picked there.
    static let bottomRoom: CGFloat = 190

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

        var id: TimelineNodeKey { key }
        var checkpoint: UInt64 { key.checkpoint }
    }

    struct Lane: Equatable, Sendable, Identifiable {
        let id: UInt64
        let index: Int
        let name: String
        let state: ComputerState
        let networkMode: NetworkMode
        let top: CGFloat
        let lineY: CGFloat
        /// Where the computer's line starts.
        let originX: CGFloat
        /// Where what it does now starts: its last checkpoint, or the start of its line.
        let tailStartX: CGFloat
        let endX: CGFloat
        let nodes: [Node]
        let parentCheckpoint: UInt64?
        /// The computer it was forked from, when that computer's checkpoints are read and shown.
        let parentLane: UInt64?
        let checkpointCount: Int
        let checkpointsRead: Bool
        let checkpointsFailed: Bool

        var bottom: CGFloat { top + TimelineLayout.laneHeight }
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
        case tail(UInt64)
    }

    private(set) var lanes: [Lane] = []
    private(set) var connectors: [Connector] = []
    private(set) var origins: [Origin] = []
    private(set) var ticks: [Tick] = []
    private(set) var width: CGFloat = 0
    private(set) var height: CGFloat = TimelineLayout.headerHeight
    private(set) var nodeKeys: [TimelineNodeKey] = []
    private var nodesByKey: [TimelineNodeKey: Node] = [:]
    private var laneIndex: [UInt64: Int] = [:]

    @MainActor
    init(store: SiloStore, onlyFlagged: Bool, flags: OverviewFlags, viewportWidth: CGFloat) {
        guard let p = store.projection else { return }
        let rows = store.peerTabOrder.compactMap { p.computer($0) }
            .filter { !onlyFlagged || flags.reason($0.id) != nil }
        let shown = Set(rows.map(\.id))

        // Each computer's checkpoints, each once, oldest first.
        struct Pending {
            let row: ComputerRow
            let parentLane: UInt64?
            let checkpoints: [CheckpointRow]
            let state: LoadState<[CheckpointRow]>?
        }
        var pending: [Pending] = []
        for row in rows {
            let state = store.checkpointsByComputer[row.id]
            let parentLane = store.parentComputerId(for: row).flatMap { shown.contains($0) ? $0 : nil }
            var seen = Set<UInt64>()
            let list = (state?.value ?? [])
                .filter { seen.insert($0.id).inserted }
                // The checkpoint a fork was made from is drawn on the computer it belongs to.
                .filter { parentLane == nil || $0.id != row.parentCheckpoint }
                .sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
            pending.append(Pending(row: row, parentLane: parentLane, checkpoints: list, state: state))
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
        for item in pending {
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

        // Lanes, top to bottom in tab order.
        for (index, item) in pending.enumerated() {
            let top = TimelineLayout.headerHeight + CGFloat(index) * TimelineLayout.laneHeight
            let lineY = top + TimelineLayout.lineOffset
            let nodes = item.checkpoints.map { cp -> Node in
                let key = TimelineNodeKey(lane: item.row.id, checkpoint: cp.id)
                let x = columnOf[key].flatMap { xOf[$0] } ?? TimelineLayout.leftPad
                return Node(
                    key: key, point: CGPoint(x: x, y: lineY), trigger: cp.trigger,
                    name: cp.label.flatMap { $0.isEmpty ? nil : $0 }, createdAtNs: cp.createdAtNs,
                    isHead: item.row.lastCheckpoint == cp.id)
            }
            for node in nodes { nodesByKey[node.key] = node }
            nodeKeys += nodes.map(\.key)
            laneIndex[item.row.id] = index
            let firstX = nodes.first?.point.x
            let origin: CGFloat = if item.row.parentCheckpoint != nil, item.parentLane == nil {
                max((firstX ?? TimelineLayout.leftPad + TimelineLayout.originLead) - TimelineLayout.originLead, 6)
            } else {
                firstX ?? TimelineLayout.leftPad
            }
            lanes.append(Lane(
                id: item.row.id, index: index, name: item.row.name, state: item.row.state,
                networkMode: item.row.networkMode, top: top, lineY: lineY, originX: origin,
                tailStartX: nodes.last?.point.x ?? origin, endX: endX, nodes: nodes,
                parentCheckpoint: item.row.parentCheckpoint, parentLane: item.parentLane,
                checkpointCount: item.checkpoints.count + (item.parentLane != nil && item.state?.value?.contains { $0.id == item.row.parentCheckpoint } == true ? 1 : 0),
                checkpointsRead: item.state?.value != nil,
                checkpointsFailed: item.state?.error != nil && item.state?.value == nil))
        }

        // Forks: their line starts under (or over) the checkpoint they were made from.
        for (i, lane) in lanes.enumerated() {
            guard let parent = lane.parentCheckpoint else { continue }
            if let parentLane = lane.parentLane,
               let source = nodesByKey[TimelineNodeKey(lane: parentLane, checkpoint: parent)] {
                connectors.append(Connector(
                    source: source.key, lane: lane.id, from: source.point,
                    to: CGPoint(x: source.point.x, y: lane.lineY)))
                lanes[i] = lane.startingAt(source.point.x)
            } else {
                origins.append(Origin(lane: lane.id, point: CGPoint(x: lane.originX, y: lane.lineY), parent: parent))
            }
        }

        height = TimelineLayout.headerHeight + CGFloat(lanes.count) * TimelineLayout.laneHeight + TimelineLayout.bottomRoom
    }

    func node(_ key: TimelineNodeKey) -> Node? { nodesByKey[key] }

    func lane(_ id: UInt64) -> Lane? { laneIndex[id].map { lanes[$0] } }

    /// What is under a point of the canvas: a checkpoint, or the line of what a computer does now.
    func target(at point: CGPoint) -> Target? {
        guard point.y >= TimelineLayout.headerHeight else { return nil }
        let index = Int((point.y - TimelineLayout.headerHeight) / TimelineLayout.laneHeight)
        guard lanes.indices.contains(index) else { return nil }
        let lane = lanes[index]
        let near = lane.nodes.min { abs($0.point.x - point.x) < abs($1.point.x - point.x) }
        if let near, hypot(near.point.x - point.x, near.point.y - point.y) <= TimelineLayout.hitRadius {
            return .node(near.key)
        }
        if abs(point.y - lane.lineY) <= 12, point.x > lane.tailStartX + 6, point.x <= lane.endX + 8 {
            return .tail(lane.id)
        }
        return nil
    }

    /// The computers `lane` was forked from, nearest first, as far as they are shown.
    func ancestors(of lane: UInt64) -> [UInt64] {
        var chain: [UInt64] = []
        var current = self.lane(lane)?.parentLane
        while let c = current, !chain.contains(c) {
            chain.append(c)
            current = self.lane(c)?.parentLane
        }
        return chain
    }

    /// The receipt between two checkpoints: along one computer, older first, or from a
    /// checkpoint of a computer to one of a fork made from it. nil for any other two.
    func span(_ a: TimelineNodeKey, _ b: TimelineNodeKey) -> TimelineSpan? {
        guard a != b, let na = node(a), let nb = node(b), a.checkpoint != b.checkpoint else { return nil }
        if a.lane == b.lane {
            let (from, to) = (na.createdAtNs, a.checkpoint) <= (nb.createdAtNs, b.checkpoint) ? (a, b) : (b, a)
            return TimelineSpan(computer: a.lane, span: ReceiptSpan(from: from.checkpoint, to: to.checkpoint))
        }
        if ancestors(of: b.lane).contains(a.lane) {
            return TimelineSpan(computer: b.lane, span: ReceiptSpan(from: a.checkpoint, to: b.checkpoint))
        }
        if ancestors(of: a.lane).contains(b.lane) {
            return TimelineSpan(computer: a.lane, span: ReceiptSpan(from: b.checkpoint, to: a.checkpoint))
        }
        return nil
    }
}

private extension TimelineScene.Lane {
    func startingAt(_ x: CGFloat) -> TimelineScene.Lane {
        TimelineScene.Lane(
            id: id, index: index, name: name, state: state, networkMode: networkMode, top: top, lineY: lineY,
            originX: x, tailStartX: nodes.last?.point.x ?? x, endX: endX, nodes: nodes,
            parentCheckpoint: parentCheckpoint, parentLane: parentLane, checkpointCount: checkpointCount,
            checkpointsRead: checkpointsRead, checkpointsFailed: checkpointsFailed)
    }
}

// MARK: - Axis

/// Where each moment sits across the timeline. Every column gets at least `minStep`, so two
/// checkpoints never touch however close in time; what is left of the width is shared by time,
/// a long quiet stretch counting as no longer than `longestCountedStretch`. When the columns
/// need more than the width there is, the timeline is wider and scrolls.
struct TimelineAxis {
    let positions: [CGFloat]
    let width: CGFloat
    let ticks: [TimelineScene.Tick]

    init(times: [Int64], viewportWidth: CGFloat) {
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
        let stretches = zip(times, times.dropFirst()).map { Double($1 - $0) / 1_000_000_000 }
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

// MARK: - Left column

/// One row per computer, level with its line: its state, its name (a click opens it live), its
/// network mode, and its checkpoints or the checkpoint it was forked from.
private struct TimelineRail: View {
    let store: SiloStore
    let scene: TimelineScene
    let flags: OverviewFlags
    let selectedLane: UInt64?

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("Computers")
                .padding(.horizontal, 12)
                .frame(height: TimelineLayout.headerHeight)
            ForEach(scene.lanes) { lane in
                TimelineLaneCell(
                    store: store, lane: lane, flag: flags.reason(lane.id), selected: lane.id == selectedLane)
            }
            Spacer(minLength: 0)
        }
        .frame(height: scene.height, alignment: .top)
    }
}

private struct TimelineLaneCell: View {
    let store: SiloStore
    let lane: TimelineScene.Lane
    let flag: String?
    let selected: Bool

    @State private var hovering = false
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
                            .accessibilityLabel(flag)
                    }
                }
                HStack(spacing: 6) {
                    NetworkModeBadge(mode: lane.networkMode, compact: true)
                    if let parent = lane.parentCheckpoint {
                        Text(verbatim: "from #\(parent)")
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: TimelineLayout.laneHeight)
            .background(selected ? palette.activeFill : hovering ? palette.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .siloAnimation(Motion.hover, value: hovering)
        .help("Open \(lane.name)")
        .overlay(alignment: .bottom) { Hairline(color: palette.line.opacity(0.5)) }
        .accessibilityLabel("\(lane.name), \(lane.state.title)")
        .accessibilityHint("Opens the computer live")
    }

    /// How many checkpoints the computer has: the timeline's checkpoint mark and the number.
    @ViewBuilder private var count: some View {
        if lane.checkpointsFailed {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.ink3)
                .help("Checkpoints could not be read")
                .accessibilityLabel("Checkpoints could not be read")
        } else if !lane.checkpointsRead {
            BusySpinner(size: 9, color: palette.ink3)
                .help("Reading checkpoints")
        } else {
            let text = lane.checkpointCount == 1 ? "1 checkpoint" : "\(lane.checkpointCount) checkpoints"
            HStack(spacing: 4) {
                Circle()
                    .fill(palette.ink3)
                    .frame(width: 5, height: 5)
                Text(verbatim: "\(lane.checkpointCount)")
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                    .monospacedDigit()
            }
            .fixedSize()
            .help(text)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
        }
    }
}

// MARK: - Graph

/// Every computer's line on one canvas, so a fork's line runs from the checkpoint it came from
/// across the lanes between without a seam. The canvas is only as wide as what shows: it draws
/// the part of the timeline scrolled into view, so a long history never makes one huge image.
private struct TimelineGraph: View {
    let store: SiloStore
    let scene: TimelineScene
    let viewportWidth: CGFloat
    @Binding var selection: TimelineSelection?
    @Binding var compare: TimelineCompare?

    @State private var hovered: TimelineScene.Target?
    @State private var scrollX: CGFloat = 0
    @State private var position = ScrollPosition(edge: .trailing)
    @FocusState private var focused: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        let painter = TimelinePainter(scene: scene, state: paintState, palette: palette)

        ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: scene.width, height: scene.height)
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
                transitionMarks
                if compare == nil, case .checkpoint(let key)? = selection, let node = scene.node(key) {
                    TimelineCheckpointCard(
                        store: store, node: node, selection: $selection, compare: $compare
                    )
                    .frame(width: cardWidth)
                    .offset(x: cardX(for: node), y: node.point.y + 16)
                    .id(key)
                }
            }
            .frame(width: scene.width, height: scene.height, alignment: .topLeading)
        }
        .scrollPosition($position)
        .scrollIndicators(.automatic)
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, new in
            scrollX = new
        }
        .background(alignment: .topLeading) {
            Canvas(rendersAsynchronously: false) { context, size in
                painter.draw(context, size: size, offset: scrollX)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.leftArrow) { step(columns: -1, lanes: 0) }
        .onKeyPress(.rightArrow) { step(columns: 1, lanes: 0) }
        .onKeyPress(.upArrow) { step(columns: 0, lanes: -1) }
        .onKeyPress(.downArrow) { step(columns: 0, lanes: 1) }
        .onKeyPress(.return) { openSelection() ? .handled : .ignored }
        .onKeyPress(.escape) {
            if compare != nil {
                compare = nil
            } else if selection != nil {
                selection = nil
            } else {
                return .ignored
            }
            return .handled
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

    private var cardWidth: CGFloat {
        min(392, max(viewportWidth - 16, 240))
    }

    /// The card's left edge: centred under its checkpoint, kept inside what shows.
    private func cardX(for node: TimelineScene.Node) -> CGFloat {
        let visibleLeft = scrollX + 8
        let visibleRight = scrollX + viewportWidth - cardWidth - 8
        return max(visibleLeft, min(node.point.x - cardWidth / 2, max(visibleRight, visibleLeft)))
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

    // MARK: State

    private var paintState: TimelinePaintState {
        var state = TimelinePaintState()
        if case .node(let key)? = hovered { state.hovered = key }
        if case .tail(let id)? = hovered { state.hoveredTail = id }
        switch selection {
        case .checkpoint(let key): state.selected = key
        case .lane(let id): state.selectedLane = id
        case nil: break
        }
        if let compare {
            state.anchor = compare.anchor
            state.target = compare.target
            // While a receipt waits for its second checkpoint, those it cannot end on step back.
            if compare.target == nil {
                state.dimmed = Set(scene.nodeKeys.filter { $0 != compare.anchor && scene.span(compare.anchor, $0) == nil })
            }
        }
        state.viewportWidth = viewportWidth
        return state
    }

    // MARK: Pointer

    private func click(at point: CGPoint) {
        focused = true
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

        switch target {
        case .node(let key):
            selection = selection == .checkpoint(key) ? nil : .checkpoint(key)
        case .tail(let id):
            store.openComputer(id)
        case nil:
            selection = nil
        }
    }

    private func openSelection() -> Bool {
        if let compare, let target = compare.target, let span = scene.span(compare.anchor, target) {
            return store.openReceipt(computer: span.computer, span: span.span)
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
    /// computer above or below. With nothing picked, the newest checkpoint is.
    private func step(columns: Int, lanes: Int) -> KeyPress.Result {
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
                pick(.checkpoint(newest.key), x: newest.point.x)
            } else if let first = scene.lanes.first {
                pick(.lane(first.id), x: first.endX)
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
                pick(.checkpoint(nodes[next].key), x: nodes[next].point.x)
            } else if columns > 0, current.index != nil {
                pick(.lane(current.lane.id), x: current.lane.endX)
            }
            return .handled
        }

        let target = current.lane.index + lanes
        guard scene.lanes.indices.contains(target) else { return .handled }
        let lane = scene.lanes[target]
        if current.index != nil, let nearest = lane.nodes.min(by: { abs($0.point.x - current.x) < abs($1.point.x - current.x) }) {
            pick(.checkpoint(nearest.key), x: nearest.point.x)
        } else {
            pick(.lane(lane.id), x: lane.endX)
        }
        return .handled
    }

    /// Picks and scrolls what is picked into view.
    private func pick(_ new: TimelineSelection, x: CGFloat) {
        selection = new
        if x < scrollX + 40 || x > scrollX + viewportWidth - 40 {
            position.scrollTo(x: max(min(x - viewportWidth / 2, scene.width - viewportWidth), 0))
        }
    }
}

// MARK: - Painter

/// What the pointer, the pick and a receipt being picked light.
struct TimelinePaintState: Equatable {
    var hovered: TimelineNodeKey?
    var hoveredTail: UInt64?
    var selected: TimelineNodeKey?
    var selectedLane: UInt64?
    var anchor: TimelineNodeKey?
    var target: TimelineNodeKey?
    var dimmed: Set<TimelineNodeKey> = []
    var viewportWidth: CGFloat = 0
}

/// Draws a scene, in the part of it scrolled into view. It holds values only.
private struct TimelinePainter {
    let scene: TimelineScene
    let state: TimelinePaintState
    let palette: Palette

    func draw(_ context: GraphicsContext, size: CGSize, offset: CGFloat) {
        var context = context
        let scale = max(context.environment.displayScale, 1)
        context.translateBy(x: -offset, y: 0)
        let visible = (offset - 60)...(offset + size.width + 60)

        drawGrid(context, visible: visible, scale: scale)
        drawSpanWash(context, scale: scale)
        drawConnectors(context, scale: scale)
        drawLines(context, scale: scale)
        drawTails(context, scale: scale)
        drawNodes(context, visible: visible, scale: scale)
        drawText(context, visible: visible)
    }

    private func y(_ value: CGFloat, _ scale: CGFloat) -> CGFloat {
        TimelineLayout.crisp(value, width: TimelineLayout.lineWidth, scale: scale)
    }

    // MARK: Grid

    private func drawGrid(_ context: GraphicsContext, visible: ClosedRange<CGFloat>, scale: CGFloat) {
        let hair = 1 / scale
        let bottom = TimelineLayout.headerHeight + CGFloat(scene.lanes.count) * TimelineLayout.laneHeight
        for tick in scene.ticks where visible.contains(tick.x) {
            let x = (tick.x * scale).rounded() / scale
            context.fill(
                Path(CGRect(x: x, y: TimelineLayout.headerHeight - 4, width: hair, height: bottom - TimelineLayout.headerHeight + 4)),
                with: .color(palette.line.opacity(0.5)))
        }
        let left = visible.lowerBound
        let width = visible.upperBound - visible.lowerBound
        context.fill(Path(CGRect(x: left, y: TimelineLayout.headerHeight - hair, width: width, height: hair)), with: .color(palette.line))
        for lane in scene.lanes {
            if lane.id == state.selectedLane || lane.id == state.hoveredTail {
                let band = CGRect(x: lane.tailStartX, y: lane.lineY - 9, width: lane.endX - lane.tailStartX + 4, height: 18)
                context.fill(
                    Path(roundedRect: band, cornerRadius: 9, style: .continuous),
                    with: .color(lane.id == state.selectedLane ? palette.activeFill : palette.hover))
            }
            context.fill(Path(CGRect(x: left, y: lane.bottom - hair, width: width, height: hair)), with: .color(palette.line.opacity(0.5)))
        }
    }

    /// The wash of a receipt being picked, along one line or from one line down to a fork's.
    private func drawSpanWash(_ context: GraphicsContext, scale: CGFloat) {
        guard let anchor = state.anchor, let anchorNode = scene.node(anchor) else { return }
        let end = state.target ?? state.hovered
        guard let end, let endNode = scene.node(end), scene.span(anchor, end) != nil else { return }
        var path = Path()
        if anchor.lane == end.lane {
            path.move(to: CGPoint(x: anchorNode.point.x, y: y(anchorNode.point.y, scale)))
            path.addLine(to: CGPoint(x: endNode.point.x, y: y(endNode.point.y, scale)))
        } else {
            let (from, to) = scene.ancestors(of: end.lane).contains(anchor.lane) ? (anchorNode, endNode) : (endNode, anchorNode)
            path.move(to: CGPoint(x: from.point.x, y: y(from.point.y, scale)))
            path.addLine(to: CGPoint(x: from.point.x, y: y(to.point.y, scale)))
            path.addLine(to: CGPoint(x: to.point.x, y: y(to.point.y, scale)))
        }
        let wash = state.target != nil ? palette.amberWash : palette.amberWash.opacity(0.6)
        context.stroke(path, with: .color(wash), style: StrokeStyle(lineWidth: 16, lineCap: .round, lineJoin: .round))
        context.stroke(path, with: .color(palette.amber), style: StrokeStyle(lineWidth: TimelineLayout.tailWidth, lineCap: .round, lineJoin: .round))
    }

    // MARK: Lines

    private func drawConnectors(_ context: GraphicsContext, scale: CGFloat) {
        for connector in scene.connectors {
            let lit = connector.lane == state.selectedLane || connector.source == state.selected
                || connector.lane == state.selected?.lane || connector.lane == state.hoveredTail
            let x = TimelineLayout.crisp(connector.from.x, width: TimelineLayout.lineWidth, scale: scale)
            let endY = y(connector.to.y, scale)
            let startY = y(connector.from.y, scale)
            let down = endY >= startY
            let r = min(TimelineLayout.elbow, abs(endY - startY) / 2)
            var path = Path()
            // Leaves the checkpoint's mark from its edge, then turns onto the fork's line.
            path.move(to: CGPoint(x: x, y: startY + (down ? 1 : -1) * TimelineLayout.nodeSize / 2))
            path.addLine(to: CGPoint(x: x, y: endY - (down ? 1 : -1) * r))
            path.addQuadCurve(to: CGPoint(x: x + r, y: endY), control: CGPoint(x: x, y: endY))
            context.stroke(
                path, with: .color(lit ? palette.ink2 : palette.lineStrong),
                style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, lineCap: .round, lineJoin: .round))
        }
    }

    private func drawLines(_ context: GraphicsContext, scale: CGFloat) {
        var lines = Path()
        for lane in scene.lanes where lane.tailStartX > lane.originX {
            let ly = y(lane.lineY, scale)
            let start = lane.parentLane != nil ? lane.originX + min(TimelineLayout.elbow, 4) : lane.originX
            lines.move(to: CGPoint(x: start, y: ly))
            lines.addLine(to: CGPoint(x: lane.tailStartX, y: ly))
        }
        context.stroke(lines, with: .color(palette.lineStrong), lineWidth: TimelineLayout.lineWidth)

        // A fork whose parent checkpoint is on no computer shown: a dashed lead into its line.
        var leads = Path()
        for origin in scene.origins {
            let ly = y(origin.point.y, scale)
            leads.move(to: CGPoint(x: max(origin.point.x - TimelineLayout.originLead, 2), y: ly))
            leads.addLine(to: CGPoint(x: origin.point.x, y: ly))
        }
        context.stroke(leads, with: .color(palette.ink3), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, dash: [2, 3]))
    }

    /// What each computer does now, from its last checkpoint to the end of its line: emerald
    /// while it runs, muted while paused, ended by a cap while stopped, dashed while changing.
    private func drawTails(_ context: GraphicsContext, scale: CGFloat) {
        for lane in scene.lanes {
            let ly = y(lane.lineY, scale)
            let start = lane.nodes.isEmpty ? lane.tailStartX : lane.tailStartX + TimelineLayout.nodeSize / 2 + 1
            var path = Path()
            path.move(to: CGPoint(x: start, y: ly))
            path.addLine(to: CGPoint(x: lane.endX, y: ly))
            switch lane.state {
            case .running:
                context.stroke(path, with: .color(palette.emerald), style: StrokeStyle(lineWidth: TimelineLayout.tailWidth, lineCap: .butt))
                context.fill(Path(CGRect(x: lane.endX - 1, y: ly - 7, width: 2.5, height: 14)), with: .color(palette.emerald))
            case .paused:
                context.stroke(path, with: .color(palette.ink3), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth))
                for dx in [-3.0, 1.0] {
                    context.fill(Path(CGRect(x: lane.endX + dx, y: ly - 5, width: 1.5, height: 10)), with: .color(palette.ink2))
                }
            case .stopped:
                context.stroke(path, with: .color(palette.lineStrong), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth))
                context.fill(Path(CGRect(x: lane.endX - 0.75, y: ly - 5, width: 1.5, height: 10)), with: .color(palette.ink2))
            case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
                path = Path()
                path.move(to: CGPoint(x: start, y: ly))
                path.addLine(to: CGPoint(x: lane.endX - 8, y: ly))
                context.stroke(path, with: .color(palette.ink2), style: StrokeStyle(lineWidth: TimelineLayout.lineWidth, dash: [3, 3]))
            }
        }
    }

    // MARK: Checkpoints

    private func drawNodes(_ context: GraphicsContext, visible: ClosedRange<CGFloat>, scale: CGFloat) {
        let width = TimelineLayout.lineWidth
        for lane in scene.lanes {
            for node in lane.nodes where visible.contains(node.point.x) {
                let center = CGPoint(x: node.point.x, y: y(node.point.y, scale))
                let key = node.key
                let picked = key == state.selected || key == state.anchor || key == state.target
                var mark = context
                if state.dimmed.contains(key) { mark.opacity = 0.28 }

                if key == state.hovered, !state.dimmed.contains(key) {
                    let halo = CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)
                    context.fill(Path(ellipseIn: halo), with: .color(palette.hover))
                }

                let tint: Color = key == state.anchor || key == state.target ? palette.amber : palette.ink
                switch node.trigger {
                case .asked:
                    // Asked for by someone: a solid checkpoint.
                    let side = TimelineLayout.nodeSize
                    let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                    mark.fill(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(palette.canvas))
                    mark.fill(Path(ellipseIn: rect), with: .color(tint))
                case .beforeRestore, .beforeDrop:
                    // Saved by Silo before a restore or a drop: a hollow diamond.
                    let half = TimelineLayout.nodeSize / 2 + 1
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: center.x, y: center.y - half))
                    diamond.addLine(to: CGPoint(x: center.x + half, y: center.y))
                    diamond.addLine(to: CGPoint(x: center.x, y: center.y + half))
                    diamond.addLine(to: CGPoint(x: center.x - half, y: center.y))
                    diamond.closeSubpath()
                    mark.fill(diamond, with: .color(picked ? tint : palette.canvas))
                    mark.stroke(diamond, with: .color(picked ? tint : palette.ink2), style: StrokeStyle(lineWidth: width, lineJoin: .miter))
                case .scheduled:
                    // Taken on a schedule: a small dot.
                    let side = TimelineLayout.scheduledSize + (picked ? 2 : 0)
                    let rect = CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
                    mark.fill(Path(ellipseIn: rect.insetBy(dx: -1.5, dy: -1.5)), with: .color(palette.canvas))
                    mark.fill(Path(ellipseIn: rect), with: .color(picked ? tint : palette.ink2))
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
                }
            }
        }
    }

    // MARK: Text

    /// The time over each column that has room, the number under each checkpoint that has room,
    /// and the parent checkpoint of a fork whose parent is not shown. Picked checkpoints go first.
    private func drawText(_ context: GraphicsContext, visible: ClosedRange<CGFloat>) {
        for tick in scene.ticks where visible.contains(tick.x) {
            context.draw(
                Text(verbatim: tick.text).font(.siloMono(.caption)).foregroundStyle(palette.ink3),
                at: CGPoint(x: tick.x, y: TimelineLayout.headerHeight / 2), anchor: .center)
        }
        let advance: CGFloat = 6.2
        for lane in scene.lanes {
            var taken: [ClosedRange<CGFloat>] = []
            let order = lane.nodes.filter { visible.contains($0.point.x) }.sorted { a, b in
                let pa = a.key == state.selected || a.key == state.hovered
                let pb = b.key == state.selected || b.key == state.hovered
                return pa != pb ? pa : a.point.x > b.point.x
            }
            for node in order {
                let text = "#\(node.checkpoint)"
                let half = CGFloat(text.count) * advance / 2
                // Kept inside the canvas when the checkpoint sits near its left edge.
                let x = max(node.point.x, half + 2)
                let span = (x - half - 3)...(x + half + 3)
                guard !taken.contains(where: { $0.overlaps(span) }) else { continue }
                taken.append(span)
                let lit = node.key == state.selected || node.key == state.hovered
                var label = context
                if state.dimmed.contains(node.key) { label.opacity = 0.28 }
                label.draw(
                    Text(verbatim: text).font(.siloMono(.caption, weight: lit ? .semibold : .regular))
                        .foregroundStyle(lit ? palette.ink : palette.ink3),
                    at: CGPoint(x: x, y: node.point.y + 15), anchor: .center)
            }
        }
        for origin in scene.origins {
            context.draw(
                Text(verbatim: "from #\(origin.parent)").font(.siloMono(.caption)).foregroundStyle(palette.ink2),
                at: CGPoint(x: max(origin.point.x - TimelineLayout.originLead, 2), y: origin.point.y - 12), anchor: .leading)
        }
    }
}

// MARK: - Checkpoint card

/// The card under a picked checkpoint: what it is, and what can be done from it.
private struct TimelineCheckpointCard: View {
    let store: SiloStore
    let node: TimelineScene.Node
    @Binding var selection: TimelineSelection?
    @Binding var compare: TimelineCompare?

    private enum Step { case actions, fork, restore }

    @State private var step = Step.actions
    @State private var forkName = ""
    @State private var busy = false

    @Environment(\.palette) private var palette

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
        .siloAnimation(Motion.select, value: step)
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
    }

    @ViewBuilder private var secondaryButtons: some View {
        ActionButton(title: "Compare from here", role: .ghost, size: .compact) {
            compare = TimelineCompare(anchor: node.key)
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
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    step = .actions
                }
                .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, size: .compact, isBusy: busy) {
                    submitFork()
                }
                .disabled(trimmedName.isEmpty)
            }
        }
    }

    private var trimmedName: String {
        forkName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitFork() {
        let name = trimmedName
        guard !busy, !name.isEmpty else { return }
        busy = true
        let (c, cp) = (computer, node.checkpoint)
        Task {
            await store.perform(.fork(computer: c, checkpoint: cp, name: name))
            busy = false
            selection = nil
        }
    }

    private var restore: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "Restore \(computerName) to #\(node.checkpoint)?")
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            Text("Its disk goes back to this checkpoint.")
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                    step = .actions
                }
                .keyboardShortcut(.cancelAction)
                ActionButton(title: "Restore", role: .primary, size: .compact, isBusy: busy) {
                    runRestore()
                }
            }
        }
    }

    private func runRestore() {
        guard !busy else { return }
        busy = true
        let (c, cp) = (computer, node.checkpoint)
        Task {
            await store.perform(.restoreCheckpoint(computer: c, checkpoint: cp))
            busy = false
            selection = nil
        }
    }
}

// MARK: - Compare banner

/// Over the timeline while a receipt is picked: which checkpoint it starts at, then the receipt
/// to open.
private struct TimelineCompareBanner: View {
    let store: SiloStore
    let scene: TimelineScene
    @Binding var compare: TimelineCompare?

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            if let compare, let target = compare.target, let span = scene.span(compare.anchor, target) {
                Text(verbatim: "Compare \(span.span.spanText)")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                ActionButton(title: "Open receipt \(span.span.spanText)", role: .primary, size: .compact) {
                    store.openReceipt(computer: span.computer, span: span.span)
                    self.compare = nil
                }
            } else if let compare {
                Text(verbatim: "Pick a checkpoint to compare with #\(compare.anchor.checkpoint)")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
            }
            ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                compare = nil
            }
        }
        .lineLimit(1)
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .siloFloatingPanel()
    }
}
