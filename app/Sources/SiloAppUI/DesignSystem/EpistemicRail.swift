import AppKit
import SiloAppCore
import SwiftUI

// What Silo knows of an item sets how it looks (`kinds-look-different`). Every rail, in SwiftUI
// or in an AppKit cell, takes its shapes from `EpistemicRailGeometry` and its color from
// `Palette.railSwatch`, so a report, an opinion or a gap is never drawn as a fact
// (`never-shown-as-a-fact`).

extension Palette {
    /// The color of the rail of one item. An alert turns a fact or a report crimson. An opinion
    /// is always indigo and a gap always amber: crimson on either would make it read as
    /// something Silo saw.
    func railSwatch(_ kind: EpistemicKind, alert: Bool = false) -> Swatch {
        switch kind {
        case .fact: swatch(alert ? .crimson : .factRail)
        case .report: swatch(alert ? .crimson : .reportRail)
        case .opinion: swatch(.opinionRail)
        case .gap: swatch(.amber)
        // A line the app cannot read says nothing, so its rail takes no color of a kind.
        case .unreadable: swatch(.ink3)
        }
    }
}

/// The geometry of a rail, shared by the SwiftUI rail and by AppKit cells that draw it: a solid
/// line for a fact, a dotted one for a report, a diamond on a faint stem for an opinion, and a
/// line broken in its middle for a gap, and two thin lines with nothing between them for a line
/// the app cannot read. Each differs by shape as well as by color. Every rail is
/// symmetric top to bottom, so it reads the same in a flipped view; y runs down from the top.
enum EpistemicRailGeometry {
    /// The column the rail sits in.
    static let width: CGFloat = 12
    static let lineWidth: CGFloat = 2
    static let dotSize: CGFloat = 2
    /// On a height that is a multiple of the pitch, like a 24pt row, the dots of one row go on
    /// into the next without a seam.
    static let dotPitch: CGFloat = 6

    /// The diamond of an opinion, corner to corner, and the stroke it is drawn with.
    static let diamondSize: CGFloat = 6
    static let diamondStroke: CGFloat = 1.25
    /// The line above and below the diamond, and the clear space it leaves around the diamond.
    static let stemWidth: CGFloat = 1
    static let stemGap: CGFloat = 2.5

    /// The stem's share of the rail's color: faint beside the diamond, and stronger under
    /// Increase Contrast so it still reads.
    static func stemOpacity(highContrast: Bool) -> Double { highContrast ? 0.7 : 0.35 }

    /// The clear break in the middle of a gap's rail. A short rail breaks for a third of its
    /// height, so each piece stays longer than a report's dot.
    static let gapBreak: CGFloat = 8

    /// What to draw for one rail: rectangles to fill in the rail's color, stems to fill at
    /// `stemOpacity` of it, and a diamond to stroke at `diamondStroke` with a miter join.
    struct Shapes: Equatable {
        var fills: [CGRect] = []
        var stems: [CGRect] = []
        var diamond: CGPath?
    }

    static func shapes(_ kind: EpistemicKind, height: CGFloat) -> Shapes {
        shapes(EpistemicVisualSpec.of(kind).railStyle, height: height)
    }

    static func shapes(_ style: RailStyle, height: CGFloat) -> Shapes {
        switch style {
        case .solid: Shapes(fills: [lineRect(height: height)])
        case .dotted: Shapes(fills: dotRects(height: height))
        case .amberGap: Shapes(fills: gapRects(height: height))
        case .diamond: Shapes(stems: stemRects(height: height), diamond: diamondPath(height: height))
        case .hollow: Shapes(fills: hollowRects(height: height))
        }
    }

    /// The rail of a line the app cannot read: two thin lines, full height, with the space
    /// between them empty, as its content is to the app.
    static func hollowRects(height: CGFloat) -> [CGRect] {
        let thin = lineWidth / 2
        let left = (width - lineWidth) / 2 - thin
        return [
            CGRect(x: left, y: 0, width: thin, height: max(0, height)),
            CGRect(x: left + thin + lineWidth, y: 0, width: thin, height: max(0, height)),
        ]
    }

    /// The solid rail of a fact, full height so that rows join.
    static func lineRect(height: CGFloat) -> CGRect {
        CGRect(x: (width - lineWidth) / 2, y: 0, width: lineWidth, height: max(0, height))
    }

    /// The rail of a gap: a line broken in its middle, as the record is. Its two pieces run to
    /// both ends, so it never reads as the solid line of a fact, whatever the colors.
    static func gapRects(height: CGFloat) -> [CGRect] {
        let x = (width - lineWidth) / 2
        let piece = (height - min(gapBreak, height / 3)) / 2
        guard piece > 0 else { return [] }
        return [
            CGRect(x: x, y: 0, width: lineWidth, height: piece),
            CGRect(x: x, y: height - piece, width: lineWidth, height: piece),
        ]
    }

    /// The square dots of a report, on whole points.
    static func dotRects(height: CGFloat) -> [CGRect] {
        let count = Int((height / dotPitch).rounded(.down))
        guard count > 0 else { return [] }
        let leftover = height - CGFloat(count) * dotPitch
        let top = ((leftover + dotPitch - dotSize) / 2).rounded()
        return (0..<count).map { index in
            CGRect(x: (width - dotSize) / 2, y: top + CGFloat(index) * dotPitch, width: dotSize, height: dotSize)
        }
    }

