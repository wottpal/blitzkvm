import RemoteControlKit
import SwiftUI
import UIKit

/// Keys that work like a keyboard's: down with the finger and up with it,
/// several at once. One view takes all touches, so fast typing with two
/// thumbs loses none.
@MainActor
final class KeysView: UIView {
    struct Placed {
        var key: ComputerKeys.Key
        var frame: CGRect
    }

    private let keyboard: RemoteKeyboard
    private var caps: [Cap] = []
    private var touched: [UITouch: Cap] = [:]
    private var layoutKey = ""
    private var place: (CGSize) -> [Placed] = { _ in [] }
    private var placedFor = CGSize.zero
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    init(keyboard: RemoteKeyboard) {
        self.keyboard = keyboard
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `id` names the arrangement: the same one isn't built again.
    func show(id: String, place: @escaping (CGSize) -> [Placed]) {
        guard id != layoutKey else { return refresh() }
        layoutKey = id
        self.place = place
        placedFor = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != placedFor, bounds.width > 0 else { return }
        placedFor = bounds.size
        letGo()
        let placed = place(bounds.size)
        if placed.count != caps.count {
            caps.forEach { $0.removeFromSuperview() }
            caps = placed.map { _ in Cap() }
            caps.forEach(addSubview)
        }
        for (cap, p) in zip(caps, placed) {
            cap.frame = p.frame
            cap.show(p.key, table: keyboard.table, system: keyboard.system)
            cap.onActivate = { [weak self] in self?.activate(p.key) }
        }
        refresh()
    }

    /// Follows the modifiers' states.
    func refresh() {
        for cap in caps {
            if case .modifier(let m)? = cap.key?.cap { cap.modifierState = keyboard.modifiers[m] }
        }
    }

    // MARK: Touches

    private func cap(at p: CGPoint) -> Cap? {
        // The gaps belong to the nearest key.
        caps.min { distance($0.frame, p) < distance($1.frame, p) }.flatMap { distance($0.frame, p) < 14 ? $0 : nil }
    }

    private func distance(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard let cap = cap(at: touch.location(in: self)), let key = cap.key, !touched.values.contains(cap) else { continue }
            touched[touch] = cap
            cap.isDown = true
            if Haptics.enabled { haptic.impactOccurred(intensity: 0.55) }
            if case .modifier(let m) = key.cap { keyboard.modifierDown(m) } else { keyboard.press(key.usage) }
        }
        refresh()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach(lift) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { touches.forEach { lift($0, cancelled: true) } }

    private func lift(_ touch: UITouch) { lift(touch, cancelled: false) }

    private func lift(_ touch: UITouch, cancelled: Bool) {
        guard let cap = touched.removeValue(forKey: touch), let key = cap.key else { return }
        cap.isDown = false
        if case .modifier(let m) = key.cap {
            if cancelled { keyboard.modifierCancelled(m) } else { keyboard.modifierUp(m) }
        } else {
            keyboard.release(key.usage)
        }
        refresh()
    }

    /// The keys go away from under the fingers: nothing stays down or on.
    private func letGo() { Array(touched.keys).forEach { lift($0, cancelled: true) } }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        // Folding or leaving mid-press: nothing stays down.
        if newWindow == nil { letGo() }
    }

    private func activate(_ key: ComputerKeys.Key) {
        if case .modifier(let m) = key.cap {
            keyboard.modifierDown(m)
            keyboard.modifierUp(m)
        } else {
            keyboard.tap(key.usage)
        }
        refresh()
    }

    /// One key.
    final class Cap: UIView {
        private(set) var key: ComputerKeys.Key?
        private let label = UILabel()
        private let upper = UILabel()
        private let icon = UIImageView()
        private let lock = UIView()
        private var quiet = false
        var onActivate: () -> Void = {}

        var isDown = false { didSet { if isDown != oldValue { paint(animated: !isDown) } } }
        var modifierState = ModifierKeys.State.off { didSet { if modifierState != oldValue { paint(animated: false) } } }

