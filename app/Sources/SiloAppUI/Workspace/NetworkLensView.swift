import SiloAppCore
import SiloClient
import SwiftUI

/// The hosts the record says the computer reached in the span shown, from its `host_reached`
/// facts, and nothing else. The boundary itself (network mode, allowed hosts, the hosts it saw
/// and denied, ports) is the computer's configuration, not something the record saw: it is shown
/// and set in `ComputerSettingsSheet`, which the lens opens and which reads the host lists.
struct NetworkLensView: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope
    let onOpenSettings: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            if store.projection?.computer(computerId) != nil {
                let span = WorkspaceScoping.span(store: store, computer: computerId, scope: scope)
                ScrollView {
                    ReachedSection(store: store, computerId: computerId, scope: scope, span: span, onOpenSettings: onOpenSettings)
                        .padding(.vertical, WorkspaceMetrics.gutter)
                        .frame(maxWidth: 760, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
                .workspaceHardScrollTop()
            }
        }
        .background(palette.canvas)
    }
}

// MARK: - Computer settings

/// How current the settings followed with the engine's state are, by the connection: the engine's
/// now while it is followed, being read while the app connects or reads it again, and what was
/// last read while it is not connected.
enum SettingsFreshness: Equatable {
    case now, reading, offline

    init(_ connection: ConnectionState) {
        self = switch connection {
        case .live: .now
        case .syncing, .resyncing: .reading
        case .disconnected: .offline
        }
    }

    var title: String {
        switch self {
        case .now: "Now"
        case .reading: "Reading"
        case .offline: "Offline"
        }
    }

    var tone: StatusBadge.Tone {
        self == .now ? .positive : .neutral
    }

    /// What the badge speaks for: not the seen and denied hosts, read on their own.
    var help: String {
        switch self {
        case .now: "As the engine has it now"
        case .reading: "Reading the engine's state again"
        case .offline: "Last read from the engine"
        }
    }
}

/// The configuration of one computer, as the engine has it now whatever span the workspace
/// shows: its network mode, the hosts it may reach, the hosts it tried, and its ports. The
/// workspace bar, the computer's menu and the Network lens all open this one sheet, which is
/// where the rest of a computer's configuration goes as it comes.
struct ComputerSettingsSheet: View {
    let store: SiloStore
    let computer: ComputerRow
    let onClose: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        // The row as the engine has it now: the sheet stays open while the computer changes.
        let row = store.projection?.computer(computer.id) ?? computer
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: "\(row.name) settings")
                    .font(.silo(.title, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // The mode, the allowed hosts and the ports are the engine's state as it is
                // followed; the seen and denied hosts are a read of their own and say so there.
                let freshness = SettingsFreshness(store.connectionState)
                StatusBadge(text: freshness.title, tone: freshness.tone, mono: false)
                    .help(freshness.help)
                Spacer(minLength: 8)
                IconButton(symbol: "xmark", title: "Close", compact: true, action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 52)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !store.connectionState.isLive {
                        WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                    }
                    ComputerSettingsGroup(title: "Network", symbol: "network")
                    ModeSection(store: store, computer: row)
                    AllowedHostsSection(store: store, computer: row)
                    SeenHostsSection(store: store, computer: row)
                    PortsSection(store: store, computer: row)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .workspaceHardScrollTop()
        }
        .frame(width: 600, height: 560)
        .workspaceSheetSurface()
        .task(id: WorkspaceReload(id: computer.id, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadHosts(computer: computer.id)
        }
    }
}