    /// The middle of the rail, where an opinion's one diamond sits. `nil` on a rail too short to
    /// hold it.
    static func diamondCenter(height: CGFloat) -> CGPoint? {
        guard height >= diamondSize + 2 * diamondStroke else { return nil }
        return CGPoint(x: width / 2, y: height / 2)
    }

    /// The outline of the diamond. `nil` on a rail too short to hold it.
    static func diamondPath(height: CGFloat) -> CGPath? {
        guard let center = diamondCenter(height: height) else { return nil }
        let half = diamondSize / 2
        let path = CGMutablePath()
        path.move(to: CGPoint(x: center.x, y: center.y - half))
        path.addLine(to: CGPoint(x: center.x + half, y: center.y))
        path.addLine(to: CGPoint(x: center.x, y: center.y + half))
        path.addLine(to: CGPoint(x: center.x - half, y: center.y))
        path.closeSubpath()
        return path
    }

    /// The lines above and below the diamond. They run to both ends of the rail, so the opinions
    /// of rows that follow each other hang on one line.
    static func stemRects(height: CGFloat) -> [CGRect] {
        guard let center = diamondCenter(height: height) else { return [] }
        let reach = diamondSize / 2 + stemGap
        let x = (width - stemWidth) / 2
        return [
            CGRect(x: x, y: 0, width: stemWidth, height: center.y - reach),
            CGRect(x: x, y: center.y + reach, width: stemWidth, height: height - center.y - reach),
        ].filter { $0.height > 0 }
    }

    /// Draws one rail into the current AppKit graphics context, for cells that are not SwiftUI.
    static func draw(_ style: RailStyle, color: NSColor, stemOpacity: Double, in bounds: NSRect) {
        let shapes = shapes(style, height: bounds.height)
        color.setFill()
        for rect in shapes.fills { NSBezierPath(rect: rect.offsetBy(dx: bounds.minX, dy: bounds.minY)).fill() }
        color.withAlphaComponent(color.alphaComponent * stemOpacity).setFill()
        for rect in shapes.stems { NSBezierPath(rect: rect.offsetBy(dx: bounds.minX, dy: bounds.minY)).fill() }
        if let diamond = shapes.diamond {
            let path = NSBezierPath(cgPath: diamond)
            path.transform(using: AffineTransform(translationByX: bounds.minX, byY: bounds.minY))
            path.lineWidth = diamondStroke
            path.lineJoinStyle = .miter
            color.setStroke()
            path.stroke()
        }
    }
}

/// The 12pt rail at the start of an item, drawn from `EpistemicRailGeometry`. It fills the
/// height it is given.
struct EpistemicRail: View {
    let kind: EpistemicKind
    var alert: Bool = false

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        let color = palette.railSwatch(kind, alert: alert).color
        let stemOpacity = EpistemicRailGeometry.stemOpacity(highContrast: palette.highContrast)
        Canvas { context, size in
            let shapes = EpistemicRailGeometry.shapes(spec.railStyle, height: size.height)
            for rect in shapes.fills { context.fill(Path(rect), with: .color(color)) }
            for rect in shapes.stems {
                context.fill(Path(rect), with: .color(color.opacity(stemOpacity)))
            }
            if let diamond = shapes.diamond {
                context.stroke(
                    Path(diamond), with: .color(color),
                    style: StrokeStyle(lineWidth: EpistemicRailGeometry.diamondStroke, lineJoin: .miter))
            }
        }
        .frame(width: EpistemicRailGeometry.width)
        .help(spec.accessibilityPrefix)
        .accessibilityHidden(true)
    }
}

/// The badge of a kind that is not a fact: `UNVERIFIED REPORT`, `OPINION` or `RECORD GAP`. A
/// fact has none, and this draws nothing for one.
struct EpistemicBadge: View {
    let kind: EpistemicKind

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        if let text = spec.badgeText {
            StatusBadge(text: text, tone: tone, mono: false)
                .accessibilityHidden(true)
        }
    }

    private var tone: StatusBadge.Tone {
        switch kind {
        case .fact, .report: .neutral
        case .opinion: .opinion
        case .gap: .attention
        case .unreadable: .neutral
        }
    }
}

/// An item with the look of its kind: the rail before it, its text in italics for a report, and
/// the kind's badge after it. VoiceOver reads the kind before the item.
struct EpistemicItem<Content: View>: View {
    let kind: EpistemicKind
    var alert: Bool = false
    /// What VoiceOver reads after the kind.
    let accessibilityText: String
    @ViewBuilder var content: Content

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        HStack(alignment: .center, spacing: 6) {
            EpistemicRail(kind: kind, alert: alert)
                .frame(maxHeight: .infinity)
            content
                .italic(spec.usesItalicText)
                .frame(maxWidth: .infinity, alignment: .leading)
            EpistemicBadge(kind: kind)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spec.accessibilityText(accessibilityText))
    }
}
