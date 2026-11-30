import SwiftUI
import AppKit

// MARK: - Root

/// The window: a 40pt top bar over the stage. The computer switcher, the three panels and the
/// toast float above both, in that order, so a toast and its Undo stay in reach over an open
/// panel.
struct RootShellView: View {
    @ObservedObject var store: SiloStore

    @Environment(\.colorScheme) private var systemScheme
    @State private var isFullScreen = false
    @State private var showsSwitcher = false

    var body: some View {
        let palette = Palette(scheme: store.colorSchemeChoice ?? systemScheme)

        VStack(spacing: 0) {
            TopBar(store: store, palette: palette, isFullScreen: isFullScreen, showsSwitcher: $showsSwitcher)
            Hairline(color: palette.line)
            stage(palette)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The bar stays at the top and the window keeps its size whatever the stage draws.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
        .overlayPreferenceValue(SwitcherAnchorKey.self) { anchor in
            if showsSwitcher, let anchor {
                ComputerSwitcherLayer(store: store, palette: palette, anchor: anchor, isPresented: $showsSwitcher)
            }
        }
        .overlay {
            if store.showSecretsPanel {
                SecretsPanelOverlay(store: store, palette: palette)
                    .transition(.opacity)
            }
        }
        .overlay {
            if store.showCreateComputerPanel {
                CreateComputerPanelOverlay(store: store, palette: palette)
                    .transition(.opacity)
            }
        }
        .overlay {
            if store.showCommandPalette {
                QuickCommandOverlay(store: store, palette: palette, systemScheme: systemScheme)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = store.toast {
                ToastView(toast: toast, palette: palette) { store.performUndo(toast) }
                    .id(toast.id)
                    .padding(.bottom, 20)
                    .transition(.offset(y: 6).combined(with: .opacity))
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowChrome(isFullScreen: $isFullScreen, onEscape: handleEscape))
        .preferredColorScheme(store.colorSchemeChoice)
        .animation(Motion.select, value: store.showCommandPalette)
        .animation(Motion.select, value: store.showSecretsPanel)
        .animation(Motion.select, value: store.showCreateComputerPanel)
        .animation(Motion.hover, value: showsSwitcher)
        .onExitCommand { handleEscape() }
        .onChange(of: store.showCommandPalette || store.showSecretsPanel || store.showCreateComputerPanel) { _, open in
            // The switcher hangs under the bar; a panel that opens takes its place.
            if open { showsSwitcher = false }
        }
        // One panel at a time: the new computer and the secrets take each other's place.
        .onChange(of: store.showCreateComputerPanel) { _, open in
            if open { store.showSecretsPanel = false }
        }
        .onChange(of: store.showSecretsPanel) { _, open in
            if open { store.showCreateComputerPanel = false }
        }
    }

    @ViewBuilder
    private func stage(_ palette: Palette) -> some View {
        switch store.destination {
        case .overview:
            OverviewTimelineView(store: store, palette: palette)
        case .computer(let id):
            ComputerWorkspaceView(store: store, computerID: id, palette: palette)
        }
    }

    /// Escape closes what is on top, one thing per press: a panel, the switcher, a comparison
    /// that waits for its second checkpoint, the receipt the open computer is on, then what is
    /// picked on the timeline. The computer goes back to live before the pick is let go: a
    /// receipt took the pick with it when it opened, so the timeline still shows where it was.
    ///
    /// A view that holds the keyboard sends the key here through `onExitCommand`; when no view
    /// holds it, the window does (`WindowChrome`).
    /// - Returns: False when there was nothing to close, so the key goes on to the system.
    @discardableResult
    private func handleEscape() -> Bool {
        if store.showCommandPalette {
            store.showCommandPalette = false
        } else if store.showCreateComputerPanel {
            store.showCreateComputerPanel = false
        } else if store.showSecretsPanel {
            store.showSecretsPanel = false
        } else if showsSwitcher {
            showsSwitcher = false
        } else if store.compareAnchor != nil {
            store.cancelCompare()
        } else if case .computer(let id) = store.destination, !store.scope(for: id).isLive {
            withAnimation(Motion.select) { store.returnToLive(for: id) }
        } else if store.destination == .overview, store.timelineSelection != nil {
            store.timelineSelection = nil
        } else {
            return false
        }
        return true
    }
}

// MARK: - Store helpers for the shell

/// One computer and how deep it sits under the computer it was forked from.
struct ComputerTreeEntry: Identifiable, Equatable {
    let computer: ComputerItem
    /// 0 for a computer that is no fork, 1 for its forks, 2 for theirs.
    let depth: Int

    var id: String { computer.id }
}

/// What marks one computer wherever it is listed. Only a decision waits for the owner: a
/// flagged span is a place to look, and asks for nothing.
enum ComputerAlert: Equatable, Sendable {
    /// A link to open or deny.
    case decision
    /// A span of the computer holds an alert. `auditOnly` is true when no fact or report of
    /// any span is one and only the Audit extension found something.
    case flagged(auditOnly: Bool)

    var helpText: String {
        switch self {
        case .decision: "A link waits for your decision"
        case .flagged(auditOnly: false): "Flagged in the record"
        case .flagged(auditOnly: true): "Has Audit findings"
        }
    }

    /// The more pressing first: a decision, then what Silo saw, then what an extension thinks.
    fileprivate var rank: Int {
        switch self {
        case .decision: 0
        case .flagged(auditOnly: false): 1
        case .flagged(auditOnly: true): 2
        }
    }
}

extension SiloStore {
    /// The computers as families: each one followed by its forks. No family comes before
    /// another but by the order the computers are in.
    var computerTree: [ComputerTreeEntry] {
        computerTree(of: computers)
    }

    /// The same for some of the computers. One whose parent is not among them heads a family
    /// of its own.
    func computerTree(of all: [ComputerItem]) -> [ComputerTreeEntry] {
        let ids = Set(all.map(\.id))
        var placed: Set<String> = []
        var out: [ComputerTreeEntry] = []

        func place(_ computer: ComputerItem, depth: Int) {
            guard placed.insert(computer.id).inserted else { return }
            out.append(ComputerTreeEntry(computer: computer, depth: depth))
            for fork in all where fork.parentComputerID == computer.id {
                place(fork, depth: depth + 1)
            }
        }

        // A fork whose parent is gone heads a family of its own.
        for computer in all where computer.parentComputerID.map({ !ids.contains($0) }) ?? true {
            place(computer, depth: 0)
        }
        for computer in all {
            place(computer, depth: 0)
        }
        return out
    }

    /// What marks a computer. A link to decide comes before a flagged span, and an alert among
    /// the facts of a span before what only the Audit extension found.
    func computerAlert(_ id: String) -> ComputerAlert? {
        if openLinkAsks.contains(where: { $0.computer == id }) { return .decision }
        if computerHasCoreAlert(id) { return .flagged(auditOnly: false) }
        if computerHasAuditFinding(id) { return .flagged(auditOnly: true) }
        return nil
    }

    /// Shows Overview on one of its two modes.
    func openOverview(_ mode: OverviewMode) {
        withAnimation(Motion.select) {
            destination = .overview
            overviewMode = mode
        }
    }
}

// MARK: - Window chrome

/// The main window, so that the menu bar panel can bring it forward instead of opening a second.
@MainActor
enum SiloMainWindow {
    static let sceneID = "main"
    static weak var current: NSWindow?
}

/// Configures the window this view lands in, reports whether it is in full screen, and passes
/// on an Escape that no view takes.
///
/// An empty unified-compact toolbar makes the title bar as tall as the top bar, so the traffic
/// lights sit on the bar's centre line. The window moves only by `WindowDragHandle`.
private struct WindowChrome: NSViewRepresentable {
    @Binding var isFullScreen: Bool
    /// Called for an Escape pressed while no view holds the keyboard. Returns whether it closed
    /// something.
    let onEscape: () -> Bool

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.onFullScreenChange = { [binding = $isFullScreen] value in
            if binding.wrappedValue != value { binding.wrappedValue = value }
        }
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.onEscape = onEscape
        view.applyChrome()
    }

    final class ChromeView: NSView {
        var onFullScreenChange: ((Bool) -> Void)?
        var onEscape: (() -> Bool)?
        private var inFullScreen = false
        private var escapeMonitor: Any?

        private static let escapeKeyCode: UInt16 = 53

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let window {
                NotificationCenter.default.removeObserver(self, name: nil, object: window)
            }
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            SiloMainWindow.current = window
            inFullScreen = window.styleMask.contains(.fullScreen)
            applyChrome()

            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(willEnterFullScreen(_:)),
                name: NSWindow.willEnterFullScreenNotification, object: window
            )
            center.addObserver(
                self, selector: #selector(didExitFullScreen(_:)),
                name: NSWindow.didExitFullScreenNotification, object: window
            )

            // The view can land in its window in the middle of a SwiftUI update, where state
            // must not change.
            let fullScreen = inFullScreen
            Task { @MainActor [weak self] in
                self?.onFullScreenChange?(fullScreen)
            }

            // SwiftUI gives Escape to the view that holds the keyboard and to the views around
            // it. When the window itself holds it, because nothing was focused yet or the
            // focused view has gone, no view hears the key. Only then is it taken here; an
            // Escape that closes nothing goes on, so it still leaves full screen.
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                      event.keyCode == Self.escapeKeyCode,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      window.firstResponder === window,
                      self.onEscape?() == true
                else { return event }
                return nil
            }
        }

