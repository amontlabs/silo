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

/// Where a quit is: the app runs, waits for the store to close its connection, or has told AppKit
/// to quit. It only moves forward.
enum TerminationPhase: Equatable, Sendable {
    case running
    /// A quit was asked and waits for the store, at most `SiloAppDelegate.stopLimit`.
    case stopping
    /// AppKit was told to quit.
    case replied

    /// What a Quit does.
    enum QuitStep: Equatable, Sendable {
        /// The first Quit: wait for the store to close its connection.
        case waitForStore
        /// A Quit while one already waits or was answered: quit at once.
        case quitNow
    }

    /// A Quit was asked. One that quits at once has answered AppKit, so no reply follows it.
    mutating func askToQuit() -> QuitStep {
        guard self == .running else {
            self = .replied
            return .quitNow
        }
        self = .stopping
        return .waitForStore
    }

    /// The store closed, or the wait ran out: true only the first time while stopping, so AppKit
    /// is answered once.
    mutating func reply() -> Bool {
        guard self == .stopping else { return false }
        self = .replied
        return true
    }
}

/// Owns the store for the life of the process: it connects once the app has launched and
/// closes the connection, waiting for every call in flight, before the app quits.
@MainActor
public final class SiloAppDelegate: NSObject, NSApplicationDelegate {
    let store = SiloStore(
        clientFactory: { () throws(SiloError) -> any SiloClientProtocol in try LiveSiloClient.open() },
        defaults: .standard, tracer: AppTracer.shared)
    let shell = ShellState()
    /// Drawn once for the life of the app, not each time the scenes are read.
    let menuBarIcon = SiloIconRenderer.menuBarTemplateImage(side: 18)
    private var termination = TerminationPhase.running

    /// The longest a quit waits for the store to close its connection.
    private static let stopLimit: Duration = .seconds(2)

    override public init() {
        super.init()
    }

    public func applicationWillFinishLaunching(_ notification: Notification) {
        // Before the window is made, so the tracer sees it land. Adds nothing unless SILO_TRACE
        // turns tracing on.
        AppKitTracerBridge.shared.install(shell: shell, store: store)
        // Silo has one window: no tab bar, and no tab commands in the menus.
        NSWindow.allowsAutomaticWindowTabbing = false
        let saved = UserDefaults.standard.string(forKey: AppearanceChoice.storageKey)
        NSApp.appearance = (saved.flatMap(AppearanceChoice.init(rawValue:)) ?? .system).appearance
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Run outside an app bundle, the process starts unable to activate: no Dock icon, no
        // menus and no key window. Inside a bundle this changes nothing.
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = SiloIconRenderer.appIconImage()
        NSApp.activate()
        store.start()
    }

    /// The menu bar item keeps Silo in reach after its window closes.
    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// The app quits once the store has closed its connection and every call it started has
    /// returned, so no engine loop outlives it; or after two seconds, so a call stuck on a
    /// connection never holds the quit. A second Quit while it waits quits at once.
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard termination.askToQuit() == .waitForStore else {
            stopTracing()
            return .terminateNow
        }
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
        guard termination.reply() else { return }
        stopTracing()
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Writes the trace to disk and stops observing AppKit, before the app quits. `SIGUSR1`
    /// stays ignored, so a late `kill -USR1` cannot end the app while it finishes quitting.
    private func stopTracing() {
        AppTracer.shared.flush()
        AppKitTracerBridge.shared.uninstall(restoreSignal: false)
    }
}

/// The app's scenes: its one window, its menu commands and its menu bar item. The program's
/// `@main` type holds the delegate and shows these.
public struct SiloAppScenes: Scene {
    private let appDelegate: SiloAppDelegate
    @AppStorage(AppearanceChoice.storageKey) private var appearance: AppearanceChoice = .system

    public init(delegate: SiloAppDelegate) {
        self.appDelegate = delegate
    }

    public var body: some Scene {
        let store = appDelegate.store
        let shell = appDelegate.shell

        // One window: the panels it shows are the app's, and a second window would show them twice.
        Window("Silo", id: SiloMainWindow.sceneID) {
            RootShellView(store: store, shell: shell) { onOpenNewComputer in
                OverviewContainerView(store: store, onOpenNewComputer: onOpenNewComputer)
            } workspace: { computerId, onOpenSecrets in
                ComputerWorkspaceView(store: store, computerId: computerId, onOpenSecrets: onOpenSecrets)
            }
            .frame(minWidth: 960, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        // The window moves only by the top bar's empty part, never by a drag on the stage.
        .windowBackgroundDragBehavior(.disabled)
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
            MenuBarLabel(store: store, icon: appDelegate.menuBarIcon)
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

    /// Closes whatever floats over the stage, a panel or the list of computers, then goes.
    private func go(_ navigate: @MainActor () -> Void) {
        shell.close()
        navigate()
        SiloMainWindow.bringForward(openWindow)
    }

    /// Shows `panel` over the window. Asked again while it shows in a visible window, it closes.
    private func show(_ panel: ShellPanel) {
        if shell.panel == panel, SiloMainWindow.current?.isVisible == true {
            shell.close(panel)
        } else {
            shell.open(panel)
            SiloMainWindow.bringForward(openWindow)
        }
    }
}
