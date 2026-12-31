import ApprovalKit
import Foundation

/// What the agent sees in the user's session, without any permission:
/// the frontmost app, windows at the prompt layer (owners and bounds; no
/// names, which would need Screen Recording), the main display, and the
/// keyboard. The daemon checks what it acts on (window owners by signature).
public struct AgentFacts: Codable, Equatable {
    public var frontmost: AppRef?
    /// Windows at OnePassword.layer, and the SecurityAgent's (any layer), in
    /// global top-left points.
    public var windows: [WindowFact]
    /// The main display in points: the JetKVM's absolute pointer spans it.
    public var display: ApprovalKit.Size?
    public var inputSource: String?
    /// Strokes per character the active input source's keys type.
    public var keyMap: [String: [Stroke]]?
    public var capsLock: Bool
    /// A key went down in the last `typingWindow` seconds, on any keyboard
    /// (the JetKVM's too). nil from an agent that doesn't say.
    public var typedLately: Bool?

    public static let typingWindow: Double = 2

    public init(frontmost: AppRef? = nil, windows: [WindowFact] = [], display: ApprovalKit.Size? = nil,
                inputSource: String? = nil, keyMap: [String: [Stroke]]? = nil, capsLock: Bool = false, typedLately: Bool? = false) {
        self.frontmost = frontmost; self.windows = windows; self.display = display
        self.inputSource = inputSource; self.keyMap = keyMap; self.capsLock = capsLock; self.typedLately = typedLately
    }
}

public struct AppRef: Codable, Equatable {
    public var pid: Int32
    public var bundle: String?
    public var name: String?
    public init(pid: Int32, bundle: String?, name: String?) { self.pid = pid; self.bundle = bundle; self.name = name }
}

public struct WindowFact: Codable, Equatable {
    public var number: Int
    public var pid: Int32
    public var owner: String?
    public var bundle: String?
    public var layer: Int
    public var x, y, w, h: Double
    /// The window's opacity (0: nobody sees it); nil from an agent that
    /// doesn't say.
    public var alpha: Double?
    /// When the agent first saw this window number, on its own clock that
    /// only goes forward, since it last saw the number missing. A window
    /// number that went away and came back (1Password reusing its window
    /// for the next prompt) gets a new value. nil from an agent that doesn't
    /// say.
    public var firstSeen: Double?

    public init(number: Int, pid: Int32, owner: String? = nil, bundle: String? = nil, layer: Int, x: Double, y: Double,
                w: Double, h: Double, alpha: Double? = nil, firstSeen: Double? = nil) {
        self.number = number; self.pid = pid; self.owner = owner; self.bundle = bundle; self.layer = layer
        self.x = x; self.y = y; self.w = w; self.h = h; self.alpha = alpha; self.firstSeen = firstSeen
    }

    public var rect: ApprovalKit.Rect { .init(x: x, y: y, w: w, h: h) }

    /// Every edge within `tolerance` points of `r`'s.
    public func hasFrame(_ r: ApprovalKit.Rect, tolerance: Double = 2) -> Bool {
        abs(x - r.x) <= tolerance && abs(y - r.y) <= tolerance && abs(x + w - r.x - r.w) <= tolerance
            && abs(y + h - r.y - r.h) <= tolerance
    }

    /// Someone can see it: a fully transparent window is no prompt.
    public var isVisible: Bool { alpha.map { $0 > 0 } ?? true }

    /// For the log: `81 (pid 7000) 400×346 at 552,301`.
    public var summary: String {
        func n(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v) }
        return "\(number) (pid \(pid)) \(n(w))×\(n(h)) at \(n(x)),\(n(y))" + (isVisible ? "" : ", transparent")
    }
}

