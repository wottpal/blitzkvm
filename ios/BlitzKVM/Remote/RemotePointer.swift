import JetKVMCore
import QuartzCore
import RemoteControlKit
import UIKit

/// The remote pointer and the zoomed picture, as fingers steer them. Owns
/// where the pointer is: the app sends absolute positions, so it knows, up
/// to 80 ms before the picture shows it.
@MainActor
final class RemotePointer {
    /// A frame for the engine; false when it can't be sent now.
    var send: (Data) -> Void = { _ in }
    /// Input goes out (keeps the picture fresh and the session awake).
    var onInput: () -> Void = {}
    /// The one-shot modifiers end with a click.
    var onClick: () -> Void = {}
    var onSwipe: (TouchInterpreter.Direction) -> Void = { _ in }
    /// A gesture was used (its hint is no longer needed).
    var onGesture: (GestureHint) -> Void = { _ in }
    /// The picture became larger than its place, or whole again.
    var onZoom: (Bool) -> Void = { _ in } { didSet { onZoom(wasZoomed) } }
    /// The picture or the pointer moved: draw them.
    var onChange: () -> Void = {}
    /// Whether anything may be sent.
    var isLive = false {
        didSet {
            guard isLive != oldValue else { return }
            epoch += 1
            if !isLive { dropEverything() }
        }
    }
    /// Counts what ends every touch: a session that began or ended, another
    /// kind of pointer. Fingers that were down before must come down again.
    private(set) var epoch = 0

    private(set) var viewport = Viewport()
    /// Fingers, a glide or an animation move the picture.
    private(set) var isMoving = false
    /// 0...1 on each axis: it survives a change of the remote's resolution.
    private(set) var position = CGPoint(x: 0.5, y: 0.5)
    /// Until when the ring at the pointer shows.
    private(set) var ringUntil: CFTimeInterval = 0
    /// Where a held finger can be lifted for a right click, in the view.
    private(set) var armedAt: CGPoint?
    private(set) var isDragging = false

    var speed: CGFloat = 1 { didSet { motion.speed = speed } }
    var naturalScrolling = true
    /// The picture's scale while typing, as the fingers left it once.
    var typingScale: CGFloat?
    var onTypingScale: (CGFloat) -> Void = { _ in }
    /// Sends movements instead of positions, for a BIOS or a game that
    /// ignores absolute pointers.
    var relative = false {
        willSet { if newValue != relative { releaseAll() } } // through the mouse it was pressed with
        didSet { if relative != oldValue { epoch += 1 } }
    }
    /// How long the picture lags behind, for the ring.
    var latency: CFTimeInterval = 0.08

    private var motion = PointerMotion()
    private var scroll = ScrollAccumulator()
    private var buttons: UInt8 = 0
    private var gestureStart = CGPoint(x: 0.5, y: 0.5)
    private var pendingRelease: (button: PointerButton, task: Task<Void, Never>)?
    private var glide: Glide?
    private var animation: (from: CGRect, start: CFTimeInterval)?
    private var settle: Task<Void, Never>?
    private var dragPoint: CGPoint?
    private lazy var link = FrameLink { [weak self] dt in self?.step(dt) ?? false }
    private let haptics = Haptics()

    var remotePoint: CGPoint {
        CGPoint(x: position.x * max(viewport.content.width - 1, 0), y: position.y * max(viewport.content.height - 1, 0))
    }
    var pointerInView: CGPoint { viewport.view(remotePoint) }

    /// Where the picture is drawn now, animations included.
    var shownRect: CGRect {
        guard let animation else { return viewport.rect }
        let t = progress(animation.start), a = animation.from, b = viewport.rect
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
        return CGRect(x: mix(a.minX, b.minX), y: mix(a.minY, b.minY), width: mix(a.width, b.width), height: mix(a.height, b.height))
    }

    // MARK: The picture

    func setContent(_ size: CGSize) {
        guard size != viewport.content else { return }
        viewport.setContent(size)
        changed(moving: false)
    }

    /// The picture's place. While `typing`, a picture that was whole fills
    /// it around the pointer, where the text goes: whole again afterwards,
    /// unless the fingers zoomed meanwhile.
    func setStage(_ frame: CGRect, typing: Bool, animated: Bool) {
        guard frame != viewport.frame || typing != isTyping, frame.width > 0, frame.height > 0 else { return }
        let begins = typing && !isTyping && viewport.isFit, ends = !typing && filledForTyping
        isTyping = typing
        if ends { filledForTyping = false }
        animate(animated && viewport.frame != .zero) { v in
            v.setFrame(frame, keeping: remotePoint)
            // Again for each size on the way: iOS tells its keyboard's height
            // only after the space has begun to change.
            if begins || typing && filledForTyping, v.fillScale > v.fitScale * 1.2 {
                filledForTyping = true
                v.focus(on: remotePoint, scale: typingScale ?? max(v.fillScale, readingScale(v)))
            } else if ends {
                v.showAll()
            }
        }
    }

