import SiloAppCore
import SiloClient
import SwiftUI

/// What crosses the computer's boundary: its network mode, the hosts it may reach, the hosts it
/// tried, and its ports. Counts of hosts reached come from the record's `host_reached` facts in
/// the span shown.
struct NetworkLensView: View {
    let store: SiloStore
    let computerId: UInt64
    let scope: ComputerScope

    @Environment(\.palette) private var palette

    var body: some View {
        Group {
            if let computer = store.projection?.computer(computerId) {
                let window = WorkspaceScoping.window(store: store, computer: computerId, scope: scope)
                let reached = HostTally.of(WorkspaceScoping.lines(store: store, computer: computerId, window: window))
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        ModeSection(store: store, computer: computer)
                        AllowedHostsSection(store: store, computer: computer, reached: reached)
                        SeenHostsSection(store: store, computer: computer, reached: reached, scope: scope, window: window)
                        PortsSection(store: store, computer: computer)
                    }
                    .padding(WorkspaceMetrics.gutter)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .background(palette.canvas)
        .task(id: computerId) { await store.loadHosts(computer: computerId) }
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
}

private struct WorkspaceModeOption: Hashable, Identifiable {
    let mode: NetworkMode
    var id: String { mode.rawValue }
}

// MARK: - Mode

private struct ModeSection: View {
    let store: SiloStore
    let computer: ComputerRow

    @State private var sending = false
    @Environment(\.palette) private var palette

    var body: some View {
        let busy = sending || WorkspaceActions.isPending(store, .setMode, computer: computer.id)
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Network mode")
            HStack(spacing: 10) {
                // The control shows the engine's mode: a change shows once the engine made it.
                SlidingControl(
                    options: NetworkMode.allCases.map(WorkspaceModeOption.init(mode:)),
                    selection: Binding(
                        get: { WorkspaceModeOption(mode: computer.networkMode) },
                        set: { option in
                            guard option.mode != computer.networkMode, !busy else { return }
                            sending = true
                            Task {
                                _ = await WorkspaceActions.send(.setNetworkMode(computer: computer.id, mode: option.mode), store: store)
                                sending = false
                            }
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
    let reached: HostTally

    @State private var newHost = ""
    @State private var sending = false
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        let allowed = lists?.value?.allowed ?? computer.hosts
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Allowed hosts") {
                if lists?.isLoading == true { BusySpinner(size: 10, color: palette.ink3) }
            }
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Host, like api.github.com", text: $newHost, compact: true, monospaced: true, onSubmit: allow)
                    .frame(maxWidth: 320)
                ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: sending, action: allow)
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
                        HostRow(host: host, tally: reached.byHost[host], tint: nil) {
                            RevokeButton(store: store, computer: computer, host: host)
                        }
                    }
                }
            }
        }
    }

    private var trimmed: String { newHost.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func allow() {
        guard !trimmed.isEmpty, !sending else { return }
        sending = true
        refusal = nil
        let host = trimmed
        Task {
            let answer = await WorkspaceActions.send(.allowHost(computer: computer.id, host: host), store: store)
            sending = false
            if let answer { refusal = answer } else { newHost = "" }
        }
    }
}

private struct RevokeButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    @State private var sending = false

    var body: some View {
        let pending = store.pendingActions.contains {
            $0.summary.kind == .revokeHost && $0.summary.computer == computer.id && $0.summary.subject == host
        }
        ActionButton(title: "Revoke", role: .ghost, size: .compact, isBusy: sending || pending) {
            sending = true
            Task {
                _ = await WorkspaceActions.send(.revokeHost(computer: computer.id, host: host), store: store)
                sending = false
            }
        }
    }
}

private struct QuickAllowButton: View {
    let store: SiloStore
    let computer: ComputerRow
    let host: String

    @State private var sending = false

    var body: some View {
        let pending = store.pendingActions.contains {
            $0.summary.kind == .allowHost && $0.summary.computer == computer.id && $0.summary.subject == host
        }
        ActionButton(title: "Allow", role: .amber, size: .compact, isBusy: sending || pending) {
            sending = true
            Task {
                _ = await WorkspaceActions.send(.allowHost(computer: computer.id, host: host), store: store)
                sending = false
            }
        }
    }
}

// MARK: - Seen and denied

private struct SeenHostsSection: View {
    let store: SiloStore
    let computer: ComputerRow
    let reached: HostTally
    let scope: ComputerScope
    let window: WorkspaceWindow

    @Environment(\.palette) private var palette

