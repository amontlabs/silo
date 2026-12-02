import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Shell state

/// The floating panels of the window. One shows at a time.
enum ShellPanel: Hashable, Sendable {
    case newComputer
    case secrets
    case jumpTo
}

/// What floats over the stage: nothing, the list of every computer, or one panel. One value
/// holds it, so a panel and the list can never show together.
enum ShellOverlay: Equatable, Sendable {
    case none
    /// The list of every computer, hung under the top bar's overflow pill.
    case switcher
    case panel(ShellPanel)
}

/// What the window shows over its stage. The menu commands, the menu bar panel and the window
/// share one, so each can open a panel. Every change goes through one of its methods, each
/// traced.
@MainActor @Observable
final class ShellState {
    private(set) var overlay: ShellOverlay = .none
    /// Where the overflow pill is, in the shell's coordinate space.
    var switcherAnchor: CGRect = .zero

    /// The panel that shows, if one does.
    var panel: ShellPanel? {
        if case .panel(let panel) = overlay { return panel }
        return nil
    }

    /// Whether the list of every computer shows.
    var showsSwitcher: Bool { overlay == .switcher }

    /// Shows `panel`, in place of whatever showed.
    func open(_ panel: ShellPanel) {
        set(.panel(panel), "shell.open")
    }

    /// Shows `panel`, or closes it when it is the one that shows.
    func toggle(_ panel: ShellPanel) {
        set(self.panel == panel ? .none : .panel(panel), "shell.toggle")
    }

    /// Shows the list of every computer, in place of whatever showed.
    func openSwitcher() {
        set(.switcher, "shell.openSwitcher")
    }

    /// Shows the list of every computer, or closes it when it shows.
    func toggleSwitcher() {
        set(showsSwitcher ? .none : .switcher, "shell.toggleSwitcher")
    }

    /// Closes whatever shows: a panel or the list.
    func close() {
        set(.none, "shell.close")
    }

    /// Closes `panel` if it is the one that shows, and nothing else: a panel that closes itself
    /// late never closes another that opened since.
    func close(_ panel: ShellPanel) {
        guard self.panel == panel else { return }
        set(.none, "shell.closePanel")
    }

    /// Closes the list of every computer if it shows, and nothing else.
    func closeSwitcher() {
        guard showsSwitcher else { return }
        set(.none, "shell.closeSwitcher")
    }

    private func set(_ next: ShellOverlay, _ name: String) {
        let before = overlay
        overlay = next
        if case .panel(let was) = before, next != .panel(was) { Self.releaseDismissedPanelFocus() }
        AppKitTracerBridge.shared.noteShellChanged(name, before: before, shell: self)
    }

    /// Moves keyboard focus off an in-window text field or a non-live responder when a modal panel
    /// closes or changes, so AppKit never leaves `firstResponder` stranded on a dismissing field
    /// editor while leaving an open child popover outside the panel intact.
    static func releaseDismissedPanelFocus(in window: NSWindow? = SiloMainWindow.current) {
        guard let window, let responder = window.firstResponder as? NSView,
              responder !== window.contentView
        else { return }
        let inWindowText = responder.window === window && (responder is NSTextView || responder is NSTextField)
        guard inWindowText || !Self.responderStatus(responder, in: window, requireVisibleChild: window.isVisible).isLive
        else { return }
        if !window.makeFirstResponder(window.contentView) {
            window.makeFirstResponder(nil)
        }
    }

    /// Clears `firstResponder` only when it is already hidden or detached from `window`, safe to
    /// call when an outgoing panel finishes fading out after another panel may already have opened.
    static func releaseOrphanedResponder(in window: NSWindow? = SiloMainWindow.current) {
        guard let window, let responder = window.firstResponder as? NSView,
              responder !== window.contentView,
              !Self.responderStatus(responder, in: window, requireVisibleChild: window.isVisible).isLive
        else { return }
        if !window.makeFirstResponder(window.contentView) {
            window.makeFirstResponder(nil)
        }
    }

    /// Where `firstResponder` lives relative to `window`.
    struct ResponderStatus {
        let isLive: Bool
        let isChildWindow: Bool
        let allChildWindowsVisible: Bool
    }

