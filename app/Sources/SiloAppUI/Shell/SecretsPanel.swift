import SiloAppCore
import SiloClient
import SwiftUI

// A secret's value is typed only into `SecureSecretField` and leaves it only as `SecretBytes`,
// straight into the action that sends it. No view of this file holds it in a `String`, in
// `@State` or in a notice; what a computer is shown is its placeholder, `silo-secret-<id>`.
//
// Each button that sends an action stays busy for as long as the store holds an action under
// way on its key, its outcome unknown included, read from `SiloStore.actions`: a panel closed and
// opened again shows the same. The list changes only when the engine's state does
// (`app-shows-only-real-states`). Why the last action on a key was not done is said beside it.

/// Secrets, as a panel over the window: each secret with the hosts it may be sent to and the
/// computers it is attached to, a way to attach, detach and delete it, and a form to add one.
struct SecretsPanel: View {
    let store: SiloStore
    /// Closes this panel, and no other that opened since.
    let onClose: @MainActor () -> Void

    @State private var secretHandle = SecretInputHandle()
    /// The add form or one delete's confirmation, never both.
    @State private var mode = SecretsInlineMode.none
    @State private var newName = ""
    @State private var hostDraft = ""
    @State private var hosts: [String] = []
    /// The add the form sent, until the form is edited, cancelled or closed.
    @State private var mine: Submission?
    @State private var listHeight: CGFloat = 0
    @FocusState private var panelFocused: Bool

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let width: CGFloat = 640

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The form's own add is under way: what it sent stays as it was.
    private var sendingOwn: Bool {
        store.sent(mine)?.isBusy == true
    }

    /// Busy too while an add of the same name is under way, sent from a form that was cancelled
    /// or a panel that has closed since.
    private var addBusy: Bool {
        sendingOwn || store.actions[.newSecret(name: trimmedName)] != nil
    }

