import SwiftUI
import AppKit

// MARK: - Swatch

/// One sRGB color value. `Palette` builds its SwiftUI `Color` and its AppKit `NSColor` from the
/// same swatch, so SwiftUI views and the AppKit flight recorder can never drift apart.
struct Swatch: Equatable, Sendable {
    let hex: UInt32
    var alpha: Double = 1

    static let white = Swatch(hex: 0xFFFFFF)
    static let black = Swatch(hex: 0x000000)

    var red: Double { Double((hex >> 16) & 0xFF) / 255 }
    var green: Double { Double((hex >> 8) & 0xFF) / 255 }
    var blue: Double { Double(hex & 0xFF) / 255 }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
    var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }
    var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha) }

    func opacity(_ value: Double) -> Swatch { Swatch(hex: hex, alpha: alpha * value) }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self = Swatch(hex: hex, alpha: alpha).color
    }
}

// MARK: - Palette

/// Every color of the app, for one color scheme. Text tokens reach 4.5:1 on the surfaces named
/// beside them; the `…Text` variants exist because the plain accent is too light on its own wash.
struct Palette: Equatable, Sendable {
    let scheme: ColorScheme
    var isDark: Bool { scheme == .dark }

    enum Token: CaseIterable, Sendable {
        case canvas, plane, elevated
        case hover, activeFill, inactiveActiveFill, thumb
        case line, lineStrong, focusRing
        case ink, ink2, ink3
        case amber, amberText, amberWash, onAmber
        case crimson, crimsonText, crimsonWash, crimsonStrongWash, onCrimson
        case emerald, emeraldText, emeraldWash, emeraldStrongWash
        case opinion, opinionText, opinionWash, opinionRail, onOpinion
        case synKw, synStr, synCmt, synType, synFn, synNum
        case factRail, reportRail
    }

    func swatch(_ token: Token) -> Swatch {
        switch token {
        // Surfaces
        case .canvas: pick(0x0E1014, 0xFFFFFF)
        case .plane: pick(0x13161B, 0xF7F8FA)
        case .elevated: pick(0x191D24, 0xFFFFFF)

        // Fills laid over a surface
        case .hover: isDark ? .white.opacity(0.06) : .black.opacity(0.05)
        case .activeFill: isDark ? .white.opacity(0.10) : .black.opacity(0.08)
        // Selection in a window that is not key.
        case .inactiveActiveFill: isDark ? .white.opacity(0.07) : .black.opacity(0.06)
        // The moving part of a sliding control.
        case .thumb: isDark ? .white.opacity(0.10) : Swatch(hex: 0xFFFFFF)

        // Lines
        case .line: isDark ? .white.opacity(0.10) : .black.opacity(0.10)
        case .lineStrong: isDark ? .white.opacity(0.16) : .black.opacity(0.16)
        case .focusRing: pick(0xF3F5F8, 0x111318).opacity(0.45)

        // Ink. `ink3` holds 4.5:1 on canvas and elevated only; on a fill or a wash use `ink2`.
        case .ink: pick(0xF3F5F8, 0x111318)
        case .ink2: pick(0x9AA2B1, 0x525A69)
        case .ink3: pick(0x7D8595, 0x6B7385)

        // Amber: a decision that waits for the owner, a gap, a host seen for the first time.
        case .amber: pick(0xFF9F0A, 0xB45309)
        case .amberText: pick(0xFFB340, 0x9A4608)
        case .amberWash: isDark ? Swatch(hex: 0xFF9F0A, alpha: 0.14) : Swatch(hex: 0xD97706, alpha: 0.12)
        case .onAmber: pick(0x181004, 0xFFFFFF)

        // Crimson: something is wrong. `crimsonText` is for text that sits on a crimson wash.
        case .crimson: pick(0xF87171, 0xDC2626)
        case .crimsonText: pick(0xFCA5A5, 0xA61B1B)
        case .crimsonWash: isDark ? Swatch(hex: 0xEF4444, alpha: 0.14) : Swatch(hex: 0xDC2626, alpha: 0.09)
        case .crimsonStrongWash: isDark ? Swatch(hex: 0xEF4444, alpha: 0.26) : Swatch(hex: 0xDC2626, alpha: 0.17)
        case .onCrimson: pick(0x0E1014, 0xFFFFFF)

        // Emerald: running, added, passed. `emeraldText` is for text that sits on an emerald wash.
        case .emerald: pick(0x34D399, 0x15803D)
        case .emeraldText: pick(0x34D399, 0x166534)
        case .emeraldWash: isDark ? Swatch(hex: 0x10B981, alpha: 0.12) : Swatch(hex: 0x16A34A, alpha: 0.09)
        case .emeraldStrongWash: isDark ? Swatch(hex: 0x10B981, alpha: 0.26) : Swatch(hex: 0x16A34A, alpha: 0.18)

        // Indigo: an opinion from an extension, and nothing else. `opinionText` holds 7:1 on
        // canvas, on plane and on the wash over either. `opinionRail` is a solid edge beside an
        // opinion and holds 3:1. `onOpinion` is for text on a solid `opinion` fill.
        case .opinion: pick(0x8B7CF6, 0x6D28D9)
        case .opinionText: pick(0xB4A9FA, 0x5B21B6)
        case .opinionWash: isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.14) : Swatch(hex: 0x6D28D9, alpha: 0.08)
        case .opinionRail: isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.70) : Swatch(hex: 0x6D28D9, alpha: 0.65)
        case .onOpinion: pick(0x0E1014, 0xFFFFFF)

        // Syntax. Each holds 4.5:1 on canvas and on both diff washes.
        case .synKw: pick(0xC4B5FD, 0x6D28D9)
        case .synStr: pick(0x86EFAC, 0x15603A)
        case .synCmt: pick(0x8B95A7, 0x596273)
        case .synType: pick(0x67E8F9, 0x155E75)
        case .synFn: pick(0x93C5FD, 0x1A46C4)
        case .synNum: pick(0xFDBA74, 0x9A3412)

