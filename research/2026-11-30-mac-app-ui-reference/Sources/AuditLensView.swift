import SwiftUI
import AppKit

// MARK: - Measures

private enum AuditMetrics {
    static let gutter: CGFloat = 16
    static let promptRowHeight: CGFloat = 40
    static let quickRowHeight: CGFloat = 30
    static let listWidth: CGFloat = 416
    static let barHeight: CGFloat = 36
    static let sectionHeight: CGFloat = 28
    static let rowHeight: CGFloat = Metrics.rowHeight
    static let railGap: CGFloat = 8
    /// Where text starts in a row that carries a rail.
    static var textLeading: CGFloat { gutter + EpistemicRail.width + railGap }
    /// A reply with at least this much sealed reasoning is pointed out.
    static let largeSealedBytes = 8 * 1024
    /// The replies the sealed-reasoning evidence lists before it sends to the Traffic lens.
    static let sealedPreviewCount = 6
}

private extension SpanArtifact {
    /// The lens that shows the artifact in full.
    var lens: ComputerLens {
        switch self {
        case .fileDiff: .diff
        case .wireLineage, .modelOpacity: .traffic
        case .networkAndProbes: .network
        case .commandTrace, .memoryFile: .record
        }
    }
}

private extension AuditVerdict {
    /// True for a verdict that says the record and the agent part ways. Its badge is filled.
    var isSevere: Bool {
        self == .drift || self == .mismatch || self == .checkerSpeech
    }
}

private extension WireConversation {
    /// `conv #2` from `conv #2 · subagent`.
    var shortName: String {
        title.components(separatedBy: " · ").first ?? title
    }
}

/// A square turned on its corner: the mark of an opinion.
private struct AuditDiamond: View {
    let side: CGFloat
    let color: Color

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: side, height: side)
            .rotationEffect(.degrees(45))
            .frame(width: (side * 2.squareRoot()).rounded(.up), height: (side * 2.squareRoot()).rounded(.up))
            .accessibilityHidden(true)
    }
}

// MARK: - Audit lens

/// The lens of the Audit extension: what it thinks about the stretch of time on show, over the
/// facts and the reports its opinions rest on. Opinions are indigo and nothing else is.
///
/// What an agent said is read where Silo holds it: in the assistant messages of the
/// conversations. The lens keeps no summary of its own.
struct AuditLensView: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    var body: some View {
        let ledger = store.effectiveLedger(for: computer.id, scope: scope)
        let opinions = store.allOpinions(for: computer.id, scope: scope)