    private var canAdd: Bool {
        store.connectionState.isLive && !addBusy && !trimmedName.isEmpty
            && !(hosts.isEmpty && Self.splitHosts(hostDraft).isEmpty) && !secretHandle.isEmpty
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: SiloAccessibilityID.panelSecrets,
            accessibilityTitle: "Secrets"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(
                    title: "Secrets", closesOnEscape: mode == .none,
                    closeAccessibilityIdentifier: SiloAccessibilityID.panelSecretsClose, onClose: close
                ) {
                    IconButton(symbol: "plus", title: "Add secret", isOn: mode.isAdding) {
                        if mode.isAdding { cancelAdd() } else { startAdd() }
                    }
                    .disabled(store.projection == nil)
                    .accessibilityIdentifier(SiloAccessibilityID.panelSecretsAdd)
                }
                Hairline()
                if mode.isAdding {
                    addForm
                    Hairline()
                }
                content
            }
            .background(alignment: .topLeading) {
                KeyFocusSink(focus: $panelFocused)
            }
            .onKeyPress(.escape) {
                handleEscape()
                return .handled
            }
        }
        .onExitCommand { handleEscape() }
        .onAppear {
            panelFocused = true
            secretHandle.onSubmit = { addSecret() }
            AppKitTracerBridge.shared.notePanelMounted(.secrets, mounted: true)
        }
        .onDisappear {
            mine = nil
            secretHandle.onSubmit = nil
            secretHandle.clear()
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.secrets, mounted: false)
        }
        .onChange(of: panelFocused) { _, focused in
            AppTracer.shared.record(category: .focus, name: "focus.secretsPanel", fields: ["focused": String(focused)])
        }
        .onChange(of: store.projection?.secrets) { _, _ in
            mode.keepOnly(secrets: Set(store.projection?.secrets.map(\.id) ?? []))
        }
        .onChange(of: store.projection?.history) { _, _ in
            mode.historyChanged()
        }
        // Done once the state shown holds the secret: the form closes. Anything else leaves it
        // open with the name and hosts typed, and says why; the value left its field when it
        // was sent.
        .onChange(of: store.sent(mine)?.isDone == true) { _, done in
            if done { cancelAdd() }
        }
        // An edit of the form clears what it said of the add before.
        .onChange(of: newName) { if !sendingOwn { mine = nil } }
        .onChange(of: hosts) { if !sendingOwn { mine = nil } }
        .onChange(of: hostDraft) { if !sendingOwn { mine = nil } }
        .onChange(of: secretHandle.characterCount) { if !sendingOwn { mine = nil } }
        .siloAnimation(Motion.select, value: mode.isAdding)
    }

    // MARK: Parts

    @ViewBuilder
    private var content: some View {
        let secrets = store.projection?.secrets ?? []

        if store.projection == nil {
            // Before the engine's first state nothing is known, not even that there is none.
            HStack(spacing: 8) {
                BusySpinner(size: 11, color: palette.ink2)
                Text(store.connectionState.userMessage)
                    .font(.silo(.body))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(2)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
        } else if secrets.isEmpty {
            if !mode.isAdding { emptyState }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(secrets.enumerated()), id: \.element.id) { index, secret in
                        if index > 0 { Hairline().padding(.horizontal, 16) }
                        SecretRowView(
                            store: store, secret: secret, isConfirmingDelete: mode.confirmingDelete == secret.id,
                            onToggleDelete: { toggleDelete(secret.id) }, onCancelDelete: { mode.cancelDelete(of: secret.id) })
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    listHeight = height
                }
            }
            .scrollIndicators(.automatic)
            // As tall as the list, and shorter when the panel has no more room.
            .frame(maxHeight: listHeight)
        }
    }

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
                    SiloTextField(
                        placeholder: "github", text: $newName, monospaced: true, focusOnAppear: true,
                        accessibilityIdentifier: SiloAccessibilityID.panelSecretsNameField)
                }
                field("Value") {
                    SecureSecretField(
                        handle: secretHandle, placeholder: "Paste or type the value",
                        accessibilityIdentifier: SiloAccessibilityID.panelSecretsValueField)
                }
            }
            .disabled(sendingOwn)
            field("Allowed hosts") {
                VStack(alignment: .leading, spacing: 6) {
                    SiloTextField(
                        placeholder: "api.github.com", text: $hostDraft, monospaced: true,
                        accessibilityIdentifier: SiloAccessibilityID.panelSecretsHostsField, onSubmit: commitHostDraft)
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
            .disabled(sendingOwn)
            HStack(spacing: 8) {
                // What the add sent says first: why it was not done, or that its outcome is not
                // known yet, which asking to try again once connected would contradict.
                if let text = store.sent(mine)?.text {
                    Text(text)
                        .font(.silo(.small))
                        .foregroundStyle(palette.crimsonText)
                        .fixedSize(horizontal: false, vertical: true)
                } else if !store.connectionState.isLive {
                    // Checked before anything is taken from the field, so the value typed stays.
                    Text(store.connectionState.userMessage)
                        .font(.silo(.small))
                        .foregroundStyle(palette.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                ActionButton(title: "Cancel", size: .compact) { cancelAdd() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier(SiloAccessibilityID.panelSecretsCancelAdd)
                ActionButton(title: "Add secret", role: .primary, size: .compact, isBusy: addBusy) {
                    addSecret()
                }
                .disabled(!canAdd && !addBusy)
                .accessibilityIdentifier(SiloAccessibilityID.panelSecretsSubmitAdd)
            }
        }
        .padding(16)
        // Over the panel's glass a light tint sets the form apart; an opaque plane would block it out.
        .background(formOnGlass ? palette.hover : palette.plane)
    }

    private var formOnGlass: Bool {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // `ink3` holds its contrast only on an opaque surface; over the panel's glass the
            // headers take `ink2`.
            SectionHeader(title, color: formOnGlass ? palette.ink2 : nil)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Actions

    /// Escape closes what is open, a delete waiting for its confirmation or the add form, then
    /// the panel.
    private func handleEscape() {
        let step = mode.escape()
        switch step {
        case .cancelDelete: break
        case .cancelAdd: clearAddForm()
        case .close: close()
        }
        AppKitTracerBridge.shared.noteEscape("panel.escape.secrets", fields: ["step": step.rawValue])
    }

    /// Opens the add form, which closes a delete's confirmation.
    private func startAdd() {
        mode = .adding
        AppTracer.shared.record(category: .panel, name: "panel.secrets.startAdd")
    }

    private func cancelAdd() {
        mode.closeAdd()
        clearAddForm()
    }

    /// Asks to confirm the delete of secret `id`, or stops asking. The add form closes, and what
    /// was typed in it is wiped.
    private func toggleDelete(_ id: UInt64) {
        let wasAdding = mode.isAdding
        mode.toggleDelete(id)
        if wasAdding { clearAddForm() }
    }

    /// Empties the form. A secret already sent stays under way in the store; the form no longer
    /// follows it, and a new form with the same name is busy until it ends.
    private func clearAddForm() {
        mine = nil
        secretHandle.clear()
        newName = ""
        hostDraft = ""
        hosts = []
        panelFocused = true
        AppTracer.shared.record(category: .panel, name: "panel.secrets.cancelAdd")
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
        // Every check that can fail is made before the value leaves the field, the store's own
        // among them: a value is taken only to be sent.
        guard store.blocked(.newSecret(name: name)) == nil, !sendingOwn, !name.isEmpty, !hosts.isEmpty,
              !secretHandle.isEmpty, let value = secretHandle.takeSecretBytesAndClear()
        else { return }
        mine.record(store.submit(.addSecret(name: name, allowedHosts: hosts, value: value), history: store.projection?.history))
    }
}

// MARK: - What shows inline

/// What the Secrets panel shows inline, one at a time: nothing, the form to add a secret, or the
/// confirmation of one secret's delete. Opening one closes the other.
enum SecretsInlineMode: Equatable {
    case none
    case adding
    case confirmingDelete(UInt64)

    /// What Escape did, as the trace names it.
    enum EscapeStep: String {
        case cancelDelete, cancelAdd, close
    }

    var isAdding: Bool { self == .adding }

    /// The secret whose delete waits for a confirmation.
    var confirmingDelete: UInt64? {
        if case .confirmingDelete(let id) = self { return id }
        return nil
    }

    mutating func toggleAdd() {
        self = isAdding ? .none : .adding
    }

    mutating func closeAdd() {
        if isAdding { self = .none }
    }

    mutating func toggleDelete(_ id: UInt64) {
        self = confirmingDelete == id ? .none : .confirmingDelete(id)
    }

    mutating func cancelDelete(of id: UInt64) {
        if confirmingDelete == id { self = .none }
    }

    /// Closes what is open; with nothing open, Escape closes the panel.
    mutating func escape() -> EscapeStep {
        switch self {
        case .confirmingDelete:
            self = .none
            return .cancelDelete
        case .adding:
            self = .none
            return .cancelAdd
        case .none:
            return .close
        }
    }

    /// A confirmation goes with its secret.
    mutating func keepOnly(secrets: Set<UInt64>) {
        if let id = confirmingDelete, !secrets.contains(id) { self = .none }
    }

    /// A confirmation asked in another history is for a secret that may no longer be the same.
    mutating func historyChanged() {
        if confirmingDelete != nil { self = .none }
    }
}

// MARK: - One secret

private struct SecretRowView: View {
    let store: SiloStore
    let secret: SecretRow
    /// Whether this secret's delete waits for a confirmation.
    let isConfirmingDelete: Bool
    let onToggleDelete: @MainActor () -> Void
    let onCancelDelete: @MainActor () -> Void

    /// The computer picked to attach the secret to. The row stays across a new history whose
    /// secret has the same number, and its pick would name another computer there: it is read
    /// only in the history it was made in.
    @State private var attachTo = HistoryPick<UInt64>()
    @State private var envVar = ""

    @Environment(\.palette) private var palette

    private var attachments: [AttachmentRow] {
        store.projection?.attachments.filter { $0.secret == secret.id } ?? []
    }

    private var live: Bool { store.connectionState.isLive }
    private var deleteBusy: Bool { store.actions[.secret(secret.id)] != nil }

    /// Whether an attach or a detach of this secret to `computer` is under way.
    private func attachmentBusy(_ computer: UInt64) -> Bool {
        store.actions[.attachment(secret: secret.id, computer: computer)] != nil
    }

    /// The attach of this secret under way, to any computer: the attach row sends one at a time.
    private var attachBusy: Bool {
        store.actions.underWay.contains { action in
            guard action.kind == .attachSecret, case .attachment(let s, _) = action.key else { return false }
            return s == secret.id
        }
    }

    /// Why the last attach, detach or delete of this secret was not done.
    private var problem: String? {
        if let text = store.lastProblem(.secret(secret.id)) { return text }
        for computer in store.peerComputers.map(\.id) + attachments.map(\.computer) {
            if let text = store.lastProblem(.attachment(secret: secret.id, computer: computer)) { return text }
        }
        return nil
    }

    var body: some View {
        let attached = Set(attachments.map(\.computer))
        let free = store.peerComputers.filter { !attached.contains($0.id) }
        // The history this row is drawn in: what it picks and sends names things of it only.
        let history = store.projection?.history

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
                IconButton(symbol: "trash", title: "Delete secret", compact: true, isOn: isConfirmingDelete) {
                    onToggleDelete()
                }
                .disabled(deleteBusy || !live)
            }

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Sent only to")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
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
                        attachmentRow(attachment, history: history)
                    }
                }
            }

            if !free.isEmpty {
                attachRow(free, history: history)
            }

            if let problem {
                Text(problem)
                    .font(.silo(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isConfirmingDelete {
                deleteConfirmation(history: history)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .siloAnimation(Motion.select, value: isConfirmingDelete)
        .onChange(of: free.map(\.id)) { _, ids in
            // The picked computer is no longer free: the engine's state now shows it attached.
            if let picked = attachTo.value(in: history), !ids.contains(picked) {
                attachTo.set(nil, in: history)
                envVar = ""
            }
        }
    }

    private func attachmentRow(_ attachment: AttachmentRow, history: String?) -> some View {
        let computer = store.projection?.computer(attachment.computer)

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
                .foregroundStyle(palette.ink2)
                .accessibilityHidden(true)
            Text(attachment.envVar)
                .font(.siloMono(.small))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            ActionButton(title: "Detach", size: .compact, isBusy: attachmentBusy(attachment.computer)) {
                detach(computer: attachment.computer, history: history)
            }
            .disabled(!live && !attachmentBusy(attachment.computer))
        }
        .frame(height: Metrics.rowHeight + 4)
        .accessibilityElement(children: .contain)
    }

    private func attachRow(_ free: [ComputerRow], history: String?) -> some View {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        let picked = attachTo.value(in: history)

        return HStack(alignment: .center, spacing: 8) {
            Text("Attach to")
                .font(.silo(.small))
                .foregroundStyle(palette.ink2)
                .fixedSize()
            // The computers wrap onto more lines rather than hide past the edge.
            FlowLayout(spacing: 4) {
                ForEach(free, id: \.id) { computer in
                    FilterPill(title: computer.name, isSelected: picked == computer.id, truncates: true) {
                        attachTo.set(picked == computer.id ? nil : computer.id, in: history)
                    }
                    .help(computer.name)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(attachBusy)
            SiloTextField(placeholder: "GITHUB_TOKEN", text: $envVar, compact: true, monospaced: true) {
                attach(history: history)
            }
            .frame(width: 150)
            .disabled(attachBusy)
            ActionButton(title: "Attach", size: .compact, isBusy: attachBusy) { attach(history: history) }
                .disabled(!attachBusy && (picked == nil || env.isEmpty || !live))
        }
    }

    private func deleteConfirmation(history: String?) -> some View {
        let kind = UserAction.Kind.deleteSecret
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)
        let suffix = kind.consequence.map { " \($0)" } ?? ""

        return HStack(spacing: 8) {
            Text("Delete secret \(Text(secret.name).font(.siloMono(.small, weight: .semibold)))?\(suffix)")
                .font(.silo(.small))
                .foregroundStyle(palette.crimsonText)
                .lineLimit(2)
            Spacer(minLength: 8)
            ActionButton(title: "Cancel", size: .compact) { onCancelDelete() }
                .keyboardShortcut(isConfirmingDelete ? .cancelAction : nil)
                .disabled(deleteBusy)
            ActionButton(
                title: "Delete", role: kind.isDestructive ? .destructive : .primary, size: .compact, isBusy: deleteBusy
            ) { delete(history: history) }
                .disabled(!deleteBusy && !live)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(shape.fill(palette.crimsonWash))
    }

    // MARK: Actions

    /// Attaches the secret to the computer picked in `history`, the one the form was drawn in.
    /// The form keeps what was typed until the engine's state shows the attachment.
    private func attach(history: String?) {
        let env = envVar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard live, let computer = attachTo.value(in: history), !env.isEmpty, !attachBusy else { return }
        store.submit(.attachSecret(secret: secret.id, computer: computer, envVar: env), history: history)
    }

    private func detach(computer: UInt64, history: String?) {
        guard live, !attachmentBusy(computer) else { return }
        store.submit(.detachSecret(secret: secret.id, computer: computer), history: history)
    }

    private func delete(history: String?) {
        guard live, !deleteBusy else { return }
        store.submit(.deleteSecret(secret: secret.id), history: history)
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
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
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
                let size = Self.size(of: subviews[index], within: bounds.width)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2), anchor: .topLeading,
                    proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    /// A child's own size, no wider than the row: one wider than the row is offered the row's
    /// width, and shortens its text if it can.
    private static func size(of subview: LayoutSubview, within width: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard width.isFinite, ideal.width > width else { return ideal }
        let fitted = subview.sizeThatFits(ProposedViewSize(width: max(width, 0), height: ideal.height))
        return CGSize(width: min(fitted.width, width), height: fitted.height)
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
            let size = Self.size(of: subviews[index], within: width)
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
