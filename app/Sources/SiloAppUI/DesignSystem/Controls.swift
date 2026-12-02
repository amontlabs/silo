import AppKit
import Observation
import SwiftUI

// MARK: - Hairline and surfaces

/// A divider exactly one device pixel thick. Without a color it takes the palette's `line`.
struct Hairline: View {
    var color: Color?
    var vertical: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let thickness = 1 / max(displayScale, 1)
        Rectangle()
            .fill(color ?? palette.line)
            .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
            .accessibilityHidden(true)
    }
}

/// A fill and its one-pixel border, drawn with the same continuous shape.
struct Surface<Content: View>: View {
    /// How far a surface sits from the window: `canvas` is the window itself, `plane` a region
    /// of it and `elevated` a card or a control on either.
    enum Level: Sendable { case canvas, plane, elevated }

    var level: Level = .elevated
    var radius: CGFloat = Metrics.Radius.inset
    /// A surface at `canvas` level has no border unless asked.
    var bordered: Bool = true
    @ViewBuilder var content: Content

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            shape
                .fill(fill)
                .overlay(shape.strokeBorder(bordered ? stroke : .clear, lineWidth: 1 / max(displayScale, 1)))
        }
    }

    private var fill: Color {
        switch level {
        case .canvas: palette.canvas
        case .plane: palette.plane
        case .elevated: palette.elevated
        }
    }

    private var stroke: Color {
        level == .elevated ? palette.lineStrong : palette.line
    }
}

/// Whether a surface is drawn as Liquid Glass: only on macOS 26, and only while the Mac asks for
/// neither less transparency nor more contrast. Under either setting a backdrop that can be
/// anything would undo it, so the surface is opaque.
enum SiloGlass {
    static func isEnabled(reduceTransparency: Bool, highContrast: Bool) -> Bool {
        if #available(macOS 26, *) { return !reduceTransparency && !highContrast }
        return false
    }
}

/// The role of a floating panel, which chooses its Liquid Glass tint.
enum FloatingPanelRole {
    case panel
    case toast
}

/// A panel that floats over the window: a sheet, a jump panel, a toast. On macOS 26 it is
/// Liquid Glass with a neutral tint; the glass draws its own rim and depth, so no border or
/// shadow is added over it. Before macOS 26, and under Reduce Transparency or Increase Contrast,
/// it is an opaque elevated surface with a one-pixel border and a shadow.
private struct FloatingPanelModifier: ViewModifier {
    let role: FloatingPanelRole

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.Radius.floating, style: .continuous)
    }

    private var glassTint: Color {
        switch role {
        case .panel: palette.glassPanelTint
        case .toast: palette.glassToastTint
        }
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if !SiloGlass.isEnabled(reduceTransparency: reduceTransparency, highContrast: palette.highContrast) {
                opaque(content)
            } else {
                content
                    .clipShape(shape)
                    .glassEffect(.regular.tint(glassTint), in: shape)
                    .containerShape(.rect(cornerRadius: Metrics.Radius.floating, style: .continuous))
            }
        } else {
            opaque(content)
        }
    }

    private func opaque(_ content: Content) -> some View {
        content
            .background(shape.fill(palette.elevated))
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
            .shadow(color: .black.opacity(palette.isDark ? 0.45 : 0.14), radius: 24, y: 10)
    }
}

extension View {
    func siloFloatingPanel(_ role: FloatingPanelRole = .panel) -> some View {
        modifier(FloatingPanelModifier(role: role))
    }
}

// MARK: - Focus ring

/// Whether the person is moving through the app with the keyboard. A click on a control gives it
/// focus as Tab does, but only Tab and the arrow keys should show where that focus is: a mouse
/// press turns the rings off and one of those keys turns them back on.
@MainActor @Observable
final class KeyboardFocusTracker {
    static let shared = KeyboardFocusTracker()

    private(set) var isKeyboardNavigating = false {
        didSet {
            // AppKit views that draw their own ring listen for this instead of observing.
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Posted on the main thread whenever `isKeyboardNavigating` changes.
    static let didChangeNotification = Notification.Name("SiloKeyboardFocusTrackerDidChange")

    @ObservationIgnored private var monitor: Any?

    private init() {}

    /// Starts watching events. The root view calls it as the window opens, so the first Tab of
    /// a fresh window already counts; calling it again does nothing.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            // Only plain values leave the event: it is not Sendable.
            let (type, keyCode) = Self.values(of: event)
            // A local monitor runs on the main thread, where AppKit delivers events.
            MainActor.assumeIsolated {
                KeyboardFocusTracker.shared.note(type: type, keyCode: keyCode)
            }
            return event
        }
    }

