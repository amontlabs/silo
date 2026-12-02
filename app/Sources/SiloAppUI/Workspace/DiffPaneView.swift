import SiloAppCore
import SiloClient
import SwiftUI

/// The files that changed between two checkpoints: the engine's diff, and beside it the
/// `file_change` facts the record and the receipt hold for the same span. When the engine cannot
/// diff yet, it says so, and only the recorded facts are shown: no change is ever made up. When
/// Silo missed part of the span, the list says it may be incomplete.
struct DiffPaneView: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope

    /// The ends picked in Live. An end not picked follows the checkpoints: `to` the newest,
    /// `from` the one before `to`.
    @State private var livePick = LiveDiffPick()
    @State private var selectedPath: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computerId)
        let order = liveOrder(checkpoints)
        let pair = comparedPair(order)
        let key = pair.map { DiffKey(computer: computerId, from: $0.from, to: $0.to) }
        let facts = recordedFacts(pair: pair)
        VStack(spacing: 0) {
            DiffHeader(
                scope: scope, order: order, rows: fromRows(order, checkpoints: checkpoints), pair: pair,
                diffRows: key.flatMap { store.diffCache[$0]?.value }, livePick: $livePick)
            Hairline()
            content(key: key, pair: pair, facts: facts)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.canvas)
        .task(id: WorkspaceReload(id: key, store: store)) {
            guard let key, store.connectionState.isLive else { return }
            await store.loadDiff(key)
        }
        .onChange(of: key) { selectedPath = nil }
        .onChange(of: order) { _, order in livePick = livePick.reconciled(with: order) }
    }

    // MARK: Which checkpoints

    /// The checkpoints Live can compare, oldest first: the one this computer was forked from,
    /// then its own.
    private func liveOrder(_ checkpoints: [CheckpointRow]) -> LiveDiffPair.Order {
        LiveDiffPair.Order(
            base: store.projection?.computer(computerId)?.parentCheckpoint, checkpoints: checkpoints.map(\.id))
    }

    /// The rows the From picker lists: the checkpoint this computer was forked from, when it is
    /// read, then the computer's own.
    private func fromRows(_ order: LiveDiffPair.Order, checkpoints: [CheckpointRow]) -> [CheckpointRow] {
        guard let base = order.base, let row = WorkspaceScoping.checkpoint(base, store: store) else { return checkpoints }
        return [row] + checkpoints
    }

    /// The two checkpoints compared: the receipt's, or in Live the two picked, by default the
    /// last checkpoint and the one before it.
    private func comparedPair(_ order: LiveDiffPair.Order) -> (from: UInt64, to: UInt64)? {
        switch scope {
        case .receipt(let span):
            guard let from = span.from ?? WorkspaceScoping.previousCheckpoint(before: span.to, store: store, computer: computerId) else { return nil }
            return (from, span.to)
        case .live:
            guard let pair = livePick.resolved(in: order) else { return nil }
            return (pair.from, pair.to)
        }
    }

    // MARK: Recorded facts

    private struct RecordedFacts {
        var span: WorkspaceSpan?
        var lines: [PresentedRecordLine] = []
        var receipt: [PresentedFact] = []
        /// The receipt read holds more facts than the engine sent: how many more.
        var receiptLeftOut: Int?
        var isEmpty: Bool { lines.isEmpty && receipt.isEmpty }
    }

    /// The `file_change` facts of the span compared: the receipt's span, or in Live the span
    /// between the two checkpoints picked.
    private func recordedFacts(pair: (from: UInt64, to: UInt64)?) -> RecordedFacts {
        var facts = RecordedFacts()
        let factScope: ComputerScope
        switch scope {
        case .receipt(let span):
            factScope = scope
            let key = WorkspaceScoping.receiptKey(computer: computerId, span: span)
            if let presentation = store.receiptPresentation(key) {
                let all = WorkspaceReceiptFacts(presentation)
                facts.receipt = all.items.filter { $0.factKind == .fileChange }
                facts.receiptLeftOut = all.leftOut
            }
        case .live:
            guard let pair else { return facts }
            factScope = .receipt(ReceiptSpan(from: pair.from, to: pair.to))
        }
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: factScope, receiptShown: !scope.isLive)
        facts.span = span
        facts.lines = span.receiptLines.filter { $0.kind == .fileChange }.map(PresentedRecordLine.init)
        return facts
    }

    // MARK: Content

    @ViewBuilder
    private func content(key: DiffKey?, pair: (from: UInt64, to: UInt64)?, facts: RecordedFacts) -> some View {
        if let key, let pair {
            let state = store.diffCache[key]
            if let rows = state?.value {
                if rows.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            WorkspaceNotice(symbol: "equal.circle", text: "No files changed between #\(pair.from) and #\(pair.to).")
                                .padding(.horizontal, WorkspaceMetrics.gutter)
                                .padding(.top, 8)
                            factsList(facts)
                        }
                    }
                    .workspaceHardScrollTop()
                } else {
                    HStack(spacing: 0) {
                        DiffFileList(rows: rows, selection: $selectedPath)
                            .frame(width: 320)
                        Hairline(vertical: true)
                        DiffFileDetail(
                            store: store, computerId: computerId,
                            row: rows.first { $0.path == selectedPath } ?? rows[0], lines: facts.lines, span: facts.span)
                    }
                }
            } else if state?.unsupportedReason != nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        DiffUnavailableCard(pair: pair, reason: state?.unsupportedReason)
                            .padding(.horizontal, WorkspaceMetrics.gutter)
                        factsList(facts)
                    }
                    .padding(.vertical, WorkspaceMetrics.gutter)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .workspaceHardScrollTop()
            } else if let error = state?.error {
                VStack(spacing: 8) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                        .fixedSize()
                    ActionButton(title: "Try again", role: .secondary, size: .compact) {
                        Task { await store.loadDiff(key) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                    .fixedSize()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                WorkspaceLoadingLine(text: "Reading the diff of #\(pair.from) → #\(pair.to)")
                    .fixedSize()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                noPairNotice()
                    .fixedSize()
                    .padding(WorkspaceMetrics.gutter)
                if facts.span != nil { factsList(facts) }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func noPairNotice() -> some View {
        let state = store.checkpointsByComputer[computerId]
        if state?.value == nil, let reason = state?.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if state?.value == nil, let error = state?.error {
            VStack(alignment: .leading, spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadCheckpoints(computer: computerId) }
                }
            }
        } else if state?.value == nil, !store.connectionState.isLive {
            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
        } else if state?.value == nil {
            WorkspaceLoadingLine(text: "Reading the checkpoints of this computer")
        } else if case .receipt(let span) = scope {
            WorkspaceNotice(symbol: "info.circle", text: "#\(span.to) is the first checkpoint of this computer, so there is none before it to compare.")
        } else {
            WorkspaceNotice(symbol: "info.circle", text: "Save two checkpoints to compare their files.")
        }
    }

    /// The recorded file changes of the span, said plainly: read, reading, failed, cut, with a
    /// gap, or none.
    @ViewBuilder
    private func factsList(_ facts: RecordedFacts) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let span = facts.span {
                WorkspaceSpanNotices(span: span)
                if WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                } else if facts.isEmpty, span.gapCount == 0, !span.isCut, facts.receiptLeftOut == nil {
                    WorkspaceNotice(symbol: "doc", text: "The record holds no file change for this span.")
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                }
            }
            if !facts.receipt.isEmpty {
                SectionHeader("File changes in the receipt")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .padding(.top, 4)
                ForEach(Array(facts.receipt.enumerated()), id: \.offset) { _, fact in
                    DiffFactRow(kind: fact.kind, alert: false, text: fact.text, trailing: nil)
                }
            }
            if let leftOut = facts.receiptLeftOut {
                WorkspaceNotice(
                    symbol: "square.and.arrow.up",
                    text: leftOut == 1
                        ? "The receipt holds 1 more fact than shown here. Export it to read all."
                        : "The receipt holds \(leftOut) more facts than shown here. Export it to read all.")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
            }
            if !facts.lines.isEmpty {
                SectionHeader("File changes in the record")
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .padding(.top, 8)
                ForEach(facts.lines) { row in
                    DiffFactRow(
                        kind: row.kind, alert: row.kind != .opinion && WorkspaceRecordText.isAlert(row.line),
                        text: WorkspaceRecordText.summary(row.line), trailing: WorkspaceFormat.clock(row.line.time))
                }
            }
        }
    }
}

