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
    static let popoverWidth: CGFloat = 280
    /// How often the live record is read again while a running computer is shown. Lines written
    /// from outside the engine (model calls, files, hosts) come with no event, so only a read
    /// finds them.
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

    /// The computer the settings sheet is open for, which the bar, the computer's menu and the
    /// Network lens all open: the sheet shows that computer only.
    @State private var settingsFor: ComputerSettingsTarget?
    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            if let computer = store.projection?.computer(computerId) {
                let scope = store.scope(of: computerId)
                VStack(spacing: 0) {
                    WorkspaceBar(
                        store: store, computer: computer, scope: scope, showsSettings: settingsFor != nil,
                        onOpenSettings: openSettings, onOpenSecrets: onOpenSecrets)
                    Hairline(color: palette.lineStrong)
                    if case .receipt(let span) = scope {
                        ReceiptStrip(store: store, computer: computer, span: span)
                    }
                    WorkspaceLenses(
                        store: store, computerId: computerId, scope: scope, lens: store.lens(of: computerId),
                        onOpenSettings: openSettings)
                }
                // Each computer gets its own filters, selection and pickers.
                .id(computerId)
                .task(id: RecordFollow(
                    computer: computerId, isLive: scope.isLive, connected: store.connectionState.isLive,
                    epoch: store.epoch, stopped: computer.state == .stopped
                )) {
                    await followRecord(live: scope.isLive && computer.state != .stopped)
                }
                .sheet(item: $settingsFor) { target in
                    if let shown = store.projection?.computer(target.computerId) {
                        ComputerSettingsSheet(store: store, computer: shown) { settingsFor = nil }
                    }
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
        .task(id: WorkspaceReload(id: computerId, store: store)) {
            guard store.connectionState.isLive else { return }
            // Hosts are read by the Network lens, which shows them.
            await store.loadCheckpoints(computer: computerId)
            // A fork's base checkpoint bounds its first receipt: it is one of the checkpoints of
            // the computer the fork was made from, while that computer is there.
            guard let parent = store.projection?.computer(computerId)?.parentComputer,
                  store.projection?.computer(parent) != nil, store.checkpointsByComputer[parent]?.value == nil
            else { return }
            await store.loadCheckpoints(computer: parent)
        }
    }

    private func openSettings() {
        settingsFor = ComputerSettingsTarget(computerId: computerId)
    }

    private struct RecordFollow: Hashable {
        let computer: UInt64
        let isLive: Bool
        let connected: Bool
        let epoch: UInt64
        let stopped: Bool
    }

    /// Reads the lines written since the last read: once for a receipt or a stopped computer,
    /// and every few seconds while a running computer is shown live. Nothing is read while the
    /// engine is not connected; a new connection starts it again.
    private func followRecord(live: Bool) async {
        guard store.connectionState.isLive else { return }
        repeat {
            await store.loadRecords(computer: computerId)
            guard live else { return }
            try? await Task.sleep(for: WorkspaceMetrics.recordRefresh)
        } while !Task.isCancelled && store.connectionState.isLive
    }
}

/// The computer a settings sheet was opened for.
struct ComputerSettingsTarget: Identifiable, Hashable {
    let computerId: UInt64
    var id: UInt64 { computerId }
}

/// What a one-shot read is keyed on: the thing read, and the connection it is read on. A read
/// the store dropped when the state was read again is asked again on the next connection.
struct WorkspaceReload<ID: Hashable>: Hashable {
    let id: ID
    let epoch: UInt64
    let isLive: Bool

    @MainActor
    init(id: ID, store: SiloStore) {
        self.id = id
        epoch = store.epoch
        isLive = store.connectionState.isLive
    }
}

/// The lens on show. The record stays in the window under the other lenses, so that coming back
/// to it finds the table where it was left.
private struct WorkspaceLenses: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope
    let lens: ComputerLens
    let onOpenSettings: @MainActor () -> Void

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
                NetworkLensView(store: store, computerId: computerId, scope: scope, onOpenSettings: onOpenSettings)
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
    let showsSettings: Bool
    let onOpenSettings: @MainActor () -> Void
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

            // The spine gives way first when the bar is narrow, and draws only inside its frame.
            CheckpointSpineView(store: store, computer: computer, scope: scope)
                .frame(minWidth: 0, maxWidth: .infinity)
                .clipped()

            HStack(spacing: 4) {
                WorkspaceBusyPill(store: store, computer: computer)
                NetworkModeMenu(store: store, computer: computer, onOpenSettings: onOpenSettings)
                IconButton(symbol: "slider.horizontal.3", title: "Computer settings", compact: true, isOn: showsSettings, action: onOpenSettings)
                SshButton(store: store, computer: computer)
                ComputerActionsButton(store: store, computer: computer, onOpenSettings: onOpenSettings, onOpenSecrets: onOpenSecrets)
            }
            .fixedSize()
            .layoutPriority(2)
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .frame(height: WorkspaceMetrics.barHeight)
        .background(palette.plane)
    }
}

/// Says that the computer is held: an operation or an action of it is under way, or it is
/// between two states. It goes when the engine's state shows the end, never before. Changes of
/// its hosts or ports do not hold it.
private struct WorkspaceBusyPill: View {
    let store: SiloStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let title {
            let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
            HStack(spacing: 5) {
                EngineBusyMark(connected: store.connectionState.isConnected, size: 9, color: palette.ink2)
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
        guard store.computerIsHeld(computer.id) else { return nil }
        return store.computerBusyTitle(computer)
    }
}

// MARK: Network mode

/// The computer's network mode, and a menu to change it. The badge shows the engine's mode; a
/// change shows only once the engine made it.
private struct NetworkModeMenu: View {
    let store: SiloStore
    let computer: ComputerRow
    let onOpenSettings: @MainActor () -> Void

    @State private var isOpen = false
    @Environment(\.palette) private var palette

    private var isBusy: Bool {
        store.actions[.networkMode(computer: computer.id)] != nil
    }

    var body: some View {
        // The history the menu is drawn in: a pick that reaches the store after the engine was
        // rebuilt is not sent in the new history.
        let history = store.projection?.history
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
                WorkspacePopoverHeader("Network")
                ForEach(NetworkMode.allCases, id: \.self) { mode in
                    Button {
                        isOpen = false
                        guard mode != computer.networkMode else { return }
                        guard !isBusy else { return }
                        store.submit(.setNetworkMode(computer: computer.id, mode: mode), history: history)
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
                    .workspaceMenuRow(height: 38)
                    .accessibilityAddTraits(mode == computer.networkMode ? .isSelected : [])
                    .disabled(isBusy)
                }
                WorkspaceMenuDivider()
                Button {
                    isOpen = false
                    onOpenSettings()
                } label: {
                    WorkspaceMenuRowLabel(title: "All network settings…", symbol: "slider.horizontal.3", busy: false)
                }
                .workspaceMenuRow()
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
            WorkspacePopoverHeader("SSH into \(computer.name)")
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
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadSshInfo(computer: computer.id) }
                }
                .padding(.horizontal, 6)
            } else if !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            } else {
                WorkspaceLoadingLine(text: "Reading SSH details")
            }
        }
        .task(id: WorkspaceReload(id: computer.id, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadSshInfo(computer: computer.id)
        }
    }
}