    /// The type of an event and, for a key event only, its key. `keyCode` exists only on a key
    /// event: AppKit raises an exception when it is read on a mouse event.
    nonisolated static func values(of event: NSEvent) -> (NSEvent.EventType, UInt16?) {
        let type = event.type
        return (type, type == .keyDown ? event.keyCode : nil)
    }

    /// Takes one event: a mouse press turns the rings off, Tab or an arrow key turns them on.
    /// `keyCode` is the key of a key event and nil for any other event.
    func note(type: NSEvent.EventType, keyCode: UInt16?) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if isKeyboardNavigating { isKeyboardNavigating = false }
        case .keyDown:
            if let keyCode, Self.navigationKeys.contains(keyCode), !isKeyboardNavigating {
                isKeyboardNavigating = true
            }
        default:
            break
        }
    }

    /// Tab, and the left, right, down and up arrows.
    static let navigationKeys: Set<UInt16> = [48, 123, 124, 125, 126]
}

/// The keyboard focus ring of the family: 1.5pt, 1pt outside the control it rings. By default
/// it shows only while the person moves with the keyboard, never after a click; a text field
/// sets `keyboardOnly` to false so its ring shows while typing in it, however it got focus.
struct FocusRing: View {
    let visible: Bool
    let radius: CGFloat
    var keyboardOnly: Bool = true

    @Environment(\.palette) private var palette

    private let outset: CGFloat = 2.5

    var body: some View {
        let shown = visible && (!keyboardOnly || KeyboardFocusTracker.shared.isKeyboardNavigating)
        RoundedRectangle(cornerRadius: radius + outset, style: .continuous)
            .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
            .padding(-outset)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Busy spinner

/// A thin arc that turns once a second. Under Reduce Motion it stands still: the arc is still
/// there to say that work is under way, it just does not move. The turn is one repeating
/// animation that the render server plays, so the view's body is not evaluated on every frame.
struct BusySpinner: View {
    var size: CGFloat = 12
    /// Without a color the arc takes the foreground style it sits in.
    var color: Color?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0, to: 0.72)
            .stroke(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            .rotationEffect(.degrees(spinning ? 360 : 0))
            // Scoped to the arc: turning the spin off sets the angle back at once, which ends
            // the repeating animation instead of letting it run on.
            .animation(spinning ? .linear(duration: 1).repeatForever(autoreverses: false) : nil, value: spinning)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            .onAppear { spinning = !reduceMotion }
            .onDisappear { spinning = false }
            .onChange(of: reduceMotion) { _, reduce in spinning = !reduce }
    }
}

/// Something under way that waits on the engine: the spinner while the app is connected. While
/// it is not, nothing is being read, so the same place holds a still ellipsis instead of a
/// spinner that would turn until the app connects again.
struct EngineBusyMark: View {
    let connected: Bool
    var size: CGFloat = 12
    var color: Color?

    var body: some View {
        if connected {
            BusySpinner(size: size, color: color)
        } else {
            Image(systemName: "ellipsis")
                .font(.system(size: size * 0.9, weight: .semibold))
                .foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.foreground))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Buttons

/// The one button of the app.
///
/// - `amber`: only for a decision that waits for the owner, like Allow.
/// - `primary`: an ordinary confirm, like Save, Fork or Export.
/// - `secondary`: the default, a bordered button on a surface.
/// - `destructive`: only for an action that cannot be undone: it ends or erases something.
/// - `ghost`: no fill until hovered. Toolbars and rows.
///
/// While `isBusy` the button shows a spinner over its own title, which keeps its width, and is
/// disabled for VoiceOver and the keyboard, so an action in flight is seen at once. The spinner means "sent", never "done": the caller turns `isBusy` off when the
/// engine's answer arrives, and only then shows the result.
struct ActionButton: View {
    enum Role: Sendable { case primary, secondary, destructive, ghost, amber }
    enum Size: Sendable { case regular, compact }

    let title: String
    var symbol: String?
    var role: Role = .secondary
    var size: Size = .regular
    var isBusy: Bool = false
    let action: @MainActor () -> Void

