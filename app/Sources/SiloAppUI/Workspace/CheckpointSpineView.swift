import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

/// A computer's checkpoints on one line, oldest at the left, the live end at the right. The open
/// receipt is an amber region on the line, edited in place:
///
/// - A click on a checkpoint `#B` opens the receipt that ends at `#B`; a Shift-click opens the
///   receipt from the last node clicked to `#B`.
/// - A drag along the line from anywhere outside the region sweeps out a new receipt, node to node.
/// - A drag on either edge of the region moves that end; past the other end, the two swap.
/// - A drag inside the region slides it whole, one checkpoint at a time, keeping its width.
/// - A drag let go of far above or below the line changes nothing, and so does one cancelled by
///   Escape or by the checkpoints changing under it.
/// - The mark below the line at the left of a fork is the checkpoint it was made from, on its
///   base computer.
/// - After a restore, checkpoints off the active lineage rise above the track, the current
///   checkpoint is ringed, and the dashed live tail runs from it.
/// - `+` saves a checkpoint; `Live` goes back to the computer live.
struct CheckpointSpineView: View {
    let store: SiloStore
    let computer: ComputerRow
    let scope: ComputerScope

    @State private var hovered: SpineTarget?
    /// The part of the open region under the pointer, when no drag is on.
    @State private var hoverGrip: SpineGrip?
    /// The node last clicked without Shift, and the scope that click opened: a Shift-click
    /// stretches from it only while that scope is still the one shown.
    @State private var anchor: SpineAnchor?
    @State private var drag: SpineDrag?
    /// True while SwiftUI holds the active drag gesture; resets to false if the gesture's view is
    /// torn down mid-drag without calling `onEnded`.
    @GestureState private var gestureActive = false
    /// Watches for Escape while a drag is on.
    @State private var escapeMonitor = SpineEscapeMonitor()
    /// The cursor this view last set, so it is put back to the arrow once and only once.
    @State private var cursor: SpineCursor?
    @State private var showsPicker = false
    @State private var showsCreate = false
    /// The last resolved checkpoint head for this computer in this history, held across the brief
    /// window where `computer.lastCheckpoint` updates ahead of the checkpoint list refresh.
    @State private var rememberedHead: RememberedSpineHead?
    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    static func ancestry(computer: ComputerRow, checkpoints: [CheckpointRow], rememberedHead: UInt64? = nil) -> SpineAncestry {
        SpineAncestry(
            checkpoints: checkpoints, head: computer.lastCheckpoint, base: computer.parentCheckpoint,
            rememberedHead: rememberedHead)
    }