        /// Can be called again: every step leaves a window that is already set up as it is.
        func applyChrome() {
            guard let window else { return }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false

            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "silo.chrome")
                toolbar.displayMode = .iconOnly
                toolbar.allowsUserCustomization = false
                toolbar.allowsDisplayModeCustomization = false
                toolbar.isVisible = !inFullScreen
                window.toolbar = toolbar
            }
            if window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
        }

        /// In full screen there are no traffic lights to centre, and a toolbar would lay its own
        /// band over the top bar. So the toolbar hides for as long as the window is full screen.
        @objc private func willEnterFullScreen(_ notification: Notification) {
            inFullScreen = true
            window?.toolbar?.isVisible = false
            onFullScreenChange?(true)
        }

        @objc private func didExitFullScreen(_ notification: Notification) {
            inFullScreen = false
            window?.toolbar?.isVisible = true
            onFullScreenChange?(false)
        }
    }
}

/// The empty part of the top bar. Drag it to move the window; double-click it for the action
/// chosen in System Settings. Controls laid over it take their own clicks.
private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {}

    final class HandleView: NSView {
        // The view moves the window itself, so that a double click reaches it too.
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            guard event.clickCount == 2 else {
                window.performDrag(with: event)
                return
            }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None": break
            case "Minimize": window.performMiniaturize(nil)
            default: window.performZoom(nil)
            }
        }
    }
}

// MARK: - Top bar