// MARK: - Header

private struct DiffHeader: View {
    let scope: ComputerScope
    let order: LiveDiffPair.Order
    /// The checkpoints the pickers list, oldest first, with the one forked from ahead of them.
    let rows: [CheckpointRow]
    let pair: (from: UInt64, to: UInt64)?
    let diffRows: [DiffRow]?
    @Binding var livePick: LiveDiffPick

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            switch scope {
            case .receipt:
                Text("Files")
                    .font(.silo(.small, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                if let pair {
                    Text(verbatim: "#\(pair.from) → #\(pair.to)")
                        .font(.siloMono(.small, weight: .semibold))
                        .foregroundStyle(palette.ink)
                }
            case .live:
                let shown = livePick.resolved(in: order)
                DiffCheckpointPicker(
                    title: "From", value: shown?.from, checkpoints: rows,
                    choices: Set(shown?.fromChoices(in: order) ?? [])
                ) { from in
                    livePick = livePick.picking(from: from, in: order)
                }
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
                DiffCheckpointPicker(
                    title: "To", value: shown?.to, checkpoints: rows.filter { $0.id != order.base },
                    choices: shown == nil ? [] : Set(LiveDiffPick.toChoices(in: order))
                ) { to in
                    livePick = livePick.picking(to: to, in: order)
                }
            }
            Spacer(minLength: 8)
            if let diffRows, !diffRows.isEmpty {
                DiffCounts(rows: diffRows)
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.subBarHeight)
    }
}

/// One end of the Live pair. A checkpoint that end cannot take is listed but cannot be picked.
private struct DiffCheckpointPicker: View {
    let title: String
    let value: UInt64?
    let checkpoints: [CheckpointRow]
    let choices: Set<UInt64>
    let pick: (UInt64) -> Void

