import JetKVMCore
import Observation
import RemoteControlKit
import UIKit

/// Everything that reaches the remote computer as keys: the app's own keys,
/// iOS's keyboard, a keyboard connected to the iPhone, dictation and pasted
/// text. One queue, so nothing overtakes anything.
@MainActor @Observable
final class RemoteKeyboard {
    @ObservationIgnored var send: (Data) -> Void = { _ in }
    @ObservationIgnored var onInput: () -> Void = {}
    /// A key that moves the caret or does something else, not text.
    @ObservationIgnored var onKey: () -> Void = {}
    @ObservationIgnored var isLive = false {
        didSet { if !isLive && oldValue { forgetAll() } }
    }

    private(set) var modifiers = ModifierKeys()
    private(set) var table = TypingTable.table(layout: nil, system: .mac)
    private(set) var system = RemoteSystem.mac
    /// Text on its way that takes a moment: how much of it has been typed.
    private(set) var progress: (typed: Int, total: Int)?
    /// What the remote's layout has no keys for, to say so once.
    private(set) var untypeable: String?

    /// Keys down on the remote, by their HID usage.
    @ObservationIgnored private var down: Set<UInt8> = []
    /// Keys that came down in this session, by where: lifting one from
    /// before means nothing here, also when the same key is down elsewhere.
    @ObservationIgnored private var pressed: [Source: Set<UInt8>] = [:]
    @ObservationIgnored private var queue: [Step] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var clearNote: Task<Void, Never>?

    enum Source { case screen, hardware }

    private enum Step {
        case key(UInt8, Bool)
        case pause(Int)
        /// One more character is out.
        case typed
    }

    var keysHeld: Bool { !down.isEmpty || !queue.isEmpty }

    func use(layout: String?, system: RemoteSystem) {
        guard layout ?? TypingTable.fallback != table.layout || system != self.system else { return }
        self.system = system
        table = TypingTable.table(layout: layout, system: system)
    }

    // MARK: Keys

    /// A key under a finger: down until it's lifted. The remote computer
    /// repeats it, at its own rate.
    func press(_ usage: UInt8, from source: Source = .screen) {
        guard isLive, usage != 0 else { return }
        onKey()
        onInput()
        modifiers.use()
        pressed[source, default: []].insert(usage)
        enqueue([.key(usage, true)])
    }

    func release(_ usage: UInt8, from source: Source = .screen) {
        guard isLive, pressed[source]?.remove(usage) != nil else { return }
        // Still down on the other keyboard.
        guard !pressed.values.contains(where: { $0.contains(usage) }) else { return }
        enqueue([.key(usage, false)])
        consumeModifiers()
    }

    func tap(_ usage: UInt8) {
        guard isLive else { return }
        onKey()
        strike(usage)
    }

    private func strike(_ usage: UInt8) {
        onInput()
        modifiers.use()
        enqueue([.key(usage, true), .pause(16), .key(usage, false)])
        consumeModifiers()
    }

    /// A combination, e.g. ⌘Space.
    func chord(_ held: Modifiers, _ usage: UInt8) {
        guard isLive else { return }
        onKey()
        onInput()
        let extra = held.subtracting(modifiers.active).usages
        enqueue(extra.map { .key($0, true) } + [.key(usage, true), .pause(30), .key(usage, false)] + extra.reversed().map { .key($0, false) })
        consumeModifiers()
    }

    func modifierDown(_ key: ModifierKeys.Key) {
        guard isLive else { return }
        onInput()
        apply(modifiers.down(key, at: ProcessInfo.processInfo.systemUptime))
    }

    func modifierUp(_ key: ModifierKeys.Key) {
        apply(modifiers.up(key, at: ProcessInfo.processInfo.systemUptime))
    }

    func modifierCancelled(_ key: ModifierKeys.Key) { apply(modifiers.cancel(key)) }

    func releaseModifiers() { apply(modifiers.releaseAll()) }

    /// A key or a click used up the modifiers meant for one.
    func consumeModifiers() { apply(modifiers.consume()) }

    private func apply(_ changes: [ModifierKeys.Change]) {
        enqueue(changes.map { .key($0.usage, $0.pressed) })
    }

    // MARK: Text

