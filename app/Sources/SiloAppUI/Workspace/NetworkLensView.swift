import SiloAppCore
import SiloClient
import SwiftUI

/// The hosts the record says the computer reached in the span shown, from its `host_reached`
/// facts, each with what the computer's boundary says of it now. The boundary itself (network
/// mode, allowed hosts, ports) is the computer's configuration, not something the record saw: it
/// is set in `ComputerSettingsSheet`, which the lens opens.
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
        // The allowed and denied lists mark each host reached with where it stands now.
        .task(id: WorkspaceReload(id: computerId, store: store)) {
            guard store.connectionState.isLive else { return }
            await store.loadHosts(computer: computerId)
        }
    }
}

// MARK: - Computer settings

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
                // What the sheet holds is the engine's now only while the engine is connected;
                // otherwise it is what was last read.
                if store.connectionState.isLive {
                    StatusBadge(text: "Now", tone: .positive, mono: false)
                        .help("As the engine has it now")
                } else {
                    StatusBadge(text: "Offline", tone: .neutral, mono: false)
                        .help("Last read from the engine")
                }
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

    @State private var sending = WorkspaceSending()
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let busy = sending.isBusy(store) || WorkspaceActions.isPending(store, .setMode, computer: computer.id)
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
                            WorkspaceSending.run(.setNetworkMode(computer: computer.id, mode: option.mode), store: store, state: $sending)
                        }),
                    title: { $0.mode.title }
                )
                .accessibilityLabel("Network mode")
                if busy { BusySpinner(size: 11, color: palette.ink2) }
                Text(computer.networkMode.summary)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
        }
    }
}

// MARK: - Allowed hosts

private struct AllowedHostsSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var newHost = ""
    @State private var sentHost = ""
    @State private var sending = WorkspaceSending()
    @State private var refusal: String?
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        // The computer's row in the engine's state, which every change of its list updates; the
        // lists read on their own are read once and can lag behind it.
        let allowed = computer.hosts
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Allowed hosts", color: onGlass ? palette.ink2 : nil) {
                if lists?.isLoading == true { BusySpinner(size: 10, color: onGlass ? palette.ink2 : palette.ink3) }
            }
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Host, like api.github.com", text: $newHost, compact: true, monospaced: true, onSubmit: allow)
                    .frame(maxWidth: 320)
                ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: sending.isBusy(store), action: allow)
                    .disabled(trimmed.isEmpty)
            }
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
            }
            if allowed.isEmpty {
                WorkspaceNotice(
                    symbol: "list.bullet",
                    text: computer.networkMode == .limited ? "No host is allowed: the computer reaches nothing." : "No host is listed.")
            } else {
                HostTable {
                    ForEach(allowed.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: nil, mark: .allowed) {
                            RevokeButton(store: store, computer: computer, host: host)
                        }
                    }
                }
            }
        }
        // The field is cleared only once the host is allowed; on a refusal it keeps the text.
        .onWorkspaceSendEnd($sending, store: store, reached: {
            (store.hostsByComputer[computer.id]?.value?.allowed ?? []).contains(sentHost)
                || (store.projection?.computer(computer.id)?.hosts ?? []).contains(sentHost)
        }) { result in
            if result.succeeded {
                if newHost.trimmingCharacters(in: .whitespacesAndNewlines) == sentHost { newHost = "" }
            } else {
                refusal = result.refusal
            }
        }
    }

    private var trimmed: String { newHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func allow() {
        guard !trimmed.isEmpty, !sending.isBusy(store) else { return }
        refusal = nil
        sentHost = trimmed
        let host = trimmed
        WorkspaceSending.run(.allowHost(computer: computer.id, host: host), store: store, state: $sending) {
            (store.hostsByComputer[computer.id]?.value?.allowed ?? []).contains(host)
                || (store.projection?.computer(computer.id)?.hosts ?? []).contains(host)
        }
    }
}

private struct RevokeButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    @State private var sending = WorkspaceSending()

    var body: some View {
        let pending = WorkspaceActions.isPending(store, .revokeHost, computer: computer.id, subject: host)
        ActionButton(title: "Revoke", role: .ghost, size: .compact, isBusy: sending.isBusy(store) || pending) {
            WorkspaceSending.run(.revokeHost(computer: computer.id, host: host), store: store, state: $sending)
        }
    }
}

private struct QuickAllowButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    @State private var sending = WorkspaceSending()

    var body: some View {
        let pending = WorkspaceActions.isPending(store, .allowHost, computer: computer.id, subject: host)
        ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: sending.isBusy(store) || pending) {
            WorkspaceSending.run(.allowHost(computer: computer.id, host: host), store: store, state: $sending)
        }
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
            SectionHeader("Seen and denied", color: onGlass ? palette.ink2 : nil)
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
                        HostRow(host: host, tally: nil, mark: .denied) {
                            QuickAllowButton(store: store, computer: computer, host: host)
                        }
                    }
                    ForEach(seen.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: nil, mark: .seen) {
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
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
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
    @State private var sentPort: UInt16?
    @State private var kind: PortKindOption = PortKindOption(kind: .forward)
    @State private var sending = WorkspaceSending()
    @State private var refusal: String?
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
        let ports = (store.projection?.ports ?? []).filter { $0.computer == computer.id }.sorted { $0.guestPort < $1.guestPort }
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Ports", color: onGlass ? palette.ink2 : nil)
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Port in the computer", text: $guestPort, compact: true, monospaced: true, onSubmit: open)
                    .frame(width: 168)
                SlidingControl(
                    options: [PortKindOption(kind: .forward), PortKindOption(kind: .oneshotCallback)],
                    selection: $kind, title: { $0.kind.workspaceTitle }, compact: true)
                ActionButton(title: "Open port", role: .secondary, size: .compact, isBusy: sending.isBusy(store), action: open)
                    .disabled(port == nil)
            }
            if let refusal {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: refusal, tone: .alert)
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
        // The field is cleared only once the port shows; on a refusal it keeps the number.
        .onWorkspaceSendEnd($sending, store: store, reached: {
            (store.projection?.ports ?? []).contains { $0.computer == computer.id && $0.guestPort == sentPort }
        }) { result in
            if result.succeeded {
                if port == sentPort { guestPort = "" }
            } else {
                refusal = result.refusal
            }
        }
    }

    private var port: UInt16? {
        guard let value = UInt16(guestPort.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return value
    }

    private func open() {
        guard let port, !sending.isBusy(store) else { return }
        refusal = nil
        sentPort = port
        WorkspaceSending.run(.openPort(computer: computer.id, guestPort: port, kind: kind.kind), store: store, state: $sending) {
            (store.projection?.ports ?? []).contains { $0.computer == computer.id && $0.guestPort == port }
        }
    }
}

private struct PortRowView: View {
    let store: SiloStore
    let row: PortRow

    @State private var sending = WorkspaceSending()
    @Environment(\.palette) private var palette
    @Environment(\.workspaceOnGlass) private var onGlass

    var body: some View {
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
            ActionButton(title: "Close", role: .ghost, size: .compact, isBusy: sending.isBusy(store) || row.state == .closing) {
                WorkspaceSending.run(.closePort(port: row.id), store: store, state: $sending)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 30)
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
