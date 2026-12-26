import AppKit
import MuffleLink
import MuffleWire
import QuartzCore

// MARK: - Shared AppKit Primitives

@MainActor
class FlippedView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

@MainActor
class FieldCardView: FlippedView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layer?.backgroundColor = Theme.nsField.cgColor
        layer?.cornerRadius = Theme.radius
        layer?.masksToBounds = false
    }
}

@MainActor
enum NativeUI {
    private static var symbolCache: [String: NSImage] = [:]

    static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular) -> NSImage? {
        let key = "\(name)|\(pointSize)|\(weight.rawValue)"
        if let cached = symbolCache[key] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        image.isTemplate = true
        if symbolCache.count < 64 { symbolCache[key] = image }
        return image
    }

    static func makeLabel(
        _ text: String = "",
        font: NSFont,
        color: NSColor = Theme.nsText,
        alignment: NSTextAlignment = .left,
        wraps: Bool = false,
        maxLines: Int = 1
    ) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.alignment = alignment
        label.maximumNumberOfLines = maxLines
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.wantsLayer = true
        label.layerContentsRedrawPolicy = .onSetNeedsDisplay
        return label
    }

    static func makeSectionHeader(_ text: String) -> NSTextField {
        let label = makeLabel(
            "",
            font: .monospacedSystemFont(ofSize: 10, weight: .medium),
            color: Theme.nsSecondary
        )
        setTrackedHeader(label, text: text)
        return label
    }

    static func setTrackedHeader(_ label: NSTextField, text: String) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: Theme.nsSecondary,
            .kern: 0.8,
        ]
        label.attributedStringValue = NSAttributedString(string: text.uppercased(), attributes: attrs)
    }

    static func makeChip(_ text: String, color: NSColor = Theme.nsSecondary) -> NSView {
        let container = FlippedView(frame: .zero)
        container.layer?.backgroundColor = Theme.nsFieldRaised.cgColor
        container.layer?.cornerRadius = 3
        let label = makeLabel(text, font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: color)
        label.sizeToFit()
        let w = ceil(label.frame.width) + 10
        let h = ceil(label.frame.height) + 4
        label.frame = NSRect(x: 5, y: 2, width: ceil(label.frame.width), height: ceil(label.frame.height))
        container.addSubview(label)
        container.frame = NSRect(x: 0, y: 0, width: w, height: h)
        return container
    }

    static func makeBorderlessButton(
        title: String,
        font: NSFont,
        color: NSColor,
        symbol: String? = nil,
        symbolSize: CGFloat = 11,
        target: AnyObject?,
        action: Selector?
    ) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.isBordered = false
        button.bezelStyle = .inline
        button.font = font
        button.contentTintColor = color
        button.imagePosition = symbol == nil ? .noImage : .imageLeading
        if let symbol {
            button.image = Self.symbol(symbol, pointSize: symbolSize, weight: .medium)
        }
        setButtonTitle(button, title: title, font: font, color: color)
        button.wantsLayer = true
        button.layerContentsRedrawPolicy = .onSetNeedsDisplay
        return button
    }

    static func setButtonTitle(_ button: NSButton, title: String, font: NSFont, color: NSColor) {
        let style = NSMutableParagraphStyle()
        style.alignment = button.alignment
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        button.attributedTitle = NSAttributedString(string: title, attributes: attrs)
        button.contentTintColor = color
    }

    static func measureText(_ label: NSTextField, maxWidth: CGFloat) -> CGSize {
        guard let cell = label.cell else { return .zero }
        let s = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxWidth, height: 1000))
        return CGSize(width: min(ceil(s.width), maxWidth), height: ceil(s.height))
    }

    static func setFrameIfChanged(_ view: NSView, _ rect: NSRect) {
        if view.frame != rect { view.frame = rect }
    }

    static func setTextIfChanged(_ label: NSTextField, _ text: String) -> Bool {
        if label.stringValue == text { return false }
        label.stringValue = text
        return true
    }

    static func batterySymbol(_ battery: Battery) -> String {
        if battery.charging { return "battery.100percent.bolt" }
        switch battery.percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    static func batteryColor(_ battery: Battery) -> NSColor {
        if battery.charging { return Theme.nsText }
        if battery.percent <= 15 { return Theme.nsCritical }
        if battery.percent <= 30 { return Theme.nsWarning }
        return Theme.nsSecondary
    }
}

/// Clickable lightweight native view for custom-styled buttons (Scene tiles, mode segments, Quick Listen, Manage).
@MainActor
class ActionBoxView: FlippedView {
    var onClick: (() -> Void)?
    var isEnabled: Bool = true {
        didSet {
            guard oldValue != isEnabled else { return }
            setAccessibilityEnabled(isEnabled)
            let nextAlpha: CGFloat = isEnabled ? 1.0 : 0.55
            if alphaValue != nextAlpha { alphaValue = nextAlpha }
        }
    }
    var isSelectedState: Bool = false {
        didSet { if oldValue != isSelectedState { setAccessibilitySelected(isSelectedState) } }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        focusRingType = .exterior
    }

    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              event.keyCode == 49 || event.keyCode == 36 else {
            super.keyDown(with: event)
            return
        }
        if !event.isARepeat { onClick?() }
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point) {
            onClick?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
        onClick?()
        return true
    }
}

@MainActor
final class NativeTextButton: ActionBoxView {
    enum IconSide { case leading, trailing }

