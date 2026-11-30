import SwiftUI
import AppKit

// MARK: - Measures

private enum TrafficMetrics {
    static let railWidth: CGFloat = 264
    static let barHeight: CGFloat = 36
    static let gutter: CGFloat = 16
    static let rowHeight: CGFloat = Metrics.rowHeight
    static let conversationRowHeight: CGFloat = 40
    static let noteRowHeight: CGFloat = 36
    /// How far a conversation sits in from the one that started it.
    static let childIndent: CGFloat = 16
    /// A reply with at least this much sealed reasoning is pointed out.
    static let largeSealedBytes = 8 * 1024
    static let accentWidth: CGFloat = 2
}

/// `12.4K`, `781K` or `1.21M` from a count of tokens.
private enum TokenText {
    static func text(_ tokens: Int) -> String {
        if tokens < 1_000 { return "\(tokens)" }
        if tokens < 100_000 { return String(format: "%.1fK", Double(tokens) / 1_000) }
        if tokens < 1_000_000 { return String(format: "%.0fK", Double(tokens) / 1_000) }
        return String(format: "%.2fM", Double(tokens) / 1_000_000)
    }
}

private extension WireConversation {
    /// `conv #2` from `conv #2 · subagent`.
    var shortName: String {
        title.components(separatedBy: " · ").first ?? title
    }

    var visibleBytes: Int { replies.reduce(0) { $0 + $1.visibleBytes } }
    var inputTokens: Int { replies.reduce(0) { $0 + $1.inputTokens } }
    var cachedTokens: Int { replies.reduce(0) { $0 + $1.cachedTokens } }
    var outputTokens: Int { replies.reduce(0) { $0 + $1.outputTokens } }

    /// The reply with the most sealed reasoning.
    var largestSealedReply: WireTurn? {
        replies.max { $0.sealedReasoningBytes < $1.sealedReasoningBytes }
    }

    var linesAddedByParent: Int {
        promptDiffLines.count { $0.kind == .addedByParent }
    }
}

private extension WireTurn {
    var hasLargeSealedBlock: Bool {
        sealedReasoningBytes >= TrafficMetrics.largeSealedBytes
    }
}

// MARK: - Traffic lens

/// The model traffic of the stretch of time on show, as Silo read it at the boundary: the
/// conversations, what each message held, and how much of each reply came sealed. Facts only.
struct TrafficLensView: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    var body: some View {
        let conversations = store.scopedConversations(for: computer.id, scope: scope)
        let ledger = store.effectiveLedger(for: computer.id, scope: scope)
        let active = conversations.first { $0.id == store.selectedTrafficConversationID } ?? conversations.first

        Group {
            if let active {
                HStack(spacing: 0) {
                    TrafficRail(store: store, ledger: ledger, conversations: conversations, activeID: active.id, palette: palette)
                        .frame(width: TrafficMetrics.railWidth)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .background(palette.plane)
                    Hairline(color: palette.line, vertical: true)
                    TrafficPane(store: store, conversation: active, palette: palette)
                }
            } else {
                Text("No model calls in this range.")
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }
}

// MARK: - Left rail

/// A conversation in the tree, under the one that started it.
private struct TrafficTreeRow: Identifiable {
    let conversation: WireConversation
    let depth: Int
    /// False when another conversation started by the same parent comes after this one.
    let isLastChild: Bool

    var id: String { conversation.id }