    var body: some View {
        Button {
            guard !isBusy else { return }
            action()
        } label: {
            ZStack {
                HStack(spacing: 6) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.system(size: size == .compact ? 10 : 11, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    Text(title)
                }
                .opacity(isBusy ? 0 : 1)
                if isBusy {
                    BusySpinner(size: size == .compact ? 10 : 12)
                }
            }
        }
        .buttonStyle(ActionButtonStyle(role: role, compact: size == .compact, iconOnly: false, isBusy: isBusy))
        .focusEffectDisabled()
        .disabled(isBusy)
        .accessibilityValue(isBusy ? "In progress" : "")
    }
}

/// A square button for one symbol, with a tooltip and a spoken title.
struct IconButton: View {
    let symbol: String
    /// Read by VoiceOver and shown as the tooltip.
    let title: String
    var compact: Bool = false
    /// Held down: a toggle that is on.
    var isOn: Bool = false
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 11 : 13, weight: .medium))
                .accessibilityHidden(true)
        }
        .buttonStyle(ActionButtonStyle(role: .ghost, compact: compact, iconOnly: true, isBusy: false, isOn: isOn))
        .focusEffectDisabled()
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
struct ActionButtonStyle: ButtonStyle {
    let role: ActionButton.Role
    var compact: Bool = false
    var iconOnly: Bool = false
    var isBusy: Bool = false
    var isOn: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(
            configuration: configuration,
            role: role,
            compact: compact,
            iconOnly: iconOnly,
            isBusy: isBusy,
            isOn: isOn
        )
    }
}

private struct ActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let role: ActionButton.Role
    let compact: Bool
    let iconOnly: Bool
    let isBusy: Bool
    let isOn: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let height = Metrics.controlHeight(compact: compact)
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(Metrics.controlTextSize(compact: compact), weight: .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foreground)
            .padding(.horizontal, iconOnly ? 0 : (compact ? 8 : 12))
            .frame(width: iconOnly ? height : nil, height: height)
            .background {
                shape
                    .fill(baseFill)
                    .overlay(shape.fill(stateFill))
                    .overlay(shape.strokeBorder(stroke, lineWidth: 1 / max(displayScale, 1)))
            }
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control)
            }
            .contentShape(shape)
            // A busy button is disabled but not dimmed: it is working, not unavailable.
            .opacity(isEnabled || isBusy ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovered)
    }

    private var foreground: Color {
        switch role {
        case .amber: palette.onAmber
        case .primary: palette.canvas
        case .secondary: palette.ink
        case .destructive: palette.crimsonText
        case .ghost: (hovered || pressed || isOn) ? palette.ink : palette.ink2
        }
    }

    private var baseFill: Color {
        switch role {
        case .amber: palette.amber
        case .primary: palette.ink
        case .secondary: palette.elevated
        case .destructive: palette.crimsonWash
        case .ghost: isOn ? palette.activeFill : .clear
        }
    }

    /// Laid over the base fill while hovered or pressed. On the two solid fills the hover moves
    /// away from the text color, so the text never loses contrast.
    private var stateFill: Color {
        guard hovered || pressed else { return .clear }
        switch role {
        case .amber:
            if pressed { return .black.opacity(palette.isDark ? 0.16 : 0.20) }
            return palette.isDark ? .white.opacity(0.12) : .black.opacity(0.10)
        case .primary:
            return palette.isDark
                ? .black.opacity(pressed ? 0.20 : 0.10)
                : .white.opacity(pressed ? 0.24 : 0.14)
        case .secondary, .ghost:
            return pressed ? palette.activeFill : palette.hover
        case .destructive:
            return pressed ? palette.crimsonStrongWash : palette.crimsonWash
        }
    }

    private var stroke: Color {
        switch role {
        case .secondary: palette.lineStrong
        case .destructive: palette.crimson.opacity(0.32)
        case .amber, .primary, .ghost: .clear
        }
    }
}

// MARK: - Sliding control

