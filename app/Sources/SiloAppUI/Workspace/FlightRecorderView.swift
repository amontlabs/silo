import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

// MARK: - Rails

/// The rail beside every item, one per kind (`kinds-look-different`): a fact is a solid line, a
/// report a dotted one, an opinion an indigo diamond on a faint stem, a gap an amber line. The
/// SwiftUI and AppKit rails draw from these same shapes.
enum WorkspaceRail {
    static let width: CGFloat = 12
    static let lineWidth: CGFloat = 2
    static let dotSize: CGFloat = 2
    /// On 24pt rows the dots of one row continue into the next at the same pitch.
    static let dotPitch: CGFloat = 6
    static let diamondSize: CGFloat = 6
    static let diamondStroke: CGFloat = 1.25
    static let stemWidth: CGFloat = 1
    static let stemOpacity: Double = 0.35
    static let stemGap: CGFloat = 2.5

    /// Rectangles to fill and, for an opinion, the diamond to stroke; y runs down from the top.
    struct Shapes {
        var fills: [CGRect] = []
        var faintFills: [CGRect] = []
        var diamond: CGPath?
    }

    static func shapes(_ style: RailStyle, height: CGFloat) -> Shapes {
        var out = Shapes()
        switch style {
        case .solid, .amberGap:
            out.fills = [CGRect(x: (width - lineWidth) / 2, y: 0, width: lineWidth, height: height)]
        case .dotted:
            let count = Int((height / dotPitch).rounded(.down))
            let top = ((height - CGFloat(count) * dotPitch + dotPitch - dotSize) / 2).rounded()
            out.fills = (0..<max(count, 0)).map {
                CGRect(x: (width - dotSize) / 2, y: top + CGFloat($0) * dotPitch, width: dotSize, height: dotSize)
            }
        case .diamond:
            guard height >= diamondSize + 2 * diamondStroke else { return out }
            let center = CGPoint(x: width / 2, y: height / 2)
            let half = diamondSize / 2
            let path = CGMutablePath()
            path.move(to: CGPoint(x: center.x, y: center.y - half))
            path.addLine(to: CGPoint(x: center.x + half, y: center.y))
            path.addLine(to: CGPoint(x: center.x, y: center.y + half))
            path.addLine(to: CGPoint(x: center.x - half, y: center.y))
            path.closeSubpath()
            out.diamond = path
            let reach = half + stemGap
            let x = (width - stemWidth) / 2
            out.faintFills = [
                CGRect(x: x, y: 0, width: stemWidth, height: max(0, center.y - reach)),
                CGRect(x: x, y: center.y + reach, width: stemWidth, height: max(0, height - center.y - reach)),
            ]
        }
        return out
    }
}

extension Palette {
    /// The rail's color: crimson only on a fact or a report that failed or was denied. An
    /// opinion is never crimson, and a gap is always amber.
    func workspaceRailSwatch(_ kind: EpistemicKind, alert: Bool) -> Swatch {
        switch kind {
        case .fact: alert ? swatch(.crimson) : swatch(.factRail)
        case .report: alert ? swatch(.crimson) : swatch(.reportRail)
        case .opinion: swatch(.opinionRail)
        case .gap: swatch(.amber)
        }
    }
}

/// The rail of one item, in SwiftUI.
struct WorkspaceRailMark: View {
    let kind: EpistemicKind
    let alert: Bool

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        let color = palette.workspaceRailSwatch(kind, alert: alert).color
        Canvas { context, size in
            let shapes = WorkspaceRail.shapes(spec.railStyle, height: size.height)
            for rect in shapes.fills { context.fill(Path(rect), with: .color(color)) }
            for rect in shapes.faintFills { context.fill(Path(rect), with: .color(color.opacity(WorkspaceRail.stemOpacity))) }
            if let diamond = shapes.diamond {
                context.stroke(Path(diamond), with: .color(color), style: StrokeStyle(lineWidth: WorkspaceRail.diamondStroke, lineJoin: .miter))
            }
        }
        .frame(width: WorkspaceRail.width)
        .help(spec.accessibilityPrefix)
        .accessibilityHidden(true)
    }
}

/// The badge of a kind that is not a fact: `UNVERIFIED REPORT`, `OPINION`, `RECORD GAP`.
struct WorkspaceKindBadge: View {
    let spec: EpistemicVisualSpec

    var body: some View {
        if let text = spec.badgeText {
            StatusBadge(text: text, tone: Self.tone(spec.kind), mono: false)
        }
    }

    static func tone(_ kind: EpistemicKind) -> StatusBadge.Tone {
        switch kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        }
    }
}

// MARK: - Lines as text

/// The pills that narrow the record. Each line is in exactly one besides All.
private enum RecordPill: String, Hashable, Identifiable, CaseIterable, Sendable {
    case all, model, tool, files, network, control, reports, gaps

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All"
        case .model: "Model"
        case .tool: "Tool"
        case .files: "Files"
        case .network: "Network"
        case .control: "Control"
        case .reports: "Reports"
        case .gaps: "Gaps"
        }
    }

    static func of(_ row: PresentedRecordLine) -> RecordPill {
        switch row.kind {
        case .gap: return .gaps
        case .report: return .reports
        case .fact, .opinion: break
        }
        switch row.line.kind {
        case .modelCall: return .model
        case .toolCall: return .tool
        case .fileChange: return .files
        case .hostReached: return .network
        case .event(let e):
            switch e {
            case .networkMode, .hostAllowed, .hostRevoked, .secretHost, .linkRequested, .linkResolved,
                 .portOpening, .portState, .portClosed:
                return .network
            default:
                return .control
            }
        case .control, .gap, .report, .other:
            return .control
        }
    }
}

