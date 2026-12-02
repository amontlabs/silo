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
/// while its action is under way, its outcome unknown included. Once the action is done, the
/// state shown holds the computer: the panel closes and opens the computer the engine said it
/// made. A refusal, a failure or an unknown outcome is said in the panel, which stays open with
/// what was typed. The panel follows its setup only while it is open: a setup that ends after
/// it closed opens nothing.
struct NewComputerPanel: View {
    let store: SiloStore
    /// Closes this panel, and no other that opened since.
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var choice = NetworkChoice(mode: .limited)
    /// The setup this panel sent, until the form is edited again or the panel closes.
    @State private var mine: Submission?
    /// The name and the history the setup was asked with.
    @State private var asked: (name: String, history: String?)?

    @Environment(\.palette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// The panel's headers: `ink3` holds its contrast only on an opaque surface, so over the
    /// panel's glass they take `ink2`.
    private var headerInk: Color? {
        SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) ? palette.ink2 : nil
    }

    private static let width: CGFloat = 440

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// This panel's own setup is under way: what it asked stays as it was sent.
    private var sendingOwn: Bool {
        store.sent(mine)?.isBusy == true
    }

    /// Busy too while a setup of the same name is under way, sent from a panel that has closed
    /// since.
    private var busy: Bool {
        sendingOwn || store.actions[.newComputer(name: trimmedName)] != nil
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
            mine = nil
            ShellState.releaseOrphanedResponder()
            AppKitTracerBridge.shared.notePanelMounted(.newComputer, mounted: false)
        }
        .onChange(of: store.sent(mine)?.isDone == true) { _, done in
            if done { openMade() }
        }
        .onChange(of: name) { if !sendingOwn { mine = nil } }
        .onChange(of: choice) { if !sendingOwn { mine = nil } }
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
            if let text = store.sent(mine)?.text {
                Text(text)
                    .font(.silo(.small))
                    .foregroundStyle(store.sent(mine)?.isBusy == true ? palette.ink2 : palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !store.connectionState.isLive && !busy {
                Text(store.connectionState.userMessage)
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
            if busy, store.sent(mine)?.text == nil {
                Text(UserAction.Kind.setUpComputer.progressText)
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

    private func escape() {
        AppKitTracerBridge.shared.noteEscape("panel.escape.newComputer", fields: ["step": "close"])
        close()
    }

    /// Closes the panel and stops following its setup at once: the panel fades out after it
    /// closed, and a setup that ends meanwhile must neither open the computer nor close a panel
    /// opened since.
    private func close() {
        mine = nil
        asked = nil
        onClose()
    }

    private func create() {
        let name = trimmedName
        guard !busy, !name.isEmpty else { return }
        let history = store.projection?.history
        asked = (name, history)
        mine.record(store.submit(.setUpComputer(name: name, networkMode: choice.mode), history: history))
    }

    /// The computer to open once the setup named `name`, asked in `history`, is done: the one
    /// the engine said it made, or, when its answer named none, the one of that name. None in
    /// another history, where the same number names another computer.
    static func computerToOpen(
        after accepted: SiloAcceptedResult, name: String, askedIn history: String?, store: SiloStore
    ) -> UInt64? {
        guard let p = store.projection, p.history == history else { return nil }
        if let made = accepted.computer { return p.computer(made) != nil ? made : nil }
        return p.computers.first { $0.name == name }?.id
    }

    /// Closes the panel once the setup is done, and opens the computer it made when it is
    /// known. Done means the state shown holds it.
    private func openMade() {
        guard case .started(let id)? = mine, case .ended(let ended)? = store.actions[id],
              case .done(let accepted) = ended.end
        else { return }
        let made = asked.flatMap { Self.computerToOpen(after: accepted, name: $0.name, askedIn: $0.history, store: store) }
        close()
        if let made { store.openComputer(made) }
    }
}