    /// Between the whole screen and one where text can be read.
    func toggleZoom() {
        filledForTyping = false
        animate(true) { v in
            if v.isFit {
                v.focus(on: remotePoint, scale: readableScale)
            } else {
                v.showAll()
            }
        }
    }

    /// Text of the usual size on a computer about as large as a caption.
    private var readableScale: CGFloat { max(viewport.fitScale * 1.8, 0.62) }

    /// Text as large as leaves a window's width and a good half of the
    /// desktop's height in view: with the compose line open too, what's
    /// answered there can be read above it.
    private func readingScale(_ v: Viewport) -> CGFloat {
        min(v.fitScale * 2.65, 0.75, v.frame.height / max(v.content.height * 0.62, 1))
    }

    private func animate(_ animated: Bool, _ change: (inout Viewport) -> Void) {
        let from = shownRect
        glide = nil
        var next = viewport // `change` may read the current one
        change(&next)
        viewport = next
        guard animated, !UIAccessibility.isReduceMotionEnabled, from != viewport.rect else {
            animation = nil
            return changed(moving: false)
        }
        animation = (from, CACurrentMediaTime())
        changed(moving: true)
        link.start()
    }

    /// A critically damped spring that has arrived after 0.4 s.
    private func progress(_ start: CFTimeInterval) -> CGFloat {
        let x = 14 * CGFloat(CACurrentMediaTime() - start)
        return x > 6.5 ? 1 : 1 - (1 + x) * exp(-x)
    }