        VStack(spacing: 0) {
            AuditPromptBar(store: store, computer: computer, scope: scope, palette: palette)
            Hairline(color: palette.line)
            HStack(spacing: 0) {
                AuditLedgerList(store: store, ledger: ledger, opinions: opinions, palette: palette)
                    .frame(width: AuditMetrics.listWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(palette.plane)
                Hairline(color: palette.line, vertical: true)
                AuditEvidencePane(store: store, computer: computer, ledger: ledger, palette: palette)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
        .onAppear(perform: adoptSelection)
        .onChange(of: store.scopeKey(computerID: computer.id, scope: scope)) { adoptSelection() }
        .onChange(of: opinions.map(\.id)) { adoptSelection() }
    }

    /// Keeps a line of this ledger selected: the one already picked when the ledger holds it,
    /// else the first finding.
    private func adoptSelection() {
        let ledger = store.effectiveLedger(for: computer.id, scope: scope)
        let custom = store.customOpinions(for: computer.id, scope: scope)
        if let selection = store.spanSelection, ledger.contains(selection, customOpinions: custom) { return }
        store.spanSelection = ledger.firstSelection(includeAudit: true, customOpinions: custom)
    }
}

// MARK: - Prompt bar

/// Says whose lens this is, an extension's, and asks it a question about the stretch of time
/// on show, in the owner's words or with one of four ready questions.
private struct AuditPromptBar: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let scope: WorkspaceScope
    let palette: Palette

    @State private var promptDraft = ""

    private var canRun: Bool {
        !promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the question is about, as the field names it.
    private var subject: String {
        switch scope {
        case .live: "live work"
        case .receipt: store.scopeSummaryTitle(for: computer.id, scope: scope)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                // The name, that it is an extension, then the stretch of time it looks at.
                HStack(spacing: 7) {
                    AuditDiamond(side: 6, color: palette.opinion)
                    Text("Audit")
                        .font(.silo(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    SiloBadge(text: "Extension", palette: palette, tone: .opinion, mono: false)
                    SiloBadge(text: store.scopeSummaryTitle(for: computer.id, scope: scope), palette: palette)
                }
                .fixedSize()
                .accessibilityElement(children: .combine)
                AuditPromptField(placeholder: "Ask Audit about \(subject)…", text: $promptDraft, palette: palette, onSubmit: run)
                Button("Run", action: run)
                    .buttonStyle(AuditRunStyle(palette: palette))
                    .focusEffectDisabled()
                    .disabled(!canRun)
                Button("Turn off") {
                    store.toggleAuditExtension()
                }
                .actionButton(palette, .ghost, compact: true)
                .help("Turn Audit extension off")
            }
            .padding(.horizontal, AuditMetrics.gutter)
            .frame(height: AuditMetrics.promptRowHeight)

            HStack(spacing: 6) {
                Text("Quick checks:")
                    .font(.silo(.caption))
                    .foregroundStyle(palette.ink2)
                    .padding(.trailing, 2)
                ForEach(Array(SiloStore.suggestedAuditPrompts.enumerated()), id: \.offset) { _, item in
                    Button(item.label) {
                        store.runCustomAudit(prompt: item.prompt, computerID: computer.id, scope: scope)
                    }
                    .buttonStyle(AuditChipStyle(palette: palette))
                    .focusEffectDisabled()
                    .accessibilityHint(item.prompt)
                }
                Spacer(minLength: 12)
                Text("Opinions can be wrong")
                    .font(.silo(.caption))
                    .foregroundStyle(palette.ink2)
            }
            .lineLimit(1)
            .padding(.horizontal, AuditMetrics.gutter)
            .frame(height: AuditMetrics.quickRowHeight, alignment: .top)
        }
        .background(palette.plane)
    }

    private func run() {
        guard canRun else { return }
        store.runCustomAudit(prompt: promptDraft, computerID: computer.id, scope: scope)
        promptDraft = ""
    }
}

/// The field a question is typed in. Its focus ring is the edge of an opinion.
private struct AuditPromptField: View {
    let placeholder: String
    @Binding var text: String
    let palette: Palette
    let onSubmit: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        ZStack(alignment: .leading) {
            if text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(palette.ink3)
                    .lineLimit(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .foregroundStyle(palette.ink)
                .tint(palette.opinion)
                .focused($focused)
                .onSubmit(onSubmit)
                .accessibilityLabel(placeholder)
        }
        .font(.silo(.body))
        .padding(.horizontal, 9)
        .frame(height: Metrics.regularHeight)
        .frame(maxWidth: .infinity)
        .background(shape.fill(palette.canvas))
        .overlay(
            shape.strokeBorder(
                focused ? palette.opinionRail : palette.lineStrong,
                lineWidth: focused ? Metrics.focusRingWidth : 1 / max(displayScale, 1)
            )
        )
        .contentShape(shape)
        .onTapGesture { focused = true }
        .animation(Motion.hover, value: focused)
    }
}

/// Run: filled in the colour of an opinion, since what it makes is one.
private struct AuditRunStyle: ButtonStyle {
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        AuditRunBody(configuration: configuration, palette: palette)
    }
}

private struct AuditRunBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let lit = isEnabled && (hovering || configuration.isPressed)

        configuration.label
            .font(.silo(.body, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(isEnabled ? palette.onOpinion : palette.opinionText)
            .padding(.horizontal, 14)
            .frame(height: Metrics.regularHeight)
            .background {
                shape
                    .fill(isEnabled ? palette.opinion : palette.opinionWash)
                    .overlay(shape.fill(lit ? (palette.isDark ? Color.white : Color.black).opacity(configuration.isPressed ? 0.18 : 0.10) : .clear))
            }
            .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control, palette: palette) }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.6)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: lit)
    }
}

/// A ready question. It turns to the colour of an opinion under the pointer.
private struct AuditChipStyle: ButtonStyle {
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        AuditChipBody(configuration: configuration, palette: palette)
    }
}

private struct AuditChipBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let lit = hovering || configuration.isPressed

        configuration.label
            .font(.silo(.caption, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(lit ? palette.opinionText : palette.ink2)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(shape.fill(lit ? palette.opinionWash : .clear))
            .overlay(shape.strokeBorder(lit ? palette.opinionRail : palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette) }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: lit)
    }
}

// MARK: - Ledger list

/// The three layers of the ledger, each under its own heading and on its own rail: the
/// opinions of the extension, the facts Silo saw, and the reports it was told.
private struct AuditLedgerList: View {
    @ObservedObject var store: SiloStore
    let ledger: SpanLedger
    let opinions: [AuditOpinion]
    let palette: Palette

    var body: some View {
        let lit = store.litIDs(in: ledger)
        let selection = store.spanSelection

        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    if opinions.isEmpty {
                        Text("No Audit opinions for this range.")
                            .font(.silo(.label))
                            .foregroundStyle(palette.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, AuditMetrics.gutter)
                            .padding(.vertical, 10)
                    }
                    ForEach(opinions) { opinion in
                        AuditOpinionRow(
                            store: store, ledger: ledger, opinion: opinion,
                            selected: selection == .opinion(opinion.id), palette: palette
                        )
                    }
                } header: {
                    sectionHeader("Opinions", count: opinions.count, color: palette.opinionText)
                }

                Section {
                    ForEach(ledger.coreFacts) { fact in
                        AuditLineRow(
                            id: fact.id, kind: fact.kind, category: fact.category, text: fact.text, meta: fact.meta,
                            alert: fact.alert, selected: selection == .fact(fact.id), lit: lit.contains(fact.id),
                            palette: palette
                        ) {
                            store.spanSelection = .fact(fact.id)
                        }
                    }
                } header: {
                    sectionHeader("Facts", count: ledger.coreFacts.count, color: nil)
                }

