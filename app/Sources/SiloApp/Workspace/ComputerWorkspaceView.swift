import AppKit
import SiloAppCore
import SiloClient
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Measures

enum WorkspaceMetrics {
    static let barHeight: CGFloat = 36
    /// The strip that names the receipt the computer is open on.
    static let stripHeight: CGFloat = 28
    static let gutter: CGFloat = 16
    /// The bar under the workspace bar that holds a lens's own controls.
    static let subBarHeight: CGFloat = 36
    static let inspectorHeight: CGFloat = 220
    static let popoverWidth: CGFloat = 280
    /// How often the live record is read again while the workspace is open. Lines written from
    /// outside the engine (model calls, files, hosts) come with no event, so only a read finds
    /// them.
    static let recordRefresh: Duration = .seconds(2)
}

// MARK: - Workspace

/// One computer: a 36pt bar with the lenses, the checkpoints and the computer's controls, then
/// the lens on show. Every lens shows the stretch of time the computer is open on: live, or a
/// receipt, which a strip under the bar names.
struct ComputerWorkspaceView: View {
    let store: SiloStore
    let computerId: UInt64
    let onOpenSecrets: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            if let computer = store.projection?.computer(computerId) {
                let scope = store.scope(of: computerId)
                VStack(spacing: 0) {
                    WorkspaceBar(store: store, computer: computer, scope: scope, onOpenSecrets: onOpenSecrets)
                    Hairline(color: palette.lineStrong)
                    if case .receipt(let span) = scope {
                        ReceiptStrip(store: store, computer: computer, span: span)
                    }
                    WorkspaceLenses(store: store, computerId: computerId, scope: scope, lens: store.lens(of: computerId))
                }
                // Each computer gets its own filters, selection and pickers.
                .id(computerId)
                .task(id: RecordFollow(computer: computerId, isLive: scope.isLive)) {
                    await followRecord(live: scope.isLive)
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    Text(store.projection == nil ? "Reading Silo's state." : "This computer no longer exists.")
                        .font(.silo(.body))
                        .foregroundStyle(palette.ink2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.canvas)
        .task(id: computerId) {
            async let checkpoints = store.loadCheckpoints(computer: computerId)
            async let hosts = store.loadHosts(computer: computerId)
            _ = await (checkpoints, hosts)
        }
    }

    private struct RecordFollow: Hashable {
        let computer: UInt64
        let isLive: Bool
    }

    /// Reads the lines written since the last read: once for a receipt, which covers a span that
    /// is over, and every few seconds while the computer is shown live.
    private func followRecord(live: Bool) async {
        repeat {
            await store.loadRecords(computer: computerId)
            guard live else { return }
            try? await Task.sleep(for: WorkspaceMetrics.recordRefresh)
        } while !Task.isCancelled
    }
}

/// The lens on show. The record stays in the window under the other lenses, so that coming back
/// to it finds the table where it was left.
private struct WorkspaceLenses: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope
    let lens: ComputerLens

