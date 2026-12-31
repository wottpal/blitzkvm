import JetKVMCore
import RemoteControlKit
import SwiftUI
import UIKit

/// The remote screen, drawn by the Mac app's renderer, with the pointer's
/// ring and the hold's circle over it. It fills the whole session; the
/// layout says where in it the picture goes, so the keyboard coming up
/// moves the picture without rebuilding anything.
@MainActor
final class StageView: UIView {
    let video: VideoView?
    let capture = KeyCapture()
    private let pointer: RemotePointer
    private let touches: TouchSurface
    private let ring = CAShapeLayer()
    private let hold = CAShapeLayer()
    private var ringTimer: Timer?

    var mode: PointerMode {
        get { touches.mode }
        set { touches.mode = newValue }
    }

    init(pointer: RemotePointer) {
        self.pointer = pointer
        video = VideoView(frame: .zero)
        touches = TouchSurface(pointer: pointer, onPicture: true, mode: .trackpad)
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        if let video {
            video.isUserInteractionEnabled = false
            addSubview(video)
        }
        for (layer, size, width) in [(ring, 20.0, 2.0), (hold, 64.0, 3.0)] {
            layer.path = UIBezierPath(ovalIn: CGRect(x: -size / 2, y: -size / 2, width: size, height: size)).cgPath
            layer.fillColor = UIColor.white.withAlphaComponent(0.12).cgColor
            layer.strokeColor = UIColor.white.cgColor
            layer.lineWidth = width
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.7
            layer.shadowRadius = 2
            layer.shadowOffset = .zero
            layer.opacity = 0
            layer.actions = ["position": NSNull()]
            self.layer.addSublayer(layer)
        }
        addSubview(touches)
        addSubview(capture)
        pointer.onChange = { [weak self] in self?.draw() }

        touches.isAccessibilityElement = true
        touches.accessibilityLabel = "Remote screen"
        touches.accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        video?.frame = bounds
        touches.frame = pointer.viewport.frame
        draw()
    }

    func setStage(_ frame: CGRect, typing: Bool, animated: Bool) {
        pointer.setStage(frame, typing: typing, animated: animated)
        touches.frame = frame
    }

