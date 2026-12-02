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

/// A view that takes the keyboard, and can be made to look hidden, detached or inside another
/// window (as an open popover's view is when macOS exposes it on the parent's `firstResponder`).
private final class PlantedResponder: NSView {
    var plantedHidden = false
    var plantedDetached = false
    var plantedWindow: NSWindow?
    override var acceptsFirstResponder: Bool { true }
    override var isHiddenOrHasHiddenAncestor: Bool { plantedHidden || super.isHiddenOrHasHiddenAncestor }
    override var window: NSWindow? {
        if plantedDetached { return nil }
        return plantedWindow ?? super.window
    }
}

/// An off-screen window whose `isVisible` can be controlled in tests.
private final class PlantedWindow: NSWindow {
    var plantedVisible = true
    override var isVisible: Bool { plantedVisible }
}

/// A control of the top bar as AppKit sees it.
private final class ButtonLikeView: NSView {}

@MainActor
private func kinds(_ tracer: AppTracer) -> [TraceFailureKind] {
    tracer.failures.map(\.kind)
}

@MainActor
private func keyEvent(
    _ keyCode: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false,
    type: NSEvent.EventType = .keyDown, window: NSWindow? = nil
) -> NSEvent {
    NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window?.windowNumber ?? 0,
        context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: isARepeat,
        keyCode: keyCode)!
}

/// A content view whose origin is at the top left, as SwiftUI's hosting view's is.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Lets the checks the bridge put off run, on the main actor's next turns.
@MainActor
private func drainDeferredChecks(_ bridge: AppKitTracerBridge) async {
    for _ in 0..<200 where bridge.pendingDeferredCheckCount > 0 {
        await Task.yield()
    }
}