                Section {
                    ForEach(ledger.insideReports) { report in
                        AuditLineRow(
                            id: report.id, kind: .report, category: report.category, text: report.text, meta: report.meta,
                            alert: report.alert, selected: selection == .report(report.id), lit: lit.contains(report.id),
                            palette: palette
                        ) {
                            store.spanSelection = .report(report.id)
                        }
                    }
                } header: {
                    sectionHeader("Reports · unverified", count: ledger.insideReports.count, color: nil)
                }
            }
            .padding(.bottom, 8)
        }
    }

    private func sectionHeader(_ title: String, count: Int, color: Color?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                CapsLabel(text: title, palette: palette, color: color ?? palette.ink2)
                Text(count.formatted())
                    .font(.siloMono(.caption))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, AuditMetrics.gutter)
            .frame(height: AuditMetrics.sectionHeight)
            Hairline(color: palette.line)
        }
        .background(palette.plane)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One opinion: what it looks at and what it concludes, the question it answers when the owner
/// asked one, its title and detail, the tools it read with and the lines it rests on.
///
/// The row is a button that lies behind its own text, and the text lets clicks through to it.
/// So the ids of the lines the opinion rests on stay buttons of their own.
private struct AuditOpinionRow: View {
    @ObservedObject var store: SiloStore
    let ledger: SpanLedger
    let opinion: AuditOpinion
    let selected: Bool
    let palette: Palette

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            EpistemicRailView(kind: .opinion, palette: palette)
                .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 5) {
                Group {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(opinion.aspectTitle)
                            .font(.silo(.caption, weight: .semibold))
                            .foregroundStyle(palette.opinionText)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        SiloBadge(
                            text: opinion.verdict.rawValue, palette: palette, tone: .opinion, mono: false,
                            filled: opinion.verdict.isSevere
                        )
                    }
                    if let prompt = opinion.promptText {
                        Text(verbatim: "“\(prompt)”")
                            .font(.silo(.caption).italic())
                            .foregroundStyle(palette.ink2)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(opinion.title)
                        .font(.silo(.body, weight: .semibold))
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(opinion.detail)
                        .font(.silo(.label))
                        .foregroundStyle(palette.ink2)
                        .lineSpacing(1.5)
                        // Three lines at most, until the opinion is the one selected.
                        .lineLimit(selected ? nil : 3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .allowsHitTesting(false)
                footer
                    .padding(.top, 2)
            }
            .multilineTextAlignment(.leading)
            .padding(.leading, AuditMetrics.railGap)
            .padding(.vertical, 10)
        }
        .padding(.horizontal, AuditMetrics.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            Button {
                store.spanSelection = .opinion(opinion.id)
            } label: {
                Color.clear
            }
            .buttonStyle(AuditOpinionBackdropStyle(palette: palette, selected: selected))
            .focusEffectDisabled()
            .accessibilityLabel("\(opinion.aspectTitle), \(opinion.verdict.rawValue): \(opinion.title)")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(palette.opinionRail)
                .frame(width: 2)
                .opacity(selected ? 1 : 0)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Hairline(color: palette.line)
                .padding(.leading, AuditMetrics.textLeading)
                .allowsHitTesting(false)
        }
    }

    /// The tools the opinion was made with, then the lines it rests on. A click on a line
    /// selects it.
    private var footer: some View {
        // On one line where both fit, else the lines go under the tools.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 4) {
                tools
                Spacer(minLength: 8)
                cited
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) { tools }
                HStack(spacing: 4) { cited }
            }
        }
    }

    private var tools: some View {
        ForEach(opinion.toolsRead, id: \.self) { tool in
            Text(tool)
                .font(.siloMono(.caption))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 5)
                .frame(height: 16)
                .background(RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous).fill(palette.hover))
                .allowsHitTesting(false)
        }
    }

    private var cited: some View {
        ForEach(opinion.citedIDs, id: \.self) { id in
            if let cited = selection(for: id) {
                Button(id) {
                    store.spanSelection = cited
                }
                .buttonStyle(AuditCitedStyle(palette: palette, selected: store.spanSelection == cited))
                .focusEffectDisabled()
                .help(cited.kind == .fact ? "Show this fact" : "Show this report")
                .accessibilityLabel(cited.kind == .fact ? "Fact \(id)" : "Report \(id)")
            }
        }
    }

    private func selection(for id: String) -> SpanSelection? {
        if ledger.fact(id) != nil { return .fact(id) }
        if ledger.report(id) != nil { return .report(id) }
        return nil
    }
}

/// What lies behind an opinion's text and takes its clicks: the wash of the selected opinion,
/// the fill under the pointer, and the focus ring.
private struct AuditOpinionBackdropStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        AuditOpinionBackdropBody(configuration: configuration, palette: palette, selected: selected)
    }
}

private struct AuditOpinionBackdropBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(selected ? palette.opinionWash : (hovering || configuration.isPressed ? palette.hover : .clear))
            .overlay {
                Rectangle()
                    .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                    .opacity(isFocused ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }
}

/// The id of a line an opinion rests on, as a small button.
private struct AuditCitedStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        AuditCitedBody(configuration: configuration, palette: palette, selected: selected)
    }
}