        init() {
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            layer.cornerCurve = .continuous
            for l in [label, upper] {
                l.textAlignment = .center
                l.textColor = .white
                l.adjustsFontSizeToFitWidth = true
                l.minimumScaleFactor = 0.6
                addSubview(l)
            }
            upper.textColor = .white.withAlphaComponent(0.62)
            icon.tintColor = .white
            icon.contentMode = .center
            lock.backgroundColor = .black
            lock.layer.cornerRadius = 1.5
            addSubview(icon)
            addSubview(lock)
            isAccessibilityElement = true
            accessibilityTraits = .keyboardKey
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func accessibilityActivate() -> Bool {
            onActivate()
            return true
        }

        func show(_ key: ComputerKeys.Key, table: TypingTable, system: RemoteSystem) {
            self.key = key
            (label.text, upper.text, icon.image) = (nil, nil, nil)
            quiet = true
            let size = min(bounds.height, bounds.width)
            layer.cornerRadius = min(8, bounds.height * 0.24)
            func symbol(_ name: String, _ scale: CGFloat = 0.36) {
                icon.image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: max(size * scale, 9), weight: .medium))
            }
            switch key.cap {
            case .character(let usage):
                quiet = false
                let plain = table.legend(usage).map(String.init) ?? "", shifted = table.legend(usage, .shift).map(String.init) ?? ""
                let isLetter = plain.count == 1 && plain.uppercased() == shifted
                label.text = isLetter ? shifted : plain
                upper.text = isLetter ? nil : shifted
                label.font = .systemFont(ofSize: size * (isLetter ? 0.44 : 0.4))
                upper.font = .systemFont(ofSize: size * 0.3)
                accessibilityLabel = plain
            case .named(let usage, let name):
                quiet = usage != HID.space
                label.text = name
                label.font = .systemFont(ofSize: min(size * 0.38, 15), weight: .medium)
                accessibilityLabel = usage == HID.space ? "Space" : usage == HID.escape ? "Escape" : name
            case .symbol(_, let name, let spoken):
                symbol(name)
                accessibilityLabel = spoken
            case .modifier(let m):
                let (name, sign) = Self.name(m, system, table.layout)
                accessibilityLabel = name
                if let sign, UIImage(systemName: sign) != nil { symbol(sign) } else {
                    label.text = name.lowercased() == "control" ? "ctrl" : name.lowercased()
                    label.font = .systemFont(ofSize: min(size * 0.34, 14), weight: .medium)
                }
            }
            setNeedsLayout()
            paint(animated: false)
        }

        static func name(_ m: ModifierKeys.Key, _ system: RemoteSystem, _ layout: String) -> (String, String?) {
            switch (m, system) {
            case (.shift, _): ("Shift", "shift")
            case (.control, .mac): ("Control", "control")
            case (.option, .mac): ("Option", "option")
            case (.command, .mac): ("Command", "command")
            case (.control, .pc): ("Control", nil)
            case (.option, .pc): ("Alt", nil)
            case (.altGr, _): (ComputerKeys.isISO(layout) ? "AltGr" : "Alt", nil)
            case (.command, .pc): ("Windows", "square.grid.2x2.fill")
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let b = bounds.insetBy(dx: 2, dy: 1)
            if upper.text != nil {
                upper.frame = CGRect(x: b.minX, y: b.minY + b.height * 0.08, width: b.width, height: b.height * 0.38)
                label.frame = CGRect(x: b.minX, y: b.midY - b.height * 0.04, width: b.width, height: b.height * 0.48)
            } else {
                label.frame = b
            }
            icon.frame = b
            lock.frame = CGRect(x: bounds.midX - 7, y: bounds.maxY - 6, width: 14, height: 3)
        }

        private func paint(animated: Bool) {
            let on = modifierState != .off
            let color: UIColor = isDown ? .white.withAlphaComponent(0.42) : on ? .white : .white.withAlphaComponent(quiet ? 0.1 : 0.17)
            let ink: UIColor = on && !isDown ? .black : .white
            lock.isHidden = modifierState != .locked || isDown
            accessibilityValue = switch modifierState { case .off: nil; case .once: "On for one key"; case .locked: "Locked"; case .held: "Held" }
            let change = {
                self.backgroundColor = color
                self.label.textColor = ink
                self.icon.tintColor = ink
            }
            // Down at once, up a little slower: a quick tap can be seen.
            if animated { UIView.animate(withDuration: 0.18, delay: 0.03, options: [.allowUserInteraction, .beginFromCurrentState], animations: change) } else { change() }
        }
    }
}

struct Keys: UIViewRepresentable {
    let keyboard: RemoteKeyboard
    let id: String
    let place: (CGSize) -> [KeysView.Placed]

    func makeUIView(context: Context) -> KeysView { KeysView(keyboard: keyboard) }

    func updateUIView(_ view: KeysView, context: Context) {
        _ = keyboard.modifiers.active // follows changes made elsewhere
        view.show(id: id, place: place)
    }

    /// A computer's whole keyboard.
    static func computer(_ keyboard: RemoteKeyboard) -> Keys {
        let layout = keyboard.table.layout, system = keyboard.system
        return Keys(keyboard: keyboard, id: "computer-\(layout)-\(system.rawValue)") { size in
            ComputerKeys(layout: layout, system: system).frames(in: size, gap: size.width > 600 ? 5 : 4).map { .init(key: $0.key, frame: $0.frame) }
        }
    }

    /// The keys iOS's keyboard lacks, side by side.
    static func row(_ keyboard: RemoteKeyboard, _ caps: [ComputerKeys.Cap]) -> Keys {
        Keys(keyboard: keyboard, id: "row-\(caps.count)-\(keyboard.system.rawValue)-\(keyboard.table.layout)") { size in
            let gap: CGFloat = 5, width = (size.width - gap * CGFloat(caps.count - 1)) / CGFloat(caps.count)
            return caps.enumerated().map { i, cap in
                .init(key: ComputerKeys.Key(id: "\(i)", cap: cap, x: 0, width: 1), frame: CGRect(x: CGFloat(i) * (width + gap), y: 0, width: width, height: size.height))
            }
        }
    }
}
