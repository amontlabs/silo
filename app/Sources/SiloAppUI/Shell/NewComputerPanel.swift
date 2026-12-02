import SiloAppCore
import SiloClient
import SwiftUI

/// A network mode as a choice of the sliding control.
private struct NetworkChoice: Hashable, Identifiable {
    let mode: NetworkMode
    var id: String { mode.rawValue }

    static let all = NetworkMode.allCases.map(NetworkChoice.init)
}

/// The panel that sets up a computer: its name and the network it starts on.
///
/// Nothing is shown before the engine has it (`app-shows-only-real-states`): the panel waits
/// for as long as its action is pending, its outcome unknown included, then closes and opens
/// the computer once the engine's state holds it. A refusal is the engine's notice; the form
/// is then free again. The panel follows its setup only while it is open: once closed, even
/// while it fades out, it leaves the setup to the store, and a setup that ends after it closed
/// opens nothing.
struct NewComputerPanel: View {
    let store: SiloStore
    /// Closes this panel, and no other that opened since.
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var choice = NetworkChoice(mode: .limited)
    @State private var setup = ActionSend<Asked>.idle
    /// The call on its way, cancelled when the panel is closed.
    @State private var setupTask: Task<Void, Never>?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// The panel's headers: `ink3` holds its contrast only on an opaque surface, so over the
    /// panel's glass they take `ink2`.
    private var headerInk: Color? {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? palette.ink2 : nil
    }

    /// What was asked for and the computers there were then: the new computer is the one with
    /// that name that was not among them, in the history it was asked in.
    private struct Asked: Equatable {
        let name: String
        let existing: Set<UInt64>
        let history: String?
    }

    private static let width: CGFloat = 440

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// This panel's own setup waits: what it asked stays as it was sent.
    private var sendingOwn: Bool {
        setup.isBusy(pending: store.pendingActions)
    }

    /// Busy too while a setup of the same name waits, sent from a panel that has closed since.
    private var busy: Bool {
        setup.isBusy(pending: store.pendingActions, next: Self.summary(name: trimmedName))
    }

    private static func summary(name: String) -> ActionSummary {
        ActionSummary(kind: .setup, computer: nil, subject: name)
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: close, accessibilityIdentifier: SiloAccessibilityID.panelNewComputer,
            accessibilityTitle: "New computer"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(
                    title: "New computer", closeAccessibilityIdentifier: SiloAccessibilityID.panelNewComputerClose,
                    onClose: close)
                Hairline()
                form
                Hairline()
                footer
            }
            .onKeyPress(.escape) {
                escape()
                return .handled
            }
        }
        .onExitCommand { escape() }
        .onAppear { AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: true) }
        .onDisappear {
            stopFollowingSetup()
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: false)
        }
        .onChange(of: store.projection?.computers.map(\.id)) { _, _ in
            if let asked = setup.asked { openIfSetUp(asked) }
        }
        // A refusal is the store's notice, and leaves the form free with what was typed.
        .onActionEnd($setup, store: store, reached: { made($0) != nil }) { end, asked in
            if end == .succeeded, let asked { openIfSetUp(asked) }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Name", color: headerInk)
                SiloTextField(
                    placeholder: "api-worker", text: $name, monospaced: true, focusOnAppear: true,
                    accessibilityIdentifier: SiloAccessibilityID.panelNewComputerNameField, onSubmit: create)
                .disabled(sendingOwn)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Network", color: headerInk)
                SlidingControl(options: NetworkChoice.all, selection: $choice, title: { $0.mode.title })
                    .disabled(sendingOwn)
                HStack(spacing: 6) {
                    Image(systemName: choice.mode.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(choice.mode.summary)
                        .font(.silo(.small))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.ink2)
            }
            if !store.connectionState.isLive && !busy {
                Text(UserText.notConnectedForAction)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if busy {
                Text(statusText)
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            ActionButton(title: "Cancel") { close() }
                .accessibilityIdentifier(SiloAccessibilityID.panelNewComputerCancel)
            ActionButton(title: "Create computer", role: .primary, isBusy: busy) { create() }
                .accessibilityIdentifier(SiloAccessibilityID.panelNewComputerCreate)
                .disabled(!busy && (trimmedName.isEmpty || !store.connectionState.isLive))
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    /// What the pending setup is waiting for.
    private var statusText: String {
        let unknown = store.pendingActions.first { $0.id == setup.id }?.isUnknown ?? false
        return unknown ? "Outcome unknown until the engine's state shows it." : "Setting up…"
    }

    private func escape() {
        AppKitTracerBridge.shared.noteEscape("panel.escape.newComputer", fields: ["step": "close"])
        close()
    }

    /// Closes the panel and stops following its setup at once: the panel fades out after it
    /// closed, and a setup that ends meanwhile must neither open the computer nor close a panel
    /// opened since.
    private func close() {
        stopFollowingSetup()
        onClose()
    }

    private func stopFollowingSetup() {
        setupTask?.cancel()
        setupTask = nil
        setup = .idle
    }

    private func create() {
        let name = trimmedName
        guard !name.isEmpty, store.connectionState.isLive else { return }
        let asked = Asked(
            name: name, existing: Set(store.projection?.computers.map(\.id) ?? []),
            history: store.projection?.history)
        let task = ActionSend.run(
            .setUpComputer(name: name, networkMode: choice.mode), asked: asked, store: store, state: $setup,
            reached: { made($0) != nil })
        if let task { setupTask = task }
    }

    /// The computer the setup `asked` made, once the engine's state holds it: one with that
    /// name, not there when it was asked, in the same history.
    private func made(_ asked: Asked) -> ComputerRow? {
        guard let p = store.projection, p.history == asked.history else { return nil }
        return p.computers.first { !asked.existing.contains($0.id) && $0.name == asked.name }
    }

    /// Closes the panel and opens the computer once the engine's state holds it.
    private func openIfSetUp(_ asked: Asked) {
        guard let made = made(asked) else { return }
        stopFollowingSetup()
        onClose()
        store.openComputer(made.id)
    }
}
