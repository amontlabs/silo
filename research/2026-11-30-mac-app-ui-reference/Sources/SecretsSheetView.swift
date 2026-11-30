import SwiftUI

// MARK: - Grid

/// The columns of the secrets table. The captions, the add row and every secret sit on them, and
/// with the paddings they add up to the panel's width.
private enum SecretsGrid {
    static let panelWidth: CGFloat = 728

    static let name: CGFloat = 155
    static let hosts: CGFloat = 198
    static let computers: CGFloat = 185
    static let placeholder: CGFloat = 120
    static let delete: CGFloat = 24
    static let gap: CGFloat = 4

    /// From the panel's edge to a row's fill.
    static let listInset: CGFloat = 6
    /// From a row's fill to its first column.
    static let rowPadding: CGFloat = 9

    static let headerHeight: CGFloat = 36
    static let captionHeight: CGFloat = 24
    static let rowHeight: CGFloat = 32
    static let visibleRows = 10

    /// A compact button's own padding on each side of its label.
    static let buttonPadding: CGFloat = 8
    /// What the placeholder's button keeps on each side of its text. A placeholder is 105pt wide,
    /// so the column leaves 1pt less than a compact button's own padding.
    static let placeholderInset: CGFloat = 7
}

// MARK: - Panel

/// Secrets, as a panel over whatever the window shows. Each secret lists the hosts it may be
/// sent to and the computers that hold its placeholder; a chip attaches or detaches one computer.
struct SecretsPanelOverlay: View {
    @ObservedObject var store: SiloStore
    let palette: Palette

    @State private var isAdding = false
    @State private var newName = ""
    @State private var newHosts = ""
    /// Checked for being there and then dropped: a secret's value never reaches the store.
    @State private var newValue = ""
    @FocusState private var panelFocused: Bool

    private var canSave: Bool {
        store.canAddSecret(name: newName, hostsRaw: newHosts) && !newValue.isEmpty
    }