/// What a line says, as one line of text, from its own fields only.
enum WorkspaceRecordText {
    /// Fields that say most about a line, shown first and without their name.
    static let leadKeys = ["path", "host", "model", "provider", "tool", "name", "status", "state", "mode", "text", "message", "reason"]

    static func tag(_ line: RecordLine) -> String {
        switch line.kind {
        case .event: "Engine"
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .control: "Control"
        case .gap: "Gap"
        case .report: "Report"
        case .other(let name): line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "Report" : name
        }
    }

    static func summary(_ line: RecordLine) -> String {
        var parts: [String] = []
        switch line.kind {
        case .event(let e): parts.append(e.rawValue.replacingOccurrences(of: "_", with: " "))
        case .other(let name):
            parts.append(line.kind == EpistemicClassifier.agentSummaryOfOldRecords ? "agent summary" : name)
        default: break
        }
        let keys = line.fields.keys.filter { $0 != "computer_id" }.sorted { a, b in
            let ia = leadKeys.firstIndex(of: a) ?? Int.max
            let ib = leadKeys.firstIndex(of: b) ?? Int.max
            return ia == ib ? a < b : ia < ib
        }
        for (index, key) in keys.enumerated() {
            guard let value = line.fields[key] else { continue }
            let text = clip(scalar(value), 200)
            if index == 0, leadKeys.contains(key) {
                parts.append(text)
            } else {
                parts.append("\(key)=\(text)")
            }
        }
        if parts.isEmpty, line.kind == .gap { parts.append("Lines missing from the record") }
        return clip(parts.joined(separator: "  "), 600)
    }

    static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .uint(let u): return String(u)
        case .double(let d): return String(d)
        case .string(let s): return s
        case .array, .object:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return "…" }
            return text
        }
    }

    private static func clip(_ s: String, _ limit: Int) -> String {
        s.count > limit ? String(s.prefix(limit)) + "…" : s
    }

    /// A fact or a report of something that failed, was refused or was denied.
    static func isAlert(_ line: RecordLine) -> Bool {
        if line.is == .fact, case .event(let e) = line.kind {
            if e == .callRefused { return true }
            if e == .operationFinished, case .object(let outcome)? = line.fields["outcome"],
               outcome["kind"]?.stringValue == "failed" {
                return true
            }
        }
        if line.fields["denied"]?.boolValue == true { return true }
        if let status = line.fields["status"]?.stringValue?.lowercased(), ["denied", "failed", "refused", "error"].contains(status) {
            return true
        }
        return false
    }

    /// The stored line, indented, one string per text line. A line too long to lay out is shown
    /// as stored.
    static func prettyLines(_ line: RecordLine) -> [String] {
        guard line.raw.utf8.count <= 256 * 1024,
              let object = try? JSONSerialization.jsonObject(with: Data(line.raw.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8)
        else { return [line.raw] }
        return text.components(separatedBy: "\n")
    }

    static func source(_ line: RecordLine) -> String {
        switch line.source {
        case .engineEvent(let seq, _): "Engine event \(seq)"
        case .outside(let name): "Outside: \(name)"
        }
    }
}

// MARK: - Record lens

