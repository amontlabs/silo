import AppKit
import SiloAppCore
import SwiftUI

// What Silo knows of an item sets how it looks (`kinds-look-different`). Every view takes the
// rail, the badge and the text cue of a kind from `EpistemicVisualSpec` through this file, so a
// report, an opinion or a gap is never drawn as a fact (`never-shown-as-a-fact`).

extension Palette {
    /// The color of the rail of one item. An alert turns a fact or a report crimson. An opinion
    /// is always indigo and a gap always amber: crimson on either would make it read as
    /// something Silo saw.
    func railSwatch(_ kind: EpistemicKind, alert: Bool = false) -> Swatch {
        switch kind {
        case .fact: swatch(alert ? .crimson : .factRail)
        case .report: swatch(alert ? .crimson : .reportRail)
        case .opinion: swatch(.opinion)
        case .gap: swatch(.amber)
        }
    }

    func railColor(_ kind: EpistemicKind, alert: Bool = false) -> Color {
        railSwatch(kind, alert: alert).color
    }

    func nsRailColor(_ kind: EpistemicKind, alert: Bool = false) -> NSColor {
        railSwatch(kind, alert: alert).nsColor
    }
}

/// The geometry of a rail, shared by the SwiftUI view and by AppKit cells that draw it. Every
/// rail is symmetric top to bottom, so it reads the same in a flipped view.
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
    /// The line above and below the diamond, and the clear space it leaves around it.
    static let stemWidth: CGFloat = 1.5
    static let stemGap: CGFloat = 2.5

    /// The clear break in the middle of a gap's rail.
    static let gapBreak: CGFloat = 8

    /// The solid rail of a fact, full height so that rows join.
    static func lineRect(height: CGFloat) -> CGRect {
        CGRect(x: (width - lineWidth) / 2, y: 0, width: lineWidth, height: height)
    }

    /// The rail of a gap: a line broken in its middle, as the record is. Its two pieces run to
    /// both ends, so it never reads as the solid line of a fact, whatever the colors.
    static func gapRects(height: CGFloat) -> [CGRect] {
        let piece = (height - gapBreak) / 2
        guard piece > 0 else { return [] }
        let x = (width - lineWidth) / 2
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
            CGRect(x: (width - lineWidth) / 2, y: top + CGFloat(index) * dotPitch, width: lineWidth, height: dotSize)
        }
    }

    /// The middle of the rail, where an opinion's one diamond sits. `nil` on a rail too short to
    /// hold it.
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
}

/// The 12pt rail at the start of an item, drawn from the kind's `RailStyle`: a solid line for a
/// fact, a dotted line for a report, an indigo diamond on its stem for an opinion, and an amber
/// line broken in its middle for a gap. Each differs by shape as well as by color. It fills the
/// height it is given.
struct EpistemicRail: View {
    let kind: EpistemicKind
    var alert: Bool = false

    @Environment(\.palette) private var palette

    var body: some View {
        let spec = EpistemicVisualSpec.of(kind)
        let color = palette.railColor(kind, alert: alert)
        let stem = palette.opinionRail

        Canvas { context, size in
            switch spec.railStyle {
            case .solid:
                context.fill(Path(EpistemicRailGeometry.lineRect(height: size.height)), with: .color(color))
            case .amberGap:
                for rect in EpistemicRailGeometry.gapRects(height: size.height) {
                    context.fill(Path(rect), with: .color(color))
                }
            case .dotted:
                for rect in EpistemicRailGeometry.dotRects(height: size.height) {
                    context.fill(Path(rect), with: .color(color))
                }
            case .diamond:
                for rect in EpistemicRailGeometry.stemRects(height: size.height) {
                    context.fill(Path(rect), with: .color(stem))
                }
                context.stroke(
                    Path(EpistemicRailGeometry.diamondPath(height: size.height)),
                    with: .color(color),
                    style: StrokeStyle(lineWidth: EpistemicRailGeometry.diamondStroke, lineJoin: .miter)
                )
            }
        }
        .frame(width: EpistemicRailGeometry.width)
        .frame(maxHeight: .infinity)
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
