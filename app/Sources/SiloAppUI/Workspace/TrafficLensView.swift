import SiloAppCore
import SiloClient
import SwiftUI

/// The model calls and tool calls the record holds for the span shown, grouped by conversation
/// when the lines name one. Every name, status and number shown is a field of the line itself.
/// When Silo missed part of the span, the list says it may be incomplete.
struct TrafficLensView: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope

    @State private var selection: RecordLineID?
    @Environment(\.palette) private var palette

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let calls = span.receiptLines
            .filter { $0.kind == .modelCall || $0.kind == .toolCall }
            .map(PresentedRecordLine.init)
        let picked = calls.first { $0.id == selection }
        // Until a call is picked the newest shows as picked from the first frame, so the list
        // opens on it.
        let selected = picked ?? calls.last
        VStack(spacing: 0) {
            WorkspaceSpanNotices(span: span)
            Group {
                if WorkspaceRecordState.blocks(span) {
                    centered(WorkspaceRecordState(store: store, computerId: computerId, span: span))
                } else if calls.isEmpty {
                    if span.gapCount == 0 && !span.isCut && span.receiptLeftOut == nil {
                        centered(WorkspaceNotice(symbol: "bubble.left.and.bubble.right", text: emptyText))
                    } else {
                        centered(WorkspaceNotice(symbol: "bubble.left.and.bubble.right", text: "The record held in memory has no traffic for this span."))
                    }
                } else {
                    HStack(spacing: 0) {
                        TrafficList(groups: TrafficGroup.build(calls), selection: selected?.id) { selection = $0 }
                            .frame(width: 420)
                        Hairline(vertical: true)
                        if let selected {
                            TrafficInspector(
                                row: selected, from: WorkspaceScoping.otherComputer(selected.line, shown: computerId, store: store))
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.canvas)
        // The newest call is then kept as the pick, so new calls do not move the selection.
        .task(id: picked == nil ? calls.last?.id : nil) {
            if picked == nil, let last = calls.last?.id { selection = last }
        }
    }

    private var emptyText: String {
        scope.isLive ? "No traffic recorded for this span yet." : "No traffic recorded for this span."
    }

    private func centered(_ view: some View) -> some View {
        view.fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Grouping

/// The calls of one conversation, as the lines name it, or the calls that name none.
private struct TrafficGroup: Identifiable {
    static let conversationKeys = ["conversation_id", "conversation", "thread_id", "session_id"]

    let id: String
    let conversation: String?
    let rows: [PresentedRecordLine]

    static func build(_ calls: [PresentedRecordLine]) -> [TrafficGroup] {
        var order: [String] = []
        var byKey: [String: (String?, [PresentedRecordLine])] = [:]
        for row in calls {
            let conversation = conversationKeys.lazy.compactMap { row.line.fields[$0].map(WorkspaceRecordText.scalar) }.first
            let key = conversation.map { "c:\($0)" } ?? "-"
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = (conversation, [])
            }
            byKey[key]?.1.append(row)
        }
        return order.compactMap { key in
            byKey[key].map { TrafficGroup(id: key, conversation: $0.0, rows: $0.1) }
        }
    }
}

/// What a call line says of itself, from its own fields.
private enum TrafficText {
    static func title(_ line: RecordLine) -> String {
        let keys = line.kind == .modelCall ? ["model", "provider", "name"] : ["tool", "name", "command"]
        for key in keys {
            if let value = line.fields[key] { return WorkspaceRecordText.scalar(value) }
        }
        return line.kind == .modelCall ? "Model call" : "Tool call"
    }

    static func detail(_ line: RecordLine) -> String? {
        var parts: [String] = []
        if line.kind == .modelCall, line.fields["model"] != nil, let provider = line.fields["provider"] {
            parts.append(WorkspaceRecordText.scalar(provider))
        }
        for key in ["turn", "turn_id"] {
            if let turn = line.fields[key] {
                parts.append("turn \(WorkspaceRecordText.scalar(turn))")
                break
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func status(_ line: RecordLine) -> String? {
        line.fields["status"].map(WorkspaceRecordText.scalar)
    }
}

// MARK: - List

private struct TrafficList: View {
    let groups: [TrafficGroup]
    let selection: RecordLineID?
    let select: (RecordLineID) -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.rows) { row in
                                Button {
                                    select(row.id)
                                } label: {
                                    TrafficRow(row: row)
                                }
                                .buttonStyle(TrafficRowStyle(isSelected: row.id == selection))
                                .focusEffectDisabled()
                                .accessibilityAddTraits(row.id == selection ? .isSelected : [])
                                .id(row.id)
                            }
                        } header: {
                            header(group)
                        }
                    }
                }
            }
            .workspaceHardScrollTop()
            .onAppear {
                if let selection { proxy.scrollTo(selection, anchor: .bottom) }
            }
        }
    }

    private func header(_ group: TrafficGroup) -> some View {
        HStack(spacing: 6) {
            Image(systemName: group.conversation == nil ? "circle.dashed" : "bubble.left.and.bubble.right")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            if let conversation = group.conversation {
                Text(conversation)
                    .font(.siloMono(.small, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text("No conversation named")
                    .font(.silo(.small, weight: .medium))
                    .foregroundStyle(palette.ink2)
            }
            Spacer(minLength: 6)
            Text(group.rows.count == 1 ? "1 call" : "\(group.rows.count) calls")
                .font(.silo(.caption))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: 26)
        .background(palette.plane)
        .overlay(alignment: .bottom) { Hairline() }
        .accessibilityAddTraits(.isHeader)
    }
}

private struct TrafficRow: View {
    let row: PresentedRecordLine

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        HStack(spacing: 8) {
            EpistemicRail(kind: row.kind, alert: alert)
            Text(WorkspaceRecordText.tag(row.line))
                .font(.silo(.caption, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(width: 36, alignment: .leading)
            Text(TrafficText.title(row.line))
                .font(spec.usesItalicText ? .siloMono(.body).italic() : .siloMono(.body))
                .foregroundStyle(row.kind == .report ? palette.ink2 : palette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            if let detail = TrafficText.detail(row.line) {
                Text(detail)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            // The badges keep their width, so a long title is what gets shortened.
            WorkspaceKindBadge(spec: spec)
                .fixedSize()
            if let status = TrafficText.status(row.line) {
                StatusBadge(text: status, tone: alert ? .alert : .neutral, mono: false)
                    .fixedSize()
            }
            Text(WorkspaceFormat.clock(row.line.time))
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink3)
                .fixedSize()
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: Metrics.rowHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityText("\(WorkspaceRecordText.tag(row.line)), \(TrafficText.title(row.line))"))
    }
}

private struct TrafficRowStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        TrafficRowBody(configuration: configuration, isSelected: isSelected)
    }
}

private struct TrafficRowBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    var body: some View {
        configuration.label
            .background(isSelected || configuration.isPressed ? palette.activeFill : (hovering ? palette.hover : .clear))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control).padding(3) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

// MARK: - Inspector

/// One call in full: its rail and kind, the computer whose record holds it when that is another
/// than the one open, every scalar field it carries, and the line as stored.
private struct TrafficInspector: View {
    let row: PresentedRecordLine
    /// The computer the line is of, when it is not the one open.
    let from: String?

    /// The line last copied, while "Copied" shows. Each copy is a new round, so copying again
    /// starts the wait over.
    @State private var copied: CopyMark?
    @Environment(\.palette) private var palette

    private struct CopyMark: Equatable {
        let line: RecordLineID
        let round: UInt64
    }

    var body: some View {
        let spec = row.visual
        let isCopied = copied?.line == row.id
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                EpistemicRail(kind: row.kind, alert: alert)
                    .frame(height: 20)
                Text(TrafficText.title(row.line))
                    .font(spec.usesItalicText ? .siloMono(.body, weight: .semibold).italic() : .siloMono(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                Text(spec.accessibilityPrefix)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                WorkspaceKindBadge(spec: spec)
                if let from {
                    Text(from)
                        .font(.silo(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                ActionButton(title: isCopied ? "Copied" : "Copy line", symbol: isCopied ? "checkmark" : "doc.on.doc", role: .ghost, size: .compact) {
                    WorkspacePasteboard.copy(row.line.raw)
                    copied = CopyMark(line: row.id, round: (copied?.round ?? 0) &+ 1)
                }
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: WorkspaceMetrics.subBarHeight)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    WorkspaceFactGrid(rows: fieldRows)
                    SectionHeader("Line as recorded")
                    WorkspaceRecordedJSON(line: row.line)
                        .textSelection(.enabled)
                }
                .padding(WorkspaceMetrics.gutter)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .accessibilityElement(children: .contain)
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }

    /// The line's number, time and source, then each field whose value is a single value.
    private var fieldRows: [(String, String)] {
        var rows: [(String, String)] = [
            ("seq", "\(row.line.seq)"),
            ("time", row.line.timeString),
            ("source", WorkspaceRecordText.source(row.line)),
        ]
        let keys = row.line.fields.keys.sorted { a, b in
            let ia = WorkspaceRecordText.leadKeys.firstIndex(of: a) ?? Int.max
            let ib = WorkspaceRecordText.leadKeys.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }
        for key in keys {
            guard let value = row.line.fields[key] else { continue }
            switch value {
            case .array, .object: continue
            default: rows.append((key, WorkspaceRecordText.scalar(value)))
            }
        }
        return rows
    }
}
