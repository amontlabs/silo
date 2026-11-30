import AppKit
import SwiftUI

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
        case small = 12
        case body = 13
        case title = 15
        case display = 22
    }

    static let regularHeight: CGFloat = 28
    static let compactHeight: CGFloat = 22
    /// List rows. A dotted rail tiles without a seam on this height.
    static let rowHeight: CGFloat = 24

    static let capsTracking: CGFloat = 0.7

    static let hoverDuration: Double = 0.12
    static let selectDuration: Double = 0.18

    static let focusRingWidth: CGFloat = 1.5
    static let disabledOpacity: Double = 0.40

    static func controlHeight(compact: Bool) -> CGFloat {
        compact ? compactHeight : regularHeight
    }

    /// The text size of a control of that height.
    static func controlTextSize(compact: Bool) -> TextSize {
        compact ? .small : .body
    }
}

/// The two animations of the app. Neither bounces and nothing scales on press.
enum Motion {
    static var hover: Animation { .easeOut(duration: Metrics.hoverDuration) }
    static var select: Animation { .easeInOut(duration: Metrics.selectDuration) }
}

/// Runs an animation only when the person has not asked for reduced motion.
private struct SiloAnimation<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}

extension View {
    /// `animation(_:value:)` that stands still under Reduce Motion.
    func siloAnimation<Value: Equatable>(_ animation: Animation, value: Value) -> some View {
        modifier(SiloAnimation(animation: animation, value: value))
    }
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