private struct TopBar: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let isFullScreen: Bool
    @Binding var showsSwitcher: Bool

    private static let height: CGFloat = 40
    /// Where the traffic lights end: the zoom button's trailing edge under a compact toolbar.
    /// Full screen has none.
    private static let trafficLightsWidth: CGFloat = 72

    private var onOverview: Bool {
        store.destination == .overview
    }

    var body: some View {
        HStack(spacing: 0) {
            if !isFullScreen {
                Spacer(minLength: 0)
                    .frame(width: Self.trafficLightsWidth)
            }
            overviewPill
                .padding(.leading, 16)
            Hairline(color: palette.lineStrong, vertical: true)
                .frame(height: 16)
                .padding(.horizontal, 12)
                .allowsHitTesting(false)
            // The strip is measured before the spacer, so it gives up its full form only when
            // the bar is out of room and not when the spacer could still shrink.
            ComputerStrip(store: store, palette: palette, showsSwitcher: $showsSwitcher)
                .layoutPriority(1)
            Spacer(minLength: 48)
            trailingControls
        }
        .padding(.trailing, 12)
        .frame(height: Self.height)
        .background(WindowDragHandle())
        .background(palette.plane)
        .animation(Motion.select, value: isFullScreen)
    }

    /// The count is of the asks that hold a computer back. It is there only while one waits.
    private var overviewPill: some View {
        let waiting = store.needsCount

        return Button {
            withAnimation(Motion.select) { store.destination = .overview }
        } label: {
            HStack(spacing: 6) {
                Text("Overview")
                if waiting > 0 {
                    SiloBadge(text: String(waiting), palette: palette, tone: .attention, filled: true)
                }
            }
        }
        .buttonStyle(TopBarPillStyle(palette: palette, active: onOverview))
        .focusEffectDisabled()
        .help("Overview (⌘1)")
        .accessibilityLabel("Overview")
        .accessibilityValue(waiting > 0 ? "\(waiting) waiting" : "")
    }

    private var trailingControls: some View {
        HStack(spacing: 8) {
            Button {
                store.showCreateComputerPanel = true
            } label: {
                Image(systemName: "plus")
            }
            .actionButton(palette, .ghost, iconOnly: true)
            .help("New computer (⌘N)")
            .accessibilityLabel("New computer")

            Button {
                store.showSecretsPanel.toggle()
            } label: {
                Image(systemName: "key.horizontal")
            }
            .actionButton(palette, .ghost, iconOnly: true)
            .help("Secrets (⌘5)")
            .accessibilityLabel("Secrets")

            TopBarSearchButton(palette: palette) {
                store.showCommandPalette = true
            }
            .padding(.leading, 4)
        }
    }
}

/// The search trigger in the top bar: subtle input surface with an integrated, smaller ⌘K hint.
private struct TopBarSearchButton: View {
    let palette: Palette
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let kbdShape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
        let fill: Color = if palette.isDark {
            Color.white.opacity(hovering ? 0.085 : 0.055)
        } else {
            hovering ? palette.canvas : palette.canvas.opacity(0.92)
        }
        let kbdFill: Color = palette.isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.05)

        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(hovering ? palette.ink : palette.ink2)
                Text("Search")
                    .font(.silo(.label))
                    .foregroundStyle(hovering ? palette.ink2 : palette.ink3)
                Spacer(minLength: 14)
                Text("⌘K")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .padding(.horizontal, 4)
                    .frame(height: 15)
                    .background(kbdShape.fill(kbdFill))
            }
            .lineLimit(1)
            .padding(.leading, 9)
            .padding(.trailing, 6)
            .frame(width: 176, height: 26)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(hovering ? palette.lineStrong : palette.line, lineWidth: 1 / max(displayScale, 1)))
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
        .help("Jump to… (⌘K)")
        .accessibilityLabel("Search")
    }
}

/// A pill of the top bar: 28pt tall and one weight, so that selecting it never changes its width.
private struct TopBarPillStyle: ButtonStyle {
    let palette: Palette
    var active: Bool = false
    var lifted: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TopBarPillBody(configuration: configuration, palette: palette, active: active, lifted: lifted)
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
private struct TopBarPillBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let active: Bool
    let lifted: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let lit = active || hovering || configuration.isPressed || lifted

        configuration.label
            .font(.silo(.body, weight: .medium))
            .foregroundStyle(lit ? palette.ink : palette.ink2)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
            .frame(height: Metrics.regularHeight)
            .background(shape.fill(fill))
            .overlay {
                if lifted {
                    shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1))
                }
            }
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .shadow(color: lifted ? Color.black.opacity(palette.isDark ? 0.35 : 0.14) : .clear, radius: 6, y: 2)
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
            .animation(Motion.select, value: active)
    }

    private var fill: Color {
        if lifted { return palette.elevated }
        if configuration.isPressed { return palette.activeFill }
        if active { return appearsActive ? palette.activeFill : palette.inactiveActiveFill }
        return hovering ? palette.hover : .clear
    }
}

// MARK: - Computers strip

/// Where the computer switcher hangs from: the pill that opened it.
private struct SwitcherAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

/// Frames of the tabs in the top bar, in `"computerStrip"` coordinates, for drag reordering.
private struct TabFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

