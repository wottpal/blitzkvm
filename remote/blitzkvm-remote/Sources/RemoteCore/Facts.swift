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
/// windows at the prompt layer and the SecurityAgent's, with owner, bounds
/// and opacity. Never a window's name or pixels (those need Screen Recording).
public enum WindowList {
    public static func facts(_ list: [[String: Any]], bundle: (Int32) -> String?) -> [WindowFact] {
        list.compactMap { w in
            let owner = w["kCGWindowOwnerName"] as? String
            guard let layer = (w["kCGWindowLayer"] as? NSNumber)?.intValue,
                  layer == OnePassword.layer || owner.map(PasswordDialog.owners.contains) == true,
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

/// 1Password's CLI access prompt ("1Password Access Requested"): a window of
/// the 1Password app at layer 101, about 400×346 points (with a
/// transparent margin), that doesn't take the keyboard.
public enum OnePassword {
    public static let bundle = "com.1password.1password"
    public static let team = "2BUA8C4S2C"
    /// The user's switch (JetKVM Setup › Approvals) that has the agent keep
    /// 1Password running, as `defaults write` sets it (RemoteInstall in the
    /// app writes the same).
    public static let keepRunningDomain = "xyz.scio.blitzkvm.remote"
    public static let keepRunningKey = "KeepOnePasswordRunning"
    public static let layer = 101
    public static let size = (w: 400.0, h: 346.0)
    /// With 1Password locked, the prompt shows its password field too, in a
    /// taller window (measured on macOS 27).
    public static let lockedSize = (w: 400.0, h: 402.0)
    /// Localizations change the size a little.
    public static let sizeTolerance = 0.15
    /// The default button ("Authorize") from the window's bottom right. The
    /// window keeps its size while the panel inside grows with its text:
    /// the button sits 61 pt up with a one-line requester, 40 pt with two
    /// (measured on macOS 27). A miss lands on the panel's own body.
    public static let buttonInsets: [(x: Double, y: Double)] = [(77, 61), (77, 40)]
    public static var buttonInset: (x: Double, y: Double) { buttonInsets[0] }
    /// The clicks on the button, in turn, until the prompt goes: the one-line
    /// place, then the two-line place. Never a third: once the approved
    /// prompt went, a click more could authorize the next one in its place.
    /// If the first click only brought 1Password to the front, the approval
    /// fails and the prompt is asked for once more.
    public static let buttonTries = [0, 1]

    /// The prompts in `facts` whose owner the evidence checked as 1Password.
    public static func prompts(in ev: ScreenEvidence) -> [WindowFact] {
        guard let facts = ev.facts else { return [] }
        return prompts(in: facts) { ev.onePassword.contains($0) }
    }

    public static func isPromptShaped(_ w: WindowFact) -> Bool {
        w.layer == layer && w.isVisible && [size, lockedSize].contains { s in
            abs(w.w - s.w) <= s.w * sizeTolerance && abs(w.h - s.h) <= s.h * sizeTolerance
        }
    }

    /// The whole window is on the main display: only there can the JetKVM's
    /// pointer click it.
    public static func isOnDisplay(_ r: ApprovalKit.Rect, _ d: ApprovalKit.Size) -> Bool {
        d.w > 0 && d.h > 0 && r.x >= 0 && r.y >= 0 && r.x + r.w <= d.w && r.y + r.h <= d.h
    }

    /// The prompt with 1Password's password field (1Password is locked).
    public static func isLocked(_ w: WindowFact) -> Bool { abs(w.h - lockedSize.h) < abs(w.h - size.h) }

    /// Where a click gives the locked prompt's password field the keyboard
    /// (the prompt doesn't take it by itself), from the window's top left:
    /// the title, which does nothing else, then the field, 100 pt from the
    /// bottom with a one- or two-line requester.
    public static func focusSpots(_ r: ApprovalKit.Rect) -> [(x: Double, y: Double)] {
        [(r.w / 2, 44), (r.w / 2, r.h - 100)]
    }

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

    /// An app of the user's to bring to the front (ScreenPlan.otherApp):
    /// not 1Password, not macOS's dialogs or the login window.
    public static func isUserApp(_ app: AppRef) -> Bool {
        guard let bundle = app.bundle else { return false }
        return bundle != OnePassword.bundle && !securityAgent.contains(bundle) && !loginWindow.contains(bundle)
    }
}