    private func changed(moving: Bool) {
        settle?.cancel()
        isMoving = moving
        if wasZoomed == viewport.isFit {
            wasZoomed.toggle()
            onZoom(wasZoomed)
        }
        onChange()
        guard moving else { return }
        // Sharp again once it rests.
        settle = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, let self, self.animation == nil, self.glide == nil else { return }
            self.isMoving = false
            self.onChange()
        }
    }

    // MARK: Touch

    /// What the fingers on the picture or on the trackpad did. `onPicture`:
    /// their points lie on the picture.
    func handle(_ events: [TouchInterpreter.Event], onPicture: Bool) {
        for event in events { handle(event, onPicture: onPicture) }
    }

    private func handle(_ event: TouchInterpreter.Event, onPicture: Bool) {
        if !isLive {
            // The last picture can still be looked at, nothing else.
            switch event {
            case .touched, .zoom, .pan, .viewportEnded: break
            default: return
            }
        }
        switch event {
        case .move: onGesture(.move)
        case .click(.left): onGesture(.tap)
        case .armed: onGesture(.hold)
        case .scroll: onGesture(.scroll)
        default: break
        }
        switch event {
        case .touched:
            glide = nil
            motion.begin()
            scroll.reset()
            gestureStart = position
            haptics.prepare()
        case .move(let travel, let speed):
            move(travel, speed)
        case .moveTo(let point):
            dragPoint = isDragging ? point : nil
            place(viewport.remote(at: point))
            if isDragging { link.start() }
        case .press(let button):
            isDragging = true
            haptics.press()
            set(button, down: true)
        case .release(let button):
            isDragging = false
            dragPoint = nil
            haptics.release()
            set(button, down: false)
            onClick()
        case .click(let button):
            // A tap's wobble moved the pointer: back to where it was.
            if !lastWasPlaced { position = gestureStart }
            click(button)
        case .armed(let point):
            armedAt = point ?? pointerInView
            showRing()
            haptics.arm()
            onChange()
        case .disarmed:
            armedAt = nil
            onChange()
        case .scroll(let travel, let point):
            if let point, !isScrolling { place(viewport.remote(at: point)) }
            isScrolling = true
            scroll(travel)
        case .zoom(let factor, let point):
            let wasFit = viewport.isFit
            filledForTyping = false
            zoomed = true
            viewport.zoom(by: factor, at: onPicture ? point : pointerInView, rubber: true)
            if viewport.isFit != wasFit, viewport.isFit { haptics.tick() }
            changed(moving: true)
        case .pan(let travel):
            guard onPicture else { return }
            viewport.pan(by: travel, rubber: true)
            changed(moving: true)
        case .viewportEnded(let velocity):
            let from = viewport.rect
            var settled = viewport
            settled.settle()
            if isTyping, zoomed, !settled.isFit {
                typingScale = settled.scale
                onTypingScale(settled.scale)
            }
            zoomed = false
            if settled.rect != from {
                animate(true) { $0.settle() }
            } else if onPicture, let g = Glide(velocity: velocity), !UIAccessibility.isReduceMotionEnabled {
                glide = g
                link.start()
            }
        case .swipe(let direction):
            onSwipe(direction)
        }
        if case .moveTo = event { lastWasPlaced = true } else { lastWasPlaced = false }
        if case .scroll = event {} else { isScrolling = false }
    }

    private var isTyping = false
    /// The gesture under way changed the scale.
    private var zoomed = false
    private var filledForTyping = false
    private var lastWasPlaced = false
    private var wasZoomed = false
    private var isScrolling = false

    private func move(_ travel: CGSize, _ fingerSpeed: CGFloat) {
        let d = motion.pixels(travel, fingerSpeed: fingerSpeed, scale: viewport.scale)
        guard d != .zero else { return }
        if relative {
            guard isLive else { return }
            onInput()
            send(EngineProtocol.relativePointer(dx: Int16(clamping: Int(d.width)), dy: Int16(clamping: Int(d.height)), buttons: buttons))
            return
        }
        let p = remotePoint
        place(CGPoint(x: p.x + d.width, y: p.y + d.height))
        follow()
    }

    /// Keeps the pointer in the inner part of a zoomed picture.
    private func follow() {
        guard !viewport.isFit else { return }
        let before = viewport
        viewport.reveal(remotePoint, margin: min(viewport.frame.width, viewport.frame.height) * 0.22)
        if viewport != before { changed(moving: true) }
    }

    private func place(_ remote: CGPoint) {
        guard viewport.content.width > 0 else { return }
        let p = viewport.clampToContent(remote)
        position = CGPoint(x: p.x / max(viewport.content.width - 1, 1), y: p.y / max(viewport.content.height - 1, 1))
        report()
        showRing()
        onChange()
    }

    private func showRing() { ringUntil = CACurrentMediaTime() + max(0.15, latency + 0.07) }

    /// Position and buttons in one report, so a click can't land where the
    /// pointer was before.
    private func report() {
        guard isLive else { return }
        onInput()
        if relative {
            send(EngineProtocol.relativePointer(dx: 0, dy: 0, buttons: buttons))
        } else {
            send(EngineProtocol.absolutePointer(x: Int32((position.x * 32767).rounded()), y: Int32((position.y * 32767).rounded()), buttons: buttons))
        }
    }

    // MARK: Buttons

    private func set(_ button: PointerButton, down: Bool) {
        flushRelease()
        if down { buttons |= button.rawValue } else { buttons &= ~button.rawValue }
        report()
    }

    /// Presses now and releases 40 ms later, without holding up what comes
    /// next.
    func click(_ button: PointerButton) {
        guard isLive else { return }
        haptics.click()
        report() // an interface that reacts to hovering sees the pointer first
        set(button, down: true)
        showRing()
        onChange()
        pendingRelease = (button, Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(40))
            if !Task.isCancelled { self?.flushRelease() }
        })
    }

    private func flushRelease() {
        guard let pending = pendingRelease else { return }
        pendingRelease = nil
        pending.task.cancel()
        buttons &= ~pending.button.rawValue
        report()
        onClick()
    }

    /// The trackpad's own buttons: down as long as a finger is on them.
    func button(_ button: PointerButton, down: Bool) {
        guard isLive else { return }
        if down { haptics.press() } else { haptics.release() }
        set(button, down: down)
        showRing()
        onChange()
        if !down { onClick() }
    }

    /// The control for this button went away: up, if it was down.
    func letGo(_ button: PointerButton) {
        guard isLive, buttons & button.rawValue != 0 else { return }
        self.button(button, down: false)
    }

    // MARK: Scrolling

    private func scroll(_ travel: CGSize) {
        guard isLive else { return }
        // The picture follows the fingers, as on the iPhone. A stroke on a
        // phone is short: it counts for more than on a Mac's trackpad.
        let sign: Double = naturalScrolling ? 1.6 : -1.6
        let notches = scroll.add(deltaX: -Double(travel.width) * sign, deltaY: Double(travel.height) * sign, precise: true, at: CACurrentMediaTime())
        guard notches.x != 0 || notches.y != 0 else { return }
        onInput()
        send(EngineProtocol.wheel(y: notches.y, x: notches.x))
    }

    // MARK: Hardware mouse

    func hover(at point: CGPoint) {
        guard viewport.contains(point) else { return }
        place(viewport.remote(at: point))
        ringUntil = 0 // iOS shows a pointer of its own
    }

    func wheel(_ travel: CGSize) { scroll(travel) }

    // MARK: Frames

    private func step(_ dt: CFTimeInterval) -> Bool {
        var busy = false
        if let a = animation {
            if progress(a.start) >= 1 { animation = nil } else { busy = true }
            changed(moving: true)
        }
        if var g = glide {
            if let d = g.step(CGFloat(dt)) {
                let before = viewport
                viewport.pan(by: d)
                glide = viewport == before ? nil : g
                busy = glide != nil
                changed(moving: true)
            } else {
                glide = nil
            }
        }
        if let p = dragPoint, isDragging, !viewport.isFit { busy = autoPan(p, dt) || busy }
        return busy || (isDragging && dragPoint != nil)
    }

    /// Dragging at the edge of a zoomed picture brings more of it.
    private func autoPan(_ p: CGPoint, _ dt: CFTimeInterval) -> Bool {
        let zone: CGFloat = 36, f = viewport.frame
        func push(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
            v < lo + zone ? (lo + zone - v) / zone : v > hi - zone ? -(v - hi + zone) / zone : 0
        }
        let d = CGSize(width: min(max(push(p.x, f.minX, f.maxX), -1), 1), height: min(max(push(p.y, f.minY, f.maxY), -1), 1))
        guard d != .zero else { return false }
        let before = viewport
        viewport.pan(by: CGSize(width: d.width * 600 * CGFloat(dt), height: d.height * 600 * CGFloat(dt)))
        guard viewport != before else { return false }
        changed(moving: true)
        place(viewport.remote(at: p))
        return true
    }

    /// The session ended or paused: nothing stays pressed.
    private func dropEverything() {
        pendingRelease?.task.cancel()
        pendingRelease = nil
        buttons = 0
        isDragging = false
        dragPoint = nil
        armedAt = nil
        onChange()
    }

    /// The session is over: nothing holds on to its view any more.
    func tearDown() {
        glide = nil
        animation = nil
        settle?.cancel()
        send = { _ in }
        onInput = {}
        onClick = {}
        onSwipe = { _ in }
        onGesture = { _ in }
        onTypingScale = { _ in }
        onZoom = { _ in }
        onChange = {}
    }

    /// Releases the buttons on the remote (leaving the app).
    func releaseAll() {
        flushRelease()
        if buttons != 0 {
            buttons = 0
            report()
        }
        dropEverything()
    }
}