        // Epistemic rail (≥3.5:1 non-text contrast in both modes)
        case .factRail: isDark ? Swatch(hex: 0xF3F5F8, alpha: 0.44) : Swatch(hex: 0x111318, alpha: 0.50)
        case .reportRail: pick(0x7D8595, 0x6B7385)
        }
    }

    func color(_ token: Token) -> Color { swatch(token).color }
    func nsColor(_ token: Token) -> NSColor { swatch(token).nsColor }

    private func pick(_ dark: UInt32, _ light: UInt32) -> Swatch {
        Swatch(hex: isDark ? dark : light)
    }

    // SwiftUI colors
    var canvas: Color { color(.canvas) }
    var plane: Color { color(.plane) }
    var elevated: Color { color(.elevated) }
    var hover: Color { color(.hover) }
    var activeFill: Color { color(.activeFill) }
    var inactiveActiveFill: Color { color(.inactiveActiveFill) }
    var thumb: Color { color(.thumb) }
    var line: Color { color(.line) }
    var lineStrong: Color { color(.lineStrong) }
    var focusRing: Color { color(.focusRing) }
    var ink: Color { color(.ink) }
    var ink2: Color { color(.ink2) }
    var ink3: Color { color(.ink3) }
    var amber: Color { color(.amber) }
    var amberText: Color { color(.amberText) }
    var amberWash: Color { color(.amberWash) }
    var onAmber: Color { color(.onAmber) }
    var crimson: Color { color(.crimson) }
    var crimsonText: Color { color(.crimsonText) }
    var crimsonWash: Color { color(.crimsonWash) }
    var crimsonStrongWash: Color { color(.crimsonStrongWash) }
    var onCrimson: Color { color(.onCrimson) }
    var emerald: Color { color(.emerald) }
    var emeraldText: Color { color(.emeraldText) }
    var emeraldWash: Color { color(.emeraldWash) }
    var emeraldStrongWash: Color { color(.emeraldStrongWash) }
    var opinion: Color { color(.opinion) }
    var opinionText: Color { color(.opinionText) }
    var opinionWash: Color { color(.opinionWash) }
    var opinionRail: Color { color(.opinionRail) }
    var onOpinion: Color { color(.onOpinion) }
    var synKw: Color { color(.synKw) }
    var synStr: Color { color(.synStr) }
    var synCmt: Color { color(.synCmt) }
    var synType: Color { color(.synType) }
    var synFn: Color { color(.synFn) }
    var synNum: Color { color(.synNum) }

    // AppKit colors, from the same swatches
    var nsCanvas: NSColor { nsColor(.canvas) }
    var nsPlane: NSColor { nsColor(.plane) }
    var nsElevated: NSColor { nsColor(.elevated) }
    var nsHover: NSColor { nsColor(.hover) }
    var nsActiveFill: NSColor { nsColor(.activeFill) }
    var nsInactiveActiveFill: NSColor { nsColor(.inactiveActiveFill) }
    var nsLine: NSColor { nsColor(.line) }
    var nsLineStrong: NSColor { nsColor(.lineStrong) }
    var nsFocusRing: NSColor { nsColor(.focusRing) }
    var nsInk: NSColor { nsColor(.ink) }
    var nsInk2: NSColor { nsColor(.ink2) }
    var nsInk3: NSColor { nsColor(.ink3) }
    var nsAmber: NSColor { nsColor(.amber) }
    var nsAmberText: NSColor { nsColor(.amberText) }
    var nsAmberWash: NSColor { nsColor(.amberWash) }
    var nsCrimson: NSColor { nsColor(.crimson) }
    var nsCrimsonText: NSColor { nsColor(.crimsonText) }
    var nsCrimsonWash: NSColor { nsColor(.crimsonWash) }
    var nsEmerald: NSColor { nsColor(.emerald) }
    var nsOpinion: NSColor { nsColor(.opinion) }
    var nsOpinionText: NSColor { nsColor(.opinionText) }
    var nsOpinionWash: NSColor { nsColor(.opinionWash) }
    var nsOpinionRail: NSColor { nsColor(.opinionRail) }
    var nsFactRail: NSColor { nsColor(.factRail) }
    var nsReportRail: NSColor { nsColor(.reportRail) }

    /// The color of the epistemic rail for one row. An alert turns a fact or a report crimson.
    /// An opinion is always indigo: crimson would make it look like something Silo saw.
    func railSwatch(_ kind: EpistemicKind, alert: Bool = false) -> Swatch {
        switch kind {
        case .fact: swatch(alert ? .crimson : .factRail)
        case .report: swatch(alert ? .crimson : .reportRail)
        case .opinion: swatch(.opinion)
        case .gap: swatch(.amber)
        }
    }

    func railColor(_ kind: EpistemicKind, alert: Bool = false) -> Color { railSwatch(kind, alert: alert).color }
    func nsRailColor(_ kind: EpistemicKind, alert: Bool = false) -> NSColor { railSwatch(kind, alert: alert).nsColor }
}

// MARK: - Metrics

enum Metrics {
    /// Corner radii. Every rounded shape is `.continuous`, the stroke as well as the fill.
    enum Radius {
        static let badge: CGFloat = 4
        static let control: CGFloat = 6
        static let inset: CGFloat = 10
        static let floating: CGFloat = 14
    }

    /// The five text sizes. Mono text is set 1pt smaller than the sans beside it (`Font.siloMono`).
    enum TextSize: CGFloat, Sendable {
        case caption = 11
        case label = 12
        case body = 13
        case title = 15
        case display = 22
    }