    static func accessibilityValue(scope: ComputerScope, ancestry: SpineAncestry) -> String {
        switch scope {
        case .live:
            return ancestry.activeHead.map { "Live, since #\($0)" } ?? "Live"
        case .receipt(let span):
            let base = "Receipt \(span.spanText)"
            guard ancestry.hasOffBranch else { return base }
            if ancestry.isHead(span.to) { return "\(base), current" }
            if ancestry.isOffBranch(span.to) { return "\(base), earlier branch" }
            return base
        }
    }

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id)
        let history = store.projection?.history
        let remembered = rememberedHead.flatMap { $0.computer == computer.id && $0.history == history ? $0.head : nil }
        let ancestry = Self.ancestry(computer: computer, checkpoints: checkpoints, rememberedHead: remembered)
        let knownHead: RememberedSpineHead? = if !ancestry.headPending, let head = ancestry.activeHead {
            RememberedSpineHead(history: history, computer: computer.id, head: head)
        } else {
            nil
        }
        // The widest arrangement that fits: the readout goes first when room is short, then the
        // picker; whatever is left is clipped to the spine's own frame, never drawn over the bar.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                track(checkpoints, ancestry: ancestry, minWidth: 96)
                pickerButton(checkpoints)
                SpineReadout(
                    hovered: hovered, preview: drag.flatMap { $0.isHeld ? $0.preview : nil }, scope: scope,
                    ancestry: ancestry, computer: computer, store: store)
                    // Its ideal width is fixed, so what it says on hover never changes which
                    // arrangement fits.
                    .frame(minWidth: 140, idealWidth: 140, maxWidth: 220, alignment: .leading)
                Spacer(minLength: 0)
                createButton
                liveButton
            }
            HStack(spacing: 4) {
                track(checkpoints, ancestry: ancestry, minWidth: 72)
                pickerButton(checkpoints)
                Spacer(minLength: 0)
                createButton
                liveButton
            }
            HStack(spacing: 4) {
                track(checkpoints, ancestry: ancestry, minWidth: 40)
                createButton
                liveButton
            }
        }
        .clipped()
        // On the container, so `+N` opens the picker in every arrangement.
        .popover(isPresented: $showsPicker, arrowEdge: .bottom) {
            SpinePicker(store: store, computer: computer, checkpoints: checkpoints, ancestry: ancestry) { showsPicker = false }
        }
        .onChange(of: knownHead, initial: true) { _, next in
            if let next { rememberedHead = next }
        }
        .onChange(of: computer.id) { _, id in
            if rememberedHead?.computer != id { rememberedHead = knownHead }
        }
        .onChange(of: history) { _, next in
            if rememberedHead?.history != next { rememberedHead = knownHead }
        }
        .onChange(of: scope) {
            if anchor?.scope != scope { anchor = nil }
        }
        .onDisappear {
            drag = nil
            escapeMonitor.stop()
            hoverGrip = nil
            pointCursor(nil)
        }
    }

    private func track(_ checkpoints: [CheckpointRow], ancestry: SpineAncestry, minWidth: CGFloat) -> some View {
        GeometryReader { geometry in
            let layout = SpineLayout(width: geometry.size.width, count: checkpoints.count, origin: computer.parentCheckpoint)
            ZStack(alignment: .leading) {
                canvas(checkpoints: checkpoints, ancestry: ancestry, layout: layout)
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

    // MARK: Drawing and pointing

    private func canvas(checkpoints: [CheckpointRow], ancestry: SpineAncestry, layout: SpineLayout) -> some View {
        let line = SpineLine(layout: layout, checkpoints: checkpoints, base: computer.parentCheckpoint, ancestry: ancestry)
        // The open receipt's region, when its end is on the line: only then can it be grabbed.
        let open = line.region(of: scope).flatMap { line.isShown($0.end) ? $0 : nil }
        let held = drag.flatMap { $0.isHeld ? $0 : nil }
        let shown = SpineDrag.shown(held, scope: scope)
        let picture = SpinePicture(
            line: line, shown: shown, hovered: drag == nil ? hovered : nil,
            grip: held?.grip ?? (drag == nil ? hoverGrip : nil), isHeld: held != nil,
            isRunning: computer.state == .running, palette: palette, pixel: 1 / max(displayScale, 1))
        return Canvas { context, size in
            picture.draw(in: &context, size: size)
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hovered = layout.target(at: point.x, checkpoints: checkpoints)
                // A drag sets its own cursor until it ends.
                guard drag == nil else { return }
                let grip = line.grip(at: point.x, in: open)
                if hoverGrip != grip { hoverGrip = grip }
                pointCursor(grip.map(SpineCursor.init(hovering:)))
            case .ended:
                hovered = nil
                hoverGrip = nil
                if drag == nil { pointCursor(nil) }
            }
        }
        .onTapGesture { point in
            guard let target = layout.target(at: point.x, checkpoints: checkpoints) else { return }
            activate(target, extending: NSEvent.modifierFlags.contains(.shift), checkpoints: checkpoints)
        }
        .gesture(
            DragGesture(minimumDistance: 4)
                .updating($gestureActive) { _, active, _ in active = true }
                .onChanged { value in
                    // A cancelled drag stays cancelled until the pointer is let go of.
                    if drag?.isCancelled == true { return }
                    guard var next = drag ?? SpineDrag.begin(at: value.startLocation.x, on: line, open: open, scope: scope)
                    else { return }
                    if drag == nil { escapeMonitor.start { cancelDrag() } }
                    // Far above or below the line, the drag is let go of; back near it, it goes on.
                    next.isOutside = abs(value.translation.height) > SpineLayout.dragBand
                    if !next.isOutside, let position = line.nearest(value.location.x) {
                        next.move(to: position, on: line, scope: scope)
                    } else {
                        next.follow(line)
                    }
                    if next != drag { drag = next }
                    pointCursor(next.isHeld ? next.cursor : nil)
                }
                .onEnded { value in
                    let held = drag
                    drag = nil
                    escapeMonitor.stop()
                    var opened = scope
                    if let span = held?.opening(on: line, offBy: value.translation.height, scope: scope) {
                        store.openReceipt(computer: computer.id, span: span)
                        opened = .receipt(span)
                    }
                    // The pointer may have stopped over an edge or inside the new region.
                    let inside = value.location.y >= 0 && value.location.y <= WorkspaceMetrics.barHeight
                        && value.location.x >= 0 && value.location.x <= layout.width
                    let region = line.region(of: opened).flatMap { line.isShown($0.end) ? $0 : nil }
                    hoverGrip = inside ? line.grip(at: value.location.x, in: region) : nil
                    pointCursor(hoverGrip.map(SpineCursor.init(hovering:)))
                }
        )
        // Checkpoints taken, gone or shown differently mid-drag: its positions now name other
        // checkpoints, so it opens nothing.
        .onChange(of: line.signature) { _, signature in
            if let held = drag, held.takenOn != signature, !held.isCancelled { cancelDrag() }
        }
        .onChange(of: gestureActive) { _, active in
            // If the canvas is torn down mid-drag (for example by ViewThatFits switching layout),
            // `onEnded` never runs: clear the stale drag and stop the Escape monitor here.
            if !active, drag != nil {
                drag = nil
                escapeMonitor.stop()
                pointCursor(nil)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Checkpoints")
        .accessibilityValue(Self.accessibilityValue(scope: scope, ancestry: ancestry))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1, checkpoints: checkpoints)
            case .decrement: step(-1, checkpoints: checkpoints)
            @unknown default: break
            }
        }
    }

    /// Lets go of the drag under way: the line shows the receipt open again, and letting go of
    /// the pointer opens nothing. False when no drag was left to cancel.
    @discardableResult
    private func cancelDrag() -> Bool {
        guard let held = drag, !held.isCancelled else { return false }
        drag?.cancel()
        pointCursor(nil)
        return true
    }

    /// Shows `next` over the line, or the arrow for none. `set` replaces the cursor instead of
    /// stacking it, so no path can leave one behind; it is set again on each move because AppKit
    /// may put the arrow back as the pointer crosses other views.
    private func pointCursor(_ next: SpineCursor?) {
        if let next {
            next.nsCursor.set()
        } else if cursor != nil {
            NSCursor.arrow.set()
        }
        if cursor != next { cursor = next }
    }

    // MARK: Controls

    private var createButton: some View {
        let pending = store.underWay(.computer(computer.id), kind: .createCheckpoint) != nil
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
        .help(UserAction.Kind.createCheckpoint.title)
        .accessibilityLabel(UserAction.Kind.createCheckpoint.title)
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
}

// MARK: - Model

private struct RememberedSpineHead: Equatable {
    let history: String?
    let computer: UInt64
    let head: UInt64
}

enum SpineTarget: Hashable, Sendable {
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

/// The part of a region a pointer can take hold of.
enum SpineGrip: Equatable {
    case start, end, body
}

enum SpineCursor: Equatable {
    case resize, openHand, closedHand

    init(hovering grip: SpineGrip) {
        self = grip == .body ? .openHand : .resize
    }

    @MainActor var nsCursor: NSCursor {
        switch self {
        case .resize: .columnResize
        case .openHand: .openHand
        case .closedHand: .closedHand
        }
    }
}

/// Calls its handler on Escape from `start` to `stop`: the line takes no focus, so it cannot
/// hear the key itself while a drag is on. The key goes no further only when the handler used
/// it, so a monitor left behind by a gesture that never ended does not take Escape from the
/// window.
@MainActor
final class SpineEscapeMonitor {
    nonisolated(unsafe) private var monitor: Any?

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    func start(_ onEscape: @escaping @MainActor () -> Bool) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard SpineDrag.cancels(keyCode: event.keyCode) else { return event }
            // A local monitor runs on the main thread, where AppKit delivers events.
            let used = MainActor.assumeIsolated { onEscape() }
            return used ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// A stretch of the line between two positions of `SpineLine`, the older first. `start == end`
/// is one checkpoint: the receipt that ends at it.
struct SpineRegion: Equatable {
    var start: Int
    var end: Int
}

/// A drag on the line, and the receipt letting go of it would open.
///
/// Its positions name checkpoints only on the line it was taken on, which `takenOn` records: once
/// the checkpoints, the base or the nodes shown change, the same position names another
/// checkpoint, so the drag is cancelled and letting go opens nothing. Escape cancels it too.
struct SpineDrag: Equatable {
    enum Kind: Equatable {
        /// A new region from `fixed` to the pointer.
        case sweep(fixed: Int)
        /// An edge of the open region moved, the other end staying at `fixed`. `original` is the
        /// region as the drag took hold of it, and `held` the edge it took.
        case trim(fixed: Int, original: SpineRegion, held: SpineGrip)
        /// The open region moved whole, from where the pointer first held it.
        case slide(original: SpineRegion, from: Int)
    }

    let kind: Kind
    /// The line the drag was taken on.
    let takenOn: SpineLine.Signature
    var region: SpineRegion
    /// The edge the pointer moves, or the body for a slide.
    var grip: SpineGrip
    var preview: ReceiptSpan?
    var isOutside = false
    /// Escape was pressed or the line changed: the rest of the gesture shows and opens nothing.
    private(set) var isCancelled = false

    /// Whether the line shows what letting go would open: the drag is near the line and not
    /// cancelled.
    var isHeld: Bool { !isOutside && !isCancelled }

    /// Escape, by its key code.
    static func cancels(keyCode: UInt16) -> Bool { keyCode == 53 }

    mutating func cancel() {
        isCancelled = true
        preview = nil
    }

    /// Cancels the drag when `line` is not the line it was taken on.
    mutating func follow(_ line: SpineLine) {
        if line.signature != takenOn { cancel() }
    }

    /// The receipt letting go opens, `offBy` above or below the line, while `line` is drawn and
    /// `scope` shown: nil when the drag was cancelled, the line changed, it ends far from the
    /// line, or it would open the receipt already open.
    func opening(on line: SpineLine, offBy: CGFloat, scope: ComputerScope) -> ReceiptSpan? {
        guard !isCancelled, line.signature == takenOn, abs(offBy) <= SpineLayout.dragBand,
              let span = preview, scope != .receipt(span)
        else { return nil }
        return span
    }

    var cursor: SpineCursor? {
        switch kind {
        case .sweep: nil
        case .trim: .resize
        case .slide: .closedHand
        }
    }

    /// What the line shows while `held` is on it: what letting go would open. A drag taken off
    /// the line, or one that would open nothing yet, as on the base mark of a fork before it
    /// reaches a checkpoint, shows the receipt as it is, never the computer live.
    static func shown(_ held: SpineDrag?, scope: ComputerScope) -> ComputerScope {
        held.flatMap { $0.preview.map(ComputerScope.receipt) } ?? scope
    }

    /// What a drag starting at `x` does: an edge of the open region trims it, its body slides it,
    /// anywhere else sweeps out a new one.
    static func begin(at x: CGFloat, on line: SpineLine, open: SpineRegion?, scope: ComputerScope) -> SpineDrag? {
        if let open, let grip = line.grip(at: x, in: open) {
            switch grip {
            case .start:
                return SpineDrag(kind: .trim(fixed: open.end, original: open, held: .start), takenOn: line.signature, region: open, grip: .start, preview: line.span(of: open, scope: scope))
            case .end:
                // A start before the first checkpoint of a computer that is not a fork is where
                // the computer began, which no receipt between two checkpoints can start from: the
                // end moves from the first checkpoint instead.
                let fixed = open.start == SpineLine.elsewhere ? open.start : max(open.start, line.lowest)
                return SpineDrag(kind: .trim(fixed: fixed, original: open, held: .end), takenOn: line.signature, region: open, grip: .end, preview: line.span(of: open, scope: scope))
            case .body:
                guard let from = line.nearest(x) else { return nil }
                return SpineDrag(
                    kind: .slide(original: open, from: from), takenOn: line.signature, region: open, grip: .body,
                    preview: line.span(of: open, scope: scope))
            }
        }
        guard !line.checkpoints.isEmpty, let from = line.nearest(x) else { return nil }
        let region = SpineRegion(start: from, end: from)
        return SpineDrag(
            kind: .sweep(fixed: from), takenOn: line.signature, region: region, grip: .end, preview: line.span(of: region, scope: scope))
    }

    mutating func move(to position: Int, on line: SpineLine, scope: ComputerScope) {
        follow(line)
        guard !isCancelled else { return }
        switch kind {
        case .sweep(let fixed):
            region = SpineRegion(start: min(fixed, position), end: max(fixed, position))
            grip = position < fixed ? .start : .end
        case .trim(let fixed, let original, let held):
            // An edge brought onto the other end stays one node short of it: the region would
            // otherwise become the receipt ending there, whose start is not the fixed end.
            guard let moved = Self.trimmed(fixed: fixed, original: original, held: held, position: position, movingStart: grip == .start, on: line) else { return }
            region = moved.region
            grip = moved.grip
        case .slide(let original, let from):
            guard let a = line.slot(of: from), let b = line.slot(of: position) else { return }
            let width = original.end - original.start
            // It stops at either end of the line rather than shrink.
            let lowest = min(line.lowest, original.start)
            let start = max(lowest, min(original.start + b - a, line.last - width))
            region = SpineRegion(start: start, end: start + width)
        }
        preview = line.span(of: region, scope: scope)
    }

    /// Where a trimmed edge lands when it is let go at `position`, the other end staying at
    /// `fixed`. Past the other end the two swap; on it, the edge stops one node short, on the
    /// side it came from, or on the other side when that one has no node. Nil when neither side
    /// has one. The edge `held` of `original` can sit on `fixed` itself, when the end of the
    /// receipt ending at a computer's first checkpoint is held: brought back there, it keeps the
    /// region as it was, so that drag changes nothing.
    static func trimmed(
        fixed: Int, original: SpineRegion, held: SpineGrip, position: Int, movingStart: Bool, on line: SpineLine
    ) -> (region: SpineRegion, grip: SpineGrip)? {
        var position = position
        if position == fixed, (held == .start ? original.start : original.end) == fixed {
            return (original, held)
        }
        if position == fixed {
            let before = fixed - 1 >= line.lowest ? fixed - 1 : nil
            let after = fixed + 1 <= line.last ? fixed + 1 : nil
            guard let next = movingStart ? (before ?? after) : (after ?? before) else { return nil }
            position = next
        }
        return (SpineRegion(start: min(fixed, position), end: max(fixed, position)), position < fixed ? .start : .end)
    }
}

/// Where each node sits. Nodes keep at least `minSpacing` apart: when they do not all fit, the
/// oldest are left to the picker and a `+N` button takes a slot of its own at the left.
struct SpineLayout {
    static let padding: CGFloat = 8
    static let maxSpacing: CGFloat = 32
    static let minSpacing: CGFloat = 14
    static let originSpacing: CGFloat = 24
    /// The track that runs on past the last checkpoint toward the live end, with room for the
    /// region's right edge.
    static let tail: CGFloat = 18
    /// How far above or below the line a drag may end and still open a receipt.
    static let dragBand: CGFloat = 56
    /// How far the region reaches past the nodes at its ends, and half its height.
    static let bandInset: CGFloat = 6
    static let bandHalfHeight: CGFloat = 9
    /// How far from an edge of the region the pointer takes hold of it.
    static let edgeReach: CGFloat = 6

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

/// Which checkpoints on the spine lead to where the computer is now, and which belong to earlier
/// branches left behind by a restore.
struct SpineAncestry: Equatable {
    /// Where Live is running from: `computer.lastCheckpoint` when known, or the newest checkpoint
    /// in `checkpoints` when `lastCheckpoint` is nil.
    let activeHead: UInt64?
    /// Position of `activeHead` on the spine when present: `-1` when a fork was restored to its
    /// base checkpoint, `0..<checkpoints.count` when `activeHead` is in `checkpoints`, or `nil`
    /// when there is no head or `activeHead` has not arrived in `checkpoints` yet.
    let headPosition: Int?
    /// Position where the active track ends and the dashed live tail begins: equals `headPosition`
    /// normally, or the remembered previous head while a newly created `activeHead` has not yet
    /// arrived in `checkpoints` (so abandoned branches do not briefly drop onto the active track).
    let trackHeadPosition: Int?
    /// Checkpoints on the active lineage, walked back from the track head through `parent` links.
    let onActiveLine: Set<UInt64>
    /// True when at least one checkpoint in `checkpoints` sits off the active lineage.
    let hasOffBranch: Bool
    /// True when `activeHead` is a non-nil checkpoint not yet present in `checkpoints` (and not
    /// `base`).
    let headPending: Bool

    init(checkpoints: [CheckpointRow], head: UInt64?, base: UInt64?, rememberedHead: UInt64? = nil) {
        var indexById: [UInt64: Int] = [:]
        var parents: [UInt64: UInt64] = [:]
        indexById.reserveCapacity(checkpoints.count)
        parents.reserveCapacity(checkpoints.count)
        for (index, row) in checkpoints.enumerated() where indexById[row.id] == nil {
            indexById[row.id] = index
            if let parent = row.parent { parents[row.id] = parent }
        }

        let resolvedHead: UInt64?
        let position: Int?
        let trackPosition: Int?
        let walkStart: UInt64?
        let pending: Bool

        if let head, let index = indexById[head] {
            resolvedHead = head
            position = index
            trackPosition = index
            walkStart = head
            pending = false
        } else if let head, let base, head == base {
            // A fork restored to the base checkpoint it was made from: none of the fork's own
            // checkpoints are on the active line.
            resolvedHead = head
            position = -1
            trackPosition = -1
            walkStart = nil
            pending = false
        } else if let head {
            // `lastCheckpoint` updated before the checkpoint list caught up: keep reporting the
            // real head in the readout, and hold the active lineage and live tail on the last
            // known head (matching `OverviewTimelineView`) so abandoned branches do not briefly
            // flatten onto the active track.
            resolvedHead = head
            position = nil
            pending = true
            if let rememberedHead, let rememberedIndex = indexById[rememberedHead] {
                trackPosition = rememberedIndex
                walkStart = rememberedHead
            } else if let rememberedHead, let base, rememberedHead == base {
                trackPosition = -1
                walkStart = nil
            } else if let newest = checkpoints.last {
                trackPosition = checkpoints.count - 1
                walkStart = newest.id
            } else {
                trackPosition = nil
                walkStart = nil
            }
        } else if let newest = checkpoints.last {
            resolvedHead = newest.id
            position = checkpoints.count - 1
            trackPosition = checkpoints.count - 1
            walkStart = newest.id
            pending = false
        } else {
            resolvedHead = nil
            position = nil
            trackPosition = nil
            walkStart = nil
            pending = false
        }

        var onLine = Set<UInt64>()
        var walk = walkStart
        while let id = walk, indexById[id] != nil, onLine.insert(id).inserted {
            walk = parents[id]
        }

        self.activeHead = resolvedHead
        self.headPosition = position
        self.trackHeadPosition = trackPosition
        self.onActiveLine = onLine
        self.hasOffBranch = checkpoints.contains { !onLine.contains($0.id) }
        self.headPending = pending
    }

    func isOnActiveLine(_ id: UInt64) -> Bool {
        onActiveLine.contains(id)
    }

    func isOffBranch(_ id: UInt64) -> Bool {
        !onActiveLine.contains(id)
    }

    func isHead(_ id: UInt64) -> Bool {
        activeHead == id
    }
}

/// A branch line drawn above the active track into a shown off-branch checkpoint.
struct SpineOffBranchConnector: Equatable {
    enum Source: Equatable {
        /// Another shown checkpoint on the spine (`index >= 0`).
        case checkpoint(Int, onActiveLine: Bool)
        /// The fork's origin entry onto the active track (`originX != nil`).
        case origin
        /// Left edge of the visible track (parent hidden behind `+N`).
        case leftEdge
    }

    let target: Int
    let source: Source
    /// Range of intervening shown off-branch checkpoint indices sitting horizontally between
    /// `source` and `target`, or `nil` when the path is clear.
    let blockedRange: ClosedRange<Int>?

    var hopsOverOffBranch: Bool { blockedRange != nil }
}

/// Exact drawing primitives for an off-branch connector, shared between `SpinePicture` and tests.
enum SpineConnectorSegment: Equatable {
    case line(from: CGPoint, to: CGPoint)
    case cubic(from: CGPoint, control1: CGPoint, control2: CGPoint, to: CGPoint)

    func add(to path: inout Path) {
        switch self {
        case .line(let from, let to):
            path.move(to: from)
            path.addLine(to: to)
        case .cubic(let from, let c1, let c2, let to):
            path.move(to: from)
            path.addCurve(to: to, control1: c1, control2: c2)
        }
    }
}

/// The line's nodes in time order, as positions: the base checkpoint of a fork at `-1`, then the
/// computer's checkpoints at `0, 1, …`. Without a base, `-1` is where the computer began, the
/// start of the receipt ending at its first checkpoint. A position the line does not show sits at
/// its left end.
struct SpineLine {
    let layout: SpineLayout
    let checkpoints: [CheckpointRow]
    let base: UInt64?
    let ancestry: SpineAncestry

    init(layout: SpineLayout, checkpoints: [CheckpointRow], base: UInt64?, ancestry: SpineAncestry? = nil) {
        self.layout = layout
        self.checkpoints = checkpoints
        self.base = base
        self.ancestry = ancestry ?? SpineAncestry(checkpoints: checkpoints, head: nil, base: base)
    }

    /// A receipt's start that is on neither this computer nor its base checkpoint.
    static let elsewhere = -2
    /// Extra headroom above the standard receipt band when the region includes a shown off-branch
    /// checkpoint raised above the active track.
    static let offBranchBandTop: CGFloat = 4
    /// How far above the track off-branch checkpoints sit after a restore.
    static let abandonedRise: CGFloat = 7
    /// How far above the off-branch row a hopping connector clears intervening off-branch nodes.
    static let hopClearance: CGFloat = 6
    /// Horizontal margin kept clear of an intervening off-branch checkpoint's center before a hop
    /// finishes rising or starts descending (equals the largest checkpoint dot radius).
    static let hopNodeMargin: CGFloat = 4

    /// What positions on the line stand for: the checkpoints in order, the base, and the nodes
    /// shown. Two lines with the same signature give each position the same checkpoint and
    /// the same place among those shown.
    struct Signature: Equatable {
        let checkpoints: [UInt64]
        let base: UInt64?
        let firstShown: Int
        let showsOrigin: Bool
    }

    var signature: Signature {
        Signature(checkpoints: checkpoints.map(\.id), base: base, firstShown: layout.firstShown, showsOrigin: layout.originX != nil)
    }

    /// The oldest position a receipt between two checkpoints can start from.
    var lowest: Int { base == nil ? 0 : -1 }
    var last: Int { checkpoints.count - 1 }

    /// The positions the line shows, left to right.
    var shown: [Int] {
        (layout.originX == nil ? [] : [-1]) + Array(min(layout.firstShown, checkpoints.count)..<checkpoints.count)
    }

    func isShown(_ position: Int) -> Bool {
        position == -1 ? layout.originX != nil : position >= layout.firstShown && position <= last
    }

    var leftEdgeX: CGFloat { layout.hiddenCount > 0 ? layout.startX - 2 : SpineLayout.padding }

    func x(_ position: Int) -> CGFloat {
        if position == -1, let originX = layout.originX { return originX }
        return isShown(position) ? layout.x(position) : leftEdgeX
    }

    func id(_ position: Int) -> UInt64? {
        if position == -1 { return base }
        return checkpoints.indices.contains(position) ? checkpoints[position].id : nil
    }

    func position(of id: UInt64) -> Int? {
        if let index = checkpoints.firstIndex(where: { $0.id == id }) { return index }
        return id == base ? -1 : nil
    }

    /// The shown position nearest `x`, however far: a drag snaps to a node.
    func nearest(_ x: CGFloat) -> Int? {
        shown.min { abs(self.x($0) - x) < abs(self.x($1) - x) }
    }

    /// The place of `position` among the shown ones: a slide counts nodes passed.
    func slot(of position: Int) -> Int? {
        shown.firstIndex(of: position)
    }

    /// Where `scope`'s receipt sits on the line. A receipt ending at `#B` is cut, by the app
    /// (`ReceiptCut`) and by the engine's export alike, from the checkpoint taken just before
    /// `#B` in the record, or from where the computer began (`-1`) for its first: not from
    /// `#B`'s parent, which after a restore is the checkpoint restored. A receipt between two
    /// checkpoints runs from the first to the second.
    func region(of scope: ComputerScope) -> SpineRegion? {
        guard case .receipt(let span) = scope, let end = position(of: span.to), end >= 0 else { return nil }
        guard let from = span.from else { return SpineRegion(start: max(end - 1, -1), end: end) }
        return SpineRegion(start: position(of: from) ?? Self.elsewhere, end: end)
    }

    /// The receipt `region` stands for. The open one when it has not moved, so a drag that ends
    /// where it began changes nothing.
    func span(of region: SpineRegion, scope: ComputerScope) -> ReceiptSpan? {
        if case .receipt(let open) = scope, self.region(of: scope) == region { return open }
        guard region.end >= 0, let to = id(region.end) else { return nil }
        if region.start >= region.end { return ReceiptSpan(endingAt: to) }
        if region.start == Self.elsewhere {
            // The start the line cannot place is the open receipt's `from`.
            guard case .receipt(let open) = scope, let from = open.from else { return nil }
            return ReceiptSpan(from: from, to: to)
        }
        guard let from = id(region.start) else { return nil }
        return ReceiptSpan(from: from, to: to)
    }

    func regionIncludesOffBranch(_ region: SpineRegion) -> Bool {
        guard ancestry.hasOffBranch else { return false }
        let low = max(region.start, layout.firstShown)
        let high = min(region.end, checkpoints.count - 1)
        guard low <= high else { return false }
        for index in low...high where ancestry.isOffBranch(checkpoints[index].id) {
            return true
        }
        return false
    }

    /// Branch connectors for every shown off-branch checkpoint, noting when intervening off-branch
    /// nodes require hopping over the off-branch row instead of running straight through them.
    func offBranchConnectors() -> [SpineOffBranchConnector] {
        guard ancestry.hasOffBranch else { return [] }
        func blocked(in range: Range<Int>) -> ClosedRange<Int>? {
            var first: Int?
            var last: Int?
            for i in range where ancestry.isOffBranch(checkpoints[i].id) {
                if first == nil { first = i }
                last = i
            }
            guard let first, let last else { return nil }
            return first...last
        }

        var result: [SpineOffBranchConnector] = []
        for index in shown where index >= 0 {
            let row = checkpoints[index]
            guard ancestry.isOffBranch(row.id) else { continue }

            if let parent = row.parent, let parentPos = position(of: parent), parentPos >= 0, parentPos < index {
                if isShown(parentPos) {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .checkpoint(parentPos, onActiveLine: ancestry.isOnActiveLine(checkpoints[parentPos].id)),
                        blockedRange: blocked(in: (parentPos + 1)..<index)))
                } else {
                    result.append(SpineOffBranchConnector(
                        target: index,
                        source: .leftEdge,
                        blockedRange: blocked(in: layout.firstShown..<index)))
                }
            } else if let parent = row.parent, parent == base {
                result.append(SpineOffBranchConnector(
                    target: index,
                    source: layout.originX != nil ? .origin : .leftEdge,
                    blockedRange: blocked(in: layout.firstShown..<index)))
            }
        }
        return result
    }

    /// Exact curve and line segments for `connector`, ensuring any hop finishes rising before the
    /// first intervening off-branch checkpoint's left edge and starts descending after the last
    /// intervening off-branch checkpoint's right edge.
    func connectorSegments(for connector: SpineOffBranchConnector, centerY: CGFloat) -> [SpineConnectorSegment] {
        let offBranchY = centerY - Self.abandonedRise
        let archY = offBranchY - Self.hopClearance
        let firstX = layout.originX.map { $0 + 10 } ?? (checkpoints.isEmpty ? layout.startX : layout.x(layout.firstShown))
        let to = CGPoint(x: layout.x(connector.target), y: offBranchY)

        switch connector.source {
        case .checkpoint(let parentPos, let onActiveLine):
            let fromX = layout.x(parentPos)
            let fromY = onActiveLine ? centerY : offBranchY
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - fromX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: fromX, y: fromY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else if onActiveLine {
                let run = min(to.x - fromX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: fromX, y: centerY), to: to, run: run)
            } else {
                return [.line(from: CGPoint(x: fromX, y: offBranchY), to: to)]
            }
        case .origin:
            let startX = min(firstX, to.x)
            if let blocked = connector.blockedRange {
                let riseRun = min(max(0, layout.x(blocked.lowerBound) - startX - Self.hopNodeMargin), min(layout.spacing, 14))
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.hopSegments(
                    from: CGPoint(x: startX, y: centerY), to: to, archY: archY,
                    riseRun: riseRun, dropRun: dropRun)
            } else {
                let run = min(to.x - startX, min(layout.spacing, 18))
                return Self.riseSegments(from: CGPoint(x: startX, y: centerY), to: to, run: run)
            }
        case .leftEdge:
            if let blocked = connector.blockedRange {
                let dropRun = min(max(0, to.x - layout.x(blocked.upperBound) - Self.hopNodeMargin), min(layout.spacing, 14))
                return Self.descendSegments(fromX: leftEdgeX, archY: archY, to: to, dropRun: dropRun)
            } else {
                return [.line(from: CGPoint(x: leftEdgeX, y: offBranchY), to: to)]
            }
        }
    }

    private static func riseSegments(from: CGPoint, to: CGPoint, run: CGFloat) -> [SpineConnectorSegment] {
        guard run > 0 else { return [.line(from: from, to: to)] }
        let bendEnd = CGPoint(x: from.x + run, y: to.y)
        var segments: [SpineConnectorSegment] = [
            .cubic(
                from: from,
                control1: CGPoint(x: from.x + run / 2, y: from.y),
                control2: CGPoint(x: from.x + run / 2, y: to.y),
                to: bendEnd),
        ]
        if bendEnd.x < to.x { segments.append(.line(from: bendEnd, to: to)) }
        return segments
    }

    private static func hopSegments(
        from: CGPoint, to: CGPoint, archY: CGFloat, riseRun: CGFloat, dropRun: CGFloat
    ) -> [SpineConnectorSegment] {
        let span = max(0, to.x - from.x)
        var rRun = min(max(0, riseRun), span)
        var dRun = min(max(0, dropRun), span)
        if rRun + dRun > span {
            let scale = span / (rRun + dRun)
            rRun *= scale
            dRun *= scale
        }
        var segments: [SpineConnectorSegment] = []
        let riseEnd = CGPoint(x: from.x + rRun, y: archY)
        if rRun > 0 {
            segments.append(.cubic(
                from: from,
                control1: CGPoint(x: from.x + rRun / 2, y: from.y),
                control2: CGPoint(x: from.x + rRun / 2, y: archY),
                to: riseEnd))
        } else {
            segments.append(.line(from: from, to: riseEnd))
        }
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        if riseEnd.x < dropStart.x {
            segments.append(.line(from: riseEnd, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    private static func descendSegments(fromX: CGFloat, archY: CGFloat, to: CGPoint, dropRun: CGFloat) -> [SpineConnectorSegment] {
        let dRun = min(max(0, dropRun), max(0, to.x - fromX))
        let start = CGPoint(x: fromX, y: archY)
        let dropStart = CGPoint(x: to.x - dRun, y: archY)
        var segments: [SpineConnectorSegment] = []
        if start.x < dropStart.x {
            segments.append(.line(from: start, to: dropStart))
        }
        if dRun > 0 {
            segments.append(.cubic(
                from: dropStart,
                control1: CGPoint(x: dropStart.x + dRun / 2, y: archY),
                control2: CGPoint(x: dropStart.x + dRun / 2, y: to.y),
                to: to))
        } else {
            segments.append(.line(from: dropStart, to: to))
        }
        return segments
    }

    func band(_ region: SpineRegion, centerY: CGFloat) -> CGRect {
        let left = x(region.start) - SpineLayout.bandInset
        let right = x(region.end) + SpineLayout.bandInset
        let extraTop: CGFloat = regionIncludesOffBranch(region) ? Self.offBranchBandTop : 0
        return CGRect(
            x: left,
            y: centerY - SpineLayout.bandHalfHeight - extraTop,
            width: max(0, right - left),
            height: 2 * SpineLayout.bandHalfHeight + extraTop)
    }

    /// The part of `region` at `x`: its edges first, so the nodes at its ends trim it, then its
    /// body. A start the line cannot place has no edge to hold and does not slide.
    func grip(at x: CGFloat, in region: SpineRegion?) -> SpineGrip? {
        guard let region, isShown(region.end) else { return nil }
        let left = self.x(region.start) - SpineLayout.bandInset
        let right = self.x(region.end) + SpineLayout.bandInset
        let placed = region.start != Self.elsewhere
        let toRight = abs(x - right)
        let toLeft = abs(x - left)
        if toRight <= SpineLayout.edgeReach, !placed || toRight <= toLeft { return .end }
        if placed, toLeft <= SpineLayout.edgeReach { return .start }
        if placed, x > left, x < right { return .body }
        return nil
    }
}

/// The colors of the receipt's region on the spine: washes laid one over the other, bottom
/// first, and the edge drawn round them. Under Increase Contrast the wash is deeper and the edge
/// is the amber made for text, so the edge stands out from the wash at 3.5:1 or more in both
/// schemes, also while the region is held; the plain amber reaches only 2.9:1 on the light wash.
struct SpineRegionColors {
    let fills: [Swatch]
    let edge: Swatch
    let edgeWidth: CGFloat

    /// `body`: the pointer is on the region or holds it; `isHeld`: it is being dragged.
    init(palette: Palette, body: Bool, isHeld: Bool) {
        let amber = palette.swatch(.amber)
        var fills = [palette.swatch(.amberWash)]
        if palette.highContrast { fills.append(amber.opacity(0.14)) }
        if body { fills.append(amber.opacity(isHeld ? 0.16 : 0.09)) }
        self.fills = fills
        edge = palette.highContrast ? palette.swatch(.amberText) : amber.opacity(0.5)
        edgeWidth = palette.highContrast ? 1.5 : 1
    }
}

/// Draws the spine: a calm active track up to the computer's current checkpoint with a dashed live
/// tail beyond it, off-branch checkpoints raised above the track after a restore, the receipt as
/// an amber region with an edge to hold at each end, one mark per checkpoint shaped by how it was
/// taken, and for a fork the base computer's line below with its checkpoint.
private struct SpinePicture {
    let line: SpineLine
    /// The receipt to show: the open one, or what a drag would open.
    let shown: ComputerScope
    let hovered: SpineTarget?
    let grip: SpineGrip?
    let isHeld: Bool
    let isRunning: Bool
    let palette: Palette
    let pixel: CGFloat

    /// How far below the track the base computer's line runs.
    private static let originDrop: CGFloat = 7

    private var layout: SpineLayout { line.layout }
    private var ancestry: SpineAncestry { line.ancestry }

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let midY = (size.height / 2).rounded(.down)
        let centerY = midY + pixel / 2
        let offBranchY = centerY - SpineLine.abandonedRise
        let checkpoints = line.checkpoints
        let firstX = layout.originX.map { $0 + 10 } ?? (checkpoints.isEmpty ? layout.startX : layout.x(layout.firstShown))
        let endX = size.width - SpineLayout.padding

        drawTrack(firstX: firstX, endX: endX, midY: midY, centerY: centerY, in: &context)
        if ancestry.hasOffBranch {
            drawOffBranchConnectors(centerY: centerY, in: &context)
        }

        let region = line.region(of: shown).flatMap { line.isShown($0.end) ? $0 : nil }
        let regionBand = region.map { line.band($0, centerY: centerY) }
        if let region, let regionBand { drawRegion(region, rect: regionBand, in: &context) }

        if let originX = layout.originX {
            drawOrigin(
                in: &context, x: originX, centerY: centerY, isStart: region?.start == -1,
                isHead: ancestry.hasOffBranch && ancestry.headPosition == -1)
        }
        for index in line.shown where index >= 0 {
            drawCheckpoint(
                checkpoints[index], at: index, x: layout.x(index), region: region,
                centerY: centerY, offBranchY: offBranchY, in: &context)
        }

        if let region, let regionBand { drawPlayhead(x: line.x(region.end), band: regionBand, in: &context) }
    }

    /// The active track up to the computer's current checkpoint, then dashed on to the live end.
    private func drawTrack(firstX: CGFloat, endX: CGFloat, midY: CGFloat, centerY: CGFloat, in context: inout GraphicsContext) {
        let tailColor = isRunning ? palette.ink3 : palette.line
        let solidEndX: CGFloat?
        let tailStartX: CGFloat
        let hasActiveHead: Bool

        if let trackHead = ancestry.trackHeadPosition {
            if trackHead == -1 {
                solidEndX = nil
                tailStartX = layout.originX != nil ? firstX : line.leftEdgeX
                hasActiveHead = true
            } else if line.isShown(trackHead) {
                let headX = layout.x(trackHead)
                solidEndX = headX
                tailStartX = headX
                hasActiveHead = true
            } else {
                // Active track head is earlier than the first shown checkpoint (hidden behind `+N`).
                solidEndX = nil
                tailStartX = line.leftEdgeX
                hasActiveHead = true
            }
        } else {
            solidEndX = nil
            tailStartX = firstX
            hasActiveHead = false
        }

        if let solidEndX, solidEndX > firstX {
            context.fill(
                Path(CGRect(x: firstX, y: midY, width: solidEndX - firstX, height: pixel)),
                with: .color(palette.lineStrong))
        }
        var tail = Path()
        tail.move(to: CGPoint(x: tailStartX, y: centerY))
        tail.addLine(to: CGPoint(x: endX, y: centerY))
        context.stroke(
            tail,
            with: .color(hasActiveHead ? tailColor : palette.line),
            style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
    }

    /// Quiet branch lines linking off-branch checkpoints back to their parent.
    private func drawOffBranchConnectors(centerY: CGFloat, in context: inout GraphicsContext) {
        var paths = Path()
        for connector in line.offBranchConnectors() {
            for segment in line.connectorSegments(for: connector, centerY: centerY) {
                segment.add(to: &paths)
            }
        }
        context.stroke(
            paths,
            with: .color(palette.lineStrong),
            style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
    }

    /// The region: a wash with a hairline edge, brighter while held, and a grip bar on each side.
    private func drawRegion(_ region: SpineRegion, rect: CGRect, in context: inout GraphicsContext) {
        let shape = Path(roundedRect: rect, cornerRadius: Metrics.Radius.badge, style: .continuous)
        let colors = SpineRegionColors(palette: palette, body: grip == .body, isHeld: isHeld)
        for fill in colors.fills {
            context.fill(shape, with: .color(fill.color))
        }
        context.stroke(shape, with: .color(colors.edge.color), lineWidth: colors.edgeWidth)
        if region.start != SpineLine.elsewhere {
            drawHandle(x: rect.minX, centerY: rect.midY, isActive: grip == .start, in: &context)
        }
        drawHandle(x: rect.maxX, centerY: rect.midY, isActive: grip == .end, in: &context)
    }

    /// A rounded bar standing on an edge of the region, taller and with a halo when it is the one
    /// under the pointer or held.
    private func drawHandle(x: CGFloat, centerY: CGFloat, isActive: Bool, in context: inout GraphicsContext) {
        if isActive {
            let halo = CGRect(x: x - 5, y: centerY - 11, width: 10, height: 22)
            context.fill(Path(roundedRect: halo, cornerRadius: 5, style: .continuous), with: .color(palette.amber.opacity(isHeld ? 0.3 : 0.2)))
        }
        let width: CGFloat = isActive ? 4 : 3
        let height: CGFloat = isActive ? 18 : 12
        let bar = CGRect(x: x - width / 2, y: centerY - height / 2, width: width, height: height)
        context.fill(Path(roundedRect: bar, cornerRadius: width / 2, style: .continuous), with: .color(isActive ? palette.amber : palette.amber.opacity(0.8)))
    }

    /// A small amber cap above the region's last checkpoint: the receipt ends there.
    private func drawPlayhead(x: CGFloat, band: CGRect, in context: inout GraphicsContext) {
        let tipY = max(4, band.minY - 1)
        var cap = Path()
        cap.move(to: CGPoint(x: x - 3.5, y: tipY - 4))
        cap.addLine(to: CGPoint(x: x + 3.5, y: tipY - 4))
        cap.addLine(to: CGPoint(x: x, y: tipY))
        cap.closeSubpath()
        context.fill(cap, with: .color(palette.amber))
    }

    /// The base computer's line, passing under the track, its checkpoint as a dot on it, and the
    /// tick that climbs from that dot into the fork's own track.
    private func drawOrigin(in context: inout GraphicsContext, x: CGFloat, centerY: CGFloat, isStart: Bool, isHead: Bool) {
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
        if case .origin = hovered, !line.checkpoints.isEmpty {
            context.fill(Path(ellipseIn: CGRect(x: x - 7, y: y - 7, width: 14, height: 14)), with: .color(palette.hover))
        }
        let r: CGFloat = isStart ? 3.25 : 2.75
        if isHead {
            let ringRadius = r + 2.5
            let ring = Path(ellipseIn: CGRect(x: x - ringRadius, y: y - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
            context.stroke(ring, with: .color(isRunning ? palette.emerald : palette.ink2), lineWidth: 1.25)
        }
        let dot = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        context.fill(dot, with: .color(isStart ? palette.ink : palette.ink2))
    }

    private func drawCheckpoint(
        _ row: CheckpointRow, at position: Int, x: CGFloat, region: SpineRegion?,
        centerY: CGFloat, offBranchY: CGFloat, in context: inout GraphicsContext
    ) {
        let isOffBranch = ancestry.isOffBranch(row.id)
        let isHead = ancestry.hasOffBranch && ancestry.isHead(row.id)
        let y = isOffBranch ? offBranchY : centerY
        let isEnd = region?.end == position
        let isInside = region.map { $0.start <= position && position <= $0.end } ?? false
        let isHovered = hovered == .checkpoint(row.id)
        if isHovered {
            let halo: CGFloat = isOffBranch ? 7 : 9
            context.fill(Path(ellipseIn: CGRect(x: x - halo, y: y - halo, width: 2 * halo, height: 2 * halo)), with: .color(palette.hover))
        }
        let baseStroke = isOffBranch ? palette.ink3 : palette.ink2
        let stroke = isInside || isHovered ? palette.ink : baseStroke
        // The mark keeps its shape and fill wherever it is: an asked checkpoint is a hollow dot, a
        // scheduled one a small solid dot, one saved before a restore or a drop a hollow square.
        // Inside the region its hollow stays opaque, so the wash never shows through it, and the
        // end of the receipt is drawn heavier rather than ringed.
        let shape: Path
        let radius: CGFloat
        var solid = false
        switch row.trigger {
        case .asked:
            radius = 4
            shape = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        case .scheduled:
            radius = 3
            shape = Path(ellipseIn: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            solid = true
        case .beforeRestore, .beforeDrop:
            radius = 3.5
            shape = Path(CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
        }
        if isHead {
            let ringRadius = radius + 2.5
            let ring = Path(ellipseIn: CGRect(x: x - ringRadius, y: y - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
            context.stroke(ring, with: .color(isRunning ? palette.emerald : palette.ink2), lineWidth: 1.25)
        }
        context.fill(shape, with: .color(solid ? stroke : palette.plane))
        context.stroke(shape, with: .color(stroke), lineWidth: isEnd ? 1.75 : 1.25)
    }
}

// MARK: - Readout

/// A fixed slot beside the spine: the receipt a drag would open, what the pointer is over, or what
/// live is. In a receipt it stays empty until a node is hovered: the strip under the bar names the
/// receipt.
struct SpineReadout: View {
    let hovered: SpineTarget?
    let preview: ReceiptSpan?
    let scope: ComputerScope
    let ancestry: SpineAncestry
    let computer: ComputerRow
    let store: SiloStore

    @Environment(\.palette) private var palette

    /// The checkpoint ID shown in the idle `Since #…` readout when viewing Live.
    static func liveSince(scope: ComputerScope, ancestry: SpineAncestry) -> UInt64? {
        scope.isLive ? ancestry.activeHead : nil
    }

    var body: some View {
        // The full line when it fits, then without how the checkpoint was taken and when; the
        // last form truncates the name rather than drop the branch status or lose the line.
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
            if let preview {
                Text(verbatim: preview.spanText)
                    .font(.siloMono(.small, weight: .medium))
                    .foregroundStyle(palette.amberText)
                    .fixedSize()
                if let row = WorkspaceScoping.checkpoint(preview.to, store: store), let name = row.label, !name.isEmpty {
                    Text(name).foregroundStyle(palette.ink).truncationMode(.tail)
                }
            } else {
                hoveredLine(detail: detail)
            }
        }
    }

    @ViewBuilder private func hoveredLine(detail: Bool) -> some View {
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
            if ancestry.hasOffBranch, ancestry.headPosition == -1 {
                Text("Current")
                    .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                    .fixedSize()
            }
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
                if ancestry.hasOffBranch, ancestry.isHead(id) {
                    Text("Current")
                        .foregroundStyle(computer.state == .running ? palette.emeraldText : palette.ink2)
                        .fixedSize()
                } else if ancestry.isOffBranch(id), !detail || row.trigger != .beforeRestore {
                    Text(row.trigger == .beforeRestore ? row.trigger.workspaceTitle : "Earlier branch")
                        .foregroundStyle(palette.ink2)
                        .fixedSize()
                }
                if detail {
                    Text(row.trigger.workspaceTitle).foregroundStyle(palette.ink2)
                    Text(WorkspaceFormat.day(ns: row.createdAtNs))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                }
            }
        case nil:
            if let activeHead = Self.liveSince(scope: scope, ancestry: ancestry) {
                Text("Since").foregroundStyle(palette.ink2)
                Text(verbatim: "#\(activeHead)")
                    .font(.siloMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
        }
    }

    private var parentName: String? {
        computer.parentComputer.flatMap { store.observedComputerNames[$0] }
    }
}

// MARK: - Picker

/// Every checkpoint of the computer, to open the receipt ending at one, or between two.
private struct SpinePicker: View {
    let store: SiloStore
    let computer: ComputerRow
    let checkpoints: [CheckpointRow]
    let ancestry: SpineAncestry
    let dismiss: () -> Void

    private enum Mode: String, Hashable, Identifiable, CaseIterable {
        case ending, between
        var id: String { rawValue }
        var title: String { self == .ending ? "Ending at" : "Between two" }
    }

    @State private var mode: Mode = .ending
    @State private var from: UInt64?
    @Environment(\.palette) private var palette

    private var currentTone: StatusBadge.Tone {
        computer.state == .running ? .positive : .neutral
    }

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
                            let isFrom = from == row.id
                            let isHead = ancestry.isHead(row.id)
                            Button {
                                pick(row.id)
                            } label: {
                                WorkspaceCheckpointLine(
                                    row: row, selected: isFrom,
                                    mark: isFrom ? "From" : (isHead ? "Current" : nil),
                                    markTone: isFrom ? .attention : currentTone)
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
                                    } else if ancestry.headPosition == -1 {
                                        StatusBadge(text: "Current", tone: currentTone, mono: false)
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
        let parent = computer.parentComputer.flatMap { store.observedComputerNames[$0] }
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
    /// The checkpoint this popover asked for, until the name is edited again.
    @State private var mine: Submission?

    /// Busy while a checkpoint of this computer is being taken, from this popover or one that
    /// has closed since.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.underWay(.computer(computer.id), kind: .createCheckpoint) != nil
    }

    var body: some View {
        let sent = store.sent(mine)
        WorkspacePopover(width: 260) {
            WorkspacePopoverHeader("New checkpoint of \(computer.name)")
            SiloTextField(placeholder: "Name (optional)", text: $name, compact: true, focusOnAppear: true, onSubmit: create)
                .disabled(sent?.isBusy == true)
                .padding(.horizontal, 6)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: UserAction.Kind.createCheckpoint.title, role: .primary, size: .compact, isBusy: busy, action: create)
                    .disabled(!store.connectionState.isLive || (!busy && store.computerIsHeld(computer.id)))
            }
            .padding(6)
        }
        .onChange(of: sent?.isDone == true) { _, done in
            guard done else { return }
            name = ""
            dismiss()
        }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private func create() {
        guard !busy, !store.computerIsHeld(computer.id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        mine.record(store.submit(
            .createCheckpoint(computer: computer.id, name: trimmed.isEmpty ? nil : trimmed), history: store.projection?.history))
    }
}