/// The title of one group of a computer's settings.
private struct ComputerSettingsGroup: View {
    let title: String
    let symbol: String

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            Text(title)
                .font(.silo(.body, weight: .semibold))
                .foregroundStyle(palette.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// How often and how much the computer reached each host, from `host_reached` facts.
private struct HostTally: Equatable {
    struct Entry: Equatable {
        var count = 0
        var bytesOut: UInt64 = 0
        var bytesIn: UInt64 = 0
    }

    var byHost: [String: Entry] = [:]

    static func of(_ lines: [RecordLine]) -> HostTally {
        var tally = HostTally()
        for line in lines where line.kind == .hostReached && line.is == .fact {
            guard let host = line.fields["host"]?.stringValue else { continue }
            var entry = tally.byHost[host] ?? Entry()
            entry.count += 1
            entry.bytesOut &+= line.fields["bytes_out"]?.uint64Value ?? 0
            entry.bytesIn &+= line.fields["bytes_in"]?.uint64Value ?? 0
            tally.byHost[host] = entry
        }
        return tally
    }

    /// Most reached first.
    var sorted: [(host: String, entry: Entry)] {
        byHost.map { ($0.key, $0.value) }.sorted { ($0.entry.count, $1.host) > ($1.entry.count, $0.host) }
    }
}

// MARK: - Reached in the span

private struct ReachedSection: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope
    let span: WorkspaceSpan
    let onOpenSettings: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        // Only what the record observed in the span: where a host stands on the computer's
        // lists now is the settings sheet's to say.
        let reached = HostTally.of(span.receiptLines).sorted
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: scope.isLive ? "Hosts reached" : "Hosts reached in this receipt") {
                ActionButton(title: "Computer settings…", symbol: "slider.horizontal.3", role: .ghost, size: .compact, action: onOpenSettings)
                    .help("Network mode, hosts and ports")
            }
            .padding(.horizontal, WorkspaceMetrics.gutter)
            WorkspaceSpanNotices(span: span)
            if WorkspaceRecordState.blocks(span) {
                WorkspaceRecordState(store: store, computerId: computerId, span: span)
                    .padding(.horizontal, WorkspaceMetrics.gutter)
            } else if reached.isEmpty {
                if span.gapCount == 0 && !span.isCut && span.receiptLeftOut == nil {
                    WorkspaceNotice(
                        symbol: "network",
                        text: scope.isLive ? "The record holds no host reached yet." : "The record holds no host reached in this receipt.")
                        .padding(.horizontal, WorkspaceMetrics.gutter)
                }
            } else {
                HostTable {
                    ForEach(reached, id: \.host) { item in
                        HostRow(host: item.host, tally: item.entry, mark: .reached) { EmptyView() }
                    }
                }
                .padding(.horizontal, WorkspaceMetrics.gutter)
            }
        }
    }
}

private struct WorkspaceModeOption: Hashable, Identifiable {
    let mode: NetworkMode
    var id: String { mode.rawValue }
}

// MARK: - Mode

private struct ModeSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let key = ActionKey.networkMode(computer: computer.id)
        let busy = store.actions[key] != nil
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Network mode", color: onGlass ? palette.ink2 : nil)
            HStack(spacing: 10) {
                // The control shows the engine's mode: a change shows once the engine made it.
                SlidingControl(
                    options: NetworkMode.allCases.map(WorkspaceModeOption.init(mode:)),
                    selection: Binding(
                        get: { WorkspaceModeOption(mode: computer.networkMode) },
                        set: { option in
                            guard option.mode != computer.networkMode, !busy else { return }
                            store.submit(.setNetworkMode(computer: computer.id, mode: option.mode), history: history)
                        }),
                    title: { $0.mode.title }
                )
                .disabled(!store.connectionState.isLive)
                .accessibilityLabel("Network mode")
                if busy { BusySpinner(size: 11, color: palette.ink2) }
                Text(computer.networkMode.summary)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            if let problem = store.lastProblem(key) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
            }
        }
    }
}

// MARK: - Allowed hosts