    static let regularHeight: CGFloat = 28
    static let compactHeight: CGFloat = 22
    /// List rows. The dotted report rail tiles without a seam on this height.
    static let rowHeight: CGFloat = 24

    static let capsTracking: CGFloat = 0.7

    static let hoverDuration: Double = 0.12
    static let selectDuration: Double = 0.18

    static let focusRingWidth: CGFloat = 1.5
    static let disabledOpacity: Double = 0.40

    static func controlHeight(compact: Bool) -> CGFloat {
        compact ? compactHeight : regularHeight
    }
}

/// The two animations of the app. Neither bounces and nothing scales on press.
enum Motion {
    static var hover: Animation { .easeOut(duration: Metrics.hoverDuration) }
    static var select: Animation { .easeInOut(duration: Metrics.selectDuration) }
}

extension Font {
    static func silo(_ size: Metrics.TextSize, weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue, weight: weight)
    }

    /// Mono, 1pt smaller than the sans text of the same step.
    static func siloMono(_ size: Metrics.TextSize, weight: Font.Weight = .regular) -> Font {
        .system(size: size.rawValue - 1, weight: weight, design: .monospaced)
    }
}

extension NSFont {
    static func silo(_ size: Metrics.TextSize, weight: NSFont.Weight = .regular) -> NSFont {
        .systemFont(ofSize: size.rawValue, weight: weight)
    }

    /// Mono, 1pt smaller than the sans text of the same step.
    static func siloMono(_ size: Metrics.TextSize, weight: NSFont.Weight = .regular) -> NSFont {
        .monospacedSystemFont(ofSize: size.rawValue - 1, weight: weight)
    }
}

// MARK: - Hairline and surfaces

/// A divider exactly one device pixel thick.
struct Hairline: View {
    let color: Color
    var vertical: Bool = false

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let thickness = 1 / max(displayScale, 1)
        Rectangle()
            .fill(color)
            .frame(width: vertical ? thickness : nil, height: vertical ? nil : thickness)
    }
}

/// A fill and its one-pixel border, drawn with the same continuous shape.
private struct SurfaceModifier: ViewModifier {
    let fill: Color
    let stroke: Color?
    let radius: CGFloat

    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background {
            shape
                .fill(fill)
                .overlay(shape.strokeBorder(stroke ?? .clear, lineWidth: 1 / max(displayScale, 1)))
        }
    }
}

/// A panel that floats over the window: the secrets panel, the jump panel, a toast.
private struct FloatingPanelModifier: ViewModifier {
    let palette: Palette

    @Environment(\.displayScale) private var displayScale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.floating, style: .continuous)
        content
            .background(shape.fill(palette.elevated))
            .clipShape(shape)
            .overlay(shape.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
            .shadow(color: .black.opacity(palette.isDark ? 0.45 : 0.14), radius: 24, y: 10)
    }
}

extension View {
    func siloSurface(fill: Color, stroke: Color? = nil, radius: CGFloat = Metrics.Radius.inset) -> some View {
        modifier(SurfaceModifier(fill: fill, stroke: stroke, radius: radius))
    }

    func siloFloatingPanel(_ palette: Palette) -> some View {
        modifier(FloatingPanelModifier(palette: palette))
    }
}

/// The keyboard focus ring of the family: 1.5pt, 1pt outside the control it rings.
struct FocusRing: View {
    let visible: Bool
    let radius: CGFloat
    let palette: Palette

    private let outset: CGFloat = 2.5

    var body: some View {
        RoundedRectangle(cornerRadius: radius + outset, style: .continuous)
            .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
            .padding(-outset)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
    }
}

// MARK: - Buttons

/// The one button of the app.
///
/// - `attention`: amber. Only for a decision that waits for the owner, like Allow.
/// - `primary`: ink. An ordinary confirm, like Save, Fork or Export.
/// - `subtle`: the default, a bordered button on a surface.
/// - `danger`: an action that denies or deletes.
/// - `ghost`: no fill until hovered. Toolbars and rows.
///
/// Apply it with `actionButton(_:_:compact:iconOnly:)`, which also turns off the system focus
/// effect so that only the family's ring shows.
struct ActionButtonStyle: ButtonStyle {
    enum Variant: Sendable { case attention, primary, subtle, danger, ghost }

    let palette: Palette
    var variant: Variant = .subtle
    var compact: Bool = false
    /// A square button for a single symbol.
    var iconOnly: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ActionButtonBody(
            configuration: configuration,
            palette: palette,
            variant: variant,
            compact: compact,
            iconOnly: iconOnly
        )
    }
}

/// Holds the hover state, which a `ButtonStyle` cannot hold itself.
private struct ActionButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let variant: ActionButtonStyle.Variant
    let compact: Bool
    let iconOnly: Bool

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let height = Metrics.controlHeight(compact: compact)
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(compact ? .label : .body, weight: .medium))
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
                FocusRing(visible: isEnabled && isFocused, radius: Metrics.Radius.control, palette: palette)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovered)
    }

    private var foreground: Color {
        switch variant {
        case .attention: palette.onAmber
        case .primary: palette.canvas
        case .subtle: palette.ink
        case .danger: palette.crimsonText
        case .ghost: (hovered || pressed) ? palette.ink : palette.ink2
        }
    }

    private var baseFill: Color {
        switch variant {
        case .attention: palette.amber
        case .primary: palette.ink
        case .subtle: palette.elevated
        case .danger: palette.crimsonWash
        case .ghost: .clear
        }
    }

    /// Laid over the base fill while hovered or pressed. On the two solid fills the hover moves
    /// away from the label color, so the label never loses contrast.
    private var stateFill: Color {
        guard hovered || pressed else { return .clear }
        switch variant {
        case .attention:
            if pressed { return .black.opacity(palette.isDark ? 0.16 : 0.20) }
            return palette.isDark ? .white.opacity(0.12) : .black.opacity(0.10)
        case .primary:
            return palette.isDark
                ? .black.opacity(pressed ? 0.20 : 0.10)
                : .white.opacity(pressed ? 0.24 : 0.14)
        case .subtle, .ghost:
            return pressed ? palette.activeFill : palette.hover
        case .danger:
            return pressed ? palette.crimsonStrongWash : palette.crimsonWash
        }
    }

    private var stroke: Color {
        switch variant {
        case .subtle: palette.lineStrong
        case .danger: palette.crimson.opacity(0.32)
        case .attention, .primary, .ghost: .clear
        }
    }
}

