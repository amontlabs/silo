import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

/// The panel under the menu bar item: the connection, the browser links that wait for the
/// owner with their two answers, every computer with what can be done to it without the
/// window, and the way to the window.
struct MenuBarDeck: View {
    let store: SiloStore
    let shell: ShellState

    @Environment(\.openWindow) private var openWindow
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let width: CGFloat = 340
    private static let linkLimit = 4
    private static let computerLimit = 8

    var body: some View {
        let links = store.projection?.links ?? []
        let peers = store.peerComputers

        VStack(alignment: .leading, spacing: 0) {
            connection
            Hairline()

            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    SectionHeader("Waiting for you", color: palette.amberText)
                    ForEach(links.prefix(Self.linkLimit), id: \.id) { link in
                        DeckLinkRow(store: store, link: link)
                    }
                    if links.count > Self.linkLimit {
                        Button("\(links.count - Self.linkLimit) more in Overview") { openOverview() }
                            .buttonStyle(.plain)
                            .font(.silo(.small))
                            .foregroundStyle(palette.ink2)
                    }
                }
                .padding(12)
                Hairline()
            }

            computers(peers)
            Hairline()

            HStack(spacing: 4) {
                ActionButton(title: "Overview", role: .ghost, size: .compact) { openOverview() }
                Spacer(minLength: 8)
                ActionButton(title: "Open Silo", role: .ghost, size: .compact) {
                    SiloMainWindow.bringForward(openWindow)
                }
                ActionButton(title: "Quit Silo", role: .ghost, size: .compact) {
                    NSApp.terminate(nil)
                }
            }
            .padding(6)
        }
        .frame(width: Self.width)
        // On macOS 26 the menu bar window is glass of its own: an opaque fill would hide it.
        .background(usesSystemGlass ? Color.clear : palette.elevated)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(SiloAccessibilityID.menuBarDeck)
        .accessibilityLabel("Silo")
    }

    private var usesSystemGlass: Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast)
    }

    private var connection: some View {
        let disconnected: Bool = if case .disconnected = store.connectionState { true } else { false }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ConnectionDot(connection: store.connectionMark)
                Text(store.connectionMark.title)
                    .font(.silo(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                if disconnected {
                    ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", size: .compact) {
                        store.reconnectNow()
                    }
                } else if !store.connectionState.isLive {
                    BusySpinner(size: 10, color: palette.ink2)
                }
            }
            if !store.connectionState.isLive {
                Text(store.connectionState.userMessage)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private func computers(_ peers: [ComputerRow]) -> some View {
        if store.projection == nil {
            Text("Silo is waiting for the engine.")
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
                .padding(12)
        } else if peers.isEmpty {
            HStack {
                Text("No computers yet.")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                ActionButton(title: "New computer", symbol: "plus", size: .compact) {
                    SiloMainWindow.bringForward(openWindow)
                    shell.open(.newComputer)
                }
            }
            .padding(12)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(peers.prefix(Self.computerLimit), id: \.id) { computer in
                    DeckComputerRow(store: store, computer: computer) {
                        shell.close()
                        store.openComputer(computer.id)
                        SiloMainWindow.bringForward(openWindow)
                    }
                }
                if peers.count > Self.computerLimit {
                    Button("\(peers.count - Self.computerLimit) more in Overview") { openOverview() }
                        .buttonStyle(.plain)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .frame(height: Metrics.regularHeight)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.vertical, 4)
        }
    }

    private func openOverview() {
        shell.close()
        store.showOverview()
        SiloMainWindow.bringForward(openWindow)
    }
}

/// A browser link a program inside a computer asks to open, with its two answers. The answer
/// given stays busy until the engine's state drops the link, its action is resolved, or the state
/// is read again. A refused answer frees the row and says why under it, since the window that
/// shows notices may be closed.
private struct DeckLinkRow: View {
    let store: SiloStore
    let link: LinkRow

    private enum Choice: Equatable { case open, deny }

    @State private var choice: Choice?
    /// The call has returned and the row waits for the engine's state.
    @State private var returned = false
    /// The store's pending action the answer became, while it is pending.
    @State private var actionId: UInt64?
    @State private var mark: OverviewNoticeMark?
    /// The action's outcome was unknown at some point: how it ended is read from the engine's
    /// state, and no notice from that time says it was refused.
    @State private var wentUnknown = false
    /// Why the last answer did not go through.
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let computer = store.projection?.computer(link.computer)
        // The same check as Overview's, so a lookalike host is never shown as the host.
        let host = LinkHost.plain(of: link.url)
        let live = store.connectionState.isLive

        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusBadge(text: computer?.name ?? "Computer \(link.computer)")
                    if let host {
                        Text(verbatim: host)
                            .font(.siloMono(.small, weight: .medium))
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Text(verbatim: link.url)
                    .font(.siloMono(.small))
                    .foregroundStyle(host == nil ? palette.ink : palette.ink2)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(link.url)
                if let refusal {
                    Text(refusal)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Deny", size: .compact, isBusy: choice == .deny) { answer(.deny) }
                        .disabled(choice == .open || (choice == nil && !live))
                    ActionButton(title: "Open in browser", role: .amber, size: .compact, isBusy: choice == .open) {
                        answer(.open)
                    }
                    .disabled(choice == .deny || (choice == nil && !live))
                }
                .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        // The action the answer became is resolved, whatever its outcome: a link still there can
        // be answered again, and a failure says why.
        .onChange(of: store.pendingActions.map { PendingMark(id: $0.id, unknown: $0.isUnknown) }) { _, pending in
            guard let id = actionId else { return }
            if let still = pending.first(where: { $0.id == id }) {
                if still.unknown { wentUnknown = true }
                return
            }
            refusal = wentUnknown ? nil : mark?.failure(since: store)
            clear()
        }
        // Another history: no answer given in the one before holds.
        .onChange(of: store.projection?.history) {
            refusal = nil
            clear()
        }
        // The state was read again: an answer already returned with nothing pending holds no
        // longer, and a refusal from before may no longer hold.
        .onChange(of: store.epoch) {
            refusal = nil
            if returned, actionId == nil { clear() }
        }
    }

    private func answer(_ given: Choice) {
        guard choice == nil else { return }
        refusal = nil
        choice = given
        let history = store.projection?.history
        let start = OverviewNoticeMark(store)
        mark = start
        let linkId = link.id
        Task {
            let id = switch given {
            case .open: await store.perform(.approveLink(link: linkId), history: history)
            case .deny: await store.perform(.denyLink(link: linkId), history: history)
            }
            // Cleared meanwhile: nothing to keep. Of another history: the row is free again.
            guard choice == given else { return }
            guard store.projection?.history == history else {
                refusal = nil
                clear()
                return
            }
            let pending = id.flatMap { id in store.pendingActions.contains { $0.id == id } ? id : nil }
            let gone = !(store.projection?.links.contains { $0.id == linkId } ?? false)
            if id == nil || (pending == nil && start.failed(since: store)) {
                refusal = gone ? nil : start.failure(since: store)
                clear()
            } else if gone {
                clear()
            } else {
                returned = true
                actionId = pending
                wentUnknown = pending.flatMap { id in store.pendingActions.first { $0.id == id }?.isUnknown } ?? false
                // Notices from here on are about how the action ends, not about the call.
                mark = OverviewNoticeMark(store)
            }
        }
    }

    private func clear() {
        choice = nil
        returned = false
        actionId = nil
        mark = nil
        wentUnknown = false
    }
}

/// A pending action as the row follows it: whether it is there, and whether its outcome is
/// unknown.
private struct PendingMark: Equatable {
    let id: UInt64
    let unknown: Bool
}

/// One computer in the menu bar panel: its state, its name, its network mode, the actions its
/// state allows while the engine is connected, and a button that shows it in the window.
private struct DeckComputerRow: View {
    let store: SiloStore
    let computer: ComputerRow
    let open: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let id = computer.id
        let busy = computer.state.isTransitional || store.lifecycleIsPending(computer: id)

        HStack(spacing: 2) {
            HStack(spacing: 8) {
                ComputerStatusMark(state: computer.state)
                Text(computer.name)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !store.pendingLinks(computer: id).isEmpty { WaitingDot() }
            }
            Spacer(minLength: 8)
            NetworkModeBadge(mode: computer.networkMode, compact: true)
                .padding(.trailing, 4)
            if busy {
                EngineBusyMark(connected: store.connectionState.isConnected, size: 10, color: palette.ink2)
                    .frame(width: Metrics.compactHeight, height: Metrics.compactHeight)
                    .help(computer.state.title)
            } else if store.connectionState.isLive {
                switch computer.state {
                case .stopped:
                    action("play", "Start") { .start(computer: id) }
                case .running:
                    action("pause", "Pause") { .pause(computer: id) }
                    action("stop", "Stop") { .stop(computer: id) }
                case .paused:
                    action("play", "Resume") { .resume(computer: id) }
                    action("stop", "Stop") { .stop(computer: id) }
                case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
                    EmptyView()
                }
            }
            IconButton(symbol: "macwindow", title: "Open in window", compact: true) { open() }
        }
        .frame(height: Metrics.regularHeight)
    }

    private func action(_ symbol: String, _ title: String, _ make: @escaping @MainActor () -> UserAction) -> some View {
        IconButton(symbol: symbol, title: "\(title) \(computer.name)", compact: true) {
            let action = make()
            let history = store.projection?.history
            Task { await store.perform(action, history: history) }
        }
    }
}