private struct AllowedHostsSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var newHost = ""
    /// The host this form sent, until the field is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        // The computer's row in the engine's state, which every change of its list updates; the
        // lists read on their own are read once and can lag behind it.
        let allowed = computer.hosts
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Allowed hosts", color: onGlass ? palette.ink2 : nil) {
                if lists?.isLoading == true { BusySpinner(size: 10, color: onGlass ? palette.ink2 : palette.ink3) }
            }
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Host, like api.github.com", text: $newHost, compact: true, monospaced: true, onSubmit: allow)
                    .frame(maxWidth: 320)
                ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: busy, action: allow)
                    .disabled(trimmed.isEmpty || !store.connectionState.isLive)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
            if allowed.isEmpty {
                WorkspaceNotice(
                    symbol: "list.bullet",
                    text: computer.networkMode == .limited ? "No host is allowed: the computer reaches nothing." : "No host is listed.")
            } else {
                HostTable {
                    ForEach(allowed.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: nil, mark: .allowed, problem: store.lastProblem(.host(computer: computer.id, host: host))) {
                            RevokeButton(store: store, computer: computer, host: host)
                        }
                    }
                }
            }
        }
        // The field is cleared once the host is allowed, and only if it still holds that host;
        // on a refusal it keeps the text.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done, case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
                  case .host(_, let host) = ended.key
            else { return }
            if trimmed == host { newHost = "" }
            mine = nil
        }
        .onChange(of: newHost) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private var trimmed: String { newHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Busy while this form's host is being allowed, or the host typed is being changed.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || store.actions[.host(computer: computer.id, host: trimmed)] != nil
    }

    private func allow() {
        guard !busy, !trimmed.isEmpty else { return }
        mine.record(store.submit(.allowHost(computer: computer.id, host: trimmed), history: store.projection?.history))
    }
}

/// Revokes one allowed host. Busy while any change of that host is under way; why the last one
/// was not done is said on the host's row.
private struct RevokeButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    var body: some View {
        let key = ActionKey.host(computer: computer.id, host: host)
        let history = store.projection?.history
        ActionButton(title: "Revoke", role: .ghost, size: .compact, isBusy: store.actions[key] != nil) {
            store.submit(.revokeHost(computer: computer.id, host: host), history: history)
        }
        .disabled(!store.connectionState.isLive)
    }
}

/// Allows a host that was seen or denied. Busy while any change of that host is under way; why
/// the last one was not done is said on the host's row.
private struct QuickAllowButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    var body: some View {
        let key = ActionKey.host(computer: computer.id, host: host)
        let history = store.projection?.history
        ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: store.actions[key] != nil) {
            store.submit(.allowHost(computer: computer.id, host: host), history: history)
        }
        .disabled(!store.connectionState.isLive)
    }
}

// MARK: - Seen and denied

private struct SeenHostsSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        let allowed = Set(computer.hosts)
        let denied = (lists?.value?.denied ?? []).filter { !allowed.contains($0) }
        let seen = (lists?.value?.seen ?? []).filter { !allowed.contains($0) && !denied.contains($0) }
        VStack(alignment: .leading, spacing: 8) {
            // Read when the sheet opens and when the lists change, not as each host is tried:
            // it is read again here, never shown as the engine's now.
            SectionHeader(title: "Seen and denied", color: onGlass ? palette.ink2 : nil) {
                if lists?.isLoading == true {
                    BusySpinner(size: 10, color: onGlass ? palette.ink2 : palette.ink3)
                } else if lists?.value != nil, lists?.error == nil {
                    IconButton(symbol: "arrow.clockwise", title: "Read again", compact: true) {
                        Task { await store.loadHosts(computer: computer.id) }
                    }
                    .disabled(!store.connectionState.isLive)
                }
            }
            // A read that failed is said, even over the lists an older read left: those may no
            // longer stand.
            if let error = lists?.error {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
                ActionButton(title: "Try again", role: .secondary, size: .compact) {
                    Task { await store.loadHosts(computer: computer.id) }
                }
                .disabled(!store.connectionState.isLive || lists?.isLoading == true)
            }
            if let reason = lists?.unsupportedReason {
                WorkspaceNotice(symbol: "info.circle", text: reason)
            } else if lists?.value == nil, lists?.error != nil {
                EmptyView()
            } else if lists?.value == nil {
                if store.connectionState.isLive {
                    WorkspaceLoadingLine(text: "Reading the hosts")
                } else {
                    WorkspaceNotice(symbol: "bolt.horizontal", text: store.connectionState.userMessage)
                }
            } else if denied.isEmpty && seen.isEmpty {
                WorkspaceNotice(symbol: "network", text: "No other host was seen.")
            } else {
                HostTable {
                    ForEach(denied.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: nil, mark: .denied, problem: store.lastProblem(.host(computer: computer.id, host: host))) {
                            QuickAllowButton(store: store, computer: computer, host: host)
                        }
                    }
                    ForEach(seen.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: nil, mark: .seen, problem: store.lastProblem(.host(computer: computer.id, host: host))) {
                            QuickAllowButton(store: store, computer: computer, host: host)
                        }
                    }
                }
            }
        }
    }
}

