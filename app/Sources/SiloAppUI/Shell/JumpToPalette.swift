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

    /// Stays the same from one render to the next, so the list keeps its rows and the picked
    /// row stays picked while the engine's state changes under it.
    let id: String
    let title: String
    var detail: String?
    let symbol: String
    var trailing: Trailing = .none
    /// Offered only once the person types: there can be many.
    var searchOnly = false
    /// A destructive action: picking it asks for a confirmation in the palette instead of
    /// running `run`.
    var confirm: DestructiveConfirmation?
    let run: @MainActor () -> Void
}

/// Jump to (⌘K): a field over everything the app can open or do, matched as the person types.
/// The arrow keys move through the list, Return runs the picked row, Escape closes. A
/// destructive action asks first, in the palette: Return or its button confirms, Escape goes
/// back to the list.
struct JumpToPalette: View {
    let store: SiloStore
    let shell: ShellState

    @State private var query = ""
    /// The picked row, by its id. `nil` picks the first.
    @State private var pickedId: String?
    /// Where the pointer last was. A row is picked only when the pointer itself moves, not when
    /// the list scrolls under it.
    @State private var pointer: CGPoint?
    /// The destructive action picked, waiting for its confirmation.
    @State private var confirming: DestructiveConfirmation?
    @FocusState private var fieldFocused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 600
    private static let rowHeight: CGFloat = 36
    private static let visibleRows = 9
    private static let listPadding: CGFloat = 6