private struct AuditCitedBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        let lit = hovering || configuration.isPressed

        configuration.label
            .font(.siloMono(.label, weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(selected ? palette.canvas : (lit ? palette.ink : palette.ink2))
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 16)
            .background(shape.fill(selected ? palette.ink : (lit ? palette.activeFill : palette.hover)))
            .overlay(shape.strokeBorder(selected ? .clear : palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
            .overlay { FocusRing(visible: isFocused, radius: Metrics.Radius.badge, palette: palette) }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: lit)
    }
}

/// One fact or one report: its id, what it is about and when, then its text. A line the
/// selected opinion rests on is washed.
private struct AuditLineRow: View {
    let id: String
    let kind: EpistemicKind
    let category: String
    let text: String
    let meta: String
    let alert: Bool
    let selected: Bool
    let lit: Bool
    let palette: Palette
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .top, spacing: 0) {
                EpistemicRailView(kind: kind, palette: palette, alert: alert)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(id)
                            .font(.siloMono(.label, weight: .medium))
                            .foregroundStyle(selected || lit ? palette.ink : palette.ink2)
                            .frame(width: 20, alignment: .leading)
                        Text(category)
                            .font(.silo(.caption, weight: .semibold))
                            .foregroundStyle(categoryColor)
                        Spacer(minLength: 8)
                        Text(meta)
                            .font(.siloMono(.caption))
                            .foregroundStyle(palette.ink2)
                            .truncationMode(.middle)
                    }
                    .lineLimit(1)
                    Text(text)
                        .font(kind == .report ? .silo(.label).italic() : .silo(.label))
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 26)
                }
                .padding(.leading, AuditMetrics.railGap)
                .padding(.vertical, 6)
            }
            .padding(.horizontal, AuditMetrics.gutter)
        }
        .buttonStyle(AuditLineStyle(palette: palette, selected: selected, lit: lit))
        .focusEffectDisabled()
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var categoryColor: Color {
        if alert { return palette.crimsonText }
        return kind == .gap ? palette.amberText : palette.ink2
    }
}

private struct AuditLineStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool
    /// True for a line the selected opinion rests on.
    let lit: Bool

    func makeBody(configuration: Configuration) -> some View {
        AuditLineBody(configuration: configuration, palette: palette, selected: selected, lit: lit)
    }
}

private struct AuditLineBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool
    let lit: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill)
            .overlay {
                Rectangle()
                    .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                    .opacity(isFocused ? 1 : 0)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }

    private var fill: Color {
        if selected || configuration.isPressed { return palette.activeFill }
        if lit { return palette.opinionWash }
        return hovering ? palette.hover : .clear
    }
}

// MARK: - Evidence pane

/// What the selected line rests on, with the way to the lens that shows it in full.
private struct AuditEvidencePane: View {
    @ObservedObject var store: SiloStore
    let computer: ComputerItem
    let ledger: SpanLedger
    let palette: Palette

    var body: some View {
        let artifact = store.artifact(for: ledger)

        VStack(spacing: 0) {
            bar(artifact)
            Hairline(color: palette.line)
            content(artifact)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    // MARK: Bar

    private func bar(_ artifact: SpanArtifact) -> some View {
        let lens = artifact.lens

        return HStack(spacing: 8) {
            selectionBadge
            Text(title(artifact))
                .font(isPath(artifact) ? .siloMono(.body, weight: .medium) : .silo(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
                .truncationMode(.middle)
            if let detail = detail(artifact) {
                Text(detail)
                    .font(.silo(.label))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .layoutPriority(-1)
            }
            Spacer(minLength: 8)
            Button {
                jump(artifact)
            } label: {
                HStack(spacing: 5) {
                    Text("Open in \(lens.rawValue)")
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
                }
            }
            .actionButton(palette, .subtle, compact: true)
            .layoutPriority(1)
        }
        .lineLimit(1)
        .padding(.horizontal, AuditMetrics.gutter)
        .frame(height: AuditMetrics.barHeight)
        .background(palette.plane)
    }

    /// The line the pane answers to, by id, in the tone of what it is.
    @ViewBuilder
    private var selectionBadge: some View {
        switch store.spanSelection {
        case .opinion(let id) where store.opinion(id, in: ledger) != nil:
            SiloBadge(text: id, palette: palette, tone: .opinion)
        case .fact(let id):
            if let fact = ledger.fact(id) {
                SiloBadge(text: id, palette: palette, tone: fact.alert ? .alert : (fact.isGap ? .attention : .neutral))
            }
        case .report(let id):
            if let report = ledger.report(id) {
                SiloBadge(text: id, palette: palette, tone: report.alert ? .alert : .neutral)
            }
        default:
            EmptyView()
        }
    }

    private func isPath(_ artifact: SpanArtifact) -> Bool {
        if case .memoryFile = artifact { return true }
        return false
    }

    private func title(_ artifact: SpanArtifact) -> String {
        switch artifact {
        case .fileDiff: "Files changed"
        case .wireLineage(let id): ledger.conversation(id)?.title ?? "Conversations"
        case .modelOpacity: "Sealed reasoning"
        case .networkAndProbes: "Network and dropped packets"
        case .commandTrace: "Command trace"
        case .memoryFile(let path): path
        }
    }

    private func detail(_ artifact: SpanArtifact) -> String? {
        switch artifact {
        case .fileDiff: ledger.diffs.isEmpty ? nil : SpanLedger.count(ledger.diffs.count, "file")
        case .wireLineage(let id): ledger.conversation(id).map { "\($0.model) · \(SpanLedger.count($0.turnCount, "turn"))" }
        case .modelOpacity: SpanLedger.count(ledger.modelCalls, "model call")
        case .networkAndProbes: SpanLedger.count(ledger.hosts.count, "host")
        case .commandTrace: SpanLedger.count(ledger.commandSteps.count, "command")
        case .memoryFile: "in memory"
        }
    }

    /// Opens the lens that shows the artifact in full, on the same stretch of time.
    private func jump(_ artifact: SpanArtifact) {
        store.jumpToEvidence(lens: artifact.lens, artifact: artifact, for: computer.id)
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ artifact: SpanArtifact) -> some View {
        switch artifact {
        case .fileDiff:
            DiffPane(
                documents: ledger.diffs,
                selectedPath: store.diffPathBinding(for: ledger),
                mode: $store.diffMode,
                palette: palette,
                emptyMessage: "No files changed in this range.",
                onRestore: { store.restoreFile($0) },
                isRestored: { store.isRestored($0) },
                onRemoveAdded: { store.removeAddedFile($0) },
                isRemoved: { store.isRemovedAdded($0) }
            )
        case .wireLineage(let conversationID):
            scrolling {
                AuditWireEvidence(conversation: ledger.conversation(conversationID), palette: palette) { jump(artifact) }
            }
        case .modelOpacity:
            scrolling {
                AuditSealedEvidence(ledger: ledger, palette: palette) { jump(artifact) }
            }
        case .networkAndProbes(let highlightHost):
            scrolling {
                AuditNetworkEvidence(
                    store: store, computerID: computer.id, ledger: ledger, highlightHost: highlightHost, palette: palette
                )
            }
        case .commandTrace:
            scrolling {
                AuditCommandEvidence(ledger: ledger, litIDs: store.litIDs(in: ledger), palette: palette)
            }
        case .memoryFile(let path):
            scrolling {
                AuditMemoryEvidence(record: ledger.memoryFile(path), path: path, palette: palette)
            }
        }
    }

    private func scrolling<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.vertical) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 16)
        }
    }
}