extension View {
    /// Styles a `Button` as a member of the family.
    func actionButton(
        _ palette: Palette,
        _ variant: ActionButtonStyle.Variant = .subtle,
        compact: Bool = false,
        iconOnly: Bool = false
    ) -> some View {
        buttonStyle(ActionButtonStyle(palette: palette, variant: variant, compact: compact, iconOnly: iconOnly))
            .focusEffectDisabled()
    }
}

// MARK: - Sliding control

/// A segmented choice whose thumb slides. 28pt tall, or 22pt when compact. The whole surface is
/// clickable, and a segment keeps its width whether selected or not.
struct SlidingControl<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String
    let palette: Palette
    var compact: Bool = false

    @Namespace private var thumbSpace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options) { option in
                Button {
                    selection = option
                } label: {
                    Text(label(option))
                }
                .buttonStyle(
                    SlidingSegmentStyle(
                        palette: palette,
                        compact: compact,
                        active: option == selection,
                        thumbSpace: thumbSpace
                    )
                )
                .focusEffectDisabled()
                .accessibilityAddTraits(option == selection ? .isSelected : [])
            }
        }
        .frame(height: Metrics.controlHeight(compact: compact))
        .background(
            RoundedRectangle(cornerRadius: SlidingControlMetrics.trackRadius, style: .continuous)
                .fill(palette.hover)
        )
        .fixedSize()
        .animation(Motion.select, value: selection)
    }
}

/// Nested radii: the track's radius is the thumb's radius plus the padding between them.
private enum SlidingControlMetrics {
    static let padding: CGFloat = 2
    static let thumbRadius: CGFloat = Metrics.Radius.control
    static let trackRadius: CGFloat = thumbRadius + padding
}

private struct SlidingSegmentStyle: ButtonStyle {
    let palette: Palette
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        SlidingSegmentBody(
            configuration: configuration,
            palette: palette,
            compact: compact,
            active: active,
            thumbSpace: thumbSpace
        )
    }
}

private struct SlidingSegmentBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let compact: Bool
    let active: Bool
    let thumbSpace: Namespace.ID

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.displayScale) private var displayScale

    private var hovered: Bool { isEnabled && hovering }
    private var pressed: Bool { isEnabled && configuration.isPressed }

    var body: some View {
        let thumb = RoundedRectangle(cornerRadius: SlidingControlMetrics.thumbRadius, style: .continuous)

        configuration.label
            .font(.silo(compact ? .label : .body, weight: .medium))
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
                            .overlay(thumb.strokeBorder(palette.lineStrong, lineWidth: 1 / max(displayScale, 1)))
                            .matchedGeometryEffect(id: "thumb", in: thumbSpace)
                    } else if hovered || pressed {
                        thumb.fill(pressed ? palette.activeFill : palette.hover)
                    }
                    thumb
                        .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                        .opacity(isEnabled && isFocused ? 1 : 0)
                }
                .padding(SlidingControlMetrics.padding)
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovered)
    }
}

// MARK: - Text fields

/// The one text field of the app. 28pt tall, or 22pt when compact.
struct SiloTextField: View {
    let placeholder: String
    @Binding var text: String
    let palette: Palette
    var compact: Bool = false
    var monospaced: Bool = false
    /// An SF Symbol shown before the text, like `magnifyingglass`.
    var symbol: String? = nil
    var focusOnAppear: Bool = false
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        FieldChrome(
            placeholder: placeholder,
            isEmpty: text.isEmpty,
            palette: palette,
            compact: compact,
            monospaced: monospaced,
            symbol: symbol,
            focusOnAppear: focusOnAppear,
            onSubmit: onSubmit
        ) {
            TextField("", text: $text)
        }
    }
}

/// The same field for a value that must not be shown.
struct SiloSecureField: View {
    let placeholder: String
    @Binding var text: String
    let palette: Palette
    var compact: Bool = false
    var focusOnAppear: Bool = false
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        FieldChrome(
            placeholder: placeholder,
            isEmpty: text.isEmpty,
            palette: palette,
            compact: compact,
            monospaced: false,
            symbol: nil,
            focusOnAppear: focusOnAppear,
            onSubmit: onSubmit
        ) {
            SecureField("", text: $text)
        }
    }
}

/// The shell both fields share: fill, border, focus ring and placeholder. The placeholder is
/// drawn here, not by the system, so its color is the same in every state.
private struct FieldChrome<Field: View>: View {
    let placeholder: String
    let isEmpty: Bool
    let palette: Palette
    let compact: Bool
    let monospaced: Bool
    let symbol: String?
    let focusOnAppear: Bool
    let onSubmit: (() -> Void)?
    @ViewBuilder let field: Field

