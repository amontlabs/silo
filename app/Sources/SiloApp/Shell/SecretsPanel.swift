import SiloAppCore
import SiloClient
import SwiftUI

// A secret's value is typed only into `SecureSecretField` and leaves it only as `SecretBytes`,
// straight into the action that sends it. No view of this file holds it in a `String`, in
// `@State` or in a notice; what a computer is shown is its placeholder, `silo-secret-<id>`.

/// Secrets, as a panel over the window: each secret with the hosts it may be sent to and the
/// computers it is attached to, a way to attach, detach and delete it, and a form to add one.
struct SecretsPanel: View {
    let store: SiloStore
    let onClose: @MainActor () -> Void

    @State private var secretHandle = SecretInputHandle()
    @State private var adding = false
    @State private var newName = ""
    @State private var hostDraft = ""
    @State private var hosts: [String] = []
    @State private var addProblem: String?
    @State private var sendingAdd = false
    /// The name of the secret sent, until the engine's state holds it.
    @State private var awaitingName: String?
    @FocusState private var panelFocused: Bool

    @Environment(\.palette) private var palette

    private static let width: CGFloat = 640
    private static let listHeight: CGFloat = 420

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canAdd: Bool {
        !trimmedName.isEmpty && !(hosts.isEmpty && Self.splitHosts(hostDraft).isEmpty) && !secretHandle.isEmpty
            && !sendingAdd
    }

