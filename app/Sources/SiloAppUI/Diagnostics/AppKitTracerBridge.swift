import AppKit
import Carbon.HIToolbox
import SiloAppCore
import SwiftUI

// What `AppTracer` sees of AppKit: clicks and keys as the app receives them, where each click
// lands, which view holds the keyboard, and the window's state on `SIGUSR1`. It only observes:
// every event goes on to the app untouched. With tracing off, `install` returns before it adds
// any event monitor, observer or signal source.
//
// What is typed never reaches the trace. A key is named by its key code alone, and only when it
// is a key that moves or edits (Escape, Return, Tab, the arrows); any other key is `printable`.
// While a field that takes a secret has the keyboard, nothing tells how a secret is typed: only
// Escape, Return and Tab are recorded, without modifiers or repeat state; any other key leaves
// at most one `input.secretInput` marker for the whole time the field has the keyboard, with no
// count; no modifier change is recorded; and the field's editor, whose width grows with what is
// typed, is never measured.

/// Feeds `AppTracer` from AppKit and checks the rules of the window's layers.
@MainActor
final class AppKitTracerBridge {
    static let shared = AppKitTracerBridge()

    /// How long after a panel opens or closes its views have finished coming or going: longer
    /// than the panels' transition.
    static let settleDelay: Duration = .milliseconds(350)
    /// The top bar's controls whose clicks `topBarClickIntercepted` checks.
    static let topBarControlIDs: Set<String> = [
        SiloAccessibilityID.topBarNewComputer, SiloAccessibilityID.topBarSecrets, SiloAccessibilityID.topBarJumpTo,
        SiloAccessibilityID.topBarOverview, SiloAccessibilityID.topBarConnection,
    ]
    /// The most views a state dump lists.
    static let dumpedViewNodes = 80

    private(set) var tracer: AppTracer?
    private weak var shell: ShellState?
    private weak var store: SiloStore?

    private var monitors: [Any] = []
    private var signalSource: DispatchSourceSignal?
    /// What `SIGUSR1` did before the bridge made the process ignore it.
    private var previousSignalAction: sigaction?
    /// The least time between two dumps that `SIGUSR1` asks for, so a flood of signals cannot
    /// spend the trace's byte budget.
    private let signalDumpInterval: Duration
    private var lastSignalDump: ContinuousClock.Instant?
    private var dumperNames: [String] = []
    private var windows: [ObjectIdentifier: WindowObservation] = [:]
    /// The main window: the one the checks run on.
    private weak var primaryWindow: NSWindow?

    /// How many views of each panel are on screen. A panel closed and opened again quickly has
    /// two for a moment: the one fading out and the new one.
    private(set) var mountedPanelCounts: [ShellPanel: Int] = [:]
    /// How many views of the computer switcher are on screen, counted as the panels are.
    private(set) var switcherMountCount = 0
    /// The backdrops on screen, by the identifier of their panel.
    private(set) var mountedBackdrops: [String: Int] = [:]
    /// Where each of the top bar's controls is, in SwiftUI's global space: top-left origin, in
    /// points of the window's content.
    private(set) var topBarControls: [String: CGRect] = [:]
    /// A `SecureSecretField` said it has the keyboard.
    private(set) var explicitSecretFieldFocused = false
    /// The one `input.secretInput` marker of the time a secret's field has the keyboard is
    /// written; cleared when the keyboard leaves it.
    private var emittedSecretInputForCurrentFocus = false
    private var settleTask: Task<Void, Never>?
    /// Checks asked for from inside an AppKit callback, run on the main actor's next turn: one
    /// for each window and trigger, however many times it was asked meanwhile.
    private var deferredChecks: [DeferredCheckKey: Task<Void, Never>] = [:]
    private var escapePending = false
    private var lastShellChange: ContinuousClock.Instant?

    /// Whether the app is the active one.
    var appIsActive: () -> Bool = { NSApp?.isActive ?? false }
    /// Whether `window` is on screen.
    var windowIsShown: (NSWindow) -> Bool = { $0.isVisible }
    /// Whether secure event input is on, in this app or another one.
    var secureEventInputEnabled: () -> Bool = { IsSecureEventInputEnabled() }

    /// `signalDumpInterval` is the least time between two dumps that `SIGUSR1` asks for, in
    /// seconds.
    init(signalDumpInterval: TimeInterval = 1.0) {
        self.signalDumpInterval = .seconds(max(signalDumpInterval, 0))
    }

    isolated deinit {
        uninstall()
    }

    // -----------------------------------------------------------------------------------------
    // Install
    // -----------------------------------------------------------------------------------------

    /// Starts observing, when `tracer` is on: the event monitors its categories need, the
    /// `SIGUSR1` dump and the state dumpers. Off, it returns at once and adds nothing.
    func install(shell: ShellState, store: SiloStore?, tracer: AppTracer = .shared) {
        guard tracer.isEnabled, self.tracer == nil else { return }
        bind(shell: shell, store: store, tracer: tracer)
        installMonitors(tracer)
        installSignalSource()
        if let window = SiloMainWindow.current { attach(window: window) }
    }

    /// Ties the bridge to `shell`, `store` and `tracer` and adds its state dumpers, without
    /// any event monitor or signal source: what is left reacts only to the calls it is given.
    func bind(shell: ShellState?, store: SiloStore?, tracer: AppTracer) {
        guard tracer.isEnabled else { return }
        self.tracer = tracer
        self.shell = shell
        self.store = store
        tracer.registerStateDumper(name: "window") { [weak self] in self?.windowState() }
        tracer.registerStateDumper(name: "shell") { [weak self] in self?.shellState() }
        dumperNames = ["window", "shell"]
    }