/// A computer's record, scoped to live or to the receipt open: for a receipt that starts on a
/// computer this one was forked from, the lines of each computer on the way come first, each
/// named by the record it is of. Lines are an AppKit table, which
/// stays smooth over the 10,000 lines the store keeps. Pills and search are worked out off the
/// main actor, the search after a short pause in typing.
struct FlightRecorderView: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope
    var isActive: Bool = true

    @State private var pill: RecordPill = .all
    @State private var search = ""
    @State private var selection: RecordLineID?
    @State private var model = RecorderModel.empty
    /// The height the person gave the inspector by dragging its edge; 0 until they do, when it
    /// starts at half the room.
    @AppStorage("silo.recordInspectorHeight") private var storedHeight: Double = 0
    /// The height while the edge is being dragged.
    @State private var dragHeight: CGFloat?
    @Environment(\.palette) private var palette

    var body: some View {
        let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
        let log = span.state?.value
        let key = RecorderKey(
            count: log?.lines.count ?? 0, firstSeq: log?.lines.first?.seq, lastSeq: log?.lines.last?.seq,
            shown: span.receiptLines.count, window: span.window, pill: pill,
            search: search.trimmingCharacters(in: .whitespaces))
        let isCurrent = model.key == key
        VStack(spacing: 0) {
            RecorderSubBar(store: store, computerId: computerId, pill: $pill, search: $search, counts: model.counts, state: span.state)
            Hairline()
            WorkspaceSpanNotices(span: span)
            GeometryReader { geo in
                let available = geo.size.height
                VStack(spacing: 0) {
                    ZStack {
                        RecorderTable(
                            rows: model.rows, version: model.version, selection: $selection,
                            palette: palette, isActive: isActive)
                        placeholder(span: span, isCurrent: isCurrent)
                    }
                    if let selection, let row = model.row(selection) {
                        let height = inspectorHeight(available: available)
                        InspectorSplitter(height: height) { wanted in
                            dragHeight = RecorderLayout.clamp(wanted, available: available)
                        } onEnd: {
                            if let dragHeight { storedHeight = Double(dragHeight) }
                            dragHeight = nil
                        }
                        RecordInspector(row: row.row, from: WorkspaceScoping.otherComputer(row.line, shown: computerId, store: store))
                            .frame(height: height)
                    }
                }
            }
        }
        .background(palette.canvas)
        .onExitCommand { selection = nil }
        .task(id: key) {
            await refilter(key, lines: span.receiptLines, typed: key.search != model.key?.search && !key.search.isEmpty)
        }
    }

    /// The inspector's height in `available` points: the one being dragged, else the one kept,
    /// else half the room, always leaving the table and the inspector their minimum.
    private func inspectorHeight(available: CGFloat) -> CGFloat {
        let wanted = dragHeight ?? (storedHeight > 0 ? CGFloat(storedHeight) : (available * 0.5).rounded(.down))
        return RecorderLayout.clamp(wanted, available: available)
    }

    /// Works out the rows for `key` off the main actor. A new search waits for typing to pause;
    /// a newer key cancels it.
    private func refilter(_ key: RecorderKey, lines: [RecordLine], typed: Bool) async {
        if typed {
            try? await Task.sleep(for: .milliseconds(120))
            if Task.isCancelled { return }
        }
        guard let next = await RecorderModel.build(lines: lines, key: key, version: model.version + 1) else { return }
        if Task.isCancelled { return }
        model = next
    }

    @ViewBuilder
    private func placeholder(span: WorkspaceSpan, isCurrent: Bool) -> some View {
        if model.rows.isEmpty {
            Group {
                if WorkspaceRecordState.blocks(span) {
                    WorkspaceRecordState(store: store, computerId: computerId, span: span)
                } else if !isCurrent {
                    WorkspaceLoadingLine(text: search.isEmpty ? "Reading the record" : "Searching")
                } else if model.totalInWindow == 0 {
                    WorkspaceNotice(symbol: "list.bullet", text: emptyText(span))
                } else {
                    WorkspaceNotice(symbol: "line.3.horizontal.decrease", text: "No lines match.")
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvas)
        }
    }

    /// No line in the span: said plainly only when nothing is known to be missing.
    private func emptyText(_ span: WorkspaceSpan) -> String {
        if span.isCut { return "The lines of this span are older than those held in memory." }
        if span.gapCount > 0 { return "No line was recorded in this span, and Silo missed part of it." }
        return scope.isLive ? "No lines in this computer's record yet." : "No lines of the record fall in this receipt."
    }
}

private enum RecorderLayout {
    static let minInspector: CGFloat = 160
    static let minTable: CGFloat = 120
    static let splitterHeight: CGFloat = 8

    static func clamp(_ height: CGFloat, available: CGFloat) -> CGFloat {
        let most = max(minInspector, available - splitterHeight - minTable)
        return min(max(height, minInspector), most)
    }
}

/// The edge between the table and the inspector: a hairline in an 8pt target that is dragged up
/// or down.
private struct InspectorSplitter: View {
    /// The inspector's height now.
    let height: CGFloat
    let onChange: (CGFloat) -> Void
    let onEnd: () -> Void

    @State private var start: CGFloat?
    @State private var hovering = false
    @State private var dragging = false
    @Environment(\.palette) private var palette

    var body: some View {
        let lit = hovering || dragging
        ZStack {
            VStack(spacing: 0) {
                palette.canvas
                palette.plane
            }
            Rectangle()
                .fill(lit ? palette.ink3 : palette.lineStrong)
                .frame(height: lit ? 2 : 1)
        }
        .frame(height: RecorderLayout.splitterHeight)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let base = start ?? height
                    start = base
                    dragging = true
                    onChange(base - value.translation.height)
                }
                .onEnded { _ in
                    start = nil
                    dragging = false
                    onEnd()
                })
        .pointerStyle(.rowResize)
        .onDisappear {
            hovering = false
            dragging = false
        }
        .help("Drag to resize")
        .accessibilityLabel("Resize the inspector")
    }
}

/// What the rows on show were worked out from.
private struct RecorderKey: Hashable, Sendable {
    let count: Int
    let firstSeq: UInt64?
    let lastSeq: UInt64?
    /// How many lines the span holds, those of the computers above this one too.
    let shown: Int
    let window: WorkspaceWindow
    let pill: RecordPill
    let search: String
}

private struct RecorderModel: Sendable {
    /// What a table row shows, worked out once off the main actor so that scrolling only sets
    /// strings on recycled cells.
    struct DisplayRow: Sendable, Identifiable {
        let row: PresentedRecordLine
        let clock: String
        let tag: String
        let summary: String
        let isAlert: Bool
        let seqText: String
        let badgeText: String?
        let truncatesMiddle: Bool
        let railStyle: RailStyle
        let railTip: String
        let accessibilityLabel: String

        var id: RecordLineID { row.id }
        var kind: EpistemicKind { row.kind }
        var line: RecordLine { row.line }

