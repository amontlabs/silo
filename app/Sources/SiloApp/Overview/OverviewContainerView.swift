import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Overview

/// The first screen (`first-screen-branching-timeline`): the sign-ins that wait for the owner,
/// only while one waits, above the bar that switches between the timeline of every computer and
/// History.
struct OverviewContainerView: View {
    let store: SiloStore
    let onOpenNewComputer: () -> Void

    /// True while the timeline shows only the computers that are flagged.
    @State private var flaggedOnly = false
    /// History shows only entries of this kind when set.
    @State private var historyCategory: HistoryCategory?
    @State private var gaps = OverviewGapIndex()

    @Environment(\.palette) private var palette

    var body: some View {
        let links = store.projection?.links ?? []
        let flags = OverviewFlags(store: store, gaps: gaps)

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
                            store: store, flags: flags, gaps: gaps, onlyFlagged: flaggedOnly && !flags.isEmpty,
                            onOpenNewComputer: onOpenNewComputer)
                    case .history:
                        OverviewHistoryView(store: store, category: historyCategory)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(palette.canvas)
        .siloAnimation(Motion.select, value: links.isEmpty)
        // The narrowing ends with the last flagged computer, like the pill that asked for it, and
        // never comes back on its own with the next one.
        .onChange(of: flags.isEmpty) { _, empty in
            if empty { flaggedOnly = false }
        }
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

// MARK: - Gaps

/// When each computer's record says something is missing, read once per record read: a record
/// holds up to ten thousand lines, and Overview asks on every change of state.
@MainActor
final class OverviewGapIndex {
    private struct Key: Equatable {
        let count: Int
        let first: UInt64?
        let last: UInt64?
    }

    private var cache: [UInt64: (key: Key, times: [Int64])] = [:]

    /// The times of the gaps in the record of `computer`, oldest first.
    func gaps(_ computer: UInt64, in store: SiloStore) -> [Int64] {
        guard let lines = store.recordsByComputer[computer]?.value?.lines else { return [] }
        let key = Key(count: lines.count, first: lines.first?.seq, last: lines.last?.seq)
        if let hit = cache[computer], hit.key == key { return hit.times }
        let times = lines.filter { $0.kind == .gap }.map(\.timeNs)
        cache[computer] = (key, times)
        return times
    }
}

// MARK: - Flags

/// The computers the timeline flags, each with the first reason, in plain words. Every reason is
/// an alert read from the engine: a sign-in that waits, a record that did not check, a gap in the
/// record, or an action whose outcome is unknown.
struct OverviewFlags: Equatable {
    private(set) var reasons: [UInt64: String] = [:]

    @MainActor
    init(store: SiloStore, gaps: OverviewGapIndex) {
        guard let p = store.projection else { return }
        let waiting = Set(p.links.map(\.computer))
        let unknown = Set(store.pendingActions.filter(\.isUnknown).compactMap(\.summary.computer))
        for c in p.computers {
            if waiting.contains(c.id) {
                reasons[c.id] = "A sign-in waits"
            } else if store.recordVerifyByComputer[c.id]?.value?.ok == false {
                reasons[c.id] = "The record did not check"
            } else if !gaps.gaps(c.id, in: store).isEmpty {
                reasons[c.id] = "Gap in the record"
            } else if unknown.contains(c.id) {
                reasons[c.id] = "An action's outcome is unknown"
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

    /// The answer given to each link of the history shown. It holds until the link is gone from
    /// the engine's state, the call failed, the action it became is no longer pending, or the
    /// state is read again.
    @State private var answers: [UInt64: Answer] = [:]

    private struct Answer: Equatable {
        let choice: OverviewAskRow.Choice
        /// The call has returned.
        var returned = false
        /// The store's pending action the call became, while it is pending.
        var action: UInt64?
    }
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
        .onChange(of: links.map(\.id)) { _, present in
            answers = answers.filter { present.contains($0.key) }
        }
        .onChange(of: store.projection?.history) { answers = [:] }
        // An answer whose action was pending is over once the store resolves it, whatever its
        // outcome: a link still there can be answered again.
        .onChange(of: store.pendingActions.map(\.id)) { _, pending in
            answers = answers.filter { $0.value.action.map(pending.contains) ?? true }
        }
        // The state was read again: an answer already returned with nothing pending holds no
        // longer; the state read says whether the link is still there.
        .onChange(of: store.epoch) {
            answers = answers.filter { !$0.value.returned || $0.value.action != nil }
        }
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
                Text(verbatim: links.count == 1 ? "1 sign-in waiting" : "\(links.count) sign-ins waiting")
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
        }
        .buttonStyle(OverviewRowButtonStyle())
        .focusEffectDisabled()
        .help(collapsed ? "Show waiting sign-ins" : "Hide waiting sign-ins")
        .accessibilityValue(collapsed ? "Hidden" : "Shown")
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(links, id: \.id) { link in
                OverviewAskRow(store: store, link: link, busy: answers[link.id]?.choice) { choice in
                    answer(link.id, choice)
                }
            }
        }
    }

    /// Sends the answer. The row stays busy until the engine's state no longer holds the link,
    /// never only because the call returned: a denial ends without an operation, before the
    /// state shows it. It frees the row at once when the call was not sent or failed.
    private func answer(_ link: UInt64, _ choice: OverviewAskRow.Choice) {
        guard answers[link] == nil else { return }
        answers[link] = Answer(choice: choice)
        let history = store.projection?.history
        let mark = OverviewNoticeMark(store)
        Task {
            let id = switch choice {
            case .open: await store.perform(.approveLink(link: link))
            case .deny: await store.perform(.denyLink(link: link))
            }
            // Cleared meanwhile, or of another history: nothing to keep.
            guard store.projection?.history == history, answers[link] != nil else { return }
            let pending = id.flatMap { id in store.pendingActions.contains { $0.id == id } ? id : nil }
            let gone = !(store.projection?.links.contains { $0.id == link } ?? false)
            if id == nil || gone || (pending == nil && mark.failed(since: store)) {
                answers[link] = nil
            } else {
                answers[link]?.returned = true
                answers[link]?.action = pending
            }
        }
    }
}

/// One link: which computer asked, where the link leads, the callback port it opens when one is
/// asked, and the answer.
struct OverviewAskRow: View {
    enum Choice: Equatable { case open, deny }