/// The computers in the top bar, in the widest of three forms that fits: every computer
/// (draggable to reorder), then the open one beside a count of the others, then one pill
/// that opens the switcher.
private struct ComputerStrip: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    @Binding var showsSwitcher: Bool

    @State private var tabFrames: [String: CGRect] = [:]
    @State private var draggedID: String? = nil
    @State private var dragStartOriginX: CGFloat = 0
    @State private var dragStartWidth: CGFloat = 0
    @State private var dragTranslation: CGFloat = 0

    private static let stripSpace = "computerStrip"

    private var activeID: String? {
        if case .computer(let id) = store.destination { return id }
        return nil
    }

    var body: some View {
        let computers = store.computers

        if let front = computers.first(where: { $0.id == activeID }) ?? computers.first {
            if computers.count == 1 {
                pill(front, draggable: false)
            } else {
                ViewThatFits(in: .horizontal) {
                    everyComputer(computers)
                    HStack(spacing: 2) {
                        pill(front, draggable: false)
                        othersPill(computers, front: front)
                    }
                    switcherPill(front)
                }
            }
        }
    }

    /// Tabs sit 2pt apart in user-reorderable order; dragging a tab slides it horizontally and
    /// swaps live across sibling midpoints.
    private func everyComputer(_ computers: [ComputerItem]) -> some View {
        HStack(spacing: 2) {
            ForEach(computers) { computer in
                pill(computer, draggable: true)
            }
        }
        .coordinateSpace(name: Self.stripSpace)
        .onPreferenceChange(TabFrameKey.self) { tabFrames = $0 }
        // The switcher hangs from a pill the full strip does not have.
        .onAppear { showsSwitcher = false }
    }

    private func pill(_ computer: ComputerItem, draggable: Bool) -> some View {
        let isDragging = draggable && draggedID == computer.id
        let offsetX = isDragging ? clampedDragOffset(for: computer.id) : 0

        return Button {
            guard draggedID == nil else { return }
            store.openComputer(computer.id)
        } label: {
            ComputerPillLabel(computer: computer, alert: store.computerAlert(computer.id), palette: palette)
        }
        .buttonStyle(TopBarPillStyle(palette: palette, active: computer.id == activeID, lifted: isDragging))
        .focusEffectDisabled()
        .background {
            if draggable {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: TabFrameKey.self,
                        value: [computer.id: proxy.frame(in: .named(Self.stripSpace))]
                    )
                }
            }
        }
        .offset(x: offsetX)
        .zIndex(isDragging ? 10 : 0)
        .highPriorityGesture(
            DragGesture(minimumDistance: 5, coordinateSpace: .named(Self.stripSpace))
                .onChanged { value in
                    guard draggable else { return }
                    handleDragChanged(for: computer.id, translation: value.translation.width)
                }
                .onEnded { _ in
                    guard draggable else { return }
                    withAnimation(Motion.select) {
                        draggedID = nil
                        dragTranslation = 0
                    }
                }
        )
    }

    private func clampedDragOffset(for id: String) -> CGFloat {
        let currentOrigin = tabFrames[id]?.minX ?? dragStartOriginX
        let desiredOrigin = dragStartOriginX + dragTranslation
        let minOrigin = (tabFrames.values.map(\.minX).min() ?? 0) - 6
        let maxOrigin = (tabFrames.values.map(\.maxX).max() ?? desiredOrigin + dragStartWidth) - dragStartWidth + 6
        let clampedOrigin = max(minOrigin, min(desiredOrigin, maxOrigin))
        return clampedOrigin - currentOrigin
    }

    private func handleDragChanged(for id: String, translation: CGFloat) {
        if draggedID != id {
            draggedID = id
            let frame = tabFrames[id] ?? .zero
            dragStartOriginX = frame.minX
            dragStartWidth = frame.width
        }
        dragTranslation = translation

        guard let currentIndex = store.computers.firstIndex(where: { $0.id == id }) else { return }
        let draggedCenter = dragStartOriginX + dragTranslation + dragStartWidth / 2

        if currentIndex > 0 {
            let leftID = store.computers[currentIndex - 1].id
            if let leftFrame = tabFrames[leftID], draggedCenter < leftFrame.midX - 2 {
                withAnimation(Motion.select) {
                    store.moveComputer(id, toIndex: currentIndex - 1)
                }
                return
            }
        }
        if currentIndex + 1 < store.computers.count {
            let rightID = store.computers[currentIndex + 1].id
            if let rightFrame = tabFrames[rightID], draggedCenter > rightFrame.midX + 2 {
                withAnimation(Motion.select) {
                    store.moveComputer(id, toIndex: currentIndex + 1)
                }
            }
        }
    }

    private func othersPill(_ computers: [ComputerItem], front: ComputerItem) -> some View {
        let others = computers.filter { $0.id != front.id }
        let alert = others.compactMap { store.computerAlert($0.id) }.min { $0.rank < $1.rank }

        return Button {
            showsSwitcher.toggle()
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: "+\(others.count)")
                if let alert {
                    AlertDot(alert: alert, palette: palette)
                }
            }
        }
        .buttonStyle(TopBarPillStyle(palette: palette, active: showsSwitcher))
        .focusEffectDisabled()
        .anchorPreference(key: SwitcherAnchorKey.self, value: .bounds) { $0 }
        .help("All computers")
        .accessibilityLabel("All computers")
    }

    private func switcherPill(_ front: ComputerItem) -> some View {
        Button {
            showsSwitcher.toggle()
        } label: {
            HStack(spacing: 6) {
                ComputerPillLabel(
                    computer: front, alert: store.computerAlert(front.id), palette: palette,
                    minNameWidth: 0, maxNameWidth: 120
                )
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(TopBarPillStyle(palette: palette, active: front.id == activeID || showsSwitcher))
        .focusEffectDisabled()
        .anchorPreference(key: SwitcherAnchorKey.self, value: .bounds) { $0 }
        .help("Switch computer")
    }
}

/// A computer in a pill: its state mark, its name, and a dot while something marks it.
private struct ComputerPillLabel: View {
    let computer: ComputerItem
    let alert: ComputerAlert?
    let palette: Palette
    var minNameWidth: CGFloat = 64
    var maxNameWidth: CGFloat = 160

    /// The mark and the gap after it, which the pill carries on top of the name's width.
    private static let markRoom: CGFloat = 12

    var body: some View {
        // The bounds are set on the whole content, with the dot inside them: it is centred
        // as one piece, and a short name's pill keeps its width when the dot comes and goes.
        HStack(spacing: 6) {
            ComputerStatusMark(status: computer.state, palette: palette)
            Text(computer.name)
                .lineLimit(1)
                .truncationMode(.middle)
            if let alert {
                AlertDot(alert: alert, palette: palette)
            }
        }
        .frame(minWidth: minNameWidth + Self.markRoom, maxWidth: maxNameWidth + Self.markRoom)
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// What marks a computer, by shape as well as by colour: an amber dot for a decision that
/// waits, a crimson dot for a span with an alert, and the hollow indigo diamond of an opinion
/// for a span only the Audit extension flagged.
private struct AlertDot: View {
    let alert: ComputerAlert
    let palette: Palette

    var body: some View {
        Group {
            switch alert {
            case .decision:
                Circle().fill(palette.amber)
            case .flagged(auditOnly: false):
                Circle().fill(palette.crimson)
            case .flagged(auditOnly: true):
                Rectangle()
                    .strokeBorder(palette.opinion, lineWidth: 1.25)
                    .padding(0.75)
                    .rotationEffect(.degrees(45))
            }
        }
        .frame(width: 6, height: 6)
        .help(alert.helpText)
        .accessibilityElement()
        .accessibilityLabel(alert.helpText)
    }
}

// MARK: - Computer switcher

/// The list of every computer, family by family, hung under the pill that opened it, with the
/// way to make one more at its end. A click outside or Escape closes it.
private struct ComputerSwitcherLayer: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let anchor: Anchor<CGRect>
    @Binding var isPresented: Bool

    /// The row the arrow keys are on: a computer, or, one past the last, the row that makes a
    /// new one.
    @State private var cursor: Int? = nil
    @FocusState private var focused: Bool

    private static let width: CGFloat = 240
    private static let rowHeight: CGFloat = 28
    private static let visibleRows = 12
    /// The room between two families.
    private static let familyGap: CGFloat = 6

    private var activeID: String? {
        if case .computer(let id) = store.destination { return id }
        return nil
    }

    var body: some View {
        let tree = store.computerTree
        let rowCount = tree.count + 1

        GeometryReader { proxy in
            let pill = proxy[anchor]
            let x = max(8, min(pill.minX, proxy.size.width - Self.width - 8))

            ZStack(alignment: .topLeading) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented = false }

                list(tree)
                    .frame(width: Self.width)
                    .siloFloatingPanel(palette)
                    .offset(x: x, y: pill.maxY + 6)
            }
        }
        .background(alignment: .topLeading) {
            KeyFocusSink(focus: $focused)
        }
        .onKeyPress(.downArrow) {
            move(1, count: rowCount)
            return .handled
        }
        .onKeyPress(.upArrow) {
            move(-1, count: rowCount)
            return .handled
        }
        .onKeyPress(.return) {
            guard let cursor else { return .ignored }
            if tree.indices.contains(cursor) {
                open(tree[cursor].id)
            } else if cursor == tree.count {
                newComputer()
            } else {
                return .ignored
            }
            return .handled
        }
        .onKeyPress(.escape) {
            isPresented = false
            return .handled
        }
        .onExitCommand { isPresented = false }
        .onAppear {
            cursor = tree.firstIndex { $0.id == activeID }
            focused = true
        }
        .transition(.opacity)
    }

    private func list(_ tree: [ComputerTreeEntry]) -> some View {
        // A family starts at each computer that hangs from none: the first, and every later
        // one a gap sets apart.
        let gaps = tree.dropFirst().count { $0.depth == 0 }
        let content = CGFloat(tree.count) * Self.rowHeight + CGFloat(gaps) * Self.familyGap + 12

        return VStack(spacing: 0) {
            if !tree.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(tree.enumerated()), id: \.element.id) { index, entry in
                            SwitcherRow(
                                entry: entry,
                                alert: store.computerAlert(entry.id),
                                isCurrent: entry.id == activeID,
                                highlighted: index == cursor,
                                palette: palette
                            ) {
                                open(entry.id)
                            }
                            .padding(.top, index > 0 && entry.depth == 0 ? Self.familyGap : 0)
                        }
                    }
                    .padding(6)
                }
                .scrollIndicators(.never)
                .frame(height: min(content, CGFloat(Self.visibleRows) * Self.rowHeight + 12))
                Hairline(color: palette.line)
            }
            SwitcherNewRow(highlighted: cursor == tree.count, palette: palette, action: newComputer)
                .padding(6)
        }
    }

    private func move(_ step: Int, count: Int) {
        guard count > 0 else { return }
        let next = (cursor ?? (step > 0 ? -1 : count)) + step
        cursor = min(max(next, 0), count - 1)
    }

    private func open(_ id: String) {
        isPresented = false
        store.openComputer(id)
    }

    private func newComputer() {
        isPresented = false
        store.showCreateComputerPanel = true
    }
}

