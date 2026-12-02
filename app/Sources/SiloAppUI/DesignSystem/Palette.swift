import AppKit
import SwiftUI

/// One sRGB color value. `Palette` builds its SwiftUI `Color` and its AppKit `NSColor` from the
/// same swatch, so SwiftUI views and AppKit tables can never drift apart.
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

/// Every color of the app, for one color scheme. Text tokens reach 4.5:1 on the surfaces named
/// beside them; the `…Text` variants exist because the plain accent is too light on its own
/// wash. Lines, rails and marks reach 3.5:1 where they carry meaning.
///
/// With `highContrast` (the system's Increase Contrast setting) lines, rails and fills are
/// stronger, `ink2` reaches 7:1 on every surface, and `ink3` takes the plain `ink2` value.
struct Palette: Equatable, Sendable {
    let scheme: ColorScheme
    var highContrast: Bool = false
    var isDark: Bool { scheme == .dark }

    enum Token: CaseIterable, Sendable {
        case canvas, plane, elevated
        case hover, activeFill, inactiveActiveFill, thumb, thumbEdge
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
        case .hover: wash(dark: highContrast ? 0.10 : 0.06, light: highContrast ? 0.09 : 0.05)
        case .activeFill: wash(dark: highContrast ? 0.18 : 0.10, light: highContrast ? 0.15 : 0.08)
        // Selection in a window that is not key.
        case .inactiveActiveFill: wash(dark: highContrast ? 0.12 : 0.07, light: highContrast ? 0.11 : 0.06)
        // The moving part of a sliding control.
        case .thumb: isDark ? .white.opacity(0.14) : Swatch(hex: 0xFFFFFF)

        // The edge of that part, stronger than `lineStrong` so the choice shows on its track.
        case .thumbEdge: isDark ? .white.opacity(0.30) : .black.opacity(0.30)

        // Lines
        case .line: wash(highContrast ? 0.24 : 0.10)
        case .lineStrong: wash(highContrast ? 0.36 : 0.16)
        case .focusRing: isDark ? Swatch(hex: 0xF3F5F8, alpha: 0.45) : Swatch(hex: 0x111318, alpha: 0.55)

        // Ink. `ink3` holds 4.5:1 on canvas, plane and elevated; on a fill or a wash use `ink2`.
        // Under high contrast `ink2` holds 7:1 on all three and `ink3` takes the plain `ink2`.
        case .ink: pick(0xF3F5F8, 0x111318)
        case .ink2: highContrast ? pick(0xB4BBC8, 0x3F4654) : pick(0x9AA2B1, 0x525A69)
        case .ink3: highContrast ? pick(0x9AA2B1, 0x525A69) : pick(0x7D8595, 0x656D7F)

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
        // canvas, on plane and on the wash over either. `opinionRail` is the indigo diamond rail
        // beside an opinion and holds 3.5:1; under Increase Contrast it is the solid `opinion`.
        // `onOpinion` is for text on a solid `opinion` fill.
        case .opinion: pick(0x8B7CF6, 0x6D28D9)
        case .opinionText: pick(0xB4A9FA, 0x5B21B6)
        case .opinionWash: isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.14) : Swatch(hex: 0x6D28D9, alpha: 0.08)
        case .opinionRail:
            highContrast
                ? pick(0x8B7CF6, 0x6D28D9)
                : isDark ? Swatch(hex: 0x8B7CF6, alpha: 0.80) : Swatch(hex: 0x6D28D9, alpha: 0.72)
        case .onOpinion: pick(0x0E1014, 0xFFFFFF)

        // Syntax. Each holds 4.5:1 on canvas and on both diff washes. None is indigo: indigo is for
        // an opinion and nothing else.
        case .synKw: pick(0xF9A8D4, 0x9D174D)
        case .synStr: pick(0x86EFAC, 0x15603A)
        case .synCmt: pick(0x8B95A7, 0x596273)
        case .synType: pick(0x67E8F9, 0x155E75)
        case .synFn: pick(0x93C5FD, 0x1A46C4)
        case .synNum: pick(0xFDBA74, 0x9A3412)

