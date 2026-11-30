import SwiftUI
import AppKit

final class SiloAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Silo has one window: no tab bar, and no tab commands in the menus.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Run outside an app bundle, the process starts unable to activate: no Dock icon, no
        // menus and no key window. Inside a bundle this changes nothing.
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = SiloIconRenderer.appIconImage()
        NSApp.activate()
    }

    /// The menu bar item keeps Silo in reach after its window closes.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct SiloApp: App {
    @NSApplicationDelegateAdaptor(SiloAppDelegate.self) private var appDelegate
    @StateObject private var store = SiloStore()

    private let menuBarIcon = SiloIconRenderer.menuBarTemplateImage(side: 18)

    /// What the system shows, whatever the owner chose inside Silo.
    private var systemScheme: ColorScheme {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    var body: some Scene {
        WindowGroup("Silo", id: SiloMainWindow.sceneID) {
            RootShellView(store: store)
                .frame(minWidth: 980, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 1260, height: 760)
        .commands {
            // Silo has one window: what is new here is a computer.
            CommandGroup(replacing: .newItem) {
                Button("New Computer…") {
                    store.showCommandPalette = false
                    store.showCreateComputerPanel = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }

            CommandMenu("Go") {
                Button("Jump to…") {
                    store.showCommandPalette.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)

                // No shortcut: the key other apps use for this is not on an AZERTY keyboard.
                Button("Switch Appearance") {
                    store.toggleAppearance(currentSystem: systemScheme)
                }

                // A switch, so the menu shows a checkmark while the extension is on.
                Toggle("Audit Extension", isOn: Binding(
                    get: { store.auditExtensionEnabled },
                    set: { on in
                        if on != store.auditExtensionEnabled { store.toggleAuditExtension() }
                    }
                ))

                Divider()

                Button("Overview") {
                    go(.overview)
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("History") {
                    closePanels()
                    store.openOverview(.history)
                }

                // ⌘2 to ⌘4 reach the first three computers, in the order the top bar lists
                // them; the others are reached from the bar or by Jump to. ⌘5 is Secrets.
                ForEach(Array(store.computers.enumerated()), id: \.element.id) { index, computer in
                    Button(computer.name) {
                        go(.computer(computer.id))
                    }
                    .keyboardShortcut(index < 3 ? Self.digitShortcut(index + 2) : nil)
                }

                Button("Secrets") {
                    store.showSecretsPanel.toggle()
                }
                .keyboardShortcut("5", modifiers: .command)

                Divider()

                Button("Copy Receipt as Markdown") {
                    if let span = store.spanInFocus {
                        store.copySpanMarkdown(span)
                    }
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(store.spanInFocus == nil)
            }
        }

        MenuBarExtra {
            MenuBarDeck(store: store)
        } label: {
            // The count is of the asks that hold a computer back. It is there only while one
            // waits.
            HStack(spacing: 4) {
                Image(nsImage: menuBarIcon)
                if store.needsCount > 0 {
                    Text(verbatim: "\(store.needsCount)")
                }
            }
        }
        .menuBarExtraStyle(.window)
    }

    /// Moves the window to a destination, from under whatever panel is open. Overview keeps the
    /// mode it was left on. A computer opens on the stretch of time it was left on: live, unless
    /// the owner picked another.
    private func go(_ destination: TopDestination) {
        closePanels()
        switch destination {
        case .overview:
            withAnimation(Motion.select) { store.destination = .overview }
        case .computer(let id):
            store.openComputer(id)
        }
    }

    private func closePanels() {
        store.showCommandPalette = false
        store.showSecretsPanel = false
        store.showCreateComputerPanel = false
    }

    private static func digitShortcut(_ digit: Int) -> KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(Character(String(digit))), modifiers: .command)
    }
}