    /// Removes every monitor, observer, signal source and dumper the bridge added. With
    /// `restoreSignal` false, `SIGUSR1` stays ignored: the app calls it so while it quits, so a
    /// late `kill -USR1` cannot end it before it has finished.
    func uninstall(restoreSignal: Bool = true) {
        settleTask?.cancel()
        settleTask = nil
        for task in deferredChecks.values { task.cancel() }
        deferredChecks = [:]
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        if let source = signalSource {
            source.cancel()
            signalSource = nil
        }
        if restoreSignal, var previous = previousSignalAction {
            _ = sigaction(SIGUSR1, &previous, nil)
        }
        previousSignalAction = nil
        lastSignalDump = nil
        for observation in windows.values { observation.invalidate() }
        windows = [:]
        for name in dumperNames { tracer?.unregisterStateDumper(name: name) }
        dumperNames = []
        tracer = nil
        shell = nil
        store = nil
        primaryWindow = nil
        mountedPanelCounts = [:]
        switcherMountCount = 0
        mountedBackdrops = [:]
        topBarControls = [:]
        explicitSecretFieldFocused = false
        emittedSecretInputForCurrentFocus = false
        escapePending = false
        lastShellChange = nil
    }

    var isInstalled: Bool { tracer != nil }
    var installedMonitorCount: Int { monitors.count }
    var hasSignalSource: Bool { signalSource != nil }
    var registeredDumperNames: [String] { dumperNames }
    var observedWindowCount: Int { windows.count }
    var pendingDeferredCheckCount: Int { deferredChecks.count }

    /// The panels whose views are on screen, by `ShellPanel.traceName`.
    var mountedPanels: Set<String> { Set(mountedPanelCounts.filter { $0.value > 0 }.map(\.key.traceName)) }
    /// Whether a view of the computer switcher is on screen.
    var switcherMounted: Bool { switcherMountCount > 0 }

