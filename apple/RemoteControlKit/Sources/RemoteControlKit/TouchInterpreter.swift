import CoreGraphics
import Foundation

/// How touches on the remote screen steer the remote pointer.
public enum PointerMode: String, CaseIterable, Codable, Sendable {
    /// The screen is a trackpad: fingers move the pointer from where it is.
    case trackpad
    /// The pointer goes where a finger touches, as in an iPhone app.
    case direct
}

public enum PointerButton: UInt8, Sendable {
    case left = 1, right = 2, middle = 4
}

/// Turns raw touches into what the remote pointer and the picture do. One
/// state machine over all fingers, not a stack of gesture recognizers: those
/// wait for one another to fail, which delays the pointer's first movement
/// by up to half a second.
///
/// - Nothing is pressed until it's clear what the fingers do, so a gesture
///   with two fingers never starts with a stray click.
/// - A gesture is decided once and kept until every finger is up.
/// - Whatever ends a drag (a lifted finger, a cancelled touch) releases the
///   button.
///
/// The caller passes times on one clock, and calls `tick` at `deadline`.
public struct TouchInterpreter: Sendable {
    public enum Event: Equatable, Sendable {
        /// A finger came down (stops a glide).
        case touched
        /// Moves the pointer by this many points of finger travel, made at
        /// this speed (points per second).
        case move(by: CGSize, speed: CGFloat)
        /// Puts the pointer under a point of the view.
        case moveTo(CGPoint)
        case press(PointerButton)
        case release(PointerButton)
        /// In trackpad mode, where the pointer was when the first finger
        /// came down: a tap's own wobble doesn't count.
        case click(PointerButton)
        /// The finger held still long enough: lifting it now is a right
        /// click, moving it a drag. At a point of the view in direct mode.
        case armed(at: CGPoint?)
        case disarmed
        /// Scrolls by finger travel; direct mode names where it began.
        case scroll(by: CGSize, from: CGPoint?)
        case zoom(by: CGFloat, at: CGPoint)
        case pan(by: CGSize)
        /// The fingers let go of the picture, moving at this speed.
        case viewportEnded(velocity: CGSize)
        /// Three fingers together.
        case swipe(Direction)
    }

    public enum Direction: Sendable { case up, down, left, right }

    /// Distances in points, times in seconds.
    public struct Tuning: Sendable {
        /// A finger that moved this far no longer taps.
        public var tapSlop: CGFloat = 10
        public var tapTime = 0.3
        /// The pointer follows from here on, the first points included. A
        /// short touch that stays within `tapSlop` is a tap all the same.
        public var moveSlop: CGFloat = 4
        /// Direct mode: a finger that moved this far scrolls.
        public var scrollSlop: CGFloat = 10
        public var holdTime = 0.35
        /// An armed finger that moves this far drags.
        public var dragSlop: CGFloat = 4
        /// More fingers belong to a gesture only this soon after the first.
        public var joinTime = 0.15
        /// Two fingers are a pinch or a scroll once either passes this ...
        public var twoFingerSlop: CGFloat = 8
        /// ... a pinch when their distance changed this much more than
        /// their middle moved.
        public var pinchBias: CGFloat = 1.5
        public var swipe: CGFloat = 40
        /// Direct mode: a second tap this soon and this near clicks where
        /// the first did.
        public var doubleTapTime = 0.5
        public var doubleTapSlop: CGFloat = 24

        public init() {}
    }

    private enum State: Equatable {
        case idle
        /// Fingers are down, and nothing is decided.
        case possible
        case moving
        /// Held still: a right click or a drag.
        case armed
        case dragging
        case scrolling
        case viewport
        /// Decided or cancelled: nothing more until all fingers are up.
        case done
    }

    private struct Finger {
        var start: CGPoint
        var now: CGPoint
        var order: Int
    }

    public private(set) var mode: PointerMode
    public var tuning = Tuning()
    /// The picture is larger than its place: in direct mode one finger moves
    /// it, as it moves a photo. (Otherwise one finger scrolls.)
    public var canPan = false

    private var state = State.idle
    private var fingers: [Int: Finger] = [:]
    private var began = 0.0
    /// The most fingers this gesture had.
    private var count = 0
    private var moved = false
    private var lastMove = 0.0
    private var spread: CGFloat = 0
    private var middle = CGPoint.zero
    private var velocity = CGSize.zero
    /// Direct mode: the axis a one-finger scroll keeps to.
    private var axis: Axis?
    private var lastTap: (at: CGPoint, time: Double)?
    /// Where the first finger came down.
    private var origin = CGPoint.zero

    private enum Axis: Sendable { case horizontal, vertical }

    public init(mode: PointerMode) { self.mode = mode }