    @State private var isOpen = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(title).foregroundStyle(palette.ink2)
                Text(verbatim: value.map { "#\($0)" } ?? "–")
                    .font(.siloMono(.small, weight: .semibold))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(ActionButtonStyle(role: .secondary, compact: true))
        .focusEffectDisabled()
        .disabled(choices.isEmpty)
        .accessibilityLabel("\(title) checkpoint")
        .accessibilityValue(value.map { "#\($0)" } ?? "None")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            WorkspacePopover(width: 320) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(checkpoints.reversed(), id: \.id) { row in
                            Button {
                                pick(row.id)
                                isOpen = false
                            } label: {
                                WorkspaceCheckpointLine(row: row, selected: row.id == value)
                            }
                            .workspaceMenuRow()
                            .disabled(row.id != value && !choices.contains(row.id))
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
    }
}

private struct DiffCounts: View {
    let rows: [DiffRow]

    @Environment(\.palette) private var palette

    var body: some View {
        let added = rows.filter { $0.kind == .added }.count
        let removed = rows.filter { $0.kind == .removed }.count
        let changed = rows.filter { $0.kind == .changed }.count
        HStack(spacing: 8) {
            if added > 0 { Text(verbatim: "\(added) added").foregroundStyle(palette.emeraldText) }
            if removed > 0 { Text(verbatim: "\(removed) removed").foregroundStyle(palette.crimsonText) }
            if changed > 0 { Text(verbatim: "\(changed) changed").foregroundStyle(palette.ink2) }
        }
        .font(.silo(.small, weight: .medium))
        .monospacedDigit()
    }
}

// MARK: - File list

private struct DiffFileList: View {
    let rows: [DiffRow]
    @Binding var selection: String?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows, id: \.path) { row in
                    let selected = (selection ?? rows.first?.path) == row.path
                    Button {
                        selection = row.path
                    } label: {
                        DiffFileRow(row: row)
                    }
                    .buttonStyle(DiffFileRowStyle(isSelected: selected))
                    .focusEffectDisabled()
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.vertical, 4)
        }
        .workspaceHardScrollTop()
    }
}

