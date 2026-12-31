import CoreGraphics

/// Where the parts of a session go: the remote screen, a trackpad, a
/// keyboard and the controls. One rule for every size and pose:
///
/// - The remote screen gets the space that is far from the hands, touch
///   gets what is near them.
/// - A device folded like a laptop has its screen above the hinge, and the
///   keyboard with a trackpad below it.
/// - Upright, a trackpad fills what the picture leaves; sideways, the
///   picture is the trackpad, and the controls sit in the empty strip
///   beside it.
///
/// It asks for the space there is, never for a device or an orientation.
public struct SessionLayout: Equatable, Sendable {
    public enum Keyboard: Equatable, Sendable {
        case none
        /// iOS's, covering this much of the bottom, its key row included.
        case system(height: CGFloat)
        /// The computer's keys, drawn by the app.
        case computer
    }

    public struct Insets: Equatable, Sendable {
        public var top, leading, bottom, trailing: CGFloat
        public init(top: CGFloat = 0, leading: CGFloat = 0, bottom: CGFloat = 0, trailing: CGFloat = 0) {
            (self.top, self.leading, self.bottom, self.trailing) = (top, leading, bottom, trailing)
        }
    }

    public struct Input: Equatable, Sendable {
        public var size: CGSize
        public var safe: Insets
        /// A fold across the view that is bent now, from side to side.
        public var fold: CGRect?
        /// Width over height of the remote screen.
        public var aspect: CGFloat
        public var keyboard: Keyboard
        /// The camera is in the trailing edge's middle (sideways).
        public var cameraTrailing: Bool

        public init(size: CGSize, safe: Insets = Insets(), fold: CGRect? = nil, aspect: CGFloat = 16 / 9, keyboard: Keyboard = .none,
                    cameraTrailing: Bool = false) {
            (self.size, self.safe, self.fold, self.aspect) = (size, safe, fold, aspect)
            (self.keyboard, self.cameraTrailing) = (keyboard, cameraTrailing)
        }
    }

    public enum Controls: Equatable, Sendable {
        /// A row or a column of buttons.
        case row(CGRect)
        case column(CGRect)
        /// The key row above iOS's keyboard has them.
        case none
    }

    /// The remote screen's part of the view. The picture may run on under
    /// the system's own bars there.
    public var stage: CGRect
    public var trackpad: CGRect?
    /// The trackpad's left and right click.
    public var leftClick: CGRect?
    public var rightClick: CGRect?
    public var keys: CGRect?
    public var controls: Controls = .none
    /// Folded like a laptop.
    public var isLaptop = false

    /// The computer's keys need this much width to be typed on.
    public static let keysMinimumWidth: CGFloat = 560
    static let barHeight: CGFloat = 48
    static let gap: CGFloat = 8
    static let clickHeight: CGFloat = 52

    public init(_ input: Input) {
        let size = input.size, safe = input.safe, gap = Self.gap
        let left = safe.leading + gap, width = size.width - safe.leading - safe.trailing - gap * 2
        // A home indicator keeps its distance by itself.
        let bottom = size.height - (safe.bottom > 0 ? safe.bottom : gap)
        let upright = size.height > size.width * 1.1
        let top = upright ? safe.top : 0

        if let fold = input.fold, fold.minY > size.height * 0.25, fold.maxY < size.height * 0.75 {
            isLaptop = true
            stage = CGRect(x: 0, y: safe.top, width: size.width, height: fold.minY - safe.top)
            var deck = CGRect(x: left, y: fold.maxY, width: width, height: bottom - fold.maxY)
            if case .system(let height) = input.keyboard { deck.size.height = size.height - height - gap - deck.minY }
            lowerHalf(deck, keys: input.keyboard == .none || input.keyboard == .computer)
            return
        }

        switch input.keyboard {
        case .system(let height):
            stage = CGRect(x: 0, y: top, width: size.width, height: max(size.height - max(height, safe.bottom) - top, 40))
        case .computer where upright:
            // As if it were folded, a little below the middle.
            let y = (size.height * 0.5).rounded()
            stage = CGRect(x: 0, y: top, width: size.width, height: y - gap - top)
            lowerHalf(CGRect(x: left, y: y, width: width, height: bottom - y), keys: true)
        case .computer:
            let height = Self.keysHeight(width, atMost: size.height * 0.52)
            keys = CGRect(x: left, y: bottom - height, width: width, height: height)
            stage = CGRect(x: 0, y: 0, width: size.width, height: bottom - height - gap)
            besidePicture(input)
        case .none where upright:
            // The picture's own height, a little air around it, and never
            // more than what leaves a usable trackpad.
            let usable = bottom - safe.top
            let height = min(max(size.width / max(input.aspect, 0.1) + 24, usable * 0.42), usable * 0.6)
            stage = CGRect(x: 0, y: safe.top, width: size.width, height: height)
            let bar = CGRect(x: left, y: stage.maxY + gap, width: width, height: Self.barHeight)
            controls = .row(bar)
            let click = CGRect(x: left, y: bottom - Self.clickHeight, width: (width - gap) / 2, height: Self.clickHeight)
            leftClick = click
            rightClick = click.offsetBy(dx: click.width + gap, dy: 0)
            trackpad = CGRect(x: left, y: bar.maxY + gap, width: width, height: click.minY - bar.maxY - gap * 2)
        case .none:
            stage = CGRect(origin: .zero, size: size)
            besidePicture(input)
        }
    }