// MARK: Computer actions

private struct ComputerActionsButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let onOpenSettings: @MainActor () -> Void
    let onOpenSecrets: () -> Void

    @State private var isOpen = false
    @State private var showsFork = false
    /// The Stop or the Drop asked for, waiting for its confirmation in a sheet.
    @State private var confirming: DestructiveConfirmation?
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
                WorkspacePopoverHeader(computer.name)
                lifecycleRow("Start", symbol: "play.fill", enabled: computer.state == .stopped, action: .start(computer: computer.id))
                // Stop ends what runs in the computer: it asks first.
                lifecycleRow("Stop…", symbol: "stop.fill", enabled: computer.state.canStop, action: .stop(computer: computer.id)) {
                    ask(.stop)
                }
                lifecycleRow("Pause", symbol: "pause.fill", enabled: computer.state == .running, action: .pause(computer: computer.id))
                lifecycleRow("Resume", symbol: "playpause.fill", enabled: computer.state == .paused, action: .resume(computer: computer.id))
                WorkspaceMenuDivider()
                menuRow("Fork from checkpoint…", symbol: "arrow.triangle.branch") {
                    isOpen = false
                    showsFork = true
                }
                menuRow("Settings…", symbol: "slider.horizontal.3") {
                    isOpen = false
                    onOpenSettings()
                }
                menuRow("Secrets…", symbol: "key") {
                    isOpen = false
                    onOpenSecrets()
                }
                WorkspaceMenuDivider()
                VerifyRecordRow(store: store, computerId: computer.id)
                WorkspaceMenuDivider()
                menuRow("Drop computer…", symbol: "trash", destructive: true) {
                    isOpen = false
                    ask(.drop)
                }
            }
        }
        .sheet(isPresented: $showsFork) {
            ForkSheet(store: store, computer: computer, initialCheckpoint: computer.lastCheckpoint) { showsFork = false }
        }
        .sheet(item: $confirming) { asked in
            ConfirmComputerActionSheet(store: store, name: computer.name, confirmation: asked) { confirming = nil }
        }
    }

    /// Asks to confirm `kind` on this computer, as the menu shows it now: in this history only.
    private func ask(_ kind: UserAction.Kind) {
        confirming = DestructiveConfirmation(kind: kind, computer: computer.id, history: store.projection?.history)
    }

    /// A change of the computer's state. A destructive one runs `confirm`, which asks before
    /// anything is sent; any other is sent at once.
    private func lifecycleRow(
        _ title: String, symbol: String, enabled: Bool, action: UserAction, confirm: (() -> Void)? = nil
    ) -> some View {
        let busy = store.underWay(.computer(computer.id), kind: action.kind) != nil
        // The history the menu is drawn in: a click that reaches the store after the engine was
        // rebuilt is not sent in the new history.
        let history = store.projection?.history
        return Button {
            isOpen = false
            if let confirm {
                confirm()
            } else {
                store.submit(action, history: history)
            }
        } label: {
            WorkspaceMenuRowLabel(title: title, symbol: symbol, busy: busy)
        }
        .workspaceMenuRow()
        .disabled(!enabled || store.computerIsHeld(computer.id))
    }

    private func menuRow(_ title: String, symbol: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            WorkspaceMenuRowLabel(title: title, symbol: symbol, busy: false)
                .foregroundStyle(destructive ? palette.crimsonText : palette.ink)
        }
        .workspaceMenuRow()
    }
}

/// What the last check of a record's chain of hashes says, as the workspace words it. A check
/// that failed to answer is said first: its state still holds the answer of an older check,
/// which no longer stands. The head read beside it is named only when it is the last line the
/// check covered.
enum RecordVerifyStatus: Equatable {
    case intact(text: String, help: String)
    case failed(text: String, help: String)
    /// The engine's reason is the text; the tooltip stays a short summary.
    case unsupported(text: String, help: String)
    case unreadable(text: String, help: String)

    /// Tooltips of a check that did not give an answer. Each is at most six words: the engine's
    /// own message, which can be long, is the line under the row.
    static let unsupportedHelp = "This engine cannot verify records"
    static let unreadableHelp = "The record could not be checked"

    static func of(_ verify: LoadState<RecordVerify>?, head: RecordHead?) -> RecordVerifyStatus? {
        guard let verify else { return nil }
        if let error = verify.error { return .unreadable(text: error.userMessage, help: unreadableHelp) }
        if let reason = verify.unsupportedReason { return .unsupported(text: reason, help: unsupportedHelp) }
        guard let result = verify.value else { return nil }
        if result.ok {
            let text = result.checkedLines == 1 ? "Intact · 1 line" : "Intact · \(result.checkedLines.formatted()) lines"
            let help = head.flatMap { $0.seq == result.checkedLines ? "Chain intact, head \($0.hash.prefix(12))…" : nil }
                ?? "Chain of hashes intact"
            return .intact(text: text, help: help)
        }
        return .failed(text: failureText(result), help: "Chain of hashes broken")
    }

    /// What a failed check says, in the menu and in the recorder alike.
    static func failureText(_ result: RecordVerify) -> String {
        result.firstBadSeq.map { "Failed at seq \($0)" } ?? "Record failed verification"
    }
}

/// Checks the record's chain of hashes and reads its head, and says what the engine answered
/// under the row. The menu stays open while it checks. The head hash is in the tooltip, not on
/// screen.
private struct VerifyRecordRow: View {
    let store: SiloStore
    let computerId: UInt64

    @Environment(\.palette) private var palette

    var body: some View {
        let verify = store.recordVerifyByComputer[computerId]
        let head = store.recordHeadByComputer[computerId]
        let busy = verify?.isLoading == true || head?.isLoading == true
        VStack(alignment: .leading, spacing: 0) {
            Button {
                Task {
                    async let checked = store.verifyRecord(computer: computerId)
                    async let read = store.loadRecordHead(computer: computerId)
                    _ = await (checked, read)
                }
            } label: {
                WorkspaceMenuRowLabel(title: "Verify record", symbol: "checkmark.seal", busy: busy)
            }
            .workspaceMenuRow()
            .disabled(busy)
            if !busy {
                status(verify: verify, head: head?.value)
            }
        }
    }

    @ViewBuilder
    private func status(verify: LoadState<RecordVerify>?, head: RecordHead?) -> some View {
        switch RecordVerifyStatus.of(verify, head: head) {
        case .intact(let text, let help):
            line(symbol: "checkmark.circle.fill", color: palette.emeraldText, textColor: palette.ink2, text: text, help: help)
        case .failed(let text, let help):
            line(symbol: "xmark.octagon.fill", color: palette.crimsonText, textColor: palette.crimsonText, text: text, help: help)
        case .unsupported(let text, let help):
            line(symbol: "info.circle", color: palette.ink2, textColor: palette.ink2, text: text, help: help)
        case .unreadable(let text, let help):
            line(symbol: "exclamationmark.triangle", color: palette.crimsonText, textColor: palette.crimsonText, text: text, help: help)
        case nil:
            EmptyView()
        }
    }

