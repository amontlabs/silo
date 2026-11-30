import SwiftUI

// MARK: - History

/// Every checkpoint, every fork and everything the owner did to a computer, newest first and
/// across all computers. A line that can be taken back says how, on the line itself.
struct OverviewHistoryView: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    var body: some View {
        let entries = store.filteredHistoryEntries

        VStack(spacing: 0) {
            HistoryFilterBar(store: store, palette: palette, count: entries.count)
            Hairline(color: palette.line)
            if entries.isEmpty {
                Text("No history entries match.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(entries) { entry in
                            HistoryRow(store: store, entry: entry, palette: palette)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
    }
}

// MARK: - Layout

private enum HistoryLayout {
    static let barHeight: CGFloat = 36
    static let rowMinHeight: CGFloat = 44
    /// Where the rail's line sits: on the leading edge the bars above start their content at.
    static let railLeading: CGFloat = 16 - (EpistemicRail.width - EpistemicRail.lineWidth) / 2
    /// Where a row's text starts, past the rail.
    static let contentLeading: CGFloat = 28
    static let timeWidth: CGFloat = 48
    /// The column of computer names, so the titles after it start on one edge.
    static let computerWidth: CGFloat = 112
}

// MARK: - Filter bar

/// The bar above the lines: which kind of line is shown, which computer, and how many lines
/// that leaves.
private struct HistoryFilterBar: View {
    @ObservedObject var store: SiloStore
    let palette: Palette
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            SlidingControl(
                options: HistoryCategoryFilter.allCases,
                selection: $store.historyCategory,
                label: { $0.rawValue },
                palette: palette,
                compact: true
            )
            HistoryComputerPicker(store: store, palette: palette)
            Spacer(minLength: 8)
            Text(verbatim: count == 1 ? "1 entry" : "\(count) entries")
                .font(.siloMono(.caption))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(height: HistoryLayout.barHeight)
        .background(palette.plane)
    }
}

/// Narrows History to one computer. The list holds the computers there are, then each dropped
/// one History still names.
private struct HistoryComputerPicker: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    @State private var showsChoices = false

    var body: some View {
        let options = store.historyComputerOptions
        let current = options.first { $0.id == store.historyComputerFilter }

        Button {
            showsChoices.toggle()
        } label: {
            HStack(spacing: 5) {
                if let current {
                    Text(verbatim: current.name)
                        .font(.siloMono(.label, weight: .medium))
                    if store.isDropped(current.id) {
                        Text("(dropped)")
                            .foregroundStyle(palette.ink3)
                    }
                } else {
                    Text("All computers")
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(palette.ink2)
            }
        }
        .actionButton(palette, .subtle, compact: true)
        .help("Narrow to one computer")
        .accessibilityLabel("Computer")
        .accessibilityValue(current?.name ?? "All computers")
        .popover(isPresented: $showsChoices, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                choice(id: nil, name: "All computers", mono: false)
                Hairline(color: palette.line)
                    .padding(.vertical, 4)
                ForEach(options, id: \.id) { option in
                    choice(id: option.id, name: option.name, mono: true)
                }
            }
            .frame(width: 224)
            .popoverSurface(palette)
        }
    }

    private func choice(id: String?, name: String, mono: Bool) -> some View {
        let selected = store.historyComputerFilter == id
        let dropped = id.map { store.isDropped($0) } ?? false

        return Button {
            showsChoices = false
            withAnimation(Motion.select) { store.historyComputerFilter = id }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: name)
                    .font(mono ? .siloMono(.label, weight: .medium) : .silo(.body))
                    .foregroundStyle(dropped ? palette.ink2 : palette.ink)
                    .truncationMode(.middle)
                if dropped {
                    Text("(dropped)")
                        .font(.silo(.caption))
                        .foregroundStyle(palette.ink3)
                }
                Spacer(minLength: 12)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .opacity(selected ? 1 : 0)
            }
        }
        .buttonStyle(PopoverRowStyle(palette: palette, selected: selected))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Rows

/// One line of History on the solid rail of a fact: when, on which computer, what happened,
/// and at its end what can be done from here. Every line is something the engine did, so none
/// is drawn as a report or an opinion.
private struct HistoryRow: View {
    @ObservedObject var store: SiloStore
    let entry: HistoryEntry
    let palette: Palette

    @State private var hovering = false

    private var dropped: Bool { store.isDropped(entry.computerID) }
    /// False once the computer of the line is gone: nothing on the line can be opened then.
    private var isThere: Bool { store.computer(entry.computerID) != nil }