/// The agent's window list, from the window server's (CGWindowListCopyWindowInfo):
/// windows at the prompt layer, 1Password's where it moves an answered
/// prompt, and the SecurityAgent's, with owner, bounds
/// and opacity. Never a window's name or pixels (those need Screen Recording).
public enum WindowList {
    public static func facts(_ list: [[String: Any]], bundle: (Int32) -> String?) -> [WindowFact] {
        list.compactMap { w in
            let owner = w["kCGWindowOwnerName"] as? String
            guard let layer = (w["kCGWindowLayer"] as? NSNumber)?.intValue,
                  layer == OnePassword.layer || owner.map(PasswordDialog.owners.contains) == true
                      || (layer == OnePassword.answeredLayer && owner == "1Password"),
                  let number = (w["kCGWindowNumber"] as? NSNumber)?.intValue,
                  let pid = (w["kCGWindowOwnerPID"] as? NSNumber)?.int32Value,
                  let bounds = w["kCGWindowBounds"] as? [String: Any],
                  let x = (bounds["X"] as? NSNumber)?.doubleValue, let y = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue else { return nil }
            return WindowFact(number: number, pid: pid, owner: owner, bundle: bundle(pid), layer: layer,
                              x: x, y: y, w: width, h: height, alpha: (w["kCGWindowAlpha"] as? NSNumber)?.doubleValue)
        }
    }
}

/// 1Password's access prompt ("1Password Access Requested", for the CLI, the
/// SSH agent or another app): a panel of the 1Password app at layer 101, 400
/// points wide and as high as its content. It has no margin, and neither it
/// nor a click on it brings 1Password to the front: while its password field
/// has the keyboard, macOS names the app in front as secure input's holder,
/// not 1Password (measured on macOS 27.3, 1Password 8.12.50).
public enum OnePassword {
    public static let bundle = "com.1password.1password"
    public static let team = "2BUA8C4S2C"
    /// The user's switch (JetKVM Setup › Approvals) that has the agent keep
    /// 1Password running, as `defaults write` sets it (RemoteInstall in the
    /// app writes the same).
    public static let keepRunningDomain = "xyz.scio.blitzkvm.remote"
    public static let keepRunningKey = "KeepOnePasswordRunning"
    public static let layer = 101
    /// Where 1Password moves its prompt once it was given a password, right
    /// or wrong: a prompt there hasn't gone (measured: after a wrong one it
    /// stays, 46 pt higher for the reason it shows).
    public static let answeredLayer = 3
    public static let width = 400.0
    /// Localizations may change the width a little.
    public static let widthTolerance = 0.15
    /// What a prompt's height may be: the measured ones, with room for a few
    /// more lines of text.
    public static let heights = 294.0...520.0
    /// Its heights, one text line being 21 pt: the CLI's prompt with one and
    /// two lines, the SSH agent's (it has a checkbox more) with one (derived)
    /// and two, and one more seen in the logs.
    public static let unlockedHeights = [325.0, 346, 370, 390, 395]
    /// The same prompts while 1Password is locked, with its password field:
    /// 56 pt higher (381 is derived), and one more seen (393). The two lists interleave, so a height
    /// alone says little about a prompt that isn't in them.
    public static let lockedHeights = [381.0, 393, 402, 426, 446]
    /// The password field's share of the locked prompt's height.
    public static let passwordRow = 56.0
    /// The default button ("Authorize") from the window's bottom right. The
    /// button row is the last thing in every prompt, 24…53 pt up. A 1Password
    /// from before may show it 61 pt up; in today's prompts that is the gap
    /// above the button.
    public static let buttonInsets: [(x: Double, y: Double)] = [(77, 40), (77, 61)]
    public static var buttonInset: (x: Double, y: Double) { buttonInsets[0] }
    /// The clicks on the button, in turn, until the prompt goes. Never a
    /// third: once the approved prompt went, a click more could authorize
    /// the next one in its place.
    public static let buttonTries = [0, 1]

    /// The prompts in `facts` whose owner the evidence checked as 1Password.
    public static func prompts(in ev: ScreenEvidence) -> [WindowFact] {
        guard let facts = ev.facts else { return [] }
        return prompts(in: facts) { ev.onePassword.contains($0) }
    }

    public static func isPromptShaped(_ w: WindowFact) -> Bool {
        w.layer == layer && w.isVisible && abs(w.w - width) <= width * widthTolerance && heights.contains(w.h)
    }

    /// The whole window is on the main display: only there can the JetKVM's
    /// pointer click it.
    public static func isOnDisplay(_ r: ApprovalKit.Rect, _ d: ApprovalKit.Size) -> Bool {
        d.w > 0 && d.h > 0 && r.x >= 0 && r.y >= 0 && r.x + r.w <= d.w && r.y + r.h <= d.h
    }