/// Rows of hosts on one surface.
private struct HostTable<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Surface(level: .plane, radius: Metrics.Radius.inset) {
            VStack(spacing: 0) { content }
                .padding(.vertical, 4)
        }
    }
}

private struct HostRow<Trailing: View>: View {
    /// What the row says of the host. Only `allowed` carries the check, and only for a host on
    /// the current allowed list.
    enum Mark { case allowed, seen, denied, reached }

    let host: String
    let tally: HostTally.Entry?
    let mark: Mark
    /// Why the last change of the host was not done, said under the row.
    var problem: String?
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            line
            if let problem {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
                    .padding(.leading, 18)
            }
        }
    }

    private var line: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(symbolColor)
                .frame(width: 14)
                .help(help)
                .accessibilityLabel(help)
            Text(host)
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            switch mark {
            case .denied: StatusBadge(text: "Denied", tone: .alert, mono: false)
            case .seen: StatusBadge(text: "Seen", tone: .attention, mono: false)
            case .reached, .allowed: EmptyView()
            }
            Spacer(minLength: 8)
            if let tally {
                Text(verbatim: tally.count == 1 ? "1 time" : "\(tally.count) times")
                    .font(.silo(.small))
                    .monospacedDigit()
                    .foregroundStyle(palette.ink2)
                Text(verbatim: "↑\(WorkspaceFormat.bytes(tally.bytesOut)) ↓\(WorkspaceFormat.bytes(tally.bytesIn))")
                    .font(.siloMono(.small))
                    .foregroundStyle(palette.ink2)
                    .help("Sent and received, from the record")
            }
            trailing
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 30)
    }

    private var symbol: String {
        switch mark {
        case .allowed: "checkmark.circle"
        case .denied: "xmark.circle"
        case .seen: "eye"
        case .reached: "arrow.up.right"
        }
    }

    private var symbolColor: Color {
        switch mark {
        case .denied: palette.crimson
        case .seen: palette.amber
        // `ink3` holds its contrast only on an opaque surface; on glass it takes `ink2`.
        case .allowed, .reached: onGlass ? palette.ink2 : palette.ink3
        }
    }

    private var help: String {
        switch mark {
        case .allowed: "Allowed now"
        case .denied: "Tried and denied"
        case .seen: "Seen, not allowed"
        case .reached: "Reached, from the record"
        }
    }
}

// MARK: - Ports

private struct PortKindOption: Hashable, Identifiable {
    let kind: PortKind
    var id: String { kind.rawValue }
}

