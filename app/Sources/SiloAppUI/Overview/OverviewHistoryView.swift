import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - History

/// Every checkpoint, fork, restore and change the owner made, newest first, across all
/// computers. An entry that can be taken back offers it on its row, and asks before it acts.
struct OverviewHistoryView: View {
    let store: SiloStore
    /// Only entries of these kinds, when any is picked.
    let categories: Set<HistoryCategory>
    /// Only entries of these computers, when any is picked.
    let computers: Set<UInt64>

    @Environment(\.palette) private var palette

    var body: some View {
        let entries = store.visibleHistory.filter { entry in
            (categories.isEmpty || categories.contains(entry.category))
                && (computers.isEmpty || entry.computer.map(computers.contains) == true)
        }

        Group {
            if entries.isEmpty {
                empty(filtered: !categories.isEmpty || !computers.isEmpty || store.historyFilter != nil)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            HistoryRow(store: store, entry: entry)
                        }
                    }
                    .padding(.bottom, 24)
                }
                .overviewHardTopEdge()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
    }

    /// Nothing to list: the records are still being read, the filters leave nothing, records are
    /// missing, or there is nothing yet.
    @ViewBuilder private func empty(filtered: Bool) -> some View {
        let reading = store.connectionState.isLive && (store.projection?.computers ?? []).contains { c in
            let state = store.recordsByComputer[c.id]
            return state?.value == nil && state?.error == nil && state?.unsupportedReason == nil
        }
        let state = HistoryEmptyState(reading: reading, filtered: filtered, partial: store.historyIsPartial)
        Group {
            if state == .reading {
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text(state.text)
                }
            } else {
                Text(state.text)
            }
        }
        .font(.silo(.body))
        .foregroundStyle(palette.ink2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What History says when it lists nothing. It says there is nothing only when nothing can be
/// missing: while a record is not read, failed or was cut, it says so instead.
enum HistoryEmptyState: Equatable {
    case reading, filteredPartial, noMatch, partial, none

    init(reading: Bool, filtered: Bool, partial: Bool) {
        if reading {
            self = .reading
        } else if filtered {
            self = partial ? .filteredPartial : .noMatch
        } else if partial {
            self = .partial
        } else {
            self = .none
        }
    }

    var text: String {
        switch self {
        case .reading: "Reading history…"
        case .filteredPartial: "No matching entries read. History may be incomplete."
        case .noMatch: "No entries match these filters."
        case .partial: "No entries read. History may be incomplete."
        case .none: "No history entries yet."
        }
    }
}

extension View {
    /// On macOS 26 a scroll view softens what scrolls under its top edge. History's top edge is
    /// the opaque bar and its hairline, where a soft edge reads as a blur over the first row, so
    /// it is kept hard.
    @ViewBuilder
    func overviewHardTopEdge() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

// MARK: - Layout

private enum HistoryLayout {
    static let rowHeight: CGFloat = 36
    static let railWidth = EpistemicRailGeometry.width
    static let timeWidth: CGFloat = 72
    static let categoryWidth: CGFloat = 132
    static let computerWidth: CGFloat = 124
}

// MARK: - Row

/// One entry: its kind on the rail, when, which kind of change, which computer, what happened,
/// and the way back when the engine still offers one.
private struct HistoryRow: View {
    let store: SiloStore
    let entry: HistoryEntry

    @State private var hovering = false

    @Environment(\.palette) private var palette

    private var spec: EpistemicVisualSpec { .of(entry.kind) }

    var body: some View {
        HStack(spacing: 12) {
            EpistemicRail(kind: entry.kind)
                .frame(maxHeight: .infinity)

            Text(verbatim: timeText)
                .font(.siloMono(.small))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .frame(width: HistoryLayout.timeWidth, alignment: .leading)
                .help(entry.time.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "Not yet in the record")

            StatusBadge(text: entry.category.title, mono: false)
                .frame(width: HistoryLayout.categoryWidth, alignment: .leading)

            computerName
                .frame(width: HistoryLayout.computerWidth, alignment: .leading)

            HStack(spacing: 6) {
                Text(verbatim: entry.title)
                    .font(.silo(.body, weight: spec.isVerifiedFact ? .medium : .regular))
                    .italic(spec.usesItalicText)
                    .foregroundStyle(spec.isVerifiedFact ? palette.ink : palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(entry.title)
                if let badge = spec.badgeText {
                    StatusBadge(text: badge, tone: badgeTone, mono: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let revert = entry.revert {
                RevertButton(store: store, revert: revert)
            }
        }
        .padding(.leading, OverviewLayout.gutter - HistoryLayout.railWidth / 2)
        .padding(.trailing, OverviewLayout.gutter)
        .frame(height: HistoryLayout.rowHeight)
        .background(hovering ? palette.hover : .clear)
        .overlay(alignment: .bottom) {
            Hairline(color: palette.line.opacity(0.6))
        }
        .onHover { hovering = $0 }
        .siloAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.accessibilityText(entry.title))
    }

    private var badgeTone: StatusBadge.Tone {
        switch entry.kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        case .unreadable: .neutral
        }
    }

    /// An event `follow` delivered that no record line holds yet has no time of its own.
    private var timeText: String {
        guard entry.source != .liveEvent, let time = entry.time else { return "Recent" }
        if Calendar.current.isDateInToday(time) {
            return time.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
        }
        return time.formatted(.dateTime.month(.abbreviated).day())
    }

    @ViewBuilder private var computerName: some View {
        if let id = entry.computer {
            let present = store.projection?.computer(id)
            let name = present?.name ?? store.observedComputerNames[id] ?? "Computer #\(id)"
            if present != nil {
                Button {
                    store.openComputer(id)
                } label: {
                    Text(verbatim: name)
                        .font(.silo(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 6)
                        .frame(height: Metrics.compactHeight)
                }
                .buttonStyle(OverviewRowButtonStyle(radius: Metrics.Radius.control))
                .focusEffectDisabled()
                .help("Open \(name)")
            } else {
                Text(verbatim: name)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .strikethrough(true, color: palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 6)
                    .help("\(name), dropped")
            }
        } else {
            Color.clear.frame(height: 1)
        }
    }
}

// MARK: - Revert

/// The way back for one entry. It says exactly what it will ask the engine before it asks, and
/// is busy while the store holds an action under way on the key it acts on, whoever sent it:
/// the workspace's controls of the same key show the same. What changed shows only once the
/// engine's state does.
private struct RevertButton: View {
    let store: SiloStore
    let revert: HistoryRevertAction

    @State private var confirming = false
    /// The revert this button sent, while its confirmation is open.
    @State private var mine: Submission?

    @Environment(\.palette) private var palette

    var body: some View {
        let kind = revert.action.kind
        let busy = store.actions[revert.action.key] != nil
        // A restore, like every change of the computer's state, waits while the computer is held.
        let held: Bool = if case .computer(let c) = revert.action.key { store.computerIsHeld(c) } else { false }
        let sent = store.sent(mine)
        ActionButton(title: revert.title, role: .secondary, size: .compact, isBusy: busy) {
            mine = nil
            confirming = true
        }
        .disabled(!store.connectionState.isLive && !busy)
        .popover(isPresented: $confirming, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: question)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let consequence = kind.consequence {
                    Text(consequence)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let text = sent?.text {
                    Text(text)
                        .font(.silo(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                        confirming = false
                    }
                    .keyboardShortcut(.cancelAction)
                    ActionButton(title: revert.title, role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: busy) {
                        guard !busy, !held else { return }
                        mine.record(store.submitRevert(revert))
                    }
                    .disabled(!busy && (!store.connectionState.isLive || held))
                }
            }
            .padding(12)
            .frame(width: 300)
            .overviewPopoverSurface()
        }
        // The popover closes once the revert is done; anything else leaves it open and says why.
        .onChange(of: sent?.isDone == true) { _, done in
            if done { confirming = false }
        }
    }

    private func name(_ c: UInt64) -> String {
        store.projection?.computer(c)?.name ?? store.observedComputerNames[c] ?? "computer #\(c)"
    }

    /// The change, in the words of the call it makes.
    private var question: String {
        switch revert.call {
        case .restoreCheckpoint(let c, let cp):
            "Restore \(name(c)) to checkpoint #\(cp)?"
        case .revokeHost(let c, let host):
            "Revoke \(host) on \(name(c))?"
        case .setNetworkMode(let c, let mode):
            "Set the network of \(name(c)) back to \(mode.title.lowercased())?"
        case .detachSecret(let s, let c):
            "Detach secret \(store.projection?.secrets.first { $0.id == s }?.name ?? "#\(s)") from \(name(c))?"
        }
    }
}
