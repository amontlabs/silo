import AppKit
import SwiftUI

// MARK: - Window chrome

/// The main window, so that the menu bar panel can bring it forward instead of opening a second.
enum SiloMainWindow {
    static let sceneID = "main"
    @MainActor static weak var current: NSWindow?

    /// Shows the window that is there, or opens one when it was closed.
    @MainActor
    static func bringForward(_ openWindow: OpenWindowAction) {
        if let window = current, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: sceneID)
        }
        NSApp.activate()
    }
}

/// Sets up the window this view lands in and reports whether it is full screen and where its
/// traffic lights end.
///
/// An empty compact toolbar makes the title bar as tall as the top bar, so the traffic lights
/// sit on the bar's center line. The window moves only by `WindowDragHandle`.
struct WindowChrome: NSViewRepresentable {
    @Binding var isFullScreen: Bool
    /// How much of the top bar's leading edge the traffic lights take, with a gap after them.
    @Binding var leadingChromeInset: CGFloat

    func makeNSView(context: Context) -> ChromeView {
        let view = ChromeView()
        view.onFullScreenChange = { [binding = $isFullScreen] value in
            if binding.wrappedValue != value { binding.wrappedValue = value }
        }
        view.onLeadingInsetChange = { [binding = $leadingChromeInset] value in
            if binding.wrappedValue != value { binding.wrappedValue = value }
        }
        return view
    }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.applyChrome()
    }

    final class ChromeView: NSView {
        var onFullScreenChange: ((Bool) -> Void)?
        var onLeadingInsetChange: ((CGFloat) -> Void)?
        private var inFullScreen = false
        private var reportedInset: CGFloat?

        /// The gap between the zoom button and the first control of the top bar.
        private static let gapAfterTrafficLights: CGFloat = 8

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if let window {
                NotificationCenter.default.removeObserver(self, name: nil, object: window)
                if window !== newWindow { AppKitTracerBridge.shared.detach(window: window) }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            SiloMainWindow.current = window
            AppKitTracerBridge.shared.attach(window: window)
            inFullScreen = window.styleMask.contains(.fullScreen)
            applyChrome()

            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(willEnterFullScreen(_:)),
                name: NSWindow.willEnterFullScreenNotification, object: window)
            center.addObserver(
                self, selector: #selector(didExitFullScreen(_:)),
                name: NSWindow.didExitFullScreenNotification, object: window)

            // The view can land in its window in the middle of a SwiftUI update, where state
            // must not change. Full screen is read when the report runs, so one entered or left
            // in between is reported as it is.
            Task { @MainActor [weak self] in
                guard let self else { return }
                onFullScreenChange?(inFullScreen)
                reportLeadingInset()
            }
        }

        /// Can run again: each step leaves a window that is already set up as it is.
        func applyChrome() {
            guard let window else { return }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = false
            window.tabbingMode = .disallowed

            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "silo.chrome")
                toolbar.displayMode = .iconOnly
                toolbar.allowsUserCustomization = false
                toolbar.allowsDisplayModeCustomization = false
                toolbar.isVisible = !inFullScreen
                window.toolbar = toolbar
            }
            if window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
            // Measured after SwiftUI's update, where state must not change.
            Task { @MainActor [weak self] in
                self?.reportLeadingInset()
            }
        }

        /// Reports where the traffic lights end, measured from the zoom button: their place
        /// differs between versions of macOS, and the window's rounder corners on macOS 26 push
        /// them further in. Nothing is reported while they are not laid out yet.
        private func reportLeadingInset() {
            guard let window, !inFullScreen,
                  let zoom = window.standardWindowButton(.zoomButton) else { return }
            let zoomMaxX = zoom.frame.maxX
            guard zoomMaxX > 0 else { return }
            let inset = ceil(zoomMaxX) + Self.gapAfterTrafficLights
            guard inset != reportedInset else { return }
            reportedInset = inset
            onLeadingInsetChange?(inset)
        }

        /// Full screen has no traffic lights to center, and a toolbar would lay its own band
        /// over the top bar, so the toolbar hides while the window is full screen.
        @objc private func willEnterFullScreen(_ notification: Notification) {
            inFullScreen = true
            window?.toolbar?.isVisible = false
            onFullScreenChange?(true)
        }

        @objc private func didExitFullScreen(_ notification: Notification) {
            inFullScreen = false
            window?.toolbar?.isVisible = true
            onFullScreenChange?(false)
            // The toolbar came back, and the traffic lights with it.
            reportedInset = nil
            reportLeadingInset()
        }
    }
}

/// The empty part of the top bar. Drag it to move the window; double-click it for what System
/// Settings chose. Controls laid over it take their own clicks.
struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {}

    final class HandleView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            guard event.clickCount == 2 else {
                window.performDrag(with: event)
                return
            }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None": break
            case "Minimize": window.performMiniaturize(nil)
            default: window.performZoom(nil)
            }
        }
    }
}
