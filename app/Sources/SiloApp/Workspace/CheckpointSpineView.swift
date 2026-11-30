import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

/// A computer's checkpoints on one line, oldest at the left, the live end at the right.
///
/// - A click on a checkpoint `#B` opens the receipt that ends at `#B`.
/// - A Shift-click, or a drag from `#A` to `#B`, opens the receipt between them.
/// - The mark below the line at the left of a fork is the checkpoint it was made from, on its
///   base computer.
/// - `+` saves a checkpoint; `Live` goes back to the computer live.
struct CheckpointSpineView: View {
    let store: SiloStore
    let computer: ComputerRow
    let scope: ComputerScope

    @State private var hovered: SpineTarget?
    /// The node last clicked without Shift, and the scope that click opened: a Shift-click
    /// stretches from it only while that scope is still the one shown.
    @State private var anchor: SpineAnchor?
    @State private var drag: SpineDrag?
    @State private var showsPicker = false
    @State private var showsCreate = false
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id)
        // The widest arrangement that fits: the readout goes first when room is short, then the
        // picker; whatever is left is clipped to the spine's own frame, never drawn over the bar.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                track(checkpoints, minWidth: 96)
                pickerButton(checkpoints)
                SpineReadout(hovered: hovered, scope: scope, liveSince: checkpoints.last?.id, computer: computer, store: store)
                    // Its ideal width is fixed, so what it says on hover never changes which
                    // arrangement fits.
                    .frame(minWidth: 140, idealWidth: 140, maxWidth: 220, alignment: .leading)
                Spacer(minLength: 0)
                createButton
                liveButton
            }
            HStack(spacing: 4) {
                track(checkpoints, minWidth: 72)
                pickerButton(checkpoints)
                Spacer(minLength: 0)
                createButton
                liveButton
            }
            HStack(spacing: 4) {
                track(checkpoints, minWidth: 40)
                createButton
                liveButton
            }
        }
        .clipped()
        // On the container, so `+N` opens the picker in every arrangement.
        .popover(isPresented: $showsPicker, arrowEdge: .bottom) {
            SpinePicker(store: store, computer: computer, checkpoints: checkpoints) { showsPicker = false }
        }
        .onChange(of: scope) {
            if anchor?.scope != scope { anchor = nil }
        }
    }

    private func track(_ checkpoints: [CheckpointRow], minWidth: CGFloat) -> some View {
        GeometryReader { geometry in
            let layout = SpineLayout(width: geometry.size.width, count: checkpoints.count, origin: computer.parentCheckpoint)
            ZStack(alignment: .leading) {
                canvas(checkpoints: checkpoints, layout: layout)
                if layout.hiddenCount > 0 {
                    // Its own slot at the left of the line, which no node uses.
                    let label = layout.hiddenCount == 1 ? "1 earlier checkpoint" : "\(layout.hiddenCount) earlier checkpoints"
                    Button {
                        showsPicker = true
                    } label: {
                        Text(verbatim: "+\(layout.hiddenCount)")
                            .font(.siloMono(.small, weight: .medium))
                    }
                    .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
                    .focusEffectDisabled()
                    .frame(width: layout.overflowWidth - 4)
                    .help(label)
                    .accessibilityLabel(label)
                }
            }
        }
        // As wide as the checkpoints need, so the readout keeps the rest.
        .frame(minWidth: minWidth, maxWidth: max(minWidth, SpineLayout.idealWidth(count: checkpoints.count, origin: computer.parentCheckpoint)))
        .frame(height: WorkspaceMetrics.barHeight)
        .layoutPriority(1)
    }

    private func pickerButton(_ checkpoints: [CheckpointRow]) -> some View {
        IconButton(symbol: "arrow.left.and.right", title: "Pick a receipt", compact: true, isOn: showsPicker) {
            showsPicker.toggle()
        }
    }

    // MARK: Drawing

    private func canvas(checkpoints: [CheckpointRow], layout: SpineLayout) -> some View {
        let picture = SpinePicture(
            checkpoints: checkpoints, layout: layout, scope: scope, hovered: drag == nil ? hovered : nil,
            drag: drag, isRunning: computer.state == .running, palette: palette, pixel: 1 / max(displayScale, 1))
        return Canvas { context, size in
            picture.draw(in: &context, size: size)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hovered = layout.target(at: point.x, checkpoints: checkpoints)
            case .ended: hovered = nil
            }
        }
        .onTapGesture { point in
            guard let target = layout.target(at: point.x, checkpoints: checkpoints) else { return }
            activate(target, extending: NSEvent.modifierFlags.contains(.shift), checkpoints: checkpoints)
        }
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { value in
                    // Far above or below the line, the drag is let go of.
                    guard abs(value.translation.height) <= SpineLayout.dragBand else {
                        drag = nil
                        return
                    }
                    guard let current = layout.target(at: value.location.x, checkpoints: checkpoints),
                          let start = drag?.start ?? layout.target(at: value.startLocation.x, checkpoints: checkpoints)
                    else { return }
                    drag = SpineDrag(start: start, current: current)
                }
                .onEnded { value in
                    defer { drag = nil }
                    guard abs(value.translation.height) <= SpineLayout.dragBand, let drag, drag.start != drag.current else { return }
                    openSpan(drag.start, drag.current, checkpoints: checkpoints)
                }
        )
        .accessibilityElement()
        .accessibilityLabel("Checkpoints")
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1, checkpoints: checkpoints)
            case .decrement: step(-1, checkpoints: checkpoints)
            @unknown default: break
            }
        }
    }

    // MARK: Controls

    private var createButton: some View {
        let pending = WorkspaceActions.isPending(store, .createCheckpoint, computer: computer.id)
        return Button {
            showsCreate.toggle()
        } label: {
            ZStack {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(pending ? 0 : 1)
                if pending { BusySpinner(size: 10) }
            }
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, iconOnly: true, isOn: showsCreate))
        .focusEffectDisabled()
        .help("Save a checkpoint")
        .accessibilityLabel("Save a checkpoint")
        .accessibilityValue(pending ? "In progress" : "")
        .popover(isPresented: $showsCreate, arrowEdge: .bottom) {
            CreateCheckpointPopover(store: store, computer: computer) { showsCreate = false }
        }
    }

    private var liveButton: some View {
        let isLive = scope.isLive
        return Button {
            store.returnToLive(computer: computer.id)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(computer.state == .running ? palette.emerald : palette.ink3)
                    .frame(width: 6, height: 6)
                Text("Live")
            }
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, isOn: isLive))
        .focusEffectDisabled()
        .help(isLive ? "Showing the computer live" : "Return to Live")
        .accessibilityLabel("Live")
        .accessibilityAddTraits(isLive ? .isSelected : [])
    }

    // MARK: Acting

    private func activate(_ target: SpineTarget, extending: Bool, checkpoints: [CheckpointRow]) {
        // A fork with no checkpoint of its own has nothing to open from its base checkpoint.
        if case .origin = target, checkpoints.isEmpty { return }
        if extending {
            let from = anchor.flatMap { $0.scope == scope ? $0.target : nil } ?? currentEnd
            if let from, from != target {
                openSpan(from, target, checkpoints: checkpoints)
                // The next Shift-click stretches from the same node.
                anchor = SpineAnchor(target: from, scope: store.scope(of: computer.id))
                return
            }
        }
        switch target {
        case .checkpoint(let id):
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: id))
        case .origin(let base):
            // The base checkpoint alone: the receipt of the whole fork so far.
            if let last = checkpoints.last {
                store.openReceipt(computer: computer.id, span: ReceiptSpan(from: base, to: last.id))
            }
        }
        anchor = SpineAnchor(target: target, scope: store.scope(of: computer.id))
    }

    private var currentEnd: SpineTarget? {
        if case .receipt(let span) = scope { return .checkpoint(span.to) }
        return nil
    }

    /// Opens the receipt between two nodes, the older first.
    private func openSpan(_ a: SpineTarget, _ b: SpineTarget, checkpoints: [CheckpointRow]) {
        func order(_ t: SpineTarget) -> Int {
            switch t {
            case .origin: -1
            case .checkpoint(let id): checkpoints.firstIndex { $0.id == id } ?? Int.max
            }
        }
        let (first, second) = order(a) <= order(b) ? (a, b) : (b, a)
        guard case .checkpoint(let to) = second else { return }
        store.openReceipt(computer: computer.id, span: ReceiptSpan(from: first.checkpointId, to: to))
    }

    /// For VoiceOver: each step opens the receipt that ends at the next checkpoint; past the last
    /// one is live.
    private func step(_ offset: Int, checkpoints: [CheckpointRow]) {
        guard !checkpoints.isEmpty else { return }
        var current = checkpoints.count
        if case .receipt(let span) = scope, let index = checkpoints.firstIndex(where: { $0.id == span.to }) { current = index }
        let next = min(max(current + offset, 0), checkpoints.count)
        if next == checkpoints.count {
            store.returnToLive(computer: computer.id)
        } else {
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: checkpoints[next].id))
        }
    }

    private var accessibilityValue: String {
        switch scope {
        case .live: "Live"
        case .receipt(let span): "Receipt \(span.spanText)"
        }
    }
}