    var body: some View {
        FloatingPanelLayer(palette: palette, width: SecretsGrid.panelWidth, onDismiss: close) {
            VStack(spacing: 0) {
                header
                Hairline(color: palette.line)
                table
            }
            // Something in the panel holds the focus from the moment it opens, so Escape reaches
            // it before any field is clicked.
            .background(alignment: .topLeading) {
                KeyFocusSink(focus: $panelFocused)
            }
            .onKeyPress(.escape) {
                handleEscape()
                return .handled
            }
        }
        .onAppear { panelFocused = true }
        .onChange(of: store.showCommandPalette) { _, open in
            // Quick jump opened over the panel and took the keyboard; the panel takes it back.
            if !open { Task { @MainActor in panelFocused = true } }
        }
        .onExitCommand(perform: handleEscape)
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 2) {
            Text("Secrets")
                .font(.silo(.title, weight: .semibold))
                .foregroundStyle(palette.ink)
            Spacer(minLength: 8)

            Button {
                if isAdding { cancelAdd() } else { startAdd() }
            } label: {
                Image(systemName: "plus")
            }
            .actionButton(palette, .ghost, iconOnly: true)
            .help("Add secret")
            .accessibilityLabel("Add secret")

            Button(action: close) {
                Image(systemName: "xmark")
            }
            .actionButton(palette, .ghost, iconOnly: true)
            .help("Close (esc)")
            .accessibilityLabel("Close")
        }
        .padding(.leading, SecretsGrid.listInset + SecretsGrid.rowPadding)
        .padding(.trailing, (SecretsGrid.headerHeight - Metrics.regularHeight) / 2)
        .frame(height: SecretsGrid.headerHeight)
    }

    @ViewBuilder
    private var table: some View {
        let secrets = store.secrets
        let computers = store.computerTree.map(\.computer)
        let rows = secrets.count + (isAdding ? 1 : 0)

        if rows == 0 {
            emptyState
        } else {
            captions
            ScrollView {
                VStack(spacing: 0) {
                    if isAdding {
                        AddSecretRow(
                            name: $newName, hosts: $newHosts, value: $newValue,
                            canSave: canSave, saveHelp: saveHelp, palette: palette,
                            onSave: save, onCancel: cancelAdd
                        )
                        .transition(.opacity)
                    }
                    ForEach(secrets) { secret in
                        SecretRow(store: store, secret: secret, computers: computers, palette: palette)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, SecretsGrid.listInset)
            }
            // A scroll bar that takes room would squeeze the columns, which fill the width.
            .scrollIndicators(.never)
            .frame(height: CGFloat(min(rows, SecretsGrid.visibleRows)) * SecretsGrid.rowHeight)
            .padding(.bottom, SecretsGrid.listInset)
        }
    }

    private var captions: some View {
        HStack(spacing: SecretsGrid.gap) {
            CapsLabel(text: "Name", palette: palette)
                .frame(width: SecretsGrid.name, alignment: .leading)
            CapsLabel(text: "Allowed hosts", palette: palette)
                .frame(width: SecretsGrid.hosts, alignment: .leading)
            CapsLabel(text: "Computers", palette: palette)
                .frame(width: SecretsGrid.computers, alignment: .leading)
            // Over the placeholder's text, which starts after its button's padding.
            CapsLabel(text: "Placeholder", palette: palette)
                .padding(.leading, SecretsGrid.placeholderInset)
                .frame(width: SecretsGrid.placeholder, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SecretsGrid.listInset + SecretsGrid.rowPadding)
        .frame(height: SecretsGrid.captionHeight, alignment: .bottom)
        .padding(.bottom, 2)
    }

    private var emptyState: some View {
        HStack(spacing: 12) {
            Text("No secrets yet.")
                .font(.silo(.body))
                .foregroundStyle(palette.ink2)
            Spacer(minLength: 8)
            Button("Add secret", action: startAdd)
                .actionButton(palette, .subtle, compact: true)
        }
        .padding(.horizontal, SecretsGrid.listInset + SecretsGrid.rowPadding)
        .frame(height: 56)
    }

    /// Why Save is off, for its tooltip.
    private var saveHelp: String {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, store.secrets.contains(where: { $0.name == name }) {
            return "Secret name already exists"
        }
        return canSave ? "Save secret" : "Complete all fields to save"
    }

    // MARK: Actions

    private func startAdd() {
        withAnimation(Motion.select) { isAdding = true }
    }

    private func cancelAdd() {
        withAnimation(Motion.select) { isAdding = false }
        newName = ""
        newHosts = ""
        newValue = ""
        panelFocused = true
    }

    private func save() {
        guard canSave, store.addSecret(name: newName, hostsRaw: newHosts) else { return }
        cancelAdd()
    }

    /// Escape leaves the add row first, and closes the panel when there is none.
    private func handleEscape() {
        if isAdding { cancelAdd() } else { close() }
    }

    private func close() {
        store.showSecretsPanel = false
    }
}

// MARK: - Add row

/// The first row of the table while a secret is being added, on the table's own columns.
private struct AddSecretRow: View {
    @Binding var name: String
    @Binding var hosts: String
    @Binding var value: String
    let canSave: Bool
    let saveHelp: String
    let palette: Palette
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: SecretsGrid.gap) {
            SiloTextField(
                placeholder: "Name", text: $name, palette: palette,
                compact: true, monospaced: true, focusOnAppear: true, onSubmit: onSave
            )
            .frame(width: SecretsGrid.name)

            SiloTextField(
                placeholder: "Allowed hosts", text: $hosts, palette: palette,
                compact: true, monospaced: true, onSubmit: onSave
            )
            .frame(width: SecretsGrid.hosts)

            SiloSecureField(
                placeholder: "Paste value", text: $value, palette: palette,
                compact: true, onSubmit: onSave
            )
            .frame(width: SecretsGrid.computers)

            HStack(spacing: SecretsGrid.gap) {
                Button("Save secret", action: onSave)
                    .actionButton(palette, .primary, compact: true)
                    .disabled(!canSave)
                    .help(saveHelp)
                Button("Cancel", action: onCancel)
                    .actionButton(palette, .ghost, compact: true)
            }
            .frame(
                width: SecretsGrid.placeholder + SecretsGrid.gap + SecretsGrid.delete,
                alignment: .leading
            )
        }
        .padding(.horizontal, SecretsGrid.rowPadding)
        .frame(height: SecretsGrid.rowHeight)
    }
}

// MARK: - Secret row

private struct SecretRow: View {
    @ObservedObject var store: SiloStore
    let secret: BoundarySecret
    let computers: [ComputerItem]
    let palette: Palette

    @State private var isHovered = false
    @FocusState private var deleteFocused: Bool