/// What the process does on `SIGUSR1`, as the raw value of its handler.
private func sigusr1Disposition() -> Int {
    var current = sigaction()
    _ = sigaction(SIGUSR1, nil, &current)
    return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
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
        let bridge = AppKitTracerBridge(signalDumpInterval: 0)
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
        #expect(keys == ["printable", "cmd+k", "escape", "return"])
        #expect(tracer.capturedEvents.filter { $0.name == "input.secretInput" }.count == 1)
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

    @Test func aVisibleChildPopoverResponderIsAllowedWhileClosedDetachedOrUnrelatedOnesAreCaught() {
        let shell = ShellState()
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        bridge.bind(shell: shell, store: nil, tracer: tracer)
        let window = PlantedWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 300), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.plantedVisible = true

        let responder = PlantedResponder(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(responder)
        func plantResponder(in targetWindow: NSWindow) {
            responder.plantedWindow = nil
            #expect(window.makeFirstResponder(responder))
            #expect(window.firstResponder === responder)
            responder.plantedWindow = targetWindow
        }

        let popoverWindow = PlantedWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 100), styleMask: [.borderless],
            backing: .buffered, defer: false)
        popoverWindow.isReleasedWhenClosed = false
        window.addChildWindow(popoverWindow, ordered: .above)
        plantResponder(in: popoverWindow)

        // Live visible child window: allowed by tracer, and neither release helper steals focus.
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(tracer.failures.isEmpty)
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === responder)
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(window.firstResponder === responder)

        // Hidden view inside a visible child window: caught and released.
        responder.plantedHidden = true
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(kinds(tracer) == [.orphanedFirstResponder])
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        responder.plantedHidden = false

        // Hidden child window while the main window is visible: caught and released by both helpers.
        plantResponder(in: popoverWindow)
        popoverWindow.plantedVisible = false
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(kinds(tracer) == [.orphanedFirstResponder, .orphanedFirstResponder])
        let hiddenChildEvent = tracer.capturedEvents.last { $0.name == "invariant.fail" }
        #expect(hiddenChildEvent?.fields["responderWindowIsChild"] == "true")
        #expect(hiddenChildEvent?.fields["responderWindowVisible"] == "false")
        #expect(hiddenChildEvent?.fields["requireVisibleChild"] == "true")
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        plantResponder(in: popoverWindow)
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)

        // Grandchild window under a hidden intermediate child window: caught and released.
        let nestedPopover = PlantedWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 120, height: 80), styleMask: [.borderless],
            backing: .buffered, defer: false)
        nestedPopover.isReleasedWhenClosed = false
        popoverWindow.addChildWindow(nestedPopover, ordered: .above)
        popoverWindow.plantedVisible = true
        plantResponder(in: nestedPopover)
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(tracer.failures.count == 2)
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === responder)
        popoverWindow.plantedVisible = false
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(tracer.failures.count == 3)
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        popoverWindow.removeChildWindow(nestedPopover)

        // Detached child window (popover closed): caught and released.
        popoverWindow.plantedVisible = true
        plantResponder(in: popoverWindow)
        window.removeChildWindow(popoverWindow)
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(tracer.failures.count == 4)
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)

        // Unrelated window: caught and released.
        let otherWindow = offScreenWindow()
        plantResponder(in: otherWindow)
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(tracer.failures.count == 5)
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)

        // Closing a panel still releases focus from an in-window text field.
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 120, height: 22))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        ShellState.releaseDismissedPanelFocus(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        #expect(kinds(tracer) == Array(repeating: .orphanedFirstResponder, count: 5))

        responder.plantedWindow = nil
        nestedPopover.close()
        otherWindow.close()
        popoverWindow.close()
        window.close()
    }

    @Test func closingAPanelReleasesTextFieldFocusBeforeItFadesOut() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        let previousWindow = SiloMainWindow.current
        SiloMainWindow.current = window
        defer { SiloMainWindow.current = previousWindow }

        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 22))
        window.contentView?.addSubview(field)
        shell.open(.newComputer)
        #expect(window.makeFirstResponder(field))
        #expect(window.firstResponder !== window.contentView)

        shell.close()
        field.removeFromSuperview()
        bridge.checkInvariantsNow(window: window, trigger: "firstResponder")
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        #expect(tracer.failures.isEmpty)

        // An already-hidden responder is cleared on disappear without disturbing a visible field.
        let visibleField = NSTextField(frame: NSRect(x: 20, y: 60, width: 200, height: 22))
        window.contentView?.addSubview(visibleField)
        #expect(window.makeFirstResponder(visibleField))
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder !== window.contentView && window.firstResponder !== window)
        visibleField.isHidden = true
        ShellState.releaseOrphanedResponder(in: window)
        #expect(window.firstResponder === window.contentView || window.firstResponder === window)
        #expect(tracer.failures.isEmpty)
        window.close()
    }

    @Test func aBackdropTapWithNoPanelOpenIsCaughtAndOneWithAPanelOpenIsNot() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)

        // A tap that closes an open panel lands while the panel is still open.
        shell.open(.secrets)
        bridge.noteBackdropTap(panel: SiloAccessibilityID.panelSecrets)
        #expect(tracer.failures.isEmpty)

        // A tap on a backdrop that is going or gone lands with no panel open.
        shell.close()
        bridge.noteBackdropTap(panel: SiloAccessibilityID.panelSecrets)
        #expect(kinds(tracer) == [.staleOverlayHit])

        // A tap on an outgoing panel's backdrop after another panel opened is also caught.
        shell.open(.jumpTo)
        bridge.noteBackdropTap(panel: SiloAccessibilityID.panelSecrets)
        #expect(kinds(tracer) == [.staleOverlayHit, .staleOverlayHit])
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
        shell.open(.secrets)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: NSPoint(x: 200, y: 150))
        #expect(tracer.failures.isEmpty)

        // The panel is closed and the backdrop stayed.
        shell.close()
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

        shell.open(.secrets)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 1)

        // The shell says Jump to while Secrets is still on screen.
        shell.open(.jumpTo)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(kinds(tracer) == [.panelLifecycleMismatch, .panelLifecycleMismatch])

        // The list of computers counts too.
        shell.close()
        bridge.notePanelMounted(.secrets, mounted: false)
        shell.openSwitcher()
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 3)
        bridge.noteSwitcherMounted(true)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.count == 3)

        // A window off screen shows no panel, whatever the shell says.
        bridge.windowIsShown = { _ in false }
        shell.closeSwitcher()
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
        shell.open(.secrets)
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
        #expect(snapshot.ring.contains { $0.name == "input.secretInput" && $0.fields.keys.sorted() == ["window"] })
        #expect(!snapshot.ring.contains { $0.name == "input.keyDown" })

        for written in lines.all + [text] {
            #expect(!written.contains("hunter2"))
        }
        bridge.uninstall()
        window.close()
    }
}

