import AppKit
import SwiftUI

/// Warm roasted espresso and crema palette matching the Crema / Crema Dark menu bar panel.
enum Theme {
    static let ground = Color(red: 0.067, green: 0.051, blue: 0.043)       // #110D0B
    static let groundDark = Color(red: 0.055, green: 0.043, blue: 0.035)   // #0E0B09
    static let field = Color(red: 0.086, green: 0.071, blue: 0.055)        // #16120E
    static let fieldRaised = Color(red: 0.149, green: 0.122, blue: 0.098)  // #261F19
    static let border = Color(red: 0.173, green: 0.141, blue: 0.114)       // #2C241D
    static let rule = Color(red: 0.173, green: 0.141, blue: 0.114)         // #2C241D
    static let text = Color(red: 0.953, green: 0.918, blue: 0.859)         // #F3EADB
    static let secondary = Color(red: 0.608, green: 0.557, blue: 0.494)    // #9B8E7E
    static let accent = Color(red: 0.890, green: 0.776, blue: 0.600)       // #E3C699
    static let warning = Color(red: 0.941, green: 0.643, blue: 0.361)      // #F0A45C
    static let critical = Color(red: 0.918, green: 0.400, blue: 0.329)     // #EA6654

    static let nsGround = NSColor(srgbRed: 0.067, green: 0.051, blue: 0.043, alpha: 1)
    static let nsField = NSColor(srgbRed: 0.086, green: 0.071, blue: 0.055, alpha: 1)
    static let nsFieldRaised = NSColor(srgbRed: 0.149, green: 0.122, blue: 0.098, alpha: 1)
    static let nsRule = NSColor(srgbRed: 0.173, green: 0.141, blue: 0.114, alpha: 1)
    static let nsText = NSColor(srgbRed: 0.953, green: 0.918, blue: 0.859, alpha: 1)
    static let nsSecondary = NSColor(srgbRed: 0.608, green: 0.557, blue: 0.494, alpha: 1)
    static let nsAccent = NSColor(srgbRed: 0.890, green: 0.776, blue: 0.600, alpha: 1)
    static let nsWarning = NSColor(srgbRed: 0.941, green: 0.643, blue: 0.361, alpha: 1)
    static let nsCritical = NSColor(srgbRed: 0.918, green: 0.400, blue: 0.329, alpha: 1)

    static let radius: CGFloat = 10
    static let gutter: CGFloat = 12
    /// Between sections.
    static let gap: CGFloat = 8
    /// Between rows inside a section.
    static let rowGap: CGFloat = 10
    /// Every switch or value row, so rows line up across sections.
    static let rowHeight: CGFloat = 22

    static func surfaceGround(for theme: PanelTheme) -> Color {
        theme == .cremaDark ? groundDark : ground
    }

    /// Small uppercase technical label.
    static func label(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .tracking(0.8)
            .foregroundStyle(secondary)
    }
}

extension View {
    func field() -> some View {
        padding(Theme.gutter)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.radius, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 1)
            }
    }
}
