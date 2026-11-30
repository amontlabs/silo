import SwiftUI
import AppKit

// MARK: - Grid

/// The columns of a record row, from the leading edge:
/// `16 | rail 12 | time 60 | 8 | kind 44 | 8 | event | 12 | detail ≤ 180 | 8 | size 64 | 8 | match 16 | 16`.
/// The table's rows and the header above the table both lay out from these.
enum FlightGrid {
    static let rowHeight: CGFloat = Metrics.rowHeight
    static let gutter: CGFloat = 16
    static let railWidth: CGFloat = EpistemicRail.width
    static let timeWidth: CGFloat = 60
    static let kindWidth: CGFloat = 44
    static let gap: CGFloat = 8
    /// A report shown under the fact it belongs to starts this much further in.
    static let tetherIndent: CGFloat = 12
    static let eventTrailing: CGFloat = 12
    static let detailMaxWidth: CGFloat = 180
    static let sizeWidth: CGFloat = 64
    static let matchWidth: CGFloat = 16
    /// From the top of a row down to the baseline all its text shares.
    static let baseline: CGFloat = 16
}

// MARK: - Table

/// A computer's record as an AppKit table, which stays smooth over tens of thousands of rows.
/// The table owns the selection and writes it to `store.selectedFlightRowID`.
struct AppKitFlightTable: NSViewRepresentable {
    @ObservedObject var store: SiloStore
    let palette: Palette
    /// False while another lens covers the table. It keeps its scroll position, but takes no
    /// keys and shows no hover.
    var isActive: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(palette: palette)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FlightTableView()
        table.style = .plain
        table.headerView = nil
        table.rowSizeStyle = .custom
        table.rowHeight = FlightGrid.rowHeight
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
        table.sizeLastColumnToFit()

        context.coordinator.attach(table: table, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.sync(store: store, palette: palette, isActive: isActive)
    }

    // MARK: Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var palette: Palette
        private var rows: [FlightRow] = []
        /// The store revision the table shows. An update at the same revision changes nothing.
        private var lastDrawnRevision = -1
        /// The store's reload revision when the table last replaced its rows.
        private var lastReloadRevision = -1
        /// True while the coordinator itself changes the table, so that the selection it sets
        /// is not written back to the store.
        private var isSyncing = false

        private weak var store: SiloStore?
        private weak var table: FlightTableView?
        private weak var scroll: NSScrollView?

        init(palette: Palette) {
            self.palette = palette
        }

        fileprivate func attach(table: FlightTableView, scroll: NSScrollView) {
            self.table = table
            self.scroll = scroll
            table.dataSource = self
            table.delegate = self
            table.observeScrolling(of: scroll)
            NotificationCenter.default.addObserver(
                self, selector: #selector(scrollerStyleChanged),
                name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil
            )
            applyPalette()
        }

        func sync(store: SiloStore, palette: Palette, isActive: Bool) {
            guard let table else { return }
            self.store = store
            isSyncing = true
            defer { isSyncing = false }

            if palette != self.palette {
                self.palette = palette
                applyPalette()
            }
            table.isInteractive = isActive

            if store.flightRevision != lastDrawnRevision {
                let incoming = store.filteredFlightRows
                if store.flightReloadRevision != lastReloadRevision || !insertAtTop(incoming) {
                    reload(incoming, selecting: store.selectedFlightRowID)
                }
                lastDrawnRevision = store.flightRevision
                lastReloadRevision = store.flightReloadRevision
            }
            syncSelection(from: store)
        }

        // MARK: Rows