/// Calls back on every frame while there is something to move.
@MainActor
final class FrameLink: NSObject {
    private let step: (CFTimeInterval) -> Bool
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0

    init(_ step: @escaping (CFTimeInterval) -> Bool) { self.step = step }

    func start() {
        guard link == nil else { return }
        last = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = min(now - last, 0.05)
        last = now
        if !step(dt) {
            link?.invalidate()
            link = nil
        }
    }
}

/// What the fingers feel, at the moments that can't be seen under them.
@MainActor
final class Haptics {
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private let medium = UIImpactFeedbackGenerator(style: .medium)
    private let selection = UISelectionFeedbackGenerator()

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "haptics") }
    }

    func prepare() { if Self.enabled { light.prepare(); medium.prepare() } }
    func click() { if Self.enabled { light.impactOccurred(intensity: 0.7) } }
    func press() { if Self.enabled { rigid.impactOccurred() } }
    func release() { if Self.enabled { light.impactOccurred(intensity: 0.5) } }
    func arm() { if Self.enabled { medium.impactOccurred() } }
    func tick() { if Self.enabled { selection.selectionChanged() } }
}

/// The gestures the trackpad explains until each has been used.
enum GestureHint: String, CaseIterable, Identifiable {
    case move, tap, hold, scroll

    var id: String { rawValue }
    var text: String {
        switch self {
        case .move: "Slide to move the pointer"
        case .tap: "Tap to click"
        case .hold: "Hold for a right click, hold and slide to drag"
        case .scroll: "Two fingers scroll, pinch zooms"
        }
    }
    /// For a strip beside the picture.
    var shortText: String {
        switch self {
        case .move: "Slide on\npicture"
        case .tap: "Tap to\nclick"
        case .hold: "Hold, then\nlift or drag"
        case .scroll: "Two fingers\nscroll"
        }
    }
    var symbol: String {
        switch self {
        case .move: "hand.point.up.left"
        case .tap: "hand.tap"
        case .hold: "hand.tap.fill"
        case .scroll: "hand.draw"
        }
    }
}
