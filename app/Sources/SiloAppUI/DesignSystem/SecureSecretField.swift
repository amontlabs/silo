import AppKit
import Observation
import SiloClient
import SwiftUI

// A secret is typed into an AppKit field that hides it and goes from it straight into
// `SecretBytes`. It is never a SwiftUI binding, never `@State`, and never a value a view reads.
//
// What cannot be kept out of reach: AppKit holds the typed text in the field and its field
// editor, and `stringValue` hands out a `String` that Swift cannot wipe. So the text stays in
// those for as short a time as possible: the handle empties the field, its field editor and
// the undo stack as soon as the bytes are taken, and again when the field leaves the screen.

/// What a view may know of a secret being typed: whether there is one and how long it is, never
/// what it says. The bytes leave only through `takeSecretBytesAndClear()`.
@MainActor @Observable
final class SecretInputHandle {
    /// True while nothing is typed.
    private(set) var isEmpty = true
    /// The number of characters typed, counted in UTF-16 units as AppKit counts them.
    private(set) var characterCount = 0
    /// Called when the person presses Return in the field. While it is `nil`, Return is left to
    /// the window, so a panel's default button can take it.
    @ObservationIgnored var onSubmit: (@MainActor () -> Void)?

    @ObservationIgnored private weak var field: SecretTextField?

    /// Ties the handle to the field it reads. A different field it was tied to before is
    /// emptied and let go.
    func attach(_ newField: SecretTextField) {
        guard field !== newField else { return }
        if let old = field {
            wipe(old)
        }
        field = newField
        reset()
    }

    /// Empties `leaving`, whatever handle it was tied to. The handle's counts reset only if
    /// `leaving` is the field it reads: a field that is on its way out must never reset what a
    /// field that replaced it has typed.
    func detach(_ leaving: SecretTextField) {
        wipe(leaving)
        if field === leaving {
            field = nil
            reset()
        }
    }

    /// Puts the cursor in the field.
    func focus() {
        guard let field, field.isEnabled else { return }
        field.window?.makeFirstResponder(field)
    }

    /// Reads the typed text into new `SecretBytes` as UTF-8, empties the field at once, and
    /// returns the bytes. `nil` when nothing is typed, or when the text could not be copied
    /// whole: bytes that were not filled in are wiped and never handed on.
    func takeSecretBytesAndClear() -> SecretBytes? {
        guard let field else { return nil }
        defer { clear() }

        // While the field is being edited its text is in the field editor, and `stringValue`
        // would copy it into a Swift `String`; the editor's own storage is read in place.
        let editor = field.currentEditor() as? NSTextView
        let text: NSString = editor?.textStorage?.mutableString ?? (field.stringValue as NSString)
        let length = text.length
        let count = text.lengthOfBytes(using: String.Encoding.utf8.rawValue)
        guard length > 0, count > 0 else { return nil }

        let bytes = SecretBytes(count: count)
        let copied = bytes.withMutableBytes { destination -> Bool in
            guard destination.count == count, let base = destination.baseAddress else { return false }
            var used = 0
            let done = text.getBytes(
                base,
                maxLength: count,
                usedLength: &used,
                encoding: String.Encoding.utf8.rawValue,
                options: [],
                range: NSRange(location: 0, length: length),
                remaining: nil
            )
            return done && used == count
        }
        guard copied else {
            bytes.wipe()
            return nil
        }
        return bytes
    }

    /// Empties the field, its field editor and its undo actions.
    func clear() {
        if let field {
            wipe(field)
        }
        reset()
    }

    /// The field says its text changed.
    func fieldDidChange() {
        guard let field else {
            reset()
            return
        }
        let count = (field.currentEditor() as? NSTextView)?.textStorage?.length
            ?? (field.stringValue as NSString).length
        characterCount = count
        isEmpty = count == 0
    }

    func submit() {
        onSubmit?()
    }

    private func reset() {
        isEmpty = true
        characterCount = 0
    }

    /// The field editor goes first: setting `stringValue` ends the editing, and the editor is
    /// gone by then. Only the actions that touch the editor's own text are dropped from the undo
    /// stack, since the window's stack holds work that has nothing to do with a secret.
    private func wipe(_ target: SecretTextField) {
        if let editor = target.currentEditor() as? NSTextView {
            if let storage = editor.textStorage {
                editor.undoManager?.removeAllActions(withTarget: storage)
                storage.setAttributedString(NSAttributedString())
            }
            editor.undoManager?.removeAllActions(withTarget: editor)
            editor.string = ""
        }
        target.stringValue = ""
    }
}