    var body: some View {
        let items = matches
        let picked = Self.picked(in: items, id: pickedId)

        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: SiloAccessibilityID.panelJumpTo,
            accessibilityTitle: "Jump to"
        ) {
            VStack(spacing: 0) {
                field(items, picked: picked)
                Hairline()
                if let asking {
                    confirmation(asking)
                } else {
                    results(items, picked: picked)
                }
            }
        }
        // A confirmation goes once it no longer holds: the window shows another computer, the
        // computer is held or changed state, or the engine has another history.
        .onChange(of: asking == nil) { _, gone in
            if gone { confirming = nil }
        }
        .onAppear {
            fieldFocused = true
            loadCheckpoints()
            AppKitTracerBridge.shared.notePanelMounted(.jumpTo, mounted: true)
        }
        .onDisappear {
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.jumpTo, mounted: false)
        }
        .onChange(of: query) { _, _ in
            pickedId = nil
            confirming = nil
        }
        .onExitCommand { escape() }
    }

    /// The picked row's id: the one asked for while it is listed, else the first row's.
    private static func picked(in items: [JumpItem], id: String?) -> String? {
        if let id, items.contains(where: { $0.id == id }) { return id }
        return items.first?.id
    }

    // MARK: Parts

    private func field(_ items: [JumpItem], picked: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Jump to a computer, checkpoint or action")
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($fieldFocused)
                    .onSubmit {
                        if let asking { confirm(asking) } else { run(picked) }
                    }
                    // The list is hidden behind a confirmation: the arrows move nothing there.
                    .onKeyPress(.downArrow) {
                        if confirming == nil { move(1, in: items, from: picked) }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if confirming == nil { move(-1, in: items, from: picked) }
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        escape()
                        return .handled
                    }
                    .accessibilityLabel("Jump to a computer, checkpoint or action")
                    .accessibilityIdentifier(SiloAccessibilityID.panelJumpToField)
            }
            .font(.silo(.title))
            Keycap(text: "esc")
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    /// The destructive action picked, while it still holds.
    private var asking: DestructiveConfirmation? {
        guard let confirming, store.activeComputerId == confirming.computer, confirming.holds(in: store) else { return nil }
        return confirming
    }

    private func confirmation(_ asking: DestructiveConfirmation) -> some View {
        let name = store.projection?.computer(asking.computer)?.name ?? "computer #\(asking.computer)"
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(asking.kind.title) \(name)?")
                .font(.silo(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
            if let consequence = asking.kind.consequence {
                Text(consequence)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", size: .compact) {
                    confirming = nil
                    fieldFocused = true
                }
                ActionButton(title: asking.kind.title, role: .destructive, size: .compact) { confirm(asking) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func results(_ items: [JumpItem], picked: String?) -> some View {
        if items.isEmpty {
            let reads = checkpointReads
            Text(Self.nothingMatches(reading: reads.reading, failed: reads.failed))
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .frame(minHeight: Self.rowHeight + 2 * Self.listPadding)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { item in
                            ShellRow(highlighted: item.id == picked) {
                                pick(item)
                            } label: {
                                JumpRow(item: item)
                                    .frame(height: Self.rowHeight)
                            }
                            .id(item.id)
                            .onContinuousHover(coordinateSpace: .global) { phase in
                                if case .active(let point) = phase { pointerMoved(to: point, over: item.id) }
                            }
                        }
                    }
                    .padding(Self.listPadding)
                }
                .scrollIndicators(.never)
                .frame(height: CGFloat(min(items.count, Self.visibleRows)) * Self.rowHeight + 2 * Self.listPadding)
                .onChange(of: picked) { _, id in
                    if let id { scroller.scrollTo(id) }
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

    /// What an empty list says. Checkpoints still being read, or that could not be read, may
    /// hold a match, so the list says so instead of that nothing matches.
    static func nothingMatches(reading: Int, failed: Int) -> String {
        func computers(_ n: Int) -> String { n == 1 ? "1 computer" : "\(n) computers" }
        var parts: [String] = []
        if reading > 0 { parts.append("Checkpoints of \(computers(reading)) are still being read.") }
        if failed > 0 { parts.append("Checkpoints of \(computers(failed)) could not be read.") }
        guard !parts.isEmpty else { return "Nothing matches." }
        let lead = reading > 0 ? "No match yet." : "Nothing matches."
        return ([lead] + parts).joined(separator: " ")
    }

    /// How many computers' checkpoints Jump to cannot search: still being read, or not read,
    /// because the read failed or the engine is not connected to read them.
    private var checkpointReads: (reading: Int, failed: Int) {
        var reading = 0
        var failed = 0
        for computer in store.peerComputers {
            let state = store.checkpointsByComputer[computer.id]
            if state?.isLoading == true {
                reading += 1
            } else if state?.error != nil || state?.unsupportedReason != nil {
                failed += 1
            } else if state?.value == nil, !store.connectionState.isConnected {
                failed += 1
            }
        }
        return (reading, failed)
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
                shell.close(.jumpTo)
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
                shell.close(.jumpTo)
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
                    shell.close(.jumpTo)
                    store.openReceipt(computer: computer.id, span: ReceiptSpan(endingAt: checkpoint.id))
                })
            }
        }

        out.append(JumpItem(id: "panel-secrets", title: "Secrets", symbol: "key.horizontal", trailing: .shortcut("⌘5")) {
            shell.open(.secrets)
        })
        out.append(JumpItem(id: "panel-new", title: "New computer", symbol: "plus", trailing: .shortcut("⌘N")) {
            shell.open(.newComputer)
        })
        if !store.connectionState.isLive {
            out.append(JumpItem(id: "reconnect", title: "Reconnect now", symbol: "arrow.clockwise", trailing: .shortcut("⌘R")) {
                shell.close(.jumpTo)
                store.reconnectNow()
            })
        }
        return out
    }

    /// What can be done to `computer` in the state the engine shows it in, and nothing else:
    /// none while the engine is not connected, and none while the computer is held.
    private func actions(on computer: ComputerRow) -> [JumpItem] {
        guard store.connectionState.isLive, !store.computerIsHeld(computer.id) else { return [] }
        let store = store
        let shell = shell
        let id = computer.id
        // The history the palette lists these in: an action picked after the engine was rebuilt
        // is not sent in the new one.
        let history = store.projection?.history
        var out: [JumpItem] = []

        func add(_ key: String, _ symbol: String, _ action: UserAction) {
            let confirm = action.kind.isDestructive
                ? DestructiveConfirmation(kind: action.kind, computer: id, history: history) : nil
            out.append(JumpItem(
                id: "action-\(key)-\(id)", title: action.kind.title, detail: computer.name, symbol: symbol, confirm: confirm
            ) {
                shell.close(.jumpTo)
                store.submit(action, history: history)
            })
        }

        add("checkpoint", "plus.circle", .createCheckpoint(computer: id))
        switch computer.state {
        case .stopped:
            add("start", "play", .start(computer: id))
        case .running:
            add("pause", "pause", .pause(computer: id))
            add("stop", "stop", .stop(computer: id))
        case .paused:
            add("resume", "play", .resume(computer: id))
            add("stop", "stop", .stop(computer: id))
        // A stop is how a computer not observed is brought back to a known state.
        case .notObserved:
            add("stop", "stop", .stop(computer: id))
        case .settingUp, .starting, .stopping, .pausing, .resuming, .dropping, .restoring:
            break
        }
        return out
    }

    // MARK: Actions

    private func run(_ id: String?) {
        guard let id, let item = matches.first(where: { $0.id == id }) else { return }
        pick(item)
    }

    /// Runs `item`, or asks to confirm it first when it is destructive.
    private func pick(_ item: JumpItem) {
        if let confirm = item.confirm {
            confirming = confirm
        } else {
            item.run()
        }
    }

    /// Sends the destructive action confirmed, if it still holds, and closes the palette.
    private func confirm(_ asking: DestructiveConfirmation) {
        confirming = nil
        guard asking.holds(in: store) else { return }
        shell.close(.jumpTo)
        asking.send(in: store)
    }

    private func move(_ step: Int, in items: [JumpItem], from id: String?) {
        guard !items.isEmpty else { return }
        let index = items.firstIndex { $0.id == id } ?? 0
        pickedId = items[min(max(index + step, 0), items.count - 1)].id
    }

    private func close() {
        shell.close(.jumpTo)
    }

    /// Escape goes back from a confirmation to the list, and closes the palette otherwise.
    private func escape() {
        if confirming != nil {
            confirming = nil
            fieldFocused = true
            AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "cancelConfirm"])
            return
        }
        AppKitTracerBridge.shared.noteEscape("panel.escape.jumpTo", fields: ["step": "close"])
        close()
    }

    private func pointerMoved(to point: CGPoint, over id: String) {
        guard let last = pointer else {
            pointer = point
            return
        }
        guard point != last else { return }
        pointer = point
        pickedId = id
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
                    .foregroundStyle(palette.ink2)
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