        /// Replaces every row. The selected row stays selected when it is still among them;
        /// otherwise the table goes back to its top.
        private func reload(_ incoming: [FlightRow], selecting id: Int?) {
            guard let table else { return }
            rows = incoming
            table.clearHover()
            table.reloadData()
            if let id, let index = incoming.firstIndex(where: { $0.id == id }) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
            } else {
                table.deselectAll(nil)
                table.scroll(.zero)
            }
            table.refreshHover()
        }

        /// Adds the rows the stream put on top. A table scrolled away from its top keeps the
        /// rows it shows where they are; a table at its top shows the new rows.
        /// Returns false when `incoming` is not the rows on show with new ones above them.
        private func insertAtTop(_ incoming: [FlightRow]) -> Bool {
            guard let table, let scroll else { return false }
            let delta = incoming.count - rows.count
            guard delta > 0, rows.isEmpty || incoming[delta].id == rows[0].id else { return false }

            let clip = scroll.contentView
            let offset = clip.bounds.origin.y
            rows = incoming
            table.clearHover()
            table.insertRows(at: IndexSet(integersIn: 0..<delta), withAnimation: [])

            // The row that was first now has a row above it: its time may repeat that row's,
            // and it may hang under it.
            if rows.count > delta, !showsTime(at: delta) || isTethered(at: delta) {
                table.reloadData(forRowIndexes: IndexSet(integer: delta), columnIndexes: IndexSet(integer: 0))
            }
            if offset > 0 {
                table.scroll(NSPoint(x: clip.bounds.origin.x, y: offset + CGFloat(delta) * FlightGrid.rowHeight))
            }
            table.refreshHover()
            return true
        }

        /// A time is shown once: rows below that share it leave theirs blank.
        private func showsTime(at row: Int) -> Bool {
            row == 0 || rows[row - 1].time != rows[row].time
        }

        /// A report hangs under its fact only when that fact is the row right above it.
        private func isTethered(at row: Int) -> Bool {
            guard row > 0, let fact = rows[row].tetheredToID else { return false }
            return rows[row - 1].id == fact
        }

        private func configure(_ cell: FlightCellView, at row: Int) {
            cell.configure(rows[row], showsTime: showsTime(at: row), tethered: isTethered(at: row), palette: palette)
        }

        private func applyPalette() {
            guard let table, let scroll else { return }
            scroll.backgroundColor = palette.nsCanvas
            // The scroller is drawn by the system, so it follows the appearance, not the palette.
            scroll.appearance = NSAppearance(named: palette.isDark ? .darkAqua : .aqua)
            scroll.scrollerStyle = .overlay
            table.backgroundColor = palette.nsCanvas
            table.enumerateAvailableRowViews { rowView, row in
                (rowView as? FlightRowView)?.palette = palette
                if rows.indices.contains(row), let cell = rowView.view(atColumn: 0) as? FlightCellView {
                    configure(cell, at: row)
                }
            }
        }

        /// A scroller that takes room would move the columns off the header above the table.
        @objc private func scrollerStyleChanged() {
            scroll?.scrollerStyle = .overlay
        }

        // MARK: Selection

        private var selectedID: Int? {
            guard let table, rows.indices.contains(table.selectedRow) else { return nil }
            return rows[table.selectedRow].id
        }

        /// Follows a selection made outside the table, like Esc clearing it.
        private func syncSelection(from store: SiloStore) {
            guard let table else { return }
            let wanted = store.selectedFlightRowID
            guard wanted != selectedID else { return }
            if let wanted {
                if let index = rows.firstIndex(where: { $0.id == wanted }) {
                    table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                    table.scrollRowToVisible(index)
                } else {
                    // The filter took the selected row away. The table has nothing selected, so
                    // neither does the store. Written after this view update, not during it.
                    Task { @MainActor [weak self] in self?.writeSelection() }
                }
            } else {
                table.deselectAll(nil)
            }
        }

        private func writeSelection() {
            guard let store else { return }
            let id = selectedID
            if store.selectedFlightRowID != id {
                store.selectedFlightRowID = id
            }
        }

        // MARK: NSTableViewDataSource and NSTableViewDelegate

        func numberOfRows(in tableView: NSTableView) -> Int {
            rows.count
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let reused = tableView.makeView(withIdentifier: FlightCellView.reuseIdentifier, owner: nil) as? FlightCellView
            let cell = reused ?? FlightCellView()
            configure(cell, at: row)
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let reused = tableView.makeView(withIdentifier: FlightRowView.reuseIdentifier, owner: nil) as? FlightRowView
            let rowView = reused ?? FlightRowView()
            rowView.palette = palette
            rowView.isHovered = (tableView as? FlightTableView)?.hoveredRow == row
            return rowView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isSyncing else { return }
            writeSelection()
        }
    }
}

// MARK: - Table view

/// The table of the record. It adds what an AppKit table lacks: a hovered row, and Esc to
/// clear the selection.
private final class FlightTableView: NSTableView {
    private static let escapeKeyCode: UInt16 = 53

