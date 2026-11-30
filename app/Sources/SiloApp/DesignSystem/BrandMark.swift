import AppKit
import SwiftUI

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

/// The mark as a view. Without colors it takes the palette's ink for the rings and amber for
/// the innermost one.
struct SiloLogoMark: View {
    var size: CGFloat = 16
    var accent: Color?
    var ring: Color?

    @Environment(\.palette) private var palette

    var body: some View {
        let accent = accent ?? palette.amber
        let ring = ring ?? palette.ink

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
    /// For `NSStatusItem` or a `MenuBarExtra` title. A template image: the menu bar tints it.
    static func menuBarTemplateImage(side: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            strokeMark(in: context, rect: rect.insetBy(dx: 1, dy: 1), ring: NSColor.black, accent: NSColor.black)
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

    private static func strokeMark(in context: CGContext, rect: CGRect, ring: NSColor, accent: NSColor) {
        context.saveGState()
        context.setLineCap(.round)
        context.setLineWidth(SiloLogoGeometry.strokeWidth(in: rect))
        for arc in SiloLogoGeometry.arcs {
            context.addPath(SiloLogoGeometry.path(for: arc, in: rect))
            context.setStrokeColor((arc.isAccent ? accent : ring.withAlphaComponent(arc.opacity)).cgColor)
            context.strokePath()
        }
        context.restoreGState()
    }
}