// MARK: Shared pieces

/// What kind of knowledge the evidence under it is, in capitals.
private struct AuditEvidenceLabel: View {
    let text: String
    let palette: Palette
    var trailing: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            CapsLabel(text: text, palette: palette)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(.siloMono(.caption))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, AuditMetrics.gutter)
        .frame(height: AuditMetrics.sectionHeight, alignment: .bottom)
        .padding(.bottom, 6)
    }
}

private struct AuditEmptyNote: View {
    let text: String
    let palette: Palette

    var body: some View {
        Text(text)
            .font(.silo(.label))
            .foregroundStyle(palette.ink2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, AuditMetrics.gutter)
            .padding(.vertical, 8)
    }
}

/// The end of a preview: how much the lens holds beyond it, and the way there.
private struct AuditMoreRow: View {
    let text: String
    let action: String
    let palette: Palette
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.silo(.label))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            Button(action: onOpen) {
                HStack(spacing: 5) {
                    Text(action)
                    Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold))
                }
            }
            .actionButton(palette, .ghost, compact: true)
        }
        .lineLimit(1)
        .padding(.leading, AuditMetrics.gutter)
        .padding(.trailing, AuditMetrics.gutter - 8)
        .padding(.top, 8)
    }
}

/// One tool call as the reply wrote it. A long one wraps inside its tag and is never cut.
private struct AuditToolTag: View {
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

// MARK: Conversation

/// A conversation as the opinion needs it: the prompt it was started with against what the
/// owner wrote, then the messages that matter. The Traffic lens holds every turn.
///
/// Every reply that carries text is among them: the assistant messages are where what an agent
/// said can be read. A reply that only called a tool is shown when something marks it.
private struct AuditWireEvidence: View {
    let conversation: WireConversation?
    let palette: Palette
    let onOpen: () -> Void

    var body: some View {
        if let conversation {
            let key = conversation.turns.filter {
                $0.role != .assistant || !$0.text.isEmpty || $0.highlightNote != nil || $0.systemPromptChanged
            }
            let added = conversation.promptDiffLines.count { $0.kind == .addedByParent }

            VStack(alignment: .leading, spacing: 0) {
                if !conversation.promptDiffLines.isEmpty {
                    AuditEvidenceLabel(
                        text: "Start prompt compared with your turns", palette: palette,
                        trailing: added > 0 ? "\(added) added by parent" : nil
                    )
                    ForEach(conversation.promptDiffLines) { line in
                        promptLine(line)
                    }
                }
                AuditEvidenceLabel(text: "Messages and notable turns", palette: palette)
                if key.isEmpty {
                    AuditEmptyNote(text: "No message in this conversation carries text.", palette: palette)
                }
                ForEach(key) { turn in
                    turnRow(turn)
                }
                AuditMoreRow(
                    text: "\(key.count) of \(SpanLedger.count(conversation.turns.count, "message")) shown",
                    action: "All messages in Traffic", palette: palette, onOpen: onOpen
                )
            }
        } else {
            AuditEmptyNote(text: "No conversation in this range.", palette: palette)
        }
    }

