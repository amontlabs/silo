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
    /// The number of characters typed.
    private(set) var characterCount = 0
    /// Called when the person presses Return in the field.
    @ObservationIgnored var onSubmit: (@MainActor () -> Void)?

    @ObservationIgnored private weak var field: SecretTextField?

    /// Ties the handle to the field it reads. A field it was tied to before is emptied.
    func attach(_ newField: SecretTextField) {
        if let old = field, old !== newField {
            wipe(old)
            reset()
        }
        field = newField
    }

    /// Empties `leaving` and lets go of it, if it is the field the handle reads.
    func detach(_ leaving: SecretTextField) {
        wipe(leaving)
        if field === leaving {
            field = nil
        }
        reset()
    }

    /// Reads the typed text into new `SecretBytes` as UTF-8, empties the field at once, and
    /// returns the bytes. `nil` when nothing is typed.
    func takeSecretBytesAndClear() -> SecretBytes? {
        guard let field else { return nil }
        var typed = field.stringValue
        let count = typed.utf8.count
        guard count > 0 else {
            clear()
            return nil
        }
        let bytes = SecretBytes(count: count)
        bytes.withMutableBytes { destination in
            typed.withUTF8 { source in
                guard source.count <= destination.count else { return }
                destination.copyMemory(from: UnsafeRawBufferPointer(source))
            }
        }
        clear()
        return bytes
    }

    /// Empties the field, its field editor and the undo stack.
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
        let count = field.stringValue.count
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

    private func wipe(_ target: SecretTextField) {
        target.stringValue = ""
        if let editor = target.currentEditor() {
            editor.string = ""
        }
        target.undoManager?.removeAllActions()
        target.window?.undoManager?.removeAllActions()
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
        undoManager?.removeAllActions()
    }
}

private struct SecretFieldRepresentable: NSViewRepresentable {
    let handle: SecretInputHandle
    let placeholder: String
    let palette: Palette
    let compact: Bool
    let focusOnAppear: Bool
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
        context.coordinator.handle = handle
        handle.attach(field)
        style(field, context: context)
    }

    static func dismantleNSView(_ field: SecretTextField, coordinator: Coordinator) {
        field.delegate = nil
        field.onFocusChange = nil
        coordinator.handle.detach(field)
    }

    private func style(_ field: SecretTextField, context: Context) {
        let size = Metrics.controlTextSize(compact: compact)
        let font = NSFont.silo(size)
        field.font = font
        field.textColor = palette.nsInk
        field.insertionPointColor = palette.nsInk
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: palette.nsInk3, .font: font]
        )
        field.isEnabled = context.environment.isEnabled
        field.setAccessibilityLabel(placeholder)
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
        }

        func controlTextDidChange(_ notification: Notification) {
            handle.fieldDidChange()
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            (notification.object as? SecretTextField)?.onFocusChange?(false)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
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

    @State private var focused = false
    @Environment(\.palette) private var palette

    var body: some View {
        FieldShell(compact: compact, symbol: nil, isFocused: focused) {
            SecretFieldRepresentable(
                handle: handle,
                placeholder: placeholder,
                palette: palette,
                compact: compact,
                focusOnAppear: focusOnAppear,
                onFocusChange: { focused = $0 }
            )
            .frame(maxWidth: .infinity)
        }
        .onDisappear { handle.clear() }
    }
}