    var body: some View {
        ZStack {
            FlightRecorderView(store: store, computerId: computerId, scope: scope, isActive: lens == .record)
                .opacity(lens == .record ? 1 : 0)
                .allowsHitTesting(lens == .record)
                .disabled(lens != .record)
                .accessibilityHidden(lens != .record)
            switch lens {
            case .record:
                EmptyView()
            case .diff:
                DiffPaneView(store: store, computerId: computerId, scope: scope)
            case .network:
                NetworkLensView(store: store, computerId: computerId, scope: scope)
            case .traffic:
                TrafficLensView(store: store, computerId: computerId, scope: scope)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Bar

private struct LensOption: Hashable, Identifiable {
    let lens: ComputerLens
    var id: String { lens.rawValue }
}

private struct WorkspaceBar: View {
    let store: SiloStore
    let computer: ComputerRow
    let scope: ComputerScope
    let onOpenSecrets: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            SlidingControl(
                options: ComputerLens.allCases.map(LensOption.init(lens:)),
                selection: Binding(
                    get: { LensOption(lens: store.lens(of: computer.id)) },
                    set: { store.selectLens($0.lens, computer: computer.id) }),
                title: { $0.lens.title },
                compact: true
            )
            .layoutPriority(2)
            .accessibilityLabel("Lens")

            CheckpointSpineView(store: store, computer: computer, scope: scope)
                .frame(minWidth: 120, maxWidth: .infinity)

            HStack(spacing: 4) {
                WorkspaceBusyPill(store: store, computer: computer)
                NetworkModeMenu(store: store, computer: computer)
                SshButton(store: store, computer: computer)
                ComputerActionsButton(store: store, computer: computer, onOpenSecrets: onOpenSecrets)
            }
            .fixedSize()
            .layoutPriority(2)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.barHeight)
        .background(palette.plane)
    }
}

/// Says that an operation or an action of this computer is under way. It goes when the engine's
/// state shows the end, never before.
private struct WorkspaceBusyPill: View {
    let store: SiloStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let title {
            let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
            HStack(spacing: 5) {
                BusySpinner(size: 9, color: palette.ink2)
                Text(title)
                    .font(.silo(.caption, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
        }
    }

    private var title: String? {
        if let op = computer.op {
            return store.projection?.operation(op)?.kind.workspaceBusyTitle ?? "Working"
        }
        if let pending = store.pendingActions.last(where: { $0.summary.computer == computer.id }) {
            return pending.isUnknown ? "Checking" : pending.summary.kind.workspaceBusyTitle
        }
        return nil
    }
}

// MARK: Network mode

/// The computer's network mode, and a menu to change it. The badge shows the engine's mode; a
/// change shows only once the engine made it.
private struct NetworkModeMenu: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var isOpen = false
    @State private var sending = false
    @Environment(\.palette) private var palette

    private var isBusy: Bool {
        sending || WorkspaceActions.isPending(store, .setMode, computer: computer.id)
    }

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 4) {
                NetworkModeBadge(mode: computer.networkMode, compact: true)
                if isBusy {
                    BusySpinner(size: 9, color: palette.ink2)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.ink2)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: true))
        .focusEffectDisabled()
        .help(computer.networkMode.summary)
        .accessibilityLabel("Network mode")
        .accessibilityValue(computer.networkMode.title)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            WorkspacePopover(width: 248) {
                SectionHeader("Network")
                ForEach(NetworkMode.allCases, id: \.self) { mode in
                    Button {
                        isOpen = false
                        guard mode != computer.networkMode else { return }
                        sending = true
                        Task {
                            _ = await WorkspaceActions.send(.setNetworkMode(computer: computer.id, mode: mode), store: store)
                            sending = false
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: mode.symbol)
                                .frame(width: 14)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(mode.title)
                                Text(mode.summary)
                                    .font(.silo(.caption))
                                    .foregroundStyle(palette.ink2)
                            }
                            Spacer(minLength: 8)
                            if mode == computer.networkMode {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                    .buttonStyle(WorkspaceMenuRowStyle(height: 38))
                    .accessibilityAddTraits(mode == computer.networkMode ? .isSelected : [])
                    .disabled(isBusy)
                }
            }
        }
    }
}

// MARK: SSH

private struct SshButton: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var isOpen = false

    var body: some View {
        IconButton(symbol: "terminal", title: "SSH", compact: true, isOn: isOpen) {
            isOpen.toggle()
        }
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            SshPopover(store: store, computer: computer)
        }
    }
}

private struct SshPopover: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var copied = false
    @Environment(\.palette) private var palette

    var body: some View {
        let state = store.sshInfoByComputer[computer.id]
        WorkspacePopover(width: 320) {
            SectionHeader("SSH into \(computer.name)")
            if let info = state?.value {
                HStack(spacing: 6) {
                    Text(info.sshCommand)
                        .font(.siloMono(.body))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 4)
                    ActionButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc", role: .secondary, size: .compact) {
                        WorkspacePasteboard.copy(info.sshCommand)
                        copied = true
                    }
                }
                .padding(.horizontal, 6)
                WorkspaceFactGrid(rows: [
                    ("Alias", info.sshAlias),
                    ("User", info.user),
                    ("SSH config", info.configInstalled ? "Installed" : "Not installed"),
                ])
                .padding(.horizontal, 6)
            } else if let reason = state?.unsupportedReason {
                WorkspaceNotice(symbol: "info.circle", text: reason)
            } else if let error = state?.error {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
            } else {
                WorkspaceLoadingLine(text: "Reading SSH details")
            }
        }
        .task { await store.loadSshInfo(computer: computer.id) }
    }
}