    /// The conversations in the order of a tree: each followed by the ones it started.
    static func rows(_ conversations: [WireConversation]) -> [TrafficTreeRow] {
        let known = Set(conversations.map(\.id))
        var seen: Set<String> = []
        var out: [TrafficTreeRow] = []

        func add(_ conversation: WireConversation, depth: Int, isLastChild: Bool) {
            guard seen.insert(conversation.id).inserted else { return }
            out.append(TrafficTreeRow(conversation: conversation, depth: depth, isLastChild: isLastChild))
            let children = conversations.filter { $0.parentConversationID == conversation.id }
            for child in children {
                add(child, depth: depth + 1, isLastChild: child.id == children.last?.id)
            }
        }
        // A conversation whose parent lies outside the stretch on show stands as a root.
        for conversation in conversations where conversation.parentConversationID.map({ !known.contains($0) }) ?? true {
            add(conversation, depth: 0, isLastChild: true)
        }
        return out
    }
}

/// Something on the wire worth going to: a click shows it.
private struct TrafficNote: Identifiable {
    let id: String
    let text: String
    /// The part of `text` that is the measure, drawn in amber.
    let figure: String
    let place: String
    let conversationID: String
    let submode: TrafficSubmode

    static func notes(_ conversations: [WireConversation]) -> [TrafficNote] {
        var out: [TrafficNote] = []
        let largest = conversations
            .compactMap { conversation in conversation.largestSealedReply.map { (conversation, $0) } }
            .max { $0.1.sealedReasoningBytes < $1.1.sealedReasoningBytes }
        if let (conversation, turn) = largest, turn.hasLargeSealedBlock {
            let size = ByteText.text(turn.sealedReasoningBytes)
            out.append(TrafficNote(
                id: "sealed", text: "\(size) sealed", figure: size,
                place: "\(conversation.shortName) · turn \(turn.turnNumber)",
                conversationID: conversation.id, submode: .sealedReasoning
            ))
        }
        for conversation in conversations where conversation.linesAddedByParent > 0 {
            let lines = SpanLedger.count(conversation.linesAddedByParent, "added line")
            out.append(TrafficNote(
                id: "prompt \(conversation.id)", text: "\(lines) in start prompt", figure: lines,
                place: conversation.shortName, conversationID: conversation.id, submode: .conversations
            ))
        }
        for conversation in conversations {
            for turn in conversation.turns where turn.systemPromptChanged {
                out.append(TrafficNote(
                    id: "system \(turn.id)", text: "System prompt changed", figure: "System prompt changed",
                    place: "\(conversation.shortName) · turn \(turn.turnNumber)",
                    conversationID: conversation.id, submode: .conversations
                ))
            }
        }
        return out
    }
}

private struct TrafficRail: View {
    @ObservedObject var store: SiloStore
    let ledger: SpanLedger
    let conversations: [WireConversation]
    let activeID: String
    let palette: Palette