    private func installMonitors(_ tracer: AppTracer) {
        guard !tracer.config.categories.isDisjoint(with: [.input, .hitTest, .invariants]) else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .keyDown, .flagsChanged]
        let monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
        if let monitor { monitors.append(monitor) }
    }

    /// `SIGUSR1` writes a snapshot and leaves the app running. The signal itself is ignored, so
    /// its default action, which ends the process, never runs; the dispatch source still hears it.
    /// When the process cannot be made to ignore it, no source is added and the signal keeps
    /// what it did.
    private func installSignalSource() {
        var ignore = sigaction()
        ignore.__sigaction_u.__sa_handler = SIG_IGN
        sigemptyset(&ignore.sa_mask)
        ignore.sa_flags = 0
        var previous = sigaction()
        guard sigaction(SIGUSR1, &ignore, &previous) == 0 else { return }
        previousSignalAction = previous
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.dumpOnSignal() }
        }
        source.resume()
        signalSource = source
    }

    /// Writes the snapshot `SIGUSR1` asks for, at most once each `signalDumpInterval`.
    func dumpOnSignal() {
        guard let tracer else { return }
        let now = ContinuousClock.now
        if let last = lastSignalDump, now - last < signalDumpInterval { return }
        lastSignalDump = now
        tracer.dumpSnapshot(reason: "sigusr1")
        tracer.flush()
    }

    // -----------------------------------------------------------------------------------------
    // Windows
    // -----------------------------------------------------------------------------------------

    /// Follows `window`'s key and main state, full screen and first responder, and makes it the
    /// window the checks run on, until the window closes.
    func attach(window: NSWindow) {
        guard let tracer else { return }
        primaryWindow = window
        // A window that is gone may have left its identifier to a new one.
        for (key, observation) in windows where observation.window == nil {
            observation.invalidate()
            windows[key] = nil
        }
        let key = ObjectIdentifier(window)
        guard windows[key] == nil else { return }
        let observation = WindowObservation(window: window)
        let center = NotificationCenter.default
        let names: [(Notification.Name, String)] = [
            (NSWindow.didBecomeKeyNotification, "focus.windowDidBecomeKey"),
            (NSWindow.didResignKeyNotification, "focus.windowDidResignKey"),
            (NSWindow.didBecomeMainNotification, "focus.windowDidBecomeMain"),
            (NSWindow.willEnterFullScreenNotification, "focus.windowWillEnterFullScreen"),
            (NSWindow.didExitFullScreenNotification, "focus.windowDidExitFullScreen"),
        ]
        for (name, eventName) in names {
            let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.windowChanged(eventName, window: window)
                }
            }
            observation.tokens.append(token)
        }
        let closing = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) {
            [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.detach(window: window)
            }
        }
        observation.tokens.append(closing)
        observation.firstResponder = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated { self?.firstResponderChanged(in: window) }
        }
        windows[key] = observation
        tracer.record(category: .focus, name: "focus.windowAttached", fields: windowFields(window))
    }

    func detach(window: NSWindow) {
        guard let tracer else { return }
        windows.removeValue(forKey: ObjectIdentifier(window))?.invalidate()
        if primaryWindow === window { primaryWindow = nil }
        tracer.record(category: .focus, name: "focus.windowDetached", fields: windowFields(window))
    }

    private func windowChanged(_ name: String, window: NSWindow) {
        tracer?.record(category: .focus, name: name, fields: windowFields(window))
    }

    private func firstResponderChanged(in window: NSWindow) {
        guard let tracer else { return }
        // A disabled `SecureSecretField` loses the keyboard without saying so: the responder
        // that took it is what counts.
        if !Self.isSecretResponder(window.firstResponder, secureEventInput: false) {
            explicitSecretFieldFocused = false
        }
        syncSecretField(window: window)
        tracer.record(category: .focus, name: "focus.firstResponder", fields: responderFields(window))
        if window === primaryWindow { scheduleDeferredCheck(window: window, trigger: "firstResponder") }
    }

    private func windowFields(_ window: NSWindow) -> [String: String] {
        [
            "isKeyWindow": String(window.isKeyWindow), "isMainWindow": String(window.isMainWindow),
            "visible": String(window.isVisible), "fullScreen": String(window.styleMask.contains(.fullScreen)),
            "appActive": String(appIsActive()), "main": String(window === primaryWindow),
        ]
    }

    private func responderFields(_ window: NSWindow) -> [String: String] {
        let responder = window.firstResponder
        var fields = [
            "firstResponder": Self.describeResponder(responder),
            "secretFieldActive": String(tracer?.isSecretFieldActive ?? false),
        ]
        if let view = responder as? NSView {
            fields["attached"] = String(view.window != nil)
            fields["hiddenOrHasHiddenAncestor"] = String(view.isHiddenOrHasHiddenAncestor)
            fields["a11yId"] = view.accessibilityIdentifier()
        }
        return fields
    }

    // -----------------------------------------------------------------------------------------
    // What the views report
    // -----------------------------------------------------------------------------------------

    /// The shell's panel or list changed: `name` says how, `before` what showed.
    func noteShellChanged(_ name: String, before: ShellOverlay, shell: ShellState) {
        guard let tracer else { return }
        let panelBefore: String = if case .panel(let panel) = before { panel.traceName } else { "none" }
        tracer.record(category: .panel, name: name, fields: [
            "panelBefore": panelBefore, "switcherBefore": String(before == .switcher),
            "panel": shell.panel?.traceName ?? "none", "showsSwitcher": String(shell.showsSwitcher),
        ])
        lastShellChange = .now
        scheduleSettle()
    }

    /// Escape was pressed in the shell or a panel; `fields` say what it closed.
    func noteEscape(_ name: String, fields: [String: String] = [:]) {
        guard let tracer else { return }
        tracer.record(category: .panel, name: name, fields: fields)
        escapePending = true
        scheduleSettle()
    }

    func notePanelMounted(_ panel: ShellPanel, mounted: Bool) {
        guard let tracer else { return }
        let count = max((mountedPanelCounts[panel] ?? 0) + (mounted ? 1 : -1), 0)
        mountedPanelCounts[panel] = count == 0 ? nil : count
        tracer.record(category: .panel, name: mounted ? "panel.appear" : "panel.disappear", fields: [
            "panel": panel.traceName, "mountedPanels": mountedPanels.sorted().joined(separator: ","),
        ])
        scheduleSettle()
    }

    func noteSwitcherMounted(_ mounted: Bool) {
        guard let tracer else { return }
        switcherMountCount = max(switcherMountCount + (mounted ? 1 : -1), 0)
        tracer.record(category: .panel, name: mounted ? "switcher.appear" : "switcher.disappear")
        scheduleSettle()
    }

    func noteBackdropMounted(id: String, mounted: Bool) {
        guard let tracer else { return }
        let count = max((mountedBackdrops[id] ?? 0) + (mounted ? 1 : -1), 0)
        mountedBackdrops[id] = count == 0 ? nil : count
        tracer.record(category: .panel, name: "panel.backdrop", fields: [
            "id": id, "mounted": String(mounted), "mountedBackdrops": String(mountedBackdrops.values.reduce(0, +)),
        ])
    }

    /// A click on a panel's backdrop. It is noted before the panel is asked to close, so the
    /// tapped backdrop must belong to the open panel: a tap with none open, or for another panel
    /// that is fading out after a switch, landed on a stale overlay.
    func noteBackdropTap(panel id: String?) {
        guard let tracer else { return }
        let openPanel = shell?.panel
        tracer.record(category: .panel, name: "panel.backdropTap", fields: ["id": id ?? "none"])
        let matchesOpen = openPanel != nil && id != nil && id == openPanel?.accessibilityIdentifier
        tracer.assert(
            matchesOpen, kind: .staleOverlayHit, "a click landed on a backdrop that does not belong to the open panel",
            fields: ["id": id ?? "none", "openPanel": openPanel?.traceName ?? "none", "trigger": "backdropTap"])
    }

    /// Where the top bar's control `id` is, in SwiftUI's global space; nil once it is gone.
    func noteTopBarControl(_ id: String, frame: CGRect?) {
        guard tracer != nil else { return }
        topBarControls[id] = frame
    }

    /// A `SecureSecretField` took or gave up the keyboard.
    func noteSecretFieldFocus(_ focused: Bool) {
        guard let tracer else { return }
        explicitSecretFieldFocused = focused
        let window = NSApp?.keyWindow ?? primaryWindow
        syncSecretField(window: window)
        tracer.record(category: .focus, name: "focus.secretField", fields: [
            "secretFieldActive": String(tracer.isSecretFieldActive),
        ])
    }

    private func syncSecretField(window: NSWindow?) {
        guard let tracer else { return }
        let secret = Self.isSecretResponder(window?.firstResponder, secureEventInput: secureEventInputEnabled())
        let active = secret || explicitSecretFieldFocused
        tracer.setSecretFieldActive(active)
        if !active { emittedSecretInputForCurrentFocus = false }
    }

    /// Runs the checks once the views of a change have come or gone. A new change starts the
    /// wait again, so panels toggled quickly are checked only once they rest.
    private func scheduleSettle() {
        guard let tracer, tracer.config.enableValidation else { return }
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.settleDelay)
            guard !Task.isCancelled, let self else { return }
            self.settleTask = nil
            let trigger = self.escapePending ? "escape.settle" : "settle"
            self.escapePending = false
            guard let window = self.primaryWindow else { return }
            self.checkInvariantsNow(window: window, trigger: trigger)
        }
    }

    private struct DeferredCheckKey: Hashable {
        let window: ObjectIdentifier
        let trigger: String
    }

    /// Runs the checks on the main actor's next turn rather than inside the AppKit callback
    /// that asks: a walk of the view tree there would hold up the key or focus change. Asked
    /// again for the same window and trigger before it runs, it still runs once.
    private func scheduleDeferredCheck(window: NSWindow, trigger: String) {
        guard let tracer, tracer.config.enableValidation else { return }
        let key = DeferredCheckKey(window: ObjectIdentifier(window), trigger: trigger)
        guard deferredChecks[key] == nil else { return }
        deferredChecks[key] = Task { @MainActor [weak self, weak window] in
            guard !Task.isCancelled, let self else { return }
            self.deferredChecks[key] = nil
            guard let window else { return }
            self.checkInvariantsNow(window: window, trigger: trigger)
        }
    }

    // -----------------------------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------------------------

    /// Records one event the local monitor saw.
    func observe(_ event: NSEvent) {
        guard let tracer else { return }
        let window = event.window
        syncSecretField(window: window ?? primaryWindow)
        switch event.type {
        case .keyDown:
            if tracer.isSecretFieldActive {
                secretKeyDown(event, window: window, tracer: tracer)
                return
            }
            // The key's characters are read only for a Command shortcut.
            let command = event.modifierFlags.contains(.command)
            let summary = Self.safeKeySummary(
                keyCode: event.keyCode, modifiers: event.modifierFlags, secretActive: false,
                charactersIgnoringModifiers: command ? event.charactersIgnoringModifiers : nil)
            tracer.record(category: .input, name: "input.keyDown", fields: [
                "keyName": summary.keyName, "modifiers": summary.modifiers, "isRepeat": String(event.isARepeat),
                "window": windowTag(window),
            ])
            if let window, window === primaryWindow { scheduleDeferredCheck(window: window, trigger: "keyDown") }
        case .flagsChanged:
            // A modifier pressed in a secret's field would tell when, and how often, Shift is
            // held while it is typed.
            guard !tracer.isSecretFieldActive else { return }
            tracer.record(category: .input, name: "input.flagsChanged", fields: [
                "modifiers": Self.modifierNames(event.modifierFlags), "window": windowTag(window),
            ])
        case .leftMouseDown, .rightMouseDown:
            mouseDown(event, window: window, tracer: tracer)
        case .leftMouseUp:
            tracer.record(category: .input, name: "input.mouseUp", fields: [
                "point": Self.pointText(event.locationInWindow), "window": windowTag(window),
            ])
        default:
            break
        }
    }

    /// A key pressed while a secret's field has the keyboard. Only the keys that leave or
    /// confirm the field are named, without modifiers or repeat state. Any other key leaves one
    /// `input.secretInput` marker for the whole time the field has the keyboard, so neither the
    /// length of the secret nor the rhythm of its typing reaches the trace.
    private func secretKeyDown(_ event: NSEvent, window: NSWindow?, tracer: AppTracer) {
        if let name = Self.secretFieldKeys[event.keyCode] {
            tracer.record(category: .input, name: "input.keyDown", fields: [
                "keyName": name, "modifiers": TraceRedaction.redactedToken, "window": windowTag(window),
            ])
            if let window, window === primaryWindow { scheduleDeferredCheck(window: window, trigger: "keyDown") }
            return
        }
        guard !emittedSecretInputForCurrentFocus else { return }
        emittedSecretInputForCurrentFocus = true
        tracer.record(category: .input, name: "input.secretInput", fields: ["window": windowTag(window)])
    }

    private func mouseDown(_ event: NSEvent, window: NSWindow?, tracer: AppTracer) {
        let right = event.type == .rightMouseDown
        let point = event.locationInWindow
        tracer.record(category: .input, name: right ? "input.rightMouseDown" : "input.mouseDown", fields: [
            "point": Self.pointText(point), "clickCount": String(event.clickCount), "window": windowTag(window),
            "isKeyWindow": String(window?.isKeyWindow ?? false), "appActive": String(appIsActive()),
        ])
        guard let window else { return }
        let wantsHits = tracer.config.categories.contains(.hitTest)
        let wantsChecks = tracer.config.enableValidation && window === primaryWindow
        guard wantsHits || wantsChecks else { return }
        let hits = Self.hits(in: window, at: point)
        if wantsHits {
            tracer.record(category: .hitTest, name: right ? "hitTest.rightMouseDown" : "hitTest.mouseDown", fields: [
                "point": Self.pointText(point), "clickCount": String(event.clickCount),
                "isKeyWindow": String(window.isKeyWindow), "isMainWindow": String(window.isMainWindow),
                "appActive": String(appIsActive()), "window": windowTag(window),
                "firstResponder": Self.describeResponder(window.firstResponder),
                "hitView": Self.describeView(hits.content), "hitChain": Self.chainText(hits.content),
                "themeHitView": Self.describeView(hits.theme),
                "themeHitInContent": String(Self.isInside(hits.theme, window.contentView)),
                "topBarControl": topBarControl(at: point, in: window) ?? "none",
                "shellPanel": shell?.panel?.traceName ?? "none", "showsSwitcher": String(shell?.showsSwitcher ?? false),
            ])
        }
        if wantsChecks { runChecks(window: window, trigger: "mouseDown", clickedPoint: point, hits: hits) }
    }

    private func windowTag(_ window: NSWindow?) -> String {
        guard let window else { return "none" }
        return window === primaryWindow ? "main" : "other"
    }

    // -----------------------------------------------------------------------------------------
    // Checks
    // -----------------------------------------------------------------------------------------

    /// Checks the window's rules now. `trigger` says what asked: `mouseDown` with the point
    /// clicked, `settle` or `escape.settle` once a change has rested, or the event that ran it.
    /// A broken rule is reported to the tracer; the app goes on.
    func checkInvariantsNow(window: NSWindow, trigger: String, clickedPoint: NSPoint? = nil) {
        guard let tracer, tracer.config.enableValidation else { return }
        let hits = clickedPoint.map { Self.hits(in: window, at: $0) }
        runChecks(window: window, trigger: trigger, clickedPoint: clickedPoint, hits: hits)
    }

    private func runChecks(window: NSWindow, trigger: String, clickedPoint: NSPoint?, hits: Hits?) {
        guard let tracer, tracer.config.enableValidation else { return }
        let settles = trigger.hasSuffix("settle")

        // The keyboard is on a view the person can see, in this window or in a live child window
        // attached to it (such as an open popover sharing `firstResponder` with its parent).
        if let view = window.firstResponder as? NSView {
            let responderWindow = view.window
            var isChildWindow = false
            var ancestor = responderWindow?.parent
            while let current = ancestor {
                if current === window { isChildWindow = true; break }
                ancestor = current.parent
            }
            let live = ShellState.isResponderLive(view, in: window, requireVisibleChild: windowIsShown(window))
            tracer.assert(
                live, kind: .orphanedFirstResponder,
                "the keyboard focus is on a view that is hidden or out of its window",
                fields: [
                    "trigger": trigger, "firstResponder": Self.describeResponder(view),
                    "sameWindow": String(responderWindow === window),
                    "responderWindow": responderWindow.map { Self.className(of: $0) } ?? "none",
                    "responderWindowIsChild": String(isChildWindow),
                    "responderWindowVisible": String(responderWindow?.isVisible ?? false),
                    "hidden": String(view.isHiddenOrHasHiddenAncestor),
                ])
        }

        guard let shell else { return }
        let nothingOpen = shell.panel == nil && !shell.showsSwitcher
        let markers = Self.backdropMarkers(in: window).filter { !$0.isHiddenOrHasHiddenAncestor }

        // No backdrop stays over the window once nothing is open.
        if nothingOpen, settles {
            tracer.assert(
                markers.isEmpty, kind: .staleOverlayHit, "a panel's backdrop is still over the window with no panel open",
                fields: ["trigger": trigger, "markers": markers.map(\.markerID).joined(separator: ",")])
        }
        if nothingOpen, let point = clickedPoint, isSettled {
            let covering = markers.filter { $0.convert($0.bounds, to: nil).contains(point) }
            tracer.assert(
                covering.isEmpty, kind: .staleOverlayHit, "a click landed on a panel's backdrop with no panel open",
                fields: ["trigger": trigger, "point": Self.pointText(point),
                         "markers": covering.map(\.markerID).joined(separator: ",")])
        }

        // A click inside a top bar control reaches it: not the drag area, not the title bar
        // outside the content, and not a backdrop that stays once its panel has finished going.
        if nothingOpen, let point = clickedPoint, let hits, let control = topBarControl(at: point, in: window) {
            let covered = isSettled && markers.contains { $0.convert($0.bounds, to: nil).contains(point) }
            let interceptor = [hits.content, hits.theme].compactMap { $0 }.first(where: Self.intercepts)
            let themeHitInContent = Self.isInside(hits.theme, window.contentView)
            tracer.assert(
                interceptor == nil && themeHitInContent && !covered, kind: .topBarClickIntercepted,
                "a click inside a top bar control went to the drag area, the title bar or a backdrop",
                fields: ["trigger": trigger, "control": control, "point": Self.pointText(point),
                         "hitView": Self.describeView(hits.content), "themeHitView": Self.describeView(hits.theme),
                         "themeHitInContent": String(themeHitInContent)])
        }

        // Escape that closed a panel leaves the window key while the app is active.
        if trigger.hasPrefix("escape"), shell.panel == nil, appIsActive(), windowIsShown(window) {
            tracer.assert(
                window.isKeyWindow, kind: .keyWindowLost, "the window stopped being key after Escape closed a panel",
                fields: ["trigger": trigger])
        }

        // Once a change has rested, the views on screen are the ones the shell says.
        if settles, windowIsShown(window) {
            let expected = shell.panel.map { [$0.traceName] } ?? []
            tracer.assert(
                mountedPanels == Set(expected) && switcherMounted == shell.showsSwitcher,
                kind: .panelLifecycleMismatch, "the panels on screen differ from the ones the shell shows",
                fields: ["trigger": trigger, "panel": shell.panel?.traceName ?? "none",
                         "mountedPanels": mountedPanels.sorted().joined(separator: ","),
                         "showsSwitcher": String(shell.showsSwitcher), "switcherMounted": String(switcherMounted)])
        }
    }

    /// No change of the shell is still coming or going.
    private var isSettled: Bool {
        guard let last = lastShellChange else { return true }
        return ContinuousClock.now - last >= Self.settleDelay
    }

    /// The top bar control whose frame holds `point`, a point in the window, kept 2 points in
    /// from its edges so a click on the border counts for neither.
    func topBarControl(at point: NSPoint, in window: NSWindow) -> String? {
        guard let content = window.contentView else { return nil }
        var local = content.convert(point, from: nil)
        if !content.isFlipped { local.y = content.bounds.height - local.y }
        return topBarControls
            .filter { Self.topBarControlIDs.contains($0.key) && $0.value.insetBy(dx: 2, dy: 2).contains(local) }
            .map(\.key).sorted().first
    }

    /// A view that takes a click away from the control it lies under: the top bar's drag area.
    /// A backdrop's marker takes no click; the check finds it by its frame.
    private static func intercepts(_ view: NSView) -> Bool {
        view is WindowDragHandle.HandleView
    }

    struct Hits {
        /// What the content view's hit test returns.
        let content: NSView?
        /// What the frame around the content returns: the view the window sends the click to.
        let theme: NSView?
    }

    static func hits(in window: NSWindow, at point: NSPoint) -> Hits {
        guard let content = window.contentView else { return Hits(content: nil, theme: nil) }
        let frameView = content.superview
        let inParent = frameView.map { $0.convert(point, from: nil) } ?? point
        return Hits(content: content.hitTest(inParent), theme: frameView?.hitTest(point))
    }

    static func backdropMarkers(in window: NSWindow) -> [PanelBackdropMarkerNSView] {
        guard let root = window.contentView?.superview ?? window.contentView else { return [] }
        var found: [PanelBackdropMarkerNSView] = []
        var stack = [root]
        while let view = stack.popLast() {
            if let marker = view as? PanelBackdropMarkerNSView { found.append(marker) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

    private static func isInside(_ view: NSView?, _ ancestor: NSView?) -> Bool {
        guard let view, let ancestor else { return false }
        return view === ancestor || view.isDescendant(of: ancestor)
    }

    // -----------------------------------------------------------------------------------------
    // Keys
    // -----------------------------------------------------------------------------------------

    /// The keys named by their code: they move, confirm or edit, and say nothing of what is typed.
    static let structuralKeys: [UInt16: String] = [
        53: "escape", 36: "return", 76: "return", 48: "tab", 51: "delete", 117: "forwardDelete",
        123: "left", 124: "right", 125: "down", 126: "up", 49: "space",
    ]

    /// The keys named while a secret's field has the keyboard: they leave or confirm it.
    static let secretFieldKeys: [UInt16: String] = [53: "escape", 36: "return", 76: "return", 48: "tab"]

    /// A key's name for the trace, from its code alone. A key that types is `printable`, or
    /// `<redacted>` while a secret's field has the keyboard; so is Space then. A Command
    /// shortcut is named by its one character, only outside a secret's field.
    static func safeKeySummary(
        keyCode: UInt16, modifiers: NSEvent.ModifierFlags, secretActive: Bool,
        charactersIgnoringModifiers: String? = nil
    ) -> (keyName: String, modifiers: String) {
        let mods = modifierNames(modifiers)
        if let name = structuralKeys[keyCode] {
            return (keyCode == 49 && secretActive ? TraceRedaction.redactedToken : name, mods)
        }
        if secretActive { return (TraceRedaction.redactedToken, mods) }
        if modifiers.contains(.command), let typed = charactersIgnoringModifiers?.lowercased(),
            typed.unicodeScalars.count == 1, let scalar = typed.unicodeScalars.first, (0x21...0x7E).contains(scalar.value)
        {
            return ("cmd+" + typed, mods)
        }
        return ("printable", mods)
    }

    static func modifierNames(_ flags: NSEvent.ModifierFlags) -> String {
        let names: [(NSEvent.ModifierFlags, String)] = [
            (.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "control"), (.function, "fn"),
            (.capsLock, "capsLock"),
        ]
        let held = names.filter { flags.contains($0.0) }.map(\.1)
        return held.isEmpty ? "none" : held.joined(separator: "+")
    }

    /// Whether `responder` takes a secret: a `SecretTextField` or any `NSSecureTextField`, or the
    /// field editor of one. While secure event input is on, every responder counts as one.
    static func isSecretResponder(
        _ responder: NSResponder?, secureEventInput: Bool = IsSecureEventInputEnabled()
    ) -> Bool {
        if secureEventInput { return true }
        guard let responder else { return false }
        if responder is NSSecureTextField { return true }
        // A field's editor has the field as its delegate once editing starts; just before, it
        // is known by its class.
        if let textView = responder as? NSTextView, textView.delegate is NSSecureTextField { return true }
        if let editorClass = secureEditorClass, responder.isKind(of: editorClass) { return true }
        return false
    }

    /// Whether `view` is a secret's field or lies inside one: its editor, or the view that
    /// clips the editor.
    static func isInsideSecretField(_ view: NSView) -> Bool {
        if isSecretResponder(view, secureEventInput: false) { return true }
        var ancestor = view.superview
        while let current = ancestor {
            if current is NSSecureTextField { return true }
            ancestor = current.superview
        }
        return false
    }

    /// The class of the editor AppKit gives a secure field, asked of AppKit itself.
    private static let secureEditorClass: AnyClass? = {
        NSSecureTextFieldCell().fieldEditor(for: NSSecureTextField()).map { type(of: $0) }
    }()

    // -----------------------------------------------------------------------------------------
    // Views
    // -----------------------------------------------------------------------------------------

    /// What a trace says of one view: never its text or its value.
    struct ViewDescriptor: Equatable {
        let className: String
        let identifier: String?
        let role: String?
        /// In the window's coordinates, rounded to whole points. Nil for the views inside a
        /// secret's field, whose width follows what is typed.
        let frame: CGRect?
        let alpha: CGFloat
        let isHidden: Bool
        let isHiddenOrHasHiddenAncestor: Bool

        var text: String {
            var parts = [className]
            if let identifier { parts.append("id=\(identifier)") }
            if let role { parts.append("role=\(role)") }
            if let frame {
                parts.append("frame=" + AppKitTracerBridge.rectText(frame))
            } else {
                parts.append("frame=" + TraceRedaction.redactedToken)
            }
            if alpha < 1 { parts.append("alpha=\(String(format: "%.2f", Double(alpha)))") }
            if isHidden { parts.append("hidden") } else if isHiddenOrHasHiddenAncestor { parts.append("hiddenAncestor") }
            return parts.joined(separator: " ")
        }
    }

    static func describe(_ view: NSView) -> ViewDescriptor {
        let identifier = view.accessibilityIdentifier()
        // A secret's field keeps the frame its layout gives it; what lies inside it does not.
        let editor = !(view is NSSecureTextField) && isInsideSecretField(view)
        let frame = editor ? nil : (view.window == nil ? view.frame : view.convert(view.bounds, to: nil)).integral
        return ViewDescriptor(
            className: className(of: view), identifier: identifier.isEmpty ? nil : identifier,
            role: view.accessibilityRole()?.rawValue, frame: frame, alpha: view.alphaValue,
            isHidden: view.isHidden, isHiddenOrHasHiddenAncestor: view.isHiddenOrHasHiddenAncestor)
    }

    static func describeView(_ view: NSView?) -> String {
        view.map { describe($0).text } ?? "none"
    }

    /// `view` and the views it is part of, nearest first, at most `maxDepth` of them.
    static func describeChain(_ view: NSView?, maxDepth: Int = 8) -> [ViewDescriptor] {
        var chain: [ViewDescriptor] = []
        var current = view
        while let v = current, chain.count < maxDepth {
            chain.append(describe(v))
            current = v.superview
        }
        return chain
    }

    static func chainText(_ view: NSView?, maxDepth: Int = 8) -> String {
        let chain = describeChain(view, maxDepth: maxDepth)
        guard !chain.isEmpty else { return "none" }
        return chain.map { d in d.identifier.map { "\(d.className)#\($0)" } ?? d.className }.joined(separator: " < ")
    }

    static func describeResponder(_ responder: NSResponder?) -> String {
        guard let responder else { return "none" }
        if let view = responder as? NSView { return describe(view).text }
        return className(of: responder)
    }

    /// The view tree under `root`, depth first, one line a view, at most `maxNodes` views. A
    /// last line says how many were left out when the tree is larger. A secret's field is listed
    /// without what lies inside it.
    static func summarizeViewTree(_ root: NSView?, maxNodes: Int) -> [String] {
        guard let root, maxNodes > 0 else { return [] }
        var lines: [String] = []
        var stack: [(NSView, Int)] = [(root, 0)]
        var skipped = 0
        while let (view, depth) = stack.popLast() {
            if lines.count >= maxNodes {
                skipped += 1 + countSubviews(view)
                continue
            }
            lines.append("\(depth) " + describe(view).text)
            if view is NSSecureTextField { continue }
            for child in view.subviews.reversed() { stack.append((child, depth + 1)) }
        }
        if skipped > 0 { lines.append("+\(skipped) more") }
        return lines
    }

    private static func countSubviews(_ view: NSView) -> Int {
        if view is NSSecureTextField { return 0 }
        return view.subviews.reduce(0) { $0 + 1 + countSubviews($1) }
    }

    /// The type's name without its module, private context or generic arguments: SwiftUI's
    /// hosting views carry the whole view type in theirs.
    static func className(of object: AnyObject) -> String {
        let type: AnyClass = Swift.type(of: object)
        var name = String(reflecting: type)
        if let generic = name.firstIndex(of: "<") { name = String(name[..<generic]) + "<…>" }
        name = name.replacingOccurrences(
            of: #"\(unknown context at \$[0-9a-fA-F]+\)\."#, with: "", options: .regularExpression)
        // An Objective-C class has no module in its name; a Swift class starts with its own.
        let runtimeName = NSStringFromClass(type)
        if runtimeName.contains(".") || runtimeName.hasPrefix("_Tt"), let dot = name.firstIndex(of: ".") {
            name = String(name[name.index(after: dot)...])
        }
        return TraceText.bounded(name, maxBytes: 96)
    }

    nonisolated static func pointText(_ point: NSPoint) -> String {
        "\(finiteInt(point.x)),\(finiteInt(point.y))"
    }

    /// `x,y,width,height` in whole points.
    nonisolated static func rectText(_ rect: CGRect) -> String {
        "\(finiteInt(rect.minX)),\(finiteInt(rect.minY)),\(finiteInt(rect.width)),\(finiteInt(rect.height))"
    }

    /// `value` rounded to a whole number; 0 for a value that is not finite, which `Int` would
    /// stop the app on.
    private nonisolated static func finiteInt(_ value: CGFloat) -> Int {
        guard value.isFinite else { return 0 }
        let rounded = value.rounded()
        guard rounded > CGFloat(Int.min), rounded < CGFloat(Int.max) else { return 0 }
        return Int(rounded)
    }

    // -----------------------------------------------------------------------------------------
    // State dumps
    // -----------------------------------------------------------------------------------------

    private func windowState() -> [String: String] {
        guard let window = primaryWindow else { return ["attached": "false"] }
        let frame = window.frame
        let responder = window.firstResponder
        var state: [String: String] = [
            "attached": "true",
            "key": String(window.isKeyWindow), "main": String(window.isMainWindow), "visible": String(window.isVisible),
            "fullScreen": String(window.styleMask.contains(.fullScreen)),
            "frame": Self.rectText(frame),
            "appActive": String(appIsActive()),
            "firstResponder": Self.describeResponder(responder),
            "secretFieldActive": String(tracer?.isSecretFieldActive ?? false),
        ]
        if let view = responder as? NSView {
            state["firstResponderAttached"] = String(view.window != nil)
            state["firstResponderHidden"] = String(view.isHiddenOrHasHiddenAncestor)
        }
        // Lines are packed into fields that each stay under the tracer's bound on one value.
        let lines = Self.summarizeViewTree(window.contentView, maxNodes: Self.dumpedViewNodes)
        state["viewTreeNodes"] = String(lines.count)
        var chunk = ""
        var index = 0
        for line in lines {
            if !chunk.isEmpty, chunk.utf8.count + 3 + line.utf8.count > TraceText.maxFieldValueBytes {
                state[String(format: "viewTree.%02d", index)] = chunk
                index += 1
                chunk = ""
            }
            chunk += chunk.isEmpty ? line : " | " + line
        }
        if !chunk.isEmpty { state[String(format: "viewTree.%02d", index)] = chunk }
        return state
    }

    private func shellState() -> [String: String] {
        var state: [String: String] = [
            "mountedPanels": mountedPanels.sorted().joined(separator: ","),
            "switcherMounted": String(switcherMounted),
            "mountedBackdrops": String(mountedBackdrops.values.reduce(0, +)),
            "topBarControls": String(topBarControls.count),
        ]
        // Each control's frame in SwiftUI's global space, top-left origin. The identifier goes
        // in the value: a field named after the Secrets button would be redacted.
        for (index, id) in topBarControls.keys.sorted().enumerated() {
            guard let frame = topBarControls[id] else { continue }
            state["topBarFrame.\(index)"] = "\(id) " + Self.rectText(frame)
        }
        if let shell {
            state["panel"] = shell.panel?.traceName ?? "none"
            state["showsSwitcher"] = String(shell.showsSwitcher)
        }
        if let store { state["activeComputer"] = store.activeComputerId.map(String.init) ?? "none" }
        return state
    }
}

/// What the bridge holds to stop following one window.
@MainActor
private final class WindowObservation {
    /// Nil once the window is gone.
    weak var window: NSWindow?
    var tokens: [NSObjectProtocol] = []

    init(window: NSWindow) {
        self.window = window
    }
    var firstResponder: NSKeyValueObservation?

    func invalidate() {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        firstResponder?.invalidate()
        firstResponder = nil
    }
}

extension ShellPanel {
    /// The panel's name in a trace.
    var traceName: String {
        switch self {
        case .newComputer: "newComputer"
        case .secrets: "secrets"
        case .jumpTo: "jumpTo"
        }
    }

    /// The accessibility identifier of the panel's view and backdrop.
    var accessibilityIdentifier: String {
        switch self {
        case .newComputer: SiloAccessibilityID.panelNewComputer
        case .secrets: SiloAccessibilityID.panelSecrets
        case .jumpTo: SiloAccessibilityID.panelJumpTo
        }
    }
}

extension ShellOverlay {
    /// What floats over the stage, in a trace: a panel's name, "switcher" or "none".
    var traceName: String {
        switch self {
        case .none: "none"
        case .switcher: "switcher"
        case .panel(let panel): panel.traceName
        }
    }
}

// MARK: - The backdrop marker

/// An empty AppKit view laid under a panel's backdrop while tracing is on, so the bridge can
/// find the backdrop from AppKit. It takes no click, no keyboard and no place in accessibility.
final class PanelBackdropMarkerNSView: NSView {
    var markerID = "panel"
    /// Where it reports; the shared bridge when nil.
    weak var bridge: AppKitTracerBridge?
    private var reportedMounted = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override func isAccessibilityElement() -> Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setMounted(window != nil)
    }

    func setMounted(_ mounted: Bool) {
        guard mounted != reportedMounted else { return }
        reportedMounted = mounted
        (bridge ?? AppKitTracerBridge.shared).noteBackdropMounted(id: markerID, mounted: mounted)
    }
}

struct PanelBackdropMarker: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> PanelBackdropMarkerNSView {
        let view = PanelBackdropMarkerNSView()
        view.markerID = id
        return view
    }

    func updateNSView(_ view: PanelBackdropMarkerNSView, context: Context) {
        view.markerID = id
    }

    static func dismantleNSView(_ view: PanelBackdropMarkerNSView, coordinator: ()) {
        view.setMounted(false)
    }
}

// MARK: - Top bar frames

extension View {
    /// Reports where this top bar control is to the tracer, while tracing is on. Off, it adds
    /// nothing to the view.
    func tracedTopBarFrame(_ id: String) -> some View {
        modifier(TopBarFrameReporter(id: id, enabled: AppTracer.shared.isEnabled))
    }
}

private struct TopBarFrameReporter: ViewModifier {
    let id: String
    /// Fixed for the life of the process, so the view's identity never changes with it.
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    AppKitTracerBridge.shared.noteTopBarControl(id, frame: frame)
                }
                .onDisappear { AppKitTracerBridge.shared.noteTopBarControl(id, frame: nil) }
        } else {
            content
        }
    }
}