    /// Who did it, for a checkpoint or a fork whose title does not already say. What the
    /// owner did to a computer needs no name beside it.
    private var actor: String? {
        guard entry.isMilestone, !entry.title.lowercased().contains(entry.actor.lowercased()) else { return nil }
        return entry.actor
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: entry.time)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: HistoryLayout.timeWidth, alignment: .leading)

            HistoryComputerPill(name: entry.computerName, dropped: dropped, palette: palette)
                .frame(width: HistoryLayout.computerWidth, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: entry.title)
                        .font(.silo(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .layoutPriority(1)
                    if let actor {
                        Text(verbatim: actor)
                            .font(.silo(.caption))
                            .foregroundStyle(palette.ink3)
                    }
                }
                if !entry.detail.isEmpty {
                    Text(verbatim: entry.detail)
                        .font(.silo(.label))
                        .foregroundStyle(palette.ink2)
                }
            }
            .lineLimit(1)

            Spacer(minLength: 12)

            HStack(spacing: 4) {
                navigation
                revert
            }
        }
        .padding(.leading, HistoryLayout.contentLeading)
        .padding(.trailing, 16)
        .padding(.vertical, 6)
        .frame(minHeight: HistoryLayout.rowMinHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? palette.hover : .clear)
        // The rail takes the height the row ends up with.
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette)
                .padding(.leading, HistoryLayout.railLeading)
        }
        .overlay(alignment: .bottom) {
            Hairline(color: palette.line.opacity(0.5))
                .padding(.leading, HistoryLayout.contentLeading)
        }
        .onHover { hovering = $0 }
        .animation(Motion.hover, value: hovering)
    }

    // MARK: Actions

    /// Where a line leads: the receipt a checkpoint ends, the fork that was made, the computer
    /// that was made. Nothing for a computer that is gone.
    @ViewBuilder
    private var navigation: some View {
        switch entry.kind {
        case .checkpoint(let checkpointID, _):
            if isThere {
                Button("Fork") {
                    store.forkComputer(entry.computerID, fromCheckpoint: checkpointID)
                }
                .actionButton(palette, .ghost, compact: true)
                .help("Fork from #\(checkpointID)")
                Button("Open receipt") {
                    store.openCheckpoint(checkpointID)
                }
                .actionButton(palette, .ghost, compact: true)
                .help(store.spanRef(endingAt: checkpointID).map { "Receipt \($0.shortRangeText)" } ?? "")
            }
        case .fork(let forkID, _, _):
            if store.computer(forkID) != nil {
                Button("Open fork") {
                    store.openComputer(forkID, scope: .live)
                }
                .actionButton(palette, .ghost, compact: true)
            }
        case .computerCreated:
            if isThere {
                Button("Open") {
                    store.openComputer(entry.computerID, scope: .live)
                }
                .actionButton(palette, .ghost, compact: true)
            }
        case .restore, .postureChanged, .hostDenied, .hostAllowed, .secretAttached, .secretDetached,
             .linkDecided, .computerDropped, .lifecycleChanged:
            EmptyView()
        }
    }

    /// The opposite of the line, done now, while the store still offers it. A restore asks
    /// first; the others take one click and add a line of their own.
    @ViewBuilder
    private var revert: some View {
        if let label = store.revertLabel(for: entry) {
            if case .restore(_, let savedID) = entry.kind {
                HistoryRestoreButton(
                    store: store, entry: entry, label: label, checkpointID: savedID, palette: palette
                )
            } else {
                Button {
                    store.performRevert(for: entry)
                } label: {
                    Text(verbatim: label)
                }
                .actionButton(palette, .subtle, compact: true)
            }
        }
    }
}

/// The computer a line is about, in the mono of a name. Muted for one that was dropped since.
private struct HistoryComputerPill: View {
    let name: String
    let dropped: Bool
    let palette: Palette

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)

        Text(verbatim: name)
            .font(.siloMono(.label, weight: .medium))
            .foregroundStyle(dropped ? palette.ink3 : palette.ink2)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 5)
            .frame(minHeight: 16)
            .background(shape.fill(dropped ? .clear : palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
            .help(dropped ? "Dropped computer" : "")
            .accessibilityLabel(dropped ? "\(name), dropped" : name)
    }
}

/// Taking a restore back is a restore too: it asks first, in place, and says what Silo keeps
/// before it moves the computer.
private struct HistoryRestoreButton: View {
    @ObservedObject var store: SiloStore
    let entry: HistoryEntry
    let label: String
    let checkpointID: Int
    let palette: Palette

    @State private var confirms = false

    var body: some View {
        Button {
            confirms = true
        } label: {
            Text(verbatim: label)
        }
        .actionButton(palette, .subtle, compact: true)
        .popover(isPresented: $confirms, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Restore \(entry.computerName) to #\(checkpointID)?")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Text("Silo saves the current state as a checkpoint before restoring.")
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Cancel") {
                        confirms = false
                    }
                    .actionButton(palette, .subtle, compact: true)
                    Button("Restore") {
                        confirms = false
                        store.performRevert(for: entry)
                    }
                    .actionButton(palette, .primary, compact: true)
                }
                .padding(.top, 8)
            }
            .padding(8)
            .frame(width: 280, alignment: .leading)
            .popoverSurface(palette)
        }
    }
}
