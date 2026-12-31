import CoreGraphics

/// The keys of a computer's keyboard as the app draws it, where they sit on
/// a real one. What they type is up to the remote computer's layout, which
/// the labels follow.
public struct ComputerKeys: Sendable {
    public enum Cap: Hashable, Sendable {
        /// Labelled with what it types.
        case character(UInt8)
        case named(UInt8, String)
        /// A key with an SF Symbol, and its name for VoiceOver.
        case symbol(UInt8, String, String)
        case modifier(ModifierKeys.Key)
    }

    public struct Key: Identifiable, Hashable, Sendable {
        public var id: String
        public var cap: Cap
        /// In units of the 15 a row has, and of its row's height.
        public var x, width: CGFloat
        public var y, height: CGFloat

        public init(id: String, cap: Cap, x: CGFloat, width: CGFloat, y: CGFloat = 0, height: CGFloat = 1) {
            (self.id, self.cap, self.x, self.width, self.y, self.height) = (id, cap, x, width, y, height)
        }

        public var usage: UInt8 {
            switch cap {
            case .character(let u), .named(let u, _), .symbol(let u, _, _): u
            case .modifier(let m): m.usage
            }
        }
    }

    public struct Row: Identifiable, Sendable {
        public var id: Int
        public var keys: [Key]
        /// Of a letter row's.
        public var height: CGFloat = 1
    }

    public static let units: CGFloat = 15
    public var rows: [Row]

    /// Layouts with an extra key left of Z, as in most of Europe.
    public static func isISO(_ layout: String) -> Bool { !["en-US", "ja-JP", "ru-RU"].contains(layout) }

    public init(layout: String, system: RemoteSystem) {
        let iso = Self.isISO(layout)
        // A Mac takes the JetKVM for an American keyboard and swaps these
        // two back: the usages change places, so the keys keep theirs.
        let (corner, beside): (UInt8, UInt8) = !iso ? (0x35, 0x64) : system == .mac ? (0x64, 0x35) : (0x35, 0x64)
        func characters(_ usages: [UInt8]) -> [(Cap, CGFloat)] { usages.map { (.character($0), 1) } }
        func letters(_ from: String) -> [UInt8] { from.utf8.map { $0 - 97 + 4 } }
        func row(_ id: Int, _ caps: [(Cap, CGFloat)], height: CGFloat = 1) -> Row {
            var x: CGFloat = 0
            let total = caps.reduce(0) { $0 + $1.1 }, stretch = Self.units / total
            return Row(id: id, keys: caps.enumerated().map { i, cap in
                defer { x += cap.1 * stretch }
                return Key(id: "\(id).\(i)", cap: cap.0, x: x, width: cap.1 * stretch)
            }, height: height)
        }

        var functions: [(Cap, CGFloat)] = [(.named(HID.escape, "esc"), 1.25)]
        functions += (1...12).map { (.named(HID.function($0), "F\($0)"), 1) }
        functions.append((.symbol(HID.delete, "delete.forward", "Forward Delete"), 1.25))
        let digits: [UInt8] = Array(0x1E...0x27) + [0x2D, 0x2E]
        rows = [
            row(0, functions, height: 0.7),
            row(1, characters([corner] + digits) + [(.symbol(HID.backspace, "delete.backward", "Delete"), 2)]),
            row(2, [(.symbol(HID.tab, "arrow.right.to.line", "Tab"), 1.5)] + characters(letters("qwertyuiop") + [0x2F, 0x30])
                + [(.character(0x31), 1.5)]),
            row(3, [(.symbol(HID.capsLock, "capslock", "Caps Lock"), 1.75)] + characters(letters("asdfghjkl") + [0x33, 0x34])
                + [(.symbol(HID.returnKey, "return", "Return"), 2.25)]),
            row(4, [(.modifier(.shift), iso ? 1.25 : 2.25)] + (iso ? characters([beside]) : [])
                + characters(letters("zxcvbnm") + [0x36, 0x37, 0x38]) + [(.modifier(.shift), 2.75)]),
        ]
        // Windows keyboards have Ctrl, Windows, Alt; Macs Control, Option,
        // Command.
        let left: [ModifierKeys.Key] = system == .mac ? [.control, .option, .command] : [.control, .command, .option]
        let right: [ModifierKeys.Key] = system == .mac ? [.command, .option] : [.option, .control]
        var last = row(5, left.map { (.modifier($0), 1.25) } + [(.named(HID.space, ""), 5.75)] + right.map { (.modifier($0), 1.25) } + [(.named(0, ""), 3)])
        let arrows = last.keys.removeLast()
        let w = arrows.width / 3
        last.keys += [
            Key(id: "left", cap: .symbol(HID.left, "arrowtriangle.left.fill", "Left"), x: arrows.x, width: w, y: 0.5, height: 0.5),
            Key(id: "up", cap: .symbol(HID.up, "arrowtriangle.up.fill", "Up"), x: arrows.x + w, width: w, y: 0, height: 0.5),
            Key(id: "down", cap: .symbol(HID.down, "arrowtriangle.down.fill", "Down"), x: arrows.x + w, width: w, y: 0.5, height: 0.5),
            Key(id: "right", cap: .symbol(HID.right, "arrowtriangle.right.fill", "Right"), x: arrows.x + w * 2, width: w, y: 0.5, height: 0.5),
        ]
        rows.append(last)
    }

    /// Every key's frame in a keyboard of `size`, `gap` between them.
    public func frames(in size: CGSize, gap: CGFloat) -> [(key: Key, frame: CGRect)] {
        let unit = (size.width + gap) / Self.units
        let line = (size.height + gap) / rows.reduce(0) { $0 + $1.height }
        var y: CGFloat = 0
        return rows.flatMap { row -> [(Key, CGRect)] in
            defer { y += row.height * line }
            let height = row.height * line
            return row.keys.map { key in
                (key, CGRect(x: key.x * unit, y: y + key.y * height, width: key.width * unit - gap, height: key.height * height - gap))
            }
        }
    }
}