    /// One line under the row, its text lined up with the row's title.
    private func line(symbol: String, color: Color, textColor: Color, text: String, help: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
                .font(.silo(.small))
                .monospacedDigit()
                .foregroundStyle(textColor)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 28)
        .padding(.trailing, 6)
        .padding(.bottom, 4)
        .help(help)
        .accessibilityElement(children: .combine)
    }
}

/// Asks which checkpoint a new computer starts from, and its name. It stays open, busy, until
/// the fork is done; a refusal, a failure or an unknown outcome is said in the sheet.
private struct ForkSheet: View {
    let store: SiloStore
    let computer: ComputerRow
    let initialCheckpoint: UInt64?
    let dismiss: () -> Void

    @State private var checkpoint: UInt64?
    @State private var name = ""
    /// The fork this sheet sent, until the name is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let state = store.checkpointsByComputer[computer.id]
        let headerColor: Color? = WorkspaceGlass.isOn(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? palette.ink2 : nil
        let checkpoints = Array(WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id).reversed())
        let valid = checkpoint.map { id in checkpoints.contains { $0.id == id } } ?? false
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Fork \(computer.name)")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
            SectionHeader("From checkpoint", color: headerColor)
            if state?.value == nil {
                if let reason = state?.unsupportedReason {
                    WorkspaceNotice(symbol: "info.circle", text: reason)
                } else if let error = state?.error {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                    ActionButton(title: "Try again", role: .secondary, size: .compact) {
                        Task { await store.loadCheckpoints(computer: computer.id) }
                    }
                } else {
                    WorkspaceLoadingLine(text: "Reading the checkpoints")
                }
            } else if checkpoints.isEmpty {
                WorkspaceNotice(symbol: "info.circle", text: "\(computer.name) has no checkpoint to fork from.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(checkpoints, id: \.id) { row in
                            Button {
                                checkpoint = row.id
                            } label: {
                                WorkspaceCheckpointLine(row: row, selected: checkpoint == row.id)
                            }
                            .workspaceMenuRow()
                            .accessibilityAddTraits(checkpoint == row.id ? .isSelected : [])
                        }
                    }
                }
                .frame(maxHeight: 200)
                .disabled(sent?.isBusy == true)
            }
            SectionHeader("New computer", color: headerColor)
            SiloTextField(placeholder: "Name", text: $name, focusOnAppear: true, onSubmit: fork)
                .disabled(sent?.isBusy == true)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if sent == nil, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, isBusy: busy, action: fork)
                    .disabled(!valid || trimmedName.isEmpty || !store.connectionState.isLive)
            }
        }
        .padding(20)
        .frame(width: 380)
        .workspaceSheetSurface()
        .onAppear { checkpoint = initialCheckpoint ?? checkpoints.first?.id }
        .onChange(of: sent?.isDone == true) { _, done in
            if done { dismiss() }
        }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
        .onChange(of: checkpoint) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Busy while this sheet's fork is under way, or a fork of the same name sent from a sheet
    /// that has closed since.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.newComputer(name: trimmedName)] != nil
    }

    private func fork() {
        guard !busy, let checkpoint, !trimmedName.isEmpty,
              WorkspaceScoping.sortedCheckpoints(store: store, computer: computer.id).contains(where: { $0.id == checkpoint })
        else { return }
        mine.record(store.submit(
            .fork(computer: computer.id, checkpoint: checkpoint, name: trimmedName), history: store.projection?.history))
    }
}

/// Asks before a destructive change of a computer is sent, Stop or Drop, and says what it ends.
/// It sends the change only as it was asked, in the history it was asked in, while it can still
/// be sent. It stays open, busy, until the action is done; a refusal, a failure or an unknown
/// outcome is said in the sheet, never as an outcome the app cannot know.
private struct ConfirmComputerActionSheet: View {
    let store: SiloStore
    /// The computer's name when the sheet was opened.
    let name: String
    let confirmation: DestructiveConfirmation
    let dismiss: () -> Void