/// The last row of the switcher: it opens the panel that makes a computer.
private struct SwitcherNewRow: View {
    let highlighted: Bool
    let palette: Palette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    // As wide as a computer's state mark, so the names share one edge.
                    .frame(width: 6)
                    .accessibilityHidden(true)
                Text("New computer…")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                KbdBadge(text: "⌘N", palette: palette)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
        }
        .buttonStyle(ShellRowStyle(palette: palette, hovered: isHovered, selected: highlighted))
        .focusable(false)
        .onHover { isHovered = $0 }
    }
}

private struct SwitcherRow: View {
    let entry: ComputerTreeEntry
    let alert: ComputerAlert?
    let isCurrent: Bool
    let highlighted: Bool
    let palette: Palette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ComputerStatusMark(status: entry.computer.state, palette: palette)
                Text(entry.computer.name)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let alert {
                    AlertDot(alert: alert, palette: palette)
                }
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .opacity(isCurrent ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.leading, 8 + CGFloat(entry.depth) * 16)
            .padding(.trailing, 8)
            .frame(height: 28)
        }
        .buttonStyle(ShellRowStyle(palette: palette, hovered: isHovered, selected: highlighted))
        .focusable(false)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

// MARK: - Rows and floating panels

/// The surface of a row that is a button: a 6pt hover fill, a stronger fill while pressed or
/// selected, and the family's focus ring. The row owns its hover state and passes it in, so that
/// a control laid over the row keeps it lit.
private struct ShellRowStyle: ButtonStyle {
    let palette: Palette
    var hovered: Bool = false
    var selected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ShellRowBody(configuration: configuration, palette: palette, hovered: hovered, selected: selected)
    }
}

private struct ShellRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let hovered: Bool
    let selected: Bool

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(fill))
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .contentShape(shape)
            .animation(Motion.hover, value: hovered)
    }

    private var fill: Color {
        if configuration.isPressed || selected { return palette.activeFill }
        return hovered ? palette.hover : .clear
    }
}

/// Holds the keyboard focus for a panel that has no field to put it in, so that the key handlers
/// of the views around it run. It sits beside the panel's controls and never around them: a
/// control lights its focus ring when the nearest focusable view above it has the focus.
struct KeyFocusSink: View {
    let focus: FocusState<Bool>.Binding

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .focusable()
            .focusEffectDisabled()
            .focused(focus)
            .accessibilityHidden(true)
    }
}

/// A dimmed backdrop with one panel on it. The panel hangs a fifth of the way down the window,
/// so its top edge stays put while its height changes. A click on the backdrop dismisses.
struct FloatingPanelLayer<Panel: View>: View {
    let palette: Palette
    let width: CGFloat
    let onDismiss: () -> Void
    @ViewBuilder let panel: Panel

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                Color.black.opacity(palette.isDark ? 0.45 : 0.20)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onDismiss)

                panel
                    .frame(width: min(width, max(proxy.size.width - 32, 0)))
                    .siloFloatingPanel(palette)
                    .padding(.top, (proxy.size.height * 0.2).rounded())
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
    }
}

// MARK: - New computer panel