    /// Fingers that are down start over once lifted.
    public mutating func setMode(_ new: PointerMode) -> [Event] {
        guard new != mode else { return [] }
        let out = cancelled()
        mode = new
        return out
    }

    /// When to call `tick`, if the fingers stay as they are.
    public var deadline: Double? { state == .possible && count == 1 && !moved ? began + tuning.holdTime : nil }

    public var isActive: Bool { !fingers.isEmpty }
    public var isDragging: Bool { state == .dragging }

    // MARK: Touches

    public mutating func began(_ id: Int, at p: CGPoint, time: Double) -> [Event] {
        var out: [Event] = []
        if fingers.isEmpty {
            state = .possible
            began = time
            count = 0
            moved = false
            axis = nil
            velocity = .zero
            origin = p
            out.append(.touched)
        }
        fingers[id] = Finger(start: p, now: p, order: (fingers.values.map(\.order).max() ?? -1) + 1)
        switch state {
        case .possible where time - began <= tuning.joinTime && !moved:
            count = fingers.count
        case .possible where fingers.count == 2, .moving where fingers.count == 2:
            // A second finger joins one that rested or moved the pointer:
            // both scroll or pinch from here on, but don't tap.
            state = .possible
            count = 2
            moved = true
        default: break
        }
        for key in fingers.keys { fingers[key]!.start = fingers[key]!.now }
        measure()
        lastMove = time
        return out
    }

    /// All fingers that moved, together.
    public mutating func moved(_ points: [Int: CGPoint], time: Double) -> [Event] {
        guard !fingers.isEmpty else { return [] }
        var before: [Int: CGPoint] = [:]
        for (id, p) in points where fingers[id] != nil && fingers[id]!.now != p {
            before[id] = fingers[id]!.now
            fingers[id]!.now = p
        }
        guard !before.isEmpty else { return [] }
        let elapsed = max(time - lastMove, 1.0 / 240)
        defer { lastMove = time }

        switch state {
        case .idle, .done:
            return []
        case .possible:
            return decide(time: time, elapsed: elapsed)
        case .armed:
            guard let f = first, distance(f.start, f.now) >= tuning.dragSlop else { return [] }
            state = .dragging
            var out: [Event] = [.disarmed]
            if mode == .direct { out += [.moveTo(f.start), .press(.left), .moveTo(f.now)] } else {
                out += [.press(.left), move(f.now - f.start, elapsed)]
            }
            return out
        case .moving, .dragging:
            guard let f = first, let id = firstID, let old = before[id] else { return [] }
            noteTravel()
            return mode == .direct ? [.moveTo(f.now)] : [move(f.now - old, elapsed)]
        case .scrolling:
            if count == 1 {
                guard let f = first, let id = firstID, let old = before[id] else { return [] }
                var d = f.now - old
                if axis == .vertical { d.width = 0 } else { d.height = 0 }
                return [.scroll(by: d, from: f.start)]
            }
            let old = middle
            measure()
            return [.scroll(by: middle - old, from: mode == .direct ? origin : nil)]
        case .viewport:
            // With one finger of two lifted, the picture rests.
            guard fingers.count >= min(count, 2) else { return [] }
            return viewport(elapsed: elapsed)
        }
    }

    public mutating func ended(_ id: Int, at p: CGPoint, time: Double) -> [Event] {
        guard fingers[id] != nil else { return [] }
        var out = moved([id: p], time: time)
        let wasFirst = id == firstID
        fingers[id] = nil
        // The rest measure from here: a lifted finger must not jump the
        // middle.
        measure()
        guard fingers.isEmpty else {
            if state == .viewport, fingers.count == 1 {
                out.append(.viewportEnded(velocity: velocity))
                state = .done
            } else if state == .dragging, wasFirst {
                out.append(.release(.left))
                state = .done
            }
            return out
        }
        defer { state = .idle }
        switch state {
        case .possible where !moved, .moving where !moved:
            out += tap(time: time)
        case .armed:
            out.append(.disarmed)
            if mode == .direct { out.append(.moveTo(origin)) }
            out.append(.click(.right))
        case .dragging:
            out.append(.release(.left))
        case .viewport:
            out.append(.viewportEnded(velocity: velocity))
        default: break
        }
        return out
    }

    /// The system took the touches away (a call, a system gesture), or the
    /// screen is going away.
    public mutating func cancelled() -> [Event] {
        defer {
            fingers = [:]
            state = .idle
        }
        switch state {
        case .dragging: return [.release(.left)]
        case .armed: return [.disarmed]
        case .viewport: return [.viewportEnded(velocity: .zero)]
        default: return []
        }
    }

