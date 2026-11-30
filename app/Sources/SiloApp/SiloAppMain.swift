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
    /// returned, so no engine loop outlives it.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !stopping else { return .terminateLater }
        stopping = true
        let store = store
        Task { @MainActor in
            await store.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
            .onChange(of: appearance, initial: true) { _, choice in
                NSApp.appearance = choice.appearance
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1260, height: 760)
        .commands {
            SiloCommands(store: store, shell: shell, appearance: $appearance)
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
/// appearance.
private struct SiloCommands: Commands {
    let store: SiloStore
    let shell: ShellState
    @Binding var appearance: AppearanceChoice

    var body: some Commands {
        // Silo has one window: what is new here is a computer.
        CommandGroup(replacing: .newItem) {
            Button("New Computer…") { shell.open(.newComputer) }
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
            Button("Overview") {
                shell.close()
                store.showOverview()
            }
            .keyboardShortcut("0", modifiers: .command)

            Button("Timeline") {
                shell.close()
                store.showOverview(.timeline)
            }
            Button("History") {
                shell.close()
                store.showOverview(.history)
            }

            Divider()

            // ⌘1 to ⌘9 reach the first nine computers, in the order of the top bar's tabs.
            ForEach(Array(store.peerComputers.prefix(9).enumerated()), id: \.element.id) { index, computer in
                Button(computer.name) {
                    shell.close()
                    store.openComputer(computer.id)
                }
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }

            Divider()

            Button("Jump To…") { shell.toggle(.jumpTo) }
                .keyboardShortcut("k", modifiers: .command)
            Button("Secrets") { shell.toggle(.secrets) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button("Reconnect Now") { store.reconnectNow() }
                .keyboardShortcut("r", modifiers: .command)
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
