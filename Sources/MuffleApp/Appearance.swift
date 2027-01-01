import SwiftUI
#if canImport(XM6Control)
import XM6Control
#endif

package enum PanelTheme: String, CaseIterable, Identifiable, Sendable {
    case crema
    case cremaDark
    case bloodMoon

    package static let storageKey = "muffle.panelTheme"

    package var id: String { rawValue }

    package var title: String {
        switch self {
        case .crema: "Crema"
        case .cremaDark: "Crema Dark"
        case .bloodMoon: "Blood Moon"
        }
    }

    // Keep the secret out of the everyday switch and picker until it is active.
    package var appearanceChoices: [Self] {
        self == .bloodMoon ? Self.allCases : [.crema, .cremaDark]
    }

    func switched(optionDown: Bool) -> Self {
        BloodScenesBridge.planThemeSwitch(self, optionDown: optionDown)
    }

    var palette: PanelPalette {
        if let bloodPalette = BloodUIStateBridge.panelPalette(self) {
            return bloodPalette
        }
        return switch self {
        case .crema:
            PanelPalette(
                ground: Color(hex: 0x110D0B),
                shellBorder: Color(hex: 0x302821),
                domeInner: Color(hex: 0xF7EFE0),
                domeMid: Color(hex: 0xEADCC4),
                domeOuter: Color(hex: 0xDCC9AB),
                domeBorder: Color(hex: 0x2E261F),
                domeInk: Color(hex: 0x191410),
                domeMuted: Color(hex: 0x746655),
                domeTrack: Color(hex: 0xCAB99E),
                domeFill: Color(hex: 0x1B1510),
                domeControlFill: Color(hex: 0xFAF3E6, opacity: 0.75),
                domeControlBorder: Color(hex: 0xC7B69B),
                bay: Color(hex: 0x16120E),
                bayWell: Color(hex: 0x181310),
                bayBorder: Color(hex: 0x2C241D),
                bayRaised: Color(hex: 0x261F19),
                text: Color(hex: 0xF3EADB),
                quiet: Color(hex: 0x9B8E7E),
                slab: Color(hex: 0xEFE2CB),
                slabInk: Color(hex: 0x17120E),
                accent: Color(hex: 0xE3C699),
                meshLine: Color(hex: 0xD4B07C),
                meshFront: Color(hex: 0xF3E5CC),
                meshNodeFill: Color(hex: 0x130F0C),
                meshStem: Color(hex: 0x4A3E33),
                hotAccent: nil,
                isDarkDome: false
            )
        case .cremaDark:
            PanelPalette(
                ground: Color(hex: 0x0E0B09),
                shellBorder: Color(hex: 0x2B231C),
                domeInner: Color(hex: 0x352B21),
                domeMid: Color(hex: 0x1E1812),
                domeOuter: Color(hex: 0x130F0C),
                domeBorder: Color(hex: 0x2C241D),
                domeInk: Color(hex: 0xF5ECDC),
                domeMuted: Color(hex: 0x9E8F7C),
                domeTrack: Color(hex: 0x30271E),
                domeFill: Color(hex: 0xEFE2CB),
                domeControlFill: Color(hex: 0x120E0B, opacity: 0.76),
                domeControlBorder: Color(hex: 0x362C23),
                bay: Color(hex: 0x15110E),
                bayWell: Color(hex: 0x17120E),
                bayBorder: Color(hex: 0x2A221B),
                bayRaised: Color(hex: 0x251E17),
                text: Color(hex: 0xF3EADB),
                quiet: Color(hex: 0x9B8E7E),
                slab: Color(hex: 0xEFE2CB),
                slabInk: Color(hex: 0x16110D),
                accent: Color(hex: 0xE3C699),
                meshLine: Color(hex: 0xD4B07C),
                meshFront: Color(hex: 0xF3E5CC),
                meshNodeFill: Color(hex: 0x120E0B),
                meshStem: Color(hex: 0x4A3E33),
                hotAccent: nil,
                isDarkDome: true
            )
        case .bloodMoon:
            PanelPalette(
                ground: Color(hex: 0x0C070A),
                shellBorder: Color(hex: 0x481523),
                domeInner: Color(hex: 0xB00D2F),
                domeMid: Color(hex: 0x490919),
                domeOuter: Color(hex: 0x13070D),
                domeBorder: Color(hex: 0x591224),
                domeInk: Color(hex: 0xFFF2F2),
                domeMuted: Color(hex: 0xF0B8C1),
                domeTrack: Color(hex: 0x59202D),
                domeFill: Color(hex: 0xFF5265),
                domeControlFill: Color(hex: 0x210912, opacity: 0.85),
                domeControlBorder: Color(hex: 0x742335),
                bay: Color(hex: 0x190D12),
                bayWell: Color(hex: 0x150A10),
                bayBorder: Color(hex: 0x3F1A25),
                bayRaised: Color(hex: 0x46202B),
                text: Color(hex: 0xFFF0F1),
                quiet: Color(hex: 0xC9A3AC),
                slab: Color(hex: 0xFF5265),
                slabInk: Color(hex: 0x20050C),
                accent: Color(hex: 0xFF8994),
                meshLine: Color(hex: 0xFF3459),
                meshFront: Color(hex: 0xFFBBC0),
                meshNodeFill: Color(hex: 0x25040D),
                meshStem: Color(hex: 0x752236),
                hotAccent: Color(hex: 0xFF5E68),
                isDarkDome: true
            )
        }
    }
}