    /// Controls, keys and below them the trackpad between its two buttons,
    /// as on a laptop.
    private mutating func lowerHalf(_ deck: CGRect, keys hasKeys: Bool) {
        let gap = Self.gap
        guard deck.height >= Self.barHeight + gap else { return }
        controls = .row(CGRect(x: deck.minX, y: deck.minY + gap, width: deck.width, height: Self.barHeight - gap / 2))
        // Escape is a key's width from Disconnect, not a slip away.
        var y = deck.minY + gap + Self.barHeight + 6
        if hasKeys {
            let height = Self.keysHeight(deck.width, atMost: (deck.maxY - y) * 0.66)
            keys = CGRect(x: deck.minX, y: y, width: deck.width, height: height)
            y += height + gap
        }
        guard deck.maxY - y >= 56 else { return }
        let side = min(112, deck.width * 0.18)
        leftClick = CGRect(x: deck.minX, y: y, width: side, height: deck.maxY - y)
        rightClick = CGRect(x: deck.maxX - side, y: y, width: side, height: deck.maxY - y)
        trackpad = CGRect(x: deck.minX + side + gap, y: y, width: deck.width - (side + gap) * 2, height: deck.maxY - y)
    }

    /// Controls where the picture leaves the most room: a column beside it,
    /// or a row below it.
    private mutating func besidePicture(_ input: Input) {
        let size = input.size, safe = input.safe, gap = Self.gap, barHeight = Self.barHeight
        let picture = CGSize(width: min(stage.width, stage.height * input.aspect), height: min(stage.height, stage.width / max(input.aspect, 0.1)))
        if stage.height - picture.height > max(stage.width - picture.width, barHeight * 1.5) {
            let bottom = stage.maxY < size.height ? stage.maxY : size.height - safe.bottom
            let row = CGRect(x: safe.leading + gap, y: bottom - barHeight - gap, width: size.width - safe.leading - safe.trailing - gap * 2, height: barHeight)
            controls = .row(row)
            // The picture moves up to be clear of them, and gets a little
            // smaller for it if it must.
            let clear = row.minY - gap - stage.minY
            if clear >= picture.height * 0.8 { stage.size.height = clear }
            return
        }
        // In the strip beside the picture, away from the camera. A strip too
        // narrow for them has the controls over the picture's edge.
        let strip = (size.width - picture.width) / 2
        let inset = max((strip - barHeight) / 2, gap)
        let x = input.cameraTrailing ? inset : size.width - inset - barHeight
        let y = max(stage.minY, safe.top) + gap
        controls = .column(CGRect(x: x, y: y, width: barHeight, height: min(stage.maxY, size.height - safe.bottom) - y - gap))
    }

    /// Square keys, a lower function row.
    private static func keysHeight(_ width: CGFloat, atMost limit: CGFloat) -> CGFloat { min(width / 15 * 5.85, limit) }
}