    /// The action this sheet sent.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let kind = confirmation.kind
        let sent = store.sent(mine)
        let busy = sent?.isBusy == true || store.underWay(.computer(confirmation.computer), kind: kind) != nil
        let holds = confirmation.holds(in: store)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "\(kind.title) \(name)?")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let consequence = kind.consequence {
                Text(consequence)
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            } else if !busy, store.projection?.history != confirmation.history {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            }
            HStack(spacing: 8) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: kind.title, role: kind.isDestructive ? .destructive : .primary, isBusy: busy) {
                    guard !busy, confirmation.holds(in: store) else { return }
                    mine.record(confirmation.send(in: store))
                }
                .disabled(!busy && !holds)
            }
        }
        .padding(20)
        .frame(width: 360)
        .workspaceSheetSurface()
        .onChange(of: sent?.isDone == true) { _, done in
            if done { dismiss() }
        }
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
    /// The restore asked for, waiting for its confirmation: of the checkpoint the receipt ends
    /// at, in the history the strip was drawn in.
    @State private var restoring: DestructiveConfirmation?
    @State private var showsExport = false
    @State private var copy = ReceiptCopy()
    /// The copy under way, cancelled when the strip moves to another receipt or goes away.
    @State private var copyTask: Task<Void, Never>?
    /// The export to a file being chosen or written.
    @State private var export = ReceiptExport()
    @Environment(\.palette) private var palette

    private var key: ReceiptKey { WorkspaceScoping.receiptKey(computer: computer.id, span: span) }

    var body: some View {
        let state = store.receiptDetailCache[key]
        let facts = state?.value.map { WorkspaceReceiptFacts(ReceiptPresentation(detail: $0)) }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                StatusBadge(text: "RECEIPT", tone: .attention)
                Text(span.spanText)
                    .font(.siloMono(.small, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .fixedSize()
                    .accessibilityLabel("Receipt \(span.spanText)")
                status(state: state, facts: facts)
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

            if showsFacts, let facts {
                ReceiptFactsPanel(facts: facts)
                Hairline()
            }
            if facts == nil, let problem = problem(state: state) {
                // The whole message, in place: the strip has room for a few words only.
                WorkspaceNotice(symbol: problem.symbol, text: problem.text, tone: problem.tone)
                    .padding(.horizontal, WorkspaceMetrics.gutter - 6)
                    .background(palette.plane)
                Hairline()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Receipt")
        .task(id: WorkspaceReload(id: key, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadReceipt(key)
            await WorkspaceScoping.loadRecordsOfCut(store: store, computer: computer.id, span: span)
        }
        .onChange(of: span) {
            restoring = nil
            showsFork = false
        }
        .onChange(of: key) { stopCopyAndExport() }
        .onChange(of: store.projection?.history) { stopCopyAndExport() }
        .onDisappear { stopCopyAndExport() }
    }

    @ViewBuilder
    private func status(state: LoadState<ReceiptDetail>?, facts: WorkspaceReceiptFacts?) -> some View {
        if let facts {
            HStack(spacing: 8) {
                Text(facts.presentation.summary.title)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button {
                    showsFacts.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(facts.countText)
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
        } else if state?.unsupportedReason != nil {
            statusText("Receipt unavailable", color: palette.ink2)
        } else if state?.error != nil {
            statusText("Could not read receipt", color: palette.crimsonText)
        } else if !store.connectionState.isConnected {
            statusText("Not connected", color: palette.ink2)
        } else if !store.connectionState.isLive {
            statusText("Reading Silo's state", color: palette.ink2)
        } else {
            HStack(spacing: 5) {
                BusySpinner(size: 9, color: palette.ink2)
                Text("Reading receipt")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
            }
        }
    }

    private func statusText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.silo(.small))
            .foregroundStyle(color)
            .lineLimit(1)
    }

    /// Why the receipt is not shown, said in full under the strip. Not being connected is the
    /// window's band to say.
    private func problem(state: LoadState<ReceiptDetail>?) -> (symbol: String, text: String, tone: WorkspaceNotice.Tone)? {
        if let reason = state?.unsupportedReason { return ("info.circle", reason, .neutral) }
        if let error = state?.error {
            return ("exclamationmark.triangle", WorkspaceScoping.receiptErrorText(error), .alert)
        }
        return nil
    }

    /// Fork and Restore act on the checkpoint the receipt ends at, so each names it. Copy and
    /// Export carry the history the strip is drawn in.
    private var actions: some View {
        let shownIn = store.projection?.history
        return HStack(spacing: 2) {
            ActionButton(title: "Fork #\(span.to)", role: .ghost, size: .compact) { showsFork.toggle() }
                .help("New computer from checkpoint #\(span.to)")
                .popover(isPresented: $showsFork, arrowEdge: .bottom) {
                    ReceiptForkPopover(store: store, computer: computer, checkpoint: span.to) { showsFork = false }
                }
            ActionButton(
                title: "Restore #\(span.to)", role: .ghost, size: .compact,
                isBusy: store.underWay(.computer(computer.id), kind: .restoreCheckpoint) != nil
            ) {
                restoring = restoring == nil
                    ? DestructiveConfirmation(
                        kind: .restoreCheckpoint, computer: computer.id, history: shownIn, checkpoint: span.to)
                    : nil
            }
                .help("Restore \(computer.name) to checkpoint #\(span.to)")
                .popover(item: $restoring, arrowEdge: .bottom) { asked in
                    RestorePopover(store: store, name: computer.name, confirmation: asked) { restoring = nil }
                }
            ActionButton(
                title: copy.showsCopied(.markdown) ? "Copied" : "Copy", symbol: copy.showsCopied(.markdown) ? "checkmark" : nil,
                role: .ghost, size: .compact, isBusy: copy.isCopying(.markdown)
            ) {
                startCopy(.markdown, shownIn: shownIn)
            }
            .disabled(copy.isCopying && !copy.isCopying(.markdown))
            .help("Copy as Markdown")
            Button {
                showsExport.toggle()
            } label: {
                HStack(spacing: 4) {
                    if export.isBusy || copy.isCopying(.jsonl) {
                        BusySpinner(size: 9)
                    } else if copy.showsCopied(.jsonl) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .accessibilityHidden(true)
                    }
                    Text(copy.showsCopied(.jsonl) ? "Copied JSONL" : "Export")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(ActionButtonStyle(role: .ghost, compact: true, isOn: showsExport))
            .focusEffectDisabled()
            .help(export.isExporting ? "Writing the export" : "Copy or save this receipt")
            .accessibilityValue(export.isBusy || copy.isCopying(.jsonl) ? "In progress" : "")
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
        let shownIn = store.projection?.history
        return WorkspacePopover(width: 260) {
            WorkspacePopoverHeader("Receipt \(span.spanText)")
            Button("Copy Markdown") { showsExport = false; startCopy(.markdown, shownIn: shownIn) }
                .workspaceMenuRow()
                .disabled(copy.isCopying)
            Button("Copy JSONL") { showsExport = false; startCopy(.jsonl, shownIn: shownIn) }
                .workspaceMenuRow()
                .disabled(copy.isCopying)
            WorkspaceMenuDivider()
            // One file at a time: these wait until the file being written is done.
            Button("Markdown file…") { showsExport = false; save(.markdown, shownIn: shownIn) }
                .workspaceMenuRow()
                .disabled(export.isBusy)
            Button("JSONL file…") { showsExport = false; save(.jsonl, shownIn: shownIn) }
                .workspaceMenuRow()
                .disabled(export.isBusy)
            Button("Receipt bundle folder…") { showsExport = false; save(.bundle, shownIn: shownIn) }
                .workspaceMenuRow()
                .disabled(export.isBusy)
        }
    }

    /// Exports the span shown: the receipt ending at `span.to`, or the span between two
    /// checkpoints, which may start on a computer this one was forked from. `history` is the one
    /// the span was shown in: the store refuses the export once it shows another.
    private static func export(
        _ span: ReceiptSpan, computer: UInt64, store: SiloStore, format: ExportFormat, destPath: String?, history: String?
    ) async -> Result<ExportOutput, ExportFailure> {
        if let from = span.from {
            return await store.exportReceiptBetween(
                computer: computer, from: from, to: span.to, format: format, includeRecord: true, includeDiffs: true,
                destPath: destPath, history: history)
        }
        return await store.exportReceipt(
            span.to, format: format, includeRecord: true, includeDiffs: true, destPath: destPath, history: history)
    }

    /// The name a saved export is offered under.
    static func exportFileName(_ span: ReceiptSpan, format: ExportFormat) -> String {
        let base = span.from.map { "receipt-\($0)-\(span.to)" } ?? "receipt-\(span.to)"
        switch format {
        case .markdown: return "\(base).md"
        case .jsonl: return "\(base).jsonl"
        case .bundle: return base
        }
    }

    /// The engine's own text, so the app's copy and `silo receipts export` give the same bytes.
    /// The clipboard is written only if this copy is still the one under way once the export
    /// ends: never for a receipt the strip no longer shows.
    private func startCopy(_ format: ExportFormat, shownIn history: String?) {
        let key = key
        guard let round = copy.begin(key, format: format) else { return }
        let span = span
        let computer = computer.id
        copyTask = Task {
            let result = await Self.export(span, computer: computer, store: store, format: format, destPath: nil, history: history)
            let text: String? = if case .success(.inlineText(let text)) = result { text } else { nil }
            guard copy.deliver(text, key: key, round: round, cancelled: Task.isCancelled, write: WorkspacePasteboard.copy)
            else { return }
            try? await Task.sleep(for: .seconds(1.6))
            copy.settle(round: round)
        }
    }

    /// The strip moved to another receipt or history, or went away: a copy under way is
    /// cancelled, and an export's late end changes nothing here. A file being written is still
    /// written: it was asked for, and the store says when it is.
    private func stopCopyAndExport() {
        copyTask?.cancel()
        copyTask = nil
        copy.reset()
        export.reset()
    }

    /// Asks where to save the receipt, then has the engine write it there. Nothing starts while
    /// another export is being chosen or written. The panel stays open for as long as the owner
    /// likes: the engine may have another history by the time it closes, and the export is then
    /// dropped here, or refused by the store if the history changes while it is written.
    private func save(_ format: ExportFormat, shownIn history: String?) {
        let key = key
        guard let round = export.choose(key) else { return }
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = Self.exportFileName(span, format: format)
        switch format {
        case .markdown: panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        case .jsonl: panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .json]
        case .bundle: break
        }
        let span = span
        let computer = computer.id
        let store = store
        let chosen: @MainActor (URL?) -> Void = { url in
            guard let url else {
                export.dismiss(round: round)
                return
            }
            // Never export a checkpoint id into a different engine history: `history` is the one
            // the menu was drawn in, which the receipt's numbers are of.
            guard let history, store.projection?.history == history else {
                export.dismiss(round: round)
                return
            }
            // If the strip moved to another computer while the save panel was open, still write
            // the file the person just chose; the round only tracks this strip's busy mark.
            let tracksStrip = export.begin(key, round: round)
            Task {
                _ = await Self.export(span, computer: computer, store: store, format: format, destPath: url.path, history: history)
                if tracksStrip { export.finish(key, round: round) }
            }
        }
        // A sheet on the main window, which leaves the app's other windows usable. The Export
        // popover has just closed, so the key window may not be the main one yet.
        if let window = SiloMainWindow.current ?? NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in
                MainActor.assumeIsolated {
                    chosen(response == .OK ? panel.url : nil)
                }
            }
        } else {
            chosen(panel.runModal() == .OK ? panel.url : nil)
        }
    }
}

/// What Silo saw in a receipt: each item a fact, or a gap where it saw nothing.
private struct ReceiptFactsPanel: View {
    let facts: WorkspaceReceiptFacts

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            if facts.items.isEmpty && facts.leftOut == nil {
                Text("Silo saw nothing in this receipt.")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .frame(maxWidth: .infinity, minHeight: Metrics.rowHeight, alignment: .leading)
                    .padding(.horizontal, WorkspaceMetrics.gutter)
            } else if !facts.items.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(facts.items.enumerated()), id: \.offset) { _, fact in
                            ReceiptFactRow(fact: fact)
                        }
                    }
                }
                .frame(maxHeight: min(CGFloat(facts.items.count) * Metrics.rowHeight, 180))
            }
            if let leftOut = facts.leftOut {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                    Text(leftOut == 1 ? "1 more fact. Export to read all." : "\(leftOut) more facts. Export to read all.")
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, WorkspaceMetrics.gutter)
                .frame(height: Metrics.rowHeight)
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
            EpistemicRail(kind: fact.kind, alert: false)
                .frame(width: EpistemicRailGeometry.width)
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
    /// The fork this popover sent, until the name is edited again.
    @State private var mine: Submission?

    var body: some View {
        let sent = store.sent(mine)
        WorkspacePopover(width: WorkspaceMetrics.popoverWidth) {
            WorkspacePopoverHeader("Fork from #\(checkpoint)")
            SiloTextField(placeholder: "New computer name", text: $name, compact: true, focusOnAppear: true, onSubmit: fork)
                .disabled(sent?.isBusy == true)
                .padding(.horizontal, 6)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if sent == nil, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Fork", role: .primary, size: .compact, isBusy: busy, action: fork)
                    .disabled(trimmed.isEmpty || !store.connectionState.isLive)
            }
            .padding(6)
        }
        .onChange(of: sent?.isDone == true) { _, done in
            if done { dismiss() }
        }
        .onChange(of: name) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.newComputer(name: trimmed)] != nil
    }

    private func fork() {
        guard !busy, !trimmed.isEmpty else { return }
        mine.record(store.submit(.fork(computer: computer.id, checkpoint: checkpoint, name: trimmed), history: store.projection?.history))
    }
}