struct PanelPalette: Equatable, Sendable {
    let ground: Color
    let shellBorder: Color
    let domeInner: Color
    let domeMid: Color
    let domeOuter: Color
    let domeBorder: Color
    let domeInk: Color
    let domeMuted: Color
    let domeTrack: Color
    let domeFill: Color
    let domeControlFill: Color
    let domeControlBorder: Color
    let bay: Color
    let bayWell: Color
    let bayBorder: Color
    let bayRaised: Color
    let text: Color
    let quiet: Color
    let slab: Color
    let slabInk: Color
    let accent: Color
    let meshLine: Color
    let meshFront: Color
    let meshNodeFill: Color
    let meshStem: Color
    let hotAccent: Color?
    let isDarkDome: Bool
}

extension Color {
    init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}

private struct PanelThemeKey: EnvironmentKey {
    static let defaultValue: PanelTheme = .crema
}

extension EnvironmentValues {
    package var panelTheme: PanelTheme {
        get { self[PanelThemeKey.self] }
        set { self[PanelThemeKey.self] = newValue }
    }

    var palette: PanelPalette {
        panelTheme.palette
    }
}

enum Ink {
    static let ground = Color(hex: 0x110D0B)
    static let field = Color(hex: 0x16120E)
    static let raised = Color(hex: 0x261F19)
    static let text = Color(hex: 0xF3EADB)
    static let quiet = Color(hex: 0x9B8E7E)
    static let blue = Color(hex: 0xE3C699)
    static let amber = Color(hex: 0xF0A45C)
}

private struct GroupSurfaceModifier: ViewModifier {
    @Environment(\.panelTheme) private var theme
    let padding: CGFloat
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let p = theme.palette
        content
            .padding(padding)
            .background(p.bay, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(p.bayBorder, lineWidth: 1)
            }
    }
}

private struct KeyLabelModifier: ViewModifier {
    @Environment(\.panelTheme) private var theme
    func body(content: Content) -> some View {
        content
            .panelFont(.caption, weight: .semibold)
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(theme.palette.quiet)
    }
}

private struct ToolLabelModifier: ViewModifier {
    @Environment(\.panelTheme) private var theme
    func body(content: Content) -> some View {
        content
            .panelFont(.callout, weight: .medium)
            .foregroundStyle(theme.palette.accent)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
    }
}

extension View {
    func groupSurface(padding: CGFloat = 10, cornerRadius: CGFloat = 10) -> some View {
        modifier(GroupSurfaceModifier(padding: padding, cornerRadius: cornerRadius))
    }

    func keyLabel() -> some View {
        modifier(KeyLabelModifier())
    }

    func toolLabel() -> some View {
        modifier(ToolLabelModifier())
    }
}

struct PanelButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.panelTheme) private var theme
    @State private var hovering = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        let p = theme.palette
        let active = selected || configuration.isPressed
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(selected ? p.slabInk : (hovering ? p.text : p.quiet))
            .background(
                selected
                    ? p.slab
                    : (active || hovering ? p.bayRaised : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .opacity(enabled ? 1 : 0.62)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: selected)
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

struct ScenePillButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.panelTheme) private var theme
    @State private var hovering = false
    var selected = false

    func makeBody(configuration: Configuration) -> some View {
        let p = theme.palette
        let active = hovering || configuration.isPressed
        configuration.label
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 7)
            .foregroundStyle(selected ? p.slabInk : (active ? p.text : p.text.opacity(0.84)))
            .background(
                selected ? p.slab : (active ? p.bayRaised : p.bayWell),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay {
                if !selected {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(p.bayBorder, lineWidth: 1)
                }
            }
            .opacity(enabled ? 1 : 0.55)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: selected)
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

struct IconFooterButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.panelTheme) private var theme
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let p = theme.palette
        let active = hovering || configuration.isPressed
        configuration.label
            .frame(width: 30, height: 30)
            .foregroundStyle(active ? p.text : p.quiet)
            .background(active ? p.bayRaised : p.bay, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.bayBorder, lineWidth: 1)
            }
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: active)
    }
}