        nonisolated init(_ row: PresentedRecordLine) {
            let line = row.line
            let spec = row.visual
            let tag = WorkspaceRecordText.tag(line)
            let summary = WorkspaceRecordText.summary(line)
            self.row = row
            clock = RecorderModel.clock(line.time)
            self.tag = tag
            self.summary = summary
            isAlert = row.kind != .opinion && WorkspaceRecordText.isAlert(line)
            seqText = String(line.seq)
            badgeText = spec.badgeText
            // A path is cut in the middle, which keeps the file name.
            truncatesMiddle = line.kind == .fileChange
            railStyle = spec.railStyle
            railTip = spec.accessibilityPrefix
            accessibilityLabel = spec.accessibilityText("\(tag), \(summary)")
        }
    }

    /// Oldest first: by `seq` within each record, the records of the computers above this one
    /// first.
    let rows: [DisplayRow]
    /// The index of each row, by its line.
    let index: [RecordLineID: Int]
    let counts: [RecordPill: Int]
    /// Lines in the window before any pill or search.
    let totalInWindow: Int
    let version: Int
    let key: RecorderKey?

    static let empty = RecorderModel(rows: [], index: [:], counts: [:], totalInWindow: 0, version: 0, key: nil)

    func row(_ id: RecordLineID) -> DisplayRow? {
        index[id].map { rows[$0] }
    }

    /// `14:02:11.204` in the Mac's time zone, like `WorkspaceFormat.clock`, which belongs to the
    /// main actor.
    nonisolated static func clock(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let seconds = date.timeIntervalSince1970
        let millis = min(999, max(0, Int((seconds - seconds.rounded(.down)) * 1000)))
        return String(format: "%02ld:%02ld:%02ld.%03ld", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, millis)
    }

    /// Where a line goes among `rows`: its own index, else that of the first later line of
    /// its record, else the last row.
    static func place(_ id: RecordLineID, in rows: [DisplayRow]) -> Int {
        if let i = rows.firstIndex(where: { $0.line.computer == id.scope && $0.line.seq >= id.seq }) { return i }
        return max(rows.count - 1, 0)
    }

    /// The rows of `lines` (already those of the window) for a pill and a search. Off the main
    /// actor; nil once cancelled. The search ignores case and accents, as Finder does: `resume`
    /// finds `résumé.txt`.
    @concurrent
    nonisolated static func build(lines: [RecordLine], key: RecorderKey, version: Int) async -> RecorderModel? {
        let query = key.search
        var counts: [RecordPill: Int] = [:]
        var rows: [DisplayRow] = []
        for (index, line) in lines.enumerated() {
            if index & 255 == 0, Task.isCancelled { return nil }
            if !query.isEmpty, !line.raw.localizedStandardContains(query) { continue }
            let row = PresentedRecordLine(line)
            let group = RecordPill.of(row)
            counts[group, default: 0] += 1
            counts[.all, default: 0] += 1
            if key.pill == .all || key.pill == group { rows.append(DisplayRow(row)) }
        }
        let index = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        return RecorderModel(rows: rows, index: index, counts: counts, totalInWindow: lines.count, version: version, key: key)
    }
}

// MARK: Sub-bar

private struct RecorderSubBar: View {
    let store: SiloStore
    let computerId: UInt64
    @Binding var pill: RecordPill
    @Binding var search: String
    let counts: [RecordPill: Int]
    let state: LoadState<RecordLog>?

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                pills(withCounts: true)
                pills(withCounts: false)
                ScrollView(.horizontal, showsIndicators: false) { pills(withCounts: false) }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            if state?.value?.isTruncated == true {
                Image(systemName: "scissors")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .help("Showing the newest \(RecordLog.capacity) lines")
                    .accessibilityLabel("Showing the newest \(RecordLog.capacity) lines")
            }
            if state?.value != nil, let error = state?.error {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.crimsonText)
                    .help(error.userMessage)
                    .accessibilityLabel(error.userMessage)
            }
            SiloTextField(placeholder: "Search", text: $search, compact: true, symbol: "magnifyingglass", clearable: true)
                .frame(width: 168)
            VerifyReadout(store: store, computerId: computerId)
            IconButton(symbol: "arrow.clockwise", title: "Read the whole record again", compact: true) {
                Task { await store.loadRecords(computer: computerId, full: true) }
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.subBarHeight)
        .background(palette.canvas)
    }

    private func pills(withCounts: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(RecordPill.allCases) { option in
                FilterPill(title: option.title, count: withCounts ? (counts[option] ?? 0) : nil, isSelected: pill == option) {
                    pill = option
                }
            }
        }
        .fixedSize()
    }
}

/// Says so only when the record's chain of hashes failed its check or could not be checked; an
/// intact or unchecked record leaves the bar quiet.
private struct VerifyReadout: View {
    let store: SiloStore
    let computerId: UInt64

    @Environment(\.palette) private var palette

    var body: some View {
        let verify = store.recordVerifyByComputer[computerId]
        if let result = verify?.value, !result.ok {
            StatusBadge(
                text: result.firstBadSeq.map { "Record issue at seq \($0)" } ?? "Record failed verification",
                tone: .alert)
        } else if let error = verify?.error {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.crimsonText)
                .help(error.userMessage)
                .accessibilityLabel(error.userMessage)
        }
    }
}

// MARK: Inspector

/// The selected line in full: its kind, number, time and source, the computer whose record
/// holds it when that is another than the one open, and the line as stored.
private struct RecordInspector: View {
    let row: PresentedRecordLine
    /// The computer the line is of, when it is not the one open.
    let from: String?

