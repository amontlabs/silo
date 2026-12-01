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
/// is then free again.
struct NewComputerPanel: View {
    let store: SiloStore
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var choice = NetworkChoice(mode: .limited)
    /// True while the call is on its way and the store has not handed back its action's id.
    @State private var sending = false
    @State private var actionId: UInt64?
    /// What was asked for and the computers there were then: the new computer is the one with
    /// that name that was not among them.
    @State private var asked: Asked?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// The panel's headers: `ink3` holds its contrast only on an opaque surface, so over the
    /// panel's glass they take `ink2`.
    private var headerInk: Color? {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? palette.ink2 : nil
    }

    private struct Asked: Equatable {
        let name: String
        let existing: Set<UInt64>
        let history: String?
    }

    private static let width: CGFloat = 440

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var busy: Bool {
        sending || store.isPendingAction(actionId)
    }

    var body: some View {
        FloatingPanelLayer(
            width: Self.width, onDismiss: onClose, accessibilityIdentifier: SiloAccessibilityID.panelNewComputer,
            accessibilityTitle: "New computer"
        ) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(
                    title: "New computer", closeAccessibilityIdentifier: SiloAccessibilityID.panelNewComputerClose,
                    onClose: onClose)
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
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: false)
        }
        .onChange(of: store.projection?.computers.map(\.id)) { _, _ in
            openIfSetUp()
        }
        .onChange(of: store.projection?.history) { _, history in
            // Another history holds nothing of what was asked in this one.
            if let asked, asked.history != history {
                self.asked = nil
                actionId = nil
            }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Name", color: headerInk)
                SiloTextField(
                    placeholder: "api-worker", text: $name, monospaced: true, focusOnAppear: true,
                    accessibilityIdentifier: SiloAccessibilityID.panelNewComputerNameField, onSubmit: create)
                .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Network", color: headerInk)
                SlidingControl(options: NetworkChoice.all, selection: $choice, title: { $0.mode.title })
                    .disabled(busy)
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
            ActionButton(title: "Cancel") { onClose() }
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
        let unknown = store.pendingActions.first { $0.id == actionId }?.isUnknown ?? false
        return unknown ? "Outcome unknown until the engine's state shows it." : "Setting up…"
    }

    private func escape() {
        AppKitTracerBridge.shared.noteEscape("panel.escape.newComputer", fields: ["step": "close"])
        onClose()
    }

    private func create() {
        let name = trimmedName
        guard !name.isEmpty, !busy, store.connectionState.isLive else { return }
        asked = Asked(
            name: name, existing: Set(store.projection?.computers.map(\.id) ?? []),
            history: store.projection?.history)
        sending = true
        ShellState.releaseDismissedPanelFocus()
        let mode = choice.mode
        Task {
            actionId = await store.perform(.setUpComputer(name: name, networkMode: mode))
            sending = false
            openIfSetUp()
        }
    }

    /// Closes the panel and opens the computer once the engine's state holds it.
    private func openIfSetUp() {
        guard let asked, let p = store.projection,
              let made = p.computers.first(where: { !asked.existing.contains($0.id) && $0.name == asked.name })
        else { return }
        self.asked = nil
        actionId = nil
        onClose()
        store.openComputer(made.id)
    }
}
