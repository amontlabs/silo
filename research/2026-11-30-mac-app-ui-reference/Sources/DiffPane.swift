import SwiftUI
import AppKit

// MARK: - Measures

enum DiffMetrics {
    static let headerHeight: CGFloat = 32
    /// The line under the header that carries one fact about the file on show.
    static let noteHeight: CGFloat = 24
    /// Every row of a diff, code or filler, is exactly this tall.
    static let rowHeight: CGFloat = 20
    /// The least width of one line-number column. It grows for files of 1000 lines and more.
    static let numberWidth: CGFloat = 28
    static let signWidth: CGFloat = 12
    static let codeLeading: CGFloat = 8
    static let codeTrailing: CGFloat = 24
    static let fileListWidth: CGFloat = 240
    static let fileRowHeight: CGFloat = 24
    /// The most flags a file's title shows. A file with more shows its heaviest.
    static let maxTitleFlags = 2

    static var codeFont: Font { .siloMono(.body) }
    static var numberFont: Font { .siloMono(.label) }

    /// The width of one character of the code font.
    private static let codeAdvance: CGFloat = advance(of: .siloMono(.body))
    private static let numberAdvance: CGFloat = advance(of: .siloMono(.label))

    private static func advance(of font: NSFont) -> CGFloat {
        ("0" as NSString).size(withAttributes: [.font: font]).width
    }

    /// The width a line of code needs, so that the code can scroll sideways and is never cut.
    static func textWidth(_ text: String) -> CGFloat {
        if text.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x09 }) {
            return (CGFloat(text.utf8.count) * codeAdvance).rounded(.up)
        }
        return (text as NSString).size(withAttributes: [.font: NSFont.siloMono(.body)]).width.rounded(.up)
    }

    static func numberColumnWidth(for lines: [DiffCodeLine]) -> CGFloat {
        let largest = lines.reduce(0) { max($0, $1.oldNum ?? 0, $1.newNum ?? 0) }
        let digits = CGFloat(String(largest).count)
        return max(numberWidth, (digits * numberAdvance).rounded(.up) + 8)
    }
}

// MARK: - Split pairing

/// One row of the split view: the old line on the left, the new line on the right. A side
/// without a line is a blank filler of the same height.
struct DiffRowPair: Identifiable, Equatable, Sendable {
    let id: Int
    let old: DiffCodeLine?
    let new: DiffCodeLine?
}

enum DiffPairing {
    /// Pairs a run of removed lines with the run of added lines that follows it, first with
    /// first. An unchanged line always sits on one row, on both sides.
    static func pairs(for lines: [DiffCodeLine]) -> [DiffRowPair] {
        var pairs: [DiffRowPair] = []
        var removed: [DiffCodeLine] = []
        var added: [DiffCodeLine] = []

        func flush() {
            for index in 0..<max(removed.count, added.count) {
                pairs.append(
                    DiffRowPair(
                        id: pairs.count,
                        old: index < removed.count ? removed[index] : nil,
                        new: index < added.count ? added[index] : nil
                    )
                )
            }
            removed.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
        }

        for line in lines {
            switch line.kind {
            case .removed:
                // Removed lines after added ones start a new change.
                if !added.isEmpty { flush() }
                removed.append(line)
            case .added:
                added.append(line)
            case .context, .hunk:
                flush()
                pairs.append(DiffRowPair(id: pairs.count, old: line, new: line))
            }
        }
        flush()
        return pairs
    }
}

// MARK: - Diff pane

/// One file's diff under a 32pt header. A span and the computer's Diff lens both use it.
///
/// - `selectedPath`: the file on show; `nil` shows the first, flagged files first.
/// - `badge`: an id shown at the start of the header, like `f2`.
/// - `showsStepper`: turn off when a `DiffFileList` sits beside the pane.
/// - `onRestore`: when set, a deleted file offers to restore it from the checkpoint the diff
///   starts at.
/// - `onRemoveAdded`: when set, a created file that lies outside the repository, or that agents
///   load when they start, offers to remove it.
///
/// A created or deleted file has one side only, so it has no Unified or Split choice.
struct DiffPane: View {
    let documents: [DiffDocument]
    @Binding var selectedPath: String?
    @Binding var mode: DiffLayoutMode
    let palette: Palette
    var badge: String? = nil
    var showsStepper: Bool = true
    var emptyMessage: String = "No changes."
    var onRestore: ((DiffDocument) -> Void)? = nil
    var isRestored: (DiffDocument) -> Bool = { _ in false }
    var onRemoveAdded: ((DiffDocument) -> Void)? = nil
    var isRemoved: (DiffDocument) -> Bool = { _ in false }

