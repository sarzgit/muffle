import AppKit
import CoreGraphics
import Metal
import SceneKit
import simd
import SwiftUI
#if canImport(XM6Control)
import XM6Control
#endif

package enum SonyHardwareModel: String, Sendable, Equatable, CaseIterable {
    case wh1000xm6 = "WH-1000XM6"
    case wh1000xm5 = "WH-1000XM5"
    case wf1000xm5 = "WF-1000XM5"
    case ultWear = "ULT WEAR"

    package init(modelName: String) {
        let normalized = modelName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch normalized {
        case "WH-1000XM5": self = .wh1000xm5
        case "WF-1000XM5": self = .wf1000xm5
        case "ULT WEAR", "WH-ULT900N": self = .ultWear
        default: self = .wh1000xm6
        }
    }
}

/// Interactive Metal/SceneKit 3D headphone renderer.
/// Isolated from EQ/slider state via `Equatable` and paused completely when the popover closes (0 idle wakeups).
struct Headphone3DView: NSViewRepresentable, Equatable {
    let hardware: SonyHardwareModel
    let noiseMode: XM6Mode?
    let active: Bool
    let bloodMoon: Bool

    nonisolated static func == (lhs: Headphone3DView, rhs: Headphone3DView) -> Bool {
        lhs.hardware == rhs.hardware && lhs.noiseMode == rhs.noiseMode && lhs.active == rhs.active &&
            lhs.bloodMoon == rhs.bloodMoon
    }

    func makeNSView(context: Context) -> HeadphoneSCNView {
        let view = HeadphoneSCNView(frame: .zero)
        view.configure(hardware: hardware, noiseMode: noiseMode, active: active, bloodMoon: bloodMoon)
        return view
    }

    func updateNSView(_ nsView: HeadphoneSCNView, context: Context) {
        nsView.configure(hardware: hardware, noiseMode: noiseMode, active: active, bloodMoon: bloodMoon)
    }
}

@MainActor
final class HeadphoneSCNView: SCNView {
    private let rig = SCNNode()
    private let rimLightNode = SCNNode()
    private let fillLightNode = SCNNode()
    private var currentHardware: SonyHardwareModel?
    private var currentMode: XM6Mode?
    private var bloodMoon = false
    private var isExternallyActive = false
    private var modelNode: SCNNode?
    private weak var observedWindow: NSWindow?

    // Turntable & drag inertia state (mutated on MainActor/render callbacks; guarded via dedicated driver)
    private let driver = SpinDriver()
    private var lastDragPoint: NSPoint?
    private var settleRateWorkItem: DispatchWorkItem?

    override init(frame frameRect: NSRect, options: [String: Any]? = nil) {
        super.init(frame: frameRect, options: options)
        setupScene()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupScene()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func setupScene() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        backgroundColor = .clear
        antialiasingMode = .multisampling4X
        allowsCameraControl = false
        autoenablesDefaultLighting = false
        preferredFramesPerSecond = 45
        isPlaying = false
        rendersContinuously = false

        let scene = SCNScene()
        scene.background.contents = NSColor.clear
        scene.lightingEnvironment.contents = StudioLightingCache.shared.hdri
        scene.lightingEnvironment.intensity = 0.58

        // Camera tuned for compact menu bar hero (disable auto-exposure so Midnight Black stays deep black)
        let camera = SCNCamera()
        camera.fieldOfView = 32
        camera.zNear = 0.1
        camera.zFar = 20
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.exposureOffset = -0.35
        camera.bloomIntensity = 0.0
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.02, 3.65)
        scene.rootNode.addChildNode(cameraNode)
        pointOfView = cameraNode

