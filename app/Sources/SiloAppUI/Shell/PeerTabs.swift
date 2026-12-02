import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Peer tabs

/// The computers in the top bar, in the widest of three forms that fits: every computer as a
/// tab that can be dragged to reorder, then the open one beside a count of the others, then one
/// pill. The last two open the list of every computer, so no tab is ever cut.
struct PeerTabStrip: View {
    let store: SiloStore
    let shell: ShellState

    @State private var tabFrames: [UInt64: CGRect] = [:]
    /// The tab being dragged. A gesture state, so a drag that ends or is cancelled in any way
    /// lets go of it.
    @GestureState private var draggedId: UInt64?
    /// Where the drag under way started, and the tab's frame then.
    @State private var dragOrigin: DragOrigin?
    @State private var dragTranslation: CGFloat = 0

    private struct DragOrigin: Equatable {
        let id: UInt64
        let startLocation: CGPoint
        let minX: CGFloat
        let width: CGFloat
    }

    nonisolated private static let space = "silo.tabs"

    var body: some View {
        let peers = store.peerComputers
        let active = store.activeComputerId

        Group {
            if let front = peers.first(where: { $0.id == active }) ?? peers.first {
                ViewThatFits(in: .horizontal) {
                    everyTab(peers, active: active)
                    HStack(spacing: 2) {
                        tab(front, active: active, draggable: false)
                        if peers.count > 1 {
                            othersPill(
                                peers.count - 1,
                                waiting: peers.contains { $0.id != front.id && !store.pendingLinks(computer: $0.id).isEmpty })
                        }
                    }
                    switcherPill(front, active: active)
                }
            }
        }
        .onChange(of: store.peerTabOrder) { _, order in
            let present = Set(order)
            tabFrames = tabFrames.filter { present.contains($0.key) }
            if let origin = dragOrigin, !present.contains(origin.id) { dragOrigin = nil }
        }
    }

    private func everyTab(_ peers: [ComputerRow], active: UInt64?) -> some View {
        HStack(spacing: 2) {
            ForEach(peers, id: \.id) { computer in
                tab(computer, active: active, draggable: peers.count > 1)
            }
        }
        .coordinateSpace(name: Self.space)
        // The list hangs from a pill this form does not have.
        .onAppear { shell.closeSwitcher() }
    }

    private func tab(_ computer: ComputerRow, active: UInt64?, draggable: Bool) -> some View {
        let id = computer.id
        let isDragging = draggable && draggedId == id

        return Button {
            guard draggedId == nil else { return }
            shell.closeSwitcher()
            store.openComputer(id)
        } label: {
            PeerTabLabel(computer: computer, waiting: !store.pendingLinks(computer: id).isEmpty)
        }
        .buttonStyle(TopBarPillStyle(active: id == active, lifted: isDragging))
        .focusEffectDisabled()
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(Self.space))
        } action: { frame in
            if draggable { tabFrames[id] = frame }
        }
        // A tab that can be dragged shows the open hand, and the closed one while it moves.
        .pointerStyle(draggable ? (isDragging ? PointerStyle.grabActive : PointerStyle.grabIdle) : PointerStyle.default)
        .offset(x: isDragging ? dragOffset(for: id) : 0)
        .zIndex(isDragging ? 10 : 0)
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(Self.space))
                .updating($draggedId) { _, state, _ in
                    state = id
                }
                .onChanged { value in
                    dragChanged(id, value: value)
                }
                .onEnded { _ in
                    withAnimation(Motion.select) {
                        dragOrigin = nil
                        dragTranslation = 0
                    }
                },
            including: draggable ? .all : .subviews
        )
        .help("\(computer.name): \(computer.state.title)")
        .accessibilityLabel(computer.name)
        .accessibilityValue(computer.state.title)
        .accessibilityAddTraits(id == active ? .isSelected : [])
        .accessibilityIdentifier(SiloAccessibilityID.topBarTab(id))
    }

    /// The offset that keeps the dragged tab under the pointer, held within the strip.
    private func dragOffset(for id: UInt64) -> CGFloat {
        guard let origin = dragOrigin, origin.id == id else { return 0 }
        let current = tabFrames[id]?.minX ?? origin.minX
        let wanted = origin.minX + dragTranslation
        let lowest = (tabFrames.values.map(\.minX).min() ?? 0) - 6
        let highest = (tabFrames.values.map(\.maxX).max() ?? wanted + origin.width) - origin.width + 6
        return max(lowest, min(wanted, highest)) - current
    }

    /// Moves the dragged tab past a neighbor once its middle crosses the neighbor's.
    private func dragChanged(_ id: UInt64, value: DragGesture.Value) {
        // A new drag starts somewhere else: what an earlier one left behind is not reused.
        if dragOrigin?.id != id || dragOrigin?.startLocation != value.startLocation {
            let frame = tabFrames[id] ?? .zero
            dragOrigin = DragOrigin(id: id, startLocation: value.startLocation, minX: frame.minX, width: frame.width)
        }
        guard let origin = dragOrigin else { return }
        dragTranslation = value.translation.width

        let order = store.peerTabOrder
        guard let index = order.firstIndex(of: id) else { return }
        let middle = origin.minX + dragTranslation + origin.width / 2

        if index > 0, let left = tabFrames[order[index - 1]], middle < left.midX - 2 {
            withAnimation(Motion.select) {
                store.movePeerTab(id: id, before: order[index - 1])
            }
            return
        }
        if index + 1 < order.count, let right = tabFrames[order[index + 1]], middle > right.midX + 2 {
            let after = index + 2 < order.count ? order[index + 2] : nil
            withAnimation(Motion.select) {
                store.movePeerTab(id: id, before: after)
            }
        }
    }

    private func othersPill(_ count: Int, waiting: Bool) -> some View {
        Button {
            shell.toggleSwitcher()
        } label: {
            HStack(spacing: 6) {
                Text("+\(count)")
                    .monospacedDigit()
                if waiting { WaitingDot() }
            }
        }
        .buttonStyle(TopBarPillStyle(active: shell.showsSwitcher))
        .focusEffectDisabled()
        .modifier(SwitcherAnchor(shell: shell))
        .help("All computers")
        .accessibilityLabel("All computers")
        .accessibilityValue("\(count) more")
        .accessibilityIdentifier(SiloAccessibilityID.topBarOthers)
    }

    private func switcherPill(_ front: ComputerRow, active: UInt64?) -> some View {
        Button {
            shell.toggleSwitcher()
        } label: {
            HStack(spacing: 6) {
                PeerTabLabel(
                    computer: front, waiting: !store.pendingLinks(computer: front.id).isEmpty,
                    minNameWidth: 0, maxNameWidth: 120)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(TopBarPillStyle(active: front.id == active || shell.showsSwitcher))
        .focusEffectDisabled()
        .modifier(SwitcherAnchor(shell: shell))
        .help("Switch computer")
        .accessibilityLabel("Switch computer")
        .accessibilityValue(front.name)
        .accessibilityIdentifier(SiloAccessibilityID.topBarSwitcher)
    }
}

/// Reports where the pill that opens the list of computers is.
private struct SwitcherAnchor: ViewModifier {
    let shell: ShellState

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named(ShellSpace.name))
        } action: { frame in
            shell.switcherAnchor = frame
        }
    }
}