    /// Checks whether `view` is visible and belongs to `window` or a chain of attached child
    /// windows (such as an open `NSPopover`'s `_NSPopoverWindow`, whose focused view macOS exposes
    /// on the parent window's `firstResponder`). Sheets attach via `sheetParent`, not `parent`, so
    /// they are excluded. When `requireVisibleChild` is true (i.e. `window` itself is shown; a
    /// miniaturised window hides its children too), every child window on the chain to `window`
    /// must be visible.
    static func responderStatus(_ view: NSView, in window: NSWindow, requireVisibleChild: Bool) -> ResponderStatus {
        guard let responderWindow = view.window else {
            return ResponderStatus(isLive: false, isChildWindow: false, allChildWindowsVisible: false)
        }
        let hidden = view.isHiddenOrHasHiddenAncestor
        if responderWindow === window {
            return ResponderStatus(isLive: !hidden, isChildWindow: false, allChildWindowsVisible: true)
        }
        var current: NSWindow? = responderWindow
        var allVisible = true
        var hops = 0
        while let w = current, hops < 32 {
            if w === window {
                let live = !hidden && (!requireVisibleChild || allVisible)
                return ResponderStatus(isLive: live, isChildWindow: true, allChildWindowsVisible: allVisible)
            }
            if !w.isVisible { allVisible = false }
            current = w.parent
            hops += 1
        }
        return ResponderStatus(isLive: false, isChildWindow: false, allChildWindowsVisible: false)
    }
}

/// The coordinate space of the whole window, below the title bar's safe area.
enum ShellSpace {
    static let name = "silo.shell"
}

// MARK: - What the shell reads from the store

extension SiloStore {
    /// The computer the window shows, if it shows one.
    var activeComputerId: UInt64? {
        if case .computer(let id) = activeView { return id }
        return nil
    }