private extension BoundaryPosture {
    /// What a computer on this network can reach, in one line.
    var reachText: String {
        switch self {
        case .open: "The computer can reach any host."
        case .limited: "The computer can reach only the hosts you allow."
        case .closed: "The computer has no network."
        }
    }
}

/// The panel that makes a computer from scratch: its name and the network it starts on. Once
/// made, the computer shows as a lane of its own on the timeline of Overview.
private struct CreateComputerPanelOverlay: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    @State private var name = ""
    @State private var posture: BoundaryPosture = .limited
    /// Goes up each time the name field has to take the keyboard back. The field is made
    /// again then, and a field that appears takes the keyboard.
    @State private var fieldFocusRound = 0

    private static let width: CGFloat = 440
    private static let nameRule = "Start with a letter or digit. Use letters, digits, -, _, or ."

    private var cleanName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCreate: Bool {
        store.canCreateComputer(name: name)
    }

    /// Why the name as typed is turned down. `nil` for no name yet, and for one that is fine.
    private var nameProblem: String? {
        let clean = cleanName
        guard !clean.isEmpty, !canCreate else { return nil }
        let wanted = clean.lowercased()
        if store.computers.contains(where: { $0.id.lowercased() == wanted || $0.name.lowercased() == wanted }) {
            return "A computer is already named \(clean)."
        }
        if store.droppedComputers.contains(where: { $0.id.lowercased() == wanted || $0.name.lowercased() == wanted }) {
            return "A computer in the bin already uses \(clean)."
        }
        if clean.count > 40 { return "A name is at most 40 characters." }
        return Self.nameRule
    }

    var body: some View {
        FloatingPanelLayer(palette: palette, width: Self.width, onDismiss: close) {
            VStack(alignment: .leading, spacing: 0) {
                header
                Hairline(color: palette.line)
                form
                Hairline(color: palette.line)
                footer
            }
            .onKeyPress(.escape) {
                close()
                return .handled
            }
        }
        .onChange(of: store.showCommandPalette) { _, open in
            // Quick jump opened over the panel and took the keyboard; the name takes it back.
            if !open { fieldFocusRound += 1 }
        }
        .onExitCommand(perform: close)
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 2) {
            Text("New computer")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark")
            }
            .actionButton(palette, .ghost, iconOnly: true)
            .help("Close (esc)")
            .accessibilityLabel("Close")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 44)
    }

    private var form: some View {
        let problem = nameProblem

        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                CapsLabel(text: "Name", palette: palette)
                SiloTextField(
                    placeholder: "api-worker", text: $name, palette: palette,
                    monospaced: true, focusOnAppear: true, onSubmit: create
                )
                .id(fieldFocusRound)
                Text(verbatim: problem ?? Self.nameRule)
                    .font(.silo(.caption))
                    .foregroundStyle(problem == nil ? palette.ink3 : palette.crimsonText)
                    .lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 6) {
                CapsLabel(text: "Network", palette: palette)
                SlidingControl(
                    options: BoundaryPosture.allCases,
                    selection: $posture,
                    label: { $0.rawValue },
                    palette: palette
                )
                Text(posture.reachText)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button("Cancel", action: close)
                .actionButton(palette, .subtle)
            Button("Create computer", action: create)
                .actionButton(palette, .primary)
                .disabled(!canCreate)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    // MARK: Actions

    /// Makes the computer and shows the timeline of Overview, where its lane appears. The
    /// store closes the panel.
    private func create() {
        guard canCreate, store.createComputer(name: name, posture: posture) != nil else { return }
        store.openOverview(.timeline)
    }

    private func close() {
        store.showCreateComputerPanel = false
    }
}

// MARK: - Jump panel (⌘K)

private struct QuickCommand: Identifiable {
    /// Stays the same from one render to the next, so the list keeps its rows.
    let id: String
    let title: String
    let symbol: String
    var shortcut: String? = nil
    /// Offered only once the owner types.
    var searchOnly: Bool = false
    let run: @MainActor () -> Void
}

