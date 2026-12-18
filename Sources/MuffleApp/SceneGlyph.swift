import SwiftUI

/// A single 24-point drawing grid keeps the panel, editor and HUD optically aligned.
enum SceneGlyph: String, CaseIterable, Codable, Identifiable {
    case coding, music, walking, focus, gaming, night
    var id: Self { self }
    var title: String { rawValue.capitalized }
}

struct SceneIcon: View {
    let glyph: SceneGlyph
    var size: CGFloat = 22

    var body: some View {
        Canvas { context, bounds in
            let scale = min(bounds.width, bounds.height) / 24
            context.scaleBy(x: scale, y: scale)
            var p = Path()
            func line(_ points: (CGFloat, CGFloat)...) {
                for (index, pair) in points.enumerated() {
                    let point = CGPoint(x: pair.0, y: pair.1)
                    if index == 0 { p.move(to: point) } else { p.addLine(to: point) }
                }
            }
            func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
                p.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            }

            switch glyph {
            case .coding:
                // Terminal with a prompt and a short insertion cursor.
                p.addRoundedRect(in: CGRect(x: 2, y: 4, width: 20, height: 16), cornerSize: CGSize(width: 3, height: 3))
                line((6, 9), (9.5, 12), (6, 15))
                line((12, 15), (17, 15))
                line((16, 7.5), (18, 7.5))
            case .music:
                // Vinyl record with two cut grooves and a spindle.
                circle(12, 12, 9.75)
                circle(12, 12, 3)
                for start in [104.0, 284.0] {
                    p.move(to: CGPoint(x: 12 + 6.6 * cos(start * .pi / 180), y: 12 + 6.6 * sin(start * .pi / 180)))
                    p.addArc(center: CGPoint(x: 12, y: 12), radius: 6.6, startAngle: .degrees(start),
                             endAngle: .degrees(start + 56), clockwise: false)
                }
            case .walking:
                // A trainer in motion, with a split tread and crossed laces.
                line((3, 15), (4.5, 8), (8, 10), (11, 6), (16, 12), (20, 13))
                p.addQuadCurve(to: CGPoint(x: 22, y: 16), control: CGPoint(x: 22, y: 13.5))
                line((22, 16), (22, 18), (3, 18), (3, 15), (10, 15), (13, 16), (22, 16))
                line((10, 11.5), (12.5, 9))
                line((13, 13), (15, 11))
                line((2, 5), (6, 5))
            case .focus:
                circle(12, 12, 5)
                for x in [3.0, 21.0] {
                    for y in [3.0, 21.0] {
                        line((x, y == 3 ? 7 : 17), (x, y), (x == 3 ? 7 : 17, y))
                    }
                }
            case .gaming:
                line((8, 6), (16, 6))
                p.addCurve(to: CGPoint(x: 22, y: 17), control1: CGPoint(x: 20, y: 6), control2: CGPoint(x: 21, y: 11))
                p.addQuadCurve(to: CGPoint(x: 18, y: 18), control: CGPoint(x: 22, y: 21))
                line((18, 18), (15, 15), (9, 15), (6, 18))
                p.addQuadCurve(to: CGPoint(x: 2, y: 17), control: CGPoint(x: 2, y: 21))
                p.addCurve(to: CGPoint(x: 8, y: 6), control1: CGPoint(x: 3, y: 11), control2: CGPoint(x: 4, y: 6))
                line((6, 11), (10, 11))
                line((8, 9), (8, 13))
                circle(15, 12, 0.45)
                circle(17.5, 10, 0.45)
            case .night:
                p.move(to: CGPoint(x: 10, y: 3))
                p.addCurve(to: CGPoint(x: 21, y: 15), control1: CGPoint(x: -5, y: 9), control2: CGPoint(x: 8, y: 30))
                p.addCurve(to: CGPoint(x: 10, y: 3), control1: CGPoint(x: 13, y: 16), control2: CGPoint(x: 8, y: 11))
                line((17, 3), (17, 9))
                line((14, 6), (20, 6))
            }
            context.stroke(p, with: .foreground, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
