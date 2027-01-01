import SwiftUI

/// The panel mounts this view only while Blood Moon is visible.
struct BloodMoonDrips: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    @State private var full = false

    static func animates(reduced: Bool, full: Bool) -> Bool {
        !reduced && !full
    }

    var body: some View {
        if !Self.animates(reduced: reduceMotion, full: full) {
            DripFrame(elapsed: reduceMotion ? 0.7 : DripFrame.fullTime)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { clock in
                let elapsed = clock.date.timeIntervalSince(start)
                DripFrame(elapsed: elapsed)
                    .onChange(of: elapsed >= DripFrame.fullTime, initial: true) { _, finished in
                        if finished { full = true }
                    }
            }
        }
    }
}

/// A falling bead follows the empty gutters instead of crossing the controls.
private struct BloodRunoff {
    static let impact: CGFloat = 1.43
    static let cycle: CGFloat = 1.68
    static let release: CGFloat = 1.05
    static let reach: CGFloat = 59

    let x: CGFloat
    let size: CGSize

    private static let turnEnd: CGFloat = 0.78
    private static let descent: CGFloat = 0.56
    private var corner: CGFloat {
        ConsoleLayout.dome + ConsoleLayout.topGap + ConsoleLayout.railHeight + ConsoleLayout.railGap / 2
    }

    func position(at time: CGFloat) -> CGPoint {
        let y = ConsoleLayout.dome + Self.reach
        let left = x < size.width / 2
        let margin = ConsoleLayout.inset / 2
        let side = left ? margin : size.width - margin
        if time < 0.4 {
            let t = max(0, time) / 0.4
            return CGPoint(x: x, y: y + (corner - y) * t * t)
        }
        if time < Self.turnEnd {
            let t = (time - 0.4) / (Self.turnEnd - 0.4)
            return CGPoint(x: x + (side - x) * t * t * (3 - 2 * t), y: corner)
        }
        let t = min(1, (time - Self.turnEnd) / Self.descent)
        let bottom = corner + (size.height + 6 - corner) * t * t
        // Follow the rounded corners into the bottom pool.
        let inset = 1.5 * max(0, bottom - size.height + 8)
        return CGPoint(x: side + (left ? inset : -inset), y: bottom)
    }

    func drawBottomPool(in context: GraphicsContext, sinceRelease: CGFloat) {
        // Invert the last part of the fall so the pool begins at contact, even with Ambient open.
        let distance = size.height - corner
        guard distance > 2 else { return }
        let landing = Self.turnEnd + Self.descent * sqrt((distance - 2) / (distance + 6))
        let age = sinceRelease - landing
        guard age > 0 else { return }

        // Each impact adds to this side's pool. Later drops send a ripple across the full pool.
        let time = age.truncatingRemainder(dividingBy: Self.cycle)
        let spread = 1 - pow(max(0, 1 - time / 0.95), 2)
        let fill = min(1, (floor(age / Self.cycle) + spread) / 3)
        let reach = (size.width / 2 + 17) * fill
        let wave = sin(.pi * min(1, time / 0.65))
        let depth = min(1, age / 0.16) * (3.5 + 2.6 * fill + wave)
        var surface = context
        let left = x < size.width / 2
        surface.translateBy(x: left ? 0 : size.width, y: size.height)
        surface.scaleBy(x: left ? 1 : -1, y: -1)

        var pool = Path()
        pool.move(to: CGPoint(x: 5, y: 0))
        pool.addCurve(to: CGPoint(x: 14 + reach * 0.28, y: depth * 0.85),
                      control1: CGPoint(x: 9, y: depth * 1.25),
                      control2: CGPoint(x: 15 + reach * 0.13, y: depth))
        pool.addCurve(to: CGPoint(x: 17 + reach, y: 0),
                      control1: CGPoint(x: 14 + reach * 0.56, y: depth * 0.54),
                      control2: CGPoint(x: 14 + reach * 0.78, y: depth * 0.96))
        pool.closeSubpath()
        surface.fill(pool, with: .linearGradient(
            Gradient(colors: [Color(hex: 0x85041E), Color(hex: 0xF51A38), Color(hex: 0xFF6772)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: depth)))
        surface.clip(to: pool)
        let glint = CGRect(x: 13 + 0.3 * reach * spread, y: depth * (0.73 - 0.24 * spread),
                           width: 6 + 17 * wave, height: 1.1)
        surface.fill(Path(ellipseIn: glint), with: .color(.white.opacity(0.28 + 0.42 * wave)))
    }

}

struct DripFrame: View {
    nonisolated static let fullTime: CGFloat = 60
    nonisolated private static let riseTime: CGFloat = 9
    let elapsed: CGFloat