    /// False while the table is covered by another lens.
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

    /// The row under the pointer, or -1.
    private(set) var hoveredRow = -1
    private var hoverArea: NSTrackingArea?
    private var isLiveScrolling = false

    override var acceptsFirstResponder: Bool { isInteractive }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == Self.escapeKeyCode, selectedRow >= 0 {
            deselectAll(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    // MARK: Hover

    /// One tracking area for the whole table, which follows its visible part.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self, userInfo: nil
        )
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

    /// Redraws the row that lost the pointer and the row that got it, and no other.
    private func setHoveredRow(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        for (index, hovered) in [(previous, false), (row, true)] where index >= 0 && index < numberOfRows {
            (rowView(atRow: index, makeIfNecessary: false) as? FlightRowView)?.isHovered = hovered
        }
    }

    // MARK: Scrolling and window state

    func observeScrolling(of scroll: NSScrollView) {
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(liveScrollStarted),
            name: NSScrollView.willStartLiveScrollNotification, object: scroll
        )
        center.addObserver(
            self, selector: #selector(liveScrollEnded),
            name: NSScrollView.didEndLiveScrollNotification, object: scroll
        )
        scroll.contentView.postsBoundsChangedNotifications = true
        center.addObserver(
            self, selector: #selector(boundsChanged),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView
        )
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

    @objc private func boundsChanged() {
        if !isLiveScrolling { refreshHover() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(
            self, selector: #selector(windowKeyStateChanged),
            name: NSWindow.didBecomeKeyNotification, object: window
        )
        center.addObserver(
            self, selector: #selector(windowKeyStateChanged),
            name: NSWindow.didResignKeyNotification, object: window
        )
    }

    /// The selected row is dimmer in a window that is not key.
    @objc private func windowKeyStateChanged() {
        guard selectedRow >= 0 else { return }
        rowView(atRow: selectedRow, makeIfNecessary: false)?.needsDisplay = true
    }
}

// MARK: - Row view

/// Draws the hover and selection fills across the whole width of the row.
private final class FlightRowView: NSTableRowView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FlightRow")

    var palette = Palette(scheme: .dark) {
        didSet {
            if palette != oldValue { needsDisplay = true }
        }
    }

    var isHovered = false {
        didSet {
            if isHovered != oldValue { needsDisplay = true }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    override var isSelected: Bool {
        didSet {
            if isSelected != oldValue { needsDisplay = true }
        }
    }

    override var isOpaque: Bool { false }

    /// The palette sets every text color itself, so the cells never take the system's colors
    /// for text on a selection.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected else { return }
        palette.nsHover.setFill()
        bounds.fill(using: .sourceOver)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let isKey = window?.isKeyWindow ?? false
        (isKey ? palette.nsActiveFill : palette.nsInactiveActiveFill).setFill()
        bounds.fill(using: .sourceOver)
    }

    override func drawSeparator(in dirtyRect: NSRect) {}
}

// MARK: - Cell

@MainActor
private enum FlightFont {
    static let time = NSFont.siloMono(.label)
    static let kind = NSFont.silo(.caption, weight: .medium)
    static let fact = NSFont.siloMono(.body)
    /// A report is set in italics: Silo was told it and did not see it.
    static let report = NSFontManager.shared.convert(NSFont.siloMono(.body), toHaveTrait: .italicFontMask)
    static let gap = NSFont.silo(.label)
    static let detail = NSFont.silo(.label)
    static let size = NSFont.siloMono(.label)
}

/// One row of the record, laid out on `FlightGrid`. Every text sits on one baseline.
private final class FlightCellView: NSView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FlightCell")

    private let rail = FlightRailView()
    private let elbow = FlightElbowView()
    private let timeField = FlightCellView.makeLabel(FlightFont.time)
    private let kindField = FlightCellView.makeLabel(FlightFont.kind)
    private let eventField = FlightCellView.makeLabel(FlightFont.fact)
    private let detailField = FlightCellView.makeLabel(FlightFont.detail, alignment: .right)
    private let sizeField = FlightCellView.makeLabel(FlightFont.size, alignment: .right)
    private let matchMark = FlightMatchView()
    private var eventLeading = NSLayoutConstraint()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier
        for view in [rail, elbow, timeField, kindField, eventField, detailField, sizeField, matchMark] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // The event gives way first, then the detail. Nothing else is ever cut.
        eventField.setContentHuggingPriority(.init(1), for: .horizontal)
        eventField.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        detailField.setContentHuggingPriority(.required, for: .horizontal)
        detailField.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        activateConstraints()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        return nil
    }