    /// Whether a prompt that just came up is a locked one, and so what its
    /// ask takes. A locked prompt's password field takes the keyboard as the
    /// prompt shows; an unlocked prompt has no field (measured). `held`: some
    /// process holds secure input; `lately`: only since the prompt came. The
    /// measured heights count too, should the field have lost the keyboard
    /// before anyone looked.
    public static func isLocked(_ w: WindowFact, held: Bool, lately: Bool) -> Bool {
        func distance(_ heights: [Double]) -> Double { heights.map { abs(w.h - $0) }.min() ?? .infinity }
        let known = distance(lockedHeights) <= 2 && distance(unlockedHeights) > 2
        return known || (held && (lately || distance(lockedHeights) < distance(unlockedHeights)))
    }

    /// The title, from the window's top left: a click there takes the
    /// keyboard from the password field and does nothing else in any prompt.
    public static func titleSpot(_ r: ApprovalKit.Rect) -> (x: Double, y: Double) { (r.w / 2, 44) }

    /// The password field of a locked prompt, 68…109 pt from the bottom: a
    /// click there gives it the keyboard. Near its top and right, clear of
    /// where the SSH agent's unlocked prompt has its "approve for all
    /// applications" checkbox (78…96 pt up).
    public static func fieldSpot(_ r: ApprovalKit.Rect) -> (x: Double, y: Double) { (r.w - 80, r.h - 104) }

    /// The prompts in `facts` whose owner's signature `isOnePassword`
    /// confirms (by pid, on the daemon's side).
    public static func prompts(in facts: AgentFacts, isOnePassword: (Int32) -> Bool) -> [WindowFact] {
        facts.windows.filter { isPromptShaped($0) && isOnePassword($0.pid) }
    }

    /// The button's center as fractions of the main display, which the
    /// JetKVM's absolute pointer spans; nil unless the whole window is on it.
    public static func buttonPoint(window r: ApprovalKit.Rect, display d: ApprovalKit.Size,
                                   inset: (x: Double, y: Double) = buttonInsets[0]) -> ApprovalKit.Point? {
        point(window: r, display: d, at: (r.w - inset.x, r.h - inset.y))
    }

    /// A spot in the window (from its top left) as fractions of the main
    /// display; nil unless the whole window is on it.
    public static func point(window r: ApprovalKit.Rect, display d: ApprovalKit.Size,
                             at p: (x: Double, y: Double)) -> ApprovalKit.Point? {
        guard isOnDisplay(r, d), p.x > 0, p.x < r.w, p.y > 0, p.y < r.h else { return nil }
        return ApprovalKit.Point(x: (r.x + p.x) / d.w, y: (r.y + p.y) / d.h)
    }
}

/// macOS's password dialogs as the agent sees them.
public enum PasswordDialog {
    /// Owner names of the SecurityAgent's processes (CGWindowList's owner).
    public static let owners: Set<String> = ["SecurityAgent", "SecurityAgentHelper", "authorizationhost"]
    /// Smaller than this, a window has no room for a password field.
    public static let minSize = (w: 120.0, h: 60.0)

    /// The dialog windows of the process holding secure input: its windows
    /// someone can see, large enough for a password field. A transparent or
    /// tiny window of the same process is no second dialog.
    public static func windows(in facts: AgentFacts, pid: Int32) -> [WindowFact] {
        facts.windows.filter {
            $0.pid == pid && $0.layer != OnePassword.layer && $0.isVisible && $0.w >= minSize.w && $0.h >= minSize.h
        }
    }

    /// Every dialog-sized window of a SecurityAgent process the agent sees,
    /// whoever has the keyboard.
    public static func visible(in facts: AgentFacts) -> [WindowFact] {
        facts.windows.filter {
            $0.owner.map(owners.contains) == true && $0.layer != OnePassword.layer && $0.isVisible
                && $0.w >= minSize.w && $0.h >= minSize.h
        }
    }
}

/// The processes whose password fields the daemon types into, by signature.
public enum Holders {
    public static let securityAgent: Set<String> = ["com.apple.SecurityAgent", "com.apple.SecurityAgentHelper",
                                                    "com.apple.authorizationhost"]
    public static let loginWindow: Set<String> = ["com.apple.loginwindow"]
}