        // Restrained 3-point Midnight Black studio lighting: soft key, crisp dark-silhouette rim, gentle fill
        let key = SCNLight()
        key.type = .directional
        key.intensity = 420
        key.color = NSColor(srgbRed: 1.0, green: 0.98, blue: 0.95, alpha: 1)
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.72, 0.58, 0)
        scene.rootNode.addChildNode(keyNode)

        let rim = SCNLight()
        rim.type = .directional
        rim.intensity = 340
        rim.color = NSColor(srgbRed: 0.72, green: 0.84, blue: 1.0, alpha: 1)
        rimLightNode.light = rim
        rimLightNode.eulerAngles = SCNVector3(-0.35, -2.35, 0)
        scene.rootNode.addChildNode(rimLightNode)

        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 135
        fill.color = NSColor(srgbRed: 0.84, green: 0.80, blue: 0.76, alpha: 1)
        fillLightNode.light = fill
        fillLightNode.eulerAngles = SCNVector3(0.55, -0.78, 0)
        scene.rootNode.addChildNode(fillLightNode)

        rig.eulerAngles = SCNVector3(0.14, 0.56, 0)
        scene.rootNode.addChildNode(rig)

        self.scene = scene
        driver.attach(rig: rig)
        delegate = driver

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleEnvironmentNotification),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @objc nonisolated private func handleEnvironmentNotification(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { self.syncPlayback() }
        } else {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.syncPlayback() }
            }
        }
    }

    func configure(hardware: SonyHardwareModel, noiseMode: XM6Mode?, active: Bool, bloodMoon: Bool = false) {
        isExternallyActive = active
        let hardwareChanged = currentHardware != hardware
        if hardwareChanged || self.bloodMoon != bloodMoon {
            currentHardware = hardware
            modelNode?.removeFromParentNode()
            let next = HeadphoneMeshLibrary.shared.node(for: hardware, bloodMoon: bloodMoon)
            rig.addChildNode(next)
            modelNode = next
            if hardwareChanged { driver.resetPose() }
        }
        if currentMode != noiseMode || self.bloodMoon != bloodMoon {
            self.bloodMoon = bloodMoon
            currentMode = noiseMode
            applyLightingTint(for: noiseMode)
        }
        syncPlayback()
    }

    private func applyLightingTint(for mode: XM6Mode?) {
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.25
        defer { SCNTransaction.commit() }
        if bloodMoon {
            rimLightNode.light?.color = NSColor(srgbRed: 1, green: 0.085, blue: 0.16, alpha: 1)
            rimLightNode.light?.intensity = mode == .cancel ? 840 : (mode == .ambient ? 640 : 480)
            return
        }
        switch mode {
        case .cancel:
            rimLightNode.light?.color = NSColor(srgbRed: 0.96, green: 0.90, blue: 0.80, alpha: 1)
            rimLightNode.light?.intensity = 370
        case .ambient:
            rimLightNode.light?.color = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.64, alpha: 1)
            rimLightNode.light?.intensity = 360
        case .off, nil:
            rimLightNode.light?.color = NSColor(srgbRed: 0.86, green: 0.83, blue: 0.78, alpha: 1)
            rimLightNode.light?.intensity = 285
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let previous = observedWindow {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: previous)
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: previous)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeVisibleNotification, object: previous)
            observedWindow = nil
        }
        if let window {
            observedWindow = window
            let center = NotificationCenter.default
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                         NSWindow.didBecomeVisibleNotification] {
                center.addObserver(self, selector: #selector(handleEnvironmentNotification), name: name, object: window)
            }
        }
        syncPlayback()
    }

    static func shouldPlay(visible: Bool, reduced: Bool, dragging: Bool) -> Bool {
        visible && (!reduced || dragging)
    }

    private func syncPlayback() {
        let visibleInWindow = isExternallyActive
            && window != nil
            && (window?.isVisible == true)
            && (window?.occlusionState.contains(.visible) == true)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        driver.setAutoSpin(!reduceMotion)
        let shouldRun = Self.shouldPlay(visible: visibleInWindow, reduced: reduceMotion, dragging: driver.isDragging)
        if !visibleInWindow {
            settleRateWorkItem?.cancel()
            settleRateWorkItem = nil
            preferredFramesPerSecond = 45
        }
        if isPlaying != shouldRun {
            isPlaying = shouldRun
            rendersContinuously = shouldRun
        }
        if visibleInWindow && !shouldRun {
            needsDisplay = true
        }
    }

    private func wakeForInteraction() {
        settleRateWorkItem?.cancel()
        settleRateWorkItem = nil
        preferredFramesPerSecond = 60
        if isExternallyActive, window?.isVisible == true, window?.occlusionState.contains(.visible) == true {
            isPlaying = true
            rendersContinuously = true
        }
    }

    private func scheduleSettle() {
        settleRateWorkItem?.cancel()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            preferredFramesPerSecond = 45
            syncPlayback()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.preferredFramesPerSecond = 45
            self.syncPlayback()
        }
        settleRateWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            lastDragPoint = nil
            settleRateWorkItem?.cancel()
            driver.resetPose()
            preferredFramesPerSecond = 45
            syncPlayback()
            return
        }
        wakeForInteraction()
        lastDragPoint = convert(event.locationInWindow, from: nil)
        driver.beginDrag()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let prev = lastDragPoint else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let dx = Float(pt.x - prev.x)
        let dy = Float(pt.y - prev.y)
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let radius = max(20.0, Float(min(bounds.width, bounds.height) * 0.5))
        if event.modifierFlags.contains(.shift) {
            // Shift-drag spins directly around the Z axis
            let dz = (dx - dy) * 0.016
            driver.drag(rx: 0, ry: 0, rz: dz)
        } else {
            // True 3-axis virtual trackball: X & Y free 360° + natural Z roll near the outer rim
            let relX = Float(pt.x - center.x) / radius
            let relY = Float(pt.y - center.y) / radius
            let edgeWeight = min(1.0, max(0.0, hypot(relX, relY) - 0.35) * 1.1)
            // Cross product of radial vector and drag vector gives natural twist around Z
            let twist = (relX * dy - relY * dx) * 0.012 * edgeWeight
            driver.drag(rx: -dy * 0.016, ry: dx * 0.016, rz: twist)
        }
        lastDragPoint = pt
    }

    override func mouseUp(with event: NSEvent) {
        guard lastDragPoint != nil else { return }
        lastDragPoint = nil
        driver.endDrag()
        scheduleSettle()
    }

    override func rightMouseDown(with event: NSEvent) {
        wakeForInteraction()
        lastDragPoint = convert(event.locationInWindow, from: nil)
        driver.beginDrag()
    }

    override func rightMouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let prev = lastDragPoint {
            let dx = Float(pt.x - prev.x)
            let dy = Float(pt.y - prev.y)
            driver.drag(rx: 0, ry: 0, rz: (dx - dy) * 0.016)
        }
        lastDragPoint = pt
    }

    override func rightMouseUp(with event: NSEvent) {
        lastDragPoint = nil
        driver.endDrag()
        scheduleSettle()
    }

    override func rotate(with event: NSEvent) {
        // Two-finger trackpad twist spins directly on the Z axis
        let rad = Float(event.rotation) * .pi / 180.0
        if event.phase == .began {
            wakeForInteraction()
            driver.beginDrag()
        } else if event.phase == .ended || event.phase == .cancelled {
            driver.endDrag()
            scheduleSettle()
            return
        } else {
            wakeForInteraction()
        }
        driver.drag(rx: 0, ry: 0, rz: rad)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }
}

private extension NSWindow {
    static let didBecomeVisibleNotification = Notification.Name("NSWindowDidBecomeKeyNotification")
}

/// Lock-protected 3-axis quaternion animator driven directly by SceneKit's Metal frame callback (zero timers).
final class SpinDriver: NSObject, SCNSceneRendererDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private weak var rig: SCNNode?
    private var orientation = SpinDriver.heroOrientation(yaw: 0.56, pitch: 0.14)
    private var vel = SIMD3<Float>(0, 0, 0) // radians per 60Hz tick around world X, Y, Z
    private var dragging = false
    private var autoSpin = true
    private var resumeAutoAt: TimeInterval = 0
    private var lastTime: TimeInterval = 0
    private var orbitYaw: Float = 0.56
    private var phase: Float = 0

    private static func heroOrientation(yaw: Float, pitch: Float) -> simd_quatf {
        let qY = simd_quatf(angle: yaw, axis: SIMD3<Float>(0, 1, 0))
        let qX = simd_quatf(angle: pitch, axis: SIMD3<Float>(1, 0, 0))
        return simd_normalize(qY * qX)
    }

    var isDragging: Bool { lock.withLock { dragging } }
    var currentOrientation: simd_quatf { lock.withLock { orientation } }

    func attach(rig: SCNNode) {
        lock.withLock {
            self.rig = rig
            rig.simdOrientation = orientation
        }
    }

    func setAutoSpin(_ enabled: Bool) {
        lock.withLock {
            autoSpin = enabled
            if !enabled { vel = .zero }
        }
    }

    func resetPose() {
        lock.withLock {
            dragging = false
            resumeAutoAt = 0
            orbitYaw = 0.56
            phase = 0
            vel = .zero
            orientation = Self.heroOrientation(yaw: orbitYaw, pitch: 0.14)
            rig?.simdOrientation = orientation
        }
    }

    func beginDrag() {
        lock.withLock {
            dragging = true
            vel = .zero
        }
    }

    func drag(rx: Float, ry: Float, rz: Float) {
        lock.withLock {
            let qX = simd_quatf(angle: rx, axis: SIMD3<Float>(1, 0, 0))
            let qY = simd_quatf(angle: ry, axis: SIMD3<Float>(0, 1, 0))
            let qZ = simd_quatf(angle: rz, axis: SIMD3<Float>(0, 0, 1))
            orientation = simd_normalize(qZ * qY * qX * orientation)
            // With Reduce Motion, follow the pointer and stop at release.
            vel = autoSpin ? SIMD3<Float>(rx * 0.72, ry * 0.72, rz * 0.72) : .zero
            rig?.simdOrientation = orientation
        }
    }

    func endDrag() {
        lock.withLock {
            dragging = false
            resumeAutoAt = lastTime + 2.4
            // Seed orbitYaw from current facing direction so resuming feels seamless
            let forward = orientation.act(SIMD3<Float>(0, 0, 1))
            orbitYaw = atan2(forward.x, forward.z)
        }
    }

    func renderer(_ renderer: any SCNSceneRenderer, updateAtTime time: TimeInterval) {
        lock.withLock {
            let dt = lastTime > 0 ? Float(min(0.05, max(0.0, time - lastTime))) : 0.016
            lastTime = time
            guard let rig else { return }
            if !dragging {
                if autoSpin && time >= resumeAutoAt {
                    orbitYaw += dt * 0.42
                    phase += dt * 1.1
                    let targetPitch: Float = 0.14 + sin(phase) * 0.035
                    let target = Self.heroOrientation(yaw: orbitYaw, pitch: targetPitch)
                    let blend = min(1.0, dt * 2.2)
                    orientation = simd_slerp(orientation, target, blend)
                } else {
                    let speed = simd_length(vel)
                    if speed > 0.0005 {
                        let stepScale = dt * 60.0
                        let qX = simd_quatf(angle: vel.x * stepScale, axis: SIMD3<Float>(1, 0, 0))
                        let qY = simd_quatf(angle: vel.y * stepScale, axis: SIMD3<Float>(0, 1, 0))
                        let qZ = simd_quatf(angle: vel.z * stepScale, axis: SIMD3<Float>(0, 0, 1))
                        orientation = simd_normalize(qZ * qY * qX * orientation)
                        let decay = pow(0.08, dt)
                        vel *= decay
                        let forward = orientation.act(SIMD3<Float>(0, 0, 1))
                        orbitYaw = atan2(forward.x, forward.z)
                    } else {
                        vel = .zero
                    }
                }
                rig.simdOrientation = orientation
            }
        }
    }
}