// ---------------------------------------------------------------------------------------------
// What a secret's field gives away
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeSecretFieldTests {
    @Test func typingASecretLeavesNoKeyCountTimingOrModifier() {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        bridge.secureEventInputEnabled = { false }
        let window = offScreenWindow()
        bridge.bind(shell: ShellState(), store: nil, tracer: tracer)
        bridge.attach(window: window)
        let field = SecretTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(tracer.isSecretFieldActive)

        let inputBefore = tracer.capturedEvents.filter { $0.category == "input" }.count
        for (code, text) in zip([0, 1, 2, 3, 4, 5, 6, 7, 8, 9] as [UInt16], "asdfhgzxcv") {
            bridge.observe(keyEvent(code, String(text), modifiers: code.isMultiple(of: 2) ? [.shift] : []))
        }
        bridge.observe(keyEvent(51, "\u{7f}"))
        bridge.observe(keyEvent(117, "\u{7f}"))
        for arrow: UInt16 in [123, 124, 125, 126] { bridge.observe(keyEvent(arrow, "")) }
        bridge.observe(keyEvent(49, " "))
        bridge.observe(keyEvent(56, "", modifiers: [.shift], type: .flagsChanged))
        bridge.observe(keyEvent(56, "", modifiers: [], type: .flagsChanged))
        bridge.observe(keyEvent(9, "v", modifiers: [.command]))

        // Eighteen keys and two modifier changes: one marker, with no count in it.
        let typed = tracer.capturedEvents.filter { $0.category == "input" }.dropFirst(inputBefore)
        #expect(typed.map(\.name) == ["input.secretInput"])
        // An event made here belongs to no window.
        #expect(typed.first?.fields == ["window": "none"])

        // The keys that leave or confirm the field are still named, without modifiers or repeat.
        bridge.observe(keyEvent(53, "\u{1b}", modifiers: [.shift], isARepeat: true))
        bridge.observe(keyEvent(36, "\r", modifiers: [.option]))
        bridge.observe(keyEvent(76, "\u{3}"))
        bridge.observe(keyEvent(48, "\t", modifiers: [.shift]))
        let named = tracer.capturedEvents.filter { $0.name == "input.keyDown" }
        #expect(named.map { $0.fields["keyName"] ?? "" } == ["escape", "return", "return", "tab"])
        for event in named {
            #expect(event.fields["modifiers"] == TraceRedaction.redactedToken)
            #expect(event.fields["isRepeat"] == nil)
        }
        #expect(!tracer.capturedEvents.contains { $0.name == "input.flagsChanged" })
        for event in tracer.capturedEvents {
            for value in event.fields.values {
                #expect(!["a", "s", "z", "v", " ", "shift", "cmd"].contains(value), "\(event.name) carries \(value)")
            }
        }

        // The keyboard leaves the field and comes back: one new marker, and modifiers outside it again.
        _ = window.makeFirstResponder(nil)
        bridge.observe(keyEvent(56, "", modifiers: [.shift], type: .flagsChanged))
        #expect(tracer.capturedEvents.last?.name == "input.flagsChanged")
        #expect(window.makeFirstResponder(field))
        bridge.observe(keyEvent(0, "a"))
        bridge.observe(keyEvent(1, "s"))
        #expect(tracer.capturedEvents.filter { $0.name == "input.secretInput" }.count == 2)
        bridge.uninstall()
        window.close()
    }

    @Test func theWidthOfASecretFieldsEditorNeverReachesTheTrace() throws {
        let window = offScreenWindow()
        let field = NSSecureTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        // An editor grown by a long secret, wider than the field and the window.
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 1200, height: 20))
        field.addSubview(editor)

        #expect(AppKitTracerBridge.isInsideSecretField(editor))
        #expect(AppKitTracerBridge.isInsideSecretField(field))
        #expect(!AppKitTracerBridge.isInsideSecretField(try #require(window.contentView)))
        let described = AppKitTracerBridge.describe(editor)
        #expect(described.frame == nil)
        #expect(described.text.contains("frame=" + TraceRedaction.redactedToken))
        #expect(!described.text.contains("1200"))
        // The field keeps the frame its layout gives it.
        #expect(AppKitTracerBridge.describe(field).frame == CGRect(x: 10, y: 10, width: 200, height: 24))

        // The tree lists the field and nothing inside it, not even in the count of what was cut.
        let lines = AppKitTracerBridge.summarizeViewTree(window.contentView, maxNodes: 80)
        #expect(lines.count == 2)
        #expect(lines[1].hasPrefix("1 NSSecureTextField") && lines[1].contains("frame=10,10,200,24"))
        #expect(!lines.joined().contains("1200") && !lines.joined().contains("NSTextView"))
        #expect(AppKitTracerBridge.summarizeViewTree(window.contentView, maxNodes: 1).last == "+1 more")

        // The real editor of a secret field, with the keyboard, is described without its frame.
        let secret = SecretTextField(frame: NSRect(x: 10, y: 60, width: 200, height: 24))
        window.contentView?.addSubview(secret)
        #expect(window.makeFirstResponder(secret))
        let realEditor = try #require(window.firstResponder as? NSTextView)
        realEditor.string = String(repeating: "x", count: 400)
        #expect(AppKitTracerBridge.isInsideSecretField(realEditor))
        #expect(AppKitTracerBridge.describeResponder(realEditor).contains("frame=" + TraceRedaction.redactedToken))
        let all = AppKitTracerBridge.summarizeViewTree(window.contentView, maxNodes: 80)
        #expect(all.count == 3)
        #expect(!all.contains { $0.contains("frame=" + TraceRedaction.redactedToken) })
        window.close()
    }

    @Test func aSecretFieldThatLosesTheKeyboardSilentlyStopsCountingAsOne() {
        let tracer = fullTracer(Lines())
        let bridge = AppKitTracerBridge()
        bridge.secureEventInputEnabled = { false }
        let window = offScreenWindow()
        bridge.bind(shell: ShellState(), store: nil, tracer: tracer)
        bridge.attach(window: window)

        // The field said it has the keyboard, then was disabled and never said it lost it.
        bridge.noteSecretFieldFocus(true)
        #expect(bridge.explicitSecretFieldFocused && tracer.isSecretFieldActive)
        let other = PlantedResponder(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(other)
        #expect(window.makeFirstResponder(other))
        #expect(!bridge.explicitSecretFieldFocused)
        #expect(!tracer.isSecretFieldActive)
        bridge.observe(keyEvent(40, "k", modifiers: [.command]))
        #expect(tracer.capturedEvents.last?.fields["keyName"] == "cmd+k")
        bridge.uninstall()
        window.close()
    }
}