    let store: SiloStore
    let link: LinkRow
    let busy: Choice?
    let answer: (Choice) -> Void

    @State private var hovering = false

    @Environment(\.palette) private var palette

    private var computerName: String {
        store.projection?.computer(link.computer)?.name ?? "Computer #\(link.computer)"
    }

    /// The host the link leads to, only when the link names it plainly: http or https, with no
    /// user part and no character a browser might read another way, and a host written as it
    /// reads, in ASCII letters, digits, dots and dashes, with no label in punycode. Otherwise
    /// only the link itself is shown, exactly as the engine holds it.
    static func plainHost(of url: String) -> String? {
        guard !url.contains("\\"), !url.contains("@"), let parts = URLComponents(string: url),
              parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.percentEncodedHost, !host.isEmpty,
              host.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "." || $0 == "-") }),
              !host.split(separator: ".").contains(where: { $0.lowercased().hasPrefix("xn--") })
        else { return nil }
        return host
    }

    var body: some View {
        let live = store.connectionState.isLive
        let host = Self.plainHost(of: link.url)

        HStack(spacing: 10) {
            Rectangle()
                .fill(palette.amber)
                .frame(width: 2, height: 24)
                .help("Waits for your answer")
                .accessibilityHidden(true)
            OverviewNameTag(name: computerName)
                .frame(maxWidth: 140, alignment: .leading)
            if let host {
                Text(verbatim: host)
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            Text(verbatim: link.url)
                .font(.siloMono(.small))
                .foregroundStyle(host == nil ? palette.ink : palette.ink2)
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
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .fixedSize()
            ActionButton(title: "Deny", role: .secondary, size: .compact, isBusy: busy == .deny) {
                answer(.deny)
            }
            .disabled(!live || busy == .open)
            ActionButton(title: "Open in browser", role: .amber, size: .compact, isBusy: busy == .open) {
                answer(.open)
            }
            .disabled(!live || busy == .deny)
        }
        .padding(.horizontal, OverviewLayout.gutter)
        .frame(height: OverviewLayout.askRowHeight)
        .background(hovering ? palette.hover : .clear)
        .onHover { hovering = $0 }
        .siloAnimation(Motion.hover, value: hovering)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(computerName) asks to open \(link.url)")
    }
}

/// A computer's name in a small tag that shortens a long name instead of overflowing.
struct OverviewNameTag: View {
    let name: String

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(verbatim: name)
            .font(.siloMono(.small, weight: .medium))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 5)
            .frame(minHeight: 16)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
            .help(name)
    }
}

// MARK: - Notices

/// Where the store's notices stood before a call. The store tells a refused or failed call only
/// by a notice, and notices are numbered in order, so a new one of warning or error since the
/// mark says the call did not go through.
@MainActor
struct OverviewNoticeMark {
    private let last: UInt64

    init(_ store: SiloStore) {
        last = store.toasts.items.map(\.id).max() ?? 0
    }

    func failed(since store: SiloStore) -> Bool {
        failure(since: store) != nil
    }

    /// The newest warning or error notice since the mark: why the call did not go through.
    func failure(since store: SiloStore) -> String? {
        store.toasts.items.last { $0.id > last && ($0.kind == .error || $0.kind == .warning) }?.message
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
                .foregroundStyle(palette.ink2)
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
        // Said in the bar, where it never moves the list under the pointer.
        if store.historyIsPartial {
            StatusBadge(text: "May be incomplete", mono: false)
                .help("History may be missing some entries")
        }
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
        let byId = Dictionary((store.projection?.computers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var list = store.peerTabOrder.compactMap { id in
            byId[id].map { Choice(id: id, name: $0.name, dropped: false) }
        }
        let gone = store.observedComputerNames.keys.filter { byId[$0] == nil }.sorted()
        list += gone.map { Choice(id: $0, name: store.observedComputerNames[$0] ?? "Computer #\($0)", dropped: true) }
        return list
    }

    var body: some View {
        let current = store.historyFilter.map { id in
            store.projection?.computer(id)?.name ?? store.observedComputerNames[id] ?? "Computer #\(id)"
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
                    let list = choices
                    if !list.isEmpty {
                        Hairline().padding(.vertical, 4)
                    }
                    ForEach(list) { choice in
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
                        .foregroundStyle(palette.ink2)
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
        }
        .buttonStyle(OverviewRowButtonStyle(selected: selected, radius: Metrics.Radius.control))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Row button

/// A row that is a button: lit under the pointer, when pressed and when picked, with the
/// family's focus ring drawn inside it so a list or a scroll view never cuts it off.
struct OverviewRowButtonStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        OverviewRowButtonBody(configuration: configuration, selected: selected, radius: radius)
    }
}

private struct OverviewRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let radius: CGFloat

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        configuration.label
            .background(shape.fill(fill))
            .overlay {
                shape
                    .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                    .opacity(isEnabled && isFocused ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovering)
    }

    private var fill: Color {
        if configuration.isPressed || selected { return palette.activeFill }
        return isEnabled && hovering ? palette.hover : .clear
    }
}