/// Asks before a restore is sent, as it was asked: the checkpoint and the history it was asked
/// in. It stays open, busy, until the restore is done.
private struct RestorePopover: View {
    let store: SiloStore
    let name: String
    let confirmation: DestructiveConfirmation
    let dismiss: () -> Void

    /// The restore this popover sent.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette

    var body: some View {
        let checkpoint = confirmation.checkpoint ?? 0
        let row = WorkspaceScoping.checkpoint(checkpoint, store: store)
        let kind = confirmation.kind
        let sent = store.sent(mine)
        let busy = sent?.isBusy == true || store.underWay(.computer(confirmation.computer), kind: kind) != nil
        let holds = confirmation.holds(in: store)
        WorkspacePopover(width: WorkspaceMetrics.popoverWidth) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "Restore \(name) to #\(checkpoint)?")
                    .font(.silo(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if let row {
                    Text(WorkspaceFormat.checkpointLine(row))
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .lineLimit(1)
                }
                if let consequence = kind.consequence {
                    Text(consequence)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(6)
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            } else if !busy, !store.connectionState.isLive {
                WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
            } else if !busy, store.projection?.history != confirmation.history {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: UserText.otherHistory, tone: .alert)
            }
            HStack(spacing: 6) {
                Spacer()
                ActionButton(title: "Cancel", role: .ghost, size: .compact) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                ActionButton(title: "Restore", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: busy) {
                    guard !busy, confirmation.holds(in: store) else { return }
                    mine.record(confirmation.send(in: store))
                }
                .disabled(!busy && !holds)
            }
            .padding(6)
        }
        .onChange(of: sent?.isDone == true) { _, done in
            if done { dismiss() }
        }
    }
}

// MARK: - The span a lens shows

/// The lines a lens shows: all of them live, or those of a receipt. A receipt holds the lines
/// after the line of its first checkpoint, up to and with the line of its last, as
/// `engine/src/receipts/export.zig` cuts them.
struct WorkspaceWindow: Hashable, Sendable {
    /// Exact bounds by line number, when the lines of both checkpoints are held.
    let afterSeq: UInt64?
    let throughSeq: UInt64?
    let bySeq: Bool
    /// Bounds by time otherwise: after `fromNs`, up to and with `toNs`.
    let fromNs: Int64?
    let toNs: Int64?
    /// False while the bounds of the receipt are not read yet: nothing is shown as in the
    /// receipt until they are.
    let isResolved: Bool
    /// For a receipt that starts on a computer this one was forked from: the lines of each
    /// computer on the way, oldest first, which come before this computer's own.
    var ancestors: [ReceiptCut.Segment] = []