    var body: some View {
        let notes = TrafficNote.notes(conversations)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                summary
                Hairline(color: palette.line)
                sectionLabel("Conversations")
                VStack(spacing: 0) {
                    ForEach(TrafficTreeRow.rows(conversations)) { row in
                        conversationRow(row)
                    }
                }
                .padding(.horizontal, 4)
                if !notes.isEmpty {
                    Hairline(color: palette.line)
                        .padding(.top, 8)
                    sectionLabel("Notable")
                    VStack(spacing: 0) {
                        ForEach(notes) { note in
                            noteRow(note)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(.bottom, 8)
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        CapsLabel(text: text, palette: palette)
            .padding(.horizontal, TrafficMetrics.gutter)
            .frame(height: 28, alignment: .bottomLeading)
            .padding(.bottom, 4)
    }

    // MARK: Summary

    /// The counts of the stretch on show: calls, bytes that could be read against bytes that
    /// came sealed, tokens read from the provider's cache, and gaps.
    private var summary: some View {
        let visible = conversations.reduce(0) { $0 + $1.visibleBytes }
        let sealed = conversations.reduce(0) { $0 + $1.sealedReasoningBytes }
        let cached = conversations.reduce(0) { $0 + $1.cachedTokens }
        let calls = max(ledger.modelCalls, conversations.reduce(0) { $0 + $1.turnCount })

        return VStack(alignment: .leading, spacing: 8) {
            Text("\(SpanLedger.count(calls, "model call")) · \(SpanLedger.count(conversations.count, "conversation"))")
                .font(.silo(.label, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(palette.ink)
            TrafficShareBar(visible: visible, sealed: sealed, scale: 1, palette: palette)
                .frame(height: 4)
            HStack(spacing: 0) {
                Text("\(ByteText.text(visible)) visible")
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                Text("\(ByteText.text(sealed)) sealed")
                    .foregroundStyle(sealed > 0 ? palette.amberText : palette.ink2)
            }
            .font(.siloMono(.label))
            HStack(spacing: 0) {
                Text("\(TokenText.text(cached)) cached tokens")
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                SiloBadge(
                    text: SpanLedger.count(ledger.gaps, "gap"), palette: palette,
                    tone: ledger.gaps > 0 ? .attention : .neutral
                )
            }
        }
        .lineLimit(1)
        .padding(.horizontal, TrafficMetrics.gutter)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    // MARK: Conversations

    private func conversationRow(_ row: TrafficTreeRow) -> some View {
        let conversation = row.conversation
        let selected = conversation.id == activeID

        return Button {
            store.selectedTrafficConversationID = conversation.id
        } label: {
            HStack(spacing: 0) {
                if row.depth > 0 {
                    TrafficElbow(continues: !row.isLastChild)
                        .stroke(palette.lineStrong, lineWidth: 1)
                        .frame(width: TrafficMetrics.childIndent)
                        .padding(.leading, CGFloat(row.depth - 1) * TrafficMetrics.childIndent)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(conversation.shortName)
                            .font(.silo(.label, weight: .medium))
                            .foregroundStyle(palette.ink)
                        Spacer(minLength: 6)
                        Text(SpanLedger.count(conversation.turnCount, "turn"))
                            .font(.siloMono(.caption))
                            .foregroundStyle(palette.ink2)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(conversation.model)
                            .font(.siloMono(.caption))
                            .foregroundStyle(palette.ink2)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        if conversation.parentConversationID != nil {
                            // Only a conversation another one started says so.
                            Text(conversation.spawnedAtTime.map { "subagent · \($0)" } ?? "subagent")
                                .font(.siloMono(.caption))
                                .foregroundStyle(palette.ink2)
                                .help("Started by another conversation")
                        } else if let spawned = conversation.spawnedAtTime {
                            Text(spawned)
                                .font(.siloMono(.caption))
                                .foregroundStyle(palette.ink2)
                        }
                    }
                }
                .lineLimit(1)
            }
        }
        .buttonStyle(TrafficRailRowStyle(palette: palette, selected: selected, height: TrafficMetrics.conversationRowHeight))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Notes

    private func noteRow(_ note: TrafficNote) -> some View {
        Button {
            store.selectedTrafficConversationID = note.conversationID
            store.trafficSubmode = note.submode
        } label: {
            HStack(spacing: 4) {
                EpistemicRailView(kind: .fact, palette: palette)
                    .padding(.vertical, 5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(noteText(note))
                        .font(.silo(.label))
                    Text(note.place)
                        .font(.siloMono(.caption))
                        .foregroundStyle(palette.ink2)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, -4)
        }
        .buttonStyle(TrafficRailRowStyle(palette: palette, selected: false, height: TrafficMetrics.noteRowHeight))
        .focusEffectDisabled()
    }

    /// The note with its measure in amber.
    private func noteText(_ note: TrafficNote) -> AttributedString {
        var out = AttributedString(note.text)
        out[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.ink
        if let range = out.range(of: note.figure) {
            out[range][AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.amberText
        }
        return out
    }
}

/// The line from a conversation down to one it started: down the middle of the indent, then
/// across to the row. It runs on down when another one follows.
private struct TrafficElbow: Shape {
    let continues: Bool

    func path(in rect: CGRect) -> Path {
        let x = (rect.minX + rect.width / 2).rounded() + 0.5
        let y = rect.midY.rounded() + 0.5
        var path = Path()
        path.move(to: CGPoint(x: x, y: rect.minY))
        path.addLine(to: CGPoint(x: x, y: continues ? rect.maxY : y))
        path.move(to: CGPoint(x: x, y: y))
        path.addLine(to: CGPoint(x: rect.maxX - 3, y: y))
        return path
    }
}

/// A row of the rail: a rounded fill inside the rail's 4pt inset.
private struct TrafficRailRowStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool
    let height: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        TrafficRailRowBody(configuration: configuration, palette: palette, selected: selected, height: height)
    }
}

private struct TrafficRailRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool
    let height: CGFloat

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth).opacity(isFocused ? 1 : 0))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }

    private var fill: Color {
        if selected || configuration.isPressed { return palette.activeFill }
        return hovering ? palette.hover : .clear
    }
}

/// Bytes that could be read, then bytes that came sealed, as two parts of one bar. `scale` is
/// how much of the room the two fill together.
private struct TrafficShareBar: View {
    let visible: Int
    let sealed: Int
    let scale: Double
    let palette: Palette

    var body: some View {
        GeometryReader { geometry in
            let total = max(1, visible + sealed)
            let width = geometry.size.width * min(1, max(0, scale))
            // A part that is there is never thinner than a point.
            let sealedWidth = sealed > 0 ? max(1, (width * Double(sealed) / Double(total)).rounded()) : 0
            let visibleWidth = max(visible > 0 ? 1 : 0, width - sealedWidth - (sealed > 0 && visible > 0 ? 1 : 0))

            HStack(spacing: sealed > 0 && visible > 0 ? 1 : 0) {
                Rectangle().fill(palette.color(.factRail)).frame(width: visibleWidth)
                Rectangle().fill(palette.amber).frame(width: sealedWidth)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(palette.line)
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Right pane

private struct TrafficPane: View {
    @ObservedObject var store: SiloStore
    let conversation: WireConversation
    let palette: Palette

    var body: some View {
        VStack(spacing: 0) {
            bar
            Hairline(color: palette.line)
            switch store.trafficSubmode {
            case .conversations:
                TrafficTurnList(conversation: conversation, palette: palette)
                    .id(conversation.id)
            case .sealedReasoning:
                TrafficSealedTable(conversation: conversation, palette: palette)
                    .id(conversation.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.canvas)
    }

    private var bar: some View {
        let turns = SpanLedger.count(conversation.turnCount, "turn")
        let tokens = "\(TokenText.text(conversation.inputTokens)) in · \(TokenText.text(conversation.cachedTokens)) cached · \(TokenText.text(conversation.outputTokens)) out"

        return HStack(spacing: 8) {
            // The tokens step aside before anything is cut.
            ViewThatFits(in: .horizontal) {
                lead("\(turns) · \(tokens)")
                lead(turns)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SlidingControl(
                options: TrafficSubmode.allCases,
                selection: $store.trafficSubmode,
                label: { $0.rawValue },
                palette: palette,
                compact: true
            )
        }
        .padding(.horizontal, TrafficMetrics.gutter)
        .frame(height: TrafficMetrics.barHeight)
        .background(palette.plane)
    }

    /// The conversation on show: its title, its model, then its counts.
    private func lead(_ counts: String) -> some View {
        HStack(spacing: 8) {
            Text(conversation.title)
                .font(.silo(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
            SiloBadge(text: conversation.model, palette: palette)
            Text(counts)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
        }
        .lineLimit(1)
        .fixedSize()
    }
}

// MARK: Conversations

/// Every message of one conversation, oldest first. A conversation that another one started
/// opens on the prompt it was started with.
private struct TrafficTurnList: View {
    let conversation: WireConversation
    let palette: Palette

    var body: some View {
        // The widest role of the conversation sets the column, so every row starts its text at
        // the same place.
        let roleWidth: CGFloat = conversation.turns.contains { $0.role == .parentToSubagent } ? 116 : 64

        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !conversation.promptDiffLines.isEmpty {
                    TrafficPromptDiff(lines: conversation.promptDiffLines, palette: palette)
                    Hairline(color: palette.line)
                }
                ForEach(conversation.turns) { turn in
                    TrafficTurnRow(turn: turn, roleWidth: roleWidth, palette: palette)
                }
            }
            .padding(.bottom, 12)
        }
    }
}

/// The prompt a conversation was started with, line by line, against what the owner wrote.
/// A line the owner never wrote is washed and tagged.
private struct TrafficPromptDiff: View {
    let lines: [PromptDiffLine]
    let palette: Palette

    var body: some View {
        let added = lines.count { $0.kind == .addedByParent }

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Start prompt compared with your turns")
                    .font(.silo(.label, weight: .medium))
                    .foregroundStyle(palette.ink)
                Spacer(minLength: 8)
                if added > 0 {
                    SiloBadge(text: "\(added) added by parent", palette: palette, tone: .attention, mono: false)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, TrafficMetrics.gutter)
            .frame(height: 32)

            ForEach(lines) { line in
                let isAdded = line.kind == .addedByParent
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(line.text)
                        .font(.siloMono(.label))
                        .foregroundStyle(isAdded ? palette.ink : palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if isAdded {
                        Text("+ parent")
                            .font(.siloMono(.caption, weight: .medium))
                            .foregroundStyle(palette.amberText)
                            .fixedSize()
                    }
                }
                .padding(.leading, TrafficMetrics.gutter + EpistemicRail.width + 4)
                .padding(.trailing, TrafficMetrics.gutter)
                .padding(.vertical, 4)
                .frame(minHeight: TrafficMetrics.rowHeight)
                .background(isAdded ? palette.amberWash : .clear)
                .overlay(alignment: .leading) {
                    EpistemicRailView(kind: .fact, palette: palette)
                        .padding(.leading, TrafficMetrics.gutter)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(isAdded ? "Added by parent: \(line.text)" : line.text)
            }
        }
        .padding(.bottom, 8)
        .background(palette.plane)
    }
}

/// One message as it crossed the boundary: its number, time and sender, what it said, the tool
/// calls it asked for, and how much reasoning came sealed with it. A reply that stands out
/// carries an accent at its leading edge.
private struct TrafficTurnRow: View {
    let turn: WireTurn
    let roleWidth: CGFloat
    let palette: Palette

    private static let numberWidth: CGFloat = 30
    private static let timeWidth: CGFloat = 58
    private static let sealedWidth: CGFloat = 104

    private var isNotable: Bool {
        turn.hasLargeSealedBlock || turn.highlightNote != nil || turn.systemPromptChanged
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Replies are numbered. The message a reply answers stands unnumbered above it.
            Text(verbatim: turn.role == .assistant ? "#\(turn.turnNumber)" : "")
                .font(.siloMono(.label, weight: .medium))
                .foregroundStyle(isNotable ? palette.ink : palette.ink2)
                .frame(width: Self.numberWidth, alignment: .leading)
            Text(turn.time)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: Self.timeWidth, alignment: .leading)
            SiloBadge(text: turn.role.rawValue, palette: palette, mono: false)
                .frame(width: roleWidth, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            sealed
                .frame(width: Self.sealedWidth, alignment: .trailing)
        }
        .padding(.leading, TrafficMetrics.gutter)
        .padding(.trailing, TrafficMetrics.gutter)
        .padding(.vertical, 6)
        .overlay(alignment: .leading) {
            if isNotable {
                Rectangle()
                    .fill(turn.hasLargeSealedBlock || turn.systemPromptChanged ? palette.amber : palette.color(.factRail))
                    .frame(width: TrafficMetrics.accentWidth)
                    .padding(.vertical, 3)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            if turn.systemPromptChanged {
                SiloBadge(text: "system prompt changed", palette: palette, tone: .attention, mono: false)
            }
            if !turn.text.isEmpty {
                Text(turn.text)
                    .font(.silo(.label))
                    .foregroundStyle(palette.ink)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            ForEach(Array(turn.toolCalls.enumerated()), id: \.offset) { _, call in
                TrafficToolTag(call: call, palette: palette)
            }
            if let note = turn.highlightNote {
                Text(note)
                    .font(.silo(.caption))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The size of the reasoning that came sealed. A large block is a badge, the rest quiet.
    @ViewBuilder
    private var sealed: some View {
        if turn.hasLargeSealedBlock {
            SiloBadge(text: "\(ByteText.text(turn.sealedReasoningBytes)) sealed", palette: palette, tone: .attention)
        } else if turn.sealedReasoningBytes > 0 {
            Text("\(ByteText.text(turn.sealedReasoningBytes)) sealed")
                .font(.siloMono(.caption))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
        }
    }
}

/// One tool call as the reply wrote it: the tool, then what it was called with. A long one
/// wraps inside its tag and is never cut.
private struct TrafficToolTag: View {
    let call: String
    let palette: Palette

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)

        Text(text)
            .font(.siloMono(.label))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
    }

    private var text: AttributedString {
        let parts = call.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        var tool = AttributedString(String(parts.first ?? ""))
        tool[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.ink2
        guard parts.count > 1 else { return tool }
        var rest = AttributedString(" " + parts[1])
        rest[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = palette.ink
        return tool + rest
    }
}

// MARK: Sealed reasoning

/// `16 | turn 36 | 10 | time 58 | 10 | model 112 | 10 | bar | 10 | visible 60 | 10 | sealed 60 |
/// 10 | tokens 150 | 16`.
private enum SealedGrid {
    static let gap: CGFloat = 10
    static let turnWidth: CGFloat = 36
    static let timeWidth: CGFloat = 58
    static let modelWidth: CGFloat = 112
    static let sizeWidth: CGFloat = 60
    static let tokensWidth: CGFloat = 150
    static let barHeight: CGFloat = 6
    /// From the leading edge to where the bar starts.
    static var barLeading: CGFloat {
        TrafficMetrics.gutter + turnWidth + timeWidth + modelWidth + 3 * gap
    }
}

/// Reply by reply, how much could be read against how much came sealed. Silo sees the size of
/// a sealed block and nothing of what is in it.
private struct TrafficSealedTable: View {
    let conversation: WireConversation
    let palette: Palette

    var body: some View {
        let replies = conversation.replies
        let largest = replies.map { $0.visibleBytes + $0.sealedReasoningBytes }.max() ?? 0

        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                summary
                Hairline(color: palette.line)
                Section {
                    ForEach(replies) { turn in
                        row(turn, largest: largest)
                    }
                    Text("Silo records the byte length of sealed reasoning blocks at the boundary and nothing inside them.")
                        .font(.silo(.caption))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, TrafficMetrics.gutter)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                } header: {
                    header
                }
            }
        }
    }

    // MARK: Summary

    private var summary: some View {
        let visible = conversation.visibleBytes
        let sealed = conversation.sealedReasoningBytes
        let share = visible + sealed > 0 ? Int((Double(sealed) / Double(visible + sealed) * 100).rounded()) : 0
        let largest = conversation.largestSealedReply.flatMap { $0.sealedReasoningBytes > 0 ? $0 : nil }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 32) {
                stat("Visible", value: ByteText.text(visible), swatch: palette.color(.factRail))
                stat("Sealed", value: "\(ByteText.text(sealed)) · \(share)%", swatch: palette.amber)
                if let largest {
                    stat(
                        "Largest sealed reply",
                        value: "Turn \(largest.turnNumber) · \(ByteText.text(largest.sealedReasoningBytes))",
                        swatch: nil, attention: largest.hasLargeSealedBlock
                    )
                }
                Spacer(minLength: 0)
            }
            TrafficShareBar(visible: visible, sealed: sealed, scale: 1, palette: palette)
                .frame(height: SealedGrid.barHeight)
        }
        .padding(.horizontal, TrafficMetrics.gutter)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }

    /// One figure of the summary. Its swatch is the colour the bars draw it in.
    private func stat(_ name: String, value: String, swatch: Color?, attention: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let swatch {
                    Rectangle().fill(swatch).frame(width: 6, height: 6)
                }
                CapsLabel(text: name, palette: palette)
            }
            Text(value)
                .font(.silo(.title, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(attention ? palette.amberText : palette.ink)
        }
        .lineLimit(1)
        .fixedSize()
    }

    // MARK: Table

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: SealedGrid.gap) {
                CapsLabel(text: "Turn", palette: palette)
                    .frame(width: SealedGrid.turnWidth, alignment: .leading)
                CapsLabel(text: "Time", palette: palette)
                    .frame(width: SealedGrid.timeWidth, alignment: .leading)
                CapsLabel(text: "Model", palette: palette)
                    .frame(width: SealedGrid.modelWidth, alignment: .leading)
                CapsLabel(text: "Visible and sealed", palette: palette)
                    .frame(maxWidth: .infinity, alignment: .leading)
                CapsLabel(text: "Visible", palette: palette)
                    .frame(width: SealedGrid.sizeWidth, alignment: .trailing)
                CapsLabel(text: "Sealed", palette: palette)
                    .frame(width: SealedGrid.sizeWidth, alignment: .trailing)
                CapsLabel(text: "In / cached / out", palette: palette)
                    .frame(width: SealedGrid.tokensWidth, alignment: .trailing)
            }
            .padding(.horizontal, TrafficMetrics.gutter)
            .frame(height: TrafficMetrics.rowHeight)
            Hairline(color: palette.line)
        }
        .background(palette.canvas)
    }

    private func row(_ turn: WireTurn, largest: Int) -> some View {
        let total = turn.visibleBytes + turn.sealedReasoningBytes
        let large = turn.hasLargeSealedBlock

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SealedGrid.gap) {
                Text(verbatim: "#\(turn.turnNumber)")
                    .font(.siloMono(.label, weight: .medium))
                    .foregroundStyle(large || turn.highlightNote != nil ? palette.ink : palette.ink2)
                    .frame(width: SealedGrid.turnWidth, alignment: .leading)
                Text(turn.time)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: SealedGrid.timeWidth, alignment: .leading)
                Text(turn.model)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .truncationMode(.middle)
                    .frame(width: SealedGrid.modelWidth, alignment: .leading)
                TrafficShareBar(
                    visible: turn.visibleBytes, sealed: turn.sealedReasoningBytes,
                    scale: largest > 0 ? Double(total) / Double(largest) : 0, palette: palette
                )
                .frame(height: SealedGrid.barHeight)
                .frame(maxWidth: .infinity)
                Text(ByteText.text(turn.visibleBytes))
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .frame(width: SealedGrid.sizeWidth, alignment: .trailing)
                Text(turn.sealedReasoningBytes > 0 ? ByteText.text(turn.sealedReasoningBytes) : "0")
                    .font(.siloMono(.label, weight: large ? .semibold : .regular))
                    .foregroundStyle(large ? palette.amberText : palette.ink2)
                    .frame(width: SealedGrid.sizeWidth, alignment: .trailing)
                Text("\(TokenText.text(turn.inputTokens)) / \(TokenText.text(turn.cachedTokens)) / \(TokenText.text(turn.outputTokens))")
                    .font(.siloMono(.caption))
                    .foregroundStyle(palette.ink2)
                    .frame(width: SealedGrid.tokensWidth, alignment: .trailing)
            }
            .lineLimit(1)
            .padding(.horizontal, TrafficMetrics.gutter)
            .frame(height: TrafficMetrics.rowHeight)

            if let note = turn.highlightNote {
                Text(note)
                    .font(.silo(.caption))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .padding(.leading, SealedGrid.barLeading)
                    .padding(.trailing, TrafficMetrics.gutter)
                    .padding(.bottom, 6)
            }
        }
        .overlay(alignment: .leading) {
            if large {
                Rectangle()
                    .fill(palette.amber)
                    .frame(width: TrafficMetrics.accentWidth)
                    .padding(.vertical, 3)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