// MARK: Computer actions

private struct ComputerActionsButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let onOpenSecrets: () -> Void

    @State private var isOpen = false
    @State private var showsFork = false
    @State private var showsDrop = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 6) {
                ComputerStatusMark(state: computer.state)
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, isOn: isOpen))
        .focusEffectDisabled()
        .help("\(computer.state.title). Computer actions")
        .accessibilityLabel("Computer actions")
        .accessibilityValue(computer.state.title)
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            WorkspacePopover(width: 232) {
                SectionHeader(computer.name)
                lifecycleRow("Start", symbol: "play.fill", enabled: computer.state == .stopped, action: .start(computer: computer.id))
                lifecycleRow("Stop", symbol: "stop.fill", enabled: [.running, .paused].contains(computer.state), action: .stop(computer: computer.id))
                lifecycleRow("Pause", symbol: "pause.fill", enabled: computer.state == .running, action: .pause(computer: computer.id))
                lifecycleRow("Resume", symbol: "playpause.fill", enabled: computer.state == .paused, action: .resume(computer: computer.id))
                WorkspaceMenuDivider()
                menuRow("Fork from checkpoint…", symbol: "arrow.triangle.branch") {
                    isOpen = false
                    showsFork = true
                }
                menuRow("Secrets…", symbol: "key") {
                    isOpen = false
                    onOpenSecrets()
                }
                WorkspaceMenuDivider()
                menuRow("Drop computer…", symbol: "trash", destructive: true) {
                    isOpen = false
                    showsDrop = true
                }
            }
        }
        .sheet(isPresented: $showsFork) {
            ForkSheet(store: store, computer: computer, initialCheckpoint: computer.lastCheckpoint) { showsFork = false }
        }
        .sheet(isPresented: $showsDrop) {
            DropSheet(store: store, computer: computer) { showsDrop = false }
        }
    }

    private func lifecycleRow(_ title: String, symbol: String, enabled: Bool, action: UserAction) -> some View {
        let busy = WorkspaceActions.isPending(store, action.summary.kind, computer: computer.id)
        return Button {
            isOpen = false
            Task { _ = await WorkspaceActions.send(action, store: store) }
        } label: {
            WorkspaceMenuRowLabel(title: title, symbol: symbol, busy: busy)
        }
        .buttonStyle(WorkspaceMenuRowStyle())
        .disabled(!enabled || busy || computer.op != nil)
    }

    private func menuRow(_ title: String, symbol: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            WorkspaceMenuRowLabel(title: title, symbol: symbol, busy: false)
                .foregroundStyle(destructive ? palette.crimsonText : palette.ink)
        }
        .buttonStyle(WorkspaceMenuRowStyle())
    }
}

/// Asks which checkpoint a new computer starts from, and its name.
private struct ForkSheet: View {
    let store: SiloStore
    let computer: ComputerRow
    let initialCheckpoint: UInt64?
    let dismiss: () -> Void