    private let iconView = NSImageView()
    private let label: NSTextField
    private var currentTitle: String
    private var currentSymbol: String?
    private var currentFont: NSFont
    private var currentColor: NSColor
    private var iconSide: IconSide
    private var symbolSize: CGFloat
    private var cachedSize: CGSize = .zero
    private var measuredLabelSize: CGSize = .zero
    var contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) {
        didSet { applyContent(force: true) }
    }

    init(
        title: String = "",
        font: NSFont,
        color: NSColor,
        symbol: String? = nil,
        symbolSize: CGFloat = 11,
        iconSide: IconSide = .leading
    ) {
        self.currentTitle = title
        self.currentSymbol = symbol
        self.currentFont = font
        self.currentColor = color
        self.iconSide = iconSide
        self.symbolSize = symbolSize
        self.label = NativeUI.makeLabel(title, font: font, color: color)
        super.init(frame: .zero)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        addSubview(iconView)
        addSubview(label)
        applyContent(force: true)
    }

    func update(
        title: String,
        font: NSFont? = nil,
        color: NSColor? = nil,
        symbol: String? = nil,
        iconSide: IconSide? = nil
    ) {
        let nextFont = font ?? currentFont
        let nextColor = color ?? currentColor
        let nextSide = iconSide ?? self.iconSide
        let changed = title != currentTitle
            || symbol != currentSymbol
            || nextFont != currentFont
            || nextColor != currentColor
            || nextSide != self.iconSide
        guard changed else { return }
        currentTitle = title
        currentSymbol = symbol
        currentFont = nextFont
        currentColor = nextColor
        self.iconSide = nextSide
        applyContent(force: false)
    }

    private func applyContent(force: Bool) {
        if force || label.stringValue != currentTitle { label.stringValue = currentTitle }
        if force || label.font != currentFont { label.font = currentFont }
        if force || label.textColor != currentColor { label.textColor = currentColor }
        label.sizeToFit()
        measuredLabelSize = label.frame.size
        let lw = ceil(measuredLabelSize.width)
        let lh = ceil(label.frame.height)

        let iconW: CGFloat
        let gap: CGFloat
        if let sym = currentSymbol {
            iconView.isHidden = false
            iconView.image = NativeUI.symbol(sym, pointSize: symbolSize, weight: .medium)
            iconView.contentTintColor = currentColor
            iconW = ceil(symbolSize + 2)
            gap = lw > 0 ? 4 : 0
        } else {
            iconView.isHidden = true
            iconW = 0
            gap = 0
        }

        let totalW = contentInsets.left + lw + iconW + gap + contentInsets.right
        let totalH = max(lh, iconW) + contentInsets.top + contentInsets.bottom
        cachedSize = CGSize(width: totalW, height: totalH)
        setAccessibilityLabel(currentTitle)
        layoutInternal(width: totalW, height: totalH, lw: lw, lh: lh, iconW: iconW, gap: gap)
    }

    var idealSize: CGSize { cachedSize }

    override func layout() {
        super.layout()
        // A hidden button may have been laid out at zero width while connecting.
        let lw = ceil(measuredLabelSize.width)
        let lh = ceil(measuredLabelSize.height)
        let iconW: CGFloat = iconView.isHidden ? 0 : ceil(symbolSize + 2)
        let gap: CGFloat = (!iconView.isHidden && lw > 0) ? 4 : 0
        layoutInternal(width: bounds.width, height: bounds.height, lw: lw, lh: lh, iconW: iconW, gap: gap)
    }

    private func layoutInternal(width: CGFloat, height: CGFloat, lw: CGFloat, lh: CGFloat, iconW: CGFloat, gap: CGFloat) {
        let clampedLW = max(0, min(lw, width - contentInsets.left - contentInsets.right - iconW - gap))
        if iconView.isHidden {
            NativeUI.setFrameIfChanged(label, NSRect(x: contentInsets.left, y: (height - lh) / 2, width: clampedLW, height: lh))
        } else if iconSide == .leading {
            NativeUI.setFrameIfChanged(iconView, NSRect(x: contentInsets.left, y: (height - iconW) / 2, width: iconW, height: iconW))
            NativeUI.setFrameIfChanged(label, NSRect(x: contentInsets.left + iconW + gap, y: (height - lh) / 2, width: clampedLW, height: lh))
        } else {
            NativeUI.setFrameIfChanged(label, NSRect(x: contentInsets.left, y: (height - lh) / 2, width: clampedLW, height: lh))
            NativeUI.setFrameIfChanged(iconView, NSRect(x: contentInsets.left + clampedLW + gap, y: (height - iconW) / 2, width: iconW, height: iconW))
        }
    }
}

@MainActor
final class NativeCheckboxView: ActionBoxView {
    var onToggle: ((Bool) -> Void)?
    private let boxLayer = CALayer()
    private let checkLayer = CAShapeLayer()
    private let label: NSTextField
    private var checked = false
    private(set) var idealSize: CGSize = .zero

    init(title: String) {
        self.label = NativeUI.makeLabel(title, font: .systemFont(ofSize: 11), color: Theme.nsSecondary)
        super.init(frame: .zero)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(title)

        boxLayer.cornerRadius = 3.5
        boxLayer.borderWidth = 1
        layer?.addSublayer(boxLayer)

        let path = CGMutablePath()
        path.move(to: CGPoint(x: 3.0, y: 7.0))
        path.addLine(to: CGPoint(x: 5.5, y: 9.8))
        path.addLine(to: CGPoint(x: 10.5, y: 3.8))
        checkLayer.path = path
        checkLayer.fillColor = nil
        checkLayer.strokeColor = NSColor.white.cgColor
        checkLayer.lineWidth = 1.6
        checkLayer.lineCap = .round
        checkLayer.lineJoin = .round
        boxLayer.addSublayer(checkLayer)

        label.setAccessibilityElement(false)
        label.sizeToFit()
        addSubview(label)

        let lw = ceil(label.frame.width)
        let lh = ceil(label.frame.height)
        let h = max(14, lh)
        idealSize = CGSize(width: 14 + 6 + lw, height: h)
        boxLayer.frame = CGRect(x: 0, y: (h - 13) / 2, width: 13, height: 13)
        checkLayer.frame = CGRect(x: 0, y: 0, width: 13, height: 13)
        label.frame = NSRect(x: 20, y: (h - lh) / 2, width: lw, height: lh)

        onClick = { [weak self] in
            guard let self else { return }
            self.onToggle?(!self.checked)
        }
        updateVisuals()
    }

    func setChecked(_ value: Bool) {
        guard checked != value else { return }
        checked = value
        updateVisuals()
    }

    private func updateVisuals() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if checked {
            boxLayer.backgroundColor = Theme.nsAccent.cgColor
            boxLayer.borderColor = Theme.nsAccent.cgColor
            checkLayer.isHidden = false
        } else {
            boxLayer.backgroundColor = NSColor(srgbRed: 0.22, green: 0.23, blue: 0.25, alpha: 0.7).cgColor
            boxLayer.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            checkLayer.isHidden = true
        }
        CATransaction.commit()
        setAccessibilityValue(checked ? 1 : 0)
    }
}

@MainActor
final class NativeToggleSwitch: ActionBoxView {
    static let switchSize = CGSize(width: 26, height: 15)
    var onToggle: ((Bool) -> Void)?
    private let trackLayer = CALayer()
    private let knobLayer = CALayer()
    private var isOnState = false

    init(accessibilityLabel: String) {
        super.init(frame: NSRect(origin: .zero, size: Self.switchSize))
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(accessibilityLabel)

        trackLayer.frame = CGRect(origin: .zero, size: Self.switchSize)
        trackLayer.cornerRadius = Self.switchSize.height / 2
        layer?.addSublayer(trackLayer)

        knobLayer.cornerRadius = 6.5
        knobLayer.backgroundColor = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.94, alpha: 1).cgColor
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.25
        knobLayer.shadowRadius = 1.5
        knobLayer.shadowOffset = CGSize(width: 0, height: -0.5)
        layer?.addSublayer(knobLayer)

        onClick = { [weak self] in
            guard let self else { return }
            self.onToggle?(!self.isOnState)
        }
        applyState(animated: false)
    }

    func setOn(_ value: Bool, animated: Bool = false) {
        guard isOnState != value else { return }
        isOnState = value
        applyState(animated: animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func applyState(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated { CATransaction.setAnimationDuration(0.14) }
        trackLayer.backgroundColor = isOnState
            ? Theme.nsAccent.cgColor
            : NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 1).cgColor
        let knobX: CGFloat = isOnState ? (Self.switchSize.width - 14) : 1
        knobLayer.frame = CGRect(x: knobX, y: 1, width: 13, height: 13)
        CATransaction.commit()
        setAccessibilityValue(isOnState ? 1 : 0)
    }
}

