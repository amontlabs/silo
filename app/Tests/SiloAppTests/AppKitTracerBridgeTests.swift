import AppKit
import Foundation
import Testing

@testable import SiloAppCore
@testable import SiloAppUI

// The bridge between AppKit and `AppTracer`: off it adds nothing, a key is never written as
// what it types, a view is described without its text, every rule of the window's layers is
// caught when broken on a real window, and a snapshot holds the window and the shell.
//
// The windows are never shown and the app never runs: each test builds an off-screen window
// and calls the bridge as AppKit would.

/// A tracer that runs every check and keeps every line it writes.
@MainActor
private func fullTracer(_ lines: Lines) -> AppTracer {
    AppTracer(
        config: TracerConfig(
            enabled: true, categories: .all, enableValidation: true, enableStepCapture: true, retainInMemory: true),
        sink: lines.sink)
}

/// An off-screen window of 400 by 300 points whose content view is not flipped.
@MainActor
private func offScreenWindow() -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(
        contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300), styleMask: [.titled, .closable],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    return window
}

/// A view that takes the keyboard, and can be made to look hidden or out of its window.
private final class PlantedResponder: NSView {
    var plantedHidden = false
    var plantedDetached = false
    override var acceptsFirstResponder: Bool { true }
    override var isHiddenOrHasHiddenAncestor: Bool { plantedHidden || super.isHiddenOrHasHiddenAncestor }
    override var window: NSWindow? { plantedDetached ? nil : super.window }
}

/// A control of the top bar as AppKit sees it.
private final class ButtonLikeView: NSView {}

@MainActor
private func kinds(_ tracer: AppTracer) -> [TraceFailureKind] {
    tracer.failures.map(\.kind)
}

@MainActor
private func keyEvent(_ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)!
}