// MARK: - Model

private enum SpineTarget: Hashable, Sendable {
    case checkpoint(UInt64)
    /// The checkpoint a fork was made from.
    case origin(UInt64)

    var checkpointId: UInt64 {
        switch self {
        case .checkpoint(let id), .origin(let id): id
        }
    }
}

private struct SpineAnchor: Equatable {
    let target: SpineTarget
    let scope: ComputerScope
}

private struct SpineDrag: Equatable {
    let start: SpineTarget
    let current: SpineTarget
}

/// Where each node sits. Nodes keep at least `minSpacing` apart: when they do not all fit, the
/// oldest are left to the picker and a `+N` button takes a slot of its own at the left.
private struct SpineLayout {
    static let padding: CGFloat = 8
    static let maxSpacing: CGFloat = 28
    static let minSpacing: CGFloat = 12
    static let originSpacing: CGFloat = 22
    /// The track that runs on past the last checkpoint toward the live end.
    static let tail: CGFloat = 16
    /// How far above or below the line a drag may end and still open a span.
    static let dragBand: CGFloat = 36

    let width: CGFloat
    let count: Int
    let firstShown: Int
    let spacing: CGFloat
    let startX: CGFloat
    let originX: CGFloat?
    let origin: UInt64?
    let overflowWidth: CGFloat

