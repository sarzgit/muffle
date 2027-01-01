import SwiftUI

struct EqualizerTerrainCanvas: View {
    let gains: [CGFloat]
    let palette: PanelPalette
    let activeBand: Int?
    let hotBand: Int?

    var limit: CGFloat = 6

    var body: some View {
        Canvas { context, size in
            let bandCount = gains.count
            guard bandCount >= 2, size.width > 40, size.height > 30 else { return }

            let samples = 42
            let depthSlices = 9
            guard let proj = BloodUIStateBridge.eqTerrainProject(
                gains: gains,
                width: size.width,
                height: size.height,
                limit: limit,
                samples: samples,
                depthSlices: depthSlices
            ) else { return }

            // 1. Vertical drop stems from each band down to labels
            var stemPath = Path()
            for i in 0..<bandCount {
                let node = proj.nodePoint(band: i)
                stemPath.move(to: CGPoint(x: node.x, y: node.y + 3.5))
                stemPath.addLine(to: CGPoint(x: node.x, y: size.height - 1))
            }
            context.stroke(stemPath, with: .color(palette.meshStem), lineWidth: 0.95)

            // 2. Longitudinal cross-ribs (front to back)
            var evenRibs = Path()
            var oddRibs = Path()
            for k in 0...samples {
                let p0 = proj.gridPoint(depth: 0, sample: k)
                let p1 = proj.gridPoint(depth: depthSlices - 1, sample: k)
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
                    let pt = proj.gridPoint(depth: d, sample: k)
                    if k == 0 { contour.move(to: pt) } else { contour.addLine(to: pt) }
                }
                let op = 0.22 + (1.0 - frac) * 0.44
                let lw = 0.65 + (1.0 - frac) * 0.35
                context.stroke(contour, with: .color(palette.meshLine.opacity(op)), lineWidth: lw)
            }

            // 4. Leading front spline
            var front = Path()
            for k in 0...samples {
                let pt = proj.gridPoint(depth: 0, sample: k)
                if k == 0 { front.move(to: pt) } else { front.addLine(to: pt) }
            }
            context.stroke(
                front,
                with: .color(palette.meshFront),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
            )

            // 5. Iconic dark-center hollow ring nodes
            for i in 0..<bandCount {
                let node = proj.nodePoint(band: i)
                let isActive = activeBand == i
                let isHot = hotBand == i
                let radius: CGFloat = isActive ? 3.9 : (isHot ? 3.4 : 3.0)
                let ringColor: Color = {
                    if isHot, let hot = palette.hotAccent { return hot }
                    return isActive ? palette.slab : palette.meshFront
                }()
                let rect = CGRect(x: node.x - radius, y: node.y - radius, width: radius * 2, height: radius * 2)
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
