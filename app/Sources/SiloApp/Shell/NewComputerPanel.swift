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
/// Nothing is shown before the engine has it: the panel waits while the call is on its way, then
/// closes and opens the computer once the engine's state holds it, or shows why the engine
/// turned it down (`app-shows-only-real-states`).
struct NewComputerPanel: View {
    let store: SiloStore
    let onClose: @MainActor () -> Void

    @State private var name = ""
    @State private var choice = NetworkChoice(mode: .limited)
    @State private var problem: String?
    @State private var sending = false
    /// What was asked for and the computers there were then: the new computer is the one with
    /// that name that was not among them.
    @State private var asked: Asked?

    @Environment(\.palette) private var palette

    private struct Asked: Equatable {
        let name: String
        let existing: Set<UInt64>
        /// The newest notice when the call was sent.
        let lastToast: UInt64
    }

    private static let width: CGFloat = 440

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var busy: Bool {
        sending || asked != nil && store.isPending(.setup)
    }

    var body: some View {
        FloatingPanelLayer(width: Self.width, onDismiss: onClose) {
            VStack(alignment: .leading, spacing: 0) {
                PanelHeader(title: "New computer", onClose: onClose)
                Hairline()
                form
                Hairline()
                footer
            }
            .onKeyPress(.escape) {
                onClose()
                return .handled
            }
        }
        .onExitCommand { onClose() }
        .onChange(of: store.projection?.computers.map(\.id)) { _, _ in
            openIfSetUp()
        }
        .onChange(of: store.isPending(.setup)) { _, pending in
            if !pending { settleWithoutComputer() }
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Name")
                SiloTextField(
                    placeholder: "api-worker", text: $name, monospaced: true, focusOnAppear: true,
                    onSubmit: create)
                .disabled(busy)
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionHeader("Network")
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
            if let problem {
                Text(problem)
                    .font(.silo(.small))
                    .foregroundStyle(palette.crimsonText)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .siloAnimation(Motion.select, value: problem)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if busy {
                Text("Setting up…")
                    .font(.silo(.small))
                    .foregroundStyle(palette.ink2)
            }
            Spacer(minLength: 0)
            ActionButton(title: "Cancel") { onClose() }
            ActionButton(title: "Create computer", role: .primary, isBusy: busy) { create() }
                .disabled(trimmedName.isEmpty && !busy)
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private func create() {
        let name = trimmedName
        guard !name.isEmpty, !busy else { return }
        problem = nil
        let ask = Asked(
            name: name, existing: Set(store.projection?.computers.map(\.id) ?? []),
            lastToast: store.toasts.items.last?.id ?? 0)
        asked = ask
        sending = true
        let mode = choice.mode
        Task {
            let refused = await store.performShowingProblem(.setUpComputer(name: name, networkMode: mode))
            sending = false
            if let refused {
                asked = nil
                problem = refused
            } else if !store.isPending(.setup) {
                settleWithoutComputer()
            } else {
                openIfSetUp()
            }
        }
    }

    /// Closes the panel and opens the computer once the engine's state holds it.
    private func openIfSetUp() {
        guard let asked, let p = store.projection,
              let made = p.computers.first(where: { !asked.existing.contains($0.id) && $0.name == asked.name })
        else { return }
        self.asked = nil
        onClose()
        store.openComputer(made.id)
    }

    /// The setup ended and no computer came of it: the engine's notice says why.
    private func settleWithoutComputer() {
        guard let asked, !sending else { return }
        openIfSetUp()
        guard self.asked != nil else { return }
        let notices = store.toasts.items.filter { $0.id > asked.lastToast && $0.kind == .error }
        for notice in notices { store.dismissToast(notice.id) }
        self.asked = nil
        problem = notices.last?.message ?? "Silo's engine did not set up the computer."
    }
}