private struct QuickCommandOverlay: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let systemScheme: ColorScheme

    @State private var query = ""
    @State private var cursor = 0
    /// Where the pointer last was. A row takes the cursor only when the pointer itself moves,
    /// not when the list scrolls under it.
    @State private var pointer: CGPoint? = nil
    @FocusState private var fieldFocused: Bool

    private static let rowHeight: CGFloat = 36
    private static let visibleRows = 8
    private static let listPadding: CGFloat = 6

    var body: some View {
        let commands = matches
        let selected = min(cursor, max(commands.count - 1, 0))

        FloatingPanelLayer(palette: palette, width: 600, onDismiss: close) {
            VStack(spacing: 0) {
                field
                Hairline(color: palette.line)
                results(commands, selected: selected)
            }
        }
        .onAppear { fieldFocused = true }
        .onChange(of: query) { cursor = 0 }
        .onExitCommand(perform: close)
    }

    // MARK: Parts

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)

            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Jump to a receipt, computer, or action…")
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($fieldFocused)
                    .onSubmit(runSelected)
                    .onKeyPress(.downArrow) {
                        moveCursor(1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveCursor(-1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                    .accessibilityLabel("Jump to a receipt, computer, or action")
            }
            .font(.silo(.title))

            KbdBadge(text: "esc", palette: palette)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    @ViewBuilder
    private func results(_ commands: [QuickCommand], selected: Int) -> some View {
        if commands.isEmpty {
            Text("No matching commands.")
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: Self.rowHeight + 2 * Self.listPadding)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(commands.enumerated()), id: \.element.id) { index, command in
                            QuickCommandRow(command: command, selected: index == selected, palette: palette) {
                                run(command)
                            }
                            .id(command.id)
                            .onContinuousHover(coordinateSpace: .global) { phase in
                                if case .active(let point) = phase { pointerMoved(to: point, over: index) }
                            }
                        }
                    }
                    .padding(Self.listPadding)
                }
                // The arrow keys bring the selected row into view; a scroll bar that takes room
                // would leave the rows off centre.
                .scrollIndicators(.never)
                .frame(height: CGFloat(min(commands.count, Self.visibleRows)) * Self.rowHeight + 2 * Self.listPadding)
                .onChange(of: selected) {
                    if commands.indices.contains(selected) { scroller.scrollTo(commands[selected].id) }
                }
            }
        }
    }

    // MARK: Commands

    private var matches: [QuickCommand] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        let all = commands()
        guard !words.isEmpty else { return all.filter { !$0.searchOnly } }
        return all.filter { command in
            let title = command.title.lowercased()
            return words.allSatisfy { title.contains($0) }
        }
    }

    /// Every command, in the order the list shows them. With nothing typed the list offers the
    /// asks that wait for the owner, the two modes of Overview, the flagged receipts, the
    /// receipt a copy would take, every computer, and the actions on the computer the window
    /// shows; typing reaches every receipt and the actions on every computer.
    private func commands() -> [QuickCommand] {
        let store = store
        var out: [QuickCommand] = []

        // An ask is named by the computer, the command that asked and the host it wants to open.
        for link in store.openLinkAsks {
            let ask = "\(link.computer) · \(link.command) · \(link.host)"
            out.append(QuickCommand(
                id: "open-link-\(link.id.uuidString)", title: "Open in browser: \(ask)", symbol: "globe"
            ) {
                store.decideLink(link.id, decision: .allowed)
            })
            out.append(QuickCommand(
                id: "deny-link-\(link.id.uuidString)", title: "Deny link: \(ask)", symbol: "xmark.circle"
            ) {
                store.decideLink(link.id, decision: .denied)
            })
        }

        out.append(QuickCommand(id: "overview-timeline", title: "Overview: Timeline", symbol: "timeline.selection", shortcut: "⌘1") {
            store.openOverview(.timeline)
        })
        out.append(QuickCommand(id: "overview-history", title: "Overview: History", symbol: "clock.arrow.circlepath") {
            store.openOverview(.history)
        })

        // The flagged receipts come first and are always offered. One that sits on a fork is
        // followed by the receipt of the fork as a whole, from the checkpoint it was forked from
        // (`dev-box #40 → try-bun #46`). With none flagged, the receipt in focus is offered. The
        // others are found by typing.
        let focus = store.spanInFocus
        let flagged = store.flaggedSpans()
        let wholeForks = store.computerTree
            .compactMap { store.forkSpanRef(for: $0.id) }
            .map { store.spanLedger(for: $0) }
        let others = store.computers
            .flatMap { store.spans(for: $0.id) }
            .sorted { $0.ref.toID > $1.ref.toID }

        var listed: Set<SpanRef> = []
        func offer(_ ledger: SpanLedger, searchOnly: Bool) {
            let ref = ledger.ref
            guard listed.insert(ref).inserted else { return }
            out.append(QuickCommand(
                id: "open-receipt-\(ref.computerID)-\(ref.rangeText)",
                title: "Open receipt \(ledger.title)",
                symbol: "doc.text.magnifyingglass",
                searchOnly: searchOnly
            ) {
                store.openReceipt(ref)
            })
        }
        for ledger in flagged {
            offer(ledger, searchOnly: false)
            if let whole = wholeForks.first(where: { $0.ref.computerID == ledger.ref.computerID }) {
                offer(whole, searchOnly: false)
            }
        }
        for ledger in wholeForks + others {
            offer(ledger, searchOnly: !(flagged.isEmpty && ledger.ref == focus?.ref))
        }
        if let focus {
            out.append(QuickCommand(
                id: "copy-receipt",
                title: "Copy receipt \(focus.title) as Markdown",
                symbol: "doc.on.doc",
                shortcut: "⇧⌘C"
            ) {
                store.copySpanMarkdown(focus)
            })
        }

        let tree = store.computerTree
        for (index, entry) in tree.enumerated() {
            let computer = entry.computer
            out.append(QuickCommand(
                id: "open-computer-\(computer.id)",
                title: "Open \(computer.name)",
                symbol: "desktopcomputer",
                // ⌘2 to ⌘4 reach the first three; ⌘5 is Secrets.
                shortcut: index < 3 ? "⌘\(index + 2)" : nil
            ) {
                store.openComputer(computer.id)
            })
        }
        out.append(QuickCommand(id: "new-computer", title: "New computer…", symbol: "plus", shortcut: "⌘N") {
            store.showCreateComputerPanel = true
        })

        // No computer comes before another: the actions on one are offered for the computer
        // the window shows, and found by typing for the others.
        let activeID = store.activeComputerID
        for entry in tree {
            let computer = entry.computer
            let searchOnly = computer.id != activeID
            out.append(QuickCommand(
                id: "save-checkpoint-\(computer.id)", title: "Save checkpoint on \(computer.name)",
                symbol: "smallcircle.filled.circle", searchOnly: searchOnly
            ) {
                store.saveCheckpoint(on: computer.id)
            })
            out.append(QuickCommand(
                id: "fork-\(computer.id)", title: "Fork \(computer.name)", symbol: "arrow.triangle.branch",
                searchOnly: searchOnly
            ) {
                store.forkComputer(computer.id)
            })
            out.append(QuickCommand(
                id: "copy-ssh-\(computer.id)", title: "Copy SSH for \(computer.name)", symbol: "terminal",
                searchOnly: searchOnly
            ) {
                store.copy(computer.sshCommand, toastMessage: "Copied SSH for \(computer.name)")
            })
        }

        out.append(QuickCommand(
            id: "audit",
            title: store.auditExtensionEnabled ? "Turn Audit extension off" : "Turn Audit extension on",
            symbol: "diamond"
        ) {
            store.toggleAuditExtension()
        })
        out.append(QuickCommand(id: "secrets", title: "Secrets", symbol: "key.horizontal", shortcut: "⌘5") {
            store.showSecretsPanel = true
        })
        let systemScheme = systemScheme
        out.append(QuickCommand(id: "appearance", title: "Switch appearance", symbol: "circle.lefthalf.filled") {
            store.toggleAppearance(currentSystem: systemScheme)
        })
        return out
    }

    // MARK: Actions

    // The field keeps the key handlers of the render in which its text last changed. So these
    // two take nothing from a render: they read the query and the cursor when the key is pressed.

    private func moveCursor(_ step: Int) {
        let last = matches.count - 1
        guard last >= 0 else { return }
        cursor = min(max(min(cursor, last) + step, 0), last)
    }

    private func runSelected() {
        let commands = matches
        guard !commands.isEmpty else { return }
        run(commands[min(cursor, commands.count - 1)])
    }

    private func run(_ command: QuickCommand) {
        store.showCommandPalette = false
        command.run()
    }

    private func close() {
        store.showCommandPalette = false
    }

    private func pointerMoved(to point: CGPoint, over index: Int) {
        guard let last = pointer else {
            // The first report says only where the pointer rests.
            pointer = point
            return
        }
        guard point != last else { return }
        pointer = point
        cursor = index
    }
}