// ---------------------------------------------------------------------------------------------
// Off adds nothing
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeOffTests {
    @Test func aDisabledTracerInstallsNothingAndRecordsNothing() {
        let bridge = AppKitTracerBridge()
        let tracer = AppTracer(config: .disabled)
        let shell = ShellState()
        bridge.install(shell: shell, store: nil, tracer: tracer)

        #expect(!bridge.isInstalled)
        #expect(bridge.installedMonitorCount == 0)
        #expect(!bridge.hasSignalSource)
        #expect(bridge.registeredDumperNames.isEmpty)

        let window = offScreenWindow()
        bridge.attach(window: window)
        bridge.notePanelMounted(.secrets, mounted: true)
        bridge.noteBackdropMounted(id: "silo.panel.secrets", mounted: true)
        bridge.noteTopBarControl(SiloAccessibilityID.topBarSecrets, frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        bridge.noteSecretFieldFocus(true)
        bridge.noteEscape("panel.escape")
        bridge.observe(keyEvent(0, "a"))
        bridge.checkInvariantsNow(window: window, trigger: "settle")

        #expect(bridge.observedWindowCount == 0)
        #expect(bridge.mountedPanels.isEmpty && bridge.mountedBackdrops.isEmpty && bridge.topBarControls.isEmpty)
        #expect(tracer.eventCount == 0 && tracer.failedChecks == 0)
        #expect(!tracer.isSecretFieldActive)
        #expect(tracer.dumpSnapshot(reason: "sigusr1") == "")
    }

    @Test func installOnAddsMonitorsSignalAndDumpersAndUninstallRemovesThemAll() async throws {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        let window = offScreenWindow()
        bridge.install(shell: ShellState(), store: nil, tracer: tracer)
        bridge.attach(window: window)

        #expect(bridge.isInstalled)
        #expect(bridge.installedMonitorCount == 1)
        #expect(bridge.hasSignalSource)
        #expect(bridge.registeredDumperNames.sorted() == ["shell", "window"])
        #expect(bridge.observedWindowCount == 1)

        // The signal is ignored by the process and heard by the bridge, which writes a snapshot.
        kill(getpid(), SIGUSR1)
        var snapshot: String?
        for _ in 0..<100 where snapshot == nil {
            try await Task.sleep(for: .milliseconds(20))
            snapshot = lines.all.first { $0.contains(#""reason":"sigusr1""#) }
        }
        let line = try #require(snapshot)
        #expect(line.contains(#""window":{"#) && line.contains(#""shell":{"#))

        bridge.uninstall()
        #expect(!bridge.isInstalled)
        #expect(bridge.installedMonitorCount == 0)
        #expect(!bridge.hasSignalSource)
        #expect(bridge.registeredDumperNames.isEmpty)
        #expect(bridge.observedWindowCount == 0)
        let after = tracer.dumpSnapshot(reason: "after")
        #expect(!after.contains("[window]") && !after.contains("[shell]"))
    }
}

// ---------------------------------------------------------------------------------------------
// Secret fields and keys
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeKeyTests {
    @Test func secretFieldsAndTheirEditorsAreSecretResponders() {
        #expect(AppKitTracerBridge.isSecretResponder(SecretTextField(), secureEventInput: false))
        #expect(AppKitTracerBridge.isSecretResponder(NSSecureTextField(), secureEventInput: false))

        let editor = NSTextView()
        editor.isFieldEditor = true
        let field = SecretTextField()
        // AppKit makes the field its editor's delegate, which Swift does not type as one.
        _ = editor.perform(#selector(setter: NSTextView.delegate), with: field)
        #expect(editor.delegate === field)
        #expect(AppKitTracerBridge.isSecretResponder(editor, secureEventInput: false))

        // The editor AppKit gives a secure field, before editing gives it a delegate.
        let fresh = NSSecureTextFieldCell().fieldEditor(for: NSSecureTextField())
        #expect(fresh != nil && fresh?.delegate == nil)
        #expect(AppKitTracerBridge.isSecretResponder(fresh, secureEventInput: false))

        #expect(!AppKitTracerBridge.isSecretResponder(nil, secureEventInput: false))
        #expect(!AppKitTracerBridge.isSecretResponder(NSTextField(), secureEventInput: false))
        #expect(!AppKitTracerBridge.isSecretResponder(NSTextView(), secureEventInput: false))
        #expect(!AppKitTracerBridge.isSecretResponder(NSView(), secureEventInput: false))
        // Secure event input on anywhere: every responder counts.
        #expect(AppKitTracerBridge.isSecretResponder(NSTextField(), secureEventInput: true))
        #expect(AppKitTracerBridge.isSecretResponder(nil, secureEventInput: true))
    }

    @Test func theRealFieldEditorOfASecretFieldIsASecretResponder() {
        let window = offScreenWindow()
        let field = SecretTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let responder = window.firstResponder
        #expect(responder is NSTextView)
        #expect(AppKitTracerBridge.isSecretResponder(responder, secureEventInput: false))
        window.close()
    }

    @Test func structuralKeysAreNamedByTheirCode() {
        let cases: [(UInt16, String)] = [
            (53, "escape"), (36, "return"), (76, "return"), (48, "tab"), (51, "delete"), (117, "forwardDelete"),
            (123, "left"), (124, "right"), (125, "down"), (126, "up"), (49, "space"),
        ]
        for (code, name) in cases {
            #expect(AppKitTracerBridge.safeKeySummary(keyCode: code, modifiers: [], secretActive: false).keyName == name)
        }
        // While a secret's field has the keyboard they still say how the person moves, but Space is typed text.
        for (code, name) in cases where code != 49 {
            #expect(AppKitTracerBridge.safeKeySummary(keyCode: code, modifiers: [], secretActive: true).keyName == name)
        }
        #expect(
            AppKitTracerBridge.safeKeySummary(keyCode: 49, modifiers: [], secretActive: true).keyName
                == TraceRedaction.redactedToken)
    }

    @Test func aPrintableKeyNeverSaysWhatItTypes() {
        for code: UInt16 in [0, 1, 6, 12, 18, 29, 50] {
            let open = AppKitTracerBridge.safeKeySummary(
                keyCode: code, modifiers: [.shift], secretActive: false, charactersIgnoringModifiers: "q")
            #expect(open.keyName == "printable")
            let secret = AppKitTracerBridge.safeKeySummary(
                keyCode: code, modifiers: [], secretActive: true, charactersIgnoringModifiers: "q")
            #expect(secret.keyName == TraceRedaction.redactedToken)
        }
    }

    @Test func commandShortcutsAreNamedOnlyOutsideASecretField() {
        let k = AppKitTracerBridge.safeKeySummary(
            keyCode: 40, modifiers: [.command], secretActive: false, charactersIgnoringModifiers: "K")
        #expect(k.keyName == "cmd+k" && k.modifiers == "cmd")
        let five = AppKitTracerBridge.safeKeySummary(
            keyCode: 23, modifiers: [.command, .shift], secretActive: false, charactersIgnoringModifiers: "5")
        #expect(five.keyName == "cmd+5" && five.modifiers == "cmd+shift")
        let paste = AppKitTracerBridge.safeKeySummary(
            keyCode: 9, modifiers: [.command], secretActive: true, charactersIgnoringModifiers: "v")
        #expect(paste.keyName == TraceRedaction.redactedToken)
        // More than one character, or none, is not a shortcut's name.
        #expect(
            AppKitTracerBridge.safeKeySummary(
                keyCode: 9, modifiers: [.command], secretActive: false, charactersIgnoringModifiers: "ab"
            ).keyName == "printable")
        #expect(AppKitTracerBridge.safeKeySummary(keyCode: 9, modifiers: [.command], secretActive: false).keyName == "printable")
        #expect(AppKitTracerBridge.modifierNames([]) == "none")
    }

    @Test func keyEventsFromAppKitNeverCarryTypedText() throws {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        bridge.secureEventInputEnabled = { false }
        let window = offScreenWindow()
        bridge.bind(shell: ShellState(), store: nil, tracer: tracer)
        bridge.attach(window: window)

        bridge.observe(keyEvent(6, "z"))
        bridge.observe(keyEvent(40, "k", modifiers: [.command]))
        bridge.observe(keyEvent(53, "\u{1b}"))

        // The secret field takes the keyboard: the field editor becomes the first responder.
        let field = SecretTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(tracer.isSecretFieldActive)
        bridge.observe(keyEvent(14, "e"))
        bridge.observe(keyEvent(9, "v", modifiers: [.command]))
        bridge.observe(keyEvent(49, " "))
        bridge.observe(keyEvent(36, "\r"))

        let keys = tracer.capturedEvents.filter { $0.name == "input.keyDown" }.map { $0.fields["keyName"] ?? "" }
        let r = TraceRedaction.redactedToken
        #expect(keys == ["printable", "cmd+k", "escape", r, r, r, "return"])
        for event in tracer.capturedEvents {
            for value in event.fields.values {
                #expect(!["z", "e", "v", " "].contains(value), "\(event.name) carries a typed character")
            }
        }

        // The keyboard leaves the field: keys say what they are again.
        _ = window.makeFirstResponder(nil)
        #expect(!tracer.isSecretFieldActive)
        bridge.observe(keyEvent(40, "k", modifiers: [.command]))
        #expect(tracer.capturedEvents.last?.fields["keyName"] == "cmd+k")
        bridge.uninstall()
        window.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Views
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeViewTests {
    /// content (400×300) > box "silo.test.box" (10,10,200,100) > [hidden, handle (alpha 0.5) > leaf]
    private func tree() -> (NSWindow, box: NSView, hidden: NSView, handle: NSView, leaf: NSView) {
        let window = offScreenWindow()
        let box = NSView(frame: NSRect(x: 10, y: 10, width: 200, height: 100))
        box.setAccessibilityIdentifier("silo.test.box")
        let hidden = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        hidden.isHidden = true
        let handle = WindowDragHandle.HandleView(frame: NSRect(x: 50, y: 20, width: 100, height: 40))
        handle.alphaValue = 0.5
        let leaf = ButtonLikeView(frame: NSRect(x: 5, y: 5, width: 10, height: 10))
        leaf.setAccessibilityIdentifier("silo.test.leaf")
        window.contentView?.addSubview(box)
        box.addSubview(hidden)
        box.addSubview(handle)
        handle.addSubview(leaf)
        return (window, box, hidden, handle, leaf)
    }

    @Test func aChainNamesEachViewItsFrameAlphaAndHiddenFlags() throws {
        let (window, box, hidden, handle, leaf) = tree()
        let chain = AppKitTracerBridge.describeChain(leaf, maxDepth: 8)
        #expect(chain.count >= 4)
        #expect(chain[0].className.hasSuffix("ButtonLikeView"))
        #expect(chain[0].identifier == "silo.test.leaf")
        // In the window: 10 + 50 + 5, 10 + 20 + 5.
        #expect(chain[0].frame == CGRect(x: 65, y: 35, width: 10, height: 10))
        #expect(chain[1].className == "WindowDragHandle.HandleView")
        #expect(chain[1].alpha == 0.5)
        #expect(chain[2].identifier == "silo.test.box")
        #expect(chain[2].frame == CGRect(x: 10, y: 10, width: 200, height: 100))
        #expect(chain[3].className == "NSView")

        let hiddenText = try #require(AppKitTracerBridge.describeChain(hidden).first)
        #expect(hiddenText.isHidden && hiddenText.isHiddenOrHasHiddenAncestor)
        #expect(hiddenText.text.contains("hidden"))
        #expect(AppKitTracerBridge.describeView(handle).contains("alpha=0.50"))
        #expect(AppKitTracerBridge.describeView(nil) == "none")
        #expect(AppKitTracerBridge.describeChain(leaf, maxDepth: 2).count == 2)
        #expect(AppKitTracerBridge.chainText(leaf).hasPrefix("ButtonLikeView#silo.test.leaf < WindowDragHandle.HandleView < NSView#silo.test.box"))

        // A view under a hidden one is hidden by its ancestor.
        box.isHidden = true
        let leafNow = AppKitTracerBridge.describe(leaf)
        #expect(!leafNow.isHidden && leafNow.isHiddenOrHasHiddenAncestor)
        #expect(leafNow.text.contains("hiddenAncestor"))
        window.close()
    }

    @Test func aViewTreeSummaryIsCompleteAndBounded() {
        let (window, _, _, _, _) = tree()
        let all = AppKitTracerBridge.summarizeViewTree(window.contentView, maxNodes: 80)
        #expect(all.count == 5)
        #expect(all[0].hasPrefix("0 NSView"))
        #expect(all[1].hasPrefix("1 NSView id=silo.test.box"))
        #expect(all[2].hasPrefix("2 NSView") && all[2].hasSuffix("hidden"))
        #expect(all[3].hasPrefix("2 WindowDragHandle.HandleView") && all[3].contains("alpha=0.50"))
        #expect(all[4].hasPrefix("3 ButtonLikeView id=silo.test.leaf"))

        let cut = AppKitTracerBridge.summarizeViewTree(window.contentView, maxNodes: 2)
        #expect(cut == Array(all.prefix(2)) + ["+3 more"])
        #expect(AppKitTracerBridge.summarizeViewTree(nil, maxNodes: 10).isEmpty)
        window.close()
    }
}

// ---------------------------------------------------------------------------------------------
// The window's rules
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeInvariantTests {
    /// The bridge holds the shell weakly, as the app's delegate owns it: the caller keeps it.
    private func setUp(_ shell: ShellState) -> (AppKitTracerBridge, AppTracer, Lines, NSWindow) {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        bridge.bind(shell: shell, store: nil, tracer: tracer)
        return (bridge, tracer, lines, offScreenWindow())
    }

    @Test func aHiddenOrDetachedFirstResponderIsCaughtWithoutStopping() {
        let shell = ShellState()
        let (bridge, tracer, lines, window) = setUp(shell)
        let responder = PlantedResponder(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(responder)
        #expect(window.makeFirstResponder(responder))

        bridge.checkInvariantsNow(window: window, trigger: "keyDown")
        #expect(tracer.failures.isEmpty)

        responder.plantedHidden = true
        bridge.checkInvariantsNow(window: window, trigger: "keyDown")
        #expect(kinds(tracer) == [.orphanedFirstResponder])

        responder.plantedHidden = false
        responder.plantedDetached = true
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        responder.plantedDetached = false
        #expect(kinds(tracer) == [.orphanedFirstResponder, .orphanedFirstResponder])

        // Each failure wrote a snapshot with the latest events.
        let dumps = lines.all.filter { $0.contains(#""reason":"failure:orphanedFirstResponder""#) }
        #expect(dumps.count == 2)
        #expect(dumps.allSatisfy { $0.contains(#""ring":[{"#) })
        window.close()
    }

    @Test func aBackdropLeftOverTheWindowWithNoPanelIsCaught() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        let marker = PanelBackdropMarkerNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        marker.markerID = SiloAccessibilityID.panelSecrets
        marker.bridge = bridge
        window.contentView?.addSubview(marker)
        #expect(bridge.mountedBackdrops[SiloAccessibilityID.panelSecrets] == 1)
        // The marker never takes a click.
        #expect(AppKitTracerBridge.hits(in: window, at: NSPoint(x: 200, y: 150)).content === window.contentView)

        // A panel is open: its backdrop belongs there.
        shell.panel = .secrets
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 200, y: 150))
        #expect(tracer.failures.isEmpty)

        // The panel is closed and the backdrop stayed.
        shell.panel = nil
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(kinds(tracer) == [.staleOverlayHit])
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 200, y: 150))
        #expect(kinds(tracer) == [.staleOverlayHit, .staleOverlayHit])

        // Gone, nothing more is reported.
        marker.removeFromSuperview()
        #expect(bridge.mountedBackdrops.isEmpty)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 200, y: 150))
        #expect(tracer.failures.count == 2)
        window.close()
    }

    @Test func aTopBarClickTakenByTheDragAreaIsCaughtAndOneReachingTheControlIsNot() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        // The top bar: the 40 points at the top of a content view that is not flipped.
        let handle = WindowDragHandle.HandleView(frame: NSRect(x: 0, y: 260, width: 400, height: 40))
        window.contentView?.addSubview(handle)
        // The Secrets button in SwiftUI's global space, top-left origin: x 300...330, y 5...35.
        bridge.noteTopBarControl(SiloAccessibilityID.topBarSecrets, frame: CGRect(x: 300, y: 5, width: 30, height: 30))
        let inButton = NSPoint(x: 315, y: 280)
        #expect(bridge.topBarControl(at: inButton, in: window) == SiloAccessibilityID.topBarSecrets)

        // Nothing draws the button in AppKit: the drag area under it takes the click.
        #expect(AppKitTracerBridge.hits(in: window, at: inButton).content === handle)
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(kinds(tracer) == [.topBarClickIntercepted])

        // A click on the bar's empty part is the drag area's to take.
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 100, y: 280))
        #expect(tracer.failures.count == 1)

        // The button lies over the drag area and takes its own click.
        let button = ButtonLikeView(frame: NSRect(x: 300, y: 265, width: 30, height: 30))
        window.contentView?.addSubview(button)
        #expect(AppKitTracerBridge.hits(in: window, at: inButton).content === button)
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(tracer.failures.count == 1)

        // A control the check does not cover is not checked.
        bridge.noteTopBarControl("silo.topBar.others", frame: CGRect(x: 100, y: 5, width: 30, height: 30))
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 115, y: 280))
        #expect(tracer.failures.count == 1)
        window.close()
    }

    @Test func panelsOnScreenThatDifferFromTheShellAreCaughtOnceSettled() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        bridge.windowIsShown = { _ in true }

        bridge.notePanelMounted(.secrets, mounted: true)
        // Before the change rests, the views may still be coming or going.
        bridge.checkInvariantsNow(window: window, trigger: "keyDown")
        #expect(tracer.failures.isEmpty)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(kinds(tracer) == [.panelLifecycleMismatch])

        shell.panel = .secrets
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 1)

        // The shell says Jump to while Secrets is still on screen.
        shell.panel = .jumpTo
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(kinds(tracer) == [.panelLifecycleMismatch, .panelLifecycleMismatch])

        // The list of computers counts too.
        shell.panel = nil
        bridge.notePanelMounted(.secrets, mounted: false)
        shell.showsSwitcher = true
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 3)
        bridge.noteSwitcherMounted(true)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 3)

        // A window off screen shows no panel, whatever the shell says.
        bridge.windowIsShown = { _ in false }
        shell.showsSwitcher = false
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 3)
        bridge.uninstall()
        window.close()
    }

    @Test func escapeThatLeavesTheWindowNotKeyIsCaughtOnlyWhileTheAppIsActive() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        bridge.windowIsShown = { _ in true }
        #expect(!window.isKeyWindow)

        bridge.appIsActive = { false }
        bridge.checkInvariantsNow(window: window, trigger: "escape.settle")
        #expect(tracer.failures.isEmpty)

        bridge.appIsActive = { true }
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.isEmpty)
        bridge.checkInvariantsNow(window: window, trigger: "escape.settle")
        #expect(kinds(tracer) == [.keyWindowLost])
        window.close()
    }

    @Test func checksAreOffWithoutValidation() {
        let tracer = AppTracer(
            config: TracerConfig(enabled: true, categories: .all, enableValidation: false, retainInMemory: true))
        let bridge = AppKitTracerBridge()
        let shell = ShellState()
        bridge.bind(shell: shell, store: nil, tracer: tracer)
        bridge.windowIsShown = { _ in true }
        let window = offScreenWindow()
        bridge.notePanelMounted(.secrets, mounted: true)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failedChecks == 0)
        window.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Snapshots
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeSnapshotTests {
    private struct Snapshot: Decodable {
        let record: String
        let reason: String
        let state: [String: [String: String]]
        let ring: [TraceEvent]
    }

    @Test func aSnapshotHoldsTheWindowAndTheShellAndNeverTheSecret() throws {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        let shell = ShellState()
        shell.panel = .secrets
        bridge.bind(shell: shell, store: nil, tracer: tracer)
        let window = offScreenWindow()
        bridge.attach(window: window)
        bridge.notePanelMounted(.secrets, mounted: true)
        bridge.noteTopBarControl(SiloAccessibilityID.topBarSecrets, frame: CGRect(x: 300, y: 5, width: 30, height: 30))

        // Enough views that the tree is cut, and a secret typed into its field.
        for i in 0..<120 {
            let view = NSView(frame: NSRect(x: i, y: 0, width: 1, height: 1))
            view.setAccessibilityIdentifier("silo.test.view\(i)")
            window.contentView?.addSubview(view)
        }
        let field = SecretTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        field.stringValue = "hunter2-do-not-trace"
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        bridge.observe(keyEvent(4, "h"))

        let text = tracer.dumpSnapshot(reason: "sigusr1")
        #expect(text.contains("[window]") && text.contains("[shell]"))

        let line = try #require(lines.all.last { $0.contains(#""record":"snapshot""#) })
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(line.utf8))
        #expect(snapshot.reason == "sigusr1")
        let windowState = try #require(snapshot.state["window"])
        #expect(windowState["attached"] == "true")
        #expect(windowState["secretFieldActive"] == "true")
        #expect(windowState["firstResponder"]?.isEmpty == false)
        #expect(windowState["viewTreeNodes"] == "81")
        #expect(windowState["viewTree.00"]?.hasPrefix("0 NSView") == true)
        // Every field stays within the tracer's bounds.
        #expect(windowState.count <= TraceText.maxFieldCount)
        #expect(windowState.values.allSatisfy { $0.utf8.count <= TraceText.maxFieldValueBytes })
        let shellState = try #require(snapshot.state["shell"])
        #expect(shellState["panel"] == "secrets")
        #expect(shellState["mountedPanels"] == "secrets")
        #expect(shellState["topBarControls"] == "1")
        #expect(shellState["topBarFrame.0"] == "silo.topBar.secrets 300,5,30,30")
        #expect(!snapshot.ring.isEmpty)
        #expect(snapshot.ring.contains { $0.name == "input.keyDown" && $0.fields["keyName"] == TraceRedaction.redactedToken })

        for written in lines.all + [text] {
            #expect(!written.contains("hunter2"))
        }
        bridge.uninstall()
        window.close()
    }
}