    @State private var checkpoint: UInt64?
    @State private var name = ""
    @State private var sending = false
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let checkpoints = WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id).reversed()
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Fork \(computer.name)")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
            SectionHeader("From checkpoint")
            if checkpoints.isEmpty {
                WorkspaceNotice(symbol: "info.circle", text: "\(computer.name) has no checkpoint yet.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(checkpoints), id: \.id) { row in
                            Button {
                                checkpoint = row.id
                            } label: {
                                WorkspaceCheckpointLine(row: row, selected: checkpoint == row.id)
                            }
                            .buttonStyle(WorkspaceMenuRowStyle())
                            .accessibilityAddTraits(checkpoint == row.id ? .isSelected : [])
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
            SectionHeader("New computer")
            SiloTextField(placeholder: "Name", text: $name, focusOnAppear: true, onSubmit: fork)
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                ActionButton(title: "Fork", role: .primary, isBusy: sending, action: fork)
                    .disabled(checkpoint == nil || trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(palette.elevated)
        .onAppear { checkpoint = initialCheckpoint ?? checkpoints.first?.id }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func fork() {
        guard let checkpoint, !trimmedName.isEmpty, !sending else { return }
        sending = true
        refusal = nil
        Task {
            let answer = await WorkspaceActions.send(.fork(computer: computer.id, checkpoint: checkpoint, name: trimmedName), store: store)
            sending = false
            if let answer { refusal = answer } else { dismiss() }
        }
    }
}

/// Asks before a computer is dropped, and shows the engine's refusal when it says no.
private struct DropSheet: View {
    let store: SiloStore
    let computer: ComputerRow
    let dismiss: () -> Void

    @State private var sending = false
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Drop \(computer.name)? This cannot be undone.")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                ActionButton(title: "Drop", role: .destructive, isBusy: sending) {
                    sending = true
                    refusal = nil
                    Task {
                        let answer = await WorkspaceActions.send(.drop(computer: computer.id), store: store)
                        sending = false
                        if let answer { refusal = answer } else { dismiss() }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(palette.elevated)
    }
}

// MARK: - Receipt strip

/// Shown while the computer is open on a receipt: which receipt the lenses hold, what Silo saw in
/// it, what can be done with the checkpoint it ends at, and the way back to live.
///
/// No summary by the agent is shown here: the owner dropped `agent-summary-beside-receipt`.
private struct ReceiptStrip: View {
    let store: SiloStore
    let computer: ComputerRow
    let span: ReceiptSpan

    @State private var showsFacts = false
    @State private var showsFork = false
    @State private var showsRestore = false
    @State private var showsExport = false
    @State private var copying = false
    @State private var copied = false
    @Environment(\.palette) private var palette

    private var key: ReceiptKey { WorkspaceScoping.receiptKey(computer: computer.id, span: span) }

    var body: some View {
        let state = store.receiptDetailCache[key]
        let presentation = state?.value.map(ReceiptPresentation.init(detail:))
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                StatusBadge(text: "RECEIPT", tone: .attention)
                Text(span.spanText)
                    .font(.siloMono(.small, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .fixedSize()
                    .accessibilityLabel("Receipt \(span.spanText)")
                status(state: state, presentation: presentation)
                    .layoutPriority(-1)
                Spacer(minLength: 8)
                actions
                    .fixedSize()
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            .frame(height: WorkspaceMetrics.stripHeight)
            .background(palette.plane.overlay(palette.amberWash))
            .overlay(alignment: .leading) {
                Rectangle().fill(palette.amber).frame(width: 2)
            }
            .overlay(alignment: .bottom) { Hairline() }

            if showsFacts, let presentation {
                ReceiptFactsPanel(presentation: presentation)
                Hairline()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Receipt")
        .task(id: key) { await store.loadReceipt(key) }
        .onChange(of: span) {
            showsRestore = false
            showsFork = false
        }
    }

    @ViewBuilder
    private func status(state: LoadState<ReceiptDetail>?, presentation: ReceiptPresentation?) -> some View {
        if let presentation {
            HStack(spacing: 8) {
                Text(presentation.summary.title)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button {
                    showsFacts.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(Self.countText(presentation))
                            .monospacedDigit()
                        Image(systemName: showsFacts ? "chevron.up" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, isOn: showsFacts))
                .focusEffectDisabled()
                .help("What Silo saw in this receipt")
                .fixedSize()
            }
        } else if let reason = state?.unsupportedReason {
            Text(reason)
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .help(reason)
        } else if let error = state?.error {
            Text(error.userMessage)
                .font(.silo(.small))
                .foregroundStyle(palette.crimsonText)
                .lineLimit(1)
                .help(error.userMessage)
        } else {
            HStack(spacing: 5) {
                BusySpinner(size: 9, color: palette.ink2)
                Text("Reading receipt")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
            }
        }
    }

    private static func countText(_ p: ReceiptPresentation) -> String {
        let gaps = p.verifiedFacts.filter { $0.kind == .gap }.count
        let facts = p.verifiedFacts.count - gaps
        let factText = facts == 1 ? "1 fact" : "\(facts) facts"
        guard gaps > 0 else { return factText }
        return factText + (gaps == 1 ? " · 1 gap" : " · \(gaps) gaps")
    }

    /// Fork and Restore act on the checkpoint the receipt ends at, so each names it.
    private var actions: some View {
        HStack(spacing: 2) {
            ActionButton(title: "Fork #\(span.to)", role: .ghost, size: .compact) { showsFork.toggle() }
                .help("New computer from checkpoint #\(span.to)")
                .popover(isPresented: $showsFork, arrowEdge: .bottom) {
                    ReceiptForkPopover(store: store, computer: computer, checkpoint: span.to) { showsFork = false }
                }
            ActionButton(
                title: "Restore #\(span.to)", role: .ghost, size: .compact,
                isBusy: WorkspaceActions.isPending(store, .restoreCheckpoint, computer: computer.id)
            ) { showsRestore.toggle() }
                .help("Restore \(computer.name) to checkpoint #\(span.to)")
                .popover(isPresented: $showsRestore, arrowEdge: .bottom) {
                    RestorePopover(store: store, computer: computer, checkpoint: span.to) { showsRestore = false }
                }
            ActionButton(title: copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : nil, role: .ghost, size: .compact, isBusy: copying) {
                copy(.markdown)
            }
            .help("Copy as Markdown")
            Button {
                showsExport.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("Export")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, isOn: showsExport))
            .focusEffectDisabled()
            .help(span.from == nil ? "Copy or save this receipt" : "Protocol v1 exports the receipt ending at #\(span.to)")
            .popover(isPresented: $showsExport, arrowEdge: .bottom) {
                exportMenu
            }
            ActionButton(title: "Return to Live", role: .primary, size: .compact) {
                store.returnToLive(computer: computer.id)
            }
            .padding(.leading, 4)
        }
    }

    private var exportMenu: some View {
        WorkspacePopover(width: 232) {
            // The engine exports a receipt by the checkpoint that ends it: for `#A → #B` that is
            // the receipt ending at `#B`, and the header says so.
            SectionHeader("Receipt ending at #\(span.to)", color: span.from == nil ? nil : palette.amberText)
            Button("Copy Markdown") { showsExport = false; copy(.markdown) }
                .buttonStyle(WorkspaceMenuRowStyle())
            Button("Copy JSONL") { showsExport = false; copy(.jsonl) }
                .buttonStyle(WorkspaceMenuRowStyle())
            WorkspaceMenuDivider()
            Button("Markdown file…") { showsExport = false; save(.markdown) }
                .buttonStyle(WorkspaceMenuRowStyle())
            Button("JSONL file…") { showsExport = false; save(.jsonl) }
                .buttonStyle(WorkspaceMenuRowStyle())
            Button("Receipt bundle folder…") { showsExport = false; save(.bundle) }
                .buttonStyle(WorkspaceMenuRowStyle())
        }
    }

    /// The engine's own text, so the app's copy and `silo receipts export` give the same bytes.
    private func copy(_ format: ExportFormat) {
        guard !copying else { return }
        copying = true
        Task {
            let result = await store.exportReceipt(span.to, format: format, destPath: nil)
            copying = false
            if case .success(.inlineText(let text)) = result {
                WorkspacePasteboard.copy(text)
                copied = true
                try? await Task.sleep(for: .seconds(1.6))
                copied = false
            }
        }
    }

    private func save(_ format: ExportFormat) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        switch format {
        case .markdown:
            panel.nameFieldStringValue = "receipt-\(span.to).md"
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .jsonl:
            panel.nameFieldStringValue = "receipt-\(span.to).jsonl"
            panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        case .bundle:
            panel.nameFieldStringValue = "receipt-\(span.to)"
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await store.exportReceipt(span.to, format: format, includeRecord: true, includeDiffs: true, destPath: url.path)
        }
    }
}

/// What Silo saw in a receipt: each item a fact, or a gap where it saw nothing.
private struct ReceiptFactsPanel: View {
    let presentation: ReceiptPresentation

    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            if presentation.verifiedFacts.isEmpty {
                Text("Silo saw nothing in this receipt.")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, minHeight: Metrics.rowHeight, alignment: .leading)
                    .padding(.horizontal, WorkspaceMetrics.gutter)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(presentation.verifiedFacts.enumerated()), id: \.offset) { _, fact in
                            ReceiptFactRow(fact: fact)
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(presentation.verifiedFacts.count) * Metrics.rowHeight, 180))
            }
        }
        .background(palette.plane)
    }
}

