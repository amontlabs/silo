import SiloAppCore
import SiloClient
import SwiftUI

/// One place Jump to can go, or one thing it can do.
private struct JumpItem: Identifiable {
    enum Trailing {
        case none
        case computer(ComputerState, NetworkMode)
        case shortcut(String)
    }

    /// Stays the same from one render to the next, so the list keeps its rows.
    let id: String
    let title: String
    var detail: String?
    let symbol: String
    var trailing: Trailing = .none
    /// Offered only once the person types: there can be many.
    var searchOnly = false
    let run: @MainActor () -> Void
}

/// Jump to (⌘K): a field over everything the app can open or do, matched as the person types.
/// The arrow keys move through the list, Return runs the row, Escape closes.
struct JumpToPalette: View {
    let store: SiloStore
    let shell: ShellState

    @State private var query = ""
    @State private var cursor = 0
    /// Where the pointer last was. A row takes the cursor only when the pointer itself moves,
    /// not when the list scrolls under it.
    @State private var pointer: CGPoint?
    @FocusState private var fieldFocused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 600
    private static let rowHeight: CGFloat = 36
    private static let visibleRows = 9
    private static let listPadding: CGFloat = 6

    var body: some View {
        let items = matches
        let selected = min(cursor, max(items.count - 1, 0))

        FloatingPanelLayer(width: Self.width, onDismiss: close) {
            VStack(spacing: 0) {
                field(items, selected: selected)
                Hairline()
                results(items, selected: selected)
            }
        }
        .onAppear {
            fieldFocused = true
            loadCheckpoints()
        }
        .onChange(of: query) { _, _ in cursor = 0 }
        .onExitCommand { close() }
    }

    // MARK: Parts