@MainActor
final class NativeAmbientSlider: FlippedView {
    var onDragChange: ((Double) -> Void)?
    var onDragEnd: ((Int) -> Void)?
    var onStepChange: ((Int) -> Void)?

    var isEnabled: Bool = true {
        didSet {
            setAccessibilityEnabled(isEnabled)
            let next: CGFloat = isEnabled ? 1.0 : 0.5
            if alphaValue != next { alphaValue = next }
        }
    }

    private let minVal: Double = 1
    private let maxVal: Double = 20
    private var value: Double = 10
    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private let thumbLayer = CALayer()
    private var dragging = false

    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Ambient level")
        setAccessibilityValue("\(Int(value))")

        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        trackLayer.cornerRadius = 2
        layer?.addSublayer(trackLayer)

        fillLayer.backgroundColor = Theme.nsAccent.cgColor
        fillLayer.cornerRadius = 2
        layer?.addSublayer(fillLayer)

        thumbLayer.backgroundColor = NSColor.white.cgColor
        thumbLayer.cornerRadius = 8
        thumbLayer.shadowColor = NSColor.black.cgColor
        thumbLayer.shadowOpacity = 0.28
        thumbLayer.shadowRadius = 2
        thumbLayer.shadowOffset = CGSize(width: 0, height: -1)
        layer?.addSublayer(thumbLayer)
    }

    func cancelDrag(restoring level: Double) {
        dragging = false
        setValue(level)
    }

    func setValue(_ newValue: Double) {
        let clamped = min(max(newValue, minVal), maxVal)
        guard abs(clamped - value) > 0.001 else { return }
        value = clamped
        setAccessibilityValue("\(Int(value.rounded()))")
        updateLayers()
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    private func updateLayers() {
        guard bounds.width > 16 else { return }
        let thumbD: CGFloat = 16
        let usableW = bounds.width - thumbD
        let frac = CGFloat((value - minVal) / (maxVal - minVal))
        let thumbX = frac * usableW
        let trackY = (bounds.height - 4) / 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trackLayer.frame = CGRect(x: 0, y: trackY, width: bounds.width, height: 4)
        fillLayer.frame = CGRect(x: 0, y: trackY, width: thumbX + thumbD / 2, height: 4)
        thumbLayer.frame = CGRect(x: thumbX, y: (bounds.height - thumbD) / 2, width: thumbD, height: thumbD)
        CATransaction.commit()
    }

    private func valueForPoint(_ pt: NSPoint) -> Double {
        let thumbD: CGFloat = 16
        let usableW = max(1, bounds.width - thumbD)
        let frac = min(max((pt.x - thumbD / 2) / usableW, 0), 1)
        return minVal + Double(frac) * (maxVal - minVal)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return }
        dragging = true
        let v = valueForPoint(convert(event.locationInWindow, from: nil))
        value = v
        setAccessibilityValue("\(Int(value.rounded()))")
        updateLayers()
        onDragChange?(v)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, dragging else { return }
        let v = valueForPoint(convert(event.locationInWindow, from: nil))
        value = v
        setAccessibilityValue("\(Int(value.rounded()))")
        updateLayers()
        onDragChange?(v)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, dragging else { return }
        dragging = false
        let rounded = min(max(Int(value.rounded()), 1), 20)
        value = Double(rounded)
        setAccessibilityValue("\(rounded)")
        updateLayers()
        onDragEnd?(rounded)
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { super.keyDown(with: event); return }
        switch Int(event.keyCode) {
        case 123, 125: nudge(-1)
        case 124, 126: nudge(1)
        default: super.keyDown(with: event)
        }
    }

    private func nudge(_ delta: Int) {
        let rounded = min(max(Int(value.rounded()) + delta, 1), 20)
        value = Double(rounded)
        setAccessibilityValue("\(rounded)")
        updateLayers()
        onStepChange?(rounded)
    }

    override func accessibilityPerformIncrement() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
        nudge(1)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { return false }
        nudge(-1)
        return true
    }
}

// MARK: - Native Equalizer Graph (10-band & 6-band, GPU CALayer, drag + keyboard + VoiceOver)

@MainActor
final class NativeEqualizerGraphView: FlippedView {
    private let graphHeight: CGFloat = 92
    private let labelGap: CGFloat = 6
    private let labelHeight: CGFloat = 12
    var totalHeight: CGFloat { graphHeight + labelGap + labelHeight }