    @State private var copied = false
    @Environment(\.palette) private var palette

    var body: some View {
        let spec = row.visual
        let alert = row.kind != .opinion && WorkspaceRecordText.isAlert(row.line)
        let cache = InspectorRenderCache.of(row, palette: palette)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                WorkspaceRailMark(kind: row.kind, alert: alert)
                    .frame(height: 20)
                Text(spec.accessibilityPrefix)
                    .font(.silo(.small, weight: .semibold))
                    .foregroundStyle(palette.ink)
                WorkspaceKindBadge(spec: spec)
                Text(verbatim: "seq \(row.line.seq)")
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                if let from {
                    Text(from)
                        .font(.silo(.small, weight: .medium))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                }
                Text(row.line.timeString)
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                Text(WorkspaceRecordText.source(row.line))
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                ActionButton(title: copied ? "Copied" : "Copy line", symbol: copied ? "checkmark" : "doc.on.doc", role: .ghost, size: .compact) {
                    WorkspacePasteboard.copy(row.line.raw)
                    copied = true
                }
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: 32)
            Hairline()
            GeometryReader { geo in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(0..<cache.lines.count, id: \.self) { index in
                            Text(cache.highlighted(index))
                                .font(.siloMono(.body))
                                .fixedSize()
                                .frame(minHeight: 18, alignment: .leading)
                        }
                    }
                    .padding(12)
                    .textSelection(.enabled)
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                }
            }
        }
        .background(palette.plane)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.accessibilityText("line \(row.line.seq)"))
        .onChange(of: row.id) { copied = false }
    }
}

/// The text lines of the open line and their highlighting, kept for as long as that line and
/// palette stay open so that a state change of the inspector, such as Copy, does not parse and
/// color the line again. Each line is colored the first time it is shown.
@MainActor
private final class InspectorRenderCache {
    private static var current: InspectorRenderCache?

    private let id: RecordLineID
    private let raw: String
    private let palette: Palette
    let lines: [String]
    private var rendered: [AttributedString?]

    private init(_ row: PresentedRecordLine, palette: Palette) {
        id = row.id
        raw = row.line.raw
        self.palette = palette
        lines = WorkspaceRecordText.prettyLines(row.line)
        rendered = Array(repeating: nil, count: lines.count)
    }

    static func of(_ row: PresentedRecordLine, palette: Palette) -> InspectorRenderCache {
        if let current, current.id == row.id, current.palette == palette, current.raw == row.line.raw { return current }
        let next = InspectorRenderCache(row, palette: palette)
        current = next
        return next
    }

    func highlighted(_ index: Int) -> AttributedString {
        if let text = rendered[index] { return text }
        let text = CodeSyntax.render(lines[index], language: .json, palette: palette)
        rendered[index] = text
        return text
    }
}

// MARK: - Table