    @FocusState private var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.displayScale) private var displayScale

    private var font: Font {
        let size: Metrics.TextSize = compact ? .label : .body
        return monospaced ? .siloMono(size) : .silo(size)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(palette.ink3)
                    .accessibilityHidden(true)
            }
            ZStack(alignment: .leading) {
                if isEmpty {
                    Text(placeholder)
                        .foregroundStyle(palette.ink3)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                field
                    .textFieldStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .tint(palette.ink)
                    .focused($focused)
                    .onSubmit { onSubmit?() }
                    .accessibilityLabel(placeholder)
            }
            .font(font)
        }
        .padding(.horizontal, compact ? 7 : 9)
        .frame(height: Metrics.controlHeight(compact: compact))
        .background(shape.fill(palette.elevated))
        .overlay(
            shape.strokeBorder(
                focused ? palette.focusRing : palette.lineStrong,
                lineWidth: focused ? Metrics.focusRingWidth : 1 / max(displayScale, 1)
            )
        )
        .contentShape(shape)
        .onTapGesture { focused = true }
        .opacity(isEnabled ? 1 : Metrics.disabledOpacity)
        .animation(Motion.hover, value: focused)
        .onAppear {
            if focusOnAppear { focused = true }
        }
    }
}

// MARK: - Small labels

/// A keyboard shortcut. For neutral surfaces: rows, and subtle or ghost buttons.
struct KbdBadge: View {
    let text: String
    let palette: Palette

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(.silo(.caption, weight: .medium))
            .foregroundStyle(palette.ink2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 16)
            .background(shape.fill(palette.hover))
            .overlay(shape.strokeBorder(palette.line, lineWidth: 1 / max(displayScale, 1)))
    }
}

/// A short tag: a record line's id, a state, a count.
struct SiloBadge: View {
    /// `opinion` is for what an extension thinks, and for nothing Silo saw itself.
    enum Tone: Sendable { case neutral, alert, attention, positive, opinion }

    let text: String
    let palette: Palette
    var tone: Tone = .neutral
    var mono: Bool = true
    /// A solid fill, for the one badge among several that is lit.
    var filled: Bool = false

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.badge, style: .continuous)
        Text(text)
            .font(mono ? .siloMono(.label, weight: .medium) : .silo(.caption, weight: .medium))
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

/// A section label in capitals. Write the text in sentence case; the label sets it in capitals
/// and keeps the original for VoiceOver.
struct CapsLabel: View {
    let text: String
    let palette: Palette
    var color: Color? = nil

    var body: some View {
        Text(text)
            .font(.silo(.caption, weight: .semibold))
            .textCase(.uppercase)
            .tracking(Metrics.capsTracking)
            .foregroundStyle(color ?? palette.ink3)
            .lineLimit(1)
    }
}

// MARK: - Epistemic rail

/// How a line came to be known: Silo saw it (`fact`), a program inside the computer told it
/// (`report`), an extension thinks it (`opinion`), or Silo could not see for a while (`gap`).
enum EpistemicKind: String, CaseIterable, Sendable {
    case fact, report, opinion, gap

    /// Shown as the tooltip and read by VoiceOver.
    var helpText: String {
        switch self {
        case .fact: "Fact seen by Silo"
        case .report: "Unverified report from the computer"
        case .opinion: "Opinion from an extension"
        case .gap: "Gap in the record"
        }
    }
}

/// The geometry of the rail, shared by the SwiftUI view and by AppKit cells that draw it.
/// Every rail is symmetric top to bottom, so it reads the same in a flipped view.
enum EpistemicRail {
    static let width: CGFloat = 12
    static let lineWidth: CGFloat = 2
    static let dotSize: CGFloat = 2
    static let dotPitch: CGFloat = 6

    /// The diamond of an opinion: corner to corner, and the stroke it is drawn with.
    static let diamondSize: CGFloat = 5
    static let diamondStroke: CGFloat = 1.25
    /// The faint line above and below the diamond: its width, its opacity against the diamond's
    /// color, and the clear space it leaves around the diamond.
    static let stemWidth: CGFloat = 1
    static let stemOpacity: Double = 0.35
    static let stemGap: CGFloat = 2.5

    /// The solid rail of a fact or a gap, full height so that rows join.
    static func lineRect(height: CGFloat) -> CGRect {
        CGRect(x: (width - lineWidth) / 2, y: 0, width: lineWidth, height: height)
    }

    /// The square dots of a report, on whole points. On a height that is a multiple of the
    /// pitch, like 24pt rows, the dots of one row continue into the next at the same pitch.
    static func dotRects(height: CGFloat) -> [CGRect] {
        let count = Int((height / dotPitch).rounded(.down))
        guard count > 0 else { return [] }
        let leftover = height - CGFloat(count) * dotPitch
        let top = ((leftover + dotPitch - dotSize) / 2).rounded()
        return (0..<count).map { index in
            CGRect(x: (width - dotSize) / 2, y: top + CGFloat(index) * dotPitch, width: dotSize, height: dotSize)
        }
    }

    /// Where the diamond of an opinion sits: in the middle of its rail. A rail carries one
    /// diamond however tall it is, so one diamond is one opinion. `nil` on a rail too short
    /// to hold it.
    static func diamondCenter(height: CGFloat) -> CGPoint? {
        guard height >= diamondSize + 2 * diamondStroke else { return nil }
        return CGPoint(x: width / 2, y: height / 2)
    }

    /// The outline of the diamond, to stroke at `diamondStroke` with a miter join.
    static func diamondPath(height: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard let center = diamondCenter(height: height) else { return path }
        let half = diamondSize / 2
        path.move(to: CGPoint(x: center.x, y: center.y - half))
        path.addLine(to: CGPoint(x: center.x + half, y: center.y))
        path.addLine(to: CGPoint(x: center.x, y: center.y + half))
        path.addLine(to: CGPoint(x: center.x - half, y: center.y))
        path.closeSubpath()
        return path
    }

    /// The stems above and below the diamond, to fill at `stemOpacity`. They run to both ends
    /// of the rail, so the opinions of consecutive rows hang on one line.
    static func stemRects(height: CGFloat) -> [CGRect] {
        guard let center = diamondCenter(height: height) else { return [] }
        let reach = diamondSize / 2 + stemGap
        let x = (width - stemWidth) / 2
        return [
            CGRect(x: x, y: 0, width: stemWidth, height: center.y - reach),
            CGRect(x: x, y: center.y + reach, width: stemWidth, height: height - center.y - reach)
        ].filter { $0.height > 0 }
    }
}