    var onCommit: (([Int]) -> Void)?
    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.5
            if !isEnabled { dropPendingEdit() }
        }
    }

    private var bands: [Int] = []
    private var preset: UInt8 = 0
    private var presetSelections: Int = 0
    private var labels: [String] = []
    private var range: Int = 6
    private var controlRevision: Int = 0

    private var draft: [Int] = []
    private var active: Int?
    private var focusedBand = 0
    private var commitTask: Task<Void, Never>?
    private var isFocused = false

    private let focusLayer = CALayer()
    private let zeroLineLayer = CALayer()
    private var barLayers: [CALayer] = []
    private var capLayers: [CALayer] = []
    private var labelFields: [NSTextField] = []
    private var bandAXElements: [EqualizerBandAXView] = []

    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusLayer.borderColor = Theme.nsAccent.withAlphaComponent(0.6).cgColor
        focusLayer.borderWidth = 1
        focusLayer.cornerRadius = 4
        focusLayer.isHidden = true
        layer?.addSublayer(focusLayer)

        zeroLineLayer.backgroundColor = Theme.nsRule.cgColor
        layer?.addSublayer(zeroLineLayer)

        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Equalizer")
    }

    func update(
        bands: [Int],
        preset: UInt8,
        presetSelections: Int,
        labels: [String],
        range: Int,
        controlRevision: Int
    ) {
        let reset = self.preset != preset || self.bands.count != bands.count || self.labels != labels
            || self.presetSelections != presetSelections
            || self.controlRevision != controlRevision
        self.bands = bands
        self.preset = preset
        self.presetSelections = presetSelections
        self.range = max(range, 1)
        self.controlRevision = controlRevision

        if reset {
            dropPendingEdit()
        } else if active == nil && commitTask == nil {
            draft = bands
        }

        if self.labels != labels || barLayers.count != bands.count {
            self.labels = labels
            rebuildBandNodes()
        }
        updateLayers()
    }

    func dropPendingEdit() {
        commitTask?.cancel()
        commitTask = nil
        active = nil
        draft = bands
        updateLayers()
    }

    private var displayedValues: [Int] {
        draft.count == bands.count ? draft : bands
    }

    private func rebuildBandNodes() {
        for l in barLayers { l.removeFromSuperlayer() }
        for l in capLayers { l.removeFromSuperlayer() }
        for f in labelFields { f.removeFromSuperview() }
        for ax in bandAXElements { ax.removeFromSuperview() }
        barLayers.removeAll()
        capLayers.removeAll()
        labelFields.removeAll()
        bandAXElements.removeAll()

        let count = labels.count
        for i in 0..<count {
            let bar = CALayer()
            layer?.addSublayer(bar)
            barLayers.append(bar)

            let cap = CALayer()
            cap.cornerRadius = 1.5
            layer?.addSublayer(cap)
            capLayers.append(cap)

            let tf = NativeUI.makeLabel(
                labels[i],
                font: .monospacedSystemFont(ofSize: 9, weight: .regular),
                color: Theme.nsSecondary,
                alignment: .center
            )
            tf.setAccessibilityElement(false)
            addSubview(tf)
            labelFields.append(tf)

            let ax = EqualizerBandAXView(owner: self, index: i, spokenLabel: Self.spokenLabel(for: labels[i]))
            addSubview(ax)
            bandAXElements.append(ax)
        }
    }

    override func layout() {
        super.layout()
        updateLayers()
    }

    private func updateLayers() {
        let values = displayedValues
        let count = values.count
        guard count > 0, bounds.width > 0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        focusLayer.frame = CGRect(x: -4, y: -4, width: bounds.width + 8, height: bounds.height + 8)
        focusLayer.isHidden = !isFocused
        zeroLineLayer.frame = CGRect(x: 0, y: graphHeight / 2, width: bounds.width, height: 1)

        let colWidth = bounds.width / CGFloat(count)
        let half = graphHeight / 2
        let maxRange = CGFloat(max(range, 1))
        let accentCG = Theme.nsAccent.cgColor
        let dimAccentCG = Theme.nsAccent.withAlphaComponent(0.55).cgColor
        let textCG = Theme.nsText.cgColor

        for i in 0..<min(count, barLayers.count) {
            let val = values[i]
            let highlighted = i == active || (isFocused && i == focusedBand)
            let centerX = (CGFloat(i) + 0.5) * colWidth
            let barH = max(half * CGFloat(abs(val)) / maxRange, 1)
            let barY = val >= 0 ? (half - barH) : half
            barLayers[i].frame = CGRect(x: centerX - 3, y: barY, width: 6, height: barH)
            barLayers[i].backgroundColor = highlighted ? accentCG : dimAccentCG

            let capCenterY = half - CGFloat(val) / maxRange * half
            capLayers[i].frame = CGRect(x: centerX - 7, y: capCenterY - 1.5, width: 14, height: 3)
            capLayers[i].backgroundColor = highlighted ? textCG : accentCG

            labelFields[i].frame = NSRect(x: CGFloat(i) * colWidth, y: graphHeight + labelGap, width: colWidth, height: labelHeight)
            labelFields[i].textColor = (i == active) ? Theme.nsText : Theme.nsSecondary

            bandAXElements[i].frame = NSRect(x: CGFloat(i) * colWidth, y: 0, width: colWidth, height: graphHeight)
            bandAXElements[i].currentValue = val
        }

        CATransaction.commit()
    }

    // MARK: - Pointer Drag

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard isEnabled, !isHiddenOrHasHiddenAncestor, bounds.contains(point), point.y < graphHeight else { return }
        commitTask?.cancel()
        commitTask = nil
        handleDrag(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, active != nil else { return }
        handleDrag(event)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled, active != nil else { return }
        active = nil
        updateLayers()
        commit(after: 0)
    }

    private func handleDrag(_ event: NSEvent) {
        let values = displayedValues
        guard !values.isEmpty, bounds.width > 0 else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let colWidth = bounds.width / CGFloat(values.count)
        let index = min(max(Int(pt.x / colWidth), 0), values.count - 1)
        let fraction = 1 - min(max(pt.y / graphHeight, 0), 1)
        let newValue = Int((fraction * CGFloat(range * 2)).rounded()) - range
        var next = values
        next[index] = newValue
        draft = next
        active = index
        focusedBand = index
        updateLayers()
    }

    // MARK: - Keyboard Focus & Navigation

    override func becomeFirstResponder() -> Bool {
        isFocused = true
        updateLayers()
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        isFocused = false
        updateLayers()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, !isHiddenOrHasHiddenAncestor else { super.keyDown(with: event); return }
        switch Int(event.keyCode) {
        case 123: move(-1)  // Left arrow
        case 124: move(1)   // Right arrow
        case 126: nudge(1)  // Up arrow
        case 125: nudge(-1) // Down arrow
        default: super.keyDown(with: event)
        }
    }

    private func move(_ step: Int) {
        guard !bands.isEmpty else { return }
        focusedBand = min(max(focusedBand + step, 0), bands.count - 1)
        updateLayers()
    }

    @discardableResult
    func nudgeBand(_ index: Int, by step: Int) -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, bands.indices.contains(index) else { return false }
        focusedBand = index
        nudge(step)
        return true
    }

    private func nudge(_ step: Int) {
        guard bands.indices.contains(focusedBand) else { return }
        var next = displayedValues
        next[focusedBand] = min(max(next[focusedBand] + step, -range), range)
        draft = next
        updateLayers()
        commit(after: 0.5)
    }

    private func commit(after delay: Double) {
        commitTask?.cancel()
        commitTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled else { return }
            self.commitTask = nil
            if self.isEnabled, !self.isHiddenOrHasHiddenAncestor, self.draft != self.bands {
                self.onCommit?(self.draft)
            }
        }
    }

    private static func spokenLabel(for label: String) -> String {
        if label == "Bass" { return "Clear Bass" }
        if label.hasSuffix("k") { return "\(label.dropLast()) kilohertz" }
        return "\(label) hertz"
    }
}

@MainActor
private final class EqualizerBandAXView: NSView {
    weak var owner: NativeEqualizerGraphView?
    let index: Int
    var currentValue: Int = 0

