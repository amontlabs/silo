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
    @State private var gaps = OverviewGapIndex()

    @Environment(\.palette) private var palette

    var body: some View {
        let links = store.projection?.links ?? []
        let flags = OverviewFlags(store: store, gaps: gaps)
        // History's filters are the store's, so they outlast this view while a computer is open.
        @Bindable var store = store

        VStack(spacing: 0) {
            if !links.isEmpty {
                OverviewAsksStrip(store: store, links: links)
                    .transition(.opacity)
            }
            OverviewModeBar(
                store: store, flags: flags, flaggedOnly: $flaggedOnly,
                historyCategories: $store.historyCategories, historyComputers: $store.historyComputers,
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
                        OverviewHistoryView(
                            store: store, categories: store.historyCategories, computers: store.historyComputers)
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
        // A computer the store was asked to narrow History to becomes one of the picked
        // computers, so one set of filters says what History shows.
        .onChange(of: store.historyFilter, initial: true) { _, id in
            guard let id else { return }
            store.historyComputers.insert(id)
            store.historyFilter = nil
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
    @Binding var historyCategories: Set<HistoryCategory>
    @Binding var historyComputers: Set<UInt64>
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
        HistoryFilterBar(store: store, categories: $historyCategories, computers: $historyComputers)
        // Said in the bar, where it never moves the list under the pointer.
        if store.historyIsPartial {
            StatusBadge(text: "May be incomplete", mono: false)
                .help("History may be missing some entries")
        }
    }
}

/// `OverviewMode` as the sliding control takes it.
private struct OverviewModeOption: Hashable, Identifiable {
    let mode: OverviewMode
    var id: OverviewMode { mode }

    static let all = OverviewMode.allCases.map(OverviewModeOption.init(mode:))
}

// MARK: - History filters

/// One thing History can be narrowed to: a kind of entry or a computer.
private enum HistoryFilterItem: Hashable {
    case category(HistoryCategory)
    case computer(UInt64)
}

/// A computer History can be narrowed to. `state` is nil for a computer that was dropped.
struct HistoryFilterComputer: Identifiable, Hashable {
    let id: UInt64
    let name: String
    let state: ComputerState?
}

extension HistoryCategory {
    /// The symbol that marks the kind in History's filters.
    fileprivate var filterSymbol: String {
        switch self {
        case .checkpoint: "smallcircle.filled.circle"
        case .fork: "arrow.triangle.branch"
        case .restore: "arrow.counterclockwise"
        case .boundary: "network"
        case .lifecycle: "power"
        }
    }
}

extension SiloStore {
    /// The computers History can be narrowed to: those there are, in the order of their tabs,
    /// then each dropped one History still names, those dropped before the app started too.
    var historyFilterComputers: [HistoryFilterComputer] {
        let byId = Dictionary((projection?.computers ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var list = peerTabOrder.compactMap { id in
            byId[id].map { HistoryFilterComputer(id: id, name: $0.name, state: $0.state) }
        }
        let listed = Set(list.map(\.id))
        var gone = Set(observedComputerNames.keys)
        gone.formUnion(historyEntries.compactMap(\.computer))
        list += gone.filter { byId[$0] == nil && !listed.contains($0) }.sorted().map { id in
            HistoryFilterComputer(
                id: id, name: observedComputerNames[id] ?? historyComputerNames[id] ?? "Computer #\(id)", state: nil)
        }
        return list
    }
}

/// History's filters: a field that finds a kind of entry or a computer as it is typed, then each
/// one picked as a tag, kinds first and computers after, each taken off by its ×. Tags of one
/// group widen History, and the two groups narrow each other.
private struct HistoryFilterBar: View {
    let store: SiloStore
    @Binding var categories: Set<HistoryCategory>
    @Binding var computers: Set<UInt64>

    @State private var choosing = false

    @Environment(\.palette) private var palette

    private var count: Int { categories.count + computers.count }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                choosing.toggle()
            } label: {
                Text(count == 0 ? "Filter categories or computers" : "Add filter")
            }
            .buttonStyle(HistoryFilterFieldStyle())
            .focusEffectDisabled()
            .help("Filter by kind or computer")
            .accessibilityLabel("Filter categories or computers")
            .accessibilityValue(count == 0 ? "No filters" : count == 1 ? "1 filter" : "\(count) filters")
            .popover(isPresented: $choosing, arrowEdge: .bottom) {
                HistoryFilterChoices(store: store, categories: $categories, computers: $computers) {
                    choosing = false
                }
            }
            tags
            if count > 0 {
                ActionButton(title: "Clear", role: .ghost, size: .compact) {
                    categories = []
                    computers = []
                }
                .help("Remove every filter")
            }
        }
    }

    /// The picked filters, in a row that scrolls sideways instead of widening the bar.
    private var tags: some View {
        let kinds = HistoryCategory.allCases.filter { categories.contains($0) }
        let known = store.historyFilterComputers.filter { computers.contains($0.id) }
        let unknown = computers.subtracting(known.map(\.id)).sorted().map {
            HistoryFilterComputer(id: $0, name: "Computer #\($0)", state: nil)
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(kinds, id: \.self) { kind in
                    HistoryFilterTag(kind: .category, symbol: kind.filterSymbol, title: kind.title) {
                        _ = categories.remove(kind)
                    }
                }
                if !kinds.isEmpty && !computers.isEmpty {
                    Hairline(color: palette.lineStrong, vertical: true)
                        .frame(height: 14)
                        .padding(.horizontal, 4)
                }
                ForEach(known + unknown) { computer in
                    HistoryFilterTag(
                        kind: .computer, symbol: "desktopcomputer", title: computer.name, dropped: computer.state == nil
                    ) {
                        _ = computers.remove(computer.id)
                    }
                }
            }
            .padding(.horizontal, 3)
            .frame(maxHeight: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: OverviewLayout.barHeight)
    }
}

/// The field that opens History's filter choices: it looks like the field it opens.
private struct HistoryFilterFieldStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HistoryFilterFieldBody(configuration: configuration)
    }
}