/// The 12pt rail at the start of a row: a solid line for a fact, square dots for a report, a
/// hollow diamond on a faint stem for an opinion, a solid amber line for a gap. An alert turns
/// a fact or a report crimson.
struct EpistemicRailView: View {
    let kind: EpistemicKind
    let palette: Palette
    var alert: Bool = false

    var body: some View {
        let kind = kind
        let color = palette.railColor(kind, alert: alert)

        Canvas { context, size in
            switch kind {
            case .fact, .gap:
                context.fill(Path(EpistemicRail.lineRect(height: size.height)), with: .color(color))
            case .report:
                for rect in EpistemicRail.dotRects(height: size.height) {
                    context.fill(Path(rect), with: .color(color))
                }
            case .opinion:
                for rect in EpistemicRail.stemRects(height: size.height) {
                    context.fill(Path(rect), with: .color(color.opacity(EpistemicRail.stemOpacity)))
                }
                context.stroke(
                    Path(EpistemicRail.diamondPath(height: size.height)),
                    with: .color(color),
                    style: StrokeStyle(lineWidth: EpistemicRail.diamondStroke, lineJoin: .miter)
                )
            }
        }
        .frame(width: EpistemicRail.width)
        .frame(maxHeight: .infinity)
        .help(kind.helpText)
        .accessibilityElement()
        .accessibilityLabel(kind.helpText)
    }
}

// MARK: - Computer status

enum ComputerStatus: String, CaseIterable, Sendable {
    case running, paused, idle, stopped

    var label: String {
        switch self {
        case .running: "Running"
        case .paused: "Paused"
        case .idle: "Idle"
        case .stopped: "Stopped"
        }
    }
}

/// A 6pt mark that tells the state by shape as well as by color: a filled circle runs, two bars
/// are paused, a hollow circle is idle, a filled square is stopped.
struct ComputerStatusMark: View {
    let status: ComputerStatus
    let palette: Palette

    private let side: CGFloat = 6
    private let stroke: CGFloat = 1.5

    var body: some View {
        Group {
            switch status {
            case .running:
                Circle().fill(palette.emerald)
            case .paused:
                HStack(spacing: 2) {
                    Rectangle().fill(palette.ink2).frame(width: stroke)
                    Rectangle().fill(palette.ink2).frame(width: stroke)
                }
            case .idle:
                Circle().strokeBorder(palette.ink2, lineWidth: stroke)
            case .stopped:
                Rectangle().fill(palette.ink2).padding(0.5)
            }
        }
        .frame(width: side, height: side)
        .help(status.label)
        .accessibilityElement()
        .accessibilityLabel(status.label)
    }
}

// MARK: - Logo

/// The Silo mark: three open rings, the innermost in the accent. One geometry feeds the SwiftUI
/// view, the menu bar image and the app icon.
enum SiloLogoGeometry {
    struct Arc: Sendable {
        /// As a fraction of the mark's side.
        let radius: CGFloat
        /// Clockwise from 3 o'clock, in a coordinate space whose y axis points down.
        let startDegrees: CGFloat
        let sweepDegrees: CGFloat
        let opacity: Double
        let isAccent: Bool
    }

    /// As a fraction of the mark's side. The outer ring's stroke ends exactly on the edge.
    static let lineWidth: CGFloat = 0.096

    static let arcs: [Arc] = [
        Arc(radius: 0.452, startDegrees: -6, sweepDegrees: 288, opacity: 0.90, isAccent: false),
        Arc(radius: 0.288, startDegrees: 92, sweepDegrees: 266, opacity: 0.55, isAccent: false),
        Arc(radius: 0.124, startDegrees: 190, sweepDegrees: 245, opacity: 1, isAccent: true)
    ]

    static func path(for arc: Arc, in rect: CGRect) -> CGPath {
        let side = min(rect.width, rect.height)
        let start = arc.startDegrees * .pi / 180
        let path = CGMutablePath()
        path.addArc(
            center: CGPoint(x: rect.midX, y: rect.midY),
            radius: arc.radius * side,
            startAngle: start,
            endAngle: start + arc.sweepDegrees * .pi / 180,
            clockwise: false
        )
        return path
    }

    static func strokeWidth(in rect: CGRect) -> CGFloat {
        lineWidth * min(rect.width, rect.height)
    }
}

struct SiloLogoMark: View {
    var size: CGFloat = 16
    var accent: Color
    var ring: Color