    init(owner: NativeEqualizerGraphView, index: Int, spokenLabel: String) {
        self.owner = owner
        self.index = index
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(spokenLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityValue() -> Any? {
        let prefix = currentValue > 0 ? "plus " : currentValue < 0 ? "minus " : ""
        return "\(prefix)\(abs(currentValue)) dB"
    }

    override func accessibilityPerformIncrement() -> Bool {
        owner?.nudgeBand(index, by: 1) ?? false
    }

    override func accessibilityPerformDecrement() -> Bool {
        owner?.nudgeBand(index, by: -1) ?? false
    }
}

// MARK: - Native Quick Listen Row (hold mouse / hold Space or Return / 10 sec toggle)

@MainActor
final class NativeQuickListenRow: FlippedView {
    private let controller: SceneController
    private let holdView: QuickListenHoldView
    private let timerButton: ActionBoxView
    private let timerLabel: NSTextField

    init(controller: SceneController) {
        self.controller = controller
        self.holdView = QuickListenHoldView(controller: controller)
        self.timerButton = ActionBoxView(frame: .zero)
        self.timerLabel = NativeUI.makeLabel(
            "10 sec",
            font: .systemFont(ofSize: 12, weight: .medium),
            color: Theme.nsAccent,
            alignment: .center
        )
        super.init(frame: .zero)

        timerButton.layer?.backgroundColor = Theme.nsField.cgColor
        timerButton.layer?.cornerRadius = 7
        timerLabel.setAccessibilityElement(false)
        timerButton.addSubview(timerLabel)
        timerButton.onClick = { [weak self] in self?.toggleTimer() }

        addSubview(holdView)
        addSubview(timerButton)
    }

    func sync() {
        let held = controller.quickSource == .panel
        let timed = controller.quickSource == .timed
        let busy = controller.busy
        holdView.sync(held: held, timed: timed, busy: busy)

        timerLabel.stringValue = timed ? "Stop" : "10 sec"
        timerButton.isEnabled = !(busy && !timed)
        timerButton.setAccessibilityLabel(timed ? "Stop Quick Listen" : "Quick Listen for ten seconds")
    }

    func releaseIfNeeded() {
        holdView.releaseHold()
    }

    private func toggleTimer() {
        if controller.quickSource == .timed { controller.release() }
        else if !controller.busy { controller.begin(.timed) }
    }

    override func layout() {
        super.layout()
        let gap: CGFloat = 6
        let timerW: CGFloat = 60
        let h: CGFloat = 32
        let holdW = max(0, bounds.width - timerW - gap)
        holdView.frame = NSRect(x: 0, y: 0, width: holdW, height: h)
        timerButton.frame = NSRect(x: holdW + gap, y: 0, width: timerW, height: h)
        timerLabel.sizeToFit()
        let lh = ceil(timerLabel.frame.height)
        timerLabel.frame = NSRect(x: 0, y: (h - lh) / 2, width: timerW, height: lh)
    }
}

@MainActor
private final class QuickListenHoldView: FlippedView {
    private let controller: SceneController
    private let label = NativeUI.makeLabel(
        "Hold for Quick Listen",
        font: .systemFont(ofSize: 12, weight: .medium),
        color: Theme.nsAccent,
        alignment: .center
    )
    private let focusLayer = CALayer()
    private var mouseHolding = false
    private var keyboardHold = false
    private var isDisabled = false

    override var acceptsFirstResponder: Bool { !isDisabled && !isHiddenOrHasHiddenAncestor }

    init(controller: SceneController) {
        self.controller = controller
        super.init(frame: .zero)
        layer?.backgroundColor = Theme.nsField.cgColor
        layer?.cornerRadius = 7
        focusLayer.borderColor = Theme.nsAccent.withAlphaComponent(0.6).cgColor
        focusLayer.borderWidth = 1
        focusLayer.cornerRadius = 7
        focusLayer.isHidden = true
        layer?.addSublayer(focusLayer)

        label.setAccessibilityElement(false)
        addSubview(label)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Quick Listen")
        setAccessibilityHelp("Activate for ten seconds, or hold Space while focused.")
    }

    func sync(held: Bool, timed: Bool, busy: Bool) {
        if !held { keyboardHold = false }
        label.stringValue = held ? "Release to return" : (timed ? "Quick Listen" : "Hold for Quick Listen")
        layer?.backgroundColor = (held ? Theme.nsFieldRaised : Theme.nsField).cgColor
        isDisabled = busy && !held
        alphaValue = isDisabled ? 0.55 : 1.0
    }

    func releaseHold() {
        mouseHolding = false
        keyboardHold = false
        if controller.quickSource == .panel { controller.release() }
    }

    override func layout() {
        super.layout()
        focusLayer.frame = bounds
        label.sizeToFit()
        let lh = ceil(label.frame.height)
        label.frame = NSRect(x: 6, y: (bounds.height - lh) / 2, width: max(0, bounds.width - 12), height: lh)
    }

    override func mouseDown(with event: NSEvent) {
        guard !isDisabled, !isHiddenOrHasHiddenAncestor, !controller.busy else { return }
        mouseHolding = true
        controller.begin(.panel)
    }

    override func mouseUp(with event: NSEvent) {
        guard mouseHolding else { return }
        mouseHolding = false
        if !keyboardHold { releaseHold() }
    }

    override func becomeFirstResponder() -> Bool {
        focusLayer.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        focusLayer.isHidden = true
        if keyboardHold { releaseHold() }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == 49 || event.keyCode == 36 { // Space or Return
            guard !isDisabled, !isHiddenOrHasHiddenAncestor else { super.keyDown(with: event); return }
            if !controller.busy {
                keyboardHold = true
                controller.begin(.panel)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if (event.keyCode == 49 || event.keyCode == 36) && keyboardHold {
            releaseHold()
            return
        }
        super.keyUp(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        guard !isDisabled, !isHiddenOrHasHiddenAncestor else { return false }
        if controller.quickSource == .timed { controller.release() }
        else if !controller.busy { controller.begin(.timed) }
        return true
    }
}

// MARK: - Native History Panel View (Day / Week / Month chart + Battery card)

@MainActor
final class NativeHistoryPanelView: FlippedView {
    private let metrics: ListeningMetrics
    private let onBack: () -> Void
    var onPeriodChange: (() -> Void)?
    private var period: HistoryPeriod = .week
    private var selectedBarIndex: Int?
    private var hoveredBarIndex: Int?
    private var lastSelectedDeviceID: String?

    private let historyCard = FieldCardView()
    private let backButton: NSButton
    private let titleLabel = NativeUI.makeLabel("Listening History", font: .systemFont(ofSize: 13, weight: .semibold))
    private let deviceMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private let pausedChip = NativeUI.makeChip("Paused", color: Theme.nsWarning)

    private let periodTrough = FlippedView()
    private var periodButtons: [ActionBoxView] = []
    private var periodLabels: [NSTextField] = []

    private let captionLabel = NativeUI.makeSectionHeader("")
    private let totalRightLabel = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 10, weight: .medium), color: Theme.nsSecondary, alignment: .right)
    private let durationLabel = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 24, weight: .medium))
    private let chartView = NativeHistoryChartView()
    private let statusLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 11), color: Theme.nsSecondary, wraps: true, maxLines: 4)

    private let batteryCard = FieldCardView()
    private let batteryTitle = NativeUI.makeLabel("Battery", font: .systemFont(ofSize: 12, weight: .semibold))
    private let batteryBolt = NSImageView()
    private let batteryValue = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 12, weight: .medium), alignment: .right)
    private let batterySubtitle = NativeUI.makeLabel("", font: .systemFont(ofSize: 11), color: Theme.nsSecondary, wraps: true, maxLines: 4)

    private let errorLabel = NativeUI.makeLabel("", font: .systemFont(ofSize: 11), color: Theme.nsWarning, wraps: true, maxLines: 4)

    private var currentSummary: HistorySummary?

    init(metrics: ListeningMetrics, onBack: @escaping () -> Void) {
        self.metrics = metrics
        self.onBack = onBack
        self.backButton = NativeUI.makeBorderlessButton(
            title: "Back",
            font: .systemFont(ofSize: 12, weight: .medium),
            color: Theme.nsAccent,
            symbol: "chevron.left",
            symbolSize: 10,
            target: nil,
            action: nil
        )
        super.init(frame: .zero)

        backButton.target = self
        backButton.action = #selector(backPressed)
        backButton.setAccessibilityLabel("Back to controls")

        deviceMenu.isBordered = false
        deviceMenu.font = .systemFont(ofSize: 12, weight: .semibold)
        deviceMenu.target = self
        deviceMenu.action = #selector(devicePicked)

        periodTrough.layer?.backgroundColor = Theme.nsGround.cgColor
        periodTrough.layer?.cornerRadius = Theme.radius - 1
        for (idx, p) in HistoryPeriod.allCases.enumerated() {
            let btn = ActionBoxView()
            btn.layer?.cornerRadius = Theme.radius - 3
            btn.setAccessibilityLabel("\(p.rawValue) history")
            let lbl = NativeUI.makeLabel(p.rawValue, font: .systemFont(ofSize: 11), color: Theme.nsSecondary, alignment: .center)
            lbl.setAccessibilityElement(false)
            btn.addSubview(lbl)
            btn.onClick = { [weak self] in self?.selectPeriod(HistoryPeriod.allCases[idx]) }
            periodTrough.addSubview(btn)
            periodButtons.append(btn)
            periodLabels.append(lbl)
        }

        durationLabel.toolTip = "Estimated active output on this Mac, including calls and brief pauses."

        chartView.onHover = { [weak self] index in
            guard let self else { return }
            if self.hoveredBarIndex != index {
                self.hoveredBarIndex = index
                self.refreshDisplayOnly()
            }
        }
        chartView.onSelect = { [weak self] index in
            guard let self else { return }
            self.selectedBarIndex = index
            self.refreshDisplayOnly()
        }

        historyCard.addSubview(backButton)
        historyCard.addSubview(titleLabel)
        historyCard.addSubview(deviceMenu)
        historyCard.addSubview(pausedChip)
        historyCard.addSubview(periodTrough)
        historyCard.addSubview(captionLabel)
        historyCard.addSubview(totalRightLabel)
        historyCard.addSubview(durationLabel)
        historyCard.addSubview(chartView)
        historyCard.addSubview(statusLabel)

        batteryBolt.image = NativeUI.symbol("bolt.fill", pointSize: 10, weight: .regular)
        batteryBolt.contentTintColor = Theme.nsText
        batteryCard.addSubview(batteryTitle)
        batteryCard.addSubview(batteryBolt)
        batteryCard.addSubview(batteryValue)
        batteryCard.addSubview(batterySubtitle)

        addSubview(historyCard)
        addSubview(batteryCard)
        addSubview(errorLabel)
    }

    @objc private func backPressed() { onBack() }

    @objc private func devicePicked() {
        guard let id = deviceMenu.selectedItem?.representedObject as? String,
              metrics.devices.contains(where: { $0.id == id }) else { return }
        metrics.selectedDeviceID = id
    }

    private func selectPeriod(_ next: HistoryPeriod) {
        guard period != next else { return }
        period = next
        selectedBarIndex = nil
        hoveredBarIndex = nil
        onPeriodChange?()
    }

    @discardableResult
    func syncAndLayout(width: CGFloat) -> CGFloat {
        if lastSelectedDeviceID != metrics.selectedDeviceID {
            lastSelectedDeviceID = metrics.selectedDeviceID
            selectedBarIndex = nil
            hoveredBarIndex = nil
        }

        let device = metrics.activeDevice
        let summary = metrics.historySummary(for: period, deviceID: device?.id)
        currentSummary = summary

        // Header
        let multiDevice = metrics.devices.count > 1 && device != nil
        titleLabel.isHidden = multiDevice
        deviceMenu.isHidden = !multiDevice
        if multiDevice, let device {
            deviceMenu.removeAllItems()
            // Reserve every saved name before numbering duplicates, including
            // names that already have a suffix. Never rename a stored device.
            var reserved = Set(metrics.devices.map(\.alias))
            var nextSuffix: [String: Int] = [:]
            for item in metrics.devices {
                var title = item.alias
                if var suffix = nextSuffix[item.alias] {
                    repeat {
                        title = "\(item.alias) (\(suffix))"
                        suffix += 1
                    } while !reserved.insert(title).inserted
                    nextSuffix[item.alias] = suffix
                } else {
                    nextSuffix[item.alias] = 2
                }
                let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                entry.representedObject = item.id
                deviceMenu.menu?.addItem(entry)
                if item.id == device.id {
                    deviceMenu.select(entry)
                    deviceMenu.setAccessibilityLabel("Headset, \(title)")
                }
            }
        }
        pausedChip.isHidden = !(device?.historyPaused == true)

        // Period buttons
        for (i, p) in HistoryPeriod.allCases.enumerated() {
            let sel = p == period
            periodButtons[i].layer?.backgroundColor = sel ? Theme.nsFieldRaised.cgColor : nil
            periodButtons[i].isSelectedState = sel
            periodLabels[i].font = .systemFont(ofSize: 11, weight: sel ? .semibold : .regular)
            periodLabels[i].textColor = sel ? Theme.nsText : Theme.nsSecondary
        }

        updateReadoutAndChart(device: device, summary: summary)

        // Status message
        let statusMsg = historyStatusMessage(device: device, summary: summary)
        statusLabel.isHidden = statusMsg == nil
        if let statusMsg {
            statusLabel.stringValue = statusMsg
            statusLabel.textColor = metrics.isHistorySupported ? Theme.nsSecondary : Theme.nsWarning
        }

        // Battery card
        let evaluation = metrics.evaluateBattery(for: device?.id)
        let isConnected = device.map { metrics.isDeviceConnected($0.id) } ?? false
        if device?.batteryEnabled != true {
            batteryBolt.isHidden = true
            batteryValue.stringValue = "Off"
            batteryValue.font = .systemFont(ofSize: 12)
            batteryValue.textColor = Theme.nsSecondary
        } else if let percent = evaluation.lastPercent {
            batteryBolt.isHidden = !(evaluation.isCharging && isConnected)
            batteryValue.stringValue = "\(percent)%"
            batteryValue.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
            batteryValue.textColor = isConnected ? Theme.nsText : Theme.nsSecondary
        } else {
            batteryBolt.isHidden = true
            batteryValue.stringValue = isConnected ? "Reading" : "Offline"
            batteryValue.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            batteryValue.textColor = Theme.nsSecondary
        }
        batterySubtitle.stringValue = batteryCardSubtitle(device: device, evaluation: evaluation)

        // Storage error
        let hasError = metrics.storageError != nil
        errorLabel.isHidden = !hasError
        if let err = metrics.storageError { errorLabel.stringValue = err }

        // Layout
        let pad = Theme.gutter
        let innerW = width - pad * 2
        var y = pad

        backButton.sizeToFit()
        let headerH: CGFloat = 20
        backButton.frame = NSRect(x: pad, y: y + (headerH - backButton.frame.height) / 2, width: ceil(backButton.frame.width), height: ceil(backButton.frame.height))
        var rightX = width - pad
        if !pausedChip.isHidden {
            pausedChip.frame.origin = NSPoint(x: rightX - pausedChip.frame.width, y: y + (headerH - pausedChip.frame.height) / 2)
            rightX -= pausedChip.frame.width + 6
        }
        if multiDevice {
            deviceMenu.sizeToFit()
            let mw = min(ceil(deviceMenu.frame.width), max(60, rightX - backButton.frame.maxX - 6))
            deviceMenu.frame = NSRect(x: rightX - mw, y: y + (headerH - 20) / 2, width: mw, height: 20)
        } else {
            titleLabel.sizeToFit()
            let tw = min(ceil(titleLabel.frame.width), max(60, rightX - backButton.frame.maxX - 6))
            titleLabel.frame = NSRect(x: rightX - tw, y: y + (headerH - ceil(titleLabel.frame.height)) / 2, width: tw, height: ceil(titleLabel.frame.height))
        }
        y += headerH + Theme.rowGap

        let segH: CGFloat = 26
        periodTrough.frame = NSRect(x: pad, y: y, width: innerW, height: segH)
        let segW = (innerW - 8) / 3
        for i in 0..<3 {
            let bx = 2 + CGFloat(i) * (segW + 2)
            periodButtons[i].frame = NSRect(x: bx, y: 2, width: segW, height: segH - 4)
            periodLabels[i].sizeToFit()
            let lh = ceil(periodLabels[i].frame.height)
            periodLabels[i].frame = NSRect(x: 0, y: (segH - 4 - lh) / 2, width: segW, height: lh)
        }
        y += segH + Theme.rowGap + 2

        let capH: CGFloat = 14
        if !totalRightLabel.isHidden {
            totalRightLabel.sizeToFit()
            let trW = ceil(totalRightLabel.frame.width)
            totalRightLabel.frame = NSRect(x: width - pad - trW, y: y, width: trW, height: capH)
            captionLabel.frame = NSRect(x: pad, y: y, width: max(0, innerW - trW - 6), height: capH)
        } else {
            captionLabel.frame = NSRect(x: pad, y: y, width: innerW, height: capH)
        }
        y += capH + 3

        durationLabel.frame = NSRect(x: pad, y: y, width: innerW, height: 29)
        y += 29

        if !summary.isEmpty {
            y += Theme.rowGap
            chartView.isHidden = false
            chartView.frame = NSRect(x: pad, y: y, width: innerW, height: chartView.totalHeight)
            chartView.layoutBars()
            y += chartView.totalHeight
        } else {
            chartView.isHidden = true
        }

        if !statusLabel.isHidden {
            y += Theme.rowGap
            let sz = NativeUI.measureText(statusLabel, maxWidth: innerW)
            statusLabel.frame = NSRect(x: pad, y: y, width: innerW, height: sz.height)
            y += sz.height
        }
        y += pad
        historyCard.frame = NSRect(x: 0, y: 0, width: width, height: y)

        // Battery card layout
        var by = pad
        batteryTitle.sizeToFit()
        batteryValue.sizeToFit()
        let bRowH = max(ceil(batteryTitle.frame.height), ceil(batteryValue.frame.height))
        batteryTitle.frame = NSRect(x: pad, y: by, width: ceil(batteryTitle.frame.width), height: bRowH)
        let bvW = ceil(batteryValue.frame.width)
        batteryValue.frame = NSRect(x: width - pad - bvW, y: by, width: bvW, height: bRowH)
        if !batteryBolt.isHidden {
            batteryBolt.frame = NSRect(x: batteryValue.frame.minX - 14, y: by + (bRowH - 12) / 2, width: 10, height: 12)
        }
        by += bRowH + 4
        let subSz = NativeUI.measureText(batterySubtitle, maxWidth: innerW)
        batterySubtitle.frame = NSRect(x: pad, y: by, width: innerW, height: subSz.height)
        by += subSz.height + pad

        let batTop = historyCard.frame.maxY + Theme.gap
        batteryCard.frame = NSRect(x: 0, y: batTop, width: width, height: by)
        var totalY = batteryCard.frame.maxY

        if !errorLabel.isHidden {
            totalY += Theme.gap
            let errSz = NativeUI.measureText(errorLabel, maxWidth: width - 8)
            errorLabel.frame = NSRect(x: 4, y: totalY, width: width - 8, height: errSz.height)
            totalY += errSz.height
        }

        return totalY
    }

    private func refreshDisplayOnly() {
        guard let summary = currentSummary else { return }
        updateReadoutAndChart(device: metrics.activeDevice, summary: summary)
        let pad = Theme.gutter
        let innerW = max(0, bounds.width - pad * 2)
        if !totalRightLabel.isHidden {
            totalRightLabel.sizeToFit()
            let trW = ceil(totalRightLabel.frame.width)
            totalRightLabel.frame = NSRect(x: bounds.width - pad - trW, y: captionLabel.frame.minY, width: trW, height: 14)
            captionLabel.frame = NSRect(x: pad, y: captionLabel.frame.minY, width: max(0, innerW - trW - 6), height: 14)
        } else {
            captionLabel.frame = NSRect(x: pad, y: captionLabel.frame.minY, width: innerW, height: 14)
        }
    }

    private func updateReadoutAndChart(device: MetricsDeviceRecord?, summary: HistorySummary) {
        if let selectedBarIndex, summary.isEmpty || !summary.bars.indices.contains(selectedBarIndex) {
            self.selectedBarIndex = nil
        }
        if let hoveredBarIndex, summary.isEmpty || !summary.bars.indices.contains(hoveredBarIndex) {
            self.hoveredBarIndex = nil
        }
        let activeBarIndex = selectedBarIndex ?? hoveredBarIndex
        let inspectedBar: HistoryBarItem? = activeBarIndex.flatMap { summary.bars.indices.contains($0) ? summary.bars[$0] : nil }

        if let bar = inspectedBar {
            NativeUI.setTrackedHeader(captionLabel, text: bar.detailLabel)
            totalRightLabel.isHidden = false
            totalRightLabel.stringValue = "Total \(summary.formattedTotal)"
        } else {
            NativeUI.setTrackedHeader(captionLabel, text: summary.rangeLabel)
            totalRightLabel.isHidden = true
        }

        let primaryText: String
        if let bar = inspectedBar {
            if bar.seconds < 60.0 { primaryText = bar.seconds >= 1.0 ? "<1m" : "0m" }
            else { primaryText = MetricsDurationFormatter.shortDuration(seconds: bar.seconds, showZero: true) }
        } else if !metrics.isHistorySupported && summary.isEmpty {
            primaryText = "Unavailable"
        } else if device?.historyEnabled == false && summary.isEmpty {
            primaryText = "Tracking off"
        } else {
            primaryText = summary.formattedTotal
        }
        durationLabel.stringValue = primaryText
        durationLabel.textColor = (summary.isEmpty && inspectedBar == nil) ? Theme.nsSecondary : Theme.nsText

        chartView.update(summary: summary, selectedIndex: selectedBarIndex, activeIndex: activeBarIndex)
    }

    private func historyStatusMessage(device: MetricsDeviceRecord?, summary: HistorySummary) -> String? {
        if !metrics.isHistorySupported {
            return metrics.historySupport.unavailableReason ?? "History unavailable on this macOS version."
        }
        guard let device else { return "Connect a supported headset to start." }
        if !device.historyEnabled {
            return summary.isEmpty ? "Enable in Manage > Data." : "Tracking off. Saved history remains visible."
        }
        return nil
    }

    private func batteryCardSubtitle(device: MetricsDeviceRecord?, evaluation: BatteryForecastEvaluation) -> String {
        if let detail = evaluation.detail {
            if let percent = evaluation.lastPercent {
                let prefix = "\(percent)% · "
                if detail.hasPrefix(prefix) { return String(detail.dropFirst(prefix.count)) }
            }
            return detail
        }
        if device?.batteryEnabled == false { return "Enable learning in Manage > Data." }
        return "Reconnect to refresh"
    }
}