private struct RecorderTable: NSViewRepresentable {
    let rows: [RecorderModel.DisplayRow]
    /// Changes whenever `rows` do: the table compares this, not the rows.
    let version: Int
    @Binding var selection: RecordLineID?
    let palette: Palette
    let isActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = RecorderTableView()
        table.style = .plain
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.rowHeight = Metrics.rowHeight
        table.usesAutomaticRowHeights = false
        table.intercellSpacing = .zero
        table.gridStyleMask = []
        table.usesAlternatingRowBackgroundColors = false
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = false
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.allowsColumnSelection = false
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.setAccessibilityLabel("Record")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("record"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.horizontalScrollElasticity = .none
        scroll.scrollerStyle = .overlay
        table.sizeLastColumnToFit()

        context.coordinator.attach(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.selection = $selection
        context.coordinator.update(rows: rows, version: version, selected: selection, palette: palette, isActive: isActive)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var selection: Binding<RecordLineID?>
        private var rows: [RecorderModel.DisplayRow] = []
        private var version = -1
        private var palette: Palette?
        private var lastSelected: RecordLineID?
        /// The index of each row on show, by its line.
        private var rowIndex: [RecordLineID: Int] = [:]
        /// A line was just selected: it is brought into view once the inspector has taken its
        /// room under the table.
        private var revealSelection = false
        /// True while the coordinator itself changes the table, so the selection it sets is not
        /// written back.
        private var isSyncing = false
        private weak var table: RecorderTableView?
        private weak var scroll: NSScrollView?

        init(selection: Binding<RecordLineID?>) {
            self.selection = selection
        }

        fileprivate func attach(table: RecorderTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            table.dataSource = self
            table.delegate = self
            table.observeScrolling(of: scroll)
            scroll.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(scrollFrameChanged), name: NSView.frameDidChangeNotification, object: scroll)
        }

        func update(rows incoming: [RecorderModel.DisplayRow], version: Int, selected: RecordLineID?, palette: Palette, isActive: Bool) {
            guard let table else { return }
            isSyncing = true
            defer { isSyncing = false }
            if palette != self.palette {
                self.palette = palette
                applyPalette(palette)
            }
            table.isInteractive = isActive
            if version != self.version {
                self.version = version
                apply(incoming)
            }
            syncSelection(selected)
            if selected != lastSelected {
                lastSelected = selected
                if selected != nil {
                    revealSelection = true
                    // When the inspector is already open the table keeps its size: bring the
                    // line into view after this update.
                    Task { @MainActor [weak self] in self?.reveal() }
                }
            }
        }

        @objc private func scrollFrameChanged() {
            reveal()
        }

        private func reveal() {
            guard revealSelection, let table, table.selectedRow >= 0 else { return }
            revealSelection = false
            table.scrollRowToVisible(table.selectedRow)
        }

        // MARK: Rows

        /// Shows `incoming`. Lines added at the end are inserted, and the table follows them
        /// only when it was already at its end. Any other change keeps the line at the top of
        /// the view where it was.
        private func apply(_ incoming: [RecorderModel.DisplayRow]) {
            guard let table else { return }
            let old = rows
            let atEnd = isAtEnd()
            table.clearHover()
            rowIndex = Dictionary(incoming.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            if !old.isEmpty, incoming.count > old.count, incoming[0].id == old[0].id,
               incoming[old.count - 1].id == old[old.count - 1].id {
                rows = incoming
                table.insertRows(at: IndexSet(integersIn: old.count..<incoming.count), withAnimation: [])
                if atEnd { scrollToEnd() }
            } else if old.isEmpty {
                rows = incoming
                table.reloadData()
                scrollToEnd()
            } else {
                let anchor = topAnchor()
                rows = incoming
                table.reloadData()
                if atEnd {
                    scrollToEnd()
                } else if let anchor {
                    restore(anchor)
                }
            }
            table.refreshHover()
        }

        private func isAtEnd() -> Bool {
            guard let table, let scroll else { return true }
            return scroll.contentView.bounds.maxY >= table.frame.height - Metrics.rowHeight / 2
        }

        private func scrollToEnd() {
            guard let table, !rows.isEmpty else { return }
            table.scrollRowToVisible(rows.count - 1)
        }

        /// The line at the top of the view, and how far into it the view starts.
        private func topAnchor() -> (line: RecordLineID, offset: CGFloat)? {
            guard let table, let scroll else { return nil }
            let top = scroll.contentView.bounds.minY
            let row = table.row(at: NSPoint(x: 0, y: top))
            guard rows.indices.contains(row) else { return nil }
            return (rows[row].id, top - table.rect(ofRow: row).minY)
        }

        private func restore(_ anchor: (line: RecordLineID, offset: CGFloat)) {
            guard let table, let scroll, !rows.isEmpty else { return }
            let index = rowIndex[anchor.line] ?? RecorderModel.place(anchor.line, in: rows)
            let offset = rows[index].id == anchor.line ? anchor.offset : 0
            let clip = scroll.contentView
            let maxY = max(0, table.frame.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(0, table.rect(ofRow: index).minY + offset), maxY)))
            scroll.reflectScrolledClipView(clip)
        }

        private func configure(_ cell: RecorderCellView, at row: Int) {
            guard let palette else { return }
            cell.configure(rows[row], palette: palette)
        }

        private func applyPalette(_ palette: Palette) {
            guard let table, let scroll else { return }
            scroll.backgroundColor = palette.nsCanvas
            // The scroller is drawn by the system, so it follows the appearance.
            scroll.appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
            table.backgroundColor = palette.nsCanvas
            table.enumerateAvailableRowViews { rowView, row in
                (rowView as? RecorderRowView)?.palette = palette
                if rows.indices.contains(row), let cell = rowView.view(atColumn: 0) as? RecorderCellView {
                    configure(cell, at: row)
                }
            }
        }

        // MARK: Selection

        private var selectedLine: RecordLineID? {
            guard let table, rows.indices.contains(table.selectedRow) else { return nil }
            return rows[table.selectedRow].id
        }

        private func syncSelection(_ wanted: RecordLineID?) {
            guard let table, wanted != selectedLine else { return }
            guard let wanted else {
                table.deselectAll(nil)
                return
            }
            if let index = rowIndex[wanted] {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            } else {
                table.deselectAll(nil)
                // The filter took the selected line away; cleared after this update.
                let binding = selection
                Task { @MainActor in binding.wrappedValue = nil }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let cell = tableView.makeView(withIdentifier: RecorderCellView.reuseIdentifier, owner: nil) as? RecorderCellView ?? RecorderCellView()
            configure(cell, at: row)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rowView = tableView.makeView(withIdentifier: RecorderRowView.reuseIdentifier, owner: nil) as? RecorderRowView ?? RecorderRowView()
            if let palette { rowView.palette = palette }
            rowView.isGap = rows.indices.contains(row) && rows[row].kind == .gap
            rowView.isHovered = (tableView as? RecorderTableView)?.hoveredRow == row
            return rowView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing else { return }
            let line = selectedLine
            if selection.wrappedValue != line { selection.wrappedValue = line }
        }
    }
}

/// Adds what an AppKit table lacks: a hovered row, Esc to clear the selection, a click that
/// selects even when it also brings the window forward, and a redraw of the selected row when
/// the table takes or loses the keyboard focus.
private final class RecorderTableView: NSTableView {
    private static let escapeKeyCode: UInt16 = 53

    /// False while another lens covers the table.
    var isInteractive = true {
        didSet {
            guard isInteractive != oldValue else { return }
            if isInteractive {
                refreshHover()
            } else {
                clearHover()
                if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            }
        }
    }

    private(set) var hoveredRow = -1
    private var hoverArea: NSTrackingArea?
    private var isLiveScrolling = false