    /// Every computer, in the order of the top bar's tabs. All computers are peers
    /// (`computers-are-peers`): each has a tab, and none comes first by right.
    var peerComputers: [ComputerRow] {
        guard let p = projection else { return [] }
        let byId = Dictionary(p.computers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UInt64>()
        var out = peerTabOrder.compactMap { id -> ComputerRow? in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
        for c in p.computers where seen.insert(c.id).inserted { out.append(c) }
        return out
    }

    /// The browser links that wait for the owner on one computer.
    func pendingLinks(computer id: UInt64) -> [LinkRow] {
        projection?.links.filter { $0.computer == id } ?? []
    }

    /// The mark of the connection to the engine.
    var connectionMark: EngineConnection {
        switch connectionState {
        case .live: .connected
        case .syncing, .resyncing: .connecting
        case .disconnected: .disconnected
        }
    }

    /// The name of a computer the engine's state holds or held in this history.
    func computerName(_ id: UInt64) -> String? {
        projection?.computer(id)?.name ?? observedComputerNames[id]
    }
}

// MARK: - Root

/// The window: a 40pt top bar over the stage. Banners about the connection sit under the bar;
/// the list of computers, the floating panels and the notices float above everything, in that
/// order.
///
/// The stage is one of two slots: Overview, or the workspace of the computer the window shows.
struct RootShellView<OverviewContent: View, WorkspaceContent: View>: View {
    let store: SiloStore
    let shell: ShellState
    private let overview: (_ onOpenNewComputer: @escaping () -> Void) -> OverviewContent
    private let workspace: (_ computerId: UInt64, _ onOpenSecrets: @escaping () -> Void) -> WorkspaceContent

    @State private var isFullScreen = false
    /// Where the traffic lights end, as the window reports it.
    @State private var leadingChromeInset = TopBar.defaultLeadingInset
    @Environment(\.palette) private var palette

    init(
        store: SiloStore,
        shell: ShellState,
        @ViewBuilder overview: @escaping (_ onOpenNewComputer: @escaping () -> Void) -> OverviewContent,
        @ViewBuilder workspace: @escaping (_ computerId: UInt64, _ onOpenSecrets: @escaping () -> Void) -> WorkspaceContent
    ) {
        self.store = store
        self.shell = shell
        self.overview = overview
        self.workspace = workspace
    }

    var body: some View {
        VStack(spacing: 0) {
            TopBar(store: store, shell: shell, isFullScreen: isFullScreen, leadingChromeInset: leadingChromeInset)
            Hairline()
            ShellBanners(store: store)
            stage
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The bar stays at the top and the window keeps its size whatever the stage draws.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
        .coordinateSpace(name: ShellSpace.name)
        // Each layer animates only itself: an animation on the whole window would carry every
        // open and close through the stage and the top bar too.
        .overlay(alignment: .topLeading) {
            // The layer that fades out stays in the tree for a moment. `PanelFade` makes that
            // copy take no clicks from the moment the list closes, so the top bar answers at
            // once, even if the list opens again while the old copy is still going.
            ZStack(alignment: .topLeading) {
                if shell.showsSwitcher {
                    PeerSwitcherLayer(store: store, shell: shell)
                        .transition(PanelFade())
                }
            }
            .siloAnimation(Motion.hover, value: shell.showsSwitcher)
        }
        .overlay {
            // The same for a panel: each one fades on its own, so its backdrop never catches a
            // click while it fades out, whatever opens next.
            ZStack {
                panelLayer
            }
            .siloAnimation(Motion.select, value: shell.panel)
        }
        .overlay(alignment: .bottomTrailing) {
            ToastOverlay(store: store)
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowChrome(isFullScreen: $isFullScreen, leadingChromeInset: $leadingChromeInset))
        .environment(\.shellEscape, handleEscape)
        .onExitCommand { handleEscape() }
        // Watches the keyboard from the window's first moment, so its first Tab shows the ring.
        .onAppear { KeyboardFocusTracker.shared.install() }
        .onChange(of: store.peerTabOrder) { _, order in
            // A computer that is gone has no workspace to show.
            if let id = store.activeComputerId, !order.contains(id) {
                store.showOverview()
            }
        }
    }

    @ViewBuilder
    private var stage: some View {
        if store.projection == nil {
            WaitingForEngineView(store: store)
        } else {
            switch store.activeView {
            case .overview:
                overview { shell.open(.newComputer) }
            case .computer(let id):
                if store.projection?.computer(id) != nil {
                    workspace(id) { shell.open(.secrets) }
                        // Each computer's sheets, pickers and drafts are its own.
                        .id(id)
                } else {
                    overview { shell.open(.newComputer) }
                }
            }
        }
    }

    @ViewBuilder
    private var panelLayer: some View {
        switch shell.panel {
        case .newComputer:
            NewComputerPanel(store: store) { shell.close(.newComputer) }
                .transition(PanelFade())
        case .secrets:
            SecretsPanel(store: store) { shell.close(.secrets) }
                .transition(PanelFade())
        case .jumpTo:
            JumpToPalette(store: store, shell: shell)
                .transition(PanelFade())
        case nil:
            EmptyView()
        }
    }

    /// Escape closes what is on top, one thing per press: a panel, the list of computers, then
    /// the receipt the open computer is scoped to.
    private func handleEscape() {
        let before = shell.overlay
        if before != .none {
            shell.close()
        } else if let id = store.activeComputerId, !store.scope(of: id).isLive {
            store.returnToLive(computer: id)
        }
        AppKitTracerBridge.shared.noteEscape("panel.escape", fields: [
            "before": before.traceName, "after": shell.overlay.traceName,
        ])
    }
}

private struct ShellEscapeKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable () -> Void = {}
}

extension EnvironmentValues {
    /// Escape that nothing inside the stage claimed: closes the top overlay, or returns a
    /// receipt to Live.
    var shellEscape: @MainActor @Sendable () -> Void {
        get { self[ShellEscapeKey.self] }
        set { self[ShellEscapeKey.self] = newValue }
    }
}

// MARK: - Top bar

private struct TopBar: View {
    let store: SiloStore
    let shell: ShellState
    let isFullScreen: Bool
    /// Where the traffic lights end, with a gap after them. Full screen has none.
    let leadingChromeInset: CGFloat

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static let height: CGFloat = 40

    /// Where the traffic lights end under a compact toolbar until the window has measured them.
    nonisolated static var defaultLeadingInset: CGFloat {
        if #available(macOS 26, *) { return 76 }
        return 72
    }

    private var usesGlass: Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast)
    }

    var body: some View {
        bar
            .padding(.trailing, 10)
            .frame(height: Self.height)
            .background(WindowDragHandle())
            .background(palette.plane)
            .siloAnimation(Motion.select, value: isFullScreen)
            // One element that contains the bar's controls, so its identifier is not passed down.
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(SiloAccessibilityID.topBar)
            .accessibilityLabel("Top bar")
    }

