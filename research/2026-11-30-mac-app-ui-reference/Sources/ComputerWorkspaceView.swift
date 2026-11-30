import SwiftUI
import AppKit

// MARK: - Measures

private enum WorkspaceMetrics {
    static let barHeight: CGFloat = 36
    /// The strip that names the receipt the computer is open on.
    static let stripHeight: CGFloat = 28
    static let gutter: CGFloat = 16
    static let rowHeight: CGFloat = Metrics.rowHeight
    static let lensHeight: CGFloat = 24
    static let readoutWidth: CGFloat = 148
    static let filterFieldWidth: CGFloat = 180
    static let rangePickerWidth: CGFloat = 304
    static let computerActionsWidth: CGFloat = 232
}

// MARK: - Workspace

/// One computer: a 36pt bar with the lenses, the checkpoints and the boundary, then the lens on
/// show. Every lens shows the stretch of time the computer is open on: live, or a receipt. A
/// receipt says so in a strip under the bar.
struct ComputerWorkspaceView: View {
    @ObservedObject var store: SiloStore
    let computerID: String
    let palette: Palette

    var body: some View {
        if let computer = store.computer(computerID) {
            let scope = store.scope(for: computerID)

            VStack(spacing: 0) {
                WorkspaceBar(store: store, computer: computer, scope: scope, palette: palette)
                Hairline(color: palette.lineStrong)
                if case .receipt(let ref) = scope {
                    TimeScopeStrip(store: store, computer: computer, ref: ref, palette: palette)
                }
                lenses(computer, scope: scope)
            }
            .background(palette.canvas)
        } else {
            Text("This computer no longer exists.")
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvas)
        }
    }

    /// The record stays in the window under the other lenses, so that coming back to it finds
    /// the table where it was left.
    private func lenses(_ computer: ComputerItem, scope: WorkspaceScope) -> some View {
        // The Audit lens leaves with its extension.
        let lens: ComputerLens = store.computerLens.isExtension && !store.auditExtensionEnabled ? .record : store.computerLens

        return ZStack {
            RecordLens(store: store, computer: computer, scope: scope, palette: palette, isActive: lens == .record)
                .opacity(lens == .record ? 1 : 0)
                .allowsHitTesting(lens == .record)
                // So that the Tab key cannot reach the filter field of a record that is covered.
                .disabled(lens != .record)
                .accessibilityHidden(lens != .record)

            switch lens {
            case .record:
                EmptyView()
            case .diff:
                DiffLens(store: store, computer: computer, scope: scope, palette: palette)
            case .network:
                NetworkLens(store: store, computer: computer, scope: scope, palette: palette)
            case .traffic:
                TrafficLensView(store: store, computer: computer, scope: scope, palette: palette)
            case .audit:
                AuditLensView(store: store, computer: computer, scope: scope, palette: palette)
            }
        }
    }
}

// MARK: - Bar

private struct WorkspaceBar: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    /// What is under the pointer on the spine. It changes what the readout says and nothing in
    /// the store.
    @State private var hovered: SpineTarget? = nil
    @State private var showsRangePicker = false
    /// The node last clicked without Shift: where a Shift-click stretches a receipt from.
    @State private var anchor: SpineAnchor? = nil

    var body: some View {
        let spine = SpineModel(store: store, computer: computer)

        HStack(spacing: 12) {
            WorkspaceLensBar(store: store, computer: computer, scope: scope, palette: palette)
            HStack(spacing: 2) {
                CheckpointSpine(
                    model: spine,
                    scope: spine.spineScope(for: scope),
                    isLive: scope.isLive,
                    tail: store.liveTail(for: computer.id),
                    isRunning: computer.state == .running,
                    showsAudit: store.auditExtensionEnabled,
                    hovered: $hovered,
                    palette: palette,
                    onActivate: { activate($0, extending: $1, spine: spine) },
                    onBracket: { bracket(from: $0, to: $1, spine: spine) },
                    onStep: { step($0, spine: spine) }
                )
                Button {
                    store.saveCheckpoint(on: computer.id)
                } label: {
                    Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                }
                .actionButton(palette, .ghost, compact: true, iconOnly: true)
                .help("Save checkpoint")
                .accessibilityLabel("Save checkpoint")

                Button {
                    showsRangePicker.toggle()
                } label: {
                    SpanGlyph()
                }
                .actionButton(palette, .ghost, compact: true, iconOnly: true)
                .help("Pick a receipt")
                .accessibilityLabel("Pick a receipt")
                .popover(isPresented: $showsRangePicker, arrowEdge: .bottom) {
                    RangePickerPopover(store: store, computer: computer, scope: scope, palette: palette) {
                        showsRangePicker = false
                    }
                }
            }
            SpineReadout(store: store, computer: computer, scope: scope, spine: spine, hovered: hovered, palette: palette)
            HStack(spacing: 4) {
                PostureChip(store: store, computer: computer, palette: palette)
                Button {
                    store.copy(computer.sshCommand, toastMessage: "Copied SSH for \(computer.name)")
                } label: {
                    Image(systemName: "terminal").font(.system(size: 11, weight: .medium))
                }
                .actionButton(palette, .ghost, compact: true, iconOnly: true)
                .help("Copy SSH command")
                .accessibilityLabel("Copy SSH command")
                ComputerActionsButton(store: store, computer: computer, palette: palette)
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.barHeight)
        .background(palette.plane)
    }

    /// A click on the spine.
    ///
    /// - The live end shows the computer live.
    /// - A checkpoint, or the track that leads to it, opens the receipt that ends at it. The
    ///   origin of a fork opens the receipt of the whole fork.
    /// - With Shift held while a receipt is open, a click on a node opens the receipt between
    ///   the node clicked before and this one.
    private func activate(_ target: SpineTarget, extending: Bool, spine: SpineModel) {
        switch target {
        case .live:
            store.returnToLive(for: computer.id)
        case .segment(let endSlot):
            if endSlot == spine.liveSlot {
                store.returnToLive(for: computer.id)
            } else if let ref = spine.receipt(endingAtSlot: endSlot) {
                open(ref)
            }
        case .origin, .checkpoint:
            guard let slot = spine.slot(of: target) else { return }
            if extending, !scope.isLive {
                // A receipt picked some other way since the click lets go of the anchor for good.
                if anchor?.scope != scope { anchor = nil }
                // On an end the receipt already has, nothing changes.
                guard let ref = spine.stretched(scope, from: anchor, to: slot) else { return }
                open(ref)
                // The next Shift-click stretches from the same node.
                anchor?.scope = store.scope(for: computer.id)
            } else if let ref = target == .origin ? store.forkSpanRef(for: computer.id) : spine.receipt(endingAtSlot: slot) {
                open(ref)
                anchor = SpineAnchor(target: target, scope: store.scope(for: computer.id))
            }
        }
    }

    /// The end of a drag across the spine.
    private func bracket(from anchor: Int, to current: Int, spine: SpineModel) {
        if let ref = spine.spanRef(between: anchor, and: current) { open(ref) }
    }

    /// Opens the computer on a receipt, in the lens it is in. The store turns down a receipt
    /// between two checkpoints that cannot be compared.
    private func open(_ ref: SpanRef) {
        store.setScope(.receipt(ref), for: computer.id)
    }

    /// Moves along the checkpoints, for VoiceOver: each step opens the receipt that ends at
    /// the next one. The live end comes after the last.
    private func step(_ offset: Int, spine: SpineModel) {
        let current = scope.checkpointID.flatMap { id in spine.marks.firstIndex { $0.id == id } } ?? spine.marks.count
        let next = min(max(current + offset, 0), spine.marks.count)
        if next == spine.marks.count {
            store.returnToLive(for: computer.id)
        } else if let ref = spine.receipts[spine.marks[next].id] {
            open(ref)
        }
    }
}

// MARK: Lenses

/// The four lenses every computer has, as one sliding control, then the lens of the Audit
/// extension while it is on. A hairline parts the two, and the extension keeps its own colour.
private struct WorkspaceLensBar: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    @Namespace private var thumbSpace

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(ComputerLens.coreLenses) { lens in
                    Button {
                        store.computerLens = lens
                    } label: {
                        Text(lens.rawValue)
                    }
                    .buttonStyle(WorkspaceLensSegmentStyle(palette: palette, active: lens == store.computerLens, thumbSpace: thumbSpace))
                    .focusEffectDisabled()
                    .accessibilityAddTraits(lens == store.computerLens ? .isSelected : [])
                }
            }
            .frame(height: WorkspaceMetrics.lensHeight)
            .background(
                RoundedRectangle(cornerRadius: Metrics.Radius.control + 2, style: .continuous)
                    .fill(palette.hover)
            )
            .fixedSize()
            .animation(Motion.select, value: store.computerLens)

            if store.auditExtensionEnabled {
                Hairline(color: palette.lineStrong, vertical: true)
                    .frame(height: 14)
                    .padding(.horizontal, 8)
                auditTab
            }
        }
    }

    private var auditTab: some View {
        let active = store.computerLens == .audit
        let findings = store.allOpinions(for: computer.id, scope: scope).count { $0.verdict.isFinding }

        return Button {
            store.computerLens = .audit
        } label: {
            HStack(spacing: 6) {
                Rectangle()
                    .fill(active ? palette.opinionText : palette.opinion)
                    .frame(width: 5.5, height: 5.5)
                    .rotationEffect(.degrees(45))
                    .frame(width: 8, height: 8)
                Text("Audit")
                if findings > 0 {
                    Text(findings.formatted())
                        .font(.siloMono(.caption, weight: .semibold))
                        .foregroundStyle(active ? palette.onOpinion : palette.opinionText)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 14)
                        .background(Capsule().fill(active ? palette.opinion : palette.opinionWash))
                }
            }
        }
        .buttonStyle(AuditTabStyle(palette: palette, active: active))
        .focusEffectDisabled()
        .help("Audit extension")
        .accessibilityLabel("Audit")
        .accessibilityValue(findings == 1 ? "1 finding" : "\(findings) findings")
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// One segment of the lens control: the sliding control's segment, 24pt tall.
private struct WorkspaceLensSegmentStyle: ButtonStyle {
    let palette: Palette
    let active: Bool
    let thumbSpace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        WorkspaceLensSegmentBody(configuration: configuration, palette: palette, active: active, thumbSpace: thumbSpace)
    }
}

private struct WorkspaceLensSegmentBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let active: Bool
    let thumbSpace: Namespace.ID

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let thumb = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(.label, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active || hovering ? palette.ink : palette.ink2)
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            .background {
                ZStack {
                    if active {
                        thumb
                            .fill(palette.thumb)
                            .overlay(thumb.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
                            .matchedGeometryEffect(id: "thumb", in: thumbSpace)
                    } else if hovering || configuration.isPressed {
                        thumb.fill(configuration.isPressed ? palette.activeFill : palette.hover)
                    }
                    thumb
                        .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                        .opacity(isFocused ? 1 : 0)
                }
                .padding(2)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }
}

/// The tab of the Audit extension: quiet until it is the lens on show, then washed and edged
/// in the colour of an opinion.
private struct AuditTabStyle: ButtonStyle {
    let palette: Palette
    let active: Bool

    func makeBody(configuration: Configuration) -> some View {
        AuditTabBody(configuration: configuration, palette: palette, active: active)
    }
}

private struct AuditTabBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let active: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(.label, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active ? palette.opinionText : (hovering ? palette.ink : palette.ink2))
            .padding(.horizontal, 8)
            .frame(height: WorkspaceMetrics.lensHeight)
            .background {
                if active {
                    shape.fill(palette.opinionWash).overlay(shape.strokeBorder(palette.opinionRail, lineWidth: 1))
                } else if hovering || configuration.isPressed {
                    shape.fill(configuration.isPressed ? palette.activeFill : palette.hover)
                }
            }
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette) }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }
}

// MARK: Checkpoint spine

/// What the pointer can be over on the spine.
private enum SpineTarget: Equatable, Sendable {
    /// The checkpoint a fork was made from, on the computer it was forked from.
    case origin
    case checkpoint(Int)
    case live
    /// The stretch of track that ends at a slot.
    case segment(endSlot: Int)
}

private struct SpineOrigin: Equatable, Sendable {
    let computerID: String
    let computerName: String
    let checkpointID: Int
}

/// The scope a computer is open on, as the spine draws it: nothing while live, else the two
/// ends of the receipt.
private struct SpineScope: Equatable, Sendable {
    /// Where the receipt starts. `nil` while live, and for a receipt that starts off the spine.
    var fromSlot: Int? = nil
    /// Where the receipt ends. `nil` while live.
    var toSlot: Int? = nil
    /// True for a receipt that starts before the spine does: at the very start of the
    /// computer, or on an ancestor before the checkpoint the fork was made from.
    var startsBeforeSpine = false
}

/// A drag across the spine, by the slots it started on and reached.
private struct SpineDrag: Equatable, Sendable {
    let anchor: Int
    var current: Int
}

/// The node a Shift-click stretches a receipt from: the one last clicked without Shift.
private struct SpineAnchor: Equatable, Sendable {
    let target: SpineTarget
    /// The scope the clicks left the computer on. Once the computer is open on another, the
    /// anchor no longer counts.
    var scope: WorkspaceScope
}

/// The slots of a computer's spine, oldest first: the origin of a fork, its checkpoints, then
/// the live end.
private struct SpineModel: Equatable, Sendable {
    let computerID: String
    let origin: SpineOrigin?
    let marks: [CheckpointMark]
    /// The receipt that ends at each checkpoint, by the checkpoint's id: it starts at the
    /// checkpoint that one descends from, which after a restore is not the node before it.
    let receipts: [Int: SpanRef]