@MainActor
private final class NativeHistoryChartView: FlippedView {
    private let chartHeight: CGFloat = 94
    private let tickGap: CGFloat = 5
    private let tickHeight: CGFloat = 13
    var totalHeight: CGFloat { chartHeight + tickGap + tickHeight }

    var onHover: ((Int?) -> Void)?
    var onSelect: ((Int?) -> Void)?

    private var summary: HistorySummary?
    private var selectedIndex: Int?
    private var activeIndex: Int?
    private var isFocused = false

    private let focusLayer = CALayer()
    private let baselineLayer = CALayer()
    private var barLayers: [CALayer] = []
    private var tickLabels: [NSTextField] = []
    private var barButtons: [HistoryBarButton] = []
    private var trackingAreaRef: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusLayer.borderColor = Theme.nsAccent.withAlphaComponent(0.6).cgColor
        focusLayer.borderWidth = 1
        focusLayer.cornerRadius = 4
        focusLayer.isHidden = true
        layer?.addSublayer(focusLayer)

        baselineLayer.backgroundColor = Theme.nsRule.cgColor
        layer?.addSublayer(baselineLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    func update(summary: HistorySummary, selectedIndex: Int?, activeIndex: Int?) {
        let countChanged = self.summary?.bars.count != summary.bars.count
        self.summary = summary
        self.selectedIndex = selectedIndex
        self.activeIndex = activeIndex

        let totalSpoken = MetricsDurationFormatter.spokenDuration(seconds: summary.totalSeconds)
        setAccessibilityLabel("Estimated listening history chart, \(summary.rangeLabel), total \(totalSpoken)")

        if countChanged {
            for b in barLayers { b.removeFromSuperlayer() }
            for t in tickLabels { t.removeFromSuperview() }
            for button in barButtons { button.removeFromSuperview() }
            barLayers.removeAll()
            tickLabels.removeAll()
            barButtons.removeAll()
            for index in summary.bars.indices {
                let button = HistoryBarButton()
                button.setAccessibilityElement(true)
                button.setAccessibilityRole(.button)
                button.press = { [weak self] in self?.selectBar(index) }
                addSubview(button)
                barButtons.append(button)

                let l = CALayer()
                l.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
                l.cornerRadius = 3
                layer?.addSublayer(l)
                barLayers.append(l)

                let tf = NativeUI.makeLabel("", font: .monospacedSystemFont(ofSize: 10, weight: .regular), color: Theme.nsSecondary, alignment: .center)
                tf.setAccessibilityElement(false)
                addSubview(tf)
                tickLabels.append(tf)
            }
        }
        for (index, bar) in summary.bars.enumerated() {
            let button = barButtons[index]
            button.setAccessibilityLabel(bar.detailLabel)
            button.setAccessibilityValue(MetricsDurationFormatter.spokenDuration(seconds: bar.seconds))
            button.setAccessibilitySelected(index == selectedIndex)
        }
        layoutBars()
    }

    func layoutBars() {
        guard let summary, !summary.bars.isEmpty, bounds.width > 0 else { return }
        let bars = summary.bars
        let maxSec = max(bars.map(\.seconds).max() ?? 0, 1.0)
        let spacing: CGFloat = 6
        let barW = max(1, (bounds.width - spacing * CGFloat(bars.count - 1)) / CGFloat(bars.count))

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        focusLayer.frame = CGRect(x: -3, y: -3, width: bounds.width + 6, height: bounds.height + 6)
        focusLayer.isHidden = !isFocused
        baselineLayer.frame = CGRect(x: 0, y: chartHeight - 1, width: bounds.width, height: 1)

        let fontSize: CGFloat = bars.count <= 5 ? 9 : 10
        for (i, bar) in bars.enumerated() where i < barLayers.count {
            let x = CGFloat(i) * (barW + spacing)
            let ratio = bar.seconds > 0 ? max(bar.seconds / maxSec, 0.04) : 0
            let h = bar.seconds > 0 ? max(CGFloat(ratio) * (chartHeight - 4), 3) : 0
            barLayers[i].frame = CGRect(x: x, y: chartHeight - h, width: barW, height: h)

            let highlighted = activeIndex == i
            let dimmed = activeIndex != nil && activeIndex != i
            if bar.seconds <= 0 {
                barLayers[i].backgroundColor = NSColor.clear.cgColor
            } else if highlighted {
                barLayers[i].backgroundColor = Theme.nsText.cgColor
            } else if dimmed {
                barLayers[i].backgroundColor = Theme.nsAccent.withAlphaComponent(0.38).cgColor
            } else {
                barLayers[i].backgroundColor = Theme.nsAccent.cgColor
            }

            barButtons[i].frame = NSRect(x: x, y: 0, width: barW, height: chartHeight)
            tickLabels[i].font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
            tickLabels[i].stringValue = bar.tickLabel
            tickLabels[i].textColor = highlighted ? Theme.nsText : Theme.nsSecondary
            tickLabels[i].frame = NSRect(x: x, y: chartHeight + tickGap, width: barW, height: tickHeight)
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: NSRect(x: 0, y: 0, width: bounds.width, height: chartHeight),
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    private func barIndex(at point: NSPoint) -> Int? {
        guard let count = summary?.bars.count, count > 0, point.y >= 0, point.y <= chartHeight, bounds.width > 0 else { return nil }
        let spacing: CGFloat = 6
        let stride = (bounds.width + spacing) / CGFloat(count)
        let idx = Int(point.x / stride)
        return (0..<count).contains(idx) ? idx : nil
    }

    override func mouseMoved(with event: NSEvent) {
        onHover?(barIndex(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let idx = barIndex(at: convert(event.locationInWindow, from: nil)) else { return }
        selectBar(idx)
    }

    private func selectBar(_ index: Int) {
        guard summary?.bars.indices.contains(index) == true else { return }
        onSelect?(selectedIndex == index ? nil : index)
    }

    override func becomeFirstResponder() -> Bool {
        isFocused = true
        focusLayer.isHidden = false
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        isFocused = false
        focusLayer.isHidden = true
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard let count = summary?.bars.count, count > 0 else { super.keyDown(with: event); return }
        switch Int(event.keyCode) {
        case 123: // Left
            if let cur = selectedIndex { onSelect?(max(0, cur - 1)) } else { onSelect?(count - 1) }
        case 124: // Right
            if let cur = selectedIndex { onSelect?(min(count - 1, cur + 1)) } else { onSelect?(0) }
        case 53: // Escape
            if selectedIndex != nil { onSelect?(nil) } else { super.keyDown(with: event) }
        default:
            super.keyDown(with: event)
        }
    }
}

/// Expose the full chart column, including zero-duration bars, to VoiceOver.
/// The chart itself handles mouse input and arrow-key navigation.
@MainActor
private final class HistoryBarButton: NSView {
    var press: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func accessibilityPerformPress() -> Bool {
        guard let press, !isHiddenOrHasHiddenAncestor else { return false }
        press()
        return true
    }
}
