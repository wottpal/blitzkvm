import RemoteControlKit
import UIKit

/// The session's one first responder: takes iOS's keyboard, dictation and a
/// connected keyboard, and hands on what they mean for the remote computer.
/// It stays first responder with the keyboard hidden, so connected keys
/// always work.
///
/// iOS's keyboard edits a text, a computer takes keys. So this is a text
/// view with a text nobody sees, and what changes in it is typed: that way
/// deleting, dictation that corrects itself and keyboards that compose
/// (Korean, Pinyin) come out right. The text begins with spaces, since iOS
/// repeats Delete only while there is something to delete.
@MainActor
final class KeyCapture: UITextView, UITextViewDelegate {
    var onEdit: (TextEdit) -> Void = { _ in }
    var onKey: (_ usage: UInt8, _ pressed: Bool) -> Void = { _, _ in }
    /// How many characters the remote gets for one: deleting takes back that
    /// many, none for an emoji its keyboard doesn't have.
    var typedLength: (Character) -> Int = { _ in 1 }
    /// Text being composed that the remote hasn't got yet.
    var onComposing: (String?) -> Void = { _ in }
    private static let padding = String(repeating: " ", count: 120)

    private var sent = padding
    /// What each character of `sent` was on the remote: this many. The
    /// padding stands for text that's there anyway.
    private var lengths = Array(repeating: 1, count: padding.count)
    private var pressed: Set<UInt8> = []
    private var refill: DispatchWorkItem?
    private let noKeyboard = UIView()

    var showsKeyboard = false {
        didSet {
            guard showsKeyboard != oldValue else { return }
            inputView = showsKeyboard ? nil : noKeyboard
            reloadInputViews()
        }
    }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1), textContainer: nil)
        delegate = self
        text = sent
        inputView = noKeyboard
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        keyboardAppearance = .dark
        textColor = .clear
        backgroundColor = .clear
        tintColor = .clear
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // No editing gestures or menus: three fingers are swipes here.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    override func caretRect(for position: UITextPosition) -> CGRect { .zero }

    func textViewDidChange(_ textView: UITextView) {
        // Composed text goes out once it's final.
        if let marked = markedTextRange, !marked.isEmpty {
            onComposing(text(in: marked))
            return
        }
        onComposing(nil)
        let now = text ?? ""
        var edit = TextEdit(from: sent, to: now)
        let deleted = min(edit.deletions, lengths.count)
        edit.deletions = lengths.suffix(deleted).reduce(0, +)
        lengths.removeLast(deleted)
        lengths += edit.insertion.map(typedLength)
        sent = now
        if !edit.isEmpty { onEdit(edit) }
        scheduleRefill()
    }

    /// Starts over with only the padding once typing pauses, or when little
    /// of it is left, and still knows what its last characters are on the
    /// remote. Not while something is composed or dictated: that
    /// would end it.
    private func scheduleRefill() {
        refill?.cancel()
        let urgent = sent.count < 24
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.markedTextRange == nil, self.textInputMode?.primaryLanguage != "dictation", self.sent != Self.padding else { return }
            let last = self.lengths.suffix(60)
            self.lengths = Array(repeating: 1, count: Self.padding.count - last.count) + last
            self.sent = Self.padding
            self.text = Self.padding
        }
        refill = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (urgent ? 0 : 1.5), execute: work)
    }

    // MARK: A connected keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = presses.filter { press in
            guard let usage = Self.usage(press) else { return true }
            if pressed.insert(usage).inserted { onKey(usage, true) }
            return false
        }
        // Never both: the text view would type it a second time.
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = lift(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = lift(presses)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }

    private func lift(_ presses: Set<UIPress>) -> Set<UIPress> {
        presses.filter { press in
            guard let usage = Self.usage(press) else { return true }
            if pressed.remove(usage) != nil { onKey(usage, false) }
            return false
        }
    }

    /// UIKit's key codes are HID usages: what the JetKVM sends on.
    private static func usage(_ press: UIPress) -> UInt8? {
        press.key.flatMap { UInt8(exactly: $0.keyCode.rawValue) }
    }

    func releaseKeys() {
        for usage in pressed { onKey(usage, false) }
        pressed.removeAll()
    }

    func tearDown() {
        releaseKeys()
        refill?.cancel()
        onEdit = { _ in }
        onKey = { _, _ in }
        onComposing = { _ in }
        typedLength = { _ in 1 }
    }

    override func resignFirstResponder() -> Bool {
        releaseKeys()
        return super.resignFirstResponder()
    }
}