/// A segmented choice whose thumb slides. 28pt tall, or 22pt when compact. The whole surface is
/// clickable and a segment keeps its width whether selected or not. It is one stop of the Tab
/// key: the arrow keys move the choice.
struct SlidingControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var compact: Bool = false

    @Namespace private var thumbSpace
    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.palette) private var palette

    var body: some View {
        let track = RoundedRectangle(cornerRadius: SlidingControlMetrics.trackRadius, style: .continuous)

        HStack(spacing: 0) {
            ForEach(options) { option in
                Button {
                    selection = option
                } label: {
                    Text(title(option))
                }
                .buttonStyle(SlidingSegmentStyle(compact: compact, active: option == selection, thumbSpace: thumbSpace))
                .focusable(false)
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .frame(height: Metrics.controlHeight(compact: compact))
        .background(track.fill(palette.hover))
        .overlay {
            FocusRing(visible: isEnabled && focused, radius: SlidingControlMetrics.trackRadius)
        }
        .fixedSize()
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        // The arrows follow the screen: in a right-to-left layout the left arrow goes forward.
        .onKeyPress(.leftArrow) { move(by: layoutDirection == .rightToLeft ? 1 : -1) }
        .onKeyPress(.rightArrow) { move(by: layoutDirection == .rightToLeft ? -1 : 1) }
        .siloAnimation(Motion.select, value: selection)
        .accessibilityElement(children: .contain)
    }

    private func move(by step: Int) -> KeyPress.Result {
        guard !options.isEmpty else { return .ignored }
        // A selection that is not among the options goes to the end the arrow points at.
        guard let index = options.firstIndex(of: selection) else {
            selection = step > 0 ? options[options.startIndex] : options[options.index(before: options.endIndex)]
            return .handled
        }
        let next = index + step
        guard options.indices.contains(next) else { return .handled }
        selection = options[next]
        return .handled
    }
}

/// Nested radii: the track's radius is the thumb's radius plus the padding between them.
private enum SlidingControlMetrics {
    static let padding: CGFloat = 2
    static let thumbRadius: CGFloat = Metrics.Radius.control
    static let trackRadius: CGFloat = thumbRadius + padding
}

private struct SlidingSegmentStyle: ButtonStyle {
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        SlidingSegmentBody(configuration: configuration, compact: compact, active: active, thumbSpace: thumbSpace)
    }
}

private struct SlidingSegmentBody: View {
    let configuration: ButtonStyleConfiguration
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let thumb = RoundedRectangle(cornerRadius: SlidingControlMetrics.thumbRadius, style: .continuous)

        configuration.label
            .font(.silo(Metrics.controlTextSize(compact: compact), weight: .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(active || hovered ? palette.ink : palette.ink2)
            .padding(.horizontal, compact ? 10 : 12)
            .frame(maxHeight: .infinity)
            .background {
                ZStack {
                    if active {
                        thumb
                            .fill(palette.thumb)
                            .overlay(thumb.strokeBorder(palette.thumbEdge, lineWidth: 1 / max(displayScale, 1)))
                            .shadow(color: .black.opacity(palette.isDark ? 0.30 : 0.10), radius: 1, y: 0.5)
                            .matchedGeometryEffect(id: "thumb", in: thumbSpace)
                    } else if hovered || pressed {
                        thumb.fill(pressed ? palette.activeFill : palette.hover)
                    }
                }
                .padding(SlidingControlMetrics.padding)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovered)
    }
}

// MARK: - Text field

/// The shell every field shares: height, fill, border and focus ring. The text itself is drawn
/// by whoever fills it, so a plain field and a secret field look the same.
struct FieldShell<Content: View>: View {
    var compact: Bool = false
    /// An SF Symbol shown before the text, like `magnifyingglass`.
    var symbol: String?
    var isFocused: Bool
    /// True for a shell that is a button, which rings only while the person moves with the
    /// keyboard; a text field's rings while it is typed in, however it got focus.
    var keyboardOnly: Bool = false
    @ViewBuilder var content: Content

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
            content
        }
        .padding(.horizontal, compact ? 7 : 9)
        .frame(height: Metrics.controlHeight(compact: compact))
        .background(shape.fill(palette.elevated))
        .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
        .overlay {
            FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control, keyboardOnly: keyboardOnly)
        }
        .contentShape(shape)
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .siloAnimation(Motion.hover, value: isFocused)
    }
}

/// The one single-line text field of the app. 28pt tall, or 22pt when compact. The placeholder
/// is drawn here, not by the system, so its color is the same in every state. For a value that
/// must not be shown, use `SecureSecretField`, never this one.
struct SiloTextField: View {
    let placeholder: String
    @Binding var text: String
    var compact: Bool = false
    var monospaced: Bool = false
    var symbol: String?
    /// Shows a button that empties the field while it has text.
    var clearable: Bool = false
    var focusOnAppear: Bool = false
    /// Set on the text field alone, not on its Clear button.
    var accessibilityIdentifier: String?
    var onSubmit: (@MainActor () -> Void)?

    @FocusState private var focused: Bool
    @Environment(\.palette) private var palette

    private var font: Font {
        let size = Metrics.controlTextSize(compact: compact)
        return monospaced ? .siloMono(size) : .silo(size)
    }