    /// On macOS 26 the bar's two groups of controls are islands of glass, drawn together by one
    /// container. The empty bar between them stays plain.
    @ViewBuilder
    private var bar: some View {
        if #available(macOS 26, *), usesGlass {
            GlassEffectContainer(spacing: 6) {
                row(glass: true)
            }
        } else {
            row(glass: false)
        }
    }

    private func row(glass: Bool) -> some View {
        HStack(spacing: 0) {
            if !isFullScreen {
                Color.clear
                    .frame(width: leadingChromeInset)
                    .allowsHitTesting(false)
            }
            // The strip inside is measured before the spacer, so it gives up its full form only
            // when the bar is out of room.
            navigation
                .modifier(TopBarIsland(enabled: glass))
                .padding(.leading, isFullScreen ? 12 : 0)
                .layoutPriority(1)
            Spacer(minLength: 16)
            trailingControls
                .modifier(TopBarIsland(enabled: glass))
        }
    }

    private var navigation: some View {
        HStack(spacing: 0) {
            OverviewPill(store: store, shell: shell)
                .tracedTopBarFrame(SiloAccessibilityID.topBarOverview)
            Hairline(color: palette.lineStrong, vertical: true)
                .frame(height: 16)
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            PeerTabStrip(store: store, shell: shell)
                .layoutPriority(1)
        }
    }

    private var trailingControls: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "plus", title: "New computer (⌘N)", isOn: shell.panel == .newComputer) {
                shell.toggle(.newComputer)
            }
            .accessibilityIdentifier(SiloAccessibilityID.topBarNewComputer)
            .tracedTopBarFrame(SiloAccessibilityID.topBarNewComputer)
            SecretsButton(store: store, shell: shell)
                .tracedTopBarFrame(SiloAccessibilityID.topBarSecrets)
            JumpToButton(isOn: shell.panel == .jumpTo) {
                shell.toggle(.jumpTo)
            }
            .tracedTopBarFrame(SiloAccessibilityID.topBarJumpTo)
            .padding(.leading, 4)
            ConnectionButton(store: store)
                .tracedTopBarFrame(SiloAccessibilityID.topBarConnection)
        }
    }
}

/// The Overview pill. Its amber count is of the browser links that wait for the owner; it is
/// there only while one waits.
private struct OverviewPill: View {
    let store: SiloStore
    let shell: ShellState

    var body: some View {
        let waiting = store.projection?.links.count ?? 0

        Button {
            shell.closeSwitcher()
            store.showOverview()
        } label: {
            HStack(spacing: 6) {
                Text("Overview")
                if waiting > 0 {
                    StatusBadge(text: "\(waiting)", tone: .attention, filled: true)
                        .transition(.opacity)
                }
            }
        }
        .buttonStyle(TopBarPillStyle(active: store.activeView == .overview))
        .focusEffectDisabled()
        .siloAnimation(Motion.hover, value: waiting > 0)
        .help("Overview (⌘1)")
        .accessibilityLabel("Overview")
        .accessibilityValue(waiting == 1 ? "1 link waits for you" : waiting > 1 ? "\(waiting) links wait for you" : "")
        .accessibilityIdentifier(SiloAccessibilityID.topBarOverview)
    }
}

/// The key button. It shows how many secrets Silo holds, when it holds any.
private struct SecretsButton: View {
    let store: SiloStore
    let shell: ShellState

    var body: some View {
        let count = store.projection?.secrets.count ?? 0

        Button {
            shell.toggle(.secrets)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 13, weight: .medium))
                    .accessibilityHidden(true)
                if count > 0 {
                    Text("\(count)")
                        .font(.siloMono(.small, weight: .medium))
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, count > 0 ? -4 : 0)
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, iconOnly: count == 0, isOn: shell.panel == .secrets))
        .focusEffectDisabled()
        .help("Secrets (⌘5)")
        .accessibilityLabel("Secrets")
        .accessibilityValue(count > 0 ? "\(count)" : "")
        .accessibilityIdentifier(SiloAccessibilityID.topBarSecrets)
    }
}

/// Opens Jump to: a field look with its shortcut, so the shortcut is learned by seeing it.
private struct JumpToButton: View {
    var isOn: Bool
    let action: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .accessibilityHidden(true)
                Text("Jump to")
                    .font(.silo(.small))
                Spacer(minLength: 10)
                Keycap(text: "⌘K")
            }
        }
        .buttonStyle(JumpToButtonStyle(isOn: isOn))
        .focusEffectDisabled()
        .help("Jump to (⌘K)")
        .accessibilityLabel("Jump to")
        .accessibilityIdentifier(SiloAccessibilityID.topBarJumpTo)
    }
}

/// The look of the Jump to button. The style reads the keyboard focus, so its ring shows.
private struct JumpToButtonStyle: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View {
        JumpToButtonBody(configuration: configuration, isOn: isOn)
    }
}