    override var acceptsFirstResponder: Bool { isInteractive }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { focusChanged(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged(false) }
        return resigned
    }

    private func focusChanged(_ isFocused: Bool) {
        if selectedRow >= 0 { rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode, selectedRow >= 0 {
            deselectAll(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self,
            userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        hover(at: event)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        hover(at: event)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        clearHover()
    }

    private func hover(at event: NSEvent) {
        guard isInteractive, !isLiveScrolling else { return }
        setHoveredRow(row(at: convert(event.locationInWindow, from: nil)))
    }

    func clearHover() {
        setHoveredRow(-1)
    }

    /// Finds the hovered row again after the rows moved under a pointer that did not.
    func refreshHover() {
        guard isInteractive, !isLiveScrolling, let window else {
            clearHover()
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHoveredRow(visibleRect.contains(point) ? row(at: point) : -1)
    }

    private func setHoveredRow(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        for (index, hovered) in [(previous, false), (row, true)] where index >= 0 && index < numberOfRows {
            (rowView(atRow: index, makeIfNecessary: false) as? RecorderRowView)?.isHovered = hovered
        }
    }

    func observeScrolling(of scroll: NSScrollView) {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(liveScrollStarted), name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        center.addObserver(self, selector: #selector(liveScrollEnded), name: NSScrollView.didEndLiveScrollNotification, object: scroll)
    }

    /// No hover while the rows fly by: it would redraw two rows on every frame.
    @objc private func liveScrollStarted() {
        isLiveScrolling = true
        clearHover()
    }

    @objc private func liveScrollEnded() {
        isLiveScrolling = false
        refreshHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(windowKeyStateChanged), name: NSWindow.didResignKeyNotification, object: window)
    }

    /// The selected row is dimmer in a window that is not key.
    @objc private func windowKeyStateChanged() {
        guard selectedRow >= 0 else { return }
        rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true
    }
}

/// Draws a gap's amber wash, the hover and the selection across the whole row. The selection is
/// full only while the table has the focus in the key window.
private final class RecorderRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RecorderRow")

    var palette = Palette(scheme: .dark) {
        didSet { if palette != oldValue { needsDisplay = true } }
    }

    var isGap = false {
        didSet { if isGap != oldValue { needsDisplay = true } }
    }

    var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isSelected: Bool {
        didSet { if isSelected != oldValue { needsDisplay = true } }
    }

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The palette sets every text color itself.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        if isGap {
            palette.nsAmberWash.setFill()
            bounds.fill(using: .sourceOver)
        }
        if isHovered, !isSelected {
            palette.nsHover.setFill()
            bounds.fill(using: .sourceOver)
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        if isGap {
            palette.nsAmberWash.setFill()
            bounds.fill(using: .sourceOver)
        }
        let isActive = (window?.isKeyWindow ?? false) && superview != nil && window?.firstResponder === superview
        (isActive ? palette.nsActiveFill : palette.nsInactiveActiveFill).setFill()
        bounds.fill(using: .sourceOver)
    }

    override func drawSeparator(in dirtyRect: NSRect) {}
}

@MainActor
private enum RecorderFont {
    static let time = NSFont.siloMono(.small)
    static let tag = NSFont.silo(.caption, weight: .medium)
    static let fact = NSFont.siloMono(.body)
    /// A report is set in italics: Silo was told it and did not see it.
    static let report = NSFontManager.shared.convert(NSFont.siloMono(.body), toHaveTrait: .italicFontMask)
    static let reportIsItalic = report.fontDescriptor.symbolicTraits.contains(.italic)
    static let gap = NSFont.silo(.body)
    static let seq = NSFont.siloMono(.small)
    static let badge = NSFont.silo(.caption, weight: .medium)
}

/// One line of the record: rail, time, kind, what it says, its badge and its number.
private final class RecorderCellView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("RecorderCell")

    private static let timeWidth: CGFloat = 96
    private static let tagWidth: CGFloat = 52
    private static let seqWidth: CGFloat = 56
    private static let gap: CGFloat = 8

    /// Shared by every cell: the truncation of the line's text, set once.
    private static let tailParagraphStyle = makeParagraphStyle(.byTruncatingTail)
    private static let middleParagraphStyle = makeParagraphStyle(.byTruncatingMiddle)

    private let rail = RecorderRailView()
    private let timeField = RecorderCellView.makeField(RecorderFont.time)
    private let tagField = RecorderCellView.makeField(RecorderFont.tag)
    private let eventField = RecorderCellView.makeField(RecorderFont.fact)
    private let badge = RecorderBadgeView()
    private let seqField = RecorderCellView.makeField(RecorderFont.seq, alignment: .right)
    /// The badge's width the last layout used; a recycled cell lays out again only when it changes.
    private var laidOutBadgeWidth: CGFloat = -1

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A click anywhere on the line goes to the line, not to one of its fields, so the table
    /// selects it on the first click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for view in [rail, timeField, tagField, eventField, badge, seqField] { addSubview(view) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    private static func makeParagraphStyle(_ mode: NSLineBreakMode) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        return style
    }

    private static func makeField(_ font: NSFont, alignment: NSTextAlignment = .left) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = font
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.usesSingleLineMode = true
        field.allowsDefaultTighteningForTruncation = false
        field.setAccessibilityElement(false)
        return field
    }