    private func field(_ items: [JumpItem], selected: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Jump to a computer, checkpoint or action")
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
                    .onSubmit { run(items, selected) }
                    .onKeyPress(.downArrow) {
                        move(1, count: items.count)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        move(-1, count: items.count)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                    .accessibilityLabel("Jump to a computer, checkpoint or action")
            }
            .font(.silo(.title))
            Keycap(text: "esc")
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    @ViewBuilder
    private func results(_ items: [JumpItem], selected: Int) -> some View {
        if items.isEmpty {
            Text("Nothing matches.")
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(height: Self.rowHeight + 2 * Self.listPadding)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            ShellRow(highlighted: index == selected) {
                                item.run()
                            } label: {
                                JumpRow(item: item)
                                    .frame(height: Self.rowHeight)
                            }
                            .id(item.id)
                            .onContinuousHover(coordinateSpace: .global) { phase in
                                if case .active(let point) = phase { pointerMoved(to: point, over: index) }
                            }
                        }
                    }
                    .padding(Self.listPadding)
                }
                .scrollIndicators(.never)
                .frame(height: CGFloat(min(items.count, Self.visibleRows)) * Self.rowHeight + 2 * Self.listPadding)
                .onChange(of: selected) { _, index in
                    if items.indices.contains(index) { scroller.scrollTo(items[index].id) }
                }
            }
        }
    }

    // MARK: Matching

    private var matches: [JumpItem] {
        let all = items()
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return all.filter { !$0.searchOnly } }
        return all
            .compactMap { item -> (JumpItem, Int)? in
                let haystack = [item.title, item.detail ?? ""].joined(separator: " ").lowercased()
                guard let score = Self.fuzzyScore(needle, in: haystack) else { return nil }
                return (item, score)
            }
            .enumerated()
            .sorted { a, b in a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset }
            .map(\.element.0)
    }

    /// Whether every word of `needle` is found in `haystack` with its letters in order, and how
    /// well: letters that follow each other, and that start a word, count more. `nil` when a
    /// word is not found.
    static func fuzzyScore(_ needle: String, in haystack: String) -> Int? {
        var total = 0
        let text = Array(haystack)
        for word in needle.split(whereSeparator: \.isWhitespace) {
            var score = 0
            var at = text.startIndex
            var previous: Int?
            for letter in word {
                guard let found = text[at...].firstIndex(of: letter) else { return nil }
                score += 1
                if let previous, previous + 1 == found { score += 3 }
                if found == 0 || !(text[found - 1].isLetter || text[found - 1].isNumber) { score += 2 }
                previous = found
                at = found + 1
            }
            if haystack.contains(String(word)) { score += 10 }
            total += score
        }
        return total
    }

    // MARK: What it offers

    /// Every item, in the order the list shows them with nothing typed: the modes of Overview,
    /// the actions on the computer the window shows, every computer, the panels and the
    /// connection. Typing also reaches every checkpoint read.
    private func items() -> [JumpItem] {
        let store = store
        let shell = shell
        var out: [JumpItem] = []

        for mode in OverviewMode.allCases {
            out.append(JumpItem(
                id: "overview-\(mode.rawValue)", title: "Overview: \(mode.title)",
                symbol: mode == .timeline ? "point.3.connected.trianglepath.dotted" : "clock.arrow.circlepath"
            ) {
                shell.close()
                store.showOverview(mode)
            })
        }

        if let id = store.activeComputerId, let computer = store.projection?.computer(id) {
            out += actions(on: computer)
        }

        for computer in store.peerComputers {
            out.append(JumpItem(
                id: "computer-\(computer.id)", title: computer.name, detail: "Computer",
                symbol: "desktopcomputer",
                trailing: .computer(computer.state, computer.networkMode)
            ) {
                shell.close()
                store.openComputer(computer.id)
            })
        }

        for computer in store.peerComputers {
            for checkpoint in store.checkpointsByComputer[computer.id]?.value ?? [] {
                let name = checkpoint.label.map { " \($0)" } ?? ""
                out.append(JumpItem(
                    id: "checkpoint-\(computer.id)-\(checkpoint.id)", title: "#\(checkpoint.id)\(name)",
                    detail: "Receipt on \(computer.name)", symbol: "smallcircle.filled.circle", searchOnly: true
                ) {
                    shell.close()
                    store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: checkpoint.id))
                })
            }
        }

        out.append(JumpItem(id: "panel-secrets", title: "Secrets", symbol: "key.horizontal", trailing: .shortcut("⌘⇧S")) {
            shell.open(.secrets)
        })
        out.append(JumpItem(id: "panel-new", title: "New computer", symbol: "plus", trailing: .shortcut("⌘N")) {
            shell.open(.newComputer)
        })
        if !store.connectionState.isLive {
            out.append(JumpItem(id: "reconnect", title: "Reconnect now", symbol: "arrow.clockwise", trailing: .shortcut("⌘R")) {
                shell.close()
                store.reconnectNow()
            })
        }
        return out
    }

    /// What can be done to `computer` in the state the engine shows it in, and nothing else.
    private func actions(on computer: ComputerRow) -> [JumpItem] {
        let store = store
        let shell = shell
        let id = computer.id
        var out: [JumpItem] = []

        func add(_ key: String, _ title: String, _ symbol: String, _ action: UserAction) {
            out.append(JumpItem(id: "action-\(key)-\(id)", title: title, detail: computer.name, symbol: symbol) {
                shell.close()
                Task { await store.perform(action) }
            })
        }

        if !computer.state.isTransitional {
            add("checkpoint", "Take checkpoint", "plus.circle", .createCheckpoint(computer: id))
        }
        switch computer.state {
        case .stopped:
            add("start", "Start", "play", .start(computer: id))
        case .running:
            add("pause", "Pause", "pause", .pause(computer: id))
            add("stop", "Stop", "stop", .stop(computer: id))
        case .paused:
            add("resume", "Resume", "play", .resume(computer: id))
            add("stop", "Stop", "stop", .stop(computer: id))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            break
        }
        return out
    }

    // MARK: Actions

    private func run(_ items: [JumpItem], _ selected: Int) {
        guard items.indices.contains(selected) else { return }
        items[selected].run()
    }

    private func move(_ step: Int, count: Int) {
        guard count > 0 else { return }
        cursor = min(max(cursor + step, 0), count - 1)
    }

    private func close() {
        shell.close()
    }

    private func pointerMoved(to point: CGPoint, over index: Int) {
        guard let last = pointer else {
            pointer = point
            return
        }
        guard point != last else { return }
        pointer = point
        cursor = index
    }

    /// Reads the checkpoints of the computers whose checkpoints are not read yet, so that
    /// typing reaches them.
    private func loadCheckpoints() {
        guard store.connectionState.isLive else { return }
        let store = store
        for computer in store.peerComputers where store.checkpointsByComputer[computer.id] == nil {
            Task { await store.loadCheckpoints(computer: computer.id) }
        }
    }
}

private struct JumpRow: View {
    let item: JumpItem

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(item.title)
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if let detail = item.detail {
                Text(detail)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            switch item.trailing {
            case .none:
                EmptyView()
            case .computer(let state, let mode):
                ComputerStatusMark(state: state, showsTitle: true)
                NetworkModeBadge(mode: mode, compact: true)
            case .shortcut(let keys):
                Keycap(text: keys)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