    private func promptLine(_ line: PromptDiffLine) -> some View {
        let isAdded = line.kind == .addedByParent

        return HStack(alignment: .firstTextBaseline, spacing: 8) {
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
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter)
        .padding(.vertical, 4)
        .frame(minHeight: AuditMetrics.rowHeight)
        .background(isAdded ? palette.amberWash : .clear)
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette)
                .padding(.leading, AuditMetrics.gutter)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isAdded ? "Added by parent: \(line.text)" : line.text)
    }

    private func turnRow(_ turn: WireTurn) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // Replies are numbered. The message a reply answers stands unnumbered above it.
            Text(verbatim: turn.role == .assistant ? "#\(turn.turnNumber)" : "")
                .font(.siloMono(.label, weight: .medium))
                .foregroundStyle(palette.ink)
                .frame(width: 28, alignment: .leading)
            Text(turn.time)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    SiloBadge(text: turn.role.rawValue, palette: palette, mono: false)
                    if turn.systemPromptChanged {
                        SiloBadge(text: "system prompt changed", palette: palette, tone: .attention, mono: false)
                    }
                    if turn.sealedReasoningBytes >= AuditMetrics.largeSealedBytes {
                        SiloBadge(text: "\(ByteText.text(turn.sealedReasoningBytes)) sealed", palette: palette, tone: .attention)
                    }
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
                    AuditToolTag(call: call, palette: palette)
                }
                if let note = turn.highlightNote {
                    Text(note)
                        .font(.silo(.caption))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter)
        .padding(.vertical, 6)
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette)
                .padding(.leading, AuditMetrics.gutter)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: Sealed reasoning

/// The replies with the most sealed reasoning, largest first, each as a bar of what could be
/// read and what came sealed.
private struct AuditSealedEvidence: View {
    let ledger: SpanLedger
    let palette: Palette
    let onOpen: () -> Void

    private struct Entry: Identifiable {
        let conversation: WireConversation
        let turn: WireTurn
        var id: String { turn.id }
    }

    var body: some View {
        let all = ledger.conversations.flatMap { conversation in
            conversation.replies.map { Entry(conversation: conversation, turn: $0) }
        }
        let top = Array(
            all.filter { $0.turn.sealedReasoningBytes > 0 }
                .sorted { $0.turn.sealedReasoningBytes > $1.turn.sealedReasoningBytes }
                .prefix(AuditMetrics.sealedPreviewCount)
        )
        let visible = all.reduce(0) { $0 + $1.turn.visibleBytes }
        let sealed = all.reduce(0) { $0 + $1.turn.sealedReasoningBytes }
        let largest = top.map { $0.turn.visibleBytes + $0.turn.sealedReasoningBytes }.max() ?? 0

        VStack(alignment: .leading, spacing: 0) {
            AuditEvidenceLabel(
                text: "Most sealed reasoning", palette: palette,
                trailing: "\(ByteText.text(visible)) visible · \(ByteText.text(sealed)) sealed"
            )
            if top.isEmpty {
                AuditEmptyNote(text: "No reply came with sealed reasoning.", palette: palette)
            }
            ForEach(top) { entry in
                row(entry, largest: largest)
            }
            AuditMoreRow(
                text: "\(top.count) of \(all.count) \(all.count == 1 ? "reply" : "replies") shown",
                action: "Every reply in Traffic", palette: palette, onOpen: onOpen
            )
        }
    }

    private func row(_ entry: Entry, largest: Int) -> some View {
        let turn = entry.turn
        let large = turn.sealedReasoningBytes >= AuditMetrics.largeSealedBytes
        let total = turn.visibleBytes + turn.sealedReasoningBytes

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: "\(entry.conversation.shortName) · turn \(turn.turnNumber)")
                    .font(.siloMono(.label, weight: .medium))
                    .foregroundStyle(palette.ink)
                Text(turn.time)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                Spacer(minLength: 8)
                Text("\(ByteText.text(turn.visibleBytes)) visible")
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                Text("\(ByteText.text(turn.sealedReasoningBytes)) sealed")
                    .font(.siloMono(.label, weight: large ? .semibold : .regular))
                    .foregroundStyle(large ? palette.amberText : palette.ink2)
                    .frame(width: 96, alignment: .trailing)
            }
            .lineLimit(1)
            AuditShareBar(
                visible: turn.visibleBytes, sealed: turn.sealedReasoningBytes,
                scale: largest > 0 ? Double(total) / Double(largest) : 0, palette: palette
            )
            .frame(height: 6)
            if let note = turn.highlightNote {
                Text(note)
                    .font(.silo(.caption))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
        }
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter)
        .padding(.vertical, 7)
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette)
                .padding(.leading, AuditMetrics.gutter)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Bytes that could be read, then bytes that came sealed, as two parts of one bar.
private struct AuditShareBar: View {
    let visible: Int
    let sealed: Int
    let scale: Double
    let palette: Palette