    @MainActor
    init(store: SiloStore, computer: ComputerItem) {
        computerID = computer.id
        marks = store.checkpoints(for: computer.id)
        receipts = Dictionary(
            marks.compactMap { mark in store.spanRef(endingAt: mark.id).map { (mark.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        if let parentID = computer.parentComputerID, let checkpointID = computer.parentCheckpointID {
            origin = SpineOrigin(
                computerID: parentID,
                computerName: store.computer(parentID)?.name ?? parentID,
                checkpointID: checkpointID
            )
        } else {
            origin = nil
        }
    }

    private var leading: Int { origin == nil ? 0 : 1 }
    /// The slots before the live end.
    var count: Int { marks.count + leading }
    var liveSlot: Int { count }

    func mark(at slot: Int) -> CheckpointMark? {
        let index = slot - leading
        return marks.indices.contains(index) ? marks[index] : nil
    }

    func slot(ofCheckpoint id: Int) -> Int? {
        marks.firstIndex { $0.id == id }.map { $0 + leading }
    }

    func isOrigin(_ slot: Int) -> Bool {
        origin != nil && slot == 0
    }

    func target(forSlot slot: Int) -> SpineTarget? {
        if slot == liveSlot { return .live }
        if isOrigin(slot) { return .origin }
        return mark(at: slot).map { .checkpoint($0.id) }
    }

    /// The slot of a node. `nil` for the live end and for the track.
    func slot(of target: SpineTarget) -> Int? {
        switch target {
        case .origin: origin == nil ? nil : 0
        case .checkpoint(let id): slot(ofCheckpoint: id)
        case .live, .segment: nil
        }
    }

    /// The receipt that ends at the checkpoint of a slot: what a click on the checkpoint, or
    /// on the track that leads to it, opens. `nil` for a slot that holds no checkpoint.
    func receipt(endingAtSlot slot: Int) -> SpanRef? {
        mark(at: slot).flatMap { receipts[$0.id] }
    }

    /// The receipt between two slots, the older first. `nil` when both are the same, or when
    /// the later one is no checkpoint.
    func spanRef(between first: Int, and second: Int) -> SpanRef? {
        let lower = min(first, second)
        let upper = max(first, second)
        guard lower != upper, let end = mark(at: upper) else { return nil }
        if isOrigin(lower), let origin {
            return SpanRef(computerID: computerID, fromComputerID: origin.computerID, fromID: origin.checkpointID, toID: end.id)
        }
        return mark(at: lower).map { SpanRef(computerID: computerID, fromID: $0.id, toID: end.id) }
    }

    func spineScope(for scope: WorkspaceScope) -> SpineScope {
        switch scope {
        case .live:
            return SpineScope()
        case .receipt(let ref):
            var drawn = SpineScope(toSlot: slot(ofCheckpoint: ref.toID))
            if let fromComputerID = ref.fromComputerID {
                if let origin, origin.computerID == fromComputerID, origin.checkpointID == ref.fromID {
                    drawn.fromSlot = 0
                } else {
                    drawn.startsBeforeSpine = true
                }
            } else if let fromID = ref.fromID {
                drawn.fromSlot = slot(ofCheckpoint: fromID)
            } else {
                drawn.startsBeforeSpine = true
            }
            return drawn
        }
    }

    /// The receipt on show, stretched to a slot: from where it starts to the slot when the
    /// slot comes later, else from the slot to where it ends. `nil` while live, and when
    /// nothing would change.
    func extended(_ scope: WorkspaceScope, to slot: Int) -> SpanRef? {
        switch scope {
        case .live:
            return nil
        case .receipt(let ref):
            let drawn = spineScope(for: scope)
            guard let toSlot = drawn.toSlot else { return nil }
            // A start off the spine lies before every slot.
            let fromSlot = drawn.fromSlot ?? -1
            if slot > fromSlot, slot != toSlot, let end = mark(at: slot) {
                return SpanRef(computerID: computerID, fromComputerID: ref.fromComputerID, fromID: ref.fromID, toID: end.id)
            }
            return slot < fromSlot ? spanRef(between: slot, and: toSlot) : nil
        }
    }

    /// The receipt a Shift-click on a slot opens: between the node clicked before and the slot.
    /// When the receipt on show was picked some other way, so that the anchor no longer
    /// counts, the receipt is stretched to the slot.
    func stretched(_ scope: WorkspaceScope, from anchor: SpineAnchor?, to slot: Int) -> SpanRef? {
        if let anchor, anchor.scope == scope, let anchorSlot = self.slot(of: anchor.target) {
            return spanRef(between: anchorSlot, and: slot)
        }
        return extended(scope, to: slot)
    }

    /// What lies at a point of the spine: a node within its reach, else the track between two.
    func target(at x: CGFloat, in layout: SpineLayout) -> SpineTarget? {
        let reach = min(9, max(4, layout.pitch / 3))
        for slot in 0...count where abs(layout.x(slot) - x) <= reach {
            return target(forSlot: slot)
        }
        for slot in leading...count {
            let left = slot == 0 ? 0 : layout.x(slot - 1)
            if x > left, x < layout.x(slot) { return .segment(endSlot: slot) }
        }
        return x >= layout.liveX ? .live : nil
    }
}

/// Where the slots of the spine lie. The live end is at the right; the others step back from
/// it at one pitch, which shrinks when they would not all fit.
private struct SpineLayout: Equatable, Sendable {
    static let maxPitch: CGFloat = 88
    static let edge: CGFloat = 8
    /// Left of the first slot, for the line of the computer a fork was made from.
    static let leadEdge: CGFloat = 14
    static let nodeSize: CGFloat = 8
    static let activeNodeSize: CGFloat = 10
    static let barWidth: CGFloat = 2
    static let barGap: CGFloat = 1
    static let barMaxHeight: CGFloat = 10
    /// Between a node and the bars before it.
    static let barClearance: CGFloat = 5
    /// How far above the track a checkpoint taken before a restore sits, and how tall the
    /// activity before it may stand up there.
    static let stubLift: CGFloat = 7
    static let stubBarMaxHeight: CGFloat = 7
    /// The origin of a fork: a square under the track, on the line of the computer it was
    /// forked from, and a tick that climbs from its corner into the track.
    static let originSize: CGFloat = 7
    static let originDrop: CGFloat = 7
    static var originJoin: CGFloat { originSize / 2 + (originDrop - originSize / 2) }
    /// How far under the track the mark of the Audit extension sits, and its side.
    static let auditDrop: CGFloat = 7
    static let auditSize: CGFloat = 4.5

    let width: CGFloat
    /// The slots before the live end.
    let count: Int

    var liveX: CGFloat { (width - Self.edge).rounded() }

    var pitch: CGFloat {
        guard count > 0 else { return Self.maxPitch }
        return min(Self.maxPitch, max(0, liveX - Self.leadEdge) / CGFloat(count))
    }

    func x(_ slot: Int) -> CGFloat {
        slot >= count ? liveX : (liveX - CGFloat(count - slot) * pitch).rounded()
    }

    /// The slot before the live end that is nearest to a point: where a drag starts and ends.
    func checkpointSlot(at x: CGFloat) -> Int? {
        (0..<count).min { abs(self.x($0) - x) < abs(self.x($1) - x) }
    }

    /// How many activity bars fit before a node without touching the node before it.
    var barCapacity: Int {
        let room = pitch - Self.nodeSize - 2 * Self.barClearance
        return max(0, Int((room + Self.barGap) / (Self.barWidth + Self.barGap)))
    }

    /// How far sideways the line to a raised checkpoint climbs, and the dashed line after it
    /// drops. Less than the lift when the nodes are close.
    var stubRun: CGFloat {
        min(Self.stubLift, pitch / 2)
    }

    /// How far the dashed line runs level past a raised checkpoint before it drops, so that
    /// enough of it shows beside the node to read as dashes. None when the nodes are close.
    var stubOverrun: CGFloat {
        max(0, min(10, pitch - stubRun - Self.nodeSize))
    }

    /// The bars that fit before a raised checkpoint, after the climb to it.
    var stubBarCapacity: Int {
        let room = pitch - stubRun - Self.nodeSize - 2 * Self.barClearance
        return max(0, Int((room + Self.barGap) / (Self.barWidth + Self.barGap)))
    }
}

/// Everything the spine draws, as plain values, so that the canvas draws without reaching back
/// into the view.
private struct SpinePicture: Sendable {
    let model: SpineModel
    let layout: SpineLayout
    let scope: SpineScope
    let isLive: Bool
    let tail: LiveTail?
    let isRunning: Bool
    let showsAudit: Bool
    let hovered: SpineTarget?
    let drag: SpineDrag?
    let palette: Palette
    let pixel: CGFloat

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let midY = (size.height / 2).rounded(.down)
        let centerY = midY + pixel / 2
        let originX = layout.x(0)
        let originY = centerY + SpineLayout.originDrop
        let trackStart = model.origin == nil ? 0 : originX + SpineLayout.originJoin
        let frozenX = scope.toSlot.map { layout.x($0) }

        // The track: solid up to where the receipt ends, dashed from there to the live end.
        let solidEnd = frozenX ?? layout.liveX
        context.fill(
            Path(CGRect(x: trackStart, y: midY, width: max(0, solidEnd - trackStart), height: pixel)),
            with: .color(palette.lineStrong)
        )
        if let frozenX, frozenX < layout.liveX {
            var rest = Path()
            rest.move(to: CGPoint(x: frozenX, y: centerY))
            rest.addLine(to: CGPoint(x: layout.liveX, y: centerY))
            context.stroke(rest, with: .color(palette.ink3), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
        }

        if model.origin != nil {
            drawOriginLines(in: &context, x: originX, y: originY, centerY: centerY)
        }
        if case .segment(let endSlot) = hovered {
            let left = endSlot == 0 ? 0 : (model.isOrigin(endSlot - 1) ? trackStart : layout.x(endSlot - 1))
            let band = CGRect(x: left, y: centerY - 1.5, width: max(0, layout.x(endSlot) - left), height: 3)
            context.fill(Path(band), with: .color(palette.ink2.opacity(0.45)))
        }
        if let toSlot = scope.toSlot {
            drawBand(in: &context, toSlot: toSlot, originX: originX, originY: originY, centerY: centerY)
        }
        if model.origin != nil {
            drawOrigin(in: &context, x: originX, y: originY)
        }
        for (index, mark) in model.marks.enumerated() {
            drawCheckpoint(mark, index: index, in: &context, midY: midY, centerY: centerY)
        }
        drawLiveEnd(in: &context, midY: midY, centerY: centerY)

        if let drag, drag.anchor != drag.current {
            let left = layout.x(min(drag.anchor, drag.current))
            let right = layout.x(max(drag.anchor, drag.current))
            let bracket = Path(
                roundedRect: CGRect(x: left - 6, y: centerY - 11, width: right - left + 12, height: 22),
                cornerRadius: Metrics.Radius.badge, style: .continuous
            )
            context.fill(bracket, with: .color(palette.amberWash))
            context.stroke(bracket, with: .color(palette.amber), lineWidth: 1)
        }
    }

    /// The line of the computer the fork was made from, passing under the track, and the tick
    /// that climbs from the origin into the fork's own track.
    private func drawOriginLines(in context: inout GraphicsContext, x: CGFloat, y: CGFloat, centerY: CGFloat) {
        let half = SpineLayout.originSize / 2
        var base = Path()
        base.move(to: CGPoint(x: max(0, x - half - 9), y: y))
        base.addLine(to: CGPoint(x: x - half, y: y))
        base.move(to: CGPoint(x: x + half, y: y))
        base.addLine(to: CGPoint(x: x + half + 7, y: y))
        context.stroke(base, with: .color(palette.lineStrong), lineWidth: 1)

        var tick = Path()
        tick.move(to: CGPoint(x: x + half, y: y - half))
        tick.addLine(to: CGPoint(x: x + SpineLayout.originJoin, y: centerY))
        context.stroke(tick, with: .color(palette.ink3), style: StrokeStyle(lineWidth: 1, lineCap: .round))
    }

    private func drawOrigin(in context: inout GraphicsContext, x: CGFloat, y: CGFloat) {
        let half = SpineLayout.originSize / 2
        let square = CGRect(x: x - half, y: y - half, width: SpineLayout.originSize, height: SpineLayout.originSize)
        let isStart = scope.fromSlot == 0
        if hovered == .origin {
            context.fill(Path(ellipseIn: square.insetBy(dx: -4.5, dy: -4.5)), with: .color(palette.hover))
        }
        if isStart {
            context.fill(Path(square), with: .color(palette.ink))
        } else {
            context.fill(Path(square), with: .color(palette.plane))
            context.stroke(
                Path(square.insetBy(dx: 0.625, dy: 0.625)),
                with: .color(hovered == .origin ? palette.ink : palette.ink3), lineWidth: 1.25
            )
        }
    }

    /// The receipt on show, as a band along the track between its two ends.
    private func drawBand(in context: inout GraphicsContext, toSlot: Int, originX: CGFloat, originY: CGFloat, centerY: CGFloat) {
        let endX = layout.x(toSlot)
        var band = Path()
        if model.origin != nil, scope.fromSlot == 0 || scope.startsBeforeSpine {
            // From the origin, or through it from further back on the computer it lies on.
            let lead = scope.startsBeforeSpine ? max(0, originX - SpineLayout.originSize / 2 - 9) : originX
            band.move(to: CGPoint(x: lead, y: originY))
            band.addLine(to: CGPoint(x: originX + SpineLayout.originSize / 2, y: originY - SpineLayout.originSize / 2))
            band.addLine(to: CGPoint(x: originX + SpineLayout.originJoin, y: centerY))
        } else if let fromSlot = scope.fromSlot {
            band.move(to: CGPoint(x: layout.x(fromSlot), y: centerY - lift(ofSlot: fromSlot)))
            band.addLine(to: CGPoint(x: layout.x(fromSlot), y: centerY))
        } else if scope.startsBeforeSpine {
            band.move(to: CGPoint(x: 0, y: centerY))
        } else {
            return
        }
        band.addLine(to: CGPoint(x: endX, y: centerY))
        band.addLine(to: CGPoint(x: endX, y: centerY - lift(ofSlot: toSlot)))
        context.stroke(band, with: .color(palette.amber), style: StrokeStyle(lineWidth: 3, lineJoin: .round))
    }

    private func lift(ofSlot slot: Int) -> CGFloat {
        model.mark(at: slot)?.isPreRewindStub == true ? SpineLayout.stubLift : 0
    }

    private func drawCheckpoint(_ mark: CheckpointMark, index: Int, in context: inout GraphicsContext, midY: CGFloat, centerY: CGFloat) {
        guard let slot = model.slot(ofCheckpoint: mark.id) else { return }
        let x = layout.x(slot)
        let isEnd = slot == scope.toSlot || slot == scope.fromSlot
        // Past where the receipt ends, the spine goes quiet.
        let isPast = scope.toSlot.map { slot > $0 } ?? false
        let isHovered = hovered == .checkpoint(mark.id)
        let isAlert = mark.hasCoreAlert
        let isStub = mark.isPreRewindStub
        let lift = isStub ? SpineLayout.stubLift : 0
        let quiet = isPast ? palette.ink3 : palette.ink2

        if isStub {
            // From the checkpoint the stub descends from, or else from the node before it.
            let parent = model.marks[..<index].lastIndex { $0.id == mark.parentID }
            let fromX = parent.flatMap { model.slot(ofCheckpoint: model.marks[$0].id) }.map { layout.x($0) } ?? max(0, x - layout.pitch)
            var climb = Path()
            climb.move(to: CGPoint(x: fromX, y: centerY))
            climb.addLine(to: CGPoint(x: min(fromX + layout.stubRun, x), y: centerY - lift))
            climb.addLine(to: CGPoint(x: x, y: centerY - lift))
            context.stroke(climb, with: .color(quiet), style: StrokeStyle(lineWidth: 1, lineJoin: .round))

            var drop = Path()
            drop.move(to: CGPoint(x: x, y: centerY - lift))
            drop.addLine(to: CGPoint(x: x + layout.stubOverrun, y: centerY - lift))
            drop.addLine(to: CGPoint(x: x + layout.stubOverrun + layout.stubRun, y: centerY))
            context.stroke(drop, with: .color(quiet), style: StrokeStyle(lineWidth: 1, lineJoin: .round, dash: [2, 2]))
        }

        // The newest activity stands right before the node, on the line that leads to it.
        let barMaxHeight = isStub ? SpineLayout.stubBarMaxHeight : SpineLayout.barMaxHeight
        var right = x - SpineLayout.nodeSize / 2 - SpineLayout.barClearance
        for value in mark.activityBars.suffix(isStub ? layout.stubBarCapacity : layout.barCapacity).reversed() {
            let height = max(1, (value * barMaxHeight).rounded())
            let bar = CGRect(x: right - SpineLayout.barWidth, y: midY - lift - height, width: SpineLayout.barWidth, height: height)
            context.fill(Path(bar), with: .color(palette.color(.factRail).opacity(isPast ? 0.45 : 1)))
            right -= SpineLayout.barWidth + SpineLayout.barGap
        }

        let side = isEnd ? SpineLayout.activeNodeSize : SpineLayout.nodeSize
        let node = CGRect(x: x - side / 2, y: centerY - lift - side / 2, width: side, height: side)
        if isHovered {
            context.fill(Path(ellipseIn: node.insetBy(dx: -4, dy: -4)), with: .color(palette.hover))
        }
        if isEnd {
            // A filled node. An alert among the facts keeps its crimson ring around it.
            context.fill(Path(ellipseIn: node), with: .color(isAlert ? palette.crimson : palette.ink))
            if isAlert {
                context.fill(Path(ellipseIn: node.insetBy(dx: 2, dy: 2)), with: .color(palette.ink))
            }
        } else {
            let ring = isAlert ? palette.crimson : (isHovered ? palette.ink : quiet)
            context.fill(Path(ellipseIn: node), with: .color(palette.plane))
            context.stroke(Path(ellipseIn: node.insetBy(dx: 0.75, dy: 0.75)), with: .color(ring), lineWidth: 1.5)
        }

        if showsAudit, mark.auditFindingCount > 0 {
            // A square turned on its corner: what the Audit extension found, under the track.
            let reach = SpineLayout.auditSize / 2.squareRoot()
            let center = CGPoint(x: x, y: centerY + SpineLayout.auditDrop)
            var diamond = Path()
            diamond.move(to: CGPoint(x: center.x, y: center.y - reach))
            diamond.addLine(to: CGPoint(x: center.x + reach, y: center.y))
            diamond.addLine(to: CGPoint(x: center.x, y: center.y + reach))
            diamond.addLine(to: CGPoint(x: center.x - reach, y: center.y))
            diamond.closeSubpath()
            context.fill(diamond, with: .color(palette.opinion))
        }
    }

    /// The live end: a bar, not a node, since it is no checkpoint. What happened since the
    /// last checkpoint stands before it.
    private func drawLiveEnd(in context: inout GraphicsContext, midY: CGFloat, centerY: CGFloat) {
        if let tail, tail.hasWork {
            var right = layout.liveX - 1 - SpineLayout.barClearance
            for value in tail.activityBars.suffix(layout.barCapacity).reversed() {
                let height = max(1, (value * SpineLayout.barMaxHeight).rounded())
                let bar = CGRect(x: right - SpineLayout.barWidth, y: midY - height, width: SpineLayout.barWidth, height: height)
                context.fill(Path(bar), with: .color(palette.color(.factRail).opacity(isLive ? 1 : 0.45)))
                right -= SpineLayout.barWidth + SpineLayout.barGap
            }
        }

        let headHeight: CGFloat = isLive ? 14 : 10
        let head = CGRect(x: layout.liveX - 1, y: centerY - headHeight / 2, width: 2, height: headHeight)
        if hovered == .live {
            let halo = CGRect(x: layout.liveX - 8, y: centerY - 8, width: 16, height: 16)
            context.fill(Path(ellipseIn: halo), with: .color(palette.hover))
        }
        let color: Color = if isLive {
            isRunning ? palette.emerald : palette.ink
        } else {
            hovered == .live ? palette.ink : palette.ink2
        }
        context.fill(Path(roundedRect: head, cornerRadius: 1), with: .color(color))
    }
}

/// The checkpoints of a computer on one line, drawn in one canvas: a track, the activity before
/// each checkpoint as standing bars, a node per checkpoint and the live end.
///
/// - A fork starts at a square under the track: the checkpoint it was made from.
/// - A checkpoint taken before a restore sits above the track, since the computer does not
///   continue from it.
/// - A click on a node, or on the track that leads to it, opens the receipt that ends at it.
///   A drag across nodes opens the receipt between its two ends, and so does a click on one
///   node and a Shift-click on another.
/// - A click on the live end shows the computer live.
private struct CheckpointSpine: View {
    let model: SpineModel
    let scope: SpineScope
    let isLive: Bool
    /// What happened since the last checkpoint. Its activity stands before the live end.
    let tail: LiveTail?
    let isRunning: Bool
    let showsAudit: Bool
    @Binding var hovered: SpineTarget?
    let palette: Palette
    /// A click, and whether Shift was held.
    let onActivate: (SpineTarget, Bool) -> Void
    /// The two slots a drag ran between.
    let onBracket: (Int, Int) -> Void
    let onStep: (Int) -> Void

    @State private var drag: SpineDrag? = nil
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let layout = SpineLayout(width: geometry.size.width, count: model.count)
            let picture = SpinePicture(
                model: model, layout: layout, scope: scope, isLive: isLive, tail: tail, isRunning: isRunning,
                showsAudit: showsAudit, hovered: drag == nil ? hovered : nil, drag: drag, palette: palette,
                pixel: 1 / max(displayScale, 1)
            )

            Canvas { context, size in
                picture.draw(in: &context, size: size)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hovered = model.target(at: point.x, in: layout)
                case .ended: hovered = nil
                }
            }
            .onTapGesture { point in
                if let target = model.target(at: point.x, in: layout) {
                    onActivate(target, NSEvent.modifierFlags.contains(.shift))
                }
            }
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard let current = layout.checkpointSlot(at: value.location.x),
                              let anchor = drag?.anchor ?? layout.checkpointSlot(at: value.startLocation.x) else { return }
                        drag = SpineDrag(anchor: anchor, current: current)
                    }
                    .onEnded { _ in
                        if let drag, drag.anchor != drag.current { onBracket(drag.anchor, drag.current) }
                        drag = nil
                    }
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: WorkspaceMetrics.barHeight)
        .accessibilityElement()
        .accessibilityLabel("Checkpoints")
        .accessibilityValue(accessibilityValue)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onStep(1)
            case .decrement: onStep(-1)
            @unknown default: break
            }
        }
    }

    private var accessibilityValue: String {
        guard let end = scope.toSlot.flatMap({ model.mark(at: $0) }) else { return "Live" }
        let alerts = end.hasCoreAlert ? ", has alerts" : ""
        return "Receipt that ends at checkpoint \(end.id), \(end.label), \(end.time)\(alerts)"
    }
}