// MARK: - Procedural Studio HDRI Environment (cached once)

@MainActor
private final class StudioLightingCache {
    static let shared = StudioLightingCache()
    lazy var hdri: CGImage = Self.makeStudioHDRI(width: 256, height: 128)

    private static func makeStudioHDRI(width: Int, height: Int) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            let v = Float(y) / Float(height - 1) // 0 = zenith, 1 = nadir
            let elev = (0.5 - v) * .pi
            for x in 0..<width {
                let u = Float(x) / Float(width - 1)
                let azim = (u - 0.5) * 2 * .pi

                // Studio obsidian room gradient
                var r: Float = 0.04 + 0.06 * max(0, sin(elev))
                var g: Float = 0.045 + 0.065 * max(0, sin(elev))
                var b: Float = 0.055 + 0.08 * max(0, sin(elev))

                // 1. Overhead warm-neutral elongated softbox (sweeps smooth highlight across headband & matte cups)
                let dTop = hypot((azim - 0.35) * 0.45, elev - 0.92)
                let softbox = exp(-dTop * dTop * 4.5) * 0.92
                r += softbox * 1.0
                g += softbox * 0.97
                b += softbox * 0.93

                // 2. Crisp cool-silver silhouette rim strip (back-left)
                let dRim = hypot(azim + 2.1, (elev - 0.18) * 1.1)
                let rim = exp(-dRim * dRim * 5.2) * 0.85
                r += rim * 0.72
                g += rim * 0.85
                b += rim * 1.0

                // 3. Subtle secondary studio side-fill strip (right)
                let dFill = hypot(azim - 1.75, (elev - 0.05) * 1.3)
                let fill = exp(-dFill * dFill * 6.0) * 0.42
                r += fill * 0.95
                g += fill * 0.86
                b += fill * 0.76

                let idx = (y * width + x) * 4
                pixels[idx] = UInt8(min(255, max(0, Int(r * 255))))
                pixels[idx + 1] = UInt8(min(255, max(0, Int(g * 255))))
                pixels[idx + 2] = UInt8(min(255, max(0, Int(b * 255))))
                pixels[idx + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let data = Data(pixels) as CFData
        let provider = CGDataProvider(data: data)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )!
    }
}

// MARK: - Headphone meshes and finishes

@MainActor
private final class HeadphoneMeshLibrary {
    static let shared = HeadphoneMeshLibrary()
    private var cache: [SonyHardwareModel: SCNNode] = [:]

    private enum MaterialKind {
        case matteShell, touchDish, leatherPad, scrim, brushedMetal, stemMatte, bronzeAccent, pianoGloss, micVent
    }