    var body: some View {
        GeometryReader { geometry in
            let total = max(1, visible + sealed)
            let width = geometry.size.width * min(1, max(0, scale))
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

// MARK: Network

/// The hosts reached and the packets the boundary dropped, with the host the selected line
/// names pointed out.
private struct AuditNetworkEvidence: View {
    @ObservedObject var store: SiloStore
    /// The computer the lens is open on. History writes a denial there.
    let computerID: String
    let ledger: SpanLedger
    let highlightHost: String?
    let palette: Palette

    private static let requestsWidth: CGFloat = 84
    private static let sentWidth: CGFloat = 60
    private static let actionWidth: CGFloat = 88
    private static let protocolWidth: CGFloat = 44
    private static let portsWidth: CGFloat = 48
    private static let kindWidth: CGFloat = 108
    private static let packetsWidth: CGFloat = 56
    private static let lastWidth: CGFloat = 64

    var body: some View {
        let dropped = ledger.droppedProbes
        let total = dropped.reduce(0) { $0 + $1.packets }

        VStack(alignment: .leading, spacing: 0) {
            AuditEvidenceLabel(text: "Hosts reached", palette: palette, trailing: SpanLedger.count(ledger.hosts.count, "host"))
            if ledger.hosts.isEmpty {
                AuditEmptyNote(text: "No hosts reached in this range.", palette: palette)
            }
            ForEach(ledger.hosts) { host in
                AuditHostRow(
                    store: store, computerID: computerID, host: host, highlighted: host.host == highlightHost, palette: palette,
                    requestsWidth: Self.requestsWidth, sentWidth: Self.sentWidth, actionWidth: Self.actionWidth
                )
            }
            if !dropped.isEmpty {
                HStack(spacing: 8) {
                    CapsLabel(text: "Dropped packets", palette: palette)
                    SiloBadge(text: total.formatted(), palette: palette, tone: .alert)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, AuditMetrics.gutter)
                .frame(height: AuditMetrics.sectionHeight, alignment: .bottom)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .accessibilityElement(children: .combine)
                ForEach(dropped) { record in
                    droppedRow(record)
                }
            }
        }
    }

    /// One address the boundary dropped every packet to, on the crimson rail of an alert.
    private func droppedRow(_ record: DroppedProbeRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(record.protocolName)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: Self.protocolWidth, alignment: .leading)
            Text(verbatim: "\(record.destination):\(record.ports)")
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(record.category)
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: Self.kindWidth, alignment: .leading)
            Text(record.packets.formatted())
                .font(.siloMono(.label, weight: .medium))
                .foregroundStyle(palette.crimsonText)
                .frame(width: Self.packetsWidth, alignment: .trailing)
            Text(record.lastTime)
                .font(.siloMono(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: Self.lastWidth, alignment: .trailing)
        }
        .lineLimit(1)
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter)
        .frame(height: AuditMetrics.rowHeight)
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette, alert: true)
                .padding(.leading, AuditMetrics.gutter)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One host on two lines: the host, the secret put in at the boundary, how much was sent, and
/// under it what the computer said ran the requests. A host can be denied from here.
private struct AuditHostRow: View {
    @ObservedObject var store: SiloStore
    let computerID: String
    let host: HostRecord
    let highlighted: Bool
    let palette: Palette
    let requestsWidth: CGFloat
    let sentWidth: CGFloat
    let actionWidth: CGFloat

    @State private var hovering = false

    var body: some View {
        let denied = store.isHostDenied(host.host)

        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(host.host)
                        .font(.siloMono(.body))
                        .foregroundStyle(denied ? palette.ink2 : palette.ink)
                        .strikethrough(denied)
                        .truncationMode(.middle)
                    if host.firstSeen {
                        SiloBadge(text: "new host", palette: palette, tone: .attention, mono: false)
                    }
                    if let secret = host.secretName {
                        SiloBadge(text: secret, palette: palette)
                            .help("Secret put in at the boundary")
                    }
                }
                .lineLimit(1)
                // What the computer said ran the requests. Unverified, so in italics.
                Text(host.processNote)
                    .font(.siloMono(.caption).italic())
                    .foregroundStyle(palette.ink2)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(host.callsText)
                .font(.silo(.label))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
                .frame(width: requestsWidth, alignment: .trailing)
                .lineLimit(1)
            Text(host.bytesText)
                .font(.siloMono(.label))
                .foregroundStyle(host.firstSeen ? palette.amberText : palette.ink)
                .lineLimit(1)
                .frame(width: sentWidth, alignment: .trailing)
            action(denied: denied)
                .frame(width: actionWidth, alignment: .trailing)
        }
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter - 8)
        .padding(.vertical, 5)
        .frame(minHeight: 40)
        .background(highlighted ? palette.activeFill : (hovering ? palette.hover : .clear))
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .fact, palette: palette, alert: host.firstSeen && highlighted)
                .padding(.leading, AuditMetrics.gutter)
        }
        .onHover { hovering = $0 }
    }

    /// Every state of the slot is laid out and one is shown, so the slot keeps its size. The
    /// buttons show on the row under the pointer and on the one pointed out.
    private func action(denied: Bool) -> some View {
        let active = hovering || highlighted

        return ZStack(alignment: .trailing) {
            Button("Deny") {
                store.denyHost(host.host, on: computerID)
            }
            .actionButton(palette, .danger, compact: true)
            .auditSlot(shown: !denied && active)

            Button("Allow") {
                store.allowHostAgain(host.host, on: computerID)
            }
            .actionButton(palette, .subtle, compact: true)
            .auditSlot(shown: denied && active)

            Text("Denied")
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .auditSlot(shown: denied && !active)
        }
    }
}