    static let live = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: true)
    static let unresolved = WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: nil, toNs: nil, isResolved: false)

    static func seq(after: UInt64?, through: UInt64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: after, throughSeq: through, bySeq: true, fromNs: nil, toNs: nil, isResolved: true)
    }

    /// The window of a receipt cut from the records held: this computer's segment, and those
    /// of the computers above it.
    static func cut(_ cut: ReceiptCut) -> WorkspaceWindow? {
        guard let own = cut.segments.last else { return nil }
        var window = seq(after: own.afterSeq, through: own.throughSeq)
        window.ancestors = Array(cut.segments.dropLast())
        return window
    }

    static func time(from: Int64?, to: Int64) -> WorkspaceWindow {
        WorkspaceWindow(afterSeq: nil, throughSeq: nil, bySeq: false, fromNs: from, toNs: to, isResolved: true)
    }

    var isLive: Bool { self == .live }

    func contains(_ line: RecordLine) -> Bool {
        guard isResolved else { return false }
        if bySeq {
            if let afterSeq, line.seq <= afterSeq { return false }
            if let throughSeq, line.seq > throughSeq { return false }
            return true
        }
        if let fromNs, line.timeNs <= fromNs { return false }
        if let toNs, line.timeNs > toNs { return false }
        return true
    }

    /// Whether lines of the window may lie before the oldest line held.
    func startsBefore(_ first: RecordLine) -> Bool {
        if isLive { return true }
        if bySeq { return (afterSeq ?? 0) + 1 < first.seq }
        guard let fromNs else { return true }
        return fromNs < first.timeNs
    }
}

/// Everything a lens needs to say what it shows of a span: the lines in it, whether the record
/// is read, and whether Silo knows it misses something there.
struct WorkspaceSpan {
    let window: WorkspaceWindow
    /// This computer's record lines in the window, oldest first.
    let lines: [RecordLine]
    /// Every line of the span, oldest first: for a receipt that starts on a computer this one
    /// was forked from, the lines of each computer on the way, then this computer's.
    let receiptLines: [RecordLine]
    let state: LoadState<RecordLog>?
    /// Lines of the span lie before the 10,000 the app holds.
    let isCut: Bool
    /// Gap lines in the window, and gaps of the receipt read.
    let gapCount: Int
    /// The lines in the span the app cannot read, oldest first: shown apart from every kind.
    var unreadable: [PresentedUnreadableLine] = []
    /// How many facts the receipt read left out, when it left any out: the record shown may then
    /// lack what the receipt holds, so an empty list says nothing about what the record holds.
    let receiptLeftOut: Int?
    let isConnected: Bool
    /// The receipt shown, when the lens shows one.
    let receiptKey: ReceiptKey?
    /// The computers whose checkpoints and records bound the receipt: this one, and those it was
    /// forked from that are still there.
    let boundsComputers: [UInt64]
    /// While the bounds are not known: why, once nothing that could find them is being read.
    let boundsProblem: String?

    var isRead: Bool { state?.value != nil }
    var error: SiloError? { isRead ? nil : state?.error }
    var unsupportedReason: String? { isRead ? nil : state?.unsupportedReason }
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

    /// The bounds of a receipt: from the lines of its checkpoints when they are held, as the
    /// engine cuts it, across the computers it was forked from; else from the engine's own times
    /// for it; else from its checkpoints' times.
    static func window(store: SiloStore, computer: UInt64, scope: ComputerScope) -> WorkspaceWindow {
        guard case .receipt(let span) = scope else { return .live }
        if case .cut(let cut) = ReceiptCut.of(span: span, computer: computer, store: store), let window = WorkspaceWindow.cut(cut) {
            return window
        }
        if let summary = store.receiptDetailCache[receiptKey(computer: computer, span: span)]?.value?.summary {
            return .time(from: summary.from == nil ? nil : summary.startedNs, to: summary.endedNs)
        }
        guard let to = checkpoint(span.to, store: store) else { return .unresolved }
        guard let fromId = span.from ?? previousCheckpoint(before: span.to, store: store, computer: computer) else {
            return .time(from: nil, to: to.createdAtNs)
        }
        guard let from = checkpoint(fromId, store: store) else { return .unresolved }
        return .time(from: from.createdAtNs, to: to.createdAtNs)
    }

    /// Reads the records a receipt's cut needs and does not hold: those of the computers it was
    /// forked from, for a span that starts on one of them, dropped ones too, whose records the
    /// engine keeps. Each is asked for once: one that fails leaves the cut to the receipt's times.
    static func loadRecordsOfCut(store: SiloStore, computer: UInt64, span: ReceiptSpan) async {
        var asked = Set<UInt64>()
        while !Task.isCancelled, store.connectionState.isLive,
              case .needsRecord(let c) = ReceiptCut.of(span: span, computer: computer, store: store),
              asked.insert(c).inserted {
            await store.loadRecords(computer: c)
        }
    }

    /// `receiptShown`: the receipt strip is on screen and reads the receipt of `scope`. The Diff
    /// lens in Live bounds its two checkpoints the same way without one.
    static func span(store: SiloStore, computer: UInt64, scope: ComputerScope, receiptShown: Bool = true) -> WorkspaceSpan {
        let state = store.recordsByComputer[computer]
        let window = window(store: store, computer: computer, scope: scope)
        let all = state?.value?.lines ?? []
        let own = window.isLive ? all : all.filter(window.contains)
        let receiptLines = lines(store: store, computer: computer, window: window)
        var gaps = receiptLines.reduce(0) { $0 + (EpistemicClassifier.classify(recordLine: $1) == .gap ? 1 : 0) }
        var leftOut: Int?
        if case .receipt(let span) = scope,
           let presentation = store.receiptPresentation(receiptKey(computer: computer, span: span)) {
            let facts = WorkspaceReceiptFacts(presentation)
            // The receipt's gaps cover lines the app may not hold; the larger count stands.
            gaps = max(gaps, facts.gapCount)
            leftOut = facts.leftOut
        }
        let cut = isCut(
            own: state?.value, window: window,
            ancestors: window.ancestors.map { ($0, store.recordsByComputer[$0.computer]?.value) })
        var key: ReceiptKey?
        var boundsComputers = [computer]
        var problem: String?
        if case .receipt(let receiptSpan) = scope {
            let receiptKey = receiptKey(computer: computer, span: receiptSpan)
            key = receiptKey
            boundsComputers += ReceiptCut.ancestors(of: computer, store: store).filter { store.projection?.computer($0) != nil }
            if !window.isResolved {
                problem = boundsProblem(
                    store: store, key: receiptKey, computers: boundsComputers, record: state, receiptShown: receiptShown)
            }
        }
        var span = WorkspaceSpan(
            window: window, lines: own, receiptLines: receiptLines, state: state, isCut: cut, gapCount: gaps,
            receiptLeftOut: leftOut, isConnected: store.connectionState.isLive,
            receiptKey: key, boundsComputers: boundsComputers, boundsProblem: problem)
        span.unreadable = unreadable(store: store, computer: computer, window: window)
        return span
    }