private struct ReceiptFactRow: View {
    let fact: PresentedFact

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = fact.visual
        HStack(spacing: 8) {
            WorkspaceRailMark(kind: fact.kind, alert: false)
                .frame(width: WorkspaceRail.width)
            Text(fact.factKind.workspaceTitle)
                .font(.silo(.caption, weight: .medium))
                .foregroundStyle(palette.ink2)
                .frame(width: 44, alignment: .leading)
            Text(fact.text)
                .font(spec.usesItalicText ? .siloMono(.body).italic() : .siloMono(.body))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(fact.text)
            Spacer(minLength: 8)
            WorkspaceKindBadge(spec: spec)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: Metrics.rowHeight)
        .background(fact.kind == .gap ? palette.amberWash : .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityText(fact.text))
    }
}

private struct ReceiptForkPopover: View {
    let store: SiloStore
    let computer: ComputerRow
    let checkpoint: UInt64
    let dismiss: () -> Void

    @State private var name = ""
    @State private var sending = false
    @State private var refusal: String?

    var body: some View {
        WorkspacePopover(width: WorkspaceMetrics.popoverWidth) {
            SectionHeader("Fork from #\(checkpoint)")
            SiloTextField(placeholder: "New computer name", text: $name, compact: true, focusOnAppear: true, onSubmit: fork)
                .padding(.horizontal, 6)
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                ActionButton(title: "Fork", role: .primary, size: .compact, isBusy: sending, action: fork)
                    .disabled(trimmed.isEmpty)
            }
            .padding(6)
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func fork() {
        guard !trimmed.isEmpty, !sending else { return }
        sending = true
        refusal = nil
        Task {
            let answer = await WorkspaceActions.send(.fork(computer: computer.id, checkpoint: checkpoint, name: trimmed), store: store)
            sending = false
            if let answer { refusal = answer } else { dismiss() }
        }
    }
}

private struct RestorePopover: View {
    let store: SiloStore
    let computer: ComputerRow
    let checkpoint: UInt64
    let dismiss: () -> Void