struct FooterButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.panelTheme) private var theme
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let p = theme.palette
        let active = hovering || configuration.isPressed
        configuration.label
            .panelFont(.caption, weight: .medium)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity, minHeight: 27)
            .padding(.horizontal, 8)
            .foregroundStyle(active ? p.text : p.quiet)
            .background(active ? p.bayRaised : p.bay, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(p.bayBorder, lineWidth: 1)
            }
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: active)
    }
}

struct SwitchRow: View {
    @Environment(\.panelTheme) private var theme
    let title: String
    let value: Bool
    let toggle: () -> Void
    var compact: Bool = false

    var body: some View {
        let p = theme.palette
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text(title)
                    .panelFont(compact ? .caption : .callout, weight: .medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .foregroundStyle(p.text.opacity(0.92))
                Spacer(minLength: 4)
                Capsule().fill(value ? p.accent : p.bayRaised)
                    .frame(width: compact ? 26 : 32, height: compact ? 15 : 19)
                    .overlay(alignment: value ? .trailing : .leading) {
                        Circle()
                            .fill(value ? p.slabInk : p.quiet)
                            .frame(width: compact ? 11 : 15, height: compact ? 11 : 15)
                            .padding(2)
                    }
                    .animation(.easeOut(duration: 0.14), value: value)
            }
            .frame(minHeight: compact ? 20 : 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

extension XM6Mode {
    package var title: String {
        switch self { case .off: "Off"; case .cancel: "ANC"; case .ambient: "Ambient" }
    }

    var symbol: String {
        switch self { case .off: "circle.slash"; case .cancel: "waveform"; case .ambient: "ear" }
    }

    var key: KeyEquivalent {
        switch self { case .off: "1"; case .cancel: "2"; case .ambient: "3" }
    }
}

package enum LabelText {
    package static func preset(_ code: UInt8) -> String {
        switch code {
        case 0: "Off"
        case 0x20: "Game"
        case 0x30: "Heavy"
        case 0x31: "Clear"
        case 0x32: "Hard"
        case 0x33: "Soft"
        case 0xA0: "Manual"
        case 0xA1: "Custom 1"
        case 0xA2: "Custom 2"
        default: "Unknown"
        }
    }

    static func codec(_ code: UInt8) -> String {
        switch code {
        case 1: "SBC"
        case 2: "AAC"
        case 16: "LDAC"
        case 32: "aptX"
        case 33: "aptX HD"
        case 48: "LC3"
        default: "Codec \(code)"
        }
    }

    static func frequency(_ hertz: Int) -> String {
        hertz.isMultiple(of: 1000) ? "\(hertz / 1000)k" : "\(hertz)"
    }
}

// SwiftUI on macOS can expose a larger content size without resizing its text styles.
// Keep the system font at the default size and grow from the user's preferred size.
extension DynamicTypeSize {
    package var panelScale: CGFloat {
        switch self {
        case .xLarge: 1.08
        case .xxLarge: 1.15
        case .xxxLarge: 1.22
        case .accessibility1: 1.30
        case .accessibility2: 1.38
        case .accessibility3: 1.48
        case .accessibility4: 1.60
        case .accessibility5: 1.75
        default: 1
        }
    }
}

/// Preserve the compact default layout while allowing labels to grow within the rails.
private struct ConsoleFont: ViewModifier {
    @Environment(\.dynamicTypeSize) private var textSize
    let size: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    func body(content: Content) -> some View {
        content.font(.system(size: size * min(1.2, textSize.panelScale), weight: weight, design: design))
    }
}

extension View {
    func consoleFont(_ size: CGFloat, weight: Font.Weight, design: Font.Design = .default) -> some View {
        modifier(ConsoleFont(size: size, weight: weight, design: design))
    }
}

private struct PanelFont: ViewModifier {
    @Environment(\.dynamicTypeSize) private var textSize
    let style: Font.TextStyle
    let weight: Font.Weight?
    let digits: Bool

    private var nativeStyle: NSFont.TextStyle {
        switch style {
        case .caption: .caption1
        case .callout: .callout
        case .headline: .headline
        case .title2: .title2
        case .title3: .title3
        default: .body
        }
    }

    func body(content: Content) -> some View {
        var font = Font.system(style)
        if textSize > .large {
            let size = NSFont.preferredFont(forTextStyle: nativeStyle).pointSize
            font = .system(size: (size * textSize.panelScale).rounded(),
                           weight: style == .headline ? .semibold : .regular)
        }
        if let weight { font = font.weight(weight) }
        return content.font(digits ? font.monospacedDigit() : font)
    }
}

extension View {
    func panelFont(_ style: Font.TextStyle, weight: Font.Weight? = nil, digits: Bool = false) -> some View {
        modifier(PanelFont(style: style, weight: weight, digits: digits))
    }
}
