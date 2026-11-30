import AppKit
import SiloAppCore
import SiloClient
import SwiftUI

/// The appearance the owner chose in the View menu. `system` follows macOS.
enum AppearanceChoice: String, CaseIterable, Identifiable {
    case system, dark, light

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "System"
        case .dark: "Dark"
        case .light: "Light"
        }
    }

    /// Set on the whole app, so the window, the menu bar panel and AppKit views all follow it.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .dark: NSAppearance(named: .darkAqua)
        case .light: NSAppearance(named: .aqua)
        }
    }

    static let storageKey = "silo.appearance"
}

/// Owns the store for the life of the process: it connects once the app has launched and
/// closes the connection, waiting for every call in flight, before the app quits.
@MainActor
final class SiloAppDelegate: NSObject, NSApplicationDelegate {
    let store = SiloStore(
        clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try LiveSiloClient.open() },
        defaults: .standard)
    let shell = ShellState()
    private var stopping = false
    private var replied = false

    /// The longest a quit waits for the store to close its connection.
    private static let stopLimit: Duration = .seconds(2)

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Silo has one window: no tab bar, and no tab commands in the menus.
        NSWindow.allowsAutomaticWindowTabbing = false
        let saved = UserDefaults.standard.string(forKey: AppearanceChoice.storageKey)
        NSApp.appearance = (saved.flatMap(AppearanceChoice.init(rawValue:)) ?? .system).appearance
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run outside an app bundle, the process starts unable to activate: no Dock icon, no
        // menus and no key window. Inside a bundle this changes nothing.
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = SiloIconRenderer.appIconImage()
        NSApp.activate()
        store.start()
    }

    /// The menu bar item keeps Silo in reach after its window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// The app quits once the store has closed its connection and every call it started has
    /// returned, so no engine loop outlives it; or after two seconds, so a call stuck on a
    /// connection never holds the quit. A second Quit while it waits quits at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !stopping else { return .terminateNow }
        stopping = true
        let store = store
        Task { @MainActor [weak self] in
            await store.stop()
            self?.replyOnce()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.stopLimit)
            self?.replyOnce()
        }
        return .terminateLater
    }

    private func replyOnce() {
        guard !replied else { return }
        replied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }
}

@main
struct SiloApp: App {
    @NSApplicationDelegateAdaptor(SiloAppDelegate.self) private var appDelegate
    @AppStorage(AppearanceChoice.storageKey) private var appearance: AppearanceChoice = .system

    private let menuBarIcon = SiloIconRenderer.menuBarTemplateImage(side: 18)

