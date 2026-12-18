import AppKit
import SwiftUI

/// Technical Minimalism, dark: flat charcoal fields, fine rules, monospaced readouts, one blue accent.
enum Theme {
    static let ground = Color(red: 0.090, green: 0.094, blue: 0.102)       // #17181A
    static let field = Color(red: 0.129, green: 0.133, blue: 0.145)        // #212225
    static let fieldRaised = Color(red: 0.173, green: 0.180, blue: 0.196)  // #2C2E32
    static let rule = Color.white.opacity(0.08)
    static let text = Color(red: 0.925, green: 0.929, blue: 0.937)
    static let secondary = Color(red: 0.600, green: 0.616, blue: 0.651)    // readable on field
    static let accent = Color(red: 0.420, green: 0.596, blue: 0.890)       // muted blue
    static let warning = Color(red: 0.902, green: 0.655, blue: 0.341)
    static let critical = Color(red: 0.898, green: 0.392, blue: 0.369)

    static let nsGround = NSColor(srgbRed: 0.090, green: 0.094, blue: 0.102, alpha: 1)
    static let nsField = NSColor(srgbRed: 0.129, green: 0.133, blue: 0.145, alpha: 1)
    static let nsFieldRaised = NSColor(srgbRed: 0.173, green: 0.180, blue: 0.196, alpha: 1)
    static let nsRule = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    static let nsText = NSColor(srgbRed: 0.925, green: 0.929, blue: 0.937, alpha: 1)
    static let nsSecondary = NSColor(srgbRed: 0.600, green: 0.616, blue: 0.651, alpha: 1)
    static let nsAccent = NSColor(srgbRed: 0.420, green: 0.596, blue: 0.890, alpha: 1)
    static let nsWarning = NSColor(srgbRed: 0.902, green: 0.655, blue: 0.341, alpha: 1)
    static let nsCritical = NSColor(srgbRed: 0.898, green: 0.392, blue: 0.369, alpha: 1)

    static let radius: CGFloat = 8
    static let gutter: CGFloat = 12
    /// Between sections.
    static let gap: CGFloat = 8
    /// Between rows inside a section.
    static let rowGap: CGFloat = 10
    /// Every switch or value row, so rows line up across sections.
    static let rowHeight: CGFloat = 22

    /// Small uppercase technical label.
    static func label(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .tracking(0.8)
            .foregroundStyle(secondary)
    }
}

extension View {
    func field() -> some View {
        padding(Theme.gutter)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.radius))
    }
}
