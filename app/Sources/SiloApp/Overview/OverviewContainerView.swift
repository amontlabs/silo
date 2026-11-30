import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Overview

/// The first screen (`first-screen-branching-timeline`): the links that wait for the owner, only
/// while one waits, above the bar that switches between the timeline of every computer and
/// History.
struct OverviewContainerView: View {
    let store: SiloStore
    let onOpenNewComputer: () -> Void

    /// True while the timeline shows only the computers that are flagged.
    @State private var flaggedOnly = false
    /// History shows only entries of this kind when set.
    @State private var historyCategory: HistoryCategory?

    @Environment(\.palette) private var palette

    var body: some View {
        let links = store.projection?.links ?? []
        let flags = store.overviewMode == .timeline ? OverviewFlags(store: store) : OverviewFlags()
        // The narrowing ends with the last flagged computer, like the pill that asked for it.
        let narrowed = flaggedOnly && !flags.isEmpty

        VStack(spacing: 0) {
            if !links.isEmpty {
                OverviewAsksStrip(store: store, links: links)
                    .transition(.opacity)
            }
            OverviewModeBar(
                store: store, flags: flags, flaggedOnly: $flaggedOnly, historyCategory: $historyCategory,
                onOpenNewComputer: onOpenNewComputer)
            Hairline()
            Group {
                if store.projection == nil {
                    OverviewConnectionState(store: store)
                } else {
                    switch store.overviewMode {
                    case .timeline:
                        OverviewTimelineView(
                            store: store, flags: flags, onlyFlagged: narrowed, onOpenNewComputer: onOpenNewComputer)
                    case .history:
                        OverviewHistoryView(store: store, category: historyCategory)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(palette.canvas)
        .siloAnimation(Motion.select, value: links.isEmpty)
    }
}

// MARK: - Layout

/// The sizes Overview's bars share.
enum OverviewLayout {
    static let barHeight: CGFloat = 36
    static let gutter: CGFloat = 16
    static let askRowHeight: CGFloat = 40
    /// More asks than this scroll, and half a row shows that they do.
    static let visibleAsks = 3
}

// MARK: - Flags

/// The computers the timeline flags, each with the first reason, in plain words. Every reason is
/// read from the engine: a link that waits, a gap in the record, a record that did not check, an
/// action whose outcome is unknown, or a change of state under way.
struct OverviewFlags: Equatable {
    private(set) var reasons: [UInt64: String] = [:]

    init() {}

    @MainActor
    init(store: SiloStore) {
        guard let p = store.projection else { return }
        let waiting = Set(p.links.map(\.computer))
        let unknown = Set(store.pendingActions.filter(\.isUnknown).compactMap(\.summary.computer))
        for c in p.computers {
            if waiting.contains(c.id) {
                reasons[c.id] = "A sign-in link waits"
            } else if store.recordVerifyByComputer[c.id]?.value?.ok == false {
                reasons[c.id] = "The record did not check"
            } else if store.recordsByComputer[c.id]?.value?.lines.contains(where: { $0.kind == .gap }) ?? false {
                reasons[c.id] = "Gap in the record"
            } else if unknown.contains(c.id) {
                reasons[c.id] = "An action's outcome is unknown"
            } else if c.state.isTransitional {
                reasons[c.id] = c.state.title
            }
        }
    }

    var isEmpty: Bool { reasons.isEmpty }
    var count: Int { reasons.count }

    func reason(_ computer: UInt64) -> String? { reasons[computer] }
}

// MARK: - Not connected

/// What Overview shows before the engine's first state lands.
struct OverviewConnectionState: View {
    let store: SiloStore

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 12) {
            switch store.connectionState {
            case .disconnected(let error):
                ConnectionDot(connection: .disconnected)
                Text("Silo's engine is not connected")
                    .font(.silo(.title, weight: .semibold))
                    .foregroundStyle(palette.ink)
                if let error {
                    Text(verbatim: error.userMessage)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                }
                ActionButton(title: "Reconnect now", symbol: "arrow.clockwise", role: .secondary, size: .compact) {
                    store.reconnectNow()
                }
            case .syncing, .live, .resyncing:
                HStack(spacing: 8) {
                    BusySpinner(size: 12, color: palette.ink2)
                    Text("Connecting to Silo's engine…")
                        .font(.silo(.body))
                        .foregroundStyle(palette.ink2)
                }
            }
        }
        .padding(OverviewLayout.gutter)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Asks

/// The links a program inside a computer asked to open in the owner's browser, one row each. The
/// strip is there only while one waits. Each row shows what the engine holds of the link and
/// nothing more.
private struct OverviewAsksStrip: View {
    let store: SiloStore
    let links: [LinkRow]

    @State private var collapsed = false

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            header
            if !collapsed {
                Hairline()
                if links.count > OverviewLayout.visibleAsks {
                    ScrollView(.vertical) { rows }
                        .frame(height: (CGFloat(OverviewLayout.visibleAsks) - 0.5) * OverviewLayout.askRowHeight)
                } else {
                    rows
                }
            }
            Hairline(color: palette.lineStrong)
        }
        .background(palette.plane)
        .clipped()
        .siloAnimation(Motion.select, value: collapsed)
    }

    private var header: some View {
        Button {
            collapsed.toggle()
        } label: {
            HStack(spacing: 8) {
                Rectangle()
                    .fill(palette.amber)
                    .frame(width: 2, height: 14)
                    .accessibilityHidden(true)
                Text(verbatim: links.count == 1 ? "1 link waiting" : "\(links.count) links waiting")
                    .font(.silo(.small, weight: .semibold))
                    .foregroundStyle(palette.amberText)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .rotationEffect(.degrees(collapsed ? -90 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, OverviewLayout.gutter)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .help(collapsed ? "Show waiting links" : "Hide waiting links")
        .accessibilityValue(collapsed ? "Hidden" : "Shown")
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(links, id: \.id) { link in
                OverviewAskRow(store: store, link: link)
            }
        }
    }
}

/// One link: which computer asked, the host and the whole link, the callback port it opens when
/// one is asked, and the answer.
private struct OverviewAskRow: View {
    let store: SiloStore
    let link: LinkRow

    @State private var busy: UserChoice?
    @State private var hovering = false

    @Environment(\.palette) private var palette

    private enum UserChoice { case approve, deny }

    private var computerName: String {
        store.projection?.computer(link.computer)?.name ?? "Computer #\(link.computer)"
    }

    private var host: String {
        URL(string: link.url)?.host() ?? link.url
    }

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2, height: 24)
                .help("Waits for your answer")
                .accessibilityHidden(true)
            StatusBadge(text: computerName)
                .frame(maxWidth: 140, alignment: .leading)
            Text(verbatim: host)
                .font(.silo(.body, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .layoutPriority(1)
            Text(verbatim: link.url)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(minWidth: 40, maxWidth: .infinity, alignment: .leading)
                .help(link.url)
            if let port = link.callbackPort {
                StatusBadge(text: "localhost:\(port)", tone: .attention)
                    .help("Opens a one-shot callback port")
            }
            Text(verbatim: "#\(link.id)")
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .fixedSize()
            ActionButton(title: "Deny", role: .secondary, size: .compact, isBusy: busy == .deny) {
                answer(.deny)
            }
            .disabled(busy == .approve)
            ActionButton(title: "Approve", role: .amber, size: .compact, isBusy: busy == .approve) {
                answer(.approve)
            }
            .disabled(busy == .deny)
        }
        .padding(.horizontal, OverviewLayout.gutter)
        .frame(height: OverviewLayout.askRowHeight)
        .background(hovering ? palette.hover : .clear)
        .onHover { hovering = $0 }
        .siloAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(computerName) asks to open \(host)")
    }

    private func answer(_ choice: UserChoice) {
        guard busy == nil else { return }
        busy = choice
        let id = link.id
        Task {
            switch choice {
            case .approve: await store.perform(.approveLink(link: id))
            case .deny: await store.perform(.denyLink(link: id))
            }
            busy = nil
        }
    }
}

// MARK: - Mode bar

/// `Timeline | History`, and beside it what narrows the mode shown.
private struct OverviewModeBar: View {
    let store: SiloStore
    let flags: OverviewFlags
    @Binding var flaggedOnly: Bool
    @Binding var historyCategory: HistoryCategory?
    let onOpenNewComputer: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            SlidingControl(
                options: OverviewModeOption.all,
                selection: Binding(
                    get: { OverviewModeOption(mode: store.overviewMode) },
                    set: { store.overviewMode = $0.mode }),
                title: { $0.mode.title },
                compact: true)
            switch store.overviewMode {
            case .timeline: timelineControls
            case .history: historyControls
            }
        }
        .padding(.horizontal, OverviewLayout.gutter)
        .frame(height: OverviewLayout.barHeight)
        .background(palette.plane)
    }

    @ViewBuilder private var timelineControls: some View {
        if !flags.isEmpty {
            FilterPill(title: "Flagged", count: flags.count, isSelected: flaggedOnly) {
                flaggedOnly.toggle()
            }
            .help(flaggedOnly ? "Show every computer" : "Show flagged computers only")
        }
        Spacer(minLength: 8)
        let count = store.projection?.computers.count ?? 0
        if count > 0 {
            Text(verbatim: count == 1 ? "1 computer" : "\(count) computers")
                .font(.silo(.small))
                .foregroundStyle(palette.ink3)
                .lineLimit(1)
                .fixedSize()
            ActionButton(title: "New computer", symbol: "plus", role: .ghost, size: .compact) {
                onOpenNewComputer()
            }
        }
    }

    @ViewBuilder private var historyControls: some View {
        let entries = store.visibleHistory
        ViewThatFits(in: .horizontal) {
            categoryPills(entries, counts: true)
            categoryPills(entries, counts: false)
            ScrollView(.horizontal, showsIndicators: false) {
                categoryPills(entries, counts: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        HistoryComputerPicker(store: store)
    }

    private func categoryPills(_ entries: [HistoryEntry], counts: Bool) -> some View {
        HStack(spacing: 4) {
            FilterPill(title: "All", count: counts ? entries.count : nil, isSelected: historyCategory == nil) {
                historyCategory = nil
            }
            ForEach(HistoryCategory.allCases, id: \.self) { category in
                FilterPill(
                    title: category.title,
                    count: counts ? entries.count(where: { $0.category == category }) : nil,
                    isSelected: historyCategory == category
                ) {
                    historyCategory = historyCategory == category ? nil : category
                }
            }
        }
        .fixedSize()
    }
}

/// `OverviewMode` as the sliding control takes it.
private struct OverviewModeOption: Hashable, Identifiable {
    let mode: OverviewMode
    var id: OverviewMode { mode }

    static let all = OverviewMode.allCases.map(OverviewModeOption.init(mode:))
}

/// Narrows History to one computer: the computers there are, in the order of their tabs, then
/// each dropped one History still names.
private struct HistoryComputerPicker: View {
    let store: SiloStore

    @State private var showsChoices = false

    @Environment(\.palette) private var palette

    private struct Choice: Identifiable {
        let id: UInt64
        let name: String
        let dropped: Bool
    }

    private var choices: [Choice] {
        let present = store.projection.map { Set($0.computers.map(\.id)) } ?? []
        var list = store.peerTabOrder.compactMap { id in
            store.projection?.computer(id).map { Choice(id: id, name: $0.name, dropped: false) }
        }
        let gone = store.observedComputerNames.keys.filter { !present.contains($0) }.sorted()
        list += gone.map { Choice(id: $0, name: store.observedComputerNames[$0] ?? "Computer #\($0)", dropped: true) }
        return list
    }

    var body: some View {
        let current = store.historyFilter.map { id in
            choices.first { $0.id == id }?.name ?? store.observedComputerNames[id] ?? "Computer #\(id)"
        }
        Button {
            showsChoices.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: current ?? "All computers")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 140)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(palette.ink2)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(ActionButtonStyle(role: .secondary, compact: true))
        .focusEffectDisabled()
        .help("Show one computer's entries")
        .accessibilityValue(current ?? "All computers")
        .popover(isPresented: $showsChoices, arrowEdge: .bottom) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    row(id: nil, name: "All computers", dropped: false)
                    if !choices.isEmpty {
                        Hairline().padding(.vertical, 4)
                    }
                    ForEach(choices) { choice in
                        row(id: choice.id, name: choice.name, dropped: choice.dropped)
                    }
                }
                .padding(6)
            }
            .frame(width: 240)
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            .background(palette.elevated)
        }
    }

    private func row(id: UInt64?, name: String, dropped: Bool) -> some View {
        let selected = store.historyFilter == id
        return Button {
            showsChoices = false
            store.historyFilter = id
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: name)
                    .font(.silo(.body))
                    .foregroundStyle(dropped ? palette.ink2 : palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if dropped {
                    Text("Dropped")
                        .font(.silo(.caption))
                        .foregroundStyle(palette.ink3)
                }
                Spacer(minLength: 12)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(height: Metrics.regularHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(OverviewMenuRowStyle(selected: selected))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A row of a choice list: lit under the pointer and when picked.
struct OverviewMenuRowStyle: ButtonStyle {
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        OverviewMenuRowBody(configuration: configuration, selected: selected)
    }
}

private struct OverviewMenuRowBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool

    @State private var hovering = false
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        configuration.label
            .background(shape.fill(configuration.isPressed || selected ? palette.activeFill : hovering ? palette.hover : .clear))
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovering)
    }
}