    var body: some View {
        let accent = accent
        let ring = ring

        Canvas { context, canvasSize in
            let rect = CGRect(origin: .zero, size: canvasSize)
            let style = StrokeStyle(lineWidth: SiloLogoGeometry.strokeWidth(in: rect), lineCap: .round)
            for arc in SiloLogoGeometry.arcs {
                context.stroke(
                    Path(SiloLogoGeometry.path(for: arc, in: rect)),
                    with: .color(arc.isAccent ? accent : ring.opacity(arc.opacity)),
                    style: style
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Draws the mark as AppKit images.
enum SiloIconRenderer {
    /// For `NSStatusItem` or a `MenuBarExtra` label. A template image: the menu bar tints it.
    static func menuBarTemplateImage(side: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            strokeMark(in: context, rect: rect.insetBy(dx: 1, dy: 1), ring: .black, accent: .black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Silo"
        return image
    }

    /// For `NSApp.applicationIconImage`: the mark on a dark rounded tile, on the macOS icon grid.
    static func appIconImage(side: CGFloat = 512) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let dark = Palette(scheme: .dark)
            let unit = min(rect.width, rect.height) / 1024
            let tile = rect.insetBy(dx: 100 * unit, dy: 100 * unit)
            let tilePath = RoundedRectangle(cornerRadius: 185 * unit, style: .continuous).path(in: tile).cgPath

            context.saveGState()
            context.addPath(tilePath)
            context.clip()
            let colors = [dark.swatch(.elevated).cgColor, dark.swatch(.canvas).cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: tile.midX, y: tile.minY),
                    end: CGPoint(x: tile.midX, y: tile.maxY),
                    options: []
                )
            }
            // An inner edge light, drawn inside the clip so that only its inner half shows.
            context.addPath(tilePath)
            context.setStrokeColor(Swatch.white.opacity(0.14).cgColor)
            context.setLineWidth(8 * unit)
            context.strokePath()
            context.restoreGState()

            strokeMark(
                in: context,
                rect: tile.insetBy(dx: 190 * unit, dy: 190 * unit),
                ring: dark.swatch(.ink),
                accent: dark.swatch(.amber)
            )
            return true
        }
        image.accessibilityDescription = "Silo"
        return image
    }

    private static func strokeMark(in context: CGContext, rect: CGRect, ring: Swatch, accent: Swatch) {
        context.saveGState()
        context.setLineCap(.round)
        context.setLineWidth(SiloLogoGeometry.strokeWidth(in: rect))
        for arc in SiloLogoGeometry.arcs {
            context.addPath(SiloLogoGeometry.path(for: arc, in: rect))
            context.setStrokeColor((arc.isAccent ? accent : ring.opacity(arc.opacity)).cgColor)
            context.strokePath()
        }
        context.restoreGState()
    }
}

// MARK: - Code syntax

enum CodeLanguage: Sendable {
    case typescript, zig, json, config, plain

    static func infer(fromPath path: String) -> CodeLanguage {
        let name = (path as NSString).lastPathComponent.lowercased()
        switch (name as NSString).pathExtension {
        case "ts", "tsx", "js", "jsx", "mjs", "cjs": return .typescript
        case "zig": return .zig
        case "json": return .json
        case "yml", "yaml", "toml", "ini", "env", "sh": return .config
        default: return name.hasSuffix("rc") ? .config : .plain
        }
    }
}

/// A small line highlighter for diffs. It colors one line at a time and can lay a wash behind
/// the part of the line that changed.
enum CodeSyntax {
    enum TokenKind: Sendable { case plain, keyword, type, function, string, comment, number, punctuation }

    struct Token: Equatable, Sendable {
        let text: String
        let kind: TokenKind
    }

    /// - Parameters:
    ///   - emphasis: The changed part of the line, as character offsets into `code`.
    ///   - emphasisColor: The wash laid behind that part.
    static func render(
        _ code: String,
        language: CodeLanguage = .typescript,
        emphasis: Range<Int>? = nil,
        emphasisColor: Color? = nil,
        palette: Palette
    ) -> AttributedString {
        var out = AttributedString()

        func append(_ text: String, _ kind: TokenKind, emphasized: Bool) {
            guard !text.isEmpty else { return }
            // Set by attribute key, which needs no key path and so compiles cleanly under every
            // concurrency setting.
            var run = AttributedString(text)
            run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] =
                color(for: kind, emphasized: emphasized, palette: palette)
            if emphasized {
                run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] = emphasisColor
            }
            out.append(run)
        }

        var offset = 0
        for token in tokens(code, language: language) {
            let length = token.text.count
            let span = offset..<(offset + length)
            if let emphasis, emphasisColor != nil, emphasis.overlaps(span) {
                let characters = Array(token.text)
                let lower = max(emphasis.lowerBound, span.lowerBound) - offset
                let upper = min(emphasis.upperBound, span.upperBound) - offset
                append(String(characters[..<lower]), token.kind, emphasized: false)
                append(String(characters[lower..<upper]), token.kind, emphasized: true)
                append(String(characters[upper...]), token.kind, emphasized: false)
            } else {
                append(token.text, token.kind, emphasized: false)
            }
            offset += length
        }
        return out
    }

    /// Comments and punctuation are too faint on the stronger wash, so there they take full ink.
    private static func color(for kind: TokenKind, emphasized: Bool, palette: Palette) -> Color {
        switch kind {
        case .plain: palette.ink
        case .keyword: palette.synKw
        case .type: palette.synType
        case .function: palette.synFn
        case .string: palette.synStr
        case .number: palette.synNum
        case .comment: emphasized ? palette.ink : palette.synCmt
        case .punctuation: emphasized ? palette.ink : palette.ink2
        }
    }

    static func tokens(_ code: String, language: CodeLanguage) -> [Token] {
        guard !code.isEmpty else { return [] }
        guard language != .plain else { return [Token(text: code, kind: .plain)] }

        let chars = Array(code)
        var out: [Token] = []

        func emit(_ range: Range<Int>, _ kind: TokenKind) {
            guard !range.isEmpty else { return }
            let text = String(chars[range])
            if let last = out.last, last.kind == kind, kind == .plain || kind == .punctuation {
                out[out.count - 1] = Token(text: last.text + text, kind: kind)
            } else {
                out.append(Token(text: text, kind: kind))
            }
        }

        // A line of a config file is a comment only when it starts with the comment mark.
        if language == .config,
           let first = chars.firstIndex(where: { !$0.isWhitespace }),
           chars[first] == "#" || chars[first] == ";" {
            emit(0..<first, .plain)
            emit(first..<chars.count, .comment)
            return out
        }

        let quotes = quoteCharacters(for: language)
        var index = 0
        while index < chars.count {
            let char = chars[index]

            if startsLineComment(chars, at: index, language: language) {
                emit(index..<chars.count, .comment)
                break
            }

            if quotes.contains(char) {
                var end = index + 1
                while end < chars.count, chars[end] != char {
                    end += chars[end] == "\\" ? 2 : 1
                }
                end = min(end + 1, chars.count)
                emit(index..<end, language == .json && isFollowedByColon(chars, from: end) ? .function : .string)
                index = end
                continue
            }

            if isWordStart(char, language: language) {
                var end = index + 1
                while end < chars.count, isWordPart(chars[end]) { end += 1 }
                let word = String(chars[index..<end])
                let called = end < chars.count && chars[end] == "("
                emit(index..<end, kind(of: word, called: called, language: language))
                index = end
                continue
            }

            if char.isNumber {
                var end = index + 1
                while end < chars.count, chars[end].isNumber || chars[end].isLetter || chars[end] == "." || chars[end] == "_" {
                    end += 1
                }
                emit(index..<end, .number)
                index = end
                continue
            }

            emit(index..<(index + 1), char.isWhitespace ? .plain : .punctuation)
            index += 1
        }
        return out
    }