    private static func makeLabel(_ font: NSFont, alignment: NSTextAlignment = .left) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.font = font
        field.alignment = alignment
        field.lineBreakMode = .byTruncatingTail
        field.maximumNumberOfLines = 1
        field.cell?.usesSingleLineMode = true
        field.allowsDefaultTighteningForTruncation = false
        return field
    }

    /// A label's anchors are the edges of its text, not of its frame, so each label sits
    /// exactly on its column of the grid.
    private func activateConstraints() {
        let grid = FlightGrid.self

        eventLeading = eventField.leadingAnchor.constraint(equalTo: kindField.trailingAnchor, constant: grid.gap)

        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: grid.gutter),
            rail.widthAnchor.constraint(equalToConstant: grid.railWidth),
            rail.topAnchor.constraint(equalTo: topAnchor),
            rail.bottomAnchor.constraint(equalTo: bottomAnchor),

            timeField.leadingAnchor.constraint(equalTo: rail.trailingAnchor),
            timeField.widthAnchor.constraint(equalToConstant: grid.timeWidth),

            kindField.leadingAnchor.constraint(equalTo: timeField.trailingAnchor, constant: grid.gap),
            kindField.widthAnchor.constraint(equalToConstant: grid.kindWidth),

            elbow.leadingAnchor.constraint(equalTo: kindField.trailingAnchor, constant: grid.gap),
            elbow.widthAnchor.constraint(equalToConstant: grid.tetherIndent),
            elbow.topAnchor.constraint(equalTo: topAnchor),
            elbow.bottomAnchor.constraint(equalTo: bottomAnchor),

            eventLeading,
            eventField.trailingAnchor.constraint(equalTo: detailField.leadingAnchor, constant: -grid.eventTrailing),

            detailField.widthAnchor.constraint(lessThanOrEqualToConstant: grid.detailMaxWidth),
            detailField.trailingAnchor.constraint(equalTo: sizeField.leadingAnchor, constant: -grid.gap),

            sizeField.widthAnchor.constraint(equalToConstant: grid.sizeWidth),
            sizeField.trailingAnchor.constraint(equalTo: matchMark.leadingAnchor, constant: -grid.gap),

            matchMark.widthAnchor.constraint(equalToConstant: grid.matchWidth),
            matchMark.heightAnchor.constraint(equalToConstant: grid.matchWidth),
            matchMark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -grid.gutter),
            matchMark.centerYAnchor.constraint(equalTo: centerYAnchor),

            eventField.firstBaselineAnchor.constraint(equalTo: topAnchor, constant: grid.baseline),
            timeField.firstBaselineAnchor.constraint(equalTo: eventField.firstBaselineAnchor),
            kindField.firstBaselineAnchor.constraint(equalTo: eventField.firstBaselineAnchor),
            detailField.firstBaselineAnchor.constraint(equalTo: eventField.firstBaselineAnchor),
            sizeField.firstBaselineAnchor.constraint(equalTo: eventField.firstBaselineAnchor)
        ])
    }

    /// - Parameters:
    ///   - showsTime: False when the row above has the same time.
    ///   - tethered: True for a report that sits right under the fact it belongs to.
    func configure(_ row: FlightRow, showsTime: Bool, tethered: Bool, palette: Palette) {
        // An alert colors the rail and the detail that names the reason, and nothing else.
        rail.set(kind: row.kind, color: palette.nsRailColor(row.kind, alert: row.alert))
        elbow.set(visible: tethered, color: palette.nsReportRail)

        timeField.stringValue = showsTime ? row.time : ""
        timeField.textColor = palette.nsInk2
        kindField.stringValue = row.tag
        kindField.textColor = palette.nsInk2

        eventField.stringValue = row.event
        switch row.kind {
        case .fact:
            eventField.font = FlightFont.fact
            eventField.textColor = palette.nsInk
        case .report:
            eventField.font = FlightFont.report
            eventField.textColor = palette.nsInk2
        case .gap:
            eventField.font = FlightFont.gap
            eventField.textColor = palette.nsInk
        case .opinion:
            // The record holds no opinion. One that reached it would still read as one.
            eventField.font = FlightFont.gap
            eventField.textColor = palette.nsOpinionText
        }
        // A command is cut at its end. A path is cut in the middle, which keeps the file name.
        eventField.lineBreakMode = row.isCommand ? .byTruncatingTail : .byTruncatingMiddle
        eventLeading.constant = FlightGrid.gap + (tethered ? FlightGrid.tetherIndent : 0)

        detailField.stringValue = row.detail
        detailField.textColor = row.alert ? palette.nsCrimsonText : palette.nsInk2
        sizeField.stringValue = row.size
        sizeField.textColor = palette.nsInk2
        matchMark.set(row.match, palette: palette)
    }
}