    private func draw() {
        let scale = traitCollection.displayScale, r = pointer.shownRect
        // Whole pixels, so text stays as sharp as it was sent.
        let x = (r.minX * scale).rounded(), y = (r.minY * scale).rounded()
        video?.setViewport(VideoLayout(x: x, y: y, width: (r.width * scale).rounded(), height: (r.height * scale).rounded(), nearest: false),
                           moving: pointer.isMoving)
        touches.canPan = !pointer.viewport.isFit

        ring.position = pointer.pointerInView
        let left = pointer.ringUntil - CACurrentMediaTime()
        let visible = (left > 0 || pointer.isDragging) && !pointer.relative && pointer.viewport.frame.insetBy(dx: -4, dy: -4).contains(ring.position)
        set(ring, visible: visible)
        ringTimer?.invalidate()
        if visible && !pointer.isDragging {
            ringTimer = .scheduledTimer(withTimeInterval: left, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.draw() } }
        }
        if let p = pointer.armedAt { hold.position = p }
        set(hold, visible: pointer.armedAt != nil)
    }

    private func set(_ layer: CALayer, visible: Bool) {
        let opacity: Float = visible ? 1 : 0
        guard layer.opacity != opacity else { return }
        CATransaction.begin()
        CATransaction.setAnimationDuration(visible ? 0.05 : 0.2)
        layer.opacity = opacity
        CATransaction.commit()
    }

    /// A small picture of the remote screen for the list, too small to read.
    func thumbnail() async -> UIImage? {
        guard let video, let size = video.currentVideoSize, size.width > 0 else { return nil }
        let width = 480, height = Int((480 * size.height / size.width).rounded())
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: video.renderWhole(width: width, height: height).flatMap { Self.image($0, width, height) })
            }
        }
    }

    private nonisolated static func image(_ packed: [UInt32], _ w: Int, _ h: Int) -> UIImage? {
        // bgr10a2: blue in bits 0-9, green 10-19, red 20-29.
        let bytes = packed.withUnsafeBufferPointer { p in
            Data(p.flatMap { v -> [UInt8] in [UInt8((v >> 22) & 0xFF), UInt8((v >> 12) & 0xFF), UInt8((v >> 2) & 0xFF), 255] })
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Hands raw touches to the state machine: on the picture, and on the
/// trackpad below it.
@MainActor
final class TouchSurface: UIView, UIPointerInteractionDelegate {
    private let pointer: RemotePointer
    private let onPicture: Bool
    private var interpreter: TouchInterpreter
    private var ids: [UITouch: Int] = [:]
    private var nextID = 0
    private var timer: Timer?
    /// The pointer's epoch these fingers came down in.
    private var epoch = 0
    /// Fingers came down or all went up (the trackpad lights up).
    var onActive: (Bool) -> Void = { _ in }

    var mode: PointerMode {
        get { interpreter.mode }
        set { pointer.handle(interpreter.setMode(newValue), onPicture: onPicture) }
    }
    var canPan: Bool {
        get { interpreter.canPan }
        set { interpreter.canPan = newValue }
    }

    init(pointer: RemotePointer, onPicture: Bool, mode: PointerMode) {
        self.pointer = pointer
        self.onPicture = onPicture
        interpreter = TouchInterpreter(mode: mode)
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        if onPicture {
            addInteraction(UIPointerInteraction(delegate: self))
            addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(hover)))
            let wheel = UIPanGestureRecognizer(target: self, action: #selector(scrollWheel))
            wheel.allowedScrollTypesMask = .all
            wheel.allowedTouchTypes = []
            addGestureRecognizer(wheel)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The picture's points count in the whole session's coordinates.
    private func point(_ touch: UITouch) -> CGPoint { touch.location(in: onPicture ? superview : self) }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if ids.isEmpty {
            onActive(true)
            epoch = pointer.epoch
        }
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            ids[touch] = nextID
            guard !isStale() else { continue }
            pointer.handle(interpreter.began(nextID, at: point(touch), time: touch.timestamp), onPicture: onPicture)
            nextID += 1
        }
        schedule()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !isStale() else { return }
        let points = Dictionary(uniqueKeysWithValues: touches.compactMap { t in ids[t].map { ($0, point(t)) } })
        pointer.handle(interpreter.moved(points, time: event?.timestamp ?? CACurrentMediaTime()), onPicture: onPicture)
        schedule()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let id = ids.removeValue(forKey: touch), !isStale() else { continue }
            pointer.handle(interpreter.ended(id, at: point(touch), time: touch.timestamp), onPicture: onPicture)
        }
        if ids.isEmpty { onActive(false) }
        schedule()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        ids.removeAll()
        pointer.handle(interpreter.cancelled(), onPicture: onPicture)
        onActive(false)
        schedule()
    }

    /// Fingers from before the session changed do nothing more: what they
    /// began must not go on in the next one.
    private func isStale() -> Bool {
        guard epoch != pointer.epoch else { return false }
        timer?.invalidate()
        // Only ends things: a button goes up, a stretched picture settles.
        pointer.handle(interpreter.cancelled(), onPicture: onPicture)
        return true
    }

    private func schedule() {
        timer?.invalidate()
        guard let deadline = interpreter.deadline else { return }
        // Touch timestamps count from boot, as CACurrentMediaTime does.
        let timer = Timer(timeInterval: max(deadline - CACurrentMediaTime(), 0), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isStale() else { return }
                self.pointer.handle(self.interpreter.tick(CACurrentMediaTime() + 0.001), onPicture: self.onPicture)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        if g.state == .began || g.state == .changed { pointer.hover(at: g.location(in: superview)) }
    }

    @objc private func scrollWheel(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        pointer.wheel(CGSize(width: t.x, height: t.y))
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { nil }
}

struct Stage: UIViewRepresentable {
    let view: StageView
    let frame: CGRect
    let mode: PointerMode
    /// iOS's keyboard is up.
    let typing: Bool

    func makeUIView(context: Context) -> StageView { view }

    func updateUIView(_ view: StageView, context: Context) {
        view.mode = mode
        view.setStage(frame, typing: typing, animated: view.window != nil)
    }
}

struct Trackpad: UIViewRepresentable {
    let pointer: RemotePointer
    @Binding var active: Bool

    func makeUIView(context: Context) -> TouchSurface {
        let surface = TouchSurface(pointer: pointer, onPicture: false, mode: .trackpad)
        surface.isAccessibilityElement = true
        surface.accessibilityLabel = "Trackpad"
        surface.accessibilityTraits = .allowsDirectInteraction
        surface.onActive = { on in active = on }
        return surface
    }

    func updateUIView(_ view: TouchSurface, context: Context) {}
}