    /// Types `text` with the remote's layout. False when there is no
    /// session to type it in.
    @discardableResult
    func type(_ text: String) -> Bool {
        // Not from the text field: that one doesn't know of it.
        if text.contains(where: { table.strokes(for: $0) != nil }) { onKey() }
        return typeOut(text)
    }

    @discardableResult
    private func typeOut(_ text: String) -> Bool {
        guard isLive else { return false }
        guard !text.isEmpty else { return true }
        onInput()
        var steps: [Step] = [], missing: [Character] = [], count = 0
        // A modifier that's on goes with the first character only.
        var held = modifiers.active
        let once = modifiers.consume()
        for c in text {
            guard let strokes = table.strokes(for: c) else {
                if !missing.contains(c) { missing.append(c) }
                continue
            }
            for stroke in strokes {
                let extra = stroke.modifiers.subtracting(held).usages
                steps += extra.map { .key($0, true) } + [.key(stroke.usage, true), .pause(12), .key(stroke.usage, false)]
                steps += extra.reversed().map { .key($0, false) } + [.pause(8)]
            }
            steps.append(.typed)
            count += 1
            if count == 1, !once.isEmpty {
                steps += once.map { .key($0.usage, $0.pressed) }
                held = modifiers.active
            }
        }
        if count == 0 { steps += once.map { .key($0.usage, $0.pressed) } }
        if !missing.isEmpty { note(missing) }
        // Only what takes longer than a moment shows its progress.
        if count > 60 || progress != nil { progress = (progress?.typed ?? 0, (progress?.total ?? 0) + count) }
        enqueue(steps)
        return true
    }

    /// The characters the remote's layout has no keys for.
    func missing(in text: String) -> [Character] {
        text.reduce(into: []) { if table.strokes(for: $1) == nil, !$0.contains($1) { $0.append($1) } }
    }

    /// What changed in the text field: deletions, then text.
    func apply(_ edit: TextEdit) {
        guard isLive, !edit.isEmpty else { return }
        for _ in 0..<edit.deletions { strike(HID.backspace) }
        typeOut(edit.insertion)
    }

    /// Stops typing; what's down goes up.
    func cancelTyping() {
        worker?.cancel()
        worker = nil
        queue.removeAll()
        progress = nil
        // Modifiers too: one of theirs may have been in the queue.
        _ = modifiers.releaseAll()
        for usage in down.sorted(by: >) { emit(usage, false) }
    }

    private func note(_ missing: [Character]) {
        untypeable = missing.prefix(8).map(String.init).joined(separator: " ")
        clearNote?.cancel()
        clearNote = Task {
            try? await Task.sleep(for: .seconds(3.5))
            if !Task.isCancelled { untypeable = nil }
        }
    }

    // MARK: Queue

    private func enqueue(_ steps: [Step]) {
        guard !steps.isEmpty else { return }
        queue += steps
        if worker == nil { drain() }
    }

    /// Sends up to the next pause now, and the rest after it.
    private func drain() {
        while !queue.isEmpty {
            switch queue.removeFirst() {
            case .key(let usage, let pressed): emit(usage, pressed)
            case .typed:
                if let p = progress { progress = p.typed + 1 >= p.total ? nil : (p.typed + 1, p.total) }
            case .pause(let ms):
                worker = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(ms))
                    guard let self, !Task.isCancelled else { return }
                    self.worker = nil
                    self.drain()
                }
                return
            }
        }
    }

    private func emit(_ usage: UInt8, _ pressed: Bool) {
        if pressed { down.insert(usage) } else { down.remove(usage) }
        guard isLive else { return }
        if progress != nil { onInput() }
        send(EngineProtocol.key(hid: usage, pressed: pressed))
    }

    /// Everything up, on the remote too (leaving the app: the JetKVM never
    /// releases a modifier by itself).
    func releaseAll() {
        cancelTyping()
    }

    func tearDown() {
        isLive = false
        send = { _ in }
        onInput = {}
        onKey = {}
    }

    /// The session is gone; the JetKVM released the keys with it.
    private func forgetAll() {
        worker?.cancel()
        worker = nil
        queue.removeAll()
        progress = nil
        down.removeAll()
        pressed.removeAll()
        _ = modifiers.releaseAll()
    }
}
