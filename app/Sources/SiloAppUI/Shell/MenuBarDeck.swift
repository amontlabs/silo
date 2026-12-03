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

/// A browser link a program inside a computer asks to open, with its two answers. It reads the
/// answer from the store, as Overview's row does: both show the same answer under way, and why
/// the last one was not done is said under it, since the window that shows notices may be
/// closed.
private struct DeckLinkRow: View {
    let store: SiloStore
    let link: LinkRow

    @Environment(\.palette) private var palette

    var body: some View {
        let computer = store.projection?.computer(link.computer)
        // The same check as Overview's, so a lookalike host is never shown as the host.
        let host = LinkHost.plain(of: link.url)
        let live = store.connectionState.isLive
        let answer = LinkAnswer(store: store, link: link.id)
        let history = store.projection?.history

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
                if let problem = answer.problem {
                    Text(problem)
                        .font(.silo(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Deny", size: .compact, isBusy: answer.underWay == .denyLink) {
                        store.submit(.denyLink(link: link.id), history: history)
                    }
                    .disabled(answer.isDisabled(live: live))
                    ActionButton(title: "Open in browser", role: .amber, size: .compact, isBusy: answer.underWay == .approveLink) {
                        store.submit(.approveLink(link: link.id), history: history)
                    }
                    .disabled(answer.isDisabled(live: live))
                }
                .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }
}

/// One computer in the menu bar panel: its state, its name, its network mode, the actions its
/// state allows while the engine is connected, and a button that shows it in the window. A
/// destructive action asks in the row before anything is sent.
private struct DeckComputerRow: View {
    let store: SiloStore
    let computer: ComputerRow
    let open: @MainActor () -> Void

    /// The destructive action that waits for a confirmation in this row.
    @State private var confirming: DestructiveConfirmation?
    @Environment(\.palette) private var palette

    var body: some View {
        let id = computer.id
        let busy = store.computerIsHeld(id)
        let asking = confirming.flatMap { $0.holds(in: store) ? $0 : nil }

        VStack(alignment: .leading, spacing: 4) {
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
                        .help(store.computerBusyTitle(computer))
                } else if store.connectionState.isLive, asking == nil {
                    switch computer.state {
                    case .stopped:
                        action("play", .start(computer: id))
                    case .running:
                        action("pause", .pause(computer: id))
                        action("stop", .stop(computer: id))
                    case .paused:
                        action("play", .resume(computer: id))
                        action("stop", .stop(computer: id))
                    case .notObserved:
                        action("stop", .stop(computer: id))
                    case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
                        EmptyView()
                    }
                }
                IconButton(symbol: "macwindow", title: "Open in window", compact: true) { open() }
            }
            .frame(height: Metrics.regularHeight)
            if let asking {
                confirmation(asking)
            } else if let problem = store.lastProblem(.computer(id)) {
                // Why the last change of its state was not done: the window that shows notices
                // may be closed.
                Text(problem)
                    .font(.silo(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 4)
            }
        }
        // A confirmation goes once the computer can no longer take it: it changed state, is
        // held, or the engine has another history.
        .onChange(of: asking == nil) { _, gone in
            if gone { confirming = nil }
        }
    }

    private func action(_ symbol: String, _ action: UserAction) -> some View {
        let history = store.projection?.history
        return IconButton(symbol: symbol, title: "\(action.kind.title) \(computer.name)", compact: true) {
            if action.kind.isDestructive {
                confirming = DestructiveConfirmation(kind: action.kind, computer: computer.id, history: history)
            } else {
                store.submit(action, history: history)
            }
        }
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> some View {
        HStack(spacing: 6) {
            Text(asking.kind.consequence ?? "\(asking.kind.title) \(computer.name)?")
                .font(.silo(.small))
                .foregroundStyle(palette.crimsonText)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            ActionButton(title: "Cancel", size: .compact) { confirming = nil }
                .keyboardShortcut(.cancelAction)
            ActionButton(title: asking.kind.title, role: .destructive, size: .compact) {
                confirming = nil
                guard asking.holds(in: store) else { return }
                asking.send(in: store)
            }
        }
        .padding(.bottom, 4)
    }
}