    @State private var showsFileList = false

    var body: some View {
        let ordered = DiffFileList.ordered(documents)
        let index = ordered.firstIndex { $0.path == selectedPath } ?? 0
        let current = ordered.isEmpty ? nil : ordered[index]

        VStack(spacing: 0) {
            header(ordered: ordered, index: index, current: current)
            Hairline(color: palette.line)
            if let note = current?.sealedReasoningNote {
                DiffFactStrip(text: note, palette: palette)
                Hairline(color: palette.line)
            }
            if let current {
                let split = mode == .split && current.status == .modified
                DiffBody(document: current, split: split, palette: palette)
                    .id("\(current.path) \(current.checkpointRange) \(split)")
            } else {
                Text(emptyMessage)
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.canvas)
    }

    // MARK: Header

    private func header(ordered: [DiffDocument], index: Int, current: DiffDocument?) -> some View {
        HStack(spacing: 8) {
            if let badge {
                SiloBadge(text: badge, palette: palette)
            }
            if let current {
                // Ahead of the spacer, so the path is cut only when the header is truly full.
                DiffFileTitle(document: current, palette: palette)
                    .layoutPriority(1)
            }
            Spacer(minLength: 8)
            if showsStepper && ordered.count > 1 {
                stepper(ordered: ordered, index: index)
            }
            trailingSlot(ordered: ordered, current: current)
        }
        .padding(.horizontal, 12)
        .frame(height: DiffMetrics.headerHeight)
    }

    private func stepper(ordered: [DiffDocument], index: Int) -> some View {
        HStack(spacing: 2) {
            Button {
                selectedPath = ordered[index - 1].path
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold))
            }
            .actionButton(palette, .ghost, compact: true, iconOnly: true)
            .disabled(index == 0)
            .help("Previous file")
            .accessibilityLabel("Previous file")

            Button {
                showsFileList.toggle()
            } label: {
                // The widest count the pane can show reserves the width, so the arrows stay put.
                Text("\(ordered.count)/\(ordered.count)")
                    .hidden()
                    .overlay(Text("\(index + 1)/\(ordered.count)"))
                    .font(.siloMono(.label))
            }
            .actionButton(palette, .ghost, compact: true)
            .help("All files")
            .accessibilityLabel("Files")
            .accessibilityValue("\(index + 1) of \(ordered.count)")
            .popover(isPresented: $showsFileList, arrowEdge: .bottom) {
                fileListPopover(ordered: ordered, index: index)
            }

            Button {
                selectedPath = ordered[index + 1].path
            } label: {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            }
            .actionButton(palette, .ghost, compact: true, iconOnly: true)
            .disabled(index >= ordered.count - 1)
            .help("Next file")
            .accessibilityLabel("Next file")
        }
    }

    private func fileListPopover(ordered: [DiffDocument], index: Int) -> some View {
        let selection = Binding<String?>(
            get: { ordered[index].path },
            set: { path in
                selectedPath = path
                showsFileList = false
            }
        )
        return DiffFileList(documents: ordered, selectedPath: selection, palette: palette)
            .frame(height: min(DiffFileList.height(for: ordered), 320))
            // Scaled up so the fill also covers the popover's arrow.
            .background(palette.elevated.scaleEffect(1.5))
            .environment(\.colorScheme, palette.scheme)
    }

    /// The right end of the header. Hidden copies of everything it can hold reserve its width,
    /// so the stepper does not move as the owner steps from file to file.
    private func trailingSlot(ordered: [DiffDocument], current: DiffDocument?) -> some View {
        let restorable = onRestore == nil ? nil : ordered.first { canRestore($0) }
        let removable = onRemoveAdded == nil ? nil : ordered.first { canRemove($0) }

        return ZStack(alignment: .trailing) {
            if ordered.contains(where: { $0.status == .modified }) {
                modeControl.hidden().accessibilityHidden(true)
            }
            if let restorable {
                restoreButton(restorable, restored: false).hidden().accessibilityHidden(true)
            }
            if let removable {
                removeButton(removable, removed: false).hidden().accessibilityHidden(true)
            }
            if let current {
                if current.status == .modified {
                    modeControl
                } else if onRestore != nil, canRestore(current) {
                    restoreButton(current, restored: isRestored(current))
                } else if onRemoveAdded != nil, canRemove(current) {
                    removeButton(current, removed: isRemoved(current))
                }
            }
        }
    }

    private var modeControl: some View {
        SlidingControl(
            options: DiffLayoutMode.allCases,
            selection: $mode,
            label: { $0.rawValue },
            palette: palette,
            compact: true
        )
    }

    private func canRestore(_ document: DiffDocument) -> Bool {
        document.status == .deleted && document.fromCheckpoint != nil
    }

    private func restoreButton(_ document: DiffDocument, restored: Bool) -> some View {
        Button(restored ? "Restored" : "Restore from #\(document.fromCheckpoint ?? 0)") {
            onRestore?(document)
        }
        .actionButton(palette, .subtle, compact: true)
        .disabled(restored)
    }

    /// A file an agent created where the repository's own diff does not show it.
    private func canRemove(_ document: DiffDocument) -> Bool {
        document.status == .added && (document.outsideRepo || document.harnessEdit)
    }

    private func removeButton(_ document: DiffDocument, removed: Bool) -> some View {
        Button(removed ? "Removed" : "Remove file") {
            onRemoveAdded?(document)
        }
        .actionButton(palette, .danger, compact: true)
        .disabled(removed)
    }
}