    @State private var sending = false
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let row = WorkspaceScoping.checkpoint(checkpoint, store: store)
        WorkspacePopover(width: WorkspaceMetrics.popoverWidth) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Restore \(computer.name) to #\(checkpoint)?")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let row {
                    Text(WorkspaceFormat.checkpointLine(row))
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                }
            }
            .padding(6)
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                ActionButton(title: "Restore", role: .primary, size: .compact, isBusy: sending) {
                    sending = true
                    refusal = nil
                    Task {
                        let answer = await WorkspaceActions.send(.restoreCheckpoint(computer: computer.id, checkpoint: checkpoint), store: store)
                        sending = false
                        if let answer { refusal = answer } else { dismiss() }
                    }
                }
            }
            .padding(6)
        }
    }
}

// MARK: - Shared pieces of the workspace

/// The stretch of time a lens shows: all of it live, or the times a receipt covers.
struct WorkspaceWindow: Equatable, Sendable {
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the times of the receipt are not read yet: nothing is shown as in the
    /// receipt until they are.
    let isResolved: Bool

    static let live = WorkspaceWindow(fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(fromNs: nil, toNs: nil, isResolved: false)

    func contains(_ ns: Int64) -> Bool {
        guard isResolved else { return false }
        if let fromNs, ns < fromNs { return false }
        if let toNs, ns > toNs { return false }
        return true
    }
}

/// Reads what a scope covers from what the store holds. Nothing here is made up: a time not read
/// yet leaves the window unresolved.
@MainActor
enum WorkspaceScoping {
    static func receiptKey(computer: UInt64, span: ReceiptSpan) -> ReceiptKey {
        if let from = span.from { return .between(computer: computer, from: from, to: span.to) }
        return .receipt(span.to)
    }