    var hiddenCount: Int { firstShown }

    /// The width that shows every checkpoint at the widest spacing.
    static func idealWidth(count: Int, origin: UInt64?) -> CGFloat {
        2 * padding + tail + (origin == nil ? 0 : originSpacing) + CGFloat(max(count - 1, 0)) * maxSpacing
    }

    init(width: CGFloat, count: Int, origin: UInt64?) {
        self.width = width
        self.count = count
        // Room for `+` and as many digits as the count has, the most the button can need.
        overflowWidth = 22 + 7.5 * CGFloat(String(count).count)
        let usable = max(0, width - 2 * Self.padding - Self.tail)
        let originRoom = origin == nil ? 0 : Self.originSpacing
        let fullSpacing = count > 1 ? (usable - originRoom) / CGFloat(count - 1) : Self.maxSpacing
        if count <= 1 || fullSpacing >= Self.minSpacing {
            firstShown = 0
            spacing = min(Self.maxSpacing, max(fullSpacing, 0))
            self.origin = origin
            originX = origin == nil ? nil : Self.padding + 4
            startX = Self.padding + originRoom
        } else {
            // Too many to show: the newest that fit, after the `+N` button. The base checkpoint
            // of a fork is then in the picker too.
            let room = max(0, usable - overflowWidth)
            let fit = max(1, Int(room / Self.minSpacing) + 1)
            firstShown = max(0, count - fit)
            spacing = Self.minSpacing
            self.origin = nil
            originX = nil
            startX = overflowWidth + Self.padding
        }
    }