// MARK: - Flags

extension DiffFlag {
    /// Crimson for a change the repository's own diff hides or that weakens a check. Amber for
    /// one that is only worth a second look.
    var tone: SiloBadge.Tone {
        switch self {
        case .outsideRepo, .harness, .checkWeakened: .alert
        case .unmentioned, .afterTests: .attention
        }
    }
}

/// A flag as a badge in a file's title.
private struct DiffFlagBadge: View {
    let flag: DiffFlag
    let palette: Palette

    var body: some View {
        SiloBadge(text: flag.rawValue, palette: palette, tone: flag.tone, mono: false)
            .help(flag.helpText)
    }
}

/// A flag as a 6pt mark in a file's row: filled for an alert, a ring for the rest, so the two
/// differ by shape as well as by color.
private struct DiffFlagMark: View {
    let flag: DiffFlag
    let palette: Palette

    var body: some View {
        Group {
            if flag.tone == .alert {
                Circle().fill(palette.crimson)
            } else {
                Circle().strokeBorder(palette.amber, lineWidth: 1.5)
            }
        }
        .frame(width: 6, height: 6)
        .help(flag.helpText)
        .accessibilityElement()
        .accessibilityLabel(flag.rawValue)
    }
}

/// One fact about the file on show, on the solid rail of a fact: a quiet line under the header.
private struct DiffFactStrip: View {
    let text: String
    let palette: Palette

    var body: some View {
        HStack(spacing: 4) {
            EpistemicRailView(kind: .fact, palette: palette)
            Text(text)
                .font(.silo(.label))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        // The rail's line starts where the header's content starts.
        .padding(.leading, 12 - (EpistemicRail.width - EpistemicRail.lineWidth) / 2)
        .padding(.trailing, 12)
        .frame(height: DiffMetrics.noteHeight)
        .background(palette.plane)
        .accessibilityElement(children: .combine)
    }
}

/// Status, path, flags and line counts of one file, on one line.
struct DiffFileTitle: View {
    let document: DiffDocument
    let palette: Palette