    func configure(_ item: RecorderModel.DisplayRow, palette: Palette) {
        let kind = item.kind
        rail.set(style: item.railStyle, color: palette.workspaceRailSwatch(kind, alert: item.isAlert).nsColor, tip: item.railTip)

        timeField.stringValue = item.clock
        timeField.textColor = palette.nsInk2
        tagField.stringValue = item.tag
        tagField.textColor = palette.nsInk2

        var attributes: [NSAttributedString.Key: Any] = [
            .paragraphStyle: item.truncatesMiddle ? Self.middleParagraphStyle : Self.tailParagraphStyle
        ]
        switch kind {
        case .fact:
            attributes[.font] = RecorderFont.fact
            attributes[.foregroundColor] = palette.nsInk
        case .report:
            attributes[.font] = RecorderFont.report
            attributes[.foregroundColor] = palette.nsInk2
            if !RecorderFont.reportIsItalic { attributes[.obliqueness] = 0.18 }
        case .opinion:
            attributes[.font] = RecorderFont.fact
            attributes[.foregroundColor] = palette.nsOpinionText
        case .gap:
            attributes[.font] = RecorderFont.gap
            attributes[.foregroundColor] = palette.nsInk
        }
        eventField.attributedStringValue = NSAttributedString(string: item.summary, attributes: attributes)
        eventField.toolTip = item.summary.count > 80 ? item.summary : nil

        badge.set(text: item.badgeText, kind: kind, palette: palette)
        seqField.stringValue = item.seqText
        seqField.textColor = palette.nsInk3

        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
        setAccessibilityLabel(item.accessibilityLabel)

        // The layout depends on the row only through the badge.
        let badgeWidth = badge.isHidden ? 0 : badge.preferredWidth
        if badgeWidth != laidOutBadgeWidth {
            laidOutBadgeWidth = badgeWidth
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let gutter = WorkspaceMetrics.gutter
        rail.frame = NSRect(x: gutter, y: 0, width: WorkspaceRail.width, height: height)
        var x = gutter + WorkspaceRail.width + 4
        place(timeField, x: x, width: Self.timeWidth)
        x += Self.timeWidth + Self.gap
        place(tagField, x: x, width: Self.tagWidth)
        x += Self.tagWidth + Self.gap
        var right = bounds.width - gutter
        place(seqField, x: right - Self.seqWidth, width: Self.seqWidth)
        right -= Self.seqWidth + Self.gap
        laidOutBadgeWidth = badge.isHidden ? 0 : badge.preferredWidth
        if !badge.isHidden {
            let width = laidOutBadgeWidth
            badge.frame = NSRect(x: right - width, y: ((height - 16) / 2).rounded(), width: width, height: 16)
            right -= width + Self.gap
        }
        place(eventField, x: x, width: max(0, right - x))
    }

    private func place(_ field: NSTextField, x: CGFloat, width: CGFloat) {
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        field.frame = NSRect(x: x, y: ((bounds.height - fieldHeight) / 2).rounded(), width: width, height: fieldHeight)
    }
}

/// The rail of one row, drawn from `WorkspaceRail`.
private final class RecorderRailView: NSView {
    private var style: RailStyle?
    private var color: NSColor = .clear

    override var isFlipped: Bool { true }

    func set(style: RailStyle, color: NSColor, tip: String) {
        guard style != self.style || color != self.color else { return }
        self.style = style
        self.color = color
        toolTip = tip
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style else { return }
        let shapes = WorkspaceRail.shapes(style, height: bounds.height)
        color.setFill()
        for rect in shapes.fills { NSBezierPath(rect: rect).fill() }
        color.withAlphaComponent(color.alphaComponent * WorkspaceRail.stemOpacity).setFill()
        for rect in shapes.faintFills { NSBezierPath(rect: rect).fill() }
        if let diamond = shapes.diamond {
            let path = NSBezierPath(cgPath: diamond)
            path.lineWidth = WorkspaceRail.diamondStroke
            path.lineJoinStyle = .miter
            color.setStroke()
            path.stroke()
        }
    }
}

/// The badge of a row that is not a fact, drawn like `StatusBadge`.
private final class RecorderBadgeView: NSView {
    private var text = NSAttributedString()
    private var fill: NSColor = .clear
    private var stroke: NSColor = .clear

    var preferredWidth: CGFloat { ceil(text.size().width) + 10 }

    func set(text: String?, kind: EpistemicKind, palette: Palette) {
        isHidden = text == nil
        guard let text else { return }
        let foreground: NSColor
        switch kind {
        case .opinion:
            foreground = palette.nsOpinionText
            fill = palette.nsOpinionWash
            stroke = .clear
        case .gap:
            foreground = palette.nsAmberText
            fill = palette.nsAmberWash
            stroke = .clear
        case .fact, .report:
            foreground = palette.nsInk2
            fill = palette.nsHover
            stroke = palette.nsLine
        }
        self.text = NSAttributedString(string: text, attributes: [.font: RecorderFont.badge, .foregroundColor: foreground])
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let scale = window?.backingScaleFactor ?? 2
        let inset = 0.5 / scale
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: Metrics.Radius.badge, yRadius: Metrics.Radius.badge)
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = 1 / scale
        path.stroke()
        let size = text.size()
        text.draw(at: NSPoint(x: ((bounds.width - size.width) / 2).rounded(), y: ((bounds.height - size.height) / 2).rounded()))
    }
}