/// A computer in a tab: its state mark, its name, and an amber dot while a link waits for the
/// owner on it. A long name is cut in its middle at the widest a tab's name may be.
private struct PeerTabLabel: View {
    let computer: ComputerRow
    let waiting: Bool
    var minNameWidth: CGFloat = 48
    var maxNameWidth: CGFloat = 160

    var body: some View {
        HStack(spacing: 6) {
            ComputerStatusMark(state: computer.state)
            WidthCap(min: minNameWidth, max: maxNameWidth) {
                Text(computer.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if waiting { WaitingDot() }
        }
    }
}

/// An amber dot: something on this computer waits for the owner.
struct WaitingDot: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Circle()
            .fill(palette.amber)
            .frame(width: 6, height: 6)
            .help("A link waits for you")
            .accessibilityElement()
            .accessibilityLabel("A link waits for you")
    }
}

// MARK: - List of every computer

/// Every computer, hung under the pill that opened it, with the way to make one more at its
/// end. A click outside or Escape closes it; the arrow keys and Return pick a row, and the list
/// scrolls to keep the picked row in view.
struct PeerSwitcherLayer: View {
    let store: SiloStore
    let shell: ShellState

    /// The row the arrow keys are on: a computer, or the row that makes one. `nil` until a row
    /// is picked.
    @State private var cursor: SwitcherCursor?
    @FocusState private var focused: Bool

    private static let width: CGFloat = 260
    private static let rowHeight: CGFloat = 28
    private static let visibleRows = 12