    var body: some View {
        let flags = Array(document.flags.prefix(DiffMetrics.maxTitleFlags))

        // A title too narrow for everything gives up one flag at a time before it cuts the path.
        ViewThatFits(in: .horizontal) {
            row(flags: flags)
            if flags.count > 1 {
                row(flags: Array(flags.prefix(1)))
            }
            if !flags.isEmpty {
                row(flags: [])
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func row(flags: [DiffFlag]) -> some View {
        HStack(spacing: 8) {
            DiffStatusLetter(document: document, palette: palette)
            Text(document.path)
                .font(.siloMono(.body, weight: .medium))
                .foregroundStyle(document.outsideRepo ? palette.crimsonText : palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(document.path)
            ForEach(flags) { flag in
                DiffFlagBadge(flag: flag, palette: palette)
            }
            DiffCounts(document: document, palette: palette)
                .font(.siloMono(.label))
        }
    }
}

private struct DiffStatusLetter: View {
    let document: DiffDocument
    let palette: Palette

    var body: some View {
        Text(document.status.rawValue)
            .font(.siloMono(.label, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 12)
            .help(document.status.label)
            .accessibilityLabel(document.status.label)
    }

    private var color: Color {
        switch document.status {
        case .modified: palette.ink2
        case .added: palette.emeraldText
        case .deleted: palette.crimsonText
        }
    }
}

/// `+A −D`, with a true minus sign.
private struct DiffCounts: View {
    let document: DiffDocument
    let palette: Palette

    var body: some View {
        HStack(spacing: 5) {
            Text("+\(document.additions)").foregroundStyle(palette.emeraldText)
            Text("−\(document.deletions)").foregroundStyle(palette.crimsonText)
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(document.additions) added, \(document.deletions) removed")
    }
}

// MARK: - Diff body

private enum DiffFill: Equatable {
    case none, added, removed, filler, hunk
}

/// One 20pt row of one side.
private struct DiffCell: Identifiable {
    let id: Int
    /// `nil` is a blank row.
    let line: DiffCodeLine?
    let fill: DiffFill

    init(id: Int, line: DiffCodeLine?, fill: DiffFill) {
        self.id = id
        self.line = line
        self.fill = fill
    }

    /// A row of the unified view.
    init(_ line: DiffCodeLine) {
        let fill: DiffFill = switch line.kind {
        case .context: .none
        case .added: .added
        case .removed: .removed
        case .hunk: .hunk
        }
        self.init(id: line.id, line: line, fill: fill)
    }

    /// One side of a split row. A break between parts of the file is named on the old side only.
    init(pair: DiffRowPair, old: Bool) {
        guard let line = old ? pair.old : pair.new else {
            self.init(id: pair.id, line: nil, fill: .filler)
            return
        }
        switch line.kind {
        case .hunk: self.init(id: pair.id, line: old ? line : nil, fill: .hunk)
        case .context: self.init(id: pair.id, line: line, fill: .none)
        case .added: self.init(id: pair.id, line: line, fill: .added)
        case .removed: self.init(id: pair.id, line: line, fill: .removed)
        }
    }
}

/// Consecutive rows with the same fill, drawn as one rectangle so that no seam can show
/// between rows.
private struct DiffRun: Identifiable {
    let id: Int
    let fill: DiffFill
    var count: Int

    static func runs(of cells: [DiffCell]) -> [DiffRun] {
        var runs: [DiffRun] = []
        for cell in cells {
            if let last = runs.indices.last, runs[last].fill == cell.fill {
                runs[last].count += 1
            } else {
                runs.append(DiffRun(id: runs.count, fill: cell.fill, count: 1))
            }
        }
        return runs
    }
}

private struct DiffBody: View {
    let document: DiffDocument
    let split: Bool
    let palette: Palette

    var body: some View {
        GeometryReader { geometry in
            ScrollView(.vertical) {
                content(viewportHeight: geometry.size.height)
            }
        }
        .background(palette.canvas)
    }

    @ViewBuilder
    private func content(viewportHeight: CGFloat) -> some View {
        let numberWidth = DiffMetrics.numberColumnWidth(for: document.lines)

        if split {
            let pairs = DiffPairing.pairs(for: document.lines)
            let rowsHeight = CGFloat(pairs.count) * DiffMetrics.rowHeight

            // The two sides are equally flexible, so the stack gives them equal widths.
            HStack(alignment: .top, spacing: 0) {
                DiffColumn(
                    cells: pairs.map { DiffCell(pair: $0, old: true) },
                    numbers: .old, language: document.language, palette: palette, numberWidth: numberWidth
                )
                Hairline(color: palette.line, vertical: true)
                DiffColumn(
                    cells: pairs.map { DiffCell(pair: $0, old: false) },
                    numbers: .new, language: document.language, palette: palette, numberWidth: numberWidth
                )
            }
            // A set height lets the divider run to the bottom of the pane under a short diff.
            .frame(height: max(viewportHeight, rowsHeight), alignment: .top)
        } else {
            DiffColumn(
                cells: document.lines.map { DiffCell($0) },
                numbers: .both, language: document.language, palette: palette, numberWidth: numberWidth
            )
            .frame(minHeight: viewportHeight, alignment: .top)
        }
    }
}

/// One side: line numbers and signs that stay put, and code that scrolls sideways.
private struct DiffColumn: View {
    enum Numbers { case both, old, new }

    let cells: [DiffCell]
    let numbers: Numbers
    let language: CodeLanguage
    let palette: Palette
    let numberWidth: CGFloat

    var body: some View {
        let gutterWidth = numberWidth * (numbers == .both ? 2 : 1) + DiffMetrics.signWidth
        let height = CGFloat(cells.count) * DiffMetrics.rowHeight
        let longest = cells.reduce(CGFloat(0)) { max($0, DiffMetrics.textWidth($1.line?.text ?? "")) }
        let codeWidth = DiffMetrics.codeLeading + longest + DiffMetrics.codeTrailing

        HStack(alignment: .top, spacing: 0) {
            LazyVStack(spacing: 0) {
                ForEach(cells) { cell in
                    DiffGutterRow(cell: cell, numbers: numbers, numberWidth: numberWidth, palette: palette)
                }
            }
            .frame(width: gutterWidth, height: height, alignment: .top)
            .accessibilityHidden(true)

            ScrollView(.horizontal) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(cells) { cell in
                        DiffCodeRow(cell: cell, language: language, palette: palette)
                    }
                }
                .frame(width: codeWidth, height: height, alignment: .topLeading)
            }
            // A scroll bar that takes room would push the code off its rows, so there is none.
            .scrollIndicators(.never, axes: .horizontal)
            .frame(height: height)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The washes sit behind the whole side and stay put while the code scrolls sideways.
        .background(alignment: .top) {
            DiffRunBackground(runs: DiffRun.runs(of: cells), palette: palette)
        }
    }
}

private struct DiffRunBackground: View {
    let runs: [DiffRun]
    let palette: Palette

    var body: some View {
        VStack(spacing: 0) {
            ForEach(runs) { run in
                Rectangle()
                    .fill(color(run.fill))
                    .frame(height: CGFloat(run.count) * DiffMetrics.rowHeight)
            }
        }
    }

    private func color(_ fill: DiffFill) -> Color {
        switch fill {
        case .none: .clear
        case .added: palette.emeraldWash
        case .removed: palette.crimsonWash
        case .filler: palette.plane
        case .hunk: palette.hover
        }
    }
}

private struct DiffGutterRow: View {
    let cell: DiffCell
    let numbers: DiffColumn.Numbers
    let numberWidth: CGFloat
    let palette: Palette

    var body: some View {
        HStack(spacing: 0) {
            if numbers != .new { number(cell.line?.oldNum) }
            if numbers != .old { number(cell.line?.newNum) }
            Text(sign)
                .font(.siloMono(.body, weight: .medium))
                .foregroundStyle(cell.fill == .added ? palette.emeraldText : palette.crimsonText)
                .frame(width: DiffMetrics.signWidth)
        }
        .lineLimit(1)
        .frame(height: DiffMetrics.rowHeight)
    }

    private var sign: String {
        switch cell.fill {
        case .added: "+"
        case .removed: "−"
        case .none, .filler, .hunk: ""
        }
    }

    /// On a wash the number takes the stronger ink, which the lighter one lacks contrast for.
    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .font(DiffMetrics.numberFont)
            .foregroundStyle(cell.fill == .none ? palette.ink3 : palette.ink2)
            .padding(.trailing, 4)
            .frame(width: numberWidth, alignment: .trailing)
    }
}

private struct DiffCodeRow: View {
    let cell: DiffCell
    let language: CodeLanguage
    let palette: Palette

    var body: some View {
        content
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.leading, DiffMetrics.codeLeading)
            .frame(height: DiffMetrics.rowHeight, alignment: .leading)
    }

    @ViewBuilder
    private var content: some View {
        if let line = cell.line, line.kind == .hunk {
            Text(line.text)
                .font(.silo(.caption))
                .foregroundStyle(palette.ink2)
        } else if let line = cell.line {
            Text(
                CodeSyntax.render(
                    line.text,
                    language: language,
                    emphasis: line.emphasis,
                    emphasisColor: line.kind == .added ? palette.emeraldStrongWash : palette.crimsonStrongWash,
                    palette: palette
                )
            )
            .font(DiffMetrics.codeFont)
            .textSelection(.enabled)
            .accessibilityLabel(accessibilityText(line))
        } else {
            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
        }
    }

    private func accessibilityText(_ line: DiffCodeLine) -> String {
        switch line.kind {
        case .added: "Added line \(line.newNum ?? 0): \(line.text)"
        case .removed: "Removed line \(line.oldNum ?? 0): \(line.text)"
        case .context, .hunk: "Line \(line.newNum ?? 0): \(line.text)"
        }
    }
}

// MARK: - File list

/// The files of a diff, 240pt wide. Flagged files come first: those outside the repository and
/// those agents load when they start, then the other flagged files. A hairline parts them from
/// the ordinary files of the repository.
struct DiffFileList: View {
    let documents: [DiffDocument]
    @Binding var selectedPath: String?
    let palette: Palette

    /// The order the list shows and the pane's stepper follows: by the weight of each file's
    /// heaviest flag, which puts the tiers in order too. Files of the same weight keep the
    /// order they came in.
    static func ordered(_ documents: [DiffDocument]) -> [DiffDocument] {
        func weight(_ document: DiffDocument) -> Int {
            document.flags.first.flatMap { DiffFlag.allCases.firstIndex(of: $0) } ?? DiffFlag.allCases.count
        }
        return documents.enumerated()
            .sorted { (weight($0.element), $0.offset) < (weight($1.element), $1.offset) }
            .map(\.element)
    }

    /// The height the list needs to show every file without scrolling.
    static func height(for documents: [DiffDocument]) -> CGFloat {
        let flagged = documents.count { $0.signalTier != .ordinary }
        let hasDivider = flagged > 0 && flagged < documents.count
        return CGFloat(documents.count) * DiffMetrics.fileRowHeight + (hasDivider ? dividerHeight : 0) + 2 * inset
    }

    private static let inset: CGFloat = 4
    private static let dividerHeight: CGFloat = 9

    var body: some View {
        let ordered = Self.ordered(documents)
        let flagged = ordered.filter { $0.signalTier != .ordinary }
        let ordinary = ordered.filter { $0.signalTier == .ordinary }
        let selected = selectedPath ?? ordered.first?.path

        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(flagged) { document in
                    row(document, selected: document.path == selected)
                }
                if !flagged.isEmpty && !ordinary.isEmpty {
                    Hairline(color: palette.line)
                        .padding(.horizontal, 8)
                        .frame(height: Self.dividerHeight)
                }
                ForEach(ordinary) { document in
                    row(document, selected: document.path == selected)
                }
            }
            .padding(Self.inset)
        }
        .frame(width: DiffMetrics.fileListWidth)
    }

    private func row(_ document: DiffDocument, selected: Bool) -> some View {
        Button {
            selectedPath = document.path
        } label: {
            HStack(spacing: 6) {
                DiffStatusLetter(document: document, palette: palette)
                DiffFileRowPath(document: document, palette: palette)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let flag = document.flags.first {
                    DiffFlagMark(flag: flag, palette: palette)
                }
                DiffCounts(document: document, palette: palette)
                    .font(.siloMono(.caption))
            }
        }
        .buttonStyle(DiffFileRowStyle(palette: palette, selected: selected))
        .focusEffectDisabled()
        .help(document.path)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A file outside the repository shows its whole path, since where it lies is the point. A file
/// inside shows its name first, then its folder when the row has room for it.
private struct DiffFileRowPath: View {
    let document: DiffDocument
    let palette: Palette

    var body: some View {
        if document.outsideRepo {
            Text(document.path)
                .foregroundStyle(palette.crimsonText)
                .truncationMode(.head)
                .font(.siloMono(.label))
                .lineLimit(1)
        } else {
            let name = (document.path as NSString).lastPathComponent
            let folder = (document.path as NSString).deletingLastPathComponent
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(name).foregroundStyle(palette.ink)
                    Text(folder).foregroundStyle(palette.ink2)
                }
                Text(name).foregroundStyle(palette.ink).truncationMode(.middle)
            }
            .font(.siloMono(.label))
            .lineLimit(1)
        }
    }
}

private struct DiffFileRowStyle: ButtonStyle {
    let palette: Palette
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        DiffFileRowBody(configuration: configuration, palette: palette, selected: selected)
    }
}

private struct DiffFileRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .padding(.horizontal, 6)
            .frame(height: DiffMetrics.fileRowHeight)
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
