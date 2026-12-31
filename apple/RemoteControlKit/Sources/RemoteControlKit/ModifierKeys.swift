/// The on-screen modifier keys. A tap holds one for the next key or click, a
/// second tap right after keeps it until it's tapped again, and holding it
/// while another finger types works as on a real keyboard. They go down on
/// the remote computer at once, so ⌘-click and ⌥-drag work.
public struct ModifierKeys: Sendable {
    public enum State: Equatable, Sendable { case off, once, locked, held }

    public enum Key: String, CaseIterable, Sendable {
        case control, shift, option, command
        /// A PC's right Alt, which types the third character on many keys.
        case altGr

        public var modifier: Modifiers {
            switch self {
            case .control: .control
            case .shift: .shift
            case .option: .option
            case .command: .command
            case .altGr: .rightOption
            }
        }
        public var usage: UInt8 { modifier.usages[0] }
    }

    /// A key to press or release on the remote.
    public struct Change: Equatable, Sendable {
        public var usage: UInt8
        public var pressed: Bool

        public init(_ usage: UInt8, _ pressed: Bool) {
            self.usage = usage
            self.pressed = pressed
        }
    }

    /// A second tap within this locks.
    public static let lockTime = 0.4

    private var states: [Key: State] = [:]
    private var touched: [Key: Double] = [:]
    /// Used with another key while the finger is still on it.
    private var used: Set<Key> = []
    /// What it was when the finger came down.
    private var before: [Key: State] = [:]
    private var lastTap: [Key: Double] = [:]

    public init() {}

    public subscript(_ key: Key) -> State { states[key] ?? .off }

    public var active: Modifiers {
        states.reduce(into: []) { if $1.value != .off { $0.formUnion($1.key.modifier) } }
    }

    public mutating func down(_ key: Key, at time: Double) -> [Change] {
        guard touched[key] == nil else { return [] }
        let old = self[key]
        touched[key] = time
        before[key] = old
        used.remove(key)
        states[key] = .held
        return old == .off ? [Change(key.usage, true)] : []
    }

    public mutating func up(_ key: Key, at time: Double) -> [Change] {
        guard let since = touched.removeValue(forKey: key) else { return [] }
        let old = before.removeValue(forKey: key) ?? .off
        // Held while something was typed, or simply for long: a real key.
        if used.remove(key) != nil || time - since > 0.5 {
            states[key] = .off
            lastTap[key] = nil
            return [Change(key.usage, false)]
        }
        switch old {
        case .off:
            states[key] = .once
            lastTap[key] = time
            return []
        case .once where time - (lastTap[key] ?? -1) <= Self.lockTime:
            states[key] = .locked
            return []
        default:
            states[key] = .off
            return [Change(key.usage, false)]
        }
    }

    /// The touch was taken away (the keys folded or rotated from under it):
    /// no tap, so nothing stays on.
    public mutating func cancel(_ key: Key) -> [Change] {
        guard touched.removeValue(forKey: key) != nil else { return [] }
        before[key] = nil
        lastTap[key] = nil
        used.remove(key)
        states[key] = .off
        return [Change(key.usage, false)]
    }

    /// Another key goes down: a modifier under a finger is a real one now,
    /// however soon it's lifted.
    public mutating func use() {
        for key in Key.allCases where self[key] == .held { used.insert(key) }
    }

    /// Another key or a click went out: what was meant for one is over.
    public mutating func consume() -> [Change] {
        var out: [Change] = []
        for key in Key.allCases {
            switch self[key] {
            case .once:
                states[key] = .off
                out.append(Change(key.usage, false))
            case .held:
                used.insert(key)
            case .off, .locked: break
            }
        }
        return out
    }

    public mutating func releaseAll() -> [Change] {
        defer { self = ModifierKeys() }
        return Key.allCases.filter { self[$0] != .off }.map { Change($0.usage, false) }
    }
}