    private lazy var materials: [MaterialKind: SCNMaterial] = {
        func pbr(r: CGFloat, g: CGFloat, b: CGFloat, rough: CGFloat, metal: CGFloat,
                 clearCoat: CGFloat = 0, clearRough: CGFloat = 0.25) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .physicallyBased
            m.diffuse.contents = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
            m.roughness.contents = rough
            m.metalness.contents = metal
            if clearCoat > 0 {
                m.clearCoat.contents = clearCoat
                m.clearCoatRoughness.contents = clearRough
            }
            m.isDoubleSided = false
            return m
        }
        return [
            .matteShell:   pbr(r: 0.032, g: 0.034, b: 0.038, rough: 0.62, metal: 0.02),
            .touchDish:    pbr(r: 0.023, g: 0.025, b: 0.028, rough: 0.50, metal: 0.04),
            .leatherPad:   pbr(r: 0.042, g: 0.044, b: 0.049, rough: 0.78, metal: 0.00),
            .scrim:        pbr(r: 0.014, g: 0.015, b: 0.018, rough: 0.94, metal: 0.00),
            .brushedMetal: pbr(r: 0.240, g: 0.260, b: 0.290, rough: 0.28, metal: 0.86),
            .stemMatte:    pbr(r: 0.028, g: 0.030, b: 0.034, rough: 0.46, metal: 0.14),
            .bronzeAccent: pbr(r: 0.620, g: 0.470, b: 0.300, rough: 0.28, metal: 0.86),
            .pianoGloss:   pbr(r: 0.018, g: 0.020, b: 0.024, rough: 0.08, metal: 0.04, clearCoat: 0.85, clearRough: 0.06),
            .micVent:      pbr(r: 0.008, g: 0.009, b: 0.011, rough: 0.96, metal: 0.00)
        ]
    }()

    private var bloodCache: [SonyHardwareModel: SCNNode] = [:]

    private lazy var bloodMaterials: [SCNMaterial: SCNMaterial] = {
        @MainActor func tint(_ kind: MaterialKind, _ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> (SCNMaterial, SCNMaterial) {
            let original = materials[kind]!
            let finish = original.copy() as! SCNMaterial
            finish.diffuse.contents = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            return (original, finish)
        }
        return Dictionary(uniqueKeysWithValues: [
            tint(.matteShell,   0.78, 0.020, 0.074),
            tint(.touchDish,    0.60, 0.008, 0.046),
            tint(.leatherPad,   0.39, 0.012, 0.047),
            tint(.stemMatte,    0.66, 0.012, 0.046),
            tint(.brushedMetal, 0.86, 0.150, 0.170),
            tint(.bronzeAccent, 0.92, 0.200, 0.190),
            tint(.pianoGloss,   0.69, 0.008, 0.040)
        ])
    }()

    func node(for model: SonyHardwareModel, bloodMoon: Bool) -> SCNNode {
        guard bloodMoon else { return midnightNode(for: model) }
        if let cached = bloodCache[model] { return cached.clone() }

        // Clones share geometry. Copy its material bindings once, retaining the original vertex buffers.
        let red = midnightNode(for: model)
        let finishes = bloodMaterials
        red.enumerateChildNodes { node, _ in
            guard let geometry = node.geometry, let source = geometry.firstMaterial,
                  let finish = finishes[source] else { return }
            let copy = geometry.copy() as! SCNGeometry
            copy.firstMaterial = finish
            node.geometry = copy
        }
        bloodCache[model] = red
        return red.clone()
    }

    private func midnightNode(for model: SonyHardwareModel) -> SCNNode {
        if let cached = cache[model] { return cached.clone() }
        let built: SCNNode
        switch model {
        case .wh1000xm6: built = buildXM6()
        case .wh1000xm5: built = buildXM5()
        case .wf1000xm5: built = buildWFXM5()
        case .ultWear:   built = buildULTWear()
        }
        cache[model] = built
        return built.clone()
    }

    // Smooth-normal parametric grid builder
    private func addMesh(_ parent: SCNNode, grid: [[SIMD3<Float>]], closedV: Bool,
                         material: MaterialKind, flip: Bool = false) {
        let rows = grid.count
        let cols = grid[0].count
        let count = rows * cols
        var verts = [SCNVector3](repeating: SCNVector3Zero, count: count)
        var accum = [SIMD3<Float>](repeating: .zero, count: count)
        var tris: [UInt32] = []
        tris.reserveCapacity((rows - 1) * cols * 6)

        func id(_ r: Int, _ c: Int) -> Int { r * cols + ((c % cols + cols) % cols) }

        for r in 0..<rows {
            for c in 0..<cols {
                let p = grid[r][c]
                verts[r * cols + c] = SCNVector3(CGFloat(p.x), CGFloat(p.y), CGFloat(p.z))
            }
        }

        let cLim = closedV ? cols : cols - 1
        for r in 0..<(rows - 1) {
            for c in 0..<cLim {
                let cn = closedV ? (c + 1) % cols : c + 1
                let i00 = id(r, c), i10 = id(r + 1, c), i11 = id(r + 1, cn), i01 = id(r, cn)
                let pair: [(Int, Int, Int)] = flip
                    ? [(i00, i11, i10), (i00, i01, i11)]
                    : [(i00, i10, i11), (i00, i11, i01)]
                for (a, b, d) in pair {
                    let pa = grid[a / cols][a % cols]
                    let pb = grid[b / cols][b % cols]
                    let pd = grid[d / cols][d % cols]
                    let n = simd_cross(pb - pa, pd - pa)
                    accum[a] += n; accum[b] += n; accum[d] += n
                    tris.append(UInt32(a)); tris.append(UInt32(b)); tris.append(UInt32(d))
                }
            }
        }

        let normals: [SCNVector3] = accum.map { v in
            let len = simd_length(v)
            let u = len > 1e-6 ? v / len : SIMD3<Float>(0, 1, 0)
            return SCNVector3(CGFloat(u.x), CGFloat(u.y), CGFloat(u.z))
        }

        let geom = SCNGeometry(
            sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(normals: normals)],
            elements: [SCNGeometryElement(indices: tris, primitiveType: .triangles)]
        )
        geom.materials = [materials[material]!]
        parent.addChildNode(SCNNode(geometry: geom))
    }

    // MARK: 1. Sony WH-1000XM6 (wide flat-crowned headband, collar cuffs, diagonal metallic hinge, egg cups + flat touch dish)
    private func buildXM6() -> SCNNode {
        let root = SCNNode()

        // Headband arch
        let hbSteps = 44, hbSegs = 24
        var hbGrid: [[SIMD3<Float>]] = []
        for i in 0...hbSteps {
            let u = Float(i) / Float(hbSteps)
            let ang = Float.pi - 0.24 - u * (Float.pi - 0.48)
            let rx: Float = 0.77, ry: Float = 0.80
            let cx = rx * cos(ang), cy = ry * sin(ang) + 0.16
            let tx = -rx * sin(ang), ty = ry * cos(ang)
            let tl = hypot(tx, ty)
            let nOutX = ty / tl, nOutY = -tx / tl
            let crown = sin(u * Float.pi)
            let cuffT: Float = min(Float(i), Float(hbSteps - i))
            let cuffBlend = max(0, min(1, (cuffT - 1.0) / 3.0))
            let smooth = cuffBlend * cuffBlend * (3 - 2 * cuffBlend)
            let halfZ: Float = 0.096 + (0.014 + crown * 0.090) * smooth
            let halfR: Float = 0.064 + (0.006 + crown * 0.022) * smooth
            var row: [SIMD3<Float>] = []
            for j in 0..<hbSegs {
                let a = Float(j) / Float(hbSegs) * 2 * Float.pi
                let ca = cos(a), sa = sin(a)
                let rad = ca > 0 ? halfR * (0.76 + 0.24 * (1 - crown * 0.45)) : halfR * 1.06
                row.append(SIMD3(cx + nOutX * rad * ca, cy + nOutY * rad * ca, halfZ * sa))
            }
            hbGrid.append(row)
        }
        addMesh(root, grid: hbGrid, closedV: true, material: .matteShell, flip: true)

        for side in [-1.0 as Float, 1.0] {
            // Single-post stem + signature diagonal metallic folding hinge
            func stemBand(_ specs: [(y: Float, x: Float, rx: Float, rz: Float, tilt: Float)], mat: MaterialKind) {
                let segs = 20
                var g: [[SIMD3<Float>]] = []
                for p in specs {
                    var row: [SIMD3<Float>] = []
                    for j in 0..<segs {
                        let a = Float(j) / Float(segs) * 2 * Float.pi
                        let dx = p.rx * cos(a), dz = p.rz * sin(a)
                        row.append(SIMD3(p.x + dx, p.y + dz * p.tilt * 8, dz))
                    }
                    g.append(row)
                }
                addMesh(root, grid: g, closedV: true, material: mat, flip: false)
            }
            stemBand([(0.36, side * 0.746, 0.046, 0.068, 0), (0.20, side * 0.740, 0.045, 0.067, 0.030 * side)], mat: .stemMatte)
            stemBand([(0.20, side * 0.740, 0.048, 0.071, 0.032 * side), (0.145, side * 0.735, 0.048, 0.071, 0.032 * side)], mat: .brushedMetal)
            stemBand([(0.145, side * 0.735, 0.045, 0.067, 0.030 * side), (-0.09, side * 0.692, 0.042, 0.058, 0)], mat: .stemMatte)

            // Inward-canted egg earcup transform (23 deg bottom inward tilt, 7 deg toe-in)
            let cupCenter = SIMD3<Float>(side * 0.50, -0.39, 0.01)
            let roll = side * 0.40, yaw = -side * 0.12
            let cR = cos(roll), sR = sin(roll), cY = cos(yaw), sY = sin(yaw)
            func cupPt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
                let sx = lx * side
                let rx = sx * cR - ly * sR, ry = sx * sR + ly * cR
                return cupCenter + SIMD3(rx * cY + lz * sY, ry, -rx * sY + lz * cY)
            }

            // Egg outer shell
            let uSteps = 30, vSteps = 42
            let dishRad: Float = 0.265, dishCy: Float = -0.075, dishPlane: Float = 0.262
            var cupGrid: [[SIMD3<Float>]] = []
            for iu in 0...uSteps {
                let phi = max(0.012, Float(iu) / Float(uSteps) * Float.pi * 0.56)
                var row: [SIMD3<Float>] = []
                for iv in 0..<vSteps {
                    let th = Float(iv) / Float(vSteps) * 2 * Float.pi
                    let ly = 0.515 * sin(phi) * cos(th)
                    var lz = 0.405 * sin(phi) * sin(th)
                    lz *= (1 - 0.09 * max(0, ly / 0.515))
                    var lx = 0.345 * cos(phi)
                    let dr = hypot(ly - dishCy, lz)
                    if lx > dishPlane && dr < dishRad {
                        lx = dishPlane
                    } else if lx > dishPlane - 0.045 && dr < dishRad + 0.055 {
                        let b = max(0, min(1, (dr - dishRad) / 0.055))
                        lx = dishPlane + (lx - dishPlane) * (b * b * (3 - 2 * b))
                    }
                    row.append(cupPt(lx, ly, lz))
                }
                cupGrid.append(row)
            }
            addMesh(root, grid: cupGrid, closedV: true, material: .matteShell, flip: side < 0)

            // Subtle satin flat circular touch dish flush with the planar bevel
            var dishGrid: [[SIMD3<Float>]] = []
            for r in 0...3 {
                let frac = max(0.02, Float(r) / 3.0)
                var row: [SIMD3<Float>] = []
                for iv in 0..<36 {
                    let a = Float(iv) / 36.0 * 2 * Float.pi
                    row.append(cupPt(dishPlane + 0.0012, dishCy + frac * (dishRad - 0.006) * cos(a), frac * (dishRad - 0.006) * sin(a)))
                }
                dishGrid.append(row)
            }
            addMesh(root, grid: dishGrid, closedV: true, material: .touchDish, flip: side < 0)

            // Recessed pill ANC mic vent on front-outer rim
            addMesh(root, grid: [
                [cupPt(0.186, -0.02, 0.338), cupPt(0.166, 0.055, 0.348)],
                [cupPt(0.166, -0.03, 0.360), cupPt(0.146, 0.045, 0.370)]
            ], closedV: false, material: .micVent, flip: side < 0)

            // Plush oval earpad cushion
            addOvalEarpad(root, cupPt: cupPt, side: side, majorY: 0.37, majorZ: 0.27, tubeR: 0.138, offsetX: -0.10)
        }
        return root
    }

    // MARK: 2. Sony WH-1000XM5 (slim round tubular headband, straight stepless cylinder slider, no folding hinge)
    private func buildXM5() -> SCNNode {
        let root = SCNNode()
        let hbSteps = 44, hbSegs = 22
        var hbGrid: [[SIMD3<Float>]] = []
        for i in 0...hbSteps {
            let u = Float(i) / Float(hbSteps)
            let ang = Float.pi - 0.22 - u * (Float.pi - 0.44)
            let rx: Float = 0.76, ry: Float = 0.84
            let cx = rx * cos(ang), cy = ry * sin(ang) + 0.15
            let tx = -rx * sin(ang), ty = ry * cos(ang)
            let tl = hypot(tx, ty)
            let nOutX = ty / tl, nOutY = -tx / tl
            let halfZ: Float = 0.072 + sin(u * Float.pi) * 0.024
            let halfR: Float = 0.062 + sin(u * Float.pi) * 0.012
            var row: [SIMD3<Float>] = []
            for j in 0..<hbSegs {
                let a = Float(j) / Float(hbSegs) * 2 * Float.pi
                row.append(SIMD3(cx + nOutX * halfR * cos(a), cy + nOutY * halfR * cos(a), halfZ * sin(a)))
            }
            hbGrid.append(row)
        }
        addMesh(root, grid: hbGrid, closedV: true, material: .matteShell, flip: true)

        for side in [-1.0 as Float, 1.0] {
            // Straight stepless cylindrical slider + pill stem pocket
            var rod: [[SIMD3<Float>]] = []
            for y in [0.38 as Float, -0.08] {
                var row: [SIMD3<Float>] = []
                for j in 0..<18 {
                    let a = Float(j) / 18.0 * 2 * Float.pi
                    row.append(SIMD3(side * 0.73 + 0.036 * cos(a), y, 0.044 * sin(a)))
                }
                rod.append(row)
            }
            addMesh(root, grid: rod, closedV: true, material: .stemMatte, flip: false)

            let cupCenter = SIMD3<Float>(side * 0.52, -0.38, 0.01)
            let roll = side * 0.34, yaw = -side * 0.10
            let cR = cos(roll), sR = sin(roll), cY = cos(yaw), sY = sin(yaw)
            func cupPt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
                let sx = lx * side
                let rx = sx * cR - ly * sR, ry = sx * sR + ly * cR
                return cupCenter + SIMD3(rx * cY + lz * sY, ry, -rx * sY + lz * cY)
            }

            let uSteps = 28, vSteps = 40
            var cupGrid: [[SIMD3<Float>]] = []
            for iu in 0...uSteps {
                let phi = max(0.012, Float(iu) / Float(uSteps) * Float.pi * 0.56)
                var row: [SIMD3<Float>] = []
                for iv in 0..<vSteps {
                    let th = Float(iv) / Float(vSteps) * 2 * Float.pi
                    let ly = 0.52 * sin(phi) * cos(th)
                    let lz = 0.39 * sin(phi) * sin(th)
                    let lx = min(0.285, 0.33 * cos(phi))
                    row.append(cupPt(lx, ly, lz))
                }
                cupGrid.append(row)
            }
            addMesh(root, grid: cupGrid, closedV: true, material: .matteShell, flip: side < 0)
            addOvalEarpad(root, cupPt: cupPt, side: side, majorY: 0.37, majorZ: 0.26, tubeR: 0.132, offsetX: -0.095)
        }
        return root
    }

    // MARK: 3. Sony WF-1000XM5 (dual glossy-collar + matte-dome earbuds with bronze mic grille + pill case)
    private func buildWFXM5() -> SCNNode {
        let root = SCNNode()
        for side in [-1.0 as Float, 1.0] {
            let bud = SCNNode()
            bud.position = SCNVector3(CGFloat(side * 0.48), CGFloat(0.22 + side * 0.04), 0.06)
            bud.eulerAngles = SCNVector3(0.18, CGFloat(-side * 0.36), CGFloat(side * 0.22))

            // Piano-gloss inner ergonomic body
            let body = SCNSphere(radius: 0.27)
            body.segmentCount = 36
            body.materials = [materials[.pianoGloss]!]
            let bodyNode = SCNNode(geometry: body)
            bodyNode.scale = SCNVector3(0.86, 1.12, 0.96)
            bud.addChildNode(bodyNode)

            // Matte circular touch dome on outer face
            let dome = SCNCylinder(radius: 0.21, height: 0.05)
            dome.radialSegmentCount = 32
            dome.materials = [materials[.matteShell]!]
            let domeNode = SCNNode(geometry: dome)
            domeNode.position = SCNVector3(CGFloat(side * 0.21), 0.02, 0.02)
            domeNode.eulerAngles = SCNVector3(0, 0, CGFloat(Float.pi / 2))
            bud.addChildNode(domeNode)

            // Signature champagne-bronze circular perforated mic grille
            let mic = SCNCylinder(radius: 0.062, height: 0.03)
            mic.radialSegmentCount = 24
            mic.materials = [materials[.bronzeAccent]!]
            let micNode = SCNNode(geometry: mic)
            micNode.position = SCNVector3(CGFloat(side * 0.225), -0.14, 0.09)
            micNode.eulerAngles = SCNVector3(0.35, 0, CGFloat(Float.pi / 2))
            bud.addChildNode(micNode)

            // Tapered matte foam ear tip pointing inward
            let tip = SCNCone(topRadius: 0.085, bottomRadius: 0.135, height: 0.22)
            tip.radialSegmentCount = 28
            tip.materials = [materials[.leatherPad]!]
            let tipNode = SCNNode(geometry: tip)
            tipNode.position = SCNVector3(CGFloat(-side * 0.27), -0.04, 0.04)
            tipNode.eulerAngles = SCNVector3(0, 0, CGFloat(side * Float.pi / 2))
            bud.addChildNode(tipNode)

            root.addChildNode(bud)
        }

        // Compact matte-black pill charging case underneath
        let caseBox = SCNBox(width: 0.96, height: 0.44, length: 0.46, chamferRadius: 0.18)
        caseBox.chamferSegmentCount = 12
        caseBox.materials = [materials[.matteShell]!]
        let caseNode = SCNNode(geometry: caseBox)
        caseNode.position = SCNVector3(0, -0.52, -0.08)
        root.addChildNode(caseNode)

        return root
    }

    // MARK: 4. Sony ULT WEAR / WH-ULT900N (wider contoured headband, flush wrap-around yokes, deep chamfered bass cups)
    private func buildULTWear() -> SCNNode {
        let root = SCNNode()
        let hbSteps = 44, hbSegs = 24
        var hbGrid: [[SIMD3<Float>]] = []
        for i in 0...hbSteps {
            let u = Float(i) / Float(hbSteps)
            let ang = Float.pi - 0.14 - u * (Float.pi - 0.28)
            let rx: Float = 0.80, ry: Float = 0.82
            let cx = rx * cos(ang), cy = ry * sin(ang) + 0.12
            let tx = -rx * sin(ang), ty = ry * cos(ang)
            let tl = hypot(tx, ty)
            let nOutX = ty / tl, nOutY = -tx / tl
            let halfZ: Float = 0.118 + sin(u * Float.pi) * 0.055
            let halfR: Float = 0.078 + sin(u * Float.pi) * 0.014
            var row: [SIMD3<Float>] = []
            for j in 0..<hbSegs {
                let a = Float(j) / Float(hbSegs) * 2 * Float.pi
                row.append(SIMD3(cx + nOutX * halfR * cos(a), cy + nOutY * halfR * cos(a), halfZ * sin(a)))
            }
            hbGrid.append(row)
        }
        addMesh(root, grid: hbGrid, closedV: true, material: .matteShell, flip: true)

        for side in [-1.0 as Float, 1.0] {
            // Thick flush-integrated yoke shoulder hugging the cup
            var yoke: [[SIMD3<Float>]] = []
            for s in 0...4 {
                let f = Float(s) / 4.0
                let y = 0.18 - f * 0.34
                let x = side * (0.78 - f * 0.09)
                let rx: Float = 0.068 - f * 0.014
                let rz: Float = 0.115 - f * 0.020
                var row: [SIMD3<Float>] = []
                for j in 0..<18 {
                    let a = Float(j) / 18.0 * 2 * Float.pi
                    row.append(SIMD3(x + rx * cos(a), y, rz * sin(a)))
                }
                yoke.append(row)
            }
            addMesh(root, grid: yoke, closedV: true, material: .stemMatte, flip: false)

            let cupCenter = SIMD3<Float>(side * 0.50, -0.40, 0.01)
            let roll = side * 0.42, yaw = -side * 0.10
            let cR = cos(roll), sR = sin(roll), cY = cos(yaw), sY = sin(yaw)
            func cupPt(_ lx: Float, _ ly: Float, _ lz: Float) -> SIMD3<Float> {
                let sx = lx * side
                let rx = sx * cR - ly * sR, ry = sx * sR + ly * cR
                return cupCenter + SIMD3(rx * cY + lz * sY, ry, -rx * sY + lz * cY)
            }

            // Deeper, sharper chamfered bass earcup
            let uSteps = 26, vSteps = 38
            var cupGrid: [[SIMD3<Float>]] = []
            for iu in 0...uSteps {
                let phi = max(0.012, Float(iu) / Float(uSteps) * Float.pi * 0.56)
                var row: [SIMD3<Float>] = []
                for iv in 0..<vSteps {
                    let th = Float(iv) / Float(vSteps) * 2 * Float.pi
                    let ly = 0.53 * sin(phi) * cos(th)
                    let lz = 0.42 * sin(phi) * sin(th)
                    let lx = min(0.30, 0.40 * cos(phi))
                    row.append(cupPt(lx, ly, lz))
                }
                cupGrid.append(row)
            }
            addMesh(root, grid: cupGrid, closedV: true, material: .matteShell, flip: side < 0)

            // Signature ULT button on left cup
            if side < 0 {
                let ult = SCNCapsule(capRadius: 0.024, height: 0.11)
                ult.materials = [materials[.brushedMetal]!]
                let ultNode = SCNNode(geometry: ult)
                let p = cupPt(0.18, -0.22, -0.34)
                ultNode.position = SCNVector3(CGFloat(p.x), CGFloat(p.y), CGFloat(p.z))
                ultNode.eulerAngles = SCNVector3(0.4, 0, 0.2)
                root.addChildNode(ultNode)
            }

            addOvalEarpad(root, cupPt: cupPt, side: side, majorY: 0.38, majorZ: 0.29, tubeR: 0.152, offsetX: -0.105)
        }
        return root
    }

    private func addOvalEarpad(_ parent: SCNNode, cupPt: (Float, Float, Float) -> SIMD3<Float>,
                               side: Float, majorY: Float, majorZ: Float, tubeR: Float, offsetX: Float) {
        let padMaj = 36, padMin = 18
        var padGrid: [[SIMD3<Float>]] = []
        for i in 0...padMaj {
            let th = Float(i) / Float(padMaj) * 2 * Float.pi
            let cy0 = majorY * cos(th), cz0 = majorZ * sin(th)
            let ny0 = cos(th), nz0 = sin(th)
            let nl = hypot(ny0, nz0)
            var row: [SIMD3<Float>] = []
            for j in 0..<padMin {
                let a = Float(j) / Float(padMin) * 2 * Float.pi
                row.append(cupPt(offsetX + tubeR * cos(a) * 0.92,
                                 cy0 + (ny0 / nl) * tubeR * sin(a),
                                 cz0 + (nz0 / nl) * tubeR * sin(a)))
            }
            padGrid.append(row)
        }
        // Outward-facing convex plush earpad cushion normals (flip opposite of outer cup shell)
        addMesh(parent, grid: padGrid, closedV: true, material: .leatherPad, flip: side > 0)

        var sGrid: [[SIMD3<Float>]] = []
        for r in 0...3 {
            let f = max(0.02, Float(r) / 3.0)
            var row: [SIMD3<Float>] = []
            for j in 0..<24 {
                let a = Float(j) / 24.0 * 2 * Float.pi
                row.append(cupPt(offsetX + 0.05, f * (majorY * 0.72) * cos(a), f * (majorZ * 0.68) * sin(a)))
            }
            sGrid.append(row)
        }
        addMesh(parent, grid: sGrid, closedV: true, material: .scrim, flip: side > 0)
    }
}