private struct JumpToButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isOn: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let lit = hovering || isOn || configuration.isPressed

        configuration.label
            .foregroundStyle(lit ? palette.ink2 : palette.ink3)
            .lineLimit(1)
            .padding(.leading, 9)
            .padding(.trailing, 5)
            .frame(width: 132, height: 26)
            .background(shape.fill(lit ? palette.hover : palette.canvas.opacity(palette.isDark ? 0.6 : 0.9)))
            .overlay(shape.strokeBorder(lit ? palette.lineStrong : palette.line, lineWidth: 1 / max(displayScale, 1)))
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovering)
    }
}

/// The connection's mark. A click shows where the connection stands, the engine's status
/// when it is read, and a way to connect again now.
private struct ConnectionButton: View {
    let store: SiloStore

    @State private var showsDetails = false

    var body: some View {
        Button {
            showsDetails.toggle()
        } label: {
            ConnectionDot(connection: store.connectionMark)
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, iconOnly: true, isOn: showsDetails))
        .focusEffectDisabled()
        .help(store.connectionMark.title)
        .accessibilityLabel("Engine \(store.connectionMark.title.lowercased())")
        .accessibilityIdentifier(SiloAccessibilityID.topBarConnection)
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            ConnectionDetails(store: store)
        }
    }
}

/// What the connection button shows.
struct ConnectionDetails: View {
    let store: SiloStore

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// On macOS 26 a popover is glass of its own: an opaque fill would hide it.
    private var onGlass: Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ConnectionDot(connection: store.connectionMark)
                Text(store.connectionMark.title)
                    .font(.silo(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 0)
                if case .syncing = store.connectionState { BusySpinner(size: 10, color: palette.ink2) }
                if case .resyncing = store.connectionState { BusySpinner(size: 10, color: palette.ink2) }
            }
            Text(store.connectionState.userMessage)
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if store.connectionState.isLive, let status = store.engineStatus.value {
                Hairline()
                VStack(alignment: .leading, spacing: 4) {
                    detailRow("Event", "#\(status.eventSeq)")
                    detailRow("Recorder", "\(status.recorderState.title) · #\(status.recorderAckedSeq)")
                    detailRow("Computers", "\(status.computersCount)")
                }
            }
            if case .disconnected = store.connectionState {
                HStack {
                    Spacer(minLength: 0)
                    ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                        store.reconnectNow()
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 280, alignment: .leading)
        .background(onGlass ? Color.clear : palette.elevated)
        .task(id: store.epoch) {
            if store.connectionState.isLive { await store.loadEngineStatus() }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.silo(.small))
                .foregroundStyle(onGlass ? palette.ink2 : palette.ink3)
            Spacer(minLength: 8)
            Text(value)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink)
                .monospacedDigit()
        }
    }
}

extension RecorderState {
    var title: String {
        switch self {
        case .running: "Recording"
        case .behind: "Behind"
        case .stopped: "Stopped"
        }
    }
}

/// One group of the top bar's controls on calm, neutral glass, its corners concentric with the
/// pills inside. Off, the group draws nothing behind it.
private struct TopBarIsland: ViewModifier {
    let enabled: Bool

    @Environment(\.palette) private var palette

    private static let inset: CGFloat = 3

    func body(content: Content) -> some View {
        if #available(macOS 26, *), enabled {
            content
                .padding(Self.inset)
                .glassEffect(
                    .regular.tint(palette.glassControlTint),
                    in: RoundedRectangle(cornerRadius: Metrics.Radius.control + Self.inset, style: .continuous))
        } else {
            content
        }
    }
}

// MARK: - Top bar pills

/// A pill of the top bar: 28pt tall and one weight, so that selecting it never changes its width.
struct TopBarPillStyle: ButtonStyle {
    var active: Bool = false
    /// Picked up and being dragged.
    var lifted: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TopBarPillBody(configuration: configuration, active: active, lifted: lifted)
    }
}

private struct TopBarPillBody: View {
    let configuration: ButtonStyleConfiguration
    let active: Bool
    let lifted: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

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
                FocusRing(visible: isFocused, radius: Metrics.Radius.control)
            }
            .shadow(color: lifted ? .black.opacity(palette.isDark ? 0.35 : 0.14) : .clear, radius: 6, y: 2)
            .contentShape(shape)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovering)
            .siloAnimation(Motion.select, value: active)
    }

    private var fill: Color {
        if lifted { return palette.elevated }
        if configuration.isPressed { return palette.activeFill }
        if active { return appearsActive ? palette.activeFill : palette.inactiveActiveFill }
        return hovering ? palette.hover : .clear
    }
}

