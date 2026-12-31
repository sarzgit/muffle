import AppKit
import SwiftUI

struct EqualizerTerrainCanvas: View {
    let gains: [CGFloat]
    let palette: PanelPalette
    let activeBand: Int?
    let hotBand: Int?

    var limit: CGFloat = 6
    var useMetal: Bool = HeadphoneSCNView.supportsMetalRendering

    var body: some View {
        if useMetal {
            metalCanvas
        } else {
            EqualizerTerrainCGView(
                gains: gains,
                palette: palette,
                activeBand: activeBand,
                hotBand: hotBand,
                limit: limit
            )
        }
    }

    private var metalCanvas: some View {
        Canvas { context, size in
            let bandCount = gains.count
            guard bandCount >= 2, size.width > 40, size.height > 30 else { return }

            let rightMargin: CGFloat = 13
            let usableWidth = size.width - rightMargin
            let colWidth = usableWidth / CGFloat(bandCount)
            let bandXs: [CGFloat] = (0..<bandCount).map { colWidth * (CGFloat($0) + 0.5) }
            let startX = bandXs[0]
            let spanX = max(1, bandXs[bandCount - 1] - startX)

            // Vertical mapping: reserve top 20pt for receding 3D depth ribbon, bottom 4pt for stem landing
            let topFront: CGFloat = 23
            let bottomFront: CGFloat = size.height - 8
            let midY = (topFront + bottomFront) / 2
            let halfSpan = (bottomFront - topFront) / 2

            func gainToY(_ g: CGFloat) -> CGFloat {
                let clamped = max(-limit, min(limit, g))
                return midY - (clamped / limit) * halfSpan
            }

            func evalCurve(_ u: CGFloat) -> CGFloat {
                let maxIdx = CGFloat(bandCount - 1)
                if u <= 0 { return gainToY(gains[0]) }
                if u >= maxIdx { return gainToY(gains[bandCount - 1]) }
                let i = Int(floor(u))
                let t = u - CGFloat(i)
                let s = t * t * (3.0 - 2.0 * t)
                let g = gains[i] * (1.0 - s) + gains[i + 1] * s
                return gainToY(g)
            }

            let samples = 42
            let depthSlices = 9
            let maxDx: CGFloat = 14.5
            let maxDy: CGFloat = 18.0

            func project(u: CGFloat, frac: CGFloat) -> CGPoint {
                let bx = startX + (u / CGFloat(bandCount - 1)) * spanX
                let by = evalCurve(u)
                let px = bx + frac * (maxDx - (u / CGFloat(bandCount - 1)) * 2.5)
                let py = by - frac * maxDy - sin(frac * .pi) * 1.4
                return CGPoint(x: px, y: py)
            }

            // 1. Vertical drop stems from each band down to labels
            var stemPath = Path()
            for i in 0..<bandCount {
                let bx = bandXs[i]
                let by = gainToY(gains[i])
                stemPath.move(to: CGPoint(x: bx, y: by + 3.5))
                stemPath.addLine(to: CGPoint(x: bx, y: size.height - 1))
            }
            context.stroke(stemPath, with: .color(palette.meshStem), lineWidth: 0.95)

            // 2. Longitudinal cross-ribs (front to back)
            var evenRibs = Path()
            var oddRibs = Path()
            for k in 0...samples {
                let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
                let p0 = project(u: u, frac: 0)
                let p1 = project(u: u, frac: 1)
                if k.isMultiple(of: 2) {
                    evenRibs.move(to: p0)
                    evenRibs.addLine(to: p1)
                } else {
                    oddRibs.move(to: p0)
                    oddRibs.addLine(to: p1)
                }
            }
            context.stroke(evenRibs, with: .color(palette.meshLine.opacity(0.30)), lineWidth: 0.7)
            context.stroke(oddRibs, with: .color(palette.meshLine.opacity(0.15)), lineWidth: 0.55)

            // 3. Receding contour ribbons (back to front)
            for d in stride(from: depthSlices - 1, through: 1, by: -1) {
                let frac = CGFloat(d) / CGFloat(depthSlices - 1)
                var contour = Path()
                for k in 0...samples {
                    let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
                    let pt = project(u: u, frac: frac)
                    if k == 0 { contour.move(to: pt) } else { contour.addLine(to: pt) }
                }
                let op = 0.22 + (1.0 - frac) * 0.44
                let lw = 0.65 + (1.0 - frac) * 0.35
                context.stroke(contour, with: .color(palette.meshLine.opacity(op)), lineWidth: lw)
            }

            // 4. Leading front spline
            var front = Path()
            for k in 0...samples {
                let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
                let pt = project(u: u, frac: 0)
                if k == 0 { front.move(to: pt) } else { front.addLine(to: pt) }
            }
            context.stroke(
                front,
                with: .color(palette.meshFront),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
            )

            // 5. Iconic dark-center hollow ring nodes
            for i in 0..<bandCount {
                let bx = bandXs[i]
                let by = gainToY(gains[i])
                let isActive = activeBand == i
                let isHot = hotBand == i
                let radius: CGFloat = isActive ? 3.9 : (isHot ? 3.4 : 3.0)
                let ringColor: Color = {
                    if isHot, let hot = palette.hotAccent { return hot }
                    return isActive ? palette.slab : palette.meshFront
                }()
                let rect = CGRect(x: bx - radius, y: by - radius, width: radius * 2, height: radius * 2)
                if isActive {
                    let halo = rect.insetBy(dx: -3, dy: -3)
                    context.fill(Path(ellipseIn: halo), with: .color(ringColor.opacity(0.22)))
                }
                context.fill(Path(ellipseIn: rect), with: .color(palette.meshNodeFill))
                context.stroke(Path(ellipseIn: rect), with: .color(ringColor), lineWidth: isActive ? 2.0 : 1.65)
            }
        }
    }
}