    /// A computer's checkpoints, oldest first.
    static func sortedCheckpoints(store: SiloStore, computer: UInt64) -> [CheckpointRow] {
        (store.checkpointsByComputer[computer]?.value ?? []).sorted { ($0.createdAtNs, $0.id) < ($1.createdAtNs, $1.id) }
    }

    /// A checkpoint of any computer read, such as the base checkpoint of a fork.
    static func checkpoint(_ id: UInt64, store: SiloStore) -> CheckpointRow? {
        for state in store.checkpointsByComputer.values {
            if let row = state.value?.first(where: { $0.id == id }) { return row }
        }
        return nil
    }

    /// The checkpoint before `id` on this computer, or the checkpoint a fork was made from when
    /// `id` is its first.
    static func previousCheckpoint(before id: UInt64, store: SiloStore, computer: UInt64) -> UInt64? {
        let list = sortedCheckpoints(store: store, computer: computer)
        if let index = list.firstIndex(where: { $0.id == id }), index > 0 { return list[index - 1].id }
        return store.projection?.computer(computer)?.parentCheckpoint
    }

    /// The engine's own times for a receipt once it is read; until then the times of its
    /// checkpoints.
    static func window(store: SiloStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return WorkspaceWindow(fromNs: summary.startedNs, toNs: summary.endedNs, isResolved: true)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? previousCheckpoint(before: span.to, store: store, computer: computer) else {
            return WorkspaceWindow(fromNs: nil, toNs: to.createdAtNs, isResolved: true)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return WorkspaceWindow(fromNs: from.createdAtNs, toNs: to.createdAtNs, isResolved: true)
    }

    /// The record lines the window holds, oldest first.
    static func lines(store: SiloStore, computer: UInt64, window: WorkspaceWindow) -> [RecordLine] {
        let all = store.recordsByComputer[computer]?.value?.lines ?? []
        if window == .live { return all }
        return all.filter { window.contains($0.timeNs) }
    }
}

@MainActor
enum WorkspaceActions {
    /// Sends `action` and returns why the engine refused it, or nil once it was accepted. The
    /// shown state does not change here: it changes when the engine's events say so.
    static func send(_ action: UserAction, store: SiloStore) async -> String? {
        let before = store.toasts.items.last?.id ?? 0
        guard await store.perform(action) != nil else { return UserText.notConnectedForAction }
        return store.toasts.items.last { $0.id > before && $0.kind == .error }?.message
    }

    static func isPending(_ store: SiloStore, _ kind: ActionSummary.Kind, computer: UInt64) -> Bool {
        store.pendingActions.contains { $0.summary.kind == kind && $0.summary.computer == computer }
    }
}

@MainActor
enum WorkspacePasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

@MainActor
enum WorkspaceFormat {
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM HH:mm")
        return f
    }()

    /// `14:02:11.204`, in the Mac's time zone.
    static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }

    static func date(ns: Int64) -> Date { Date(timeIntervalSince1970: Double(ns) / 1_000_000_000) }

    static func day(ns: Int64) -> String { dayFormatter.string(from: date(ns: ns)) }

    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
    }

    /// `#12 · before restore · 4 Dec 14:02`, with the checkpoint's name when it has one.
    static func checkpointLine(_ row: CheckpointRow) -> String {
        var parts = ["#\(row.id)"]
        if let name = row.label, !name.isEmpty { parts.append(name) }
        parts.append(row.trigger.workspaceTitle.lowercased())
        parts.append(day(ns: row.createdAtNs))
        return parts.joined(separator: " · ")
    }
}

/// A popover of the workspace: a column of rows on the app's elevated surface.
struct WorkspacePopover<Content: View>: View {
    var width: CGFloat = WorkspaceMetrics.popoverWidth
    @ViewBuilder var content: Content

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            content
        }
        .padding(6)
        .frame(width: width, alignment: .leading)
        .presentationBackground(palette.elevated)
    }
}

