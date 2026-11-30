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
        .background(palette.elevated)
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
                    ActionButton(title: "Reconnect", symbol: "arrow.clockwise", size: .compact) {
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
                        store.openComputer(computer.id)
                        SiloMainWindow.bringForward(openWindow)
                    }
                }
                if peers.count > Self.computerLimit {
                    Button("\(peers.count - Self.computerLimit) more in Silo") {
                        SiloMainWindow.bringForward(openWindow)
                        shell.showsSwitcher = true
                    }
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

/// A browser link a program inside a computer asks to open, with its two answers. The row
/// stays until the engine's state drops the link.
private struct DeckLinkRow: View {
    let store: SiloStore
    let link: LinkRow

    @State private var sending: Bool = false
    @State private var problem: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let computer = store.projection?.computer(link.computer)
        let host = URL(string: link.url)?.host() ?? link.url

        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    StatusBadge(text: computer?.name ?? "Computer \(link.computer)")
                    Text(host)
                        .font(.siloMono(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(link.url)
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(link.url)
                if let problem {
                    Text(problem)
                        .font(.silo(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Deny", size: .compact) { answer(.denyLink(link: link.id)) }
                        .disabled(sending)
                    ActionButton(title: "Approve", role: .amber, size: .compact, isBusy: sending) {
                        answer(.approveLink(link: link.id))
                    }
                }
                .padding(.top, 2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
    }

    private func answer(_ action: UserAction) {
        guard !sending else { return }
        problem = nil
        sending = true
        Task {
            problem = await store.performShowingProblem(action)
            sending = false
        }
    }
}

/// One computer in the menu bar panel: its state, its name, its network mode, the actions its
/// state allows, and a button that shows it in the window.
private struct DeckComputerRow: View {
    let store: SiloStore
    let computer: ComputerRow
    let open: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let id = computer.id
        let busy = computer.state.isTransitional
            || store.pendingActions.contains { $0.summary.computer == id && Self.lifecycle.contains($0.summary.kind) }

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
                BusySpinner(size: 10, color: palette.ink2)
                    .frame(width: Metrics.compactHeight, height: Metrics.compactHeight)
                    .help(computer.state.title)
            } else {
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

    /// The kinds of action that move a computer from one state to another.
    private static let lifecycle: Set<ActionSummary.Kind> = [.start, .stop, .pause, .resume, .drop, .restoreCheckpoint]

    private func action(_ symbol: String, _ title: String, _ make: @escaping @MainActor () -> UserAction) -> some View {
        IconButton(symbol: symbol, title: "\(title) \(computer.name)", compact: true) {
            let action = make()
            Task { await store.perform(action) }
        }
    }
}