    var body: some Scene {
        let store = appDelegate.store
        let shell = appDelegate.shell

        // One window: the panels it shows are the app's, and a second window would show them twice.
        Window("Silo", id: SiloMainWindow.sceneID) {
            RootShellView(store: store, shell: shell) { onOpenNewComputer in
                OverviewSlot(store: store, onOpenNewComputer: onOpenNewComputer)
            } workspace: { computerId, onOpenSecrets in
                WorkspaceSlot(store: store, computerId: computerId, onOpenSecrets: onOpenSecrets)
            }
            .frame(minWidth: 960, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1260, height: 760)
        .commands {
            SiloCommands(
                store: store, shell: shell,
                appearance: Binding(
                    get: { appearance },
                    set: { choice in
                        appearance = choice
                        // Set at once, so the menu bar panel follows even with the window closed.
                        NSApp.appearance = choice.appearance
                    }))
        }

        MenuBarExtra {
            MenuBarDeck(store: store, shell: shell)
        } label: {
            MenuBarLabel(store: store, icon: menuBarIcon)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar item: the mark, and the count of browser links that wait for the owner while
/// one waits.
private struct MenuBarLabel: View {
    let store: SiloStore
    let icon: NSImage

    var body: some View {
        let waiting = store.projection?.links.count ?? 0
        HStack(spacing: 4) {
            Image(nsImage: icon)
            if waiting > 0 {
                Text("\(waiting)")
            }
        }
        .accessibilityLabel(waiting > 0 ? "Silo, \(waiting) waiting" : "Silo")
    }
}

/// The menu commands: a new computer, where to go, the panels, the connection and the
/// appearance. Each one that shows something brings the window forward, opening it when it was
/// closed.
private struct SiloCommands: Commands {
    let store: SiloStore
    let shell: ShellState
    @Binding var appearance: AppearanceChoice

    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // Silo has one window: what is new here is a computer.
        CommandGroup(replacing: .newItem) {
            Button("New Computer…") { show(.newComputer) }
                .keyboardShortcut("n", modifiers: .command)
        }

        CommandGroup(after: .toolbar) {
            Picker("Appearance", selection: $appearance) {
                ForEach(AppearanceChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
        }

        CommandMenu("Go") {
            Button("Overview") { go { store.showOverview() } }
                .keyboardShortcut("1", modifiers: .command)
            Button("Timeline") { go { store.showOverview(.timeline) } }
            Button("History") { go { store.showOverview(.history) } }

            Divider()

            // The computers in the order of the top bar's tabs: ⌘2 to ⌘4 for the first three,
            // ⌘6 to ⌘9 for the next four, since ⌘5 is Secrets (`mac-app-design`).
            ForEach(Array(store.peerComputers.enumerated()), id: \.element.id) { index, computer in
                Button(computer.name) { go { store.openComputer(computer.id) } }
                    .keyboardShortcut(Self.computerShortcut(index))
            }

            Divider()

            Button("Jump To…") { show(.jumpTo) }
                .keyboardShortcut("k", modifiers: .command)
            Button("Secrets") { show(.secrets) }
                .keyboardShortcut("5", modifiers: .command)
            Button("Reconnect Now") { store.reconnectNow() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(store.connectionState.isLive)
        }
    }

    /// The shortcut of the computer at `index` in the tabs, if it has one.
    private static func computerShortcut(_ index: Int) -> KeyboardShortcut? {
        let digit: Int
        switch index {
        case 0...2: digit = index + 2
        case 3...6: digit = index + 3
        default: return nil
        }
        return KeyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: .command)
    }

    private func go(_ navigate: @MainActor () -> Void) {
        shell.close()
        navigate()
        SiloMainWindow.bringForward(openWindow)
    }

    /// Shows `panel` over the window. Asked again while it shows in a visible window, it closes.
    private func show(_ panel: ShellPanel) {
        if shell.panel == panel, SiloMainWindow.current?.isVisible == true {
            shell.close()
        } else {
            shell.open(panel)
            SiloMainWindow.bringForward(openWindow)
        }
    }
}

// MARK: - Slots

/// The Overview slot: every computer as a row that opens it, and a way to make one when there
/// is none. The Timeline and History views take this place.
private struct OverviewSlot: View {
    let store: SiloStore
    let onOpenNewComputer: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        let peers = store.peerComputers

        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(store.overviewMode.title)
            if peers.isEmpty {
                HStack(spacing: 12) {
                    Text("No computers yet.")
                        .font(.silo(.body))
                        .foregroundStyle(palette.ink2)
                    ActionButton(title: "New computer", symbol: "plus", role: .primary) { onOpenNewComputer() }
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(peers, id: \.id) { computer in
                        ShellRow {
                            store.openComputer(computer.id)
                        } label: {
                            HStack(spacing: 8) {
                                ComputerStatusMark(state: computer.state, showsTitle: true)
                                    .frame(width: 96, alignment: .leading)
                                Text(computer.name)
                                    .font(.silo(.body, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                NetworkModeBadge(mode: computer.networkMode, compact: true)
                            }
                            .frame(height: Metrics.regularHeight)
                        }
                    }
                }
                .frame(maxWidth: 560)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The workspace slot: the computer's name, state and network mode. The workspace with its
/// lenses takes this place.
private struct WorkspaceSlot: View {
    let store: SiloStore
    let computerId: UInt64
    let onOpenSecrets: () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let computer = store.projection?.computer(computerId) {
                HStack(spacing: 10) {
                    Text(computer.name)
                        .font(.silo(.display, weight: .semibold))
                        .foregroundStyle(palette.ink)
                    ComputerStatusMark(state: computer.state, showsTitle: true)
                    NetworkModeBadge(mode: computer.networkMode)
                    Spacer(minLength: 8)
                    ActionButton(title: "Secrets", symbol: "key.horizontal") { onOpenSecrets() }
                }
                if case .receipt(let span) = store.scope(of: computerId) {
                    HStack(spacing: 8) {
                        StatusBadge(text: "Receipt · \(span.spanText)", tone: .neutral, filled: true)
                        ActionButton(title: "Return to Live", size: .compact) {
                            store.returnToLive(computer: computerId)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