// ---------------------------------------------------------------------------------------------
// Fixes to the checks and to what the bridge follows
// ---------------------------------------------------------------------------------------------

@Suite @MainActor struct AppKitTracerBridgeLifecycleTests {
    private func setUp(_ shell: ShellState) -> (AppKitTracerBridge, AppTracer, Lines, NSWindow) {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let bridge = AppKitTracerBridge()
        bridge.bind(shell: shell, store: nil, tracer: tracer)
        return (bridge, tracer, lines, offScreenWindow())
    }

    @Test func aPanelReopenedWhileItsOldViewFadesOutStaysMounted() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        bridge.windowIsShown = { _ in true }
        shell.open(.jumpTo)

        // The new view appears before the old one has finished going.
        bridge.notePanelMounted(.jumpTo, mounted: true)
        bridge.notePanelMounted(.jumpTo, mounted: true)
        bridge.notePanelMounted(.jumpTo, mounted: false)
        #expect(bridge.mountedPanelCounts[.jumpTo] == 1)
        #expect(bridge.mountedPanels == ["jumpTo"])
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.isEmpty)

        // The switcher's list is counted the same way.
        shell.close()
        bridge.notePanelMounted(.jumpTo, mounted: false)
        bridge.notePanelMounted(.jumpTo, mounted: false)
        #expect(bridge.mountedPanelCounts.isEmpty)
        shell.openSwitcher()
        bridge.noteSwitcherMounted(true)
        bridge.noteSwitcherMounted(true)
        bridge.noteSwitcherMounted(false)
        #expect(bridge.switcherMountCount == 1 && bridge.switcherMounted)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(tracer.failures.isEmpty)

        // A count never goes below zero, and a real difference is still caught.
        bridge.noteSwitcherMounted(false)
        bridge.noteSwitcherMounted(false)
        #expect(bridge.switcherMountCount == 0)
        bridge.checkInvariantsNow(window: window, trigger: "settle")
        #expect(kinds(tracer) == [.panelLifecycleMismatch])
        bridge.uninstall()
        window.close()
    }

    @Test func aTopBarClickDuringABackdropsFadeOutIsNotCaught() async throws {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        let button = ButtonLikeView(frame: NSRect(x: 300, y: 265, width: 30, height: 30))
        window.contentView?.addSubview(button)
        bridge.noteTopBarControl(SiloAccessibilityID.topBarSecrets, frame: CGRect(x: 300, y: 5, width: 30, height: 30))
        let marker = PanelBackdropMarkerNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        marker.markerID = SiloAccessibilityID.panelSecrets
        marker.bridge = bridge
        window.contentView?.addSubview(marker)
        let inButton = NSPoint(x: 315, y: 280)

        // The panel has just closed: its backdrop is still fading out over the button.
        bridge.noteShellChanged("panel.close", before: .panel(.secrets), shell: shell)
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(tracer.failures.isEmpty)

        // Once the close has settled, a backdrop still there is caught.
        try await Task.sleep(for: AppKitTracerBridge.settleDelay + .milliseconds(100))
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(Set(kinds(tracer)) == [.staleOverlayHit, .topBarClickIntercepted])
        bridge.uninstall()
        window.close()
    }

    @Test func aTopBarClickIsPlacedRightInAFlippedContentView() {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        window.contentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        // The top bar of a flipped view: its first 40 points.
        let handle = WindowDragHandle.HandleView(frame: NSRect(x: 0, y: 0, width: 400, height: 40))
        window.contentView?.addSubview(handle)
        bridge.noteTopBarControl(SiloAccessibilityID.topBarSecrets, frame: CGRect(x: 300, y: 5, width: 30, height: 30))
        let inButton = NSPoint(x: 315, y: 280)
        #expect(bridge.topBarControl(at: inButton, in: window) == SiloAccessibilityID.topBarSecrets)
        #expect(bridge.topBarControl(at: NSPoint(x: 315, y: 20), in: window) == nil)

        #expect(AppKitTracerBridge.hits(in: window, at: inButton).content === handle)
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(kinds(tracer) == [.topBarClickIntercepted])

        let button = ButtonLikeView(frame: NSRect(x: 300, y: 5, width: 30, height: 30))
        window.contentView?.addSubview(button)
        #expect(AppKitTracerBridge.hits(in: window, at: inButton).content === button)
        bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inButton)
        #expect(tracer.failures.count == 1)
        window.close()
    }

    @Test func aTopBarClickTakenByTheTitleBarIsCaught() throws {
        for flipped in [false, true] {
            let shell = ShellState()
            let (bridge, tracer, lines, window) = setUp(shell)
            if flipped { window.contentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 300)) }
            // A control laid 10 points above the content, where the window's title bar is.
            bridge.noteTopBarControl(SiloAccessibilityID.topBarOverview, frame: CGRect(x: 300, y: -25, width: 30, height: 30))
            let inTitleBar = NSPoint(x: 315, y: 310)
            #expect(bridge.topBarControl(at: inTitleBar, in: window) == SiloAccessibilityID.topBarOverview)
            let hits = AppKitTracerBridge.hits(in: window, at: inTitleBar)
            #expect(hits.content == nil)
            #expect(hits.theme != nil)

            bridge.checkInvariantsNow(window: window, trigger: "mouseDown", clickedPoint: inTitleBar)
            #expect(kinds(tracer) == [.topBarClickIntercepted])
            #expect(lines.all.contains { $0.contains(#""themeHitInContent":"false""#) })
            window.close()
        }
    }

    @Test func aFrameOrPointThatIsNotFiniteIsWrittenAsZero() {
        let descriptor = AppKitTracerBridge.ViewDescriptor(
            className: "NSView", identifier: nil, role: nil,
            frame: CGRect(x: .nan, y: .infinity, width: -.infinity, height: 1e300), alpha: .nan,
            isHidden: false, isHiddenOrHasHiddenAncestor: false)
        #expect(descriptor.text.contains("frame=0,0,0,0"))
        #expect(AppKitTracerBridge.pointText(NSPoint(x: CGFloat.nan, y: -CGFloat.infinity)) == "0,0")
        #expect(AppKitTracerBridge.rectText(CGRect(x: 1.4, y: 2.6, width: 3, height: 4)) == "1,3,3,4")
    }

    @Test func checksAskedFromAppKitCallbacksRunOnceOnTheNextTurn() async throws {
        let shell = ShellState()
        let (bridge, tracer, _, window) = setUp(shell)
        bridge.secureEventInputEnabled = { false }
        bridge.attach(window: window)
        let first = PlantedResponder(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        let second = PlantedResponder(frame: NSRect(x: 0, y: 30, width: 50, height: 20))
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)

        // Two focus changes in one turn, and the view that took the keyboard taken out of the
        // window after them. A check inside the callbacks would see it in place; the one check
        // after sees it gone.
        #expect(window.makeFirstResponder(first))
        #expect(window.makeFirstResponder(second))
        second.plantedDetached = true
        #expect(tracer.failures.isEmpty)
        #expect(bridge.pendingDeferredCheckCount == 1)
        await drainDeferredChecks(bridge)
        #expect(bridge.pendingDeferredCheckCount == 0)
        #expect(kinds(tracer) == [.orphanedFirstResponder])

        // Keys pressed in the window are checked the same way.
        let keyWindow = try #require(keyEvent(0, "a", window: window).window)
        #expect(keyWindow === window)
        second.plantedDetached = false
        for _ in 0..<3 { bridge.observe(keyEvent(0, "a", window: window)) }
        second.plantedDetached = true
        #expect(tracer.failures.count == 1)
        #expect(bridge.pendingDeferredCheckCount == 1)
        await drainDeferredChecks(bridge)
        #expect(kinds(tracer) == [.orphanedFirstResponder, .orphanedFirstResponder])

        // Uninstalling drops a check still waiting.
        bridge.observe(keyEvent(0, "a", window: window))
        #expect(bridge.pendingDeferredCheckCount == 1)
        bridge.uninstall()
        #expect(bridge.pendingDeferredCheckCount == 0)
        await Task.yield()
        #expect(tracer.failures.count == 2)
        window.close()
    }

    @Test func aWindowThatClosesIsNoLongerFollowed() {
        let (bridge, tracer, _, window) = setUp(ShellState())
        bridge.attach(window: window)
        #expect(bridge.observedWindowCount == 1)
        window.close()
        #expect(bridge.observedWindowCount == 0)
        #expect(tracer.capturedEvents.last?.name == "focus.windowDetached")

        let next = offScreenWindow()
        bridge.attach(window: next)
        #expect(bridge.observedWindowCount == 1)
        bridge.uninstall()
        next.close()
    }

    @Test func signalDumpsAreLimitedToOneASecond() {
        let lines = Lines()
        let tracer = fullTracer(lines)
        let limited = AppKitTracerBridge()
        limited.bind(shell: ShellState(), store: nil, tracer: tracer)
        for _ in 0..<5 { limited.dumpOnSignal() }
        #expect(lines.all.filter { $0.contains(#""reason":"sigusr1""#) }.count == 1)
        limited.uninstall()

        let other = Lines()
        let unlimited = AppKitTracerBridge(signalDumpInterval: 0)
        unlimited.bind(shell: ShellState(), store: nil, tracer: fullTracer(other))
        for _ in 0..<3 { unlimited.dumpOnSignal() }
        #expect(other.all.filter { $0.contains(#""reason":"sigusr1""#) }.count == 3)
        unlimited.uninstall()
    }

    /// Runs in one turn of the main actor, so no other test sees the signal's disposition change.
    @Test func quittingKeepsTheSignalIgnoredAndAnUninstallRestoresIt() {
        let before = sigusr1Disposition()
        let ignored = unsafeBitCast(SIG_IGN, to: Int.self)

        let restoring = AppKitTracerBridge(signalDumpInterval: 0)
        restoring.install(shell: ShellState(), store: nil, tracer: fullTracer(Lines()))
        #expect(restoring.hasSignalSource)
        #expect(sigusr1Disposition() == ignored)
        restoring.uninstall()
        #expect(sigusr1Disposition() == before)

        let quitting = AppKitTracerBridge(signalDumpInterval: 0)
        quitting.install(shell: ShellState(), store: nil, tracer: fullTracer(Lines()))
        quitting.uninstall(restoreSignal: false)
        #expect(!quitting.hasSignalSource)
        #expect(sigusr1Disposition() == ignored)

        // Back to what the process did before.
        var previous = sigaction()
        previous.__sigaction_u.__sa_handler = unsafeBitCast(before, to: sig_t?.self)
        sigemptyset(&previous.sa_mask)
        _ = sigaction(SIGUSR1, &previous, nil)
        #expect(sigusr1Disposition() == before)
    }
}