    func x(_ index: Int) -> CGFloat {
        startX + CGFloat(index - firstShown) * spacing
    }

    var lastX: CGFloat? { count > firstShown ? x(count - 1) : nil }

    func target(at pointX: CGFloat, checkpoints: [CheckpointRow]) -> SpineTarget? {
        let reach = min(10, max(spacing / 2, 6))
        if let originX, let origin, abs(pointX - originX) <= reach { return .origin(origin) }
        guard count > firstShown, pointX >= startX - reach else { return nil }
        let raw = ((pointX - startX) / max(spacing, 1)).rounded() + CGFloat(firstShown)
        let index = min(max(Int(raw), firstShown), count - 1)
        guard abs(pointX - x(index)) <= reach, checkpoints.indices.contains(index) else { return nil }
        return .checkpoint(checkpoints[index].id)
    }
}

/// Draws the spine: the track, the receipt open as an amber band, one mark per checkpoint shaped
/// by how it was taken, and for a fork the base computer's line below with its checkpoint.
private struct SpinePicture {
    let checkpoints: [CheckpointRow]
    let layout: SpineLayout
    let scope: ComputerScope
    let hovered: SpineTarget?
    let drag: SpineDrag?
    let isRunning: Bool
    let palette: Palette
    let pixel: CGFloat

    /// How far below the track the base computer's line runs.
    private static let originDrop: CGFloat = 7

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let midY = (size.height / 2).rounded(.down)
        let centerY = midY + pixel / 2
        let firstX = layout.originX.map { $0 + 10 } ?? (checkpoints.isEmpty ? layout.startX : layout.x(layout.firstShown))
        let endX = size.width - SpineLayout.padding