/// Two nodes joined by a line: a receipt, as the spine draws one.
private struct SpanGlyph: View {
    var body: some View {
        Canvas { context, size in
            let y = size.height / 2
            context.fill(Path(CGRect(x: 2.5, y: y - 0.75, width: size.width - 5, height: 1.5)), with: .foreground)
            for x in [2.5, size.width - 2.5] {
                context.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .foreground)
            }
        }
        .frame(width: 14, height: 10)
        .accessibilityHidden(true)
    }
}

// MARK: Readout

/// A fixed slot beside the spine. It names what the pointer is over on the spine, or else what
/// the computer is open on.
private struct SpineReadout: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let spine: SpineModel
    let hovered: SpineTarget?
    let palette: Palette

    var body: some View {
        content
            .lineLimit(1)
            .frame(width: WorkspaceMetrics.readoutWidth, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var content: some View {
        switch hovered {
        case .checkpoint(let id):
            // Strong on the checkpoint the receipt on show ends at.
            checkpoint(id, strong: scope.checkpointID == id)
        case .origin:
            if let origin = spine.origin {
                line(lead: "\(origin.computerName) #\(origin.checkpointID)", mono: true, rest: "fork point", short: nil, strong: false)
            }
        case .segment(let endSlot):
            if let ref = spine.receipt(endingAtSlot: endSlot) {
                receipt(ref, strong: scope == .receipt(store.normalized(ref)))
            } else {
                live(strong: scope.isLive)
            }
        case .live:
            live(strong: scope.isLive)
        case nil:
            switch scope {
            case .live: live(strong: true)
            case .receipt(let ref): receipt(ref, strong: true)
            }
        }
    }

    @ViewBuilder
    private func checkpoint(_ id: Int, strong: Bool) -> some View {
        if let mark = store.checkpoint(id) {
            line(lead: "#\(mark.id)", mono: true, rest: "\(mark.label) · \(mark.time)", short: mark.time, strong: strong)
                .help(mark.delta)
        }
    }

    private func receipt(_ ref: SpanRef, strong: Bool) -> some View {
        let ledger = store.spanLedger(for: ref)
        return line(
            lead: store.normalized(ref).shortRangeText, mono: true,
            rest: "· \(SpanLedger.count(ledger.filesCount, "file"))", short: nil, strong: strong
        )
    }

    /// What the computer did since its last checkpoint, when it did anything.
    private func live(strong: Bool) -> some View {
        let tail = store.liveTail(for: computer.id)
        let files = tail.map { SpanLedger.count($0.filesCount, "file") } ?? ""
        let calls = tail.map { SpanLedger.count($0.modelCalls, "model call") } ?? ""

        return Group {
            if let tail, tail.hasWork {
                line(lead: "Live", mono: false, rest: "· \(files) · \(calls)", short: "· \(files)", strong: strong)
            } else if let head = store.headCheckpoint(for: computer.id) {
                line(lead: "Live", mono: false, rest: "· at #\(head.id)", short: nil, strong: strong)
            } else {
                line(lead: "Live", mono: false, rest: nil, short: nil, strong: strong)
            }
        }
    }

    /// One line of the readout. `short` stands in for `rest` when the slot is too narrow, and
    /// the lead alone when that is too wide as well.
    private func line(lead: String, mono: Bool, rest: String?, short: String?, strong: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            row(lead: lead, mono: mono, rest: rest, strong: strong)
            if let short {
                row(lead: lead, mono: mono, rest: short, strong: strong)
            }
            row(lead: lead, mono: mono, rest: nil, strong: strong)
        }
    }

    private func row(lead: String, mono: Bool, rest: String?, strong: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(verbatim: lead)
                .font(mono ? .siloMono(.label, weight: .medium) : .silo(.label, weight: .medium))
                .foregroundStyle(strong ? palette.ink : palette.ink2)
            if let rest {
                Text(verbatim: rest)
                    .font(.silo(.label))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
            }
        }
        .fixedSize()
    }
}

// MARK: Range picker