    var body: some View {
        let lists = store.hostsByComputer[computer.id]
        let allowed = Set(lists?.value?.allowed ?? computer.hosts)
        let denied = lists?.value?.denied ?? []
        let seen = (lists?.value?.seen ?? []).filter { !allowed.contains($0) && !denied.contains($0) }
        // Hosts the record says were reached in this span that no list names.
        let listed = allowed.union(denied).union(seen)
        let onlyInRecord = reached.byHost.keys.filter { !listed.contains($0) }.sorted()
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Seen and denied") {
                if !scope.isLive {
                    Text(window.isResolved ? "Counts from this receipt" : "Reading the times of this receipt")
                        .font(.silo(.caption))
                        .foregroundStyle(palette.amberText)
                }
            }
            if let reason = lists?.unsupportedReason {
                WorkspaceNotice(symbol: "info.circle", text: reason)
            } else if let error = lists?.error, lists?.value == nil {
                WorkspaceNotice(symbol: "exclamationmark.triangle", text: error.userMessage, tone: .alert)
            } else if lists?.value == nil {
                WorkspaceLoadingLine(text: "Reading the hosts")
            } else if denied.isEmpty && seen.isEmpty && onlyInRecord.isEmpty {
                WorkspaceNotice(symbol: "network", text: "No other host was seen.")
            } else {
                HostTable {
                    ForEach(denied.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: reached.byHost[host], tint: .denied) {
                            QuickAllowButton(store: store, computer: computer, host: host)
                        }
                    }
                    ForEach(seen.sorted(), id: \.self) { host in
                        HostRow(host: host, tally: reached.byHost[host], tint: .seen) {
                            QuickAllowButton(store: store, computer: computer, host: host)
                        }
                    }
                    ForEach(onlyInRecord, id: \.self) { host in
                        HostRow(host: host, tally: reached.byHost[host], tint: nil) { EmptyView() }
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
    enum Tint { case seen, denied }

    let host: String
    let tally: HostTally.Entry?
    let tint: Tint?
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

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
            if let tint {
                StatusBadge(text: tint == .denied ? "Denied" : "Seen", tone: tint == .denied ? .alert : .attention, mono: false)
            }
            Spacer(minLength: 8)
            if let tally {
                Text(tally.count == 1 ? "1 time" : "\(tally.count) times")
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
        switch tint {
        case .denied: "xmark.circle"
        case .seen: "eye"
        case nil: "checkmark.circle"
        }
    }

    private var symbolColor: Color {
        switch tint {
        case .denied: palette.crimson
        case .seen: palette.amber
        case nil: palette.ink3
        }
    }

    private var help: String {
        switch tint {
        case .denied: "Tried and denied"
        case .seen: "Seen, not allowed"
        case nil: tally == nil ? "Allowed" : "Reached"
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
    @State private var sending = false
    @State private var refusal: String?
    @Environment(\.palette) private var palette

    var body: some View {
        let ports = (store.projection?.ports ?? []).filter { $0.computer == computer.id }.sorted { $0.guestPort < $1.guestPort }
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader("Ports")
            HStack(spacing: 6) {
                SiloTextField(placeholder: "Port in the computer", text: $guestPort, compact: true, monospaced: true, onSubmit: open)
                    .frame(width: 168)
                SlidingControl(
                    options: [PortKindOption(kind: .forward), PortKindOption(kind: .oneshotCallback)],
                    selection: $kind, title: { $0.kind.workspaceTitle }, compact: true)
                ActionButton(title: "Open port", role: .secondary, size: .compact, isBusy: sending, action: open)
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
    }

    private var port: UInt16? {
        guard let value = UInt16(guestPort.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        return value
    }

    private func open() {
        guard let port, !sending else { return }
        sending = true
        refusal = nil
        Task {
            let answer = await WorkspaceActions.send(.openPort(computer: computer.id, guestPort: port, kind: kind.kind), store: store)
            sending = false
            if let answer { refusal = answer } else { guestPort = "" }
        }
    }
}

private struct PortRowView: View {
    let store: SiloStore
    let row: PortRow

    @State private var sending = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(row.guestPort)")
                .font(.siloMono(.body, weight: .medium))
                .foregroundStyle(palette.ink)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            Text(verbatim: "localhost:\(row.hostPort)")
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink)
                .textSelection(.enabled)
            StatusBadge(text: row.kind.workspaceTitle, mono: false)
            StatusBadge(text: row.state.workspaceTitle, tone: row.state == .open ? .positive : .neutral, mono: false)
            Spacer(minLength: 8)
            ActionButton(title: "Close", role: .ghost, size: .compact, isBusy: sending || row.state == .closing) {
                sending = true
                Task {
                    _ = await WorkspaceActions.send(.closePort(port: row.id), store: store)
                    sending = false
                }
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