    /// The lines of the window the app cannot read, oldest first, those of the computers on the
    /// way first, as `lines` orders the lines read.
    static func unreadable(store: SiloStore, computer: UInt64, window: WorkspaceWindow) -> [PresentedUnreadableLine] {
        guard window.isResolved else { return [] }
        func held(_ c: UInt64) -> RecordLog? { store.recordsByComputer[c]?.value }
        func shown(_ lines: [UnreadableRecordLine], _ c: UInt64) -> [PresentedUnreadableLine] {
            lines.map { PresentedUnreadableLine($0, scope: .computer(c)) }
        }
        guard let own = held(computer) else { return [] }
        if window.isLive { return shown(own.unreadable, computer) }
        let above = window.ancestors.flatMap { segment in
            shown(held(segment.computer)?.unreadable(after: segment.afterSeq, through: segment.throughSeq) ?? [], segment.computer)
        }
        let mine = window.bySeq
            ? own.unreadable(after: window.afterSeq, through: window.throughSeq)
            : own.unreadable(fromNs: window.fromNs, toNs: window.toNs)
        return above + shown(mine, computer)
    }

    /// Whether lines of the window may lie before the oldest line held, in this computer's
    /// record or in that of a computer on the way. A record cut to its bounds that holds no line
    /// the app can read, as when one line past 64 MiB took the place of all, may miss any line.
    static func isCut(
        own: RecordLog?, window: WorkspaceWindow, ancestors: [(segment: ReceiptCut.Segment, log: RecordLog?)]
    ) -> Bool {
        if let log = own, log.isTruncated, window.isResolved {
            guard let first = log.lines.first else { return true }
            if window.startsBefore(first) { return true }
        }
        for (segment, log) in ancestors {
            guard let log, log.isTruncated else { continue }
            guard let first = log.lines.first else { return true }
            if (segment.afterSeq ?? 0) + 1 < first.seq { return true }
        }
        return false
    }

    /// Why a receipt's bounds are not known, or nil while something that could give them is
    /// still being read: the receipt, the record, or the checkpoints of its computers.
    private static func boundsProblem(
        store: SiloStore, key: ReceiptKey, computers: [UInt64], record: LoadState<RecordLog>?, receiptShown: Bool
    ) -> String? {
        guard store.connectionState.isLive else { return store.connectionState.userMessage }
        let receipt = store.receiptDetailCache[key]
        if let error = receipt?.error { return receiptErrorText(error) }
        if let reason = receipt?.unsupportedReason { return reason }
        // Not asked yet counts as being read only when the strip is there to ask for it. Only a
        // first read counts: one read again after an answer or a failure is the live poll, every
        // two seconds, and counting it would make the alert come and go.
        let reading = (receipt == nil && receiptShown) || receipt?.isLoading == true
            || record.map(Self.isFirstRead) == true
            || computers.contains { store.checkpointsByComputer[$0].map(Self.isFirstRead) == true }
            || computers.contains { store.recordsByComputer[$0].map(Self.isFirstRead) == true }
        if reading { return nil }
        return "The bounds of this receipt are not known: Silo has not read the checkpoints it names."
    }

    /// A read under way with no answer and no failure before it.
    private static func isFirstRead<Value>(_ state: LoadState<Value>) -> Bool {
        state.isLoading && state.value == nil && state.error == nil && state.unsupportedReason == nil
    }

    /// "From <computer>" for a line of another computer's record than `shown`, as a receipt that
    /// starts on a computer `shown` was forked from holds; nil for a line of `shown`'s own.
    static func otherComputer(_ line: RecordLine, shown: UInt64, store: SiloStore) -> String? {
        guard case .computer(let id) = line.computer, id != shown else { return nil }
        return "From \(store.observedComputerNames[id] ?? "computer \(id)")"
    }

    /// What the engine's refusal of a receipt means.
    static func receiptErrorText(_ error: SiloError) -> String {
        error.userMessage
    }

    /// The record lines the window holds, oldest first: for a receipt that starts on a computer
    /// this one was forked from, the lines of each computer on the way come first.
    static func lines(store: SiloStore, computer: UInt64, window: WorkspaceWindow) -> [RecordLine] {
        let all = store.recordsByComputer[computer]?.value?.lines ?? []
        if window.isLive { return all }
        let above = window.ancestors.flatMap { segment in
            (store.recordsByComputer[segment.computer]?.value?.lines ?? []).filter(segment.contains)
        }
        return above + all.filter(window.contains)
    }

    /// The versions of the records `lines` reads for the same window, in the same order: they
    /// change whenever those lines may, and reading them costs nothing per line.
    static func recordVersions(store: SiloStore, computer: UInt64, window: WorkspaceWindow) -> [UInt64] {
        let own = store.recordVersion(of: computer)
        if window.isLive { return [own] }
        return window.ancestors.map { store.recordVersion(of: $0.computer) } + [own]
    }
}

/// Says what may be missing from a span: a gap Silo recorded, or lines older than those held.
struct WorkspaceSpanNotices: View {
    let span: WorkspaceSpan

    @Environment(\.palette) private var palette

    var body: some View {
        if span.gapCount > 0 || span.isCut || !span.unreadable.isEmpty {
            VStack(spacing: 0) {
                if !span.unreadable.isEmpty {
                    UnreadableLinesNotice(lines: span.unreadable)
                }
                if span.gapCount > 0 {
                    HStack(spacing: 8) {
                        EpistemicRail(kind: .gap, alert: false)
                            .frame(height: 18)
                        StatusBadge(text: "RECORD GAP", tone: .attention, mono: false)
                        Text("Silo missed part of this span, so this list may be incomplete.")
                            .font(.silo(.small))
                            .foregroundStyle(palette.ink)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.amberWash)
                    .accessibilityElement(children: .combine)
                }
                if span.isCut {
                    HStack(spacing: 8) {
                        Image(systemName: "scissors")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.ink3)
                            .frame(width: EpistemicRailGeometry.width)
                            .accessibilityHidden(true)
                        Text("Older lines are past what the app holds: \(RecordLog.limitText).")
                            .font(.silo(.small))
                            .foregroundStyle(palette.ink2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, WorkspaceMetrics.gutter)
                    .frame(minHeight: Metrics.rowHeight + 4)
                    .background(palette.plane)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

/// The lines of a span the app cannot read, apart from every kind: how many there are, and when
/// opened, each one's number and its bytes, escaped.
struct UnreadableLinesNotice: View {
    let lines: [PresentedUnreadableLine]

    @State private var isOpen = false
    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(.unreadable)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isOpen.toggle()
            } label: {
                HStack(spacing: 8) {
                    EpistemicRail(kind: .unreadable, alert: false)
                        .frame(height: 18)
                    if let badge = spec.badgeText {
                        StatusBadge(text: badge, tone: .neutral, mono: false)
                    }
                    Text(summary)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.ink3)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minHeight: Metrics.rowHeight + 4)
            .accessibilityLabel(spec.accessibilityText(summary))
            .accessibilityHint(isOpen ? "Hides the lines" : "Shows each line as stored")
            if isOpen {
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.place)
                            .font(.silo(.small))
                            .foregroundStyle(palette.ink2)
                        Text(line.text)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.ink)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    .padding(.leading, EpistemicRailGeometry.width + 8)
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(spec.accessibilityText("\(line.place), \(line.spokenText)"))
                }
            }
        }
        .padding(.horizontal, WorkspaceMetrics.gutter)
        .background(palette.plane)
    }

    private var summary: String {
        lines.count == 1 ? "\(PresentedUnreadableLine.title)." : "\(lines.count) lines this app cannot read."
    }
}