        // Rails: a fact is a solid edge, a report is dotted. Both hold 3.5:1.
        case .factRail:
            isDark
                ? Swatch(hex: 0xF3F5F8, alpha: highContrast ? 0.66 : 0.44)
                : Swatch(hex: 0x111318, alpha: highContrast ? 0.76 : 0.54)
        case .reportRail: highContrast ? pick(0x9AA2B1, 0x525A69) : pick(0x7D8595, 0x6B7385)
        }
    }

    func color(_ token: Token) -> Color { swatch(token).color }
    func nsColor(_ token: Token) -> NSColor { swatch(token).nsColor }

    private func pick(_ dark: UInt32, _ light: UInt32) -> Swatch {
        Swatch(hex: isDark ? dark : light)
    }

    /// White over a dark surface, black over a light one, at the given opacity.
    private func wash(_ alpha: Double) -> Swatch {
        wash(dark: alpha, light: alpha)
    }

    private func wash(dark: Double, light: Double) -> Swatch {
        isDark ? .white.opacity(dark) : .black.opacity(light)
    }

    // Liquid Glass tints. They only tone the glass toward the app's surfaces, so they stay
    // neutral: amber and indigo carry meaning and never tint a surface.

    /// A sheet or a jump panel.
    var glassPanelTint: Color {
        (isDark ? Swatch(hex: 0x13161B, alpha: 0.42) : Swatch(hex: 0xFFFFFF, alpha: 0.56)).color
    }

    /// A toast.
    var glassToastTint: Color {
        (isDark ? Swatch(hex: 0x13161B, alpha: 0.48) : Swatch(hex: 0xFFFFFF, alpha: 0.62)).color
    }

    /// A control that sits on glass.
    var glassControlTint: Color {
        (isDark ? Swatch(hex: 0x191D24, alpha: 0.32) : Swatch(hex: 0xFFFFFF, alpha: 0.45)).color
    }

    // SwiftUI colors
    var canvas: Color { color(.canvas) }
    var plane: Color { color(.plane) }
    var elevated: Color { color(.elevated) }
    var hover: Color { color(.hover) }
    var activeFill: Color { color(.activeFill) }
    var inactiveActiveFill: Color { color(.inactiveActiveFill) }
    var thumb: Color { color(.thumb) }
    var thumbEdge: Color { color(.thumbEdge) }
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
    var factRail: Color { color(.factRail) }
    var reportRail: Color { color(.reportRail) }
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
    var nsThumb: NSColor { nsColor(.thumb) }
    var nsThumbEdge: NSColor { nsColor(.thumbEdge) }
    var nsLine: NSColor { nsColor(.line) }
    var nsLineStrong: NSColor { nsColor(.lineStrong) }
    var nsFocusRing: NSColor { nsColor(.focusRing) }
    var nsInk: NSColor { nsColor(.ink) }
    var nsInk2: NSColor { nsColor(.ink2) }
    var nsInk3: NSColor { nsColor(.ink3) }
    var nsAmber: NSColor { nsColor(.amber) }
    var nsAmberText: NSColor { nsColor(.amberText) }
    var nsAmberWash: NSColor { nsColor(.amberWash) }
    var nsOnAmber: NSColor { nsColor(.onAmber) }
    var nsCrimson: NSColor { nsColor(.crimson) }
    var nsCrimsonText: NSColor { nsColor(.crimsonText) }
    var nsCrimsonWash: NSColor { nsColor(.crimsonWash) }
    var nsCrimsonStrongWash: NSColor { nsColor(.crimsonStrongWash) }
    var nsOnCrimson: NSColor { nsColor(.onCrimson) }
    var nsEmerald: NSColor { nsColor(.emerald) }
    var nsEmeraldText: NSColor { nsColor(.emeraldText) }
    var nsEmeraldWash: NSColor { nsColor(.emeraldWash) }
    var nsEmeraldStrongWash: NSColor { nsColor(.emeraldStrongWash) }
    var nsOpinion: NSColor { nsColor(.opinion) }
    var nsOpinionText: NSColor { nsColor(.opinionText) }
    var nsOpinionWash: NSColor { nsColor(.opinionWash) }
    var nsOpinionRail: NSColor { nsColor(.opinionRail) }
    var nsOnOpinion: NSColor { nsColor(.onOpinion) }
    var nsFactRail: NSColor { nsColor(.factRail) }
    var nsReportRail: NSColor { nsColor(.reportRail) }
    var nsSynKw: NSColor { nsColor(.synKw) }
    var nsSynStr: NSColor { nsColor(.synStr) }
    var nsSynCmt: NSColor { nsColor(.synCmt) }
    var nsSynType: NSColor { nsColor(.synType) }
    var nsSynFn: NSColor { nsColor(.synFn) }
    var nsSynNum: NSColor { nsColor(.synNum) }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self = Swatch(hex: hex, alpha: alpha).color
    }
}

extension EnvironmentValues {
    /// The palette of the current color scheme and contrast. It is read from `colorScheme`, so a
    /// view that sets the scheme with `.environment(\.colorScheme, …)` gets the matching palette
    /// below it, and from `colorSchemeContrast`, so Increase Contrast strengthens it.
    var palette: Palette {
        Palette(scheme: colorScheme, highContrast: colorSchemeContrast == .increased)
    }
}
