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

    /// Held here, not in the rows: a lazy list makes and drops rows as they scroll.
    @State private var reverts = HistoryRevertTracker()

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
                            HistoryRow(store: store, entry: entry, reverts: reverts)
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

    /// Nothing to list: the records are still being read, the filters leave nothing, or there
    /// is nothing yet.
    @ViewBuilder private func empty(filtered: Bool) -> some View {
        let reading = store.connectionState.isLive && (store.projection?.computers ?? []).contains { c in
            let state = store.recordsByComputer[c.id]
            return state?.value == nil && state?.error == nil && state?.unsupportedReason == nil
        }
        Group {
            if reading {
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text("Reading history…")
                }
            } else if filtered {
                Text("No entries match these filters.")
            } else {
                Text("No history entries yet.")
            }
        }
        .font(.silo(.body))
        .foregroundStyle(palette.ink2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    static let railWidth: CGFloat = 6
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
    let reverts: HistoryRevertTracker

    @State private var hovering = false

    @Environment(\.palette) private var palette

    private var spec: EpistemicVisualSpec { .of(entry.kind) }

    var body: some View {
        HStack(spacing: 12) {
            HistoryRail(style: spec.railStyle)
                .frame(width: HistoryLayout.railWidth)
                .frame(maxHeight: .infinity)
                .help(spec.accessibilityPrefix)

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
                RevertButton(store: store, entry: entry.id, revert: revert, reverts: reverts)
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

/// The rail beside an entry, drawn from its kind's `RailStyle` and nothing else: a solid line for
/// a fact, a dotted one for a report, a column of indigo diamonds for an opinion and an amber
/// line for a gap.
private struct HistoryRail: View {
    let style: RailStyle

    @Environment(\.palette) private var palette

    var body: some View {
        Canvas { context, size in
            let x = size.width / 2
            switch style {
            case .solid:
                context.fill(Path(CGRect(x: x - 1, y: 4, width: 2, height: size.height - 8)), with: .color(palette.factRail))
            case .dotted:
                var y: CGFloat = 5
                while y < size.height - 4 {
                    context.fill(Path(ellipseIn: CGRect(x: x - 1, y: y - 1, width: 2, height: 2)), with: .color(palette.reportRail))
                    y += 4
                }
            case .diamond:
                var y: CGFloat = 7
                while y < size.height - 4 {
                    var d = Path()
                    d.move(to: CGPoint(x: x, y: y - 3))
                    d.addLine(to: CGPoint(x: x + 3, y: y))
                    d.addLine(to: CGPoint(x: x, y: y + 3))
                    d.addLine(to: CGPoint(x: x - 3, y: y))
                    d.closeSubpath()
                    context.fill(d, with: .color(palette.opinionRail))
                    y += 8
                }
            case .amberGap:
                context.fill(Path(CGRect(x: x - 1.5, y: 4, width: 3, height: size.height - 8)), with: .color(palette.amber))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Revert

/// The way back for one entry. It says exactly what it will ask the engine before it asks, and
/// stays busy while the store holds the action pending; what changed shows only once the
/// engine's state does.
private struct RevertButton: View {
    let store: SiloStore
    let entry: String
    let revert: HistoryRevertAction
    let reverts: HistoryRevertTracker

    @State private var confirming = false

    @Environment(\.palette) private var palette

    /// The revert this entry asked for: on its way, or the store's pending action it became.
    private var busy: Bool {
        if reverts.sending.contains(entry) { return true }
        guard let action = reverts.actions[entry] else { return false }
        return store.pendingActions.contains { $0.id == action }
    }

    var body: some View {
        let busy = busy
        ActionButton(title: revert.title, role: .secondary, size: .compact, isBusy: busy) {
            confirming = true
        }
        .disabled(!store.connectionState.isLive && !busy)
        .popover(isPresented: $confirming, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: question)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ActionButton(title: "Cancel", role: .secondary, size: .compact) {
                        confirming = false
                    }
                    .keyboardShortcut(.cancelAction)
                    ActionButton(title: revert.title, role: .primary, size: .compact, isBusy: busy) {
                        run()
                    }
                }
            }
            .padding(12)
            .frame(width: 300)
            .overviewPopoverSurface()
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
            "Take secret \(store.projection?.secrets.first { $0.id == s }?.name ?? "#\(s)") back from \(name(c))?"
        }
    }

    private func run() {
        guard !busy else { return }
        reverts.sending.insert(entry)
        Task {
            let id = await store.performRevert(revert)
            reverts.sending.remove(entry)
            reverts.actions[entry] = id
            confirming = false
        }
    }
}

/// The reverts History asked for, by entry: those on their way, and the store's pending action
/// each became.
@MainActor
@Observable
final class HistoryRevertTracker {
    var sending: Set<String> = []
    var actions: [String: UInt64] = [:]
}