/// The epistemic rail of one row, from the same geometry and colors as `EpistemicRailView`.
private final class FlightRailView: NSView {
    private var kind: EpistemicKind?
    private var color: NSColor = .clear

    func set(kind: EpistemicKind, color: NSColor) {
        guard kind != self.kind || color != self.color else { return }
        if kind != self.kind {
            toolTip = kind.helpText
            setAccessibilityLabel(kind.helpText)
        }
        self.kind = kind
        self.color = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let kind else { return }
        color.setFill()
        switch kind {
        case .fact, .gap:
            NSBezierPath(rect: EpistemicRail.lineRect(height: bounds.height)).fill()
        case .report:
            // Square dots, like the SwiftUI rail.
            for rect in EpistemicRail.dotRects(height: bounds.height) {
                NSBezierPath(rect: rect).fill()
            }
        case .opinion:
            // The opinion's color is opaque, so its faint stem is the same color at the stem's
            // opacity. The diamond sits in the middle of the rail and is symmetric top to
            // bottom, so it needs no flipped view.
            color.withAlphaComponent(EpistemicRail.stemOpacity).setFill()
            for rect in EpistemicRail.stemRects(height: bounds.height) {
                NSBezierPath(rect: rect).fill()
            }
            let diamond = NSBezierPath(cgPath: EpistemicRail.diamondPath(height: bounds.height))
            diamond.lineWidth = EpistemicRail.diamondStroke
            diamond.lineJoinStyle = .miter
            color.setStroke()
            diamond.stroke()
        }
    }
}

/// The 1pt line that hangs a report under the fact above it: down from the top of the row,
/// then across to the report's text.
private final class FlightElbowView: NSView {
    private var color: NSColor = .clear

    override var isFlipped: Bool { true }

    func set(visible: Bool, color: NSColor) {
        isHidden = !visible
        guard color != self.color else { return }
        self.color = color
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // On half points, so that the 1pt stroke fills whole pixels.
        let x: CGFloat = 4.5
        let y = (bounds.height / 2).rounded(.down) + 0.5
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: 0))
        path.appendArc(from: NSPoint(x: x, y: y), to: NSPoint(x: bounds.width - 2, y: y), radius: 3)
        path.line(to: NSPoint(x: bounds.width - 2, y: y))
        path.lineWidth = 1
        color.setStroke()
        path.stroke()
    }
}

/// What Silo makes of a report: a check when the facts agree with it, a diamond when they do
/// not. The same symbols as in the rest of the app.
private final class FlightMatchView: NSImageView {
    private static let matchedImage = symbol("checkmark", size: 8, description: "Matches a fact")
    private static let mismatchImage = symbol("diamond", size: 9, description: "Disagrees with the record")

    private var match: FlightRow.Match?

    private static func symbol(_ name: String, size: CGFloat, description: String) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .semibold))
    }

    func set(_ match: FlightRow.Match, palette: Palette) {
        contentTintColor = match == .mismatch ? palette.nsCrimson : palette.nsInk2
        guard match != self.match else { return }
        self.match = match
        imageScaling = .scaleNone
        switch match {
        case .none:
            image = nil
            toolTip = nil
        case .matched:
            image = Self.matchedImage
            toolTip = "Matches a fact"
        case .mismatch:
            image = Self.mismatchImage
            toolTip = "Disagrees with the record"
        }
    }
}