    // Use the same rail edges as the controls. The crossbar is the empty row
    // immediately below the EQ, even when the Ambient drawer expands.
    nonisolated private func drawChannels(in context: GraphicsContext, size: CGSize,
                                          leftGap: CGFloat, rightGap: CGFloat,
                                          levelOverride: CGFloat? = nil) -> CGFloat {
        guard elapsed > Self.riseTime else { return size.height }
        let progress = min(1, (elapsed - Self.riseTime) / (Self.fullTime - Self.riseTime))
        let top = ConsoleLayout.dome
        let inset = ConsoleLayout.inset
        let gap = ConsoleLayout.railGap
        let railBottom = top + ConsoleLayout.topGap + ConsoleLayout.railHeight
        let level = levelOverride ?? (size.height - (size.height - top) * progress)
        var channels = Path()
        var highlights = Path()

        func column(_ x: CGFloat, width: CGFloat, bottom: CGFloat) {
            guard level < bottom else { return }
            let depth = bottom - level
            let lip = min(2.5, depth * 0.6)
            channels.move(to: CGPoint(x: x, y: bottom))
            channels.addLine(to: CGPoint(x: x, y: level))
            channels.addQuadCurve(to: CGPoint(x: x + width, y: level),
                                  control: CGPoint(x: x + width / 2, y: level + lip))
            channels.addLine(to: CGPoint(x: x + width, y: bottom))
            channels.closeSubpath()
            if depth > 3 {
                highlights.addEllipse(in: CGRect(x: x + 1, y: level + 1.4, width: width - 2, height: 1))
            }
            if depth > 12 {
                highlights.addEllipse(in: CGRect(x: x + 1, y: level + 5, width: 0.7, height: min(24, depth - 8)))
            }
        }

        column(0, width: inset, bottom: size.height)
        column(size.width - inset, width: inset, bottom: size.height)
        column(leftGap - gap / 2, width: gap, bottom: railBottom)
        column(rightGap - gap / 2, width: gap, bottom: railBottom)
        if level < railBottom + gap {
            let y = max(level, railBottom)
            channels.addRect(CGRect(x: inset, y: y, width: size.width - 2 * inset, height: railBottom + gap - y))
        }
        context.fill(channels, with: .linearGradient(
            Gradient(colors: [Color(hex: 0xE71B38), Color(hex: 0xAC0722), Color(hex: 0x6B0217)]),
            startPoint: CGPoint(x: 0, y: level), endPoint: CGPoint(x: 0, y: size.height)))
        context.fill(highlights, with: .color(.white.opacity(0.52)))
        return level
    }