    private static let typescriptKeywords: Set<String> = [
        "import", "export", "from", "as", "default", "function", "const", "let", "var", "return", "if", "else",
        "for", "of", "in", "while", "do", "switch", "case", "break", "continue", "throw", "try", "catch", "finally",
        "new", "async", "await", "class", "extends", "implements", "interface", "type", "enum", "readonly", "static",
        "public", "private", "protected", "typeof", "instanceof", "is", "this", "super", "true", "false", "null",
        "undefined"
    ]
    private static let typescriptTypes: Set<String> = [
        "string", "number", "boolean", "unknown", "void", "any", "never", "object", "bigint", "symbol"
    ]
    private static let zigKeywords: Set<String> = [
        "const", "var", "fn", "pub", "return", "if", "else", "try", "catch", "defer", "errdefer", "comptime", "struct",
        "enum", "union", "switch", "for", "while", "break", "continue", "test", "error", "orelse", "and", "or", "null",
        "undefined", "true", "false"
    ]
    private static let zigTypes: Set<String> = [
        "void", "bool", "u8", "u16", "u32", "u64", "i32", "i64", "usize", "isize", "f32", "f64", "anytype", "type"
    ]
    private static let literalKeywords: Set<String> = ["true", "false", "null"]

    private static func kind(of word: String, called: Bool, language: CodeLanguage) -> TokenKind {
        switch language {
        case .typescript:
            if typescriptKeywords.contains(word) { return .keyword }
            if typescriptTypes.contains(word) { return .type }
            if called { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .zig:
            if word.hasPrefix("@") { return .function }
            if zigKeywords.contains(word) { return .keyword }
            if zigTypes.contains(word) { return .type }
            if called { return .function }
            return word.first?.isUppercase == true ? .type : .plain
        case .json, .config:
            return literalKeywords.contains(word) ? .keyword : .plain
        case .plain:
            return .plain
        }
    }

    private static func quoteCharacters(for language: CodeLanguage) -> Set<Character> {
        switch language {
        case .typescript: ["\"", "'", "`"]
        case .config: ["\"", "'"]
        case .zig, .json: ["\""]
        case .plain: []
        }
    }

    private static func startsLineComment(_ chars: [Character], at index: Int, language: CodeLanguage) -> Bool {
        switch language {
        case .typescript, .zig:
            chars[index] == "/" && index + 1 < chars.count && chars[index + 1] == "/"
        case .config:
            chars[index] == "#" && index > 0 && chars[index - 1].isWhitespace
        case .json, .plain:
            false
        }
    }

    private static func isFollowedByColon(_ chars: [Character], from index: Int) -> Bool {
        var cursor = index
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        return cursor < chars.count && chars[cursor] == ":"
    }

    private static func isWordStart(_ char: Character, language: CodeLanguage) -> Bool {
        char.isLetter || char == "_" || char == "$" || (char == "@" && language == .zig)
    }

    private static func isWordPart(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_" || char == "$"
    }
}


// MARK: - Shared row and popover styles

/// A list row that is a real button. Whoever holds the row draws its fill, since the fill can
/// depend on other rows; the style adds the 24pt height, the hit area and the focus ring.
struct FlatRowStyle: ButtonStyle {
    let palette: Palette

    func makeBody(configuration: Configuration) -> some View {
        FlatRowBody(configuration: configuration, palette: palette)
    }
}

private struct FlatRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette

    @Environment(\.isFocused) private var isFocused

    var body: some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Metrics.rowHeight)
            .contentShape(Rectangle())
            .overlay {
                Rectangle()
                    .strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth)
                    .opacity(isFocused ? 1 : 0)
            }
    }
}

/// One choice in a popover list: a span, a boundary, a filter.
struct PopoverRowStyle: ButtonStyle {
    let palette: Palette
    var selected: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        PopoverRowBody(configuration: configuration, palette: palette, selected: selected)
    }
}

private struct PopoverRowBody: View {
    let configuration: ButtonStyleConfiguration
    let palette: Palette
    let selected: Bool

    @State private var hovering = false
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.Radius.control, style: .continuous)

        configuration.label
            .font(.silo(.body))
            .foregroundStyle(palette.ink)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Metrics.regularHeight)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(palette.focusRing, lineWidth: Metrics.focusRingWidth).opacity(isFocused ? 1 : 0))
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .animation(Motion.hover, value: hovering)
    }

    private var fill: Color {
        if selected || configuration.isPressed { return palette.activeFill }
        return hovering ? palette.hover : .clear
    }
}

extension View {
    /// The inside of a popover: 4pt around its rows, the elevated fill and the palette's scheme.
    func popoverSurface(_ palette: Palette) -> some View {
        padding(4)
            // Scaled up so the fill also covers the popover's arrow.
            .background(palette.elevated.scaleEffect(1.5))
            .environment(\.colorScheme, palette.scheme)
    }
}