    var body: some View {
        let secrets = store.projection?.secrets ?? []

        FloatingPanelLayer(width: Self.width, onDismiss: close) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(title: "Secrets", onClose: close) {
                    IconButton(symbol: "plus", title: "Add secret", isOn: adding) {
                        if adding { cancelAdd() } else { startAdd() }
                    }
                }
                Hairline()
                if adding {
                    addForm
                    Hairline()
                }
                if secrets.isEmpty {
                    if !adding { emptyState }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(secrets.enumerated()), id: \.element.id) { index, secret in
                                if index > 0 { Hairline().padding(.horizontal, 16) }
                                SecretRowView(store: store, secret: secret)
                            }
                        }
                    }
                    .scrollIndicators(.automatic)
                    .frame(maxHeight: Self.listHeight)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .background(alignment: .topLeading) {
                KeyFocusSink(focus: $panelFocused)
            }
            .onKeyPress(.escape) {
                close()
                return .handled
            }
        }
        .onExitCommand { close() }
        .onAppear {
            panelFocused = true
            secretHandle.onSubmit = { addSecret() }
        }
        .onDisappear {
            secretHandle.onSubmit = nil
            secretHandle.clear()
        }
        .onChange(of: store.projection?.secrets) { _, _ in
            finishAddIfShown()
        }
        .siloAnimation(Motion.select, value: adding)
    }

    // MARK: Parts

    private var emptyState: some View {
        HStack(spacing: 12) {
            Text("No secrets yet.")
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            ActionButton(title: "Add secret", symbol: "plus", size: .compact) { startAdd() }
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                field("Name") {
                    SiloTextField(placeholder: "github", text: $newName, monospaced: true, focusOnAppear: true)
                }
                field("Value") {
                    SecureSecretField(handle: secretHandle, placeholder: "Paste or type the value")
                }
            }
            field("Allowed hosts") {
                VStack(alignment: .leading, spacing: 6) {
                    SiloTextField(
                        placeholder: "api.github.com", text: $hostDraft, monospaced: true,
                        onSubmit: commitHostDraft)
                    .onChange(of: hostDraft) { _, draft in
                        if draft.contains(where: { $0 == "," || $0 == "\n" || $0 == " " }) { commitHostDraft() }
                    }
                    if !hosts.isEmpty {
                        FlowLayout(spacing: 4) {
                            ForEach(hosts, id: \.self) { host in
                                HostChip(host: host) { hosts.removeAll { $0 == host } }
                            }
                        }
                    }
                }
            }
            if let addProblem {
                Text(addProblem)
                    .font(.silo(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", size: .compact) { cancelAdd() }
                ActionButton(title: "Add secret", role: .primary, size: .compact, isBusy: sendingAdd || awaitingName != nil) {
                    addSecret()
                }
                .disabled(!canAdd && !(sendingAdd || awaitingName != nil))
            }
        }
        .padding(16)
        .background(palette.plane)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(title)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Actions

    private func startAdd() {
        addProblem = nil
        adding = true
    }

    private func cancelAdd() {
        secretHandle.clear()
        adding = false
        newName = ""
        hostDraft = ""
        hosts = []
        addProblem = nil
        awaitingName = nil
        panelFocused = true
    }

    private func close() {
        secretHandle.clear()
        onClose()
    }

    /// Hosts are typed one after the other, split by commas, spaces or new lines.
    static func splitHosts(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
    }

    private func commitHostDraft() {
        for host in Self.splitHosts(hostDraft) where !hosts.contains(host) {
            hosts.append(host)
        }
        hostDraft = ""
    }

    private func addSecret() {
        commitHostDraft()
        let name = trimmedName
        guard !name.isEmpty, !hosts.isEmpty, !sendingAdd, awaitingName == nil else { return }
        guard let secretBytes = secretHandle.takeSecretBytesAndClear() else { return }
        addProblem = nil
        sendingAdd = true
        awaitingName = name
        let allowedHosts = hosts
        Task {
            let refused = await store.performShowingProblem(
                .addSecret(name: name, allowedHosts: allowedHosts, value: secretBytes))
            sendingAdd = false
            if let refused {
                awaitingName = nil
                addProblem = refused
            } else {
                finishAddIfShown()
            }
        }
    }

    /// Closes the form once the engine's state holds the secret that was sent.
    private func finishAddIfShown() {
        guard let awaitingName, !sendingAdd,
              store.projection?.secrets.contains(where: { $0.name == awaitingName }) ?? false
        else { return }
        cancelAdd()
    }
}

// MARK: - One secret

private struct SecretRowView: View {
    let store: SiloStore
    let secret: SecretRow

    @State private var attachTo: UInt64?
    @State private var envVar = ""
    @State private var problem: String?
    @State private var confirmingDelete = false
    @State private var deleting = false
    /// The engine accepted the delete; the secret goes once its state drops it.
    @State private var deleteAccepted = false
    @State private var attaching = false
    @State private var detaching: Set<UInt64> = []

    @Environment(\.palette) private var palette

    private var attachments: [AttachmentRow] {
        store.projection?.attachments.filter { $0.secret == secret.id } ?? []
    }

    var body: some View {
        let attached = Set(attachments.map(\.computer))
        let free = store.peerComputers.filter { !attached.contains($0.id) }

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "key.horizontal")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.ink2)
                    .accessibilityHidden(true)
                Text(secret.name)
                    .font(.siloMono(.body, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                PlaceholderButton(placeholder: "silo-secret-\(secret.id)")
                IconButton(symbol: "trash", title: "Delete secret", compact: true, isOn: confirmingDelete) {
                    confirmingDelete.toggle()
                }
                .disabled(deleteBusy)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Sent only to")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink3)
                    .fixedSize()
                FlowLayout(spacing: 4) {
                    ForEach(secret.hosts, id: \.self) { host in
                        StatusBadge(text: host)
                    }
                }
            }

            if !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(attachments, id: \.computer) { attachment in
                        attachmentRow(attachment)
                    }
                }
            }

            if !free.isEmpty {
                attachRow(free)
            }

            if confirmingDelete {
                deleteConfirmation
                    .transition(.opacity)
            }

            if let problem {
                Text(problem)
                    .font(.silo(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .siloAnimation(Motion.select, value: confirmingDelete)
        .onChange(of: free.map(\.id)) { _, ids in
            if let attachTo, !ids.contains(attachTo) { self.attachTo = nil }
        }
    }

    private func attachmentRow(_ attachment: AttachmentRow) -> some View {
        let computer = store.projection?.computer(attachment.computer)
        // A detach the engine accepted is still under way until its state drops the attachment.
        let busy = detaching.contains(attachment.computer)
            || store.isPending(.detachSecret, computer: attachment.computer)

        return HStack(spacing: 8) {
            if let computer {
                ComputerStatusMark(state: computer.state)
            }
            Text(computer?.name ?? "Computer \(attachment.computer)")
                .font(.silo(.small, weight: .medium))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(palette.ink3)
                .accessibilityHidden(true)
            Text(attachment.envVar)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            ActionButton(title: "Detach", size: .compact, isBusy: busy) {
                detach(computer: attachment.computer)
            }
        }
        .frame(height: Metrics.rowHeight + 4)
        .accessibilityElement(children: .contain)
    }

    private func attachRow(_ free: [ComputerRow]) -> some View {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)

        return HStack(alignment: .center, spacing: 8) {
            Text("Attach to")
                .font(.silo(.small))
                .foregroundStyle(palette.ink3)
                .fixedSize()
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(free, id: \.id) { computer in
                        FilterPill(title: computer.name, isSelected: attachTo == computer.id) {
                            attachTo = attachTo == computer.id ? nil : computer.id
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(maxWidth: .infinity, alignment: .leading)
            SiloTextField(placeholder: "GITHUB_TOKEN", text: $envVar, compact: true, monospaced: true) {
                attach()
            }
            .frame(width: 150)
            ActionButton(title: "Attach", size: .compact, isBusy: attaching) { attach() }
                .disabled((attachTo == nil || env.isEmpty) && !attaching)
        }
    }

    private var deleteConfirmation: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        return HStack(spacing: 8) {
            Text("Delete secret \(Text(secret.name).font(.siloMono(.small, weight: .semibold)))? This cannot be undone.")
                .font(.silo(.small))
                .foregroundStyle(palette.crimsonText)
                .lineLimit(2)
            Spacer(minLength: 8)
            ActionButton(title: "Cancel", size: .compact) { confirmingDelete = false }
                .disabled(deleteBusy)
            ActionButton(title: "Delete", role: .destructive, size: .compact, isBusy: deleteBusy) { delete() }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(shape.fill(palette.crimsonWash))
    }

    private var deleteBusy: Bool {
        deleting || deleteAccepted && store.isPending(.deleteSecret)
    }

    // MARK: Actions

    private func attach() {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let computer = attachTo, !env.isEmpty, !attaching else { return }
        problem = nil
        attaching = true
        let secretId = secret.id
        Task {
            let refused = await store.performShowingProblem(.attachSecret(secret: secretId, computer: computer, envVar: env))
            attaching = false
            if let refused {
                problem = refused
            } else {
                envVar = ""
                attachTo = nil
            }
        }
    }

    private func detach(computer: UInt64) {
        guard !detaching.contains(computer) else { return }
        problem = nil
        detaching.insert(computer)
        let secretId = secret.id
        Task {
            let refused = await store.performShowingProblem(.detachSecret(secret: secretId, computer: computer))
            detaching.remove(computer)
            if let refused { problem = refused }
        }
    }

    private func delete() {
        guard !deleteBusy else { return }
        problem = nil
        deleting = true
        deleteAccepted = false
        let secretId = secret.id
        Task {
            let refused = await store.performShowingProblem(.deleteSecret(secret: secretId))
            deleting = false
            if let refused {
                problem = refused
            } else {
                deleteAccepted = true
            }
        }
    }
}

// MARK: - Small parts

/// A secret's placeholder, which a click copies: what a computer sees in the value's place.
private struct PlaceholderButton: View {
    let placeholder: String

    @State private var copied = false
    @Environment(\.palette) private var palette

    var body: some View {
        Button {
            Clipboard.copy(placeholder)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.2))
                copied = false
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9, weight: .medium))
                    .frame(width: 10)
                    .accessibilityHidden(true)
                Text(placeholder)
                    .font(.siloMono(.small))
            }
        }
        .buttonStyle(ActionButtonStyle(role: .secondary, compact: true))
        .focusEffectDisabled()
        .help("Copy placeholder")
        .accessibilityLabel("Copy placeholder \(placeholder)")
        .accessibilityValue(copied ? "Copied" : "")
    }
}

/// A host of the add form, with a button that takes it out.
private struct HostChip: View {
    let host: String
    let onRemove: @MainActor () -> Void

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        HStack(spacing: 2) {
            Text(host)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
            Button {
                onRemove()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(palette.ink2)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove \(host)")
            .accessibilityLabel("Remove \(host)")
        }
        .padding(.leading, 6)
        .padding(.trailing, 2)
        .frame(height: 20)
        .background(shape.fill(palette.hover))
        .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
    }
}

/// Lays its views out in rows, starting a new row when the next view does not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2), anchor: .topLeading,
                    proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