    var body: some View {
        Canvas { context, size in
            let mid = size.width / 2 + 18
            guard elapsed > 0 else { return }
            let bloodFrame = BloodUIStateBridge.bloodMoonFrame(elapsed: elapsed, width: size.width, height: size.height)
            if let bloodFrame, bloodFrame.visible == 0 { return }
            let settled: Bool = bloodFrame.map { $0.settled != 0 } ?? (elapsed >= Self.fullTime)
            let stagger = BloodRunoff.cycle / 2
            func smooth(_ value: CGFloat) -> CGFloat {
                let t = min(1, max(0, value))
                return t * t * (3 - 2 * t)
            }
            // Grow the first hanging drops from an initially dry top edge.
            context.scaleBy(x: 1, y: bloodFrame.map { CGFloat($0.scale_y) } ?? smooth(elapsed / 0.56))
            func phase(_ delay: CGFloat) -> CGFloat {
                settled ? 0 : max(0, elapsed - delay).truncatingRemainder(dividingBy: 2 * stagger)
            }
            let left = bloodFrame.map { CGFloat($0.left_phase) } ?? phase(0)
            let right = bloodFrame.map { CGFloat($0.right_phase) } ?? phase(stagger)
            func depth(_ time: CGFloat) -> CGFloat {
                // A slow swell, then a quicker release as the falling drop pulls away.
                5 + 3.5 * min(1, time / 1.05) * max(0, min(1, (1.35 - time) / 0.30))
            }
            let a = bloodFrame.map { CGFloat($0.left_depth) } ?? depth(left)
            let b = bloodFrame.map { CGFloat($0.right_depth) } ?? depth(right)
            var pool = Path()
            var glints = Path()
            let red = Color(hex: 0xE51835)

            func drip(at offset: CGFloat, length: CGFloat, radius: CGFloat, time: CGFloat? = nil,
                      end: CGFloat, level: CGFloat) {
                let x = mid + offset
                let growth = min(1, (time ?? 0) / 1.05)
                let fall = min(1, max(0, ((time ?? 0) - 1.05) / 0.39))
                let stretch = growth * growth * max(0, 1 - fall * 3)
                let tip = level + length + 14 * stretch
                let neck = radius * (0.68 - 0.45 * stretch)
                let bulb = radius * (1 - 0.53 * stretch)
                // Each neck forms part of the same liquid edge, with no seam at its base.
                pool.addCurve(to: CGPoint(x: x - bulb, y: tip),
                              control1: CGPoint(x: x - neck, y: pool.currentPoint?.y ?? level),
                              control2: CGPoint(x: x - neck * 0.55, y: level + length * 0.55))
                pool.addArc(center: CGPoint(x: x, y: tip), radius: bulb,
                            startAngle: .degrees(180), endAngle: .zero, clockwise: true)
                pool.addCurve(to: CGPoint(x: mid + end, y: level),
                              control1: CGPoint(x: x + neck * 0.55, y: level + length * 0.55),
                              control2: CGPoint(x: x + neck, y: level))
                glints.addEllipse(in: CGRect(x: x - 0.58 * bulb, y: tip - 1.3 * bulb,
                                             width: 0.32 * bulb, height: 0.94 * bulb))
                guard let time, time > 0, fall < 1 else { return }
                let origin = depth(min(time, 1.05)) + length + 14 * growth * growth
                let y = origin + (ConsoleLayout.dome - origin) * fall * fall
                let bead = radius * (1 + 0.32 * growth) * min(1, time / 0.32)
                let drop = Path(ellipseIn: CGRect(x: x - bead, y: y - bead * 1.16,
                                                  width: 2 * bead, height: 2.32 * bead))
                context.fill(drop, with: .radialGradient(
                    Gradient(colors: [Color(hex: 0xFF5264), red, Color(hex: 0x920820)]),
                    center: CGPoint(x: x - bead * 0.35, y: y - bead * 0.42),
                    startRadius: 0, endRadius: bead * 1.6))
                glints.addEllipse(in: CGRect(x: x - bead * 0.54, y: y - bead * 0.76,
                                             width: bead * 0.34, height: bead * 0.7))
            }

            pool.move(to: CGPoint(x: mid - 139, y: 0))
            pool.addCurve(to: CGPoint(x: mid - 105, y: 4),
                          control1: CGPoint(x: mid - 118, y: 0), control2: CGPoint(x: mid - 118, y: 4))
            drip(at: -94, length: 5, radius: 2.4, end: -88, level: a)
            drip(at: -80, length: 19, radius: 3.8, time: left, end: -65, level: a)
            pool.addCurve(to: CGPoint(x: mid + 58, y: b),
                          control1: CGPoint(x: mid - 38, y: -0.5), control2: CGPoint(x: mid + 28, y: 1))
            drip(at: 73, length: 8, radius: 2.8, end: 79, level: b)
            drip(at: 86, length: 13, radius: 3.1, time: right, end: 94, level: b)
            drip(at: 101, length: 4, radius: 2, end: 111, level: 3)
            pool.addQuadCurve(to: CGPoint(x: mid + 130, y: 0), control: CGPoint(x: mid + 120, y: 0))
            pool.closeSubpath()
            context.fill(pool, with: .linearGradient(
                Gradient(colors: [Color(hex: 0x79051A), Color(hex: 0xFF3850), red]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: 11)))
            glints.addEllipse(in: CGRect(x: mid - 72, y: a - 2, width: 9, height: 0.7))
            glints.addEllipse(in: CGRect(x: mid + 57, y: b - 2, width: 8, height: 0.7))
            context.fill(glints, with: .color(.white.opacity(0.6)))

            // Drops hit the ledge just before the end of their fall. Let the pool
            // fill from that impact before sending a rivulet down each rail gap.
            let age = min(elapsed, Self.fullTime) - BloodRunoff.impact
            guard bloodFrame.map({ $0.has_ledge != 0 }) ?? (age > 0) else { return }
            let margin = ConsoleLayout.inset + ConsoleLayout.railGap / 2
            let leftGap = margin + ConsoleLayout.noiseWidth
            let rightGap = size.width - margin - ConsoleLayout.sceneWidth
            let level = drawChannels(
                in: context,
                size: size,
                leftGap: leftGap,
                rightGap: rightGap,
                levelOverride: bloodFrame.map { CGFloat($0.channel_level) }
            )
            let edge = ConsoleLayout.dome
            let leftTime = phase(BloodRunoff.impact)
            let rightTime = phase(BloodRunoff.impact + stagger)
            let leftDepth = depth(leftTime), rightDepth = depth(rightTime)
            // Spread from the first impact. The far side rises only after its own drop lands.
            let hit = mid - 80
            let fill = 1 - pow(max(0, 1 - age / 0.55), 2)
            let farFill = smooth((age - stagger) / 0.45)
            let start = hit + (leftGap - 53 - hit) * fill
            let end = hit + (mid + 86 - hit) * smooth(age / stagger)
                + (rightGap + 64 - mid - 86) * farFill
            let near = hit + (leftGap + 21 - hit) * fill
            let far = end + (rightGap - 13 - end) * farFill
            var ledge = Path()
            ledge.move(to: CGPoint(x: start, y: edge))
            ledge.addQuadCurve(to: CGPoint(x: near, y: edge - leftDepth * 0.78 * fill),
                               control: CGPoint(x: (start + near) / 2, y: edge - leftDepth * fill))
            ledge.addCurve(to: CGPoint(x: far, y: edge - rightDepth * 0.82 * farFill),
                           control1: CGPoint(x: near + (far - near) * 0.36, y: edge - fill),
                           control2: CGPoint(x: near + (far - near) * 0.64, y: edge))
            ledge.addQuadCurve(to: CGPoint(x: end, y: edge),
                               control: CGPoint(x: (far + end) / 2, y: edge - rightDepth * farFill))
            ledge.addQuadCurve(to: CGPoint(x: start, y: edge),
                               control: CGPoint(x: (start + end) / 2, y: edge + 7 * fill))
            ledge.closeSubpath()
            context.fill(ledge, with: .linearGradient(
                Gradient(colors: [Color(hex: 0x920820), Color(hex: 0xFF465D), red, Color(hex: 0x94071E)]),
                startPoint: CGPoint(x: 0, y: edge - 7), endPoint: CGPoint(x: 0, y: edge + 4)))

            func spill(x: CGFloat, impactX: CGFloat, time: CGFloat, age: CGFloat) {
                guard age > 0 else { return }
                let route = BloodRunoff(x: x, size: size)
                let sinceRelease = age - BloodRunoff.release
                route.drawBottomPool(in: context, sinceRelease: sinceRelease)
                guard level > edge else { return }
                // Spread the impact along the ledge towards the spill.
                if time > 0 && time < 0.36 {
                    let wave = smooth(time / 0.36)
                    let center = impactX + (x - impactX) * wave
                    let ripple = CGRect(x: center - 15 * wave, y: edge - 2, width: 30 * wave, height: 2)
                    var surface = context
                    surface.clip(to: ledge)
                    surface.fill(Path(ellipseIn: ripple), with: .color(.white.opacity(0.65 * (1 - wave))))
                }
                guard age > 0.38 else { return }
                var aboveSurface = context
                if level < size.height {
                    aboveSurface.clip(to: Path(CGRect(x: 0, y: 0, width: size.width, height: level)))
                }
                var stream = aboveSurface
                stream.translateBy(x: x, y: edge)
                let amount = smooth((age - 0.38) / 0.42)
                stream.scaleBy(x: sqrt(amount), y: amount)
                stream.translateBy(x: -x, y: -edge)
                let feed = min(1, time / BloodRunoff.release)
                let fall = min(1, max(0, (time - BloodRunoff.release) / 0.55))
                let reach = 16 + (BloodRunoff.reach - 16) * feed * feed
                let tip = edge + reach - (BloodRunoff.reach - 16) * min(1, fall * 2.8)
                let width = ConsoleLayout.railGap / 2 - 0.5
                let neck = width * (0.8 - 0.52 * feed * feed + 0.5 * min(1, fall * 3))
                var run = Path()
                run.move(to: CGPoint(x: x - 21, y: edge))
                run.addCurve(to: CGPoint(x: x - neck, y: edge + 10),
                             control1: CGPoint(x: x - 9, y: edge + 2),
                             control2: CGPoint(x: x - neck, y: edge + 2))
                run.addLine(to: CGPoint(x: x - neck, y: tip - 4))
                run.addQuadCurve(to: CGPoint(x: x - width, y: tip),
                                 control: CGPoint(x: x - width, y: tip - 1))
                run.addArc(center: CGPoint(x: x, y: tip), radius: width,
                           startAngle: .degrees(180), endAngle: .zero, clockwise: true)
                run.addQuadCurve(to: CGPoint(x: x + neck, y: tip - 4),
                                 control: CGPoint(x: x + width, y: tip - 1))
                run.addLine(to: CGPoint(x: x + neck, y: edge + 10))
                run.addCurve(to: CGPoint(x: x + 21, y: edge),
                             control1: CGPoint(x: x + neck, y: edge + 2),
                             control2: CGPoint(x: x + 11, y: edge + 3))
                run.closeSubpath()
                stream.fill(run, with: .linearGradient(
                    Gradient(colors: [Color(hex: 0xA10925), Color(hex: 0xFF4059), red, Color(hex: 0x9A0017)]),
                    startPoint: CGPoint(x: x - width, y: edge), endPoint: CGPoint(x: x + width, y: edge)))
                stream.fill(Path(ellipseIn: CGRect(x: x - 8, y: edge - depth(time) * 0.46, width: 15, height: 1)),
                            with: .color(.white.opacity(0.56)))

                // The previous bead can still be falling when the next drop starts forming.
                guard age >= BloodRunoff.release, level > edge + BloodRunoff.reach - 12 else { return }
                let flight = sinceRelease.truncatingRemainder(dividingBy: BloodRunoff.cycle)
                let point = route.position(at: flight)
                guard point.y < min(size.height + 5, level + 28) else { return }
                var trail = Path()
                trail.move(to: point)
                for step in 1...5 {
                    trail.addLine(to: route.position(at: flight - CGFloat(step) * 0.01))
                }
                aboveSurface.stroke(trail, with: .color(red.opacity(0.6)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                let bead = CGRect(x: point.x - width, y: point.y - width, width: width * 2, height: width * 2)
                aboveSurface.fill(Path(ellipseIn: bead), with: .color(red))
                aboveSurface.fill(Path(ellipseIn: CGRect(x: point.x - 1.3, y: point.y - 1.6, width: 1, height: 1.7)),
                             with: .color(.white.opacity(0.8)))
            }
            spill(x: leftGap, impactX: hit, time: leftTime, age: age)
            spill(x: rightGap, impactX: mid + 86, time: rightTime, age: age - stagger)
        }
        .clipped()
    }
}