    var body: some View {
        FieldShell(compact: compact, symbol: symbol, isFocused: focused) {
            ZStack(alignment: .leading) {
                if text.isEmpty {
                    Text(placeholder)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($focused)
                    .onSubmit { onSubmit?() }
                    .accessibilityLabel(placeholder)
                    .accessibilityIdentifier(ifSet: accessibilityIdentifier)
            }
            .font(font)
            if clearable, !text.isEmpty {
                IconButton(symbol: "xmark.circle.fill", title: "Clear", compact: true) {
                    text = ""
                    focused = true
                }
            }
        }
        .onTapGesture { focused = true }
        .onAppear {
            if focusOnAppear { focused = true }
        }
    }
}

// MARK: - Small texts

/// A section title in capitals. Write the text in sentence case; it is set in capitals and
/// VoiceOver reads the original. It is a heading for VoiceOver.
struct SectionHeader<Trailing: View>: View {
    let title: String
    var color: Color?
    @ViewBuilder var trailing: Trailing

    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.silo(.caption, weight: .semibold))
                .textCase(.uppercase)
                .tracking(Metrics.capsTracking)
                .foregroundStyle(color ?? palette.ink3)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String, color: Color? = nil) {
        self.init(title: title, color: color) { EmptyView() }
    }
}

/// A keyboard shortcut, written as the keys are named on the Mac: `⌘K`.
struct Keycap: View {
    let text: String

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(.siloMono(.small, weight: .medium))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
    }
}

/// A short tag: a record line's number, a state, a count.
struct StatusBadge: View {
    /// `opinion` is for what an extension thinks, and for nothing Silo saw itself.
    enum Tone: Sendable { case neutral, alert, attention, positive, opinion }

    let text: String
    var tone: Tone = .neutral
    var mono: Bool = true
    /// A solid fill, for the one badge among several that is lit.
    var filled: Bool = false

    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(mono ? .siloMono(.small, weight: .medium) : .silo(.caption, weight: .medium))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(stroke, lineWidth: 1 / max(displayScale, 1)))
    }

    private var foreground: Color {
        switch tone {
        case .neutral: filled ? palette.canvas : palette.ink2
        case .alert: filled ? palette.onCrimson : palette.crimsonText
        case .attention: filled ? palette.onAmber : palette.amberText
        case .positive: filled ? palette.canvas : palette.emeraldText
        case .opinion: filled ? palette.onOpinion : palette.opinionText
        }
    }

    private var fill: Color {
        switch tone {
        case .neutral: filled ? palette.ink : palette.hover
        case .alert: filled ? palette.crimson : palette.crimsonWash
        case .attention: filled ? palette.amber : palette.amberWash
        case .positive: filled ? palette.emerald : palette.emeraldWash
        case .opinion: filled ? palette.opinion : palette.opinionWash
        }
    }

    private var stroke: Color {
        tone == .neutral && !filled ? palette.line : .clear
    }
}

/// A toggle that narrows a list: a computer, a kind of line. 22pt tall, with an optional count.
struct FilterPill: View {
    let title: String
    var count: Int?
    var isSelected: Bool
    /// Shortens the title in the middle when the pill is offered less than its width, instead of
    /// keeping its width whatever it is offered.
    var truncates = false
    let action: @MainActor () -> Void

    @Environment(\.palette) private var palette

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                if let count {
                    Text("\(count)")
                        .font(.siloMono(.small))
                        .monospacedDigit()
                        .foregroundStyle(palette.ink2)
                }
            }
        }
        .buttonStyle(FilterPillStyle(isSelected: isSelected, truncates: truncates))
        .focusEffectDisabled()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct FilterPillStyle: ButtonStyle {
    let isSelected: Bool
    let truncates: Bool

    func makeBody(configuration: Configuration) -> some View {
        FilterPillBody(configuration: configuration, isSelected: isSelected, truncates: truncates)
    }
}

private struct FilterPillBody: View {
    let configuration: ButtonStyleConfiguration
    let isSelected: Bool
    let truncates: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale
    @Environment(\.palette) private var palette

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(.small, weight: .medium))
            .foregroundStyle(isSelected || hovered ? palette.ink : palette.ink2)
            .lineLimit(1)
            .truncationMode(.middle)
            .fixedSize(horizontal: !truncates, vertical: true)
            .padding(.horizontal, 8)
            .frame(height: Metrics.compactHeight)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(isSelected ? palette.lineStrong : palette.line, lineWidth: 1 / max(displayScale, 1)))
            .overlay {
                FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .siloAnimation(Motion.hover, value: hovered)
    }

    private var fill: Color {
        if pressed || isSelected { return palette.activeFill }
        return hovered ? palette.hover : .clear
    }
}
