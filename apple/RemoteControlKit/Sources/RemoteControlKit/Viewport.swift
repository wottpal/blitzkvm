import CoreGraphics

/// Which part of the remote screen shows where: the picture at a zoom,
/// moved behind the part of the view that nothing covers.
///
/// All lengths are points of the view; `scale` is points per remote pixel.
public struct Viewport: Equatable, Sendable {
    /// The remote screen in pixels.
    public private(set) var content: CGSize = .zero
    /// The part of the view that shows it: without toolbars and keyboard.
    public private(set) var frame: CGRect = .zero
    public private(set) var scale: CGFloat = 1
    /// The remote point (pixels) in the middle of `frame`.
    public private(set) var center: CGPoint = .zero

    /// Remote pixels never get larger than this many points.
    public static let maxScale: CGFloat = 4

    public init() {}

    /// The whole remote screen just fits.
    public var fitScale: CGFloat {
        guard content.width > 0, content.height > 0, frame.width > 0, frame.height > 0 else { return 1 }
        return min(frame.width / content.width, frame.height / content.height)
    }

    /// The remote screen covers the frame, with the least of it cut off.
    public var fillScale: CGFloat {
        guard content.width > 0, content.height > 0, frame.width > 0, frame.height > 0 else { return 1 }
        return max(frame.width / content.width, frame.height / content.height)
    }

    public var maximumScale: CGFloat { max(Self.maxScale, fitScale) }
    public var isFit: Bool { scale <= fitScale * 1.001 }

    /// Where the remote screen lies in the view.
    public var rect: CGRect {
        CGRect(x: frame.midX - center.x * scale, y: frame.midY - center.y * scale,
               width: content.width * scale, height: content.height * scale)
    }

    /// The remote point at a point of the view, clamped to the screen.
    public func remote(at point: CGPoint) -> CGPoint {
        clampToContent(CGPoint(x: center.x + (point.x - frame.midX) / scale, y: center.y + (point.y - frame.midY) / scale))
    }

    public func contains(_ point: CGPoint) -> Bool { rect.contains(point) }

    /// Where a remote point shows in the view.
    public func view(_ remote: CGPoint) -> CGPoint {
        CGPoint(x: frame.midX + (remote.x - center.x) * scale, y: frame.midY + (remote.y - center.y) * scale)
    }