private struct DiffFileRow: View {
    let row: DiffRow

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            DiffKindLetter(kind: row.kind)
            Text(row.path)
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
            Spacer(minLength: 6)
            Text(DiffSize.delta(row))
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.kind.workspaceTitle): \(row.path), \(DiffSize.delta(row))")
    }
}

private struct DiffFileRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        DiffFileRowBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct DiffFileRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        configuration.label
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: Metrics.rowHeight)
            .background(isSelected || configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control).padding(3) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

/// `A`, `D` or `M` in a small square: added is emerald, removed crimson, changed neutral.
private struct DiffKindLetter: View {
    let kind: DiffKind

    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(letter)
            .font(.siloMono(.small, weight: .bold))
            .foregroundStyle(foreground)
            .frame(width: 16, height: 16)
            .background(shape.fill(fill))
            .help(kind.workspaceTitle)
            .accessibilityHidden(true)
    }

    private var letter: String {
        switch kind {
        case .added: "A"
        case .removed: "D"
        case .changed: "M"
        }
    }

    private var foreground: Color {
        switch kind {
        case .added: palette.emeraldText
        case .removed: palette.crimsonText
        case .changed: palette.ink2
        }
    }

    private var fill: Color {
        switch kind {
        case .added: palette.emeraldWash
        case .removed: palette.crimsonWash
        case .changed: palette.hover
        }
    }
}

private enum DiffSize {
    static func delta(_ row: DiffRow) -> String {
        switch (row.sizeBefore, row.sizeAfter) {
        case (nil, let after?): return "+" + bytes(after)
        case (let before?, nil): return "−" + bytes(before)
        case (let before?, let after?):
            if after == before { return "same size" }
            return after > before ? "+" + bytes(after - before) : "−" + bytes(before - after)
        case (nil, nil): return ""
        }
    }

    private static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
    }
}

extension DiffKind {
    var workspaceTitle: String {
        switch self {
        case .added: "Added"
        case .removed: "Removed"
        case .changed: "Changed"
        }
    }
}

// MARK: - Detail

/// One file of the diff: what the engine says of it, and the record's lines about the same path.
private struct DiffFileDetail: View {
    let store: SiloStore
    let computerId: UInt64
    let row: DiffRow
    let lines: [PresentedRecordLine]
    let span: WorkspaceSpan?

    @Environment(\.palette) private var palette