/// Picks the stretch of time a computer is open on, without the spine: live, the latest
/// receipt, the whole of a fork, or a receipt between any two checkpoints that can be compared.
private struct RangePickerPopover: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette
    let dismiss: () -> Void

    @State private var fromID: Int? = nil
    @State private var toID: Int? = nil

    private static let dotColumnWidth: CGFloat = 36
    private static let rowHeight: CGFloat = 24
    /// The rows the list shows before it scrolls.
    private static let visibleRows: CGFloat = 8

    var body: some View {
        let marks = store.checkpoints(for: computer.id)
        let ancestors = store.ancestorCheckpoints(for: computer.id)

        VStack(alignment: .leading, spacing: 0) {
            quickRanges
            Hairline(color: palette.line)
                .padding(.vertical, 4)
            custom(marks: marks, ancestors: ancestors)
        }
        .frame(width: WorkspaceMetrics.rangePickerWidth - 8)
        .popoverSurface(palette)
        .onAppear {
            toID = scope.checkpointID ?? store.headCheckpoint(for: computer.id)?.id ?? marks.last?.id
            fromID = scope.spanRef?.fromID ?? toID.flatMap { store.parentCheckpointID(of: $0) }
        }
    }

    // MARK: Quick ranges

    @ViewBuilder
    private var quickRanges: some View {
        let latest = store.headCheckpoint(for: computer.id).flatMap { store.spanRef(endingAt: $0.id) }
        let fork = store.forkSpanRef(for: computer.id)

        quickRow("Live", range: nil, selected: scope.isLive) {
            store.returnToLive(for: computer.id)
        }
        if let latest, latest != fork {
            quickRow("Latest receipt", range: latest, selected: scope == .receipt(latest)) {
                store.setScope(.receipt(latest), for: computer.id)
            }
        }
        if let fork {
            quickRow("Whole fork", range: fork, selected: scope == .receipt(fork)) {
                store.setScope(.receipt(fork), for: computer.id)
            }
        }
    }

    private func quickRow(_ title: String, range: SpanRef?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 12)
                if let range {
                    Text(verbatim: range.shortRangeText)
                        .font(.siloMono(.label))
                        .foregroundStyle(palette.ink2)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(selected ? 1 : 0)
            }
        }
        .buttonStyle(PopoverRowStyle(palette: palette, selected: selected))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Custom receipt

    private func custom(marks: [CheckpointMark], ancestors: [AncestorCheckpoint]) -> some View {
        let rows = CGFloat(marks.count + ancestors.count) + (ancestors.isEmpty ? 0 : 2)

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                CapsLabel(text: "Custom receipt", palette: palette)
                Spacer(minLength: 8)
                CapsLabel(text: "From", palette: palette)
                    .frame(width: Self.dotColumnWidth)
                CapsLabel(text: "To", palette: palette)
                    .frame(width: Self.dotColumnWidth)
            }
            .padding(.leading, 8)
            .frame(height: Self.rowHeight)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if let base = ancestors.first {
                        groupLabel("Base (\(base.computerName))")
                        ForEach(ancestors) { ancestor in
                            row(ancestor.mark, canEnd: false)
                        }
                        groupLabel("This computer")
                    }
                    ForEach(marks) { mark in
                        row(mark, canEnd: true)
                    }
                }
            }
            .frame(height: min(rows, Self.visibleRows) * Self.rowHeight)

            footer
        }
    }

    private func groupLabel(_ text: String) -> some View {
        Text(text)
            .font(.silo(.caption, weight: .medium))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Self.rowHeight)
    }

    /// One checkpoint, with a node to start the receipt at it and, on this computer, one to
    /// end the receipt at it.
    private func row(_ mark: CheckpointMark, canEnd: Bool) -> some View {
        HStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "#\(mark.id)")
                    .font(.siloMono(.label, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .frame(width: 28, alignment: .leading)
                Text(mark.label)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(mark.time)
                    .font(.siloMono(.caption))
                    .foregroundStyle(palette.ink2)
            }
            .lineLimit(1)
            .padding(.leading, 8)

            Button {
                fromID = mark.id
            } label: {
                Color.clear
            }
            .buttonStyle(RangeDotStyle(palette: palette, selected: fromID == mark.id))
            .focusEffectDisabled()
            .frame(width: Self.dotColumnWidth)
            .accessibilityLabel("From checkpoint \(mark.id)")
            .accessibilityAddTraits(fromID == mark.id ? .isSelected : [])

            if canEnd {
                Button {
                    toID = mark.id
                } label: {
                    Color.clear
                }
                .buttonStyle(RangeDotStyle(palette: palette, selected: toID == mark.id))
                .focusEffectDisabled()
                .frame(width: Self.dotColumnWidth)
                .accessibilityLabel("To checkpoint \(mark.id)")
                .accessibilityAddTraits(toID == mark.id ? .isSelected : [])
            } else {
                Color.clear.frame(width: Self.dotColumnWidth, height: 1)
            }
        }
        .frame(height: Self.rowHeight)
    }

    /// The receipt between the two picks, the older first. `nil` when they cannot be compared.
    private var picked: SpanRef? {
        guard let fromID, let toID, store.canCompare(fromID, with: toID),
              let from = store.checkpoint(fromID), let to = store.checkpoint(toID) else { return nil }
        if from.computer == to.computer, (from.timeSeconds, from.id) > (to.timeSeconds, to.id) {
            return SpanRef(computerID: computer.id, fromID: to.id, toID: from.id)
        }
        return SpanRef(computerID: computer.id, fromComputerID: from.computer, fromID: from.id, toID: to.id)
    }

    private var footer: some View {
        let picked = picked

        return HStack(spacing: 8) {
            Text(verbatim: picked?.shortRangeText ?? "Pick two checkpoints")
                .font(picked == nil ? .silo(.label) : .siloMono(.label, weight: .medium))
                .foregroundStyle(picked == nil ? palette.ink2 : palette.ink)
                .lineLimit(1)
            Spacer(minLength: 8)
            Button("Open receipt") {
                guard let picked else { return }
                dismiss()
                store.setScope(.receipt(picked), for: computer.id)
            }
            .actionButton(palette, .primary, compact: true)
            .disabled(picked == nil)
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}

/// A node to pick one end of a receipt with: a ring, filled once picked, as on the spine.
private struct RangeDotStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        RangeDotBody(configuration: configuration, palette: palette, selected: selected)
    }
}

private struct RangeDotBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if selected {
                    Circle().fill(palette.ink).frame(width: 10, height: 10)
                } else {
                    Circle().strokeBorder(hovering ? palette.ink : palette.ink2, lineWidth: 1.5).frame(width: 8, height: 8)
                }
            }
            .background(shape.fill(hovering || configuration.isPressed ? palette.hover : .clear).padding(.horizontal, 4))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette).padding(.horizontal, 6) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }
}

// MARK: - Receipt strip

/// Shown while the computer is open on a receipt: which receipt the lenses hold, what can be
/// done with the checkpoint it ends at, and the way back to live.
private struct TimeScopeStrip: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    /// The receipt the computer is open on.
    let ref: SpanRef
    let palette: Palette

    @State private var showsRangePicker = false
    @State private var showsExport = false
    @State private var confirmsRestore = false

    private var scope: WorkspaceScope { .receipt(ref) }

    var body: some View {
        HStack(spacing: 8) {
            SiloBadge(text: "RECEIPT", palette: palette, tone: .attention)
            rangeButton
            Text(store.scopeDetailSubtitle(for: computer.id, scope: scope))
                .font(.silo(.label))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            actions
                .layoutPriority(1)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.stripHeight)
        .background(palette.plane.overlay(palette.amberWash.opacity(0.45)))
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.amber).frame(width: 2)
        }
        .overlay(alignment: .bottom) {
            Hairline(color: palette.line)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Receipt")
        .onChange(of: ref) {
            confirmsRestore = false
        }
    }

    /// The receipt on show: `#39 → #40`, or `dev-box #40 → #46` for one that starts on a
    /// computer this one was forked from. It opens the picker.
    private var rangeButton: some View {
        let title = store.scopeSummaryTitle(for: computer.id, scope: scope)

        return Button {
            showsRangePicker.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: title)
                    .font(.siloMono(.label, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(palette.ink2)
            }
        }
        .actionButton(palette, .subtle, compact: true)
        .help("Pick another receipt")
        .accessibilityLabel("Receipt")
        .accessibilityValue(title)
        .popover(isPresented: $showsRangePicker, arrowEdge: .bottom) {
            RangePickerPopover(store: store, computer: computer, scope: scope, palette: palette) {
                showsRangePicker = false
            }
        }
    }

    /// Fork and Restore act on the checkpoint the receipt ends at, so each names it.
    private var actions: some View {
        HStack(spacing: 4) {
            Button {
                store.forkComputer(computer.id, fromCheckpoint: ref.toID)
            } label: {
                Text(verbatim: "Fork #\(ref.toID)")
            }
            .actionButton(palette, .ghost, compact: true)
            .help("New computer from this checkpoint")
            .accessibilityLabel("Fork from checkpoint \(ref.toID)")

            Button {
                confirmsRestore = true
            } label: {
                Text(verbatim: "Restore #\(ref.toID)")
            }
            .actionButton(palette, .ghost, compact: true)
            .help("Restore computer to this checkpoint")
            .accessibilityLabel("Restore to checkpoint \(ref.toID)")
            .popover(isPresented: $confirmsRestore, arrowEdge: .bottom) {
                if let mark = store.checkpoint(ref.toID) {
                    RestoreConfirmation(
                        computerName: computer.name, mark: mark, palette: palette,
                        onCancel: { confirmsRestore = false },
                        onRestore: {
                            confirmsRestore = false
                            store.restoreComputer(computer.id, toCheckpoint: mark.id)
                        }
                    )
                }
            }

            Button {
                showsExport.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                }
            }
            .actionButton(palette, .ghost, compact: true)
            .help("Copy or save this receipt")
            .popover(isPresented: $showsExport, arrowEdge: .bottom) {
                ReceiptExportMenu(store: store, ledger: store.spanLedger(for: ref), palette: palette) {
                    showsExport = false
                }
            }

            Button("Return to Live") {
                store.returnToLive(for: computer.id)
            }
            .actionButton(palette, .primary, compact: true)
            .padding(.leading, 4)
        }
    }
}

/// The ways a receipt leaves the app: as Markdown or as JSONL on the pasteboard, or as a
/// folder that holds both.
private struct ReceiptExportMenu: View {
    @ObservedObject var store: SiloStore
    let ledger: SpanLedger
    let palette: Palette
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Button {
                dismiss()
                store.copySpanMarkdown(ledger)
            } label: {
                HStack(spacing: 8) {
                    Text("Copy Markdown")
                    Spacer(minLength: 16)
                    KbdBadge(text: "⇧⌘C", palette: palette)
                }
            }
            .buttonStyle(PopoverRowStyle(palette: palette))
            .focusEffectDisabled()