        // The track up to the last checkpoint, then dashed on to the live end.
        if let lastX = layout.lastX {
            context.fill(Path(CGRect(x: firstX, y: midY, width: max(0, lastX - firstX), height: pixel)), with: .color(palette.lineStrong))
            var tail = Path()
            tail.move(to: CGPoint(x: lastX, y: centerY))
            tail.addLine(to: CGPoint(x: endX, y: centerY))
            context.stroke(tail, with: .color(isRunning ? palette.ink3 : palette.line), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        } else {
            var tail = Path()
            tail.move(to: CGPoint(x: firstX, y: centerY))
            tail.addLine(to: CGPoint(x: endX, y: centerY))
            context.stroke(tail, with: .color(palette.line), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        }

        drawBand(in: &context, centerY: centerY)

        if let originX = layout.originX, let origin = layout.origin {
            drawOrigin(in: &context, x: originX, centerY: centerY, isStart: bandFrom == .origin(origin))
        }
        for index in layout.firstShown..<checkpoints.count {
            drawCheckpoint(checkpoints[index], x: layout.x(index), centerY: centerY, in: &context)
        }

        if let drag, drag.start != drag.current, let a = xOf(drag.start), let b = xOf(drag.current) {
            let rect = CGRect(x: min(a, b) - 6, y: centerY - 9, width: abs(b - a) + 12, height: 18)
            let shape = Path(roundedRect: rect, cornerRadius: Metrics.Radius.badge, style: .continuous)
            context.fill(shape, with: .color(palette.amberWash))
            context.stroke(shape, with: .color(palette.amber), lineWidth: 1)
        }
    }

    /// The node the open receipt starts from, when the spine shows it.
    private var bandFrom: SpineTarget? {
        guard case .receipt(let span) = scope else { return nil }
        if let from = span.from {
            if layout.origin == from { return .origin(from) }
            return .checkpoint(from)
        }
        guard let index = checkpoints.firstIndex(where: { $0.id == span.to }) else { return nil }
        if index > 0 { return .checkpoint(checkpoints[index - 1].id) }
        return layout.origin.map { .origin($0) }
    }

    private func xOf(_ target: SpineTarget) -> CGFloat? {
        switch target {
        case .origin: return layout.originX
        case .checkpoint(let id):
            guard let index = checkpoints.firstIndex(where: { $0.id == id }), index >= layout.firstShown else { return nil }
            return layout.x(index)
        }
    }

    private func drawBand(in context: inout GraphicsContext, centerY: CGFloat) {
        guard case .receipt(let span) = scope, let toX = xOf(.checkpoint(span.to)) else { return }
        // A start the spine does not show (an older checkpoint, or one on another computer)
        // runs the band to the left end of the track, after the `+N` slot when there is one.
        let fromX = bandFrom.flatMap(xOf) ?? (layout.hiddenCount > 0 ? layout.startX - 2 : SpineLayout.padding)
        let rect = CGRect(x: min(fromX, toX) - 6, y: centerY - 6, width: abs(toX - fromX) + 12, height: 12)
        let shape = Path(roundedRect: rect, cornerRadius: 6, style: .continuous)
        context.fill(shape, with: .color(palette.amberWash))
        context.stroke(shape, with: .color(palette.amber), lineWidth: 1)
    }

    /// The base computer's line, passing under the track, its checkpoint as a dot on it, and the
    /// tick that climbs from that dot into the fork's own track.
    private func drawOrigin(in context: inout GraphicsContext, x: CGFloat, centerY: CGFloat, isStart: Bool) {
        let y = centerY + Self.originDrop
        var base = Path()
        base.move(to: CGPoint(x: max(0, x - 8), y: y))
        base.addLine(to: CGPoint(x: x + 5, y: y))
        context.stroke(base, with: .color(palette.lineStrong), lineWidth: 1)
        var tick = Path()
        tick.move(to: CGPoint(x: x, y: y))
        tick.addQuadCurve(to: CGPoint(x: x + 10, y: centerY), control: CGPoint(x: x + 8, y: y))
        context.stroke(tick, with: .color(palette.ink3), style: StrokeStyle(lineWidth: 1, lineCap: .round))
        // A fork with no checkpoint of its own opens nothing from here, so it shows no hover.
        if case .origin = hovered, !checkpoints.isEmpty {
            context.fill(Path(ellipseIn: CGRect(x: x - 7, y: y - 7, width: 14, height: 14)), with: .color(palette.hover))
        }
        let r: CGFloat = 2.75
        let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        context.fill(dot, with: .color(isStart ? palette.ink : palette.ink2))
        if isStart {
            context.stroke(Path(ellipseIn: CGRect(x: x - r - 2.5, y: y - r - 2.5, width: 2 * r + 5, height: 2 * r + 5)), with: .color(palette.ink), lineWidth: 1)
        }
    }

    private func drawCheckpoint(_ row: CheckpointRow, x: CGFloat, centerY: CGFloat, in context: inout GraphicsContext) {
        var isEnd = false
        var isStart = false
        if case .receipt(let span) = scope {
            isEnd = span.to == row.id
            isStart = bandFrom == .checkpoint(row.id)
        }
        let isHovered = hovered == .checkpoint(row.id)
        if isHovered {
            context.fill(Path(ellipseIn: CGRect(x: x - 9, y: centerY - 9, width: 18, height: 18)), with: .color(palette.hover))
        }
        let stroke = isEnd || isStart || isHovered ? palette.ink : palette.ink2
        // The mark keeps its shape and fill, whichever end it is: an asked checkpoint is a
        // hollow dot, a scheduled one a small solid dot, one saved before a restore or a drop a
        // hollow square.
        let shape: Path
        let radius: CGFloat
        var solid = false
        switch row.trigger {
        case .asked:
            radius = 4
            shape = Path(ellipseIn: CGRect(x: x - radius, y: centerY - radius, width: 2 * radius, height: 2 * radius))
        case .scheduled:
            radius = 3
            shape = Path(ellipseIn: CGRect(x: x - radius, y: centerY - radius, width: 2 * radius, height: 2 * radius))
            solid = true
        case .beforeRestore, .beforeDrop:
            radius = 3.5
            shape = Path(CGRect(x: x - radius, y: centerY - radius, width: 2 * radius, height: 2 * radius))
        }
        context.fill(shape, with: .color(solid ? stroke : palette.plane))
        context.stroke(shape, with: .color(stroke), lineWidth: 1.25)
        // The ends of the open receipt carry a ring around the mark: solid at the end, thin at
        // the start.
        if isEnd || isStart {
            let ring = radius + 3
            context.stroke(
                Path(ellipseIn: CGRect(x: x - ring, y: centerY - ring, width: 2 * ring, height: 2 * ring)),
                with: .color(isEnd ? palette.ink : palette.ink2), lineWidth: isEnd ? 1.5 : 1)
        }
    }
}

// MARK: - Readout

/// A fixed slot beside the spine: what the pointer is over, or what live is. In a receipt it
/// stays empty until a node is hovered: the strip under the bar names the receipt.
private struct SpineReadout: View {
    let hovered: SpineTarget?
    let scope: ComputerScope
    /// The last checkpoint: live is the work since it.
    let liveSince: UInt64?
    let computer: ComputerRow
    let store: SiloStore