    var body: some View {
        let peers = store.peerComputers
        let ids = peers.map(\.id)
        let anchor = shell.switcherAnchor

        GeometryReader { proxy in
            let x = max(8, min(anchor.minX, proxy.size.width - Self.width - 8))

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { shell.closeSwitcher() }

                list(peers)
                    .frame(width: Self.width)
                    .siloFloatingPanel()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(SiloAccessibilityID.switcherList)
                    .accessibilityLabel("Computers")
                    .offset(x: x, y: anchor.maxY + 6)
            }
        }
        .background(alignment: .topLeading) {
            KeyFocusSink(focus: $focused)
        }
        .onKeyPress(.downArrow) {
            cursor = SwitcherCursor.move(cursor, delta: 1, in: ids)
            return .handled
        }
        .onKeyPress(.upArrow) {
            cursor = SwitcherCursor.move(cursor, delta: -1, in: ids)
            return .handled
        }
        .onKeyPress(.return) {
            switch cursor {
            case .computer(let id) where ids.contains(id):
                open(id)
            case .newComputer:
                shell.open(.newComputer)
            case .computer, nil:
                return .ignored
            }
            return .handled
        }
        .onKeyPress(.escape) {
            shell.closeSwitcher()
            AppKitTracerBridge.shared.noteEscape("panel.escape.switcher", fields: ["step": "close"])
            return .handled
        }
        // A computer added or dropped while the list is open leaves the cursor on the computer
        // it was on.
        .onChange(of: ids) { previous, ids in cursor = cursor?.reconciled(with: ids, previous: previous) }
        .onAppear {
            cursor = store.activeComputerId.flatMap { ids.contains($0) ? .computer($0) : nil }
            focused = true
            AppKitTracerBridge.shared.noteSwitcherMounted(true)
        }
        .onDisappear { AppKitTracerBridge.shared.noteSwitcherMounted(false) }
    }

    private func list(_ peers: [ComputerRow]) -> some View {
        let content = CGFloat(peers.count) * Self.rowHeight + 12

        return VStack(spacing: 0) {
            if !peers.isEmpty {
                ScrollViewReader { scroller in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(peers, id: \.id) { computer in
                                row(computer, highlighted: cursor == .computer(computer.id))
                                    .id(computer.id)
                            }
                        }
                        .padding(6)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(content, CGFloat(Self.visibleRows) * Self.rowHeight + 12))
                    .onChange(of: cursor) { _, cursor in
                        guard case .computer(let id) = cursor else { return }
                        scroller.scrollTo(id)
                    }
                    .onAppear {
                        if case .computer(let id) = cursor { scroller.scrollTo(id) }
                    }
                }
                Hairline()
            }
            ShellRow(highlighted: cursor == .newComputer) {
                shell.open(.newComputer)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 8)
                        .accessibilityHidden(true)
                    Text("New computer…")
                        .font(.silo(.body, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Keycap(text: "⌘N")
                }
                .frame(height: Self.rowHeight)
            }
            .padding(6)
        }
    }

    private func row(_ computer: ComputerRow, highlighted: Bool) -> some View {
        ShellRow(highlighted: highlighted) {
            open(computer.id)
        } label: {
            HStack(spacing: 8) {
                ComputerStatusMark(state: computer.state)
                Text(computer.name)
                    .font(.silo(.body, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !store.pendingLinks(computer: computer.id).isEmpty { WaitingDot() }
                Spacer(minLength: 8)
                NetworkModeBadge(mode: computer.networkMode, compact: true)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(computer.id == store.activeComputerId ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .frame(height: Self.rowHeight)
        }
        .accessibilityAddTraits(computer.id == store.activeComputerId ? .isSelected : [])
    }

    private func open(_ id: UInt64) {
        shell.closeSwitcher()
        store.openComputer(id)
    }
}

/// The row of the list of computers the arrow keys are on. It names a computer by its id, so a
/// computer added or dropped while the list is open never moves it onto another row.
enum SwitcherCursor: Equatable {
    case computer(UInt64)
    case newComputer

    /// The rows in the order shown: the computers, then the row that makes one.
    static func rows(_ ids: [UInt64]) -> [SwitcherCursor] {
        ids.map(SwitcherCursor.computer) + [.newComputer]
    }

    /// `delta` rows on from `cursor`, stopping at the first and last rows. With no cursor, or one
    /// on a computer no longer listed, down goes to the first row and up to the last.
    static func move(_ cursor: SwitcherCursor?, delta: Int, in ids: [UInt64]) -> SwitcherCursor {
        let rows = rows(ids)
        guard let cursor, let index = rows.firstIndex(of: cursor) else {
            return delta > 0 ? rows[0] : rows[rows.count - 1]
        }
        return rows[min(max(index + delta, 0), rows.count - 1)]
    }

    func move(delta: Int, in ids: [UInt64]) -> SwitcherCursor {
        Self.move(self, delta: delta, in: ids)
    }

    /// This cursor once the list went from `previous` to `ids`. It stays on its computer while that
    /// computer is listed. When it was dropped, it goes to the first computer that came after it
    /// and is still listed, else to the last before it, else to the row that makes one.
    func reconciled(with ids: [UInt64], previous: [UInt64]) -> SwitcherCursor {
        guard case .computer(let id) = self, !ids.contains(id) else { return self }
        let kept = Set(ids)
        guard let index = previous.firstIndex(of: id) else { return ids.first.map(SwitcherCursor.computer) ?? .newComputer }
        if let after = previous[(index + 1)...].first(where: kept.contains) { return .computer(after) }
        if let before = previous[..<index].last(where: kept.contains) { return .computer(before) }
        return .newComputer
    }
}