            Button("Copy JSONL") {
                dismiss()
                store.copySpanJSONL(ledger)
            }
            .buttonStyle(PopoverRowStyle(palette: palette))
            .focusEffectDisabled()

            Button("Save receipt folder…") {
                dismiss()
                store.saveReceiptBundle(ledger)
            }
            .buttonStyle(PopoverRowStyle(palette: palette))
            .focusEffectDisabled()
        }
        .frame(width: 216)
        .popoverSurface(palette)
    }
}

/// Asks before a restore: which checkpoint the computer goes back to, and that the work it
/// goes back past is saved first.
private struct RestoreConfirmation: View {
    let computerName: String
    let mark: CheckpointMark
    let palette: Palette
    let onCancel: () -> Void
    let onRestore: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Restore \(computerName) to #\(mark.id)?")
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(mark.label) · \(mark.time)")
                .font(.silo(.label))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            Text("Silo saves the current state as a checkpoint before restoring.")
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel", action: onCancel)
                    .actionButton(palette, .subtle, compact: true)
                Button("Restore", action: onRestore)
                    .actionButton(palette, .primary, compact: true)
            }
            .padding(.top, 8)
        }
        .padding(8)
        .frame(width: 280, alignment: .leading)
        .popoverSurface(palette)
    }
}

// MARK: - Computer actions

/// Opens what can be done to the computer itself.
private struct ComputerActionsButton: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette

    @State private var showsActions = false

    var body: some View {
        Button {
            showsActions.toggle()
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 11, weight: .semibold))
        }
        .actionButton(palette, .ghost, compact: true, iconOnly: true)
        .help("Computer actions")
        .accessibilityLabel("Computer actions")
        .popover(isPresented: $showsActions, arrowEdge: .bottom) {
            ComputerActionsMenu(store: store, computer: computer, palette: palette) {
                showsActions = false
            }
        }
    }
}

/// What can be done to a computer: run, pause or stop it, save a checkpoint, fork it, or drop
/// it. Every computer has the same list, since none has a role of its own: any one can be
/// dropped. Drop asks first, in the place of the list.
private struct ComputerActionsMenu: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette
    let dismiss: () -> Void

    @State private var confirmsDrop = false

    var body: some View {
        Group {
            if confirmsDrop {
                DropConfirmation(
                    store: store, computer: computer, palette: palette,
                    onCancel: { confirmsDrop = false },
                    onDrop: {
                        dismiss()
                        store.dropComputer(computer.id)
                    }
                )
            } else {
                ComputerActionsList(
                    store: store, computer: computer, palette: palette, dismiss: dismiss,
                    onAskDrop: { confirmsDrop = true }
                )
            }
        }
        .frame(width: WorkspaceMetrics.computerActionsWidth - 8)
        .popoverSurface(palette)
    }
}

/// One way to change the state of a computer, as the list offers it.
private struct LifecycleAction: Identifiable {
    let title: String
    let symbol: String
    let state: ComputerState
    var id: String { title }

    /// What a computer in a state can be asked to do next. A stopped computer can only start.
    static func actions(from state: ComputerState) -> [LifecycleAction] {
        let stop = LifecycleAction(title: "Stop", symbol: "stop.fill", state: .stopped)
        switch state {
        case .running: return [LifecycleAction(title: "Pause", symbol: "pause.fill", state: .paused), stop]
        case .paused: return [LifecycleAction(title: "Resume", symbol: "play.fill", state: .running), stop]
        case .idle: return [LifecycleAction(title: "Start", symbol: "play.fill", state: .running), stop]
        case .stopped: return [LifecycleAction(title: "Start", symbol: "play.fill", state: .running)]
        }
    }
}

private struct ComputerActionsList: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette
    let dismiss: () -> Void
    let onAskDrop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The computer and its state, on the grid of the rows under it.
            HStack(spacing: 8) {
                ComputerStatusMark(status: computer.state, palette: palette)
                    .frame(width: 14)
                Text(verbatim: computer.name)
                    .font(.silo(.label, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .truncationMode(.middle)
                Text(computer.state.label)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .fixedSize()
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(height: WorkspaceMetrics.rowHeight)
            .accessibilityElement(children: .combine)

            ForEach(LifecycleAction.actions(from: computer.state)) { action in
                row(action.title, symbol: action.symbol) {
                    store.setComputerState(action.state, for: computer.id)
                }
            }
            divider
            row("Save checkpoint", symbol: "plus") {
                store.saveCheckpoint(on: computer.id)
            }
            row("Fork", symbol: "arrow.triangle.branch") {
                store.forkComputer(computer.id)
            }
            divider
            // Stays open: the same popover asks before it drops.
            Button(action: onAskDrop) {
                label("Drop…", symbol: "trash", color: palette.crimsonText)
            }
            .buttonStyle(PopoverRowStyle(palette: palette))
            .focusEffectDisabled()
        }
    }

    private var divider: some View {
        Hairline(color: palette.line)
            .padding(.vertical, 4)
    }

    private func row(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            dismiss()
            action()
        } label: {
            label(title, symbol: symbol, color: palette.ink)
        }
        .buttonStyle(PopoverRowStyle(palette: palette))
        .focusEffectDisabled()
    }

    private func label(_ title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(color == palette.ink ? palette.ink2 : color)
                .frame(width: 14)
            Text(title)
                .foregroundStyle(color)
            Spacer(minLength: 0)
        }
    }
}

/// Asks before a computer is dropped, and says what becomes of what it holds.
private struct DropConfirmation: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette
    let onCancel: () -> Void
    let onDrop: () -> Void

    var body: some View {
        let checkpoints = store.checkpoints(for: computer.id).count
        let forks = store.computers.count { $0.parentComputerID == computer.id }
        let asks = store.openLinkAsks.count { $0.computer == computer.id }

        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "Drop \(computer.name)?")
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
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
                Button("Cancel", action: onCancel)
                    .actionButton(palette, .subtle, compact: true)
                Button("Drop", action: onDrop)
                    .actionButton(palette, .danger, compact: true)
            }
            .padding(.top, 8)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Boundary

private extension BoundaryPosture {
    var symbol: String {
        switch self {
        case .open: "globe"
        case .limited: "shield.lefthalf.filled"
        case .closed: "lock.fill"
        }
    }
}

/// The computer's boundary. It opens a list of the three postures, so that one stray click
/// cannot change what the computer may reach.
private struct PostureChip: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let palette: Palette

    @State private var showsChoices = false

    var body: some View {
        Button {
            showsChoices.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: computer.posture.symbol)
                    .font(.system(size: 10, weight: .medium))
                    .frame(width: 12)
                // Every posture's name reserves the width, so the chip is as wide for each.
                ZStack(alignment: .leading) {
                    ForEach(BoundaryPosture.allCases) { posture in
                        Text(posture.rawValue)
                            .opacity(posture == computer.posture ? 1 : 0)
                    }
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(palette.ink2)
            }
        }
        .actionButton(palette, .subtle, compact: true)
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
                            Image(systemName: posture.symbol)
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

// MARK: - Record lens