// MARK: - Banners and the wait for the engine

/// Bands under the top bar that say what the app does not know yet: the connection is not
/// live, or an action's outcome is unknown. They never block the window.
private struct ShellBanners: View {
    let store: SiloStore

    var body: some View {
        VStack(spacing: 0) {
            if store.projection != nil, !store.connectionState.isLive, !unknownSaysIt {
                ConnectionBanner(store: store)
                    .transition(.opacity)
            }
            if let first = unknown.first {
                // While disconnected nothing is being read, so nothing turns.
                ShellBanner(busy: store.connectionState.isConnected) {
                    Text(Self.unknownText(first, more: unknown.count - 1, store: store))
                }
                .transition(.opacity)
            }
        }
        .siloAnimation(Motion.select, value: store.connectionState)
        .siloAnimation(Motion.select, value: unknown.isEmpty)
    }

    private var unknown: [ActionUnderWay] {
        store.actions.underWay.filter(\.isUnknown)
    }

    /// A resync for an unknown outcome is already said by the band that names the action, so
    /// the connection band stays hidden while that band shows.
    private var unknownSaysIt: Bool {
        store.connectionState == .resyncing(reason: .outcomeUnknown) && !unknown.isEmpty
    }

    /// `Outcome unknown: Start on dev-box.`, naming the oldest such action and how many more.
    static func unknownText(_ action: ActionUnderWay, more: Int, store: SiloStore) -> String {
        var what = action.kind.title
        if let subject = action.key.subject { what += " \(subject)" }
        if let computer = action.key.computer {
            what += " on \(store.computerName(computer) ?? "computer \(computer)")"
        }
        let rest = more > 0 ? " and \(more) more" : ""
        return "Outcome unknown: \(what)\(rest). It shows here once the engine's state says how it ended."
    }
}

private struct ConnectionBanner: View {
    let store: SiloStore

    var body: some View {
        let disconnected = !store.connectionState.isConnected

        ShellBanner(busy: !disconnected, connection: disconnected ? .disconnected : nil) {
            Text(store.connectionState.userMessage)
        } trailing: {
            if disconnected {
                ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                    store.reconnectNow()
                }
            }
        }
    }
}

/// One band: a mark, one line of text, and an optional button.
private struct ShellBanner<Message: View, Trailing: View>: View {
    var busy: Bool
    var connection: EngineConnection?
    @ViewBuilder var message: Message
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Group {
                    if let connection {
                        ConnectionDot(connection: connection)
                    } else if busy {
                        BusySpinner(size: 11, color: palette.ink2)
                    }
                }
                .frame(width: 12)
                message
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                trailing
            }
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(palette.plane)
            Hairline()
        }
        .accessibilityElement(children: .contain)
    }
}

extension ShellBanner where Trailing == EmptyView {
    init(busy: Bool, connection: EngineConnection? = nil, @ViewBuilder message: () -> Message) {
        self.init(busy: busy, connection: connection, message: message) { EmptyView() }
    }
}

/// The stage before the engine's first state arrives.
private struct WaitingForEngineView: View {
    let store: SiloStore

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            SiloLogoMark(size: 40)
            switch store.connectionState {
            case .disconnected(let error):
                VStack(spacing: 6) {
                    if Self.engineNotRunning(error) {
                        Text("Silo is waiting for the engine.")
                            .font(.silo(.title, weight: .semibold))
                            .foregroundStyle(palette.ink)
                        Text("Start \(Text("silo-engine").font(.siloMono(.body))) to connect automatically.")
                            .font(.silo(.body))
                            .foregroundStyle(palette.ink2)
                    } else if let error {
                        // The engine is there but the connection cannot work as it is: what to do
                        // differs, so the reason is the headline.
                        Text(error.userMessage)
                            .font(.silo(.title, weight: .semibold))
                            .foregroundStyle(palette.ink)
                            .frame(maxWidth: 460)
                    }
                }
                .multilineTextAlignment(.center)
                ActionButton(title: "Reconnect now", symbol: "arrow.clockwise") {
                    store.reconnectNow()
                }
                .padding(.top, 4)
            case .syncing, .resyncing, .live:
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text(store.connectionState.userMessage)
                        .font(.silo(.body))
                        .foregroundStyle(palette.ink2)
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    /// No engine answered yet: nothing went wrong but its absence.
    static func engineNotRunning(_ error: SiloError?) -> Bool {
        guard let error else { return true }
        if case .failed(.engineUnreachable, _) = error { return true }
        return false
    }
}