private struct HistoryFilterFieldBody: View {
    let configuration: ButtonStyleConfiguration

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        // A button that opens the choices: a click shows no ring, Tab does.
        FieldShell(compact: true, symbol: "line.3.horizontal.decrease", isFocused: isEnabled && isFocused, keyboardOnly: true) {
            configuration.label
                .font(.silo(Metrics.controlTextSize(compact: true)))
                .foregroundStyle(hovering || configuration.isPressed ? palette.ink2 : palette.ink3)
                .lineLimit(1)
                .fixedSize()
        }
        .onHover { hovering = isEnabled && $0 }
        .siloAnimation(Motion.hover, value: hovering)
    }
}

/// One picked filter: its mark, its name and the × that takes it off. A computer's tag stands
/// on the raised surface with the stronger border, a kind's on the plain one, so the two groups
/// read apart at a glance.
private struct HistoryFilterTag: View {
    enum Kind { case category, computer }

    let kind: Kind
    let symbol: String
    let title: String
    var dropped = false
    let remove: @MainActor () -> Void

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.silo(.small, weight: .medium))
                .foregroundStyle(dropped ? palette.ink2 : palette.ink)
                .strikethrough(dropped, color: palette.ink2)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
                .help(dropped ? "\(title), dropped" : title)
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(OverviewRowButtonStyle(radius: Metrics.Radius.badge))
            .focusEffectDisabled()
            .help("Remove filter")
            .accessibilityLabel("Remove \(title)")
        }
        .padding(.leading, 7)
        .padding(.trailing, 3)
        .frame(height: Metrics.compactHeight)
        .background(shape.fill(kind == .computer ? palette.elevated : palette.hover))
        .overlay(shape.strokeBorder(kind == .computer ? palette.lineStrong : palette.line, lineWidth: 1 / max(displayScale, 1)))
        .fixedSize()
        .accessibilityElement(children: .contain)
    }
}

/// What the filter field opens: a search over the kinds of entry and the computers, in two
/// groups, each choice with how many entries it holds under the other group's filters. A choice
/// is picked or taken off by a click, or by the arrows and Return; the search empties after each,
/// so the next can be typed at once.
private struct HistoryFilterChoices: View {
    let store: SiloStore
    @Binding var categories: Set<HistoryCategory>
    @Binding var computers: Set<UInt64>
    let close: @MainActor () -> Void