private struct QuickCommandRow: View {
    let command: QuickCommand
    let selected: Bool
    let palette: Palette
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: command.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(command.title)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let shortcut = command.shortcut {
                    KbdBadge(text: shortcut, palette: palette)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
        }
        .buttonStyle(ShellRowStyle(palette: palette, selected: selected))
        // Typing stays in the field.
        .focusable(false)
    }
}

// MARK: - Toast

private struct ToastView: View {
    let toast: ToastItem
    let palette: Palette
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(toast.message)
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
            if toast.undo != nil {
                Button("Undo", action: onUndo)
                    .actionButton(palette, .subtle, compact: true)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, toast.undo == nil ? 14 : 7)
        .frame(height: 36)
        .siloFloatingPanel(palette)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Menu bar

/// The panel under the menu bar item: the asks that wait for the owner, answerable without the
/// window, then every computer with the actions that need no window either, and the two modes
/// of Overview.
struct MenuBarDeck: View {
    @ObservedObject var store: SiloStore

    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.openWindow) private var openWindow

    private static let limit = 3
    private static let computerLimit = 6

    var body: some View {
        let scheme = store.colorSchemeChoice ?? systemScheme
        let palette = Palette(scheme: scheme)
        let asks = store.openLinkAsks
        let tree = store.computerTree

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if asks.isEmpty {
                    Text("Nothing waits for you.")
                        .font(.silo(.body))
                        .foregroundStyle(palette.ink2)
                }
                ForEach(asks.prefix(Self.limit)) { link in
                    DeckAskRow(link: link, palette: palette) { decision in
                        store.decideLink(link.id, decision: decision)
                    }
                }
                if asks.count > Self.limit {
                    Text(verbatim: "and \(asks.count - Self.limit) more")
                        .font(.silo(.label))
                        .foregroundStyle(palette.ink2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)

            if !tree.isEmpty {
                Hairline(color: palette.line)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tree.prefix(Self.computerLimit))) { entry in
                        DeckComputerRow(
                            store: store, entry: entry, alert: store.computerAlert(entry.id), palette: palette
                        ) {
                            store.openComputer(entry.id)
                            bringWindowForward()
                        }
                    }
                    if tree.count > Self.computerLimit {
                        Text(verbatim: "and \(tree.count - Self.computerLimit) more")
                            .font(.silo(.label))
                            .foregroundStyle(palette.ink2)
                            .frame(height: Metrics.regularHeight)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 6)
                .padding(.vertical, 4)
            }

            Hairline(color: palette.line)

            HStack(spacing: 4) {
                Button("Overview") {
                    store.openOverview(.timeline)
                    bringWindowForward()
                }
                .actionButton(palette, .ghost, compact: true)
                Button("History") {
                    store.openOverview(.history)
                    bringWindowForward()
                }
                .actionButton(palette, .ghost, compact: true)
                Spacer(minLength: 8)
                Button("Open Silo", action: bringWindowForward)
                    .actionButton(palette, .ghost, compact: true)
            }
            .padding(6)
        }
        .frame(width: 340)
        .background(palette.elevated)
        .environment(\.colorScheme, scheme)
    }

    /// Shows the window that is there, and opens one only when it was closed.
    private func bringWindowForward() {
        if let window = SiloMainWindow.current, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: SiloMainWindow.sceneID)
        }
        NSApp.activate()
    }
}

/// An ask in the menu bar panel, in the words Overview uses: which command on which computer
/// wants what, what opening the link does, and the two answers.
private struct DeckAskRow: View {
    let link: BrowserLinkAsk
    let palette: Palette
    let decide: (BrowserLinkAsk.Decision) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    SiloBadge(text: link.computer, palette: palette)
                    Text(verbatim: link.command)
                        .font(.siloMono(.label, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(verbatim: link.actionSummary)
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: link.callbackSummary)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    Button("Deny") { decide(.denied) }
                        .actionButton(palette, .subtle, compact: true)
                    Button("Open in browser") { decide(.allowed) }
                        .actionButton(palette, .attention, compact: true)
                }
                .padding(.top, 4)
            }
        }
        // The bar is as tall as the text beside it.
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// One computer in the menu bar panel: its state, its name, and what can be done to it from
/// here.
private struct DeckComputerRow: View {
    @ObservedObject var store: SiloStore
    let entry: ComputerTreeEntry
    let alert: ComputerAlert?
    let palette: Palette
    let openWindow: () -> Void

    var body: some View {
        let computer = entry.computer

        HStack(spacing: 2) {
            HStack(spacing: 8) {
                ComputerStatusMark(status: computer.state, palette: palette)
                Text(verbatim: computer.name)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let alert {
                    AlertDot(alert: alert, palette: palette)
                }
            }
            .padding(.leading, CGFloat(entry.depth) * 12)
            Spacer(minLength: 8)
            action("plus", "Save checkpoint") {
                store.saveCheckpoint(on: computer.id)
            }
            action("arrow.triangle.branch", "Fork computer") {
                store.forkComputer(computer.id)
            }
            action("terminal", "Copy SSH command") {
                store.copy(computer.sshCommand, toastMessage: "Copied SSH for \(computer.name)")
            }
            action("macwindow", "Open in window", perform: openWindow)
        }
        .frame(height: Metrics.regularHeight)
    }

    private func action(_ symbol: String, _ help: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
        }
        .actionButton(palette, .ghost, compact: true, iconOnly: true)
        .help(help)
        .accessibilityLabel(help)
    }
}