    public func clampToContent(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), max(content.width - 1, 0)), y: min(max(p.y, 0), max(content.height - 1, 0)))
    }

    // MARK: Changes

    /// The remote screen has another size: whole again, unless only the
    /// resolution changed and the shape stayed.
    public mutating func setContent(_ size: CGSize) {
        guard size != content else { return }
        let first = content == .zero || abs(content.width / max(content.height, 1) - size.width / max(size.height, 1)) > 0.01
        let fit = isFit, old = content, zoom = scale / fitScale
        content = size
        if first || fit {
            showAll()
        } else {
            center = CGPoint(x: center.x / old.width * size.width, y: center.y / old.height * size.height)
            scale = fitScale * zoom
            settle()
        }
    }

    /// The view changed size, or something covers another part of it (the
    /// keyboard). A picture shown whole stays whole. A zoomed one keeps its
    /// zoom, with `keeping` (the pointer) in sight.
    public mutating func setFrame(_ new: CGRect, keeping: CGPoint? = nil) {
        guard new != frame else { return }
        let fit = frame == .zero || isFit
        frame = new
        if fit {
            showAll()
        } else {
            scale = min(max(scale, fitScale), maximumScale)
            if let keeping { reveal(keeping, margin: min(frame.width, frame.height) * 0.2) }
            settle()
        }
    }

    public mutating func showAll() {
        scale = fitScale
        center = CGPoint(x: content.width / 2, y: content.height / 2)
    }

    /// Zooms so that the remote point under `anchor` stays there. While
    /// `rubber`, past the limits it follows the fingers less and less.
    public mutating func zoom(by factor: CGFloat, at anchor: CGPoint, rubber: Bool = false) {
        setScale(scale * factor, at: anchor, rubber: rubber)
    }

    public mutating func setScale(_ wanted: CGFloat, at anchor: CGPoint, rubber: Bool = false) {
        guard wanted.isFinite, wanted > 0 else { return }
        let under = CGPoint(x: center.x + (anchor.x - frame.midX) / scale, y: center.y + (anchor.y - frame.midY) / scale)
        let lo = fitScale, hi = maximumScale
        if rubber {
            scale = wanted < lo ? lo * pow(wanted / lo, 0.35) : wanted > hi ? hi * pow(wanted / hi, 0.35) : wanted
        } else {
            scale = min(max(wanted, lo), hi)
        }
        center = CGPoint(x: under.x - (anchor.x - frame.midX) / scale, y: under.y - (anchor.y - frame.midY) / scale)
        if !rubber { settle() }
    }

    /// Zooms to `scale` around a remote point so that the window under it
    /// is likely to show whole: a point in the right half of the desktop
    /// comes to lie left of the middle, with what's beside it in view. A
    /// little more shows below it than above: that's where conversations and
    /// terminals are typed in.
    public mutating func focus(on remote: CGPoint, scale wanted: CGFloat) {
        guard content.width > 0, content.height > 0 else { return }
        scale = min(max(wanted, fitScale), maximumScale)
        let x = min(max(0.5 - (remote.x / content.width - 0.5) * 1.8, 0.15), 0.85), y = min(max(0.95 - remote.y / content.height, 0.15), 0.8)
        center = CGPoint(x: remote.x + (0.5 - x) * frame.width / scale, y: remote.y + (0.5 - y) * frame.height / scale)
        settle()
    }

    /// Moves the picture with the fingers. While `rubber`, past its edges it
    /// follows them less and less.
    public mutating func pan(by delta: CGSize, rubber: Bool = false) {
        center.x -= delta.width / scale
        center.y -= delta.height / scale
        guard rubber else { return settle() }
        let bounds = centerBounds
        func soften(_ v: CGFloat, _ range: ClosedRange<CGFloat>, _ step: CGFloat) -> CGFloat {
            // The step that led out of the range counts for a third.
            v < range.lowerBound && step < 0 || v > range.upperBound && step > 0 ? v - step * 0.67 : v
        }
        center.x = soften(center.x, bounds.x, -delta.width / scale)
        center.y = soften(center.y, bounds.y, -delta.height / scale)
    }

    /// Back within the limits.
    public mutating func settle() {
        scale = min(max(scale, fitScale), maximumScale)
        let bounds = centerBounds
        center.x = min(max(center.x, bounds.x.lowerBound), bounds.x.upperBound)
        center.y = min(max(center.y, bounds.y.lowerBound), bounds.y.upperBound)
    }

    /// Moves just enough that a remote point shows at least `margin` points
    /// from the frame's edges.
    public mutating func reveal(_ remote: CGPoint, margin: CGFloat) {
        let p = view(remote)
        let area = frame.insetBy(dx: min(margin, frame.width / 2 - 1), dy: min(margin, frame.height / 2 - 1))
        var d = CGSize.zero
        if p.x < area.minX { d.width = area.minX - p.x } else if p.x > area.maxX { d.width = area.maxX - p.x }
        if p.y < area.minY { d.height = area.minY - p.y } else if p.y > area.maxY { d.height = area.maxY - p.y }
        if d != .zero { pan(by: d) }
    }

    /// Where the center may be: no empty space beside a picture larger than
    /// the frame, a smaller one in the middle.
    private var centerBounds: (x: ClosedRange<CGFloat>, y: ClosedRange<CGFloat>) {
        func range(_ content: CGFloat, _ visible: CGFloat) -> ClosedRange<CGFloat> {
            let half = visible / scale / 2
            return content <= half * 2 ? content / 2...content / 2 : half...content - half
        }
        return (range(content.width, frame.width), range(content.height, frame.height))
    }
}