private struct PortsSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var guestPort = ""
    @State private var kind: PortKindOption = PortKindOption(kind: .forward)
    /// The port this form opened, until the field is edited again.
    @State private var mine: Submission?
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let ports = (store.projection?.ports ?? []).filter { $0.computer == computer.id }.sorted { $0.guestPort < $1.guestPort }
        let sent = store.sent(mine)
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Ports", color: onGlass ? palette.ink2 : nil)
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Port in the computer", text: $guestPort, compact: true, monospaced: true, onSubmit: open)
                    .frame(width: 168)
                SlidingControl(
                    options: [PortKindOption(kind: .forward), PortKindOption(kind: .oneshotCallback)],
                    selection: $kind, title: { $0.kind.workspaceTitle }, compact: true)
                ActionButton(title: "Open port", role: .secondary, size: .compact, isBusy: busy, action: open)
                    .disabled(port == nil || !store.connectionState.isLive)
            }
            if let text = sent?.text {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: text, tone: .alert)
            }
            if ports.isEmpty {
                WorkspaceNotice(symbol: "point.3.connected.trianglepath.dotted", text: "No port is open.")
            } else {
                Surface(level: .plane, radius: Metrics.Radius.inset) {
                    VStack(spacing: 0) {
                        ForEach(ports, id: \.id) { row in
                            PortRowView(store: store, row: row)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        // The field is cleared once the port is open, and only if it still holds that port; on
        // a refusal it keeps the number.
        .onChange(of: sent?.isDone == true) { _, done in
            guard done, case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
                  case .newPort(let c, let sentPort) = ended.key
            else { return }
            // The field still holds the port and kind that were opened.
            let opened = store.projection?.ports.first { $0.computer == c && $0.guestPort == sentPort }
            if port == sentPort, opened?.kind == kind.kind { guestPort = "" }
            mine = nil
        }
        .onChange(of: guestPort) { if store.sent(mine)?.isBusy != true { mine = nil } }
        .onChange(of: kind) { if store.sent(mine)?.isBusy != true { mine = nil } }
    }

    private var port: UInt16? {
        guard let value = UInt16(guestPort.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return value
    }

    /// Busy while this form's port is being opened, or the port typed is.
    private var busy: Bool {
        store.sent(mine)?.isBusy == true || port.map { store.actions[.newPort(computer: computer.id, guestPort: $0)] != nil } == true
    }

    private func open() {
        guard !busy, let port else { return }
        mine.record(store.submit(
            .openPort(computer: computer.id, guestPort: port, kind: kind.kind), history: store.projection?.history))
    }
}

/// One open port. Busy while it closes; why the last close was not done is said under it.
private struct PortRowView: View {
    let store: SiloStore
    let row: PortRow

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let key = ActionKey.port(row.id)
        let history = store.projection?.history
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: "\(row.guestPort)")
                    .font(.siloMono(.body, weight: .medium))
                    .foregroundStyle(palette.ink)
                Image(systemName: "arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(onGlass ? palette.ink2 : palette.ink3)
                    .accessibilityHidden(true)
                Text(verbatim: "localhost:\(row.hostPort)")
                    .font(.siloMono(.body))
                    .foregroundStyle(palette.ink)
                    .textSelection(.enabled)
                StatusBadge(text: row.kind.workspaceTitle, mono: false)
                StatusBadge(text: row.state.workspaceTitle, tone: row.state == .open ? .positive : .neutral, mono: false)
                Spacer(minLength: 8)
                ActionButton(
                    title: "Close", role: .ghost, size: .compact, isBusy: store.actions[key] != nil || row.state == .closing
                ) {
                    store.submit(.closePort(port: row.id), history: history)
                }
                .disabled(!store.connectionState.isLive)
            }
            .frame(minHeight: 30)
            if let problem = store.lastProblem(key) {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: problem, tone: .alert)
            }
        }
        .padding(.horizontal, 10)
        .accessibilityElement(children: .combine)
    }
}

extension PortKind {
    var workspaceTitle: String {
        switch self {
        case .forward: "Forward"
        case .oneshotCallback: "One-shot callback"
        }
    }
}

extension PortState {
    var workspaceTitle: String {
        switch self {
        case .opening: "Opening"
        case .open: "Open"
        case .closing: "Closing"
        }
    }
}