/// Pure CoreGraphics fallback used only on virtualized hosts without a valid Metal
/// architecture (where SwiftUI Canvas aborts in Apple's MTLLoader).
private struct EqualizerTerrainCGView: NSViewRepresentable {
    let gains: [CGFloat]
    let palette: PanelPalette
    let activeBand: Int?
    let hotBand: Int?
    let limit: CGFloat

    func makeNSView(context: Context) -> EqualizerTerrainNSView {
        let view = EqualizerTerrainNSView(frame: .zero)
        view.update(gains: gains, palette: palette, activeBand: activeBand, hotBand: hotBand, limit: limit)
        return view
    }

    func updateNSView(_ nsView: EqualizerTerrainNSView, context: Context) {
        nsView.update(gains: gains, palette: palette, activeBand: activeBand, hotBand: hotBand, limit: limit)
    }
}

private final class EqualizerTerrainNSView: NSView {
    private var gains: [CGFloat] = []
    private var palette: PanelPalette = PanelTheme.crema.palette
    private var activeBand: Int?
    private var hotBand: Int?
    private var limit: CGFloat = 6

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    func update(gains: [CGFloat], palette: PanelPalette, activeBand: Int?, hotBand: Int?, limit: CGFloat) {
        self.gains = gains
        self.palette = palette
        self.activeBand = activeBand
        self.hotBand = hotBand
        self.limit = limit
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let size = bounds.size
        let bandCount = gains.count
        guard bandCount >= 2, size.width > 40, size.height > 30 else { return }

        let rightMargin: CGFloat = 13
        let usableWidth = size.width - rightMargin
        let colWidth = usableWidth / CGFloat(bandCount)
        let bandXs: [CGFloat] = (0..<bandCount).map { colWidth * (CGFloat($0) + 0.5) }
        let startX = bandXs[0]
        let spanX = max(1, bandXs[bandCount - 1] - startX)

        let topFront: CGFloat = 23
        let bottomFront: CGFloat = size.height - 8
        let midY = (topFront + bottomFront) / 2
        let halfSpan = (bottomFront - topFront) / 2

        func gainToY(_ g: CGFloat) -> CGFloat {
            let clamped = max(-limit, min(limit, g))
            return midY - (clamped / limit) * halfSpan
        }

        func evalCurve(_ u: CGFloat) -> CGFloat {
            let maxIdx = CGFloat(bandCount - 1)
            if u <= 0 { return gainToY(gains[0]) }
            if u >= maxIdx { return gainToY(gains[bandCount - 1]) }
            let i = Int(floor(u))
            let t = u - CGFloat(i)
            let s = t * t * (3.0 - 2.0 * t)
            let g = gains[i] * (1.0 - s) + gains[i + 1] * s
            return gainToY(g)
        }

        let samples = 42
        let depthSlices = 9
        let maxDx: CGFloat = 14.5
        let maxDy: CGFloat = 18.0

        func project(u: CGFloat, frac: CGFloat) -> CGPoint {
            let bx = startX + (u / CGFloat(bandCount - 1)) * spanX
            let by = evalCurve(u)
            let px = bx + frac * (maxDx - (u / CGFloat(bandCount - 1)) * 2.5)
            let py = by - frac * maxDy - sin(frac * .pi) * 1.4
            return CGPoint(x: px, y: py)
        }

        ctx.saveGState()
        defer { ctx.restoreGState() }

        // 1. Vertical drop stems
        ctx.setStrokeColor(NSColor(palette.meshStem).cgColor)
        ctx.setLineWidth(0.95)
        for i in 0..<bandCount {
            let bx = bandXs[i]
            let by = gainToY(gains[i])
            ctx.move(to: CGPoint(x: bx, y: by + 3.5))
            ctx.addLine(to: CGPoint(x: bx, y: size.height - 1))
        }
        ctx.strokePath()

        // 2. Longitudinal cross-ribs
        ctx.setStrokeColor(NSColor(palette.meshLine.opacity(0.30)).cgColor)
        ctx.setLineWidth(0.7)
        for k in stride(from: 0, through: samples, by: 2) {
            let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
            ctx.move(to: project(u: u, frac: 0))
            ctx.addLine(to: project(u: u, frac: 1))
        }
        ctx.strokePath()

        ctx.setStrokeColor(NSColor(palette.meshLine.opacity(0.15)).cgColor)
        ctx.setLineWidth(0.55)
        for k in stride(from: 1, through: samples, by: 2) {
            let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
            ctx.move(to: project(u: u, frac: 0))
            ctx.addLine(to: project(u: u, frac: 1))
        }
        ctx.strokePath()

        // 3. Receding contour ribbons
        for d in stride(from: depthSlices - 1, through: 1, by: -1) {
            let frac = CGFloat(d) / CGFloat(depthSlices - 1)
            let op = 0.22 + (1.0 - frac) * 0.44
            let lw = 0.65 + (1.0 - frac) * 0.35
            ctx.setStrokeColor(NSColor(palette.meshLine.opacity(op)).cgColor)
            ctx.setLineWidth(lw)
            for k in 0...samples {
                let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
                let pt = project(u: u, frac: frac)
                if k == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
            }
            ctx.strokePath()
        }

        // 4. Leading front spline
        ctx.setStrokeColor(NSColor(palette.meshFront).cgColor)
        ctx.setLineWidth(2.0)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        for k in 0...samples {
            let u = CGFloat(bandCount - 1) * CGFloat(k) / CGFloat(samples)
            let pt = project(u: u, frac: 0)
            if k == 0 { ctx.move(to: pt) } else { ctx.addLine(to: pt) }
        }
        ctx.strokePath()

        // 5. Ring nodes
        for i in 0..<bandCount {
            let bx = bandXs[i]
            let by = gainToY(gains[i])
            let isActive = activeBand == i
            let isHot = hotBand == i
            let radius: CGFloat = isActive ? 3.9 : (isHot ? 3.4 : 3.0)
            let ringColor: Color = {
                if isHot, let hot = palette.hotAccent { return hot }
                return isActive ? palette.slab : palette.meshFront
            }()
            let rect = CGRect(x: bx - radius, y: by - radius, width: radius * 2, height: radius * 2)
            if isActive {
                let halo = rect.insetBy(dx: -3, dy: -3)
                ctx.setFillColor(NSColor(ringColor.opacity(0.22)).cgColor)
                ctx.fillEllipse(in: halo)
            }
            ctx.setFillColor(NSColor(palette.meshNodeFill).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(NSColor(ringColor).cgColor)
            ctx.setLineWidth(isActive ? 2.0 : 1.65)
            ctx.strokeEllipse(in: rect)
        }
    }
}