    var body: some View {
        let matching = lines.filter { $0.line.fields["path"]?.stringValue == row.path }
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    DiffKindLetter(kind: row.kind)
                    Text(row.path)
                        .font(.siloMono(.title, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WorkspaceFactGrid(rows: [
                    ("Change", row.kind.workspaceTitle),
                    ("Size before", row.sizeBefore.map(WorkspaceFormat.bytes) ?? "–"),
                    ("Size after", row.sizeAfter.map(WorkspaceFormat.bytes) ?? "–"),
                ])
                SectionHeader("In the record")
                if let span, span.gapCount > 0 || span.isCut {
                    WorkspaceSpanNotices(span: span)
                        .padding(.horizontal, -WorkspaceMetrics.gutter)
                }
                if matching.isEmpty {
                    if let span, WorkspaceRecordState.blocks(span) {
                        WorkspaceRecordState(store: store, computerId: computerId, span: span)
                    } else if let span, span.gapCount == 0, !span.isCut, span.receiptLeftOut == nil {
                        WorkspaceNotice(symbol: "doc", text: "The record holds no line about this path for this span.")
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(matching) { line in
                            DiffRecordedLine(row: line, from: WorkspaceScoping.otherComputer(line.line, shown: computerId, store: store))
                        }
                    }
                }
            }
            .padding(WorkspaceMetrics.gutter)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .workspaceHardScrollTop()
    }
}

/// A `file_change` line of the record, with its fields as stored, and the computer whose record
/// holds it when that is another than the one open.
private struct DiffRecordedLine: View {
    let row: PresentedRecordLine
    /// The computer the line is of, when it is not the one open.
    let from: String?

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        HStack(alignment: .top, spacing: 8) {
            EpistemicRail(kind: row.kind, alert: row.kind != .opinion && WorkspaceRecordText.isAlert(row.line))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(WorkspaceFormat.clock(row.line.time))
                        .font(.siloMono(.small))
                        .foregroundStyle(palette.ink2)
                    Text(verbatim: "seq \(row.line.seq)")
                        .font(.siloMono(.small))
                        .foregroundStyle(palette.ink3)
                    if let from {
                        Text(from)
                            .font(.silo(.small, weight: .medium))
                            .foregroundStyle(palette.ink2)
                    }
                    WorkspaceKindBadge(spec: spec)
                }
                WorkspaceRecordedJSON(line: row.line, font: spec.usesItalicText ? .siloMono(.body).italic() : .siloMono(.body))
                    .textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.accessibilityText(WorkspaceRecordText.summary(row.line)))
    }
}

/// One fact or line in a list, with its rail.
private struct DiffFactRow: View {
    let kind: EpistemicKind
    let alert: Bool
    let text: String
    let trailing: String?

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        HStack(spacing: 8) {
            EpistemicRail(kind: kind, alert: alert)
            Text(text)
                .font(spec.usesItalicText ? .siloMono(.body).italic() : .siloMono(.body))
                .foregroundStyle(kind == .report ? palette.ink2 : palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
            Spacer(minLength: 8)
            WorkspaceKindBadge(spec: spec)
            if let trailing {
                Text(trailing)
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: Metrics.rowHeight)
        .background(kind == .gap ? palette.amberWash : .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityText(text))
    }
}

/// Says plainly, once, that this engine build cannot diff checkpoints yet, in the engine's own
/// words when it gives them.
struct DiffUnavailableCard: View {
    let pair: (from: UInt64, to: UInt64)
    let reason: String?

    @Environment(\.palette) private var palette

    var body: some View {
        Surface(level: .plane, radius: Metrics.Radius.inset) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.text(reason))
                        .font(.silo(.body, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "#\(pair.from) → #\(pair.to)")
                        .font(.siloMono(.small))
                        .foregroundStyle(palette.ink2)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
        }
    }

    nonisolated static func text(_ reason: String?) -> String {
        let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? "File diffs between checkpoints are not supported by this engine build yet." : reason
    }
}

// MARK: - Live pair

/// The two checkpoints the Live diff compares. `from` comes strictly before `to` in the order
/// they were saved, so a reversed or empty pair cannot be built.
struct LiveDiffPair: Equatable {
    let from: UInt64
    let to: UInt64

    /// The checkpoints a pair can name, oldest first: the one the computer was forked from, which
    /// can only be `from`, then the computer's own.
    struct Order: Equatable {
        let base: UInt64?
        let checkpoints: [UInt64]

        init(base: UInt64?, checkpoints: [UInt64]) {
            self.checkpoints = checkpoints
            self.base = base.flatMap { checkpoints.contains($0) ? nil : $0 }
        }

