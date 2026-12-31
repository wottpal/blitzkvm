import CoreGraphics

/// How far the remote pointer goes for a finger's travel in trackpad mode.
///
/// The travel counts in points of the shown picture, so zooming in makes
/// the pointer finer. On top of that, slow fingers move it less than they
/// travel and fast ones more: with a whole desktop on a phone, one point is
/// two or three remote pixels, too coarse to hit a window's edge, and
/// crossing the screen would take several strokes.
public struct PointerMotion: Sendable {
    /// The user's setting, 0.5 to 2.
    public var speed: CGFloat = 1
    private var smoothed: CGFloat = 0
    /// Remote pixels not sent yet, less than one.
    private var remainder = CGSize.zero

    public init(speed: CGFloat = 1) { self.speed = speed }

    /// Remote movement per finger movement at a finger speed (points a
    /// second).
    public static func gain(_ speed: CGFloat) -> CGFloat {
        let curve: [(speed: CGFloat, gain: CGFloat)] = [(40, 0.5), (200, 1), (1000, 2.2)]
        guard speed > curve[0].speed else { return curve[0].gain }
        for (a, b) in zip(curve, curve.dropFirst()) where speed <= b.speed {
            let t = (speed - a.speed) / (b.speed - a.speed)
            return a.gain + (b.gain - a.gain) * t
        }
        return curve.last!.gain
    }

    /// A new touch: nothing carries over from the last.
    public mutating func begin() {
        smoothed = 0
        remainder = .zero
    }

    /// Whole remote pixels to move for `travel` points of a finger at
    /// `fingerSpeed`, while the picture shows at `scale` points per pixel.
    public mutating func pixels(_ travel: CGSize, fingerSpeed: CGFloat, scale: CGFloat) -> CGSize {
        guard scale > 0 else { return .zero }
        smoothed = smoothed == 0 ? fingerSpeed : smoothed * 0.65 + fingerSpeed * 0.35
        let factor = Self.gain(smoothed) * speed / scale
        let wanted = CGSize(width: travel.width * factor + remainder.width, height: travel.height * factor + remainder.height)
        let whole = CGSize(width: wanted.width.rounded(.towardZero), height: wanted.height.rounded(.towardZero))
        remainder = CGSize(width: wanted.width - whole.width, height: wanted.height - whole.height)
        return whole
    }
}

/// The picture glides on after the fingers let go of it.
public struct Glide: Sendable {
    private var velocity: CGSize
    private static let decay: CGFloat = 0.18

    /// nil when it wouldn't go far enough to notice.
    public init?(velocity: CGSize) {
        guard hypot(velocity.width, velocity.height) * Self.decay >= 20 else { return nil }
        self.velocity = velocity
    }

    /// The movement of the next `dt` seconds, nil once it has come to rest.
    public mutating func step(_ dt: CGFloat) -> CGSize? {
        guard hypot(velocity.width, velocity.height) > 10 else { return nil }
        let left = CGFloat.exp(-dt / Self.decay), share = Self.decay * (1 - left)
        defer { velocity = CGSize(width: velocity.width * left, height: velocity.height * left) }
        return CGSize(width: velocity.width * share, height: velocity.height * share)
    }
}

private extension CGFloat {
    static func exp(_ x: CGFloat) -> CGFloat { CGFloat(CoreGraphics.exp(Double(x))) }
}
