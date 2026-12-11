// Draws the disk image window background: a light backdrop and an arrow from Muffle to Applications.
// Run by scripts/make-dmg-background.sh. Window: 600 x 380 points; icons centred at (160, 180) and
// (440, 180), as set in scripts/dmg-settings.py.
import AppKit
import SwiftUI

let accent = Color(red: 0.30, green: 0.47, blue: 0.80)

struct Background: View {
    var body: some View {
        ZStack {
            Color(red: 0.937, green: 0.941, blue: 0.949)
            // Arrow between the two icons.
            Path { path in
                path.move(to: CGPoint(x: 250, y: 180))
                path.addLine(to: CGPoint(x: 342, y: 180))
            }
            .stroke(accent, style: StrokeStyle(lineWidth: 6, lineCap: .round))
            Path { path in
                path.move(to: CGPoint(x: 330, y: 164))
                path.addLine(to: CGPoint(x: 352, y: 180))
                path.addLine(to: CGPoint(x: 330, y: 196))
            }
            .stroke(accent, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            Text("Drag Muffle to Applications")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color(red: 0.42, green: 0.43, blue: 0.46))
                .position(x: 300, y: 318)
        }
        .frame(width: 600, height: 380)
    }
}

let folder = CommandLine.arguments[1]
MainActor.assumeIsolated {
    for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
        let renderer = ImageRenderer(content: Background())
        renderer.scale = CGFloat(scale)
        guard let image = renderer.cgImage else { fatalError("render failed") }
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(width: 600, height: 380)  // 72 dpi at 1x, 144 dpi at 2x
        try! rep.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }
}