    public mutating func tick(_ time: Double) -> [Event] {
        guard let deadline, time >= deadline, let f = first else { return [] }
        state = .armed
        fingers[firstID!]!.start = f.now
        origin = f.now
        return [.armed(at: mode == .direct ? f.now : nil)]
    }

    // MARK: Deciding

    private mutating func decide(time: Double, elapsed: Double) -> [Event] {
        if count <= 1 {
            guard let f = first else { return [] }
            let d = f.now - f.start, travel = hypot(d.width, d.height)
            if mode == .trackpad {
                guard travel >= tuning.moveSlop else { return [] }
                state = .moving
                noteTravel()
                return [move(d, max(time - began, elapsed))]
            }
            guard travel >= tuning.scrollSlop else { return [] }
            moved = true
            if canPan {
                state = .viewport
                return viewport(elapsed: elapsed)
            }
            state = .scrolling
            axis = abs(d.height) >= abs(d.width) ? .vertical : .horizontal
            return [.scroll(by: axis == .vertical ? CGSize(width: 0, height: d.height) : CGSize(width: d.width, height: 0), from: f.start)]
        }
        // Some lifted already: the rest can only show it was no tap.
        if fingers.count < min(count, 3), fingers.values.contains(where: { distance($0.start, $0.now) >= tuning.tapSlop }) { moved = true }
        if count == 2 {
            guard fingers.count == 2 else { return [] }
            let oldSpread = spread, start = startMiddle
            let nowSpread = currentSpread, nowMiddle = currentMiddle
            let pinched = abs(nowSpread - oldSpread), travelled = distance(start, nowMiddle)
            guard max(pinched, travelled) >= tuning.twoFingerSlop else { return [] }
            moved = true
            let pinches = pinched > travelled * tuning.pinchBias
            if pinches {
                state = .viewport
                return viewport(elapsed: elapsed)
            }
            state = .scrolling
            measure()
            return [.scroll(by: nowMiddle - start, from: mode == .direct ? origin : nil)]
        }
        // Three fingers: a swipe, once, while all are down.
        guard fingers.count >= 3 else { return [] }
        let d = currentMiddle - startMiddle
        if hypot(d.width, d.height) >= tuning.tapSlop { moved = true }
        guard hypot(d.width, d.height) >= tuning.swipe else { return [] }
        state = .done
        return [.swipe(abs(d.height) > abs(d.width) ? (d.height < 0 ? .up : .down) : (d.width < 0 ? .left : .right))]
    }

    private mutating func viewport(elapsed: Double) -> [Event] {
        let oldSpread = spread, old = middle
        measure()
        var out: [Event] = []
        let d = middle - old
        velocity = CGSize(width: velocity.width * 0.4 + d.width / elapsed * 0.6, height: velocity.height * 0.4 + d.height / elapsed * 0.6)
        if d != .zero { out.append(.pan(by: d)) }
        if oldSpread > 1, spread > 1, oldSpread != spread { out.append(.zoom(by: spread / oldSpread, at: middle)) }
        return out
    }

    /// Whether the finger went further than a tap does.
    private mutating func noteTravel() {
        if let f = first, distance(origin, f.now) >= tuning.tapSlop { moved = true }
    }

    private mutating func tap(time: Double) -> [Event] {
        guard time - began <= tuning.tapTime else { return [] }
        let button: PointerButton = count == 1 ? .left : count == 2 ? .right : .middle
        guard mode == .direct else { return [.click(button)] }
        var spot = origin
        if button == .left {
            if let last = lastTap, time - last.time <= tuning.doubleTapTime, distance(last.at, spot) <= tuning.doubleTapSlop { spot = last.at }
            lastTap = (spot, time)
        }
        return [.moveTo(spot), .click(button)]
    }

    // MARK: Fingers

    private var firstID: Int? { fingers.min { $0.value.order < $1.value.order }?.key }
    private var first: Finger? { firstID.map { fingers[$0]! } }

    private var currentMiddle: CGPoint { Self.middle(fingers.values.map(\.now)) }
    private var startMiddle: CGPoint { Self.middle(fingers.values.map(\.start)) }
    private var currentSpread: CGFloat {
        guard fingers.count >= 2 else { return 0 }
        let two = fingers.values.sorted { $0.order < $1.order }.prefix(2).map(\.now)
        return distance(two[0], two[1])
    }

    private mutating func measure() {
        guard !fingers.isEmpty else { return }
        middle = currentMiddle
        spread = currentSpread
    }

    private static func middle(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    private func move(_ d: CGSize, _ elapsed: Double) -> Event { .move(by: d, speed: hypot(d.width, d.height) / elapsed) }
}

private func - (a: CGPoint, b: CGPoint) -> CGSize { CGSize(width: a.x - b.x, height: a.y - b.y) }
private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