/// The record: a 24pt header, the table, and a 24pt status bar that is always there.
private struct RecordLens: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette
    let isActive: Bool

    var body: some View {
        VStack(spacing: 0) {
            RecordHeader(store: store, computer: computer, scope: scope, palette: palette)
            Hairline(color: palette.line)
            AppKitFlightTable(store: store, palette: palette, isActive: isActive)
                .overlay {
                    if store.filteredFlightRows.isEmpty {
                        Text(isFiltered ? "No rows match." : "Nothing recorded in this range.")
                            .font(.silo(.body))
                            .foregroundStyle(palette.ink2)
                            .allowsHitTesting(false)
                    }
                }
            Hairline(color: palette.line)
            RecordStatusBar(store: store, computer: computer, scope: scope, palette: palette)
        }
        // Esc reaches the table itself while it holds the keys. This clears the selection when
        // something else in the lens holds them, like the filter field.
        .onKeyPress(.escape) {
            guard isActive, store.selectedFlightRowID != nil else { return .ignored }
            store.selectedFlightRowID = nil
            return .handled
        }
    }

    private var isFiltered: Bool {
        store.streamFilter != .all || !store.streamQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// How many rows of the kinds worth a click the record on show holds.
private struct RecordCounts: Equatable {
    let computerID: String
    let scope: WorkspaceScope
    let mismatches: Int
    let gaps: Int
}

/// The column names of the table, on its grid, with the filters in the room over the event.
private struct RecordHeader: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    @State private var showsFilters = false
    /// The counts of a scope that is not live, taken while no filter hides rows. Such a scope
    /// gets no new rows, so they hold until the scope changes.
    @State private var frozenCounts: RecordCounts? = nil

    var body: some View {
        HStack(spacing: 0) {
            CapsLabel(text: "Time", palette: palette)
                .frame(width: FlightGrid.timeWidth, alignment: .leading)
                .padding(.leading, FlightGrid.gutter + FlightGrid.railWidth)
            CapsLabel(text: "Kind", palette: palette)
                .frame(width: FlightGrid.kindWidth, alignment: .leading)
                .padding(.leading, FlightGrid.gap)
            CapsLabel(text: "Entry", palette: palette)
                .padding(.leading, FlightGrid.gap)
            Spacer(minLength: FlightGrid.eventTrailing)
            controls
            Hairline(color: palette.lineStrong, vertical: true)
                .frame(height: 12)
                .padding(.leading, 8)
            CapsLabel(text: "Detail", palette: palette)
                .padding(.leading, 10)
            CapsLabel(text: "Size", palette: palette)
                .frame(width: FlightGrid.sizeWidth, alignment: .trailing)
                .padding(.leading, FlightGrid.gap)
                .padding(.trailing, FlightGrid.gap + FlightGrid.matchWidth + FlightGrid.gutter)
        }
        .frame(height: WorkspaceMetrics.rowHeight)
        .background(palette.canvas)
        .onAppear(perform: countFrozenRows)
        .onChange(of: store.flightRevision) { countFrozenRows() }
    }

    private var isUnfiltered: Bool {
        store.streamFilter == .all && store.streamQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func countFrozenRows() {
        guard !scope.isLive, isUnfiltered else { return }
        let rows = store.filteredFlightRows
        frozenCounts = RecordCounts(
            computerID: computer.id, scope: scope,
            mismatches: rows.count { $0.match == .mismatch }, gaps: rows.count { $0.kind == .gap }
        )
    }

    /// The rows of one kind inside the scope on show. `nil` when a filter hides them and they
    /// were not counted before it did.
    private func count(_ filter: StreamFilter) -> Int? {
        func matches(_ row: FlightRow) -> Bool {
            filter == .mismatches ? row.match == .mismatch : row.kind == .gap
        }
        if scope.isLive { return store.flightRows.count(where: matches) }
        if let frozenCounts, frozenCounts.computerID == computer.id, frozenCounts.scope == scope {
            return filter == .mismatches ? frozenCounts.mismatches : frozenCounts.gaps
        }
        return isUnfiltered ? store.filteredFlightRows.count(where: matches) : nil
    }

    private var controls: some View {
        let mismatches = count(.mismatches) ?? 0
        let gaps = count(.gaps) ?? 0

        return HStack(spacing: 4) {
            if mismatches > 0 || store.streamFilter == .mismatches {
                countChip(
                    symbol: "diamond", count: mismatches, tint: palette.crimsonText, filter: .mismatches,
                    help: mismatches == 1 ? "1 report disagrees" : "\(mismatches) reports disagree"
                )
            }
            if gaps > 0 || store.streamFilter == .gaps {
                countChip(
                    symbol: "eye.slash", count: gaps, tint: palette.amberText, filter: .gaps,
                    help: gaps == 1 ? "1 gap in the record" : "\(gaps) gaps in the record"
                )
            }
            filterButton
            SiloTextField(placeholder: "Filter record…", text: $store.streamQuery, palette: palette, compact: true)
                .frame(width: WorkspaceMetrics.filterFieldWidth)
            liveButton
        }
    }

    /// How many rows of one kind the record holds. A click shows only those; a second click
    /// shows all again.
    private func countChip(symbol: String, count: Int, tint: Color, filter: StreamFilter, help: String) -> some View {
        let active = store.streamFilter == filter

        return Button {
            store.streamFilter = active ? .all : filter
        } label: {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                Text(count.formatted()).monospacedDigit()
            }
            .foregroundStyle(tint)
        }
        .actionButton(palette, .ghost, compact: true)
        .background {
            if active {
                RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous).fill(palette.activeFill)
            }
        }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var filterButton: some View {
        Button {
            showsFilters.toggle()
        } label: {
            HStack(spacing: 5) {
                // The longest name reserves the width, so the field beside it stays put.
                ZStack(alignment: .leading) {
                    ForEach(StreamFilter.allCases) { filter in
                        Text(filter.rawValue)
                            .opacity(filter == store.streamFilter ? 1 : 0)
                    }
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
        }
        .actionButton(palette, .ghost, compact: true)
        .help("Filter by kind")
        .accessibilityLabel("Filter rows")
        .accessibilityValue(store.streamFilter.rawValue)
        .popover(isPresented: $showsFilters, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                ForEach(StreamFilter.allCases) { filter in
                    Button {
                        showsFilters = false
                        store.streamFilter = filter
                    } label: {
                        HStack(spacing: 8) {
                            Text(filter.rawValue)
                            Spacer(minLength: 16)
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .semibold))
                                .opacity(filter == store.streamFilter ? 1 : 0)
                        }
                    }
                    .buttonStyle(PopoverRowStyle(palette: palette, selected: filter == store.streamFilter))
                    .focusEffectDisabled()
                    .accessibilityAddTraits(filter == store.streamFilter ? .isSelected : [])
                }
            }
            .frame(width: 168)
            .popoverSurface(palette)
        }
    }

    /// Follows the record as it grows, or holds it still. Only a running computer has more,
    /// and only while it is shown live.
    private var liveButton: some View {
        let help: String = if !scope.isLive {
            "Return to Live to follow"
        } else if !store.canStream {
            "Computer is not running"
        } else {
            store.isStreaming ? "Pause live record" : "Follow live record"
        }

        return Button {
            store.toggleStream()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .strokeBorder(store.isStreaming ? palette.emerald : palette.ink2, lineWidth: 1.5)
                    .background(Circle().fill(store.isStreaming ? palette.emerald : .clear))
                    .frame(width: 6, height: 6)
                ZStack(alignment: .leading) {
                    Text("Live").opacity(store.isStreaming ? 1 : 0)
                    Text("Paused").opacity(store.isStreaming ? 0 : 1)
                }
            }
        }
        .actionButton(palette, .ghost, compact: true)
        .disabled(!store.canStream)
        .help(help)
        .accessibilityLabel(store.isStreaming ? "Live" : "Paused")
    }
}

/// The row count, or the selected row in full: its event can be read to the end and copied.
/// A scope that is not live says so beside the count.
private struct RecordStatusBar: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    var body: some View {
        Group {
            if let row = store.selectedFlightRow {
                selected(row)
            } else {
                HStack(spacing: 8) {
                    Text(countText)
                        .font(.silo(.label))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                    if !scope.isLive {
                        SiloBadge(text: store.scopeSummaryTitle(for: computer.id, scope: scope), palette: palette)
                            .help("Frozen: no new rows")
                    }
                }
                .padding(.horizontal, WorkspaceMetrics.gutter)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: WorkspaceMetrics.rowHeight)
        .background(palette.plane)
    }

    private var countText: String {
        let shown = store.filteredFlightRows.count
        let all = store.scopedFlightRowCount(for: computer.id, scope: scope)
        let rows = shown == 1 ? "1 row" : "\(shown.formatted()) rows"
        let count = shown == all ? rows : "\(rows) of \(all.formatted())"
        return scope.isLive ? count : "\(count) · Frozen"
    }

    private func selected(_ row: FlightRow) -> some View {
        HStack(spacing: 0) {
            EpistemicRailView(kind: row.kind, palette: palette, alert: row.alert)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "#\(row.id)")
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                Text(row.time)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                Text(row.event)
                    .font(eventFont(row))
                    .foregroundStyle(palette.ink)
                    .truncationMode(row.isCommand ? .tail : .middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !row.detail.isEmpty {
                    Text(row.detail)
                        .font(.silo(.label))
                        .foregroundStyle(row.alert ? palette.crimsonText : palette.ink2)
                }
                if !row.size.isEmpty {
                    Text(row.size)
                        .font(.siloMono(.label))
                        .foregroundStyle(palette.ink2)
                }
            }
            .lineLimit(1)
            Button("Copy") {
                store.copy(row.event, toastMessage: "Copied row #\(row.id)")
            }
            .actionButton(palette, .ghost, compact: true)
            .padding(.leading, 8)
        }
        .padding(.leading, WorkspaceMetrics.gutter)
        .padding(.trailing, 8)
    }

    private func eventFont(_ row: FlightRow) -> Font {
        switch row.kind {
        case .fact: .siloMono(.body)
        case .report: .siloMono(.body).italic()
        case .gap, .opinion: .silo(.label)
        }
    }
}

// MARK: - Diff lens

/// The files that changed in the stretch of time on show: the list on the left, the selected
/// file's diff on the right.
private struct DiffLens: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    var body: some View {
        let diffs = store.scopedDiffs(for: computer.id, scope: scope)
        // A path left over from another stretch of time shows the first file, in the list too.
        let selection = Binding<String?>(
            get: { store.computerDiffPath.flatMap { path in diffs.contains { $0.path == path } ? path : nil } },
            set: { store.computerDiffPath = $0 }
        )