    var body: some View {
        let hosts = secret.allowedHosts.joined(separator: ", ")
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        HStack(spacing: SecretsGrid.gap) {
            Text(secret.name)
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: SecretsGrid.name, alignment: .leading)
                .help(secret.name)

            Text(hosts)
                .font(.siloMono(.body))
                .foregroundStyle(palette.ink2)
                .lineLimit(1)
                .frame(width: SecretsGrid.hosts, alignment: .leading)

            chips
                .frame(width: SecretsGrid.computers, alignment: .leading)

            placeholderButton
                .frame(width: SecretsGrid.placeholder, alignment: .leading)

            deleteButton
                .frame(width: SecretsGrid.delete)
        }
        .padding(.horizontal, SecretsGrid.rowPadding)
        .frame(height: SecretsGrid.rowHeight)
        .background(shape.fill(isHovered ? palette.hover : .clear))
        .contentShape(shape)
        .onHover { isHovered = $0 }
        .animation(Motion.hover, value: isHovered)
    }

    /// One chip for each computer. With more computers than the column holds, the chips scroll.
    private var chips: some View {
        ViewThatFits(in: .horizontal) {
            chipRow
            ScrollView(.horizontal) {
                // Room for the focus ring, which the scroll view would clip.
                chipRow.padding(3)
            }
            .scrollIndicators(.never)
        }
    }

    private var chipRow: some View {
        HStack(spacing: SecretsGrid.gap) {
            ForEach(computers) { computer in
                let attached = secret.attachedTo.contains(computer.name)

                Button {
                    store.toggleSecretAttachment(secretID: secret.id, computerName: computer.name)
                } label: {
                    HStack(spacing: 4) {
                        ComputerStatusMark(status: computer.state, palette: palette)
                            .opacity(attached ? 1 : 0.45)
                        Text(computer.name)
                    }
                }
                .buttonStyle(AttachChipStyle(palette: palette, attached: attached))
                .focusEffectDisabled()
                .help(attached ? "Detach from \(computer.name)" : "Attach to \(computer.name)")
                .accessibilityLabel(computer.name)
                .accessibilityValue(attached ? "Attached" : "Detached")
            }
        }
    }

    /// Shows the placeholder that stands in for the secret inside a computer, and copies it.
    /// The column holds the whole placeholder and no more, so on hover the copy icon lies over
    /// its end, which fades out under it.
    private var placeholderButton: some View {
        Button {
            store.copy(secret.placeholder, toastMessage: "Copied placeholder for \(secret.name)")
        } label: {
            Text(secret.placeholder)
                .font(.siloMono(.caption))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: SecretsGrid.placeholder - 2 * SecretsGrid.placeholderInset, alignment: .leading)
                .mask {
                    HStack(spacing: 0) {
                        Rectangle()
                        LinearGradient(
                            colors: [.black, .black.opacity(isHovered ? 0 : 1)],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: 8)
                        Rectangle()
                            .opacity(isHovered ? 0 : 1)
                            .frame(width: 12)
                    }
                }
                .overlay(alignment: .trailing) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9, weight: .medium))
                        .opacity(isHovered ? 1 : 0)
                        .accessibilityHidden(true)
                }
                // Gives back what the button's padding takes beyond the inset.
                .padding(.horizontal, SecretsGrid.placeholderInset - SecretsGrid.buttonPadding)
        }
        .actionButton(palette, .ghost, compact: true)
        .help("Copy \(secret.placeholder)")
        .accessibilityLabel("Copy placeholder for \(secret.name)")
    }

    private var deleteButton: some View {
        // Shown for the keyboard as well as for the pointer.
        let shown = isHovered || deleteFocused

        return Button {
            store.deleteSecret(secret.id)
        } label: {
            Image(systemName: "trash")
        }
        .actionButton(palette, .ghost, compact: true, iconOnly: true)
        .focused($deleteFocused)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .help("Delete \(secret.name)")
        .accessibilityLabel("Delete \(secret.name)")
    }
}

// MARK: - Attach chip

/// A computer on a secret's row: filled while the computer holds the secret, outlined while it
/// does not. Both forms have the same size, so a click never moves the chips beside it.
private struct AttachChipStyle: ButtonStyle {
    let palette: Palette
    let attached: Bool

    func makeBody(configuration: Configuration) -> some View {
        AttachChipBody(configuration: configuration, palette: palette, attached: attached)
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
private struct AttachChipBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let attached: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(.caption, weight: .medium))
            .foregroundStyle(attached || hovering ? palette.ink : palette.ink3)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(height: 20)
            .background {
                shape
                    .fill(attached ? palette.activeFill : .clear)
                    .overlay(shape.fill(stateFill))
                    .overlay(
                        shape.strokeBorder(
                            attached || hovering ? palette.lineStrong : palette.line,
                            lineWidth: 1 / max(displayScale, 1)
                        )
                    )
            }
            .overlay {
                FocusRing(visible: isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .contentShape(shape)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
            .animation(Motion.hover, value: attached)
    }

    private var stateFill: Color {
        if configuration.isPressed { return palette.activeFill }
        return hovering ? palette.hover : .clear
    }
}