/// The record's own state, when it is not read: reading, not connected, unsupported, or failed
/// with a way to read it again. Nil when the record is read.
struct WorkspaceRecordState: View {
    let store: SiloStore
    let computerId: UInt64
    let span: WorkspaceSpan

    var body: some View {
        if let reason = span.unsupportedReason {
            WorkspaceNotice(symbol: "info.circle", text: reason)
        } else if let error = span.error {
            VStack(spacing: 8) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadRecords(computer: computerId, full: true) }
                }
            }
        } else if !span.isRead && !span.isConnected {
            WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
        } else if !span.isRead {
            WorkspaceLoadingLine(text: "Reading the record")
        } else if !span.window.isResolved {
            if let problem = span.boundsProblem {
                VStack(spacing: 8) {
                    WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    if span.isConnected {
                        ActionButton(title: "Try again", role: .secondary, size: .compact) {
                            Task {
                                if let key = span.receiptKey { await store.loadReceipt(key) }
                                for computer in span.boundsComputers { await store.loadCheckpoints(computer: computer) }
                            }
                        }
                    }
                }
            } else {
                WorkspaceLoadingLine(text: "Reading the bounds of this receipt")
            }
        }
    }

    /// Whether this view shows anything: the record is not read or the receipt not bounded.
    static func blocks(_ span: WorkspaceSpan) -> Bool {
        !span.isRead || !span.window.isResolved
    }
}

// MARK: - Actions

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

// MARK: - Controls of the workspace

/// A popover of the workspace: a column of rows. On macOS 26 it sits on the system's Liquid
/// Glass, which keeps the arrow and the body one piece; with Reduce Transparency, and before
/// macOS 26, on the app's elevated surface.
struct WorkspacePopover<Content: View>: View {
    var width: CGFloat = WorkspaceMetrics.popoverWidth
    @ViewBuilder var content: Content

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let column = VStack(alignment: .leading, spacing: 2) {
            content
        }
        // Wide enough that nothing inside meets the popover's rounded corners.
        .padding(8)
        .frame(width: width, alignment: .leading)
        if WorkspaceGlass.isOn(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) {
            column.environment(\.workspaceOnGlass, true)
        } else {
            column.presentationBackground(palette.elevated)
        }
    }
}

/// Whether workspace popovers and sheets sit on Liquid Glass: on macOS 26, unless the Mac asks
/// for less transparency or more contrast.
enum WorkspaceGlass {
    static func isOn(reduceTransparency: Bool, highContrast: Bool) -> Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: highContrast)
    }
}

extension EnvironmentValues {
    /// Set inside a workspace popover or sheet that sits on Liquid Glass. The third ink is too
    /// faint on a backdrop that can be anything, so views under it take the second.
    @Entry var workspaceOnGlass: Bool = false
}

extension View {
    /// The surface of a workspace sheet: the system's on macOS 26, the app's elevated surface
    /// with Reduce Transparency and before macOS 26.
    func workspaceSheetSurface() -> some View {
        modifier(WorkspaceSheetSurface())
    }

    /// On macOS 26, a hard top edge for a scroll view that runs under an opaque bar or hairline,
    /// in place of the soft fade, which would blur rows into the bar.
    @ViewBuilder
    func workspaceHardScrollTop() -> some View {
        if #available(macOS 26, *) {
            scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            self
        }
    }
}

private struct WorkspaceSheetSurface: ViewModifier {
    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if WorkspaceGlass.isOn(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) {
            content.environment(\.workspaceOnGlass, true)
        } else {
            content.background(palette.elevated)
        }
    }
}

/// The title at the top of a workspace popover. It lines up with the text of the rows under it,
/// stands clear of the popover's top corners, and a long name loses its middle, never its ends.
struct WorkspacePopoverHeader: View {
    let title: String

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        SectionHeader(title, color: onGlass ? palette.ink2 : nil)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 2)
    }
}

extension View {
    /// A row of a workspace popover, with the family's hover, press and focus ring.
    func workspaceMenuRow(height: CGFloat = 26) -> some View {
        buttonStyle(WorkspaceMenuRowStyle(height: height)).focusEffectDisabled()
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
    @Environment(\.isFocused) private var isFocused
    @Environment(\.palette) private var palette

    /// On macOS 26 the corners follow the popover's own, so a row at the top or the bottom keeps
    /// an even margin to the glass edge.
    private var rowShape: AnyShape {
        if #available(macOS 26, *) {
            return AnyShape(ConcentricRectangle(corners: .concentric(minimum: .fixed(Metrics.Radius.control)), isUniform: true))
        }
        return AnyShape(RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous))
    }

    var body: some View {
        let shape = rowShape
        configuration.label
            .font(.silo(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .frame(minHeight: height)
            .background(shape.fill(configuration.isPressed ? palette.activeFill : (hovering && isEnabled ? palette.hover : .clear)))
            .overlay { FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control) }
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
    var markTone: StatusBadge.Tone = .attention

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(selected ? palette.ink : (onGlass ? palette.ink2 : palette.ink3))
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
                StatusBadge(text: mark, tone: markTone, mono: false)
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
    @Environment(\.workspaceOnGlass) private var onGlass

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
        case .neutral: onGlass ? palette.ink2 : palette.ink3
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

/// A record line as stored, pretty-printed and colored as JSON. The colored lines are made once
/// for each line and palette and kept, so a redraw of the view around it, such as a Copy button
/// turning to Copied, never parses or colors the JSON again.
struct WorkspaceRecordedJSON: View {
    let line: RecordLine
    var font: Font = .siloMono(.body)

    @State private var cache = WorkspaceJSONCache()
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(cache.lines(of: line, palette: palette).enumerated()), id: \.offset) { _, text in
                Text(text)
                    .font(font)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The colored lines of the last record line shown. A class, so that filling it while the body
/// is read changes no state of the view.
final class WorkspaceJSONCache {
    private var raw: String?
    private var palette: Palette?
    private var rendered: [AttributedString] = []

    @MainActor
    func lines(of line: RecordLine, palette: Palette) -> [AttributedString] {
        if raw != line.raw || self.palette != palette {
            rendered = WorkspaceRecordText.prettyLines(line).map { CodeSyntax.render($0, language: .json, palette: palette) }
            raw = line.raw
            self.palette = palette
        }
        return rendered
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
        case .setMode: "Changing network mode"
        case .allowHost: "Allowing host"
        case .revokeHost: "Revoking host"
        case .attachSecret: "Attaching secret"
        case .detachSecret: "Detaching secret"
        case .deleteSecret: "Deleting secret"
        case .createCheckpoint: "Taking checkpoint"
        case .restoreCheckpoint: "Restoring checkpoint"
        case .fork: "Forking"
        case .openLink: "Opening link"
        case .openPort: "Opening port"
        case .closePort: "Closing port"
        }
    }
}