        HStack(spacing: 0) {
            if !diffs.isEmpty {
                DiffFileList(documents: diffs, selectedPath: selection, palette: palette)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(palette.plane)
                Hairline(color: palette.line, vertical: true)
            }
            DiffPane(
                documents: diffs,
                selectedPath: selection,
                mode: $store.diffMode,
                palette: palette,
                showsStepper: false,
                emptyMessage: "No files changed in this range.",
                onRestore: { store.restoreFile($0) },
                isRestored: { store.isRestored($0) },
                onRemoveAdded: { store.removeAddedFile($0) },
                isRemoved: { store.isRemovedAdded($0) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }
}

// MARK: - Network lens

/// `16 | rail 12 | 8 | host 180 | 12 | process | 12 | secret 140 | 12 | requests 48 | 12 |
/// bar 64 | sent 64 | 12 | last 64 | 12 | action 64 | 16`.
private enum NetworkGrid {
    static let railGap: CGFloat = 8
    static let hostWidth: CGFloat = 180
    static let gap: CGFloat = 12
    static let secretWidth: CGFloat = 140
    static let callsWidth: CGFloat = 48
    static let barWidth: CGFloat = 64
    static let barHeight: CGFloat = 4
    static let sentWidth: CGFloat = 64
    static let lastWidth: CGFloat = 64
    static let actionWidth: CGFloat = 64
}

/// The dropped packets, on the hosts' grid: the last two columns end where Sent and Last end.
/// `16 | rail 12 | 8 | protocol 72 | 12 | destination | 12 | ports 64 | 12 | kind 140 | 12 |
/// packets 64 | 12 | last 64 | 12 | 64 | 16`.
private enum DroppedGrid {
    static let protocolWidth: CGFloat = 72
    static let portsWidth: CGFloat = 64
    static let kindWidth: CGFloat = 140
    static let packetsWidth: CGFloat = 64
}

/// The hosts the computer talked to in the stretch of time on show, one 24pt row each. While
/// live, the ports that wait for a reply come first. Under the hosts, the addresses that
/// packets tried to reach around the proxy.
private struct NetworkLens: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    var body: some View {
        let hosts = store.scopedHosts(for: computer.id, scope: scope)
        let dropped = store.scopedDroppedProbes(for: computer.id, scope: scope)
        let callbacks = scope.isLive ? store.waitingCallbacks(for: computer.id) : []
        let largest = hosts.map(\.bytesKB).max() ?? 0
        let highlighted = store.highlightedNetworkHost

        VStack(spacing: 0) {
            if !callbacks.isEmpty {
                openPorts(callbacks)
                Hairline(color: palette.line)
            }
            header
            Hairline(color: palette.line)
            if hosts.isEmpty && dropped.isEmpty {
                Text("No network activity in this range.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: 0) {
                            if hosts.isEmpty {
                                Text("No hosts reached.")
                                    .font(.silo(.label))
                                    .foregroundStyle(palette.ink2)
                                    .padding(.leading, WorkspaceMetrics.gutter + EpistemicRail.width + NetworkGrid.railGap)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(height: WorkspaceMetrics.rowHeight)
                            }
                            ForEach(hosts) { host in
                                HostRow(
                                    store: store,
                                    computerID: computer.id,
                                    host: host,
                                    share: largest > 0 ? host.bytesKB / largest : 0,
                                    selected: host.host == highlighted,
                                    palette: palette,
                                    // A second click on the host pointed out lets go of it.
                                    onSelect: { store.highlightedNetworkHost = host.host == highlighted ? nil : host.host }
                                )
                                .id(host.host)
                            }
                            if !dropped.isEmpty {
                                droppedPackets(dropped)
                            }
                        }
                    }
                    .onAppear {
                        if let highlighted { proxy.scrollTo(highlighted, anchor: .center) }
                    }
                    .onChange(of: highlighted) {
                        if let highlighted { proxy.scrollTo(highlighted, anchor: .center) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
    }

    // MARK: Dropped packets

    private func droppedPackets(_ records: [DroppedProbeRecord]) -> some View {
        let total = records.reduce(0) { $0 + $1.packets }

        return VStack(alignment: .leading, spacing: 0) {
            Hairline(color: palette.line)
            HStack(spacing: 8) {
                CapsLabel(text: "Dropped packets", palette: palette, color: palette.ink2)
                SiloBadge(text: total.formatted(), palette: palette, tone: .alert)
            }
            .padding(.leading, WorkspaceMetrics.gutter + EpistemicRail.width + NetworkGrid.railGap)
            .frame(height: WorkspaceMetrics.rowHeight)
            .padding(.top, 8)
            .accessibilityElement(children: .combine)
            droppedHeader
            Hairline(color: palette.line)
            ForEach(records) { record in
                droppedRow(record)
            }
        }
    }

    private var droppedHeader: some View {
        HStack(spacing: 0) {
            CapsLabel(text: "Protocol", palette: palette)
                .frame(width: DroppedGrid.protocolWidth, alignment: .leading)
                .padding(.leading, EpistemicRail.width + NetworkGrid.railGap)
            CapsLabel(text: "Destination", palette: palette)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Ports", palette: palette)
                .frame(width: DroppedGrid.portsWidth, alignment: .leading)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Kind", palette: palette)
                .frame(width: DroppedGrid.kindWidth, alignment: .leading)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Packets", palette: palette)
                .frame(width: DroppedGrid.packetsWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Last", palette: palette)
                .frame(width: NetworkGrid.lastWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
            Color.clear
                .frame(width: NetworkGrid.actionWidth, height: 1)
                .padding(.leading, NetworkGrid.gap)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.rowHeight)
    }

    /// One address. The boundary dropped every packet to it, so its rail is the crimson of an
    /// alert.
    private func droppedRow(_ record: DroppedProbeRecord) -> some View {
        HStack(spacing: 0) {
            EpistemicRailView(kind: .fact, palette: palette, alert: true)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(record.protocolName)
                    .font(.siloMono(.body))
                    .foregroundStyle(palette.ink)
                    .frame(width: DroppedGrid.protocolWidth, alignment: .leading)
                    .padding(.leading, NetworkGrid.railGap)
                Text(record.destination)
                    .font(.siloMono(.body))
                    .foregroundStyle(palette.ink)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, NetworkGrid.gap)
                Text(record.ports)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: DroppedGrid.portsWidth, alignment: .leading)
                    .padding(.leading, NetworkGrid.gap)
                Text(record.category)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: DroppedGrid.kindWidth, alignment: .leading)
                    .padding(.leading, NetworkGrid.gap)
                Text(record.packets.formatted())
                    .font(.siloMono(.label, weight: .medium))
                    .foregroundStyle(palette.crimsonText)
                    .frame(width: DroppedGrid.packetsWidth, alignment: .trailing)
                    .padding(.leading, NetworkGrid.gap)
                Text(record.lastTime)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: NetworkGrid.lastWidth, alignment: .trailing)
                    .padding(.leading, NetworkGrid.gap)
            }
            .lineLimit(1)
            Color.clear
                .frame(width: NetworkGrid.actionWidth, height: 1)
                .padding(.leading, NetworkGrid.gap)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.rowHeight)
        .accessibilityElement(children: .combine)
    }

    /// Local ports that Silo holds open for one reply each, like the callback of a sign-in.
    private func openPorts(_ callbacks: [BrowserLinkAsk]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            CapsLabel(text: "Open ports", palette: palette)
                .padding(.leading, WorkspaceMetrics.gutter + EpistemicRail.width + NetworkGrid.railGap)
                .frame(height: WorkspaceMetrics.rowHeight)
            ForEach(callbacks) { callback in
                HStack(spacing: 0) {
                    EpistemicRailView(kind: .fact, palette: palette)
                    HStack(alignment: .firstTextBaseline, spacing: NetworkGrid.gap) {
                        Text("localhost:\(String(callback.callbackPort)) → \(computer.name):8080")
                            .font(.siloMono(.body))
                            .foregroundStyle(palette.ink)
                            .fixedSize()
                        Text("Sign-in callback · forwards one reply, then closes")
                            .font(.silo(.label))
                            .foregroundStyle(palette.ink2)
                            .truncationMode(.tail)
                    }
                    .lineLimit(1)
                    .padding(.leading, NetworkGrid.railGap)
                }
                .padding(.horizontal, WorkspaceMetrics.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: WorkspaceMetrics.rowHeight)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            CapsLabel(text: "Host", palette: palette)
                .frame(width: NetworkGrid.hostWidth, alignment: .leading)
                .padding(.leading, EpistemicRail.width + NetworkGrid.railGap)
            CapsLabel(text: "Process", palette: palette)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Secret", palette: palette)
                .frame(width: NetworkGrid.secretWidth, alignment: .leading)
                .padding(.leading, NetworkGrid.gap)
            // Wider than its column, so it runs back over the empty end of the one before.
            CapsLabel(text: "Requests", palette: palette)
                .fixedSize()
                .frame(width: NetworkGrid.callsWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Sent", palette: palette)
                .frame(width: NetworkGrid.barWidth + NetworkGrid.sentWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
            CapsLabel(text: "Last", palette: palette)
                .frame(width: NetworkGrid.lastWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
            Color.clear
                .frame(width: NetworkGrid.actionWidth, height: 1)
                .padding(.leading, NetworkGrid.gap)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.rowHeight)
    }
}

/// One host. The whole row selects; Deny shows while the row is hovered or selected, in a slot
/// that is always there, so the row never moves.
private struct HostRow: View {
    @ObservedObject var store: SiloStore
    /// The computer the row is shown on. History writes a denial there.
    let computerID: String
    let host: HostRecord
    /// The host's bytes as a part of the most any host on show sent.
    let share: Double
    let selected: Bool
    let palette: Palette
    let onSelect: () -> Void

    @State private var hovering = false

    var body: some View {
        let denied = store.isHostDenied(host.host)

        HStack(spacing: 0) {
            Button(action: onSelect) {
                cells(denied: denied)
                    .padding(.leading, WorkspaceMetrics.gutter)
            }
            .buttonStyle(FlatRowStyle(palette: palette))
            .focusEffectDisabled()
            .accessibilityAddTraits(selected ? .isSelected : [])

            action(denied: denied)
                .frame(width: NetworkGrid.actionWidth, alignment: .trailing)
                .padding(.leading, NetworkGrid.gap)
                .padding(.trailing, WorkspaceMetrics.gutter)
        }
        .frame(height: WorkspaceMetrics.rowHeight)
        .background(selected ? palette.activeFill : (hovering ? palette.hover : .clear))
        .onHover { hovering = $0 }
    }

    private func cells(denied: Bool) -> some View {
        HStack(spacing: 0) {
            EpistemicRailView(kind: .fact, palette: palette)
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(host.host)
                        .font(.siloMono(.body))
                        .foregroundStyle(denied ? palette.ink2 : palette.ink)
                        .strikethrough(denied)
                        .truncationMode(.middle)
                    if host.firstSeen {
                        SiloBadge(text: "new host", palette: palette, tone: .attention, mono: false)
                    }
                }
                .frame(width: NetworkGrid.hostWidth, alignment: .leading)
                .padding(.leading, NetworkGrid.railGap)

                // What the computer said ran the requests. Unverified, so in italics.
                Text(host.processNote)
                    .font(.siloMono(.label).italic())
                    .foregroundStyle(palette.ink2)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, NetworkGrid.gap)

                Text(host.secretName ?? "")
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .truncationMode(.middle)
                    .frame(width: NetworkGrid.secretWidth, alignment: .leading)
                    .padding(.leading, NetworkGrid.gap)

                Text("\(host.calls)")
                    .font(.silo(.label))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .fixedSize()
                    .frame(width: NetworkGrid.callsWidth, alignment: .trailing)
                    .padding(.leading, NetworkGrid.gap)

                shareBar
                    .padding(.leading, NetworkGrid.gap)

                Text(host.bytesText)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink)
                    .frame(width: NetworkGrid.sentWidth, alignment: .trailing)

                Text(host.lastTime)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: NetworkGrid.lastWidth, alignment: .trailing)
                    .padding(.leading, NetworkGrid.gap)
            }
            .lineLimit(1)
        }
    }

    /// The bytes sent, as a bar: amber for a host seen for the first time.
    private var shareBar: some View {
        let width = share > 0 ? max(2, (NetworkGrid.barWidth * share).rounded()) : 0

        return Capsule()
            .fill(palette.line)
            .frame(width: NetworkGrid.barWidth, height: NetworkGrid.barHeight)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(host.firstSeen ? palette.amber : palette.ink2)
                    .frame(width: width)
            }
            // Sits at the middle of the lowercase letters beside it.
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
            .accessibilityHidden(true)
    }

    /// Every state of the slot is laid out at once and only one is shown, so the slot keeps
    /// its size and the row its place.
    private func action(denied: Bool) -> some View {
        let active = hovering || selected

        return ZStack(alignment: .trailing) {
            Button("Deny") {
                store.denyHost(host.host, on: computerID)
            }
            .actionButton(palette, .danger, compact: true)
            .workspaceSlot(shown: !denied && active)

            Button("Allow") {
                store.allowHostAgain(host.host, on: computerID)
            }
            .actionButton(palette, .subtle, compact: true)
            .workspaceSlot(shown: denied && active)

            Text("Denied")
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .workspaceSlot(shown: denied && !active)
        }
    }
}

private extension View {
    /// Keeps a view's room while it is not the one shown.
    func workspaceSlot(shown: Bool) -> some View {
        opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
    }
}