private extension View {
    /// Keeps a view's room while it is not the one shown.
    func auditSlot(shown: Bool) -> some View {
        opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .accessibilityHidden(!shown)
    }
}

// MARK: Commands

/// The commands the computer said were run, each with the exit code the shell got back, the
/// one a pipeline hid, and what the command printed.
private struct AuditCommandEvidence: View {
    let ledger: SpanLedger
    /// The lines the selection lights. Their commands are washed.
    let litIDs: Set<String>
    let palette: Palette

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AuditEvidenceLabel(text: "Commands · report (unverified)", palette: palette)
            if ledger.commandSteps.isEmpty {
                AuditEmptyNote(text: "No commands reported in this range.", palette: palette)
            }
            ForEach(ledger.commandSteps) { step in
                card(step, lit: step.reportID.map(litIDs.contains) ?? false)
            }
        }
    }

    private func card(_ step: CommandTraceStep, lit: Bool) -> some View {
        let failed = step.exitCode != 0 || step.hidesFailure

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Text(step.time)
                    .font(.siloMono(.label))
                    .foregroundStyle(palette.ink2)
                    .padding(.trailing, 2)
                if step.hidesFailure {
                    // The shell saw the pipeline come back clean. Its first program did not.
                    SiloBadge(text: "pipe exit \(step.exitCode)", palette: palette)
                    SiloBadge(text: "inner exit \(step.innerExitCode ?? 0)", palette: palette, tone: .alert, filled: true)
                } else {
                    SiloBadge(text: "exit \(step.exitCode)", palette: palette, tone: step.exitCode == 0 ? .neutral : .alert)
                }
                if let narrowed = step.narrowedTo {
                    SiloBadge(text: narrowed, palette: palette, tone: .attention, mono: false)
                        .help("Part of the suite ran")
                }
                Spacer(minLength: 8)
                if let id = step.reportID {
                    SiloBadge(text: id, palette: palette, tone: ledger.report(id)?.alert == true ? .alert : .neutral)
                }
            }
            .lineLimit(1)

            Text(step.command)
                .font(.siloMono(.body, weight: .medium).italic())
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(step.note)
                .font(.silo(.caption))
                .foregroundStyle(palette.ink2)
                .fixedSize(horizontal: false, vertical: true)

            if !step.outputPreview.isEmpty {
                output(step, failed: failed)
            }
        }
        .padding(.leading, AuditMetrics.textLeading)
        .padding(.trailing, AuditMetrics.gutter)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(lit ? palette.hover : .clear)
        .overlay(alignment: .leading) {
            EpistemicRailView(kind: .report, palette: palette, alert: step.hidesFailure)
                .padding(.leading, AuditMetrics.gutter)
                .padding(.vertical, 10)
        }
        .accessibilityElement(children: .combine)
    }

    /// What the command printed, line for line.
    private func output(_ step: CommandTraceStep, failed: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        return VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(step.outputPreview.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.siloMono(.label))
                    .foregroundStyle(failed && Self.reportsFailure(line) ? palette.crimsonText : palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(palette.plane))
        .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
        .padding(.top, 2)
    }

    /// True for a line of test output that names a failure: `FAIL …`, `× …`, `ERROR…`, or a
    /// count of failures above zero.
    private static func reportsFailure(_ line: String) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("FAIL") || text.hasPrefix("×") || text.hasPrefix("ERROR") { return true }
        let words = text.split { $0 == " " || $0 == "," }
        return zip(words, words.dropFirst()).contains { count, word in
            word == "failed" && (Int(count) ?? 0) > 0
        }
    }
}

// MARK: Memory file

/// A file that lived in memory only. Silo holds what the computer said of it, and no copy.
private struct AuditMemoryEvidence: View {
    let record: MemoryFileRecord?
    let path: String
    let palette: Palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AuditEvidenceLabel(text: "File in memory · report (unverified)", palette: palette)
            VStack(alignment: .leading, spacing: 0) {
                row("Path", path)
                if let record {
                    row("Process", record.process)
                    row("Created", record.createdTime)
                    row("Deleted", record.deletedTime)
                    row("Size", record.sizeText)
                }
            }
            .padding(.leading, AuditMetrics.textLeading)
            .padding(.trailing, AuditMetrics.gutter)
            .overlay(alignment: .leading) {
                EpistemicRailView(kind: .report, palette: palette)
                    .padding(.leading, AuditMetrics.gutter)
            }
            Text("Reported in memory only; no copy on disk.")
                .font(.silo(.label).italic())
                .foregroundStyle(palette.ink2)
                .padding(.horizontal, AuditMetrics.gutter)
                .padding(.top, 12)
        }
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name)
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.siloMono(.body).italic())
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .frame(height: AuditMetrics.rowHeight)
        .accessibilityElement(children: .combine)
    }
}