    @State private var query = ""
    /// The choice the arrows moved to, while it is listed.
    @State private var highlighted: HistoryFilterItem?
    @FocusState private var fieldFocused: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.palette) private var palette

    private static let rowHeight: CGFloat = 28

    /// The quietest ink in the popover. `ink3` holds its contrast only on an opaque surface;
    /// over Liquid Glass, whatever shows through can lower it, so the quiet text takes `ink2`.
    private var quietInk: Color {
        OverviewPopoverSurface.isGlass(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? palette.ink2 : palette.ink3
    }

    var body: some View {
        let needle = query.trimmingCharacters(in: .whitespaces)
        let kinds = HistoryCategory.allCases.filter { needle.isEmpty || $0.title.localizedStandardContains(needle) }
        let machines = store.historyFilterComputers.filter { needle.isEmpty || $0.name.localizedStandardContains(needle) }
        let items = kinds.map(HistoryFilterItem.category) + machines.map { HistoryFilterItem.computer($0.id) }
        let picked = pickedItem(in: items, searching: !needle.isEmpty)
        let counts = entryCounts()

        VStack(spacing: 0) {
            field(items, picked: picked)
            Hairline()
            if items.isEmpty {
                Text("No matching filters.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .frame(height: Self.rowHeight + 12)
            } else {
                ScrollViewReader { scroller in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 0) {
                            if !kinds.isEmpty {
                                section("Categories")
                                ForEach(kinds, id: \.self) { kind in
                                    row(
                                        .category(kind), symbol: kind.filterSymbol, title: kind.title, state: nil,
                                        dropped: false, count: counts.categories[kind] ?? 0,
                                        selected: categories.contains(kind), highlighted: picked == .category(kind))
                                }
                            }
                            if !kinds.isEmpty && !machines.isEmpty {
                                Hairline().padding(.vertical, 4)
                            }
                            if !machines.isEmpty {
                                section("Computers")
                                ForEach(machines) { computer in
                                    row(
                                        .computer(computer.id), symbol: "desktopcomputer", title: computer.name,
                                        state: computer.state, dropped: computer.state == nil,
                                        count: counts.computers[computer.id] ?? 0,
                                        selected: computers.contains(computer.id),
                                        highlighted: picked == .computer(computer.id))
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 360)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: picked) { _, item in
                        if let item { scroller.scrollTo(item) }
                    }
                }
            }
        }
        .frame(width: 300)
        .overviewPopoverSurface()
        .onAppear { fieldFocused = true }
        .onChange(of: query) { highlighted = nil }
        .onExitCommand { close() }
    }

    // MARK: Parts

    private func field(_ items: [HistoryFilterItem], picked: HistoryFilterItem?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(quietInk)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if query.isEmpty {
                    Text("Filter categories or computers")
                        .foregroundStyle(quietInk)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $query)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($fieldFocused)
                    .onSubmit { toggle(picked) }
                    .onKeyPress(.downArrow) {
                        move(1, in: items, from: picked)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        move(-1, in: items, from: picked)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                    .accessibilityLabel("Filter categories or computers")
            }
            .font(.silo(.body))
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
    }

    private func section(_ title: String) -> some View {
        SectionHeader(title, color: quietInk)
            .padding(.horizontal, 8)
            .frame(height: 24)
    }

    private func row(
        _ item: HistoryFilterItem, symbol: String, title: String, state: ComputerState?, dropped: Bool,
        count: Int, selected: Bool, highlighted: Bool
    ) -> some View {
        Button {
            toggle(item)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(.silo(.body))
                    .foregroundStyle(dropped ? palette.ink2 : palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let state {
                    ComputerStatusMark(state: state)
                }
                if dropped {
                    StatusBadge(text: "Dropped", mono: false)
                }
                Spacer(minLength: 12)
                Text(verbatim: "\(count)")
                    .font(.siloMono(.small))
                    .monospacedDigit()
                    .foregroundStyle(quietInk)
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .frame(width: 12)
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
        }
        .buttonStyle(OverviewRowButtonStyle(selected: highlighted, radius: Metrics.Radius.control, concentric: true))
        .focusEffectDisabled()
        .id(item)
        .onHover { inside in
            if inside { self.highlighted = item }
        }
        .accessibilityValue(count == 1 ? "1 entry" : "\(count) entries")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Choosing

    /// How many entries each kind holds among the picked computers, and each computer among
    /// the picked kinds.
    private func entryCounts() -> (categories: [HistoryCategory: Int], computers: [UInt64: Int]) {
        var kinds: [HistoryCategory: Int] = [:]
        var machines: [UInt64: Int] = [:]
        for entry in store.visibleHistory {
            if computers.isEmpty || entry.computer.map(computers.contains) == true {
                kinds[entry.category, default: 0] += 1
            }
            if categories.isEmpty || categories.contains(entry.category), let id = entry.computer {
                machines[id, default: 0] += 1
            }
        }
        return (kinds, machines)
    }

    /// The choice Return acts on: the one the arrows or the pointer moved to while it is listed,
    /// else the first match of a search.
    private func pickedItem(in items: [HistoryFilterItem], searching: Bool) -> HistoryFilterItem? {
        if let highlighted, items.contains(highlighted) { return highlighted }
        return searching ? items.first : nil
    }

    private func move(_ step: Int, in items: [HistoryFilterItem], from current: HistoryFilterItem?) {
        guard !items.isEmpty else { return }
        guard let current, let index = items.firstIndex(of: current) else {
            highlighted = step > 0 ? items.first : items.last
            return
        }
        highlighted = items[(index + step + items.count) % items.count]
    }

    private func toggle(_ item: HistoryFilterItem?) {
        guard let item else { return }
        switch item {
        case .category(let kind): categories.formSymmetricDifference([kind])
        case .computer(let id): computers.formSymmetricDifference([id])
        }
        query = ""
        fieldFocused = true
    }
}

// MARK: - Row button

/// A row that is a button: lit under the pointer, when pressed and when picked, with the
/// family's focus ring drawn inside it so a list or a scroll view never cuts it off.
struct OverviewRowButtonStyle: ButtonStyle {
    var selected = false
    var radius: CGFloat = 0
    /// On macOS 26 the corners follow those of the container the row sits in, as a menu's rows
    /// follow the menu's, and are never tighter than `radius`.
    var concentric = false

    func makeBody(configuration: Configuration) -> some View {
        OverviewRowButtonBody(configuration: configuration, selected: selected, radius: radius, concentric: concentric)
    }
}

private struct OverviewRowButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let selected: Bool
    let radius: CGFloat
    let concentric: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        if concentric {
            if #available(macOS 26, *) {
                let shape = ConcentricRectangle(corners: .concentric(minimum: .fixed(radius)), isUniform: true)
                // The shape cannot be inset, so the ring is drawn half its width inside the row.
                row(shape) {
                    shape
                        .stroke(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                        .padding(Metrics.focusRingWidth / 2)
                }
            } else {
                rounded
            }
        } else {
            rounded
        }
    }

    private var rounded: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return row(shape) {
            shape.strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
        }
    }

    private func row<S: Shape, Ring: View>(_ shape: S, @ViewBuilder ring: () -> Ring) -> some View {
        configuration.label
            .background(shape.fill(fill))
            .overlay {
                ring()
                    .opacity(isEnabled && isFocused && KeyboardFocusTracker.shared.isKeyboardNavigating ? 1 : 0)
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

// MARK: - Popover surface

/// The surface under a popover's content. On macOS 26 a popover is Liquid Glass of its own, and
/// an opaque fill would cover it; the fill stays on macOS 15, and when the person asked the Mac to
/// reduce transparency or increase contrast, where the popover is opaque.
struct OverviewPopoverSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.palette) private var palette

    /// Whether the popover shows the system's Liquid Glass rather than the opaque fill.
    static func isGlass(reduceTransparency: Bool, highContrast: Bool) -> Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: highContrast)
    }

    func body(content: Content) -> some View {
        content.background(Self.isGlass(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? Color.clear : palette.elevated)
    }
}

extension View {
    func overviewPopoverSurface() -> some View {
        modifier(OverviewPopoverSurface())
    }
}