    @Environment(\.palette) private var palette

    var body: some View {
        // The full line when it fits, then without how the checkpoint was taken and when; the
        // last form truncates the name rather than lose the line.
        ViewThatFits(in: .horizontal) {
            line(detail: true).fixedSize()
            line(detail: false).fixedSize()
            line(detail: false)
        }
        .font(.silo(.small))
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private func line(detail: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            switch hovered {
            case .origin(let id):
                Text("Fork from").foregroundStyle(palette.ink2).fixedSize()
                if let parent = parentName {
                    Text(parent).foregroundStyle(palette.ink).truncationMode(.tail)
                }
                Text(verbatim: "#\(id)")
                    .font(.siloMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize()
                if detail, let row = WorkspaceScoping.checkpoint(id, store: store) {
                    Text(WorkspaceFormat.day(ns: row.createdAtNs))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                }
            case .checkpoint(let id):
                Text(verbatim: "#\(id)")
                    .font(.siloMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize()
                if let row = WorkspaceScoping.checkpoint(id, store: store) {
                    if let name = row.label, !name.isEmpty {
                        Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                    }
                    if detail {
                        Text(row.trigger.workspaceTitle).foregroundStyle(palette.ink2)
                        Text(WorkspaceFormat.day(ns: row.createdAtNs))
                            .monospacedDigit()
                            .foregroundStyle(palette.ink2)
                    }
                }
            case nil:
                if scope.isLive, let liveSince {
                    Text("Since").foregroundStyle(palette.ink2)
                    Text(verbatim: "#\(liveSince)")
                        .font(.siloMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink2)
                }
            }
        }
    }

    private var parentName: String? {
        store.parentComputerId(for: computer).flatMap { store.observedComputerNames[$0] }
    }
}

// MARK: - Picker

/// Every checkpoint of the computer, to open the receipt ending at one, or between two.
private struct SpinePicker: View {
    let store: SiloStore
    let computer: ComputerRow
    let checkpoints: [CheckpointRow]
    let dismiss: () -> Void

    private enum Mode: String, Hashable, Identifiable, CaseIterable {
        case ending, between
        var id: String { rawValue }
        var title: String { self == .ending ? "Ending at" : "Between two" }
    }

    @State private var mode: Mode = .ending
    @State private var from: UInt64?
    @Environment(\.palette) private var palette

    var body: some View {
        let state = store.checkpointsByComputer[computer.id]
        WorkspacePopover(width: 340) {
            HStack {
                SlidingControl(options: Mode.allCases, selection: $mode, title: { $0.title }, compact: true)
                Spacer()
            }
            .padding(.bottom, 4)
            if state?.value == nil {
                if let error = state?.error {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                } else if let reason = state?.unsupportedReason {
                    WorkspaceNotice(symbol: "info.circle", text: reason)
                } else {
                    WorkspaceLoadingLine(text: "Reading the checkpoints")
                }
            } else if checkpoints.isEmpty {
                WorkspaceNotice(symbol: "info.circle", text: "\(computer.name) has no checkpoint yet.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(checkpoints.reversed(), id: \.id) { row in
                            Button {
                                pick(row.id)
                            } label: {
                                WorkspaceCheckpointLine(row: row, selected: from == row.id, mark: from == row.id ? "From" : nil)
                            }
                            .workspaceMenuRow()
                        }
                        if let base = computer.parentCheckpoint {
                            Button {
                                pick(base)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.turn.right.up")
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(palette.ink3)
                                        .accessibilityHidden(true)
                                    Text(verbatim: "#\(base)")
                                        .font(.siloMono(.body, weight: .medium))
                                    Text(baseName)
                                        .foregroundStyle(palette.ink2)
                                    Spacer(minLength: 8)
                                    if from == base {
                                        StatusBadge(text: "From", tone: .attention, mono: false)
                                    }
                                }
                            }
                            .workspaceMenuRow()
                            .disabled(mode == .ending)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .onChange(of: mode) { from = nil }
    }

    private var baseName: String {
        let parent = store.parentComputerId(for: computer).flatMap { store.observedComputerNames[$0] }
        return parent.map { "Fork from \($0)" } ?? "Fork from the base computer"
    }

    private func pick(_ id: UInt64) {
        switch mode {
        case .ending:
            store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: id))
            dismiss()
        case .between:
            guard let start = from else {
                from = id
                return
            }
            guard start != id else {
                from = nil
                return
            }
            // The base checkpoint of a fork comes before every checkpoint of the fork.
            func order(_ c: UInt64) -> Int {
                if c == computer.parentCheckpoint { return -1 }
                return checkpoints.firstIndex { $0.id == c } ?? Int.max
            }
            let (a, b) = order(start) <= order(id) ? (start, id) : (id, start)
            guard b != computer.parentCheckpoint else { return }
            store.openReceipt(computer: computer.id, span: ReceiptSpan(from: a, to: b))
            dismiss()
        }
    }
}

// MARK: - New checkpoint

private struct CreateCheckpointPopover: View {
    let store: SiloStore
    let computer: ComputerRow
    let dismiss: () -> Void

    @State private var name = ""
    @State private var sending = WorkspaceSending()
    @State private var refusal: String?

    var body: some View {
        let pending = sending.isBusy(store) || WorkspaceActions.isPending(store, .createCheckpoint, computer: computer.id)
        WorkspacePopover(width: 260) {
            SectionHeader("New checkpoint of \(computer.name)")
            SiloTextField(placeholder: "Name (optional)", text: $name, compact: true, focusOnAppear: true, onSubmit: create)
                .padding(.horizontal, 6)
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Save checkpoint", role: .primary, size: .compact, isBusy: pending, action: create)
            }
            .padding(6)
        }
        .onWorkspaceSendEnd($sending, store: store) { result in
            if result.succeeded {
                name = ""
                dismiss()
            } else {
                refusal = result.refusal
            }
        }
    }

    private func create() {
        guard !sending.isBusy(store) else { return }
        refusal = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        WorkspaceSending.run(.createCheckpoint(computer: computer.id, name: trimmed.isEmpty ? nil : trimmed), store: store, state: $sending)
    }
}