/// The AppKit field. It turns off everything that would keep or change what is typed: undo,
/// spelling, substitutions and rich text.
final class SecretTextField: NSSecureTextField {
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var focusWhenAttached = false
    var insertionPointColor: NSColor = .textColor

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            hardenEditor()
            onFocusChange?(true)
            AppKitTracerBridge.shared.noteSecretFieldFocus(true)
        }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard focusWhenAttached, window != nil else { return }
        focusWhenAttached = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    /// Settings of the field editor, which the window shares between its fields and which
    /// takes back its defaults each time it moves.
    func hardenEditor() {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.allowsUndo = false
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticTextCompletionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isGrammarCheckingEnabled = false
        editor.insertionPointColor = insertionPointColor
    }
}

private struct SecretFieldRepresentable: NSViewRepresentable {
    let handle: SecretInputHandle
    let placeholder: String
    let palette: Palette
    let compact: Bool
    let focusOnAppear: Bool
    let accessibilityIdentifier: String?
    let onFocusChange: @MainActor (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(handle: handle)
    }

    func makeNSView(context: Context) -> SecretTextField {
        let field = SecretTextField()
        field.delegate = context.coordinator
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.allowsEditingTextAttributes = false
        field.isAutomaticTextCompletionEnabled = false
        field.lineBreakMode = .byClipping
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.focusWhenAttached = focusOnAppear
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        handle.attach(field)
        style(field, context: context)
        return field
    }

    func updateNSView(_ field: SecretTextField, context: Context) {
        // A new handle takes the field over only after the old one has emptied it, so what was
        // typed for the old handle can never be read through the new one.
        if context.coordinator.handle !== handle {
            context.coordinator.handle.detach(field)
            context.coordinator.handle = handle
        }
        handle.attach(field)
        style(field, context: context)
    }

    static func dismantleNSView(_ field: SecretTextField, coordinator: Coordinator) {
        field.delegate = nil
        field.onFocusChange = nil
        coordinator.handle.detach(field)
        AppKitTracerBridge.shared.noteSecretFieldFocus(false)
    }

    private func style(_ field: SecretTextField, context: Context) {
        let size = Metrics.controlTextSize(compact: compact)
        let font = NSFont.silo(size)
        field.font = font
        field.textColor = palette.nsInk
        field.insertionPointColor = palette.nsInk
        // The field editor outlives a change of color scheme, so its caret is set here too.
        (field.currentEditor() as? NSTextView)?.insertionPointColor = palette.nsInk
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: palette.nsInk3, .font: font]
        )
        field.isEnabled = context.environment.isEnabled
        field.setAccessibilityLabel(placeholder)
        field.setAccessibilityIdentifier(accessibilityIdentifier)
        field.onFocusChange = onFocusChange
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var handle: SecretInputHandle

        init(handle: SecretInputHandle) {
            self.handle = handle
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            (notification.object as? SecretTextField)?.hardenEditor()
            AppKitTracerBridge.shared.noteSecretFieldFocus(true)
        }

        func controlTextDidChange(_ notification: Notification) {
            handle.fieldDidChange()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? SecretTextField)?.onFocusChange?(false)
            AppKitTracerBridge.shared.noteSecretFieldFocus(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)), handle.onSubmit != nil else {
                return false
            }
            handle.submit()
            return true
        }
    }
}

/// A single-line field for a secret, drawn like `SiloTextField`. Pair it with a
/// `SecretInputHandle` the owner of the view keeps, and read the secret with
/// `takeSecretBytesAndClear()` when the person confirms.
struct SecureSecretField: View {
    let handle: SecretInputHandle
    let placeholder: String
    var compact: Bool = false
    var focusOnAppear: Bool = false
    /// Set on the AppKit field itself, which is the element tools and VoiceOver reach.
    var accessibilityIdentifier: String?

    @State private var focused = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.palette) private var palette

    var body: some View {
        FieldShell(compact: compact, symbol: nil, isFocused: focused) {
            SecretFieldRepresentable(
                handle: handle,
                placeholder: placeholder,
                palette: palette,
                compact: compact,
                focusOnAppear: focusOnAppear,
                accessibilityIdentifier: accessibilityIdentifier,
                onFocusChange: { focused = $0 }
            )
            .frame(maxWidth: .infinity)
        }
        .onTapGesture { handle.focus() }
        // AppKit drops the first responder of a field that is disabled without saying so.
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { focused = false }
        }
    }
}