/// A row of a workspace popover: full width, hover fill, one line.
struct WorkspaceMenuRowStyle: ButtonStyle {
    var height: CGFloat = 26

    func makeBody(configuration: Configuration) -> some View {
        WorkspaceMenuRowBody(configuration: configuration, height: height)
    }
}

private struct WorkspaceMenuRowBody: View {
    let configuration: ButtonStyleConfiguration
    let height: CGFloat

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        configuration.label
            .font(.silo(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .frame(minHeight: height)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (hovering && isEnabled ? palette.hover : .clear)))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovering)
    }
}

struct WorkspaceMenuRowLabel: View {
    let title: String
    let symbol: String
    let busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(title)
            Spacer(minLength: 8)
            if busy { BusySpinner(size: 10) }
        }
    }
}

struct WorkspaceMenuDivider: View {
    var body: some View {
        Hairline().padding(.vertical, 3).padding(.horizontal, 6)
    }
}

/// One checkpoint on one line: number, name, how it was taken and when.
struct WorkspaceCheckpointLine: View {
    let row: CheckpointRow
    var selected: Bool = false
    var mark: String?

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(selected ? palette.ink : palette.ink3)
                .accessibilityHidden(true)
            Text(verbatim: "#\(row.id)")
                .font(.siloMono(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            if let name = row.label, !name.isEmpty {
                Text(name)
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(row.trigger.workspaceTitle)
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            if let mark {
                StatusBadge(text: mark, tone: .attention, mono: false)
            }
            Text(WorkspaceFormat.day(ns: row.createdAtNs))
                .font(.silo(.small))
                .monospacedDigit()
                .foregroundStyle(palette.ink2)
        }
    }
}

/// A short notice in a lens or a popover: a symbol and one or two lines of text.
struct WorkspaceNotice: View {
    enum Tone { case neutral, alert, attention }

    let symbol: String
    let text: String
    var tone: Tone = .neutral

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .font(.silo(.small))
                .foregroundStyle(tone == .neutral ? palette.ink2 : color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var color: Color {
        switch tone {
        case .neutral: palette.ink3
        case .alert: palette.crimsonText
        case .attention: palette.amberText
        }
    }
}

/// A spinner and what is being read, in the place the answer will take.
struct WorkspaceLoadingLine: View {
    let text: String

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            BusySpinner(size: 10, color: palette.ink2)
            Text(text)
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Names and values in two aligned columns.
struct WorkspaceFactGrid: View {
    let rows: [(String, String)]

    @Environment(\.palette) private var palette

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    Text(row.0)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                    Text(row.1)
                        .font(.siloMono(.body))
                        .foregroundStyle(palette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

// MARK: - Words

extension CheckpointTrigger {
    var workspaceTitle: String {
        switch self {
        case .asked: "Asked"
        case .scheduled: "Scheduled"
        case .beforeRestore: "Before restore"
        case .beforeDrop: "Before drop"
        }
    }
}

extension ReceiptFactKind {
    var workspaceTitle: String {
        switch self {
        case .modelCall: "Model"
        case .toolCall: "Tool"
        case .fileChange: "File"
        case .hostReached: "Host"
        case .gap: "Gap"
        }
    }
}

extension OperationKind {
    var workspaceBusyTitle: String {
        switch self {
        case .setup: "Setting up"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setMode: "Changing network"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .attachSecret: "Giving secret"
        case .detachSecret: "Taking secret back"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Saving checkpoint"
        case .restoreCheckpoint: "Restoring"
        case .fork: "Forking"
        case .openLink: "Opening link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        }
    }
}

extension ActionSummary.Kind {
    var workspaceBusyTitle: String {
        switch self {
        case .setup: "Setting up"
        case .start: "Starting"
        case .stop: "Stopping"
        case .pause: "Pausing"
        case .resume: "Resuming"
        case .drop: "Dropping"
        case .setMode: "Changing network"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .addSecret: "Adding secret"
        case .attachSecret: "Giving secret"
        case .detachSecret: "Taking secret back"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Saving checkpoint"
        case .restoreCheckpoint: "Restoring"
        case .fork: "Forking"
        case .approveLink: "Approving link"
        case .denyLink: "Denying link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        }
    }
}