// MARK: - Offscreen 3D Renderer for Variant B (Native Blood pkg/ui Metal Crema)

@MainActor
private final class DirectMetalFrameSurface {
    private let queue: any MTLCommandQueue
    private let output: any MTLTexture
    private let pass = MTLRenderPassDescriptor()
    let width: Int
    let height: Int

    init?(for renderer: SCNRenderer, width: Int, height: Int) {
        guard width > 0, height > 0,
              let device = renderer.device,
              device.hasUnifiedMemory,
              let queue = renderer.commandQueue ?? device.makeCommandQueue(),
              queue.device.registryID == device.registryID,
              device.supportsTextureSampleCount(2) else { return nil }
        self.queue = queue
        self.width = width
        self.height = height
        func makeTexture(_ format: MTLPixelFormat, multisampled: Bool) -> (any MTLTexture)? {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: width, height: height, mipmapped: false
            )
            desc.storageMode = multisampled ? .private : .shared
            desc.textureType = multisampled ? .type2DMultisample : .type2D
            desc.sampleCount = multisampled ? 2 : 1
            desc.usage = multisampled ? .renderTarget : [.renderTarget, .shaderRead]
            return device.makeTexture(descriptor: desc)
        }
        guard let out = makeTexture(.rgba8Unorm_srgb, multisampled: false),
              let msaa = makeTexture(.rgba8Unorm_srgb, multisampled: true),
              let depth = makeTexture(.depth32Float, multisampled: true),
              let color = pass.colorAttachments[0] else { return nil }
        output = out
        color.texture = msaa
        color.resolveTexture = out
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        color.storeAction = .multisampleResolve
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
    }

    func matches(width: Int, height: Int) -> Bool {
        self.width == width && self.height == height
    }

    func draw(
        _ renderer: SCNRenderer,
        at time: Double,
        into dst: UnsafeMutablePointer<UInt8>,
        width: Int,
        height: Int,
        length: Int
    ) -> Bool {
        guard width == self.width, height == self.height, length >= width * height * 4,
              let cb = queue.makeCommandBuffer() else { return false }
        SCNTransaction.flush()
        renderer.render(
            atTime: time,
            viewport: CGRect(x: 0, y: 0, width: width, height: height),
            commandBuffer: cb,
            passDescriptor: pass
        )
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed, cb.error == nil else { return false }
        output.getBytes(dst, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return true
    }
}