        var ids: [UInt64] { (base.map { [$0] } ?? []) + checkpoints }

        func index(of id: UInt64) -> Int? { ids.firstIndex(of: id) }
    }

    /// `nil` unless both are in `order` and `from` comes before `to`.
    init?(from: UInt64, to: UInt64, in order: Order) {
        guard let fromIndex = order.index(of: from), let toIndex = order.index(of: to), fromIndex < toIndex else { return nil }
        self.from = from
        self.to = to
    }

    /// The last checkpoint and the one before it, the pair Live shows until an end is picked.
    static func latest(in order: Order) -> LiveDiffPair? {
        LiveDiffPick().resolved(in: order)
    }

    /// What `from` can move to: every checkpoint before `to`.
    func fromChoices(in order: Order) -> [UInt64] {
        guard let toIndex = order.index(of: to) else { return [] }
        return Array(order.ids[..<toIndex])
    }
}

/// The ends of the Live diff the person picked. An end left `nil` follows the checkpoints: `to`
/// is the newest, so a new checkpoint moves it, and `from` is the one just before `to`.
struct LiveDiffPick: Equatable {
    var from: UInt64?
    var to: UInt64?

    /// The pair these picks show in `order`, always with `from` before `to`; `nil` only when
    /// `order` holds fewer than two checkpoints. A picked `to` that is gone follows the newest
    /// again, and a picked `from` that is gone or not before `to` becomes the one just before it.
    func resolved(in order: Order) -> LiveDiffPair? {
        let ids = order.ids
        guard ids.count >= 2 else { return nil }
        let toIndex = to.flatMap { order.index(of: $0) }.flatMap { $0 > 0 ? $0 : nil } ?? ids.count - 1
        let fromIndex = from.flatMap { order.index(of: $0) }.flatMap { $0 < toIndex ? $0 : nil } ?? toIndex - 1
        return LiveDiffPair(from: ids[fromIndex], to: ids[toIndex], in: order)
    }

    typealias Order = LiveDiffPair.Order

    /// What `to` can be: every checkpoint with one before it.
    static func toChoices(in order: Order) -> [UInt64] {
        Array(order.ids.dropFirst())
    }

    /// `from` set to `id`. Picking the end already shown, or one not before `to`, changes nothing.
    func picking(from id: UInt64, in order: Order) -> LiveDiffPick {
        guard let shown = resolved(in: order), id != shown.from, shown.fromChoices(in: order).contains(id) else { return self }
        return LiveDiffPick(from: id, to: to)
    }

    /// `to` set to `id`. When `from` would no longer come before it, `from` goes back to
    /// following `to`. Picking the newest checkpoint returns `to` to following the newest, and
    /// picking the end already shown changes nothing.
    func picking(to id: UInt64, in order: Order) -> LiveDiffPick {
        guard let shown = resolved(in: order), id != shown.to, Self.toChoices(in: order).contains(id) else { return self }
        let keepsFrom = LiveDiffPair(from: shown.from, to: id, in: order) != nil
        let nextTo: UInt64? = id == order.ids.last ? nil : id
        return LiveDiffPick(from: keepsFrom ? from : nil, to: nextTo)
    }

    /// These picks with every end no longer valid in `order` dropped (missing, `to` with none
    /// before it, or `from` no longer before `to`), so it follows the checkpoints again.
    func reconciled(with order: Order) -> LiveDiffPick {
        let nextTo = to.flatMap { id in order.index(of: id).flatMap { $0 > 0 ? id : nil } }
        let toIndex = nextTo.flatMap { order.index(of: $0) } ?? (order.ids.count >= 2 ? order.ids.count - 1 : nil)
        let nextFrom = from.flatMap { id -> UInt64? in
            guard let fromIndex = order.index(of: id), let toIndex, fromIndex < toIndex else { return nil }
            return id
        }
        return LiveDiffPick(from: nextFrom, to: nextTo)
    }
}