/// Reuses `HeadphoneMeshLibrary`, `StudioLightingCache`, and `SpinDriver` to render straight-alpha
/// sRGB RGBA8 frames directly into Blood's pixel buffer for `ui.Window.upload_image`/`replace_image`.
@MainActor
package final class OffscreenHeadphoneRenderer {
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private let renderer: SCNRenderer
    private var directSurface: DirectMetalFrameSurface?
    private let scene = SCNScene()
    private let rig = SCNNode()
    private let rimLightNode = SCNNode()
    private let fillLightNode = SCNNode()
    private let driver = SpinDriver()
    private var currentHardware: SonyHardwareModel?
    private var currentMode: XM6Mode?
    private var bloodMoon = false
    private var modelNode: SCNNode?
    private var renderTime: TimeInterval = 0
    package var preferDirectMetalForTesting = true
    package var forceDirectCreationFailureForTesting = false
    package var forceDirectDrawFailureForTesting = false
    package private(set) var lastRenderUsedDirectMetalForTesting = false
    package private(set) var directSurfaceCreationCountForTesting = 0

    package init() {
        renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.autoenablesDefaultLighting = false

        scene.background.contents = NSColor.clear
        scene.lightingEnvironment.contents = StudioLightingCache.shared.hdri
        scene.lightingEnvironment.intensity = 0.58

        let camera = SCNCamera()
        camera.fieldOfView = 32
        camera.zNear = 0.1
        camera.zFar = 20
        camera.wantsHDR = true
        camera.wantsExposureAdaptation = false
        camera.exposureOffset = -0.35
        camera.bloomIntensity = 0.0
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.02, 3.65)
        scene.rootNode.addChildNode(cameraNode)

        let key = SCNLight()
        key.type = .directional
        key.intensity = 420
        key.color = NSColor(srgbRed: 1.0, green: 0.98, blue: 0.95, alpha: 1)
        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.72, 0.58, 0)
        scene.rootNode.addChildNode(keyNode)

        let rim = SCNLight()
        rim.type = .directional
        rim.intensity = 340
        rim.color = NSColor(srgbRed: 0.72, green: 0.84, blue: 1.0, alpha: 1)
        rimLightNode.light = rim
        rimLightNode.eulerAngles = SCNVector3(-0.35, -2.35, 0)
        scene.rootNode.addChildNode(rimLightNode)

        let fill = SCNLight()
        fill.type = .directional
        fill.intensity = 135
        fill.color = NSColor(srgbRed: 0.84, green: 0.80, blue: 0.76, alpha: 1)
        fillLightNode.light = fill
        fillLightNode.eulerAngles = SCNVector3(0.55, -0.78, 0)
        scene.rootNode.addChildNode(fillLightNode)

        rig.eulerAngles = SCNVector3(0.14, 0.56, 0)
        scene.rootNode.addChildNode(rig)

        renderer.scene = scene
        renderer.pointOfView = cameraNode
        driver.attach(rig: rig)
        driver.setAutoSpin(!NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    package func configure(hardware: SonyHardwareModel, noiseMode: XM6Mode?, bloodMoon: Bool) {
        let hardwareChanged = currentHardware != hardware
        if hardwareChanged || self.bloodMoon != bloodMoon {
            currentHardware = hardware
            modelNode?.removeFromParentNode()
            let next = HeadphoneMeshLibrary.shared.node(for: hardware, bloodMoon: bloodMoon)
            rig.addChildNode(next)
            modelNode = next
            if hardwareChanged { driver.resetPose() }
        }
        if currentMode != noiseMode || self.bloodMoon != bloodMoon {
            self.bloodMoon = bloodMoon
            currentMode = noiseMode
            applyLightingTint(for: noiseMode)
        }
    }

    private func applyLightingTint(for mode: XM6Mode?) {
        if bloodMoon {
            rimLightNode.light?.color = NSColor(srgbRed: 1, green: 0.085, blue: 0.16, alpha: 1)
            rimLightNode.light?.intensity = mode == .cancel ? 840 : (mode == .ambient ? 640 : 480)
            return
        }
        switch mode {
        case .cancel:
            rimLightNode.light?.color = NSColor(srgbRed: 0.96, green: 0.90, blue: 0.80, alpha: 1)
            rimLightNode.light?.intensity = 370
        case .ambient:
            rimLightNode.light?.color = NSColor(srgbRed: 1.0, green: 0.84, blue: 0.64, alpha: 1)
            rimLightNode.light?.intensity = 360
        case .off, nil:
            rimLightNode.light?.color = NSColor(srgbRed: 0.86, green: 0.83, blue: 0.78, alpha: 1)
            rimLightNode.light?.intensity = 285
        }
    }

    package var isDragging: Bool { driver.isDragging }
    package var currentOrientationForTesting: simd_quatf { driver.currentOrientation }
    package var reduceMotionProvider: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    package func beginDrag() { driver.beginDrag() }

    package func drag(dx: Float, dy: Float, shift: Bool) {
        if shift {
            driver.drag(rx: 0, ry: 0, rz: (dx - dy) * 0.016)
        } else {
            driver.drag(rx: dy * 0.016, ry: dx * 0.016, rz: 0)
        }
    }

    package func endDrag() { driver.endDrag() }
    package func resetPose() { driver.resetPose() }

    package func renderStraightRGBA(
        dt: TimeInterval,
        width: Int,
        height: Int,
        into dst: UnsafeMutablePointer<UInt8>,
        byteCount: Int
    ) -> Bool {
        let needed = width * height * 4
        guard width > 0, height > 0, byteCount >= needed else { return false }
        return autoreleasepool {
            driver.setAutoSpin(!reduceMotionProvider())
            if dt.isFinite, dt > 0 {
                renderTime += min(dt, 1.0)
                driver.renderer(renderer, updateAtTime: renderTime)
            }
            var renderedDirect = false
            if preferDirectMetalForTesting {
                if let surface = directSurface, !surface.matches(width: width, height: height) {
                    directSurface = nil
                }
                if directSurface == nil && !forceDirectCreationFailureForTesting {
                    if let created = DirectMetalFrameSurface(for: renderer, width: width, height: height) {
                        directSurface = created
                        directSurfaceCreationCountForTesting += 1
                    }
                }
                if !forceDirectDrawFailureForTesting,
                   let surface = directSurface,
                   surface.draw(
                       renderer,
                       at: renderTime,
                       into: dst,
                       width: width,
                       height: height,
                       length: byteCount
                   ) {
                    renderedDirect = true
                } else if directSurface != nil {
                    // Drop a failed surface so a broken GPU resource is not reused on the next tick.
                    directSurface = nil
                }
            }
            lastRenderUsedDirectMetalForTesting = renderedDirect
            if !renderedDirect {
                guard renderSnapshotPremultiplied(width: width, height: height, into: dst) else { return false }
            }
            Self.unpremultiplyStraightRGBA(dst, byteCount: needed)
            return true
        }
    }

    /// Renders the stock `SCNRenderer.snapshot` + `CGContext` baseline at the current `renderTime`
    /// without advancing `driver`, used to verify same-scene sRGB parity against direct Metal.
    package func renderSnapshotBaselineForTesting(
        width: Int,
        height: Int,
        into dst: UnsafeMutablePointer<UInt8>,
        byteCount: Int
    ) -> Bool {
        let needed = width * height * 4
        guard width > 0, height > 0, byteCount >= needed else { return false }
        return autoreleasepool {
            guard renderSnapshotPremultiplied(width: width, height: height, into: dst) else { return false }
            Self.unpremultiplyStraightRGBA(dst, byteCount: needed)
            return true
        }
    }

    private func renderSnapshotPremultiplied(
        width: Int,
        height: Int,
        into dst: UnsafeMutablePointer<UInt8>
    ) -> Bool {
        let image = renderer.snapshot(
            atTime: renderTime,
            with: CGSize(width: width, height: height),
            antialiasingMode: .multisampling2X
        )
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cs = Self.srgbSpace,
              let ctx = CGContext(
                  data: dst,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return false }

        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    private static func unpremultiplyStraightRGBA(_ dst: UnsafeMutablePointer<UInt8>, byteCount needed: Int) {
        // Un-premultiply into straight-alpha sRGB RGBA8 expected by Blood ui.Window.upload_image.
        var i = 0
        while i < needed {
            let a = Int(dst[i + 3])
            if a > 0 && a < 255 {
                dst[i] = UInt8(min(255, (Int(dst[i]) * 255 + a / 2) / a))
                dst[i + 1] = UInt8(min(255, (Int(dst[i + 1]) * 255 + a / 2) / a))
                dst[i + 2] = UInt8(min(255, (Int(dst[i + 2]) * 255 + a / 2) / a))
            }
            i += 4
        }
    }
}
