import ApprovalKit
import Foundation

/// What the daemon sees right now: root-read console state (secure input,
/// lock) with the signature of the secure-input holder, and the agent's
/// latest facts.
public struct ScreenEvidence {
    public var console: ConsoleState
    public var holder: CodeIdentity?
    public var facts: AgentFacts?
    /// The agent answered the refresh: its facts are from just now, not
    /// up to half a second old. A click needs this: on a prompt that went
    /// away meanwhile it would land on whatever lies beneath.
    public var fresh: Bool
    /// The owners of prompt-shaped windows in `facts` whose signature is
    /// 1Password's, checked for this evidence (by pid, as root).
    public var onePassword: Set<Int32>

    public init(console: ConsoleState, holder: CodeIdentity? = nil, facts: AgentFacts? = nil, fresh: Bool = true,
                onePassword: Set<Int32> = []) {
        self.console = console; self.holder = holder; self.facts = facts; self.fresh = fresh
        self.onePassword = onePassword
    }

    /// For the log: what was seen, never what was typed.
    public var summary: String {
        var s = "console uid \(console.uid.map(String.init) ?? "none")" + (console.locked ? ", locked" : "")
        if let pid = console.secureInputPID {
            s += ", secure input pid \(pid) (\(holder?.identifier ?? "unsigned"))"
        } else {
            s += ", no secure input"
        }
        guard let facts else { return s + "; no agent" }
        s += fresh ? "; agent fresh" : "; agent's facts not from now"
        if let d = facts.display { s += ", display \(Int(d.w))×\(Int(d.h))" }
        s += ", windows [" + facts.windows.map(\.summary).joined(separator: "; ") + "]"
        if facts.capsLock { s += ", Caps Lock" }
        if facts.keyMap?.isEmpty != false { s += ", no key map" }
        return s
    }
}

/// The broker's `stepped`: for a secret step, `typed` counts the
/// characters fully typed, also when it failed or was aborted.
public struct StepOutcome: Equatable {
    public var ok: Bool
    public var error: String?
    public var typed: Int?

    public init(ok: Bool, error: String? = nil, typed: Int? = nil) { self.ok = ok; self.error = error; self.typed = typed }

    public static let ok = StepOutcome(ok: true)
    public static func failed(_ error: String, typed: Int? = nil) -> StepOutcome { StepOutcome(ok: false, error: error, typed: typed) }
}

/// The driver's hands and eyes: the daemon in production, a script in tests.
public protocol ScreenIO: AnyObject {
    /// Evidence from now. With `refresh` the daemon asks the agent for its
    /// facts first (and waits for them a moment); without, the facts are the
    /// agent's last and never count as fresh.
    func evidence(refresh: Bool) -> ScreenEvidence
    /// The console as root reads it now, straight from the IORegistry:
    /// cheap enough to watch while a secret is typed.
    func liveConsole() -> ConsoleState
    /// Sends a step to the broker; the ticket waits for its `stepped`.
    func start(_ step: Step) -> Int
    /// The step's outcome, waiting at most `timeout`; nil while none came.
    func wait(_ ticket: Int, timeout: TimeInterval) -> StepOutcome?
    /// Has the broker stop this request's running step at once (`abort`).
    func abort()
    /// Brings an app back to the front (through the agent).
    func activate(_ app: AppRef)
    func pause(_ seconds: TimeInterval)
    /// Seconds on a clock that only goes forward: every wait is measured on
    /// it, so a slow agent can't stretch one.
    func now() -> TimeInterval
    /// A line for the log: what the driver saw and did, never a secret (it
    /// has none).
    func log(_ line: String)
}

extension ScreenIO {
    public func evidence() -> ScreenEvidence { evidence(refresh: true) }
}

/// What an approved screen ask is about, from the evidence it was raised on.
public struct ScreenPlan {
    public var kind: String
    /// onepassword: the prompt as it was when the ask was raised. Its number,
    /// owner, `firstSeen` and frame say which prompt was approved; every
    /// click checks them again. securityagent: the dialog's window, bound
    /// while the ask waited.
    public var window: WindowFact?
    public var display: ApprovalKit.Size?
    /// securityagent: the dialog's process.
    public var holderPID: Int32?
    /// The approval carries a secret (its length isn't known: it is padded).
    public var hasSecret: Bool
    /// The app to bring back once 1Password took the front.
    public var previousApp: AppRef?
    /// onepassword: an app other than 1Password the user had in front lately
    /// (the previous app, or the last one the agent saw). With it in front
    /// 1Password must let go of the keyboard, before its locked prompt is
    /// clicked while it already held it.
    public var otherApp: AppRef?
    /// The console user when it was raised: a user switch ends the plan.
    public var consoleUID: uid_t?
    /// When the approval came (ScreenIO.now): the broker takes steps for a
    /// minute from then.
    public var approved: TimeInterval?

    public init(kind: String, window: WindowFact? = nil, display: ApprovalKit.Size? = nil, holderPID: Int32? = nil,
                hasSecret: Bool = false, previousApp: AppRef? = nil, otherApp: AppRef? = nil, consoleUID: uid_t? = nil,
                approved: TimeInterval? = nil) {
        self.kind = kind; self.window = window; self.display = display; self.holderPID = holderPID
        self.hasSecret = hasSecret; self.previousApp = previousApp; self.otherApp = otherApp; self.consoleUID = consoleUID
        self.approved = approved
    }
}

/// Acts on an approved screen ask, step by step. Before every step it
/// checks fresh evidence and gives up (`done` with ok false) if the screen
/// isn't what was approved; a click goes only on the approved prompt, in
/// the place it was approved in, while its owner's signature still checks
/// out; a secret goes only into a password field whose holder it checked by
/// signature. While the broker types, the driver watches secure input
/// itself every 20 ms and aborts the step the moment the holder or the lock
/// changes. Success is said only on evidence that the prompt took what it
/// was given: it went, or the lock did.
public final class ScreenDriver {
    public struct Tuning {
        public var poll: TimeInterval = 0.2
        public var watch: TimeInterval = 0.02
        public var promptGone: TimeInterval = 2
        /// How long another app may take to come to the front, and
        /// 1Password then to let go of the keyboard, and how long it must
        /// stay let go.
        public var letGo: TimeInterval = 1.5
        public var letGoSteady: TimeInterval = 0.15
        /// How long the driver waits for nobody to type before it moves the
        /// front away from a 1Password field that has the keyboard.
        public var keysQuiet: TimeInterval = 4
        public var accepted: TimeInterval = 5
        public var wake: TimeInterval = 3
        public var unlocked: TimeInterval = 10
        public var capsLock: TimeInterval = 1
        public var stepTimeout: TimeInterval = 25
        /// How often the driver looks after a click: each look asks the
        /// agent, which so sees a prompt that goes and another that comes in
        /// its window a moment later.
        public var clickPoll: TimeInterval = 0.05
        /// How long a dialog or the lock must stay gone before the password
        /// counts as taken (a wrong one shakes a dialog, and secure input
        /// may leave it for a moment).
        public var settle: TimeInterval = 1
        /// How long the agent may take to answer a refresh, and how long a
        /// step that needs its answer keeps asking.
        public var refresh: TimeInterval = 0.5
        public var agentWait: TimeInterval = 2
        /// From the approval, the latest a step may start (and the latest
        /// its answer is waited for) and the latest a wait may end: the
        /// broker takes steps for 60 s, then fails the request by itself.
        public var lastStep: TimeInterval = 50
        public var lastWait: TimeInterval = 57
        public init() {}
    }

    public struct Failure: Error, Equatable {
        public var note: String
        /// The reason was technical, not the answer: asking again may work.
        public var again: Bool

        init(_ note: String, again: Bool = true) {
            self.note = note; self.again = again
        }
    }

    /// How the plan ended, for the broker's `done` and the daemon's next ask.
    public struct Report: Equatable {
        public var ok: Bool
        public var note: String
        public var again = false
    }

    static let returnKey: Stroke = [0x28, 0], capsLock: Stroke = [0x39, 0], shiftTap: Stroke = [0, KeyLayout.shift]

    let io: ScreenIO
    let plan: ScreenPlan
    let tuning: Tuning
    /// The evidence the last step was decided on, for the log.
    private var last: ScreenEvidence?
    private let started: TimeInterval

    public init(io: ScreenIO, plan: ScreenPlan, tuning: Tuning = Tuning()) {
        self.io = io; self.plan = plan; self.tuning = tuning
        started = io.now()
    }

    /// Runs the plan.
    public func run() -> Report {
        if let approved = plan.approved, started - approved > 1 {
            io.log(String(format: "starts %.1f s after the approval (another approval was on the screen)", started - approved))
        }
        do {
            let note: String
            switch plan.kind {
            case Kind.onePassword: note = try onePassword()
            case Kind.securityAgent: note = try securityAgent()
            case Kind.unlock: note = try unlock()
            default: return Report(ok: false, note: "nothing to do on the screen for \(plan.kind)")
            }
            io.log(String(format: "done in %.1f s: %@", io.now() - started, note))
            return Report(ok: true, note: note)
        } catch let f as Failure {
            // The reason, and what the screen looked like: the approver gets
            // the note, the log gets both.
            io.log(String(format: "failed after %.1f s: %@ [%@]", io.now() - started, f.note, last?.summary ?? "nothing seen"))
            return Report(ok: false, note: f.note, again: f.again)
        } catch {
            return Report(ok: false, note: "\(error)")
        }
    }

    func look(refresh: Bool = true) -> ScreenEvidence {
        let ev = io.evidence(refresh: refresh)
        last = ev
        return ev
    }

    /// Evidence the agent answered for, for a step that needs it. An agent
    /// that is slow once or away for a moment (its loop was busy, it
    /// reconnects) is asked again for a while before the step gives up.
    func lookFresh() -> ScreenEvidence {
        let since = io.now()
        var ev = look()
        var asked = 1
        while !ev.fresh, io.now() - since < tuning.agentWait {
            io.pause(tuning.poll)
            ev = look()
            asked += 1
        }
        if asked > 1 {
            io.log(String(format: "the agent %@ after %.1f s (asked %d times)", ev.fresh ? "answered" : "didn't answer", io.now() - since, asked))
        }
        return ev
    }

    // MARK: Plans

    /// The console belongs to the user it did when the ask was raised.
    func sameUser(_ ev: ScreenEvidence) -> Bool {
        plan.consoleUID == nil || ev.console.uid == plan.consoleUID
    }

    func onePassword() throws -> String {
        guard let asked = plan.window else { throw Failure("no prompt to act on", again: false) }
        /// The place the approval is for: the prompt's frame as first seen
        /// for this ask (the approver saw it in the ask's evidence). Only
        /// once 1Password took its password may it become the unlocked
        /// prompt around the same centre.
        var frame = asked.rect
        /// The same window: number, owner, and when the agent first saw it
        /// (if it says), so not a window that went and came back.
        func same(_ w: WindowFact) -> Bool { w.pid == asked.pid && (asked.firstSeen == nil || w.firstSeen == asked.firstSeen) }
        /// The approved prompt as it is now: the same window, whose owner's
        /// signature the daemon checked for this evidence, still a prompt,
        /// in the approved place. nil when it changed, went away, or the
        /// agent didn't say.
        func prompt(_ ev: ScreenEvidence) -> WindowFact? {
            guard ev.fresh, let w = ev.facts?.windows.first(where: { $0.number == asked.number }), same(w),
                  ev.onePassword.contains(w.pid), OnePassword.isPromptShaped(w), w.hasFrame(frame) else { return nil }
            return w
        }
        /// The agent says so, just now: no word from it is no sign that the
        /// prompt went.
        func gone(_ ev: ScreenEvidence) -> Bool {
            ev.fresh && ev.facts.map { f in !f.windows.contains { $0.number == asked.number } } == true
        }
        /// Its window is there, the agent says just now, but it isn't the
        /// approved prompt any more: moved, resized, another owner, or
        /// another window under the same number.
        func changed(_ ev: ScreenEvidence) -> Bool { ev.fresh && ev.facts != nil && !gone(ev) && prompt(ev) == nil }
        func holdsKeyboard(_ ev: ScreenEvidence) -> Bool {
            sameUser(ev) && ev.console.secureInputPID == asked.pid
                && ev.holder?.isDeveloper(team: OnePassword.team, identifier: OnePassword.bundle) == true
        }
        /// More than one prompt is up: a password or a Return could go into
        /// the other one.
        func alone(_ ev: ScreenEvidence) -> Bool { OnePassword.prompts(in: ev).count == 1 }
        let twoPrompts = "more than one 1Password prompt is up; nothing was typed"
        var clicked = false
        /// One click on the prompt where it is now. The spot is a place in
        /// the window, from its top left.
        func click(_ name: String, _ spot: (ApprovalKit.Rect) -> (x: Double, y: Double)) throws {
            let ev = lookFresh()
            guard sameUser(ev) else { throw Failure("another user has the console; nothing was clicked", again: false) }
            guard !ev.console.locked else { throw Failure("the screen locked") }
            guard ev.fresh, let facts = ev.facts else { throw Failure("the agent didn't answer in time; nothing was clicked") }
            guard let now = prompt(ev) else {
                throw Failure(gone(ev) ? "the 1Password prompt went away" : "the 1Password prompt changed; nothing was clicked")
            }
            let at = spot(now.rect)
            guard let display = facts.display, let point = OnePassword.point(window: now.rect, display: display, at: at) else {
                throw Failure("the 1Password prompt isn't on the main display")
            }
            io.log(String(format: "click on %@ at %.0f,%.0f in window %@ on %.0f×%.0f", name, at.x, at.y, now.summary,
                          display.w, display.h))
            // Sent is clicked, whatever the JetKVM answers.
            clicked = true
            try step(Step(click: point))
        }
        typealias Spot = (name: String, at: (ApprovalKit.Rect) -> (x: Double, y: Double))
        /// Clicks the spots in turn until `answered`; each click first
        /// checks that the prompt is still the approved one, and the looks
        /// in between come quickly, so a prompt that goes is seen going.
        func clickUntil(_ spots: [Spot], _ answered: (ScreenEvidence) -> Bool) throws -> ScreenEvidence {
            var ev = last ?? look()
            for spot in spots {
                try click(spot.name, spot.at)
                let since = io.now()
                ev = waitUntil(tuning.promptGone, poll: tuning.clickPoll, answered)
                io.log(String(format: answered(ev) ? "answered %.1f s after the click" : "nothing happened in %.1f s",
                              io.now() - since))
                if answered(ev) { break }
            }
            return ev
        }
        let buttons: [Spot] = OnePassword.buttonTries.map { i in
            let inset = OnePassword.buttonInsets[i]
            return ("the button (\(Int(inset.x)),\(Int(inset.y)) from the bottom right)", { ($0.w - inset.x, $0.h - inset.y) })
        }
        let focus: [Spot] = [("the title", { OnePassword.focusSpots($0)[0] }), ("the password field", { OnePassword.focusSpots($0)[1] })]
        func quiet(_ ev: ScreenEvidence, _ note: String) -> Failure {
            Failure(ev.fresh ? note : "the agent went quiet; the 1Password prompt may still be there")
        }

        /// 1Password was in front when another app was brought there to make
        /// it let go of the keyboard.
        var restoreOnePassword = false
        // 1Password gets the front with the first click: whatever happens
        // after one, give it back. Before one, 1Password gets the front back
        // if another app took it to make it let go.
        defer {
            if clicked, let app = plan.previousApp, app.bundle != OnePassword.bundle {
                io.activate(app)
            } else if !clicked, restoreOnePassword {
                io.activate(AppRef(pid: asked.pid, bundle: OnePassword.bundle, name: "1Password"))
            }
        }
        var ev = lookFresh()
        guard sameUser(ev) else { throw Failure("another user has the console; nothing was clicked", again: false) }
        guard !ev.console.locked else { throw Failure("the screen locked") }
        guard ev.fresh, ev.facts != nil else { throw Failure("the agent didn't answer in time; nothing was clicked") }
        guard let now = prompt(ev) else {
            throw Failure(gone(ev) ? "the 1Password prompt went away" : "the 1Password prompt changed; nothing was clicked")
        }
        // 1Password had the keyboard before any click (a field of its main
        // window, or stuck): its holding it after one says nothing about the
        // prompt.
        let heldBefore = holdsKeyboard(ev)
        guard OnePassword.isLocked(now) else {
            // Unlocked: a click on the button, and nothing is ever typed.
            ev = try clickUntil(buttons) { gone($0) || changed($0) || (!heldBefore && holdsKeyboard($0)) }
            if gone(ev) { return "authorized" }
            if changed(ev) { throw Failure("the 1Password prompt changed after the click; nothing more was clicked") }
            if !heldBefore, holdsKeyboard(ev) {
                // Its password goes only into the locked prompt's field: one
                // of its other fields may have the keyboard now.
                throw Failure("1Password took the keyboard, but its prompt isn't the locked one; nothing was typed", again: false)
            }
            throw quiet(ev, "the 1Password prompt is still there")
        }
        // 1Password is locked and the prompt shows its password field, which
        // gets the keyboard only once the prompt is clicked.
        guard plan.hasSecret else { throw Failure("1Password is locked; approve again with its password attached") }
        // The click has to be what gives 1Password the keyboard. Where it
        // holds it already (its locked main window's password field has it,
        // or its secure input is stuck), another app in front must make it
        // let go first: a field gives secure input up when its app goes to
        // the back, a stuck one doesn't. Once it let go, the keyboard it
        // takes with the click is one of its password fields; while it is
        // locked (checked before the password and before Return) each of
        // them is an unlock field for this password: the prompt's, or its
        // main window's.
        func letGo(to other: AppRef) throws {
            let name = other.name ?? other.bundle ?? "pid \(other.pid)"
            guard alone(ev) else { throw Failure(twoPrompts) }
            // Its field may have the keyboard because someone types into it
            // right now (their own password, at the Mac or through the
            // JetKVM): moving the front would take the rest of what they
            // type to the other app. Only once nobody typed for a while.
            ev = waitUntil(tuning.keysQuiet) { gone($0) || changed($0) || !holdsKeyboard($0) || ($0.fresh && $0.facts?.typedLately == false) }
            guard !gone(ev) else { throw Failure("the 1Password prompt went away") }
            guard !changed(ev) else { throw Failure("the 1Password prompt changed; nothing was clicked") }
            guard holdsKeyboard(ev) else { return io.log("1Password let go of the keyboard by itself") }
            guard ev.fresh, ev.facts?.typedLately == false else {
                throw Failure("someone is typing on the computer; nothing was clicked")
            }
            io.log("1Password has the keyboard already: bringing \(name) to the front so it lets go")
            restoreOnePassword = ev.facts?.frontmost?.pid == asked.pid
            io.activate(other)
            let since = io.now()
            func otherInFront(_ ev: ScreenEvidence) -> Bool {
                ev.fresh && ev.facts?.frontmost.map { $0.pid == other.pid || ($0.bundle != nil && $0.bundle == other.bundle) } == true
            }
            ev = waitUntil(tuning.letGo, poll: tuning.clickPoll) { gone($0) || changed($0) || otherInFront($0) }
            guard !gone(ev) else { throw Failure("the 1Password prompt went away") }
            guard !changed(ev) else { throw Failure("the 1Password prompt changed; nothing was clicked") }
            guard otherInFront(ev) else { throw Failure("\(name) didn't come to the front; nothing was clicked") }
            // Let go, and for a moment: a field that only blinked gives no
            // word on where the keyboard is.
            var free: TimeInterval?
            ev = waitUntil(tuning.letGo, poll: tuning.clickPoll) { e in
                if gone(e) || changed(e) { return true }
                guard otherInFront(e), !holdsKeyboard(e) else {
                    free = nil
                    return false
                }
                free = free ?? io.now()
                return io.now() - free! >= tuning.letGoSteady
            }
            guard !gone(ev) else { throw Failure("the 1Password prompt went away") }
            guard !changed(ev) else { throw Failure("the 1Password prompt changed; nothing was clicked") }
            guard let free, io.now() - free >= tuning.letGoSteady else {
                throw Failure("1Password kept the keyboard with another app in front; nothing was typed", again: false)
            }
            io.log(String(format: "1Password let go of the keyboard %.1f s after %@ was asked to the front", free - since, name))
        }
        if heldBefore {
            guard let other = plan.otherApp, other.bundle != OnePassword.bundle else {
                throw Failure("1Password had the keyboard before the click; nothing was typed")
            }
            try letGo(to: other)
        }
        /// 1Password in front, as it is whenever one of its fields has the
        /// keyboard (a stuck secure input aside).
        func inFront(_ ev: ScreenEvidence) -> Bool { ev.facts?.frontmost?.pid == asked.pid }
        guard alone(ev) else { throw Failure(twoPrompts) }
        ev = try clickUntil(focus) { gone($0) || changed($0) || holdsKeyboard($0) }
        guard !gone(ev) else { throw Failure("the 1Password prompt went away") }
        guard !changed(ev) else { throw Failure("the 1Password prompt changed; nothing was typed") }
        guard holdsKeyboard(ev) else { throw Failure("1Password's password field didn't take the keyboard; nothing was typed") }
        guard alone(ev) else { throw Failure(twoPrompts) }
        // Only into the approved locked prompt's field, while it is the only
        // prompt up.
        func ready(_ ev: ScreenEvidence) -> Bool {
            holdsKeyboard(ev) && inFront(ev) && !ev.console.locked && prompt(ev).map(OnePassword.isLocked) == true && alone(ev)
        }
        try typeSecret(ready)
        try press(Self.returnKey, agent: true, ready)
        // Taken: the prompt goes, or 1Password lets go of the keyboard and
        // its prompt becomes the unlocked one. Letting go alone isn't: a
        // wrong password shakes the prompt, and secure input may leave it
        // for a moment.
        ev = waitUntil(tuning.accepted) { gone($0) || !holdsKeyboard($0) }
        if gone(ev) { return "unlocked 1Password and authorized" }
        guard !holdsKeyboard(ev) else { throw Failure("1Password didn't take the password", again: false) }
        /// The approved prompt, now the unlocked one: as wide and around
        /// the same centre (it mostly goes by itself a moment later).
        func reshaped(_ ev: ScreenEvidence) -> WindowFact? {
            guard ev.fresh, let w = ev.facts?.windows.first(where: { $0.number == asked.number }), same(w),
                  ev.onePassword.contains(w.pid), OnePassword.isPromptShaped(w), !OnePassword.isLocked(w),
                  abs(w.w - frame.w) <= 2, abs(w.x - frame.x) <= 2, abs(w.y + w.h / 2 - frame.y - frame.h / 2) <= 2 else { return nil }
            return w
        }
        ev = waitUntil(tuning.promptGone, poll: tuning.clickPoll) { gone($0) || reshaped($0) != nil || holdsKeyboard($0) }
        if gone(ev) { return "unlocked 1Password and authorized" }
        guard let unlocked = reshaped(ev), !holdsKeyboard(ev) else {
            throw Failure(ev.fresh ? "1Password didn't take the password"
                : "the agent went quiet; can't tell whether 1Password took the password", again: false)
        }
        // It still asks, as the unlocked prompt: authorize it, there.
        frame = unlocked.rect
        ev = try clickUntil(buttons) { gone($0) || changed($0) }
        if gone(ev) { return "unlocked 1Password and authorized" }
        if changed(ev) { throw Failure("the 1Password prompt changed after the click; nothing more was clicked") }
        throw quiet(ev, "the 1Password prompt is still there after unlocking")
    }

    func securityAgent() throws -> String {
        guard let pid = plan.holderPID else { throw Failure("no dialog to act on", again: false) }
        // The daemon binds the ask to the dialog's window while it waits for
        // an answer: without one, nothing says which dialog the password
        // would go into.
        guard let window = plan.window else {
            throw Failure("the agent never showed the password dialog's window; nothing was typed")
        }
        func holds(_ ev: ScreenEvidence) -> Bool {
            sameUser(ev) && !ev.console.locked && ev.console.secureInputPID == pid && ev.holder?.isApple(Holders.securityAgent) == true
        }
        // The approved dialog: the one window the SecurityAgent shows, still
        // alone (another dialog of the same process would take the
        // password), in the same user's session.
        func sameDialog(_ ev: ScreenEvidence) -> Bool {
            guard let facts = ev.facts, ev.fresh else { return false }
            let now = PasswordDialog.windows(in: facts, pid: pid)
            return now.count == 1 && now[0].number == window.number
        }
        /// The approved dialog's window is gone, the agent says just now.
        func dialogGone(_ ev: ScreenEvidence) -> Bool {
            guard let facts = ev.facts, ev.fresh else { return false }
            return !facts.windows.contains { $0.number == window.number }
        }
        func ready(_ ev: ScreenEvidence) -> Bool { holds(ev) && sameDialog(ev) }
        let ev = lookFresh()
        guard holds(ev) else { throw Failure("the password dialog went away") }
        guard ev.fresh, ev.facts != nil else { throw Failure("the agent didn't answer in time; nothing was typed") }
        guard sameDialog(ev) else { throw Failure("another password dialog came up; nothing was typed") }
        guard plan.hasSecret else { throw Failure("no password came with the approval") }
        try typeSecret(ready)
        try press(Self.returnKey, agent: true, ready)
        // Taken: its window is gone, and its process doesn't hold the
        // keyboard without a dialog up (the next one it shows may have it),
        // and that stays so for a moment. A process letting go of the
        // keyboard isn't: a wrong password shakes the dialog, and secure
        // input may leave it for a moment while it stays.
        func taken(_ ev: ScreenEvidence) -> Bool {
            guard dialogGone(ev), let facts = ev.facts else { return false }
            return ev.console.secureInputPID != pid || !PasswordDialog.windows(in: facts, pid: pid).isEmpty
        }
        var after = waitUntil(tuning.accepted, taken)
        if taken(after) {
            after = waitUntil(tuning.settle) { !taken($0) }
            if taken(after) { return "the dialog took the password" }
        }
        guard after.fresh else { throw Failure("the agent didn't answer; can't tell whether the dialog took the password", again: false) }
        throw Failure("the dialog is still there; was the password right?", again: false)
    }

    func unlock() throws -> String {
        func loginWindowHolds(_ ev: ScreenEvidence) -> Bool {
            sameUser(ev) && ev.console.locked && ev.console.secureInputPID != nil && ev.holder?.isApple(Holders.loginWindow) == true
        }
        let ev = look()
        guard ev.console.locked else { return "the screen was already unlocked" }
        guard sameUser(ev) else { throw Failure("another user has the console; nothing was typed", again: false) }
        guard ev.console.secureInputPID == nil || loginWindowHolds(ev) else {
            throw Failure("another process has the keyboard on the lock screen")
        }
        guard plan.hasSecret else { throw Failure("no password came with the approval") }
        try press(ScreenDriver.shiftTap) { $0.console.locked } // wakes the display
        // The lock and the keyboard are root's own reads: no need to wait
        // for the agent with each look.
        guard loginWindowHolds(waitUntil(tuning.wake, refresh: false, loginWindowHolds)) else {
            throw Failure("the lock screen's password field didn't come up")
        }
        try typeSecret(loginWindowHolds)
        try press(Self.returnKey, loginWindowHolds)
        // Unlocked is the lock gone, as root reads it (not the field letting
        // go of the keyboard).
        guard !waitUntil(tuning.unlocked, refresh: false, { !$0.console.locked }).console.locked else {
            throw Failure("still locked; was the password right?", again: false)
        }
        return "unlocked"
    }

    // MARK: Steps

    /// The broker takes steps for a minute from the approval: one that
    /// would come later isn't sent.
    func inTime() throws {
        guard let approved = plan.approved else { return }
        let age = io.now() - approved
        guard age <= tuning.lastStep else {
            throw Failure(String(format: "the approval is %.0f s old, too old to act on; nothing more was done", age))
        }
    }

    /// How long a step's answer is waited for from now: its timeout, but not
    /// past the last moment a step may start.
    func stepWait() -> TimeInterval {
        guard let approved = plan.approved else { return tuning.stepTimeout }
        return min(tuning.stepTimeout, max(approved + tuning.lastStep - io.now(), 0))
    }

    func step(_ s: Step) throws {
        try inTime()
        let ticket = io.start(s)
        guard let outcome = io.wait(ticket, timeout: stepWait()) else { throw Failure("the JetKVM didn't confirm a step") }
        guard outcome.ok else { throw Failure("the JetKVM refused a step: \(outcome.error ?? "no reason")") }
    }

    /// Presses keys once evidence from now still passes `expect`; `agent`
    /// when that needs the agent's word.
    func press(_ stroke: Stroke, agent: Bool = false, _ expect: (ScreenEvidence) -> Bool) throws {
        guard expect(agent ? lookFresh() : look()) else { throw Failure("the screen changed before a key press") }
        try step(Step(keys: [stroke]))
    }

    /// A reason from the broker about typing a secret, without any number in
    /// it: "stopped after 3 of 9 characters" would tell approvers and the
    /// log the password's length.
    static func withoutCounts(_ reason: String) -> String {
        reason.replacingOccurrences(of: "[0-9]+", with: "#", options: .regularExpression)
    }

    /// Has the broker type the approval's secret, character by character,
    /// while watching secure input and the lock straight from the console:
    /// on any change the step is aborted at once. When typing didn't finish
    /// cleanly, the characters typed (the broker's count) are erased, but
    /// only while the field they went into still has the keyboard.
    func typeSecret(_ expect: (ScreenEvidence) -> Bool) throws {
        var ev = lookFresh()
        guard expect(ev) else { throw Failure("the password field lost the keyboard before typing") }
        if ev.facts?.capsLock == true {
            io.log("Caps Lock is on: pressing it")
            try step(Step(keys: [Self.capsLock]))
            // The agent sees the key a moment after the Mac took it.
            ev = waitUntil(tuning.capsLock) { $0.fresh && $0.facts?.capsLock == false }
            guard ev.fresh, ev.facts?.capsLock == false else { throw Failure("Caps Lock is on and didn't go off; nothing was typed") }
            guard expect(ev) else { throw Failure("the password field lost the keyboard before typing") }
        }
        guard let map = ev.facts?.keyMap, !map.isEmpty else { throw Failure("no key map from the agent; nothing was typed") }
        try inTime()
        // The baseline is what was checked, not a later read.
        let before = ev.console
        func changed() -> Bool {
            let now = io.liveConsole()
            return now.secureInputPID != before.secureInputPID || now.locked != before.locked
        }
        io.log("typing the password (key map of \(ev.facts?.inputSource ?? "the input source"), \(map.count) entries)")
        let ticket = io.start(Step(secret: KeyMap(map: map)))
        var outcome: StepOutcome?
        var moved = false
        let deadline = io.now() + stepWait()
        while outcome == nil, io.now() < deadline {
            outcome = io.wait(ticket, timeout: min(tuning.watch, max(deadline - io.now(), 0)))
            if outcome == nil, changed() {
                moved = true
                io.abort()
                outcome = io.wait(ticket, timeout: stepWait())
            }
        }
        if outcome == nil {
            // Whatever it is doing, it stops, and says how far it got.
            io.abort()
            outcome = io.wait(ticket, timeout: min(1, stepWait()))
        }
        if !moved { moved = changed() }
        if outcome?.ok == true, !moved { return }

        var note = moved ? "the password field lost the keyboard while the password was typed"
            : outcome.map { "the JetKVM couldn't type the password: \(Self.withoutCounts($0.error ?? "no reason"))" }
            ?? "the JetKVM didn't confirm typing the password"
        // How many characters were typed or erased is never said: it would
        // tell approvers and the log the password's length.
        if let typed = outcome?.typed, typed > 0 {
            if !expect(lookFresh()) {
                note += "; some characters were typed and not erased (the field doesn't have the keyboard)"
            } else if stepWait() > 0 {
                _ = io.wait(io.start(Step(erase: min(typed, 256))), timeout: stepWait())
                note += "; erased what was typed"
            } else {
                note += "; some characters were typed and not erased (too late in the approval's minute)"
            }
        }
        throw Failure(note)
    }

    /// Polls evidence every `poll` (Tuning.poll by default) until `done`
    /// passes or `timeout` has passed on the clock (not counted in polls:
    /// the agent may take its time with each answer); returns the last
    /// evidence. No wait outlasts the broker's minute.
    func waitUntil(_ timeout: TimeInterval, refresh: Bool = true, poll: TimeInterval? = nil,
                   _ done: (ScreenEvidence) -> Bool) -> ScreenEvidence {
        var deadline = io.now() + timeout
        if let approved = plan.approved { deadline = min(deadline, approved + tuning.lastWait) }
        var ev = look(refresh: refresh)
        while !done(ev), io.now() < deadline {
            io.pause(min(poll ?? tuning.poll, max(deadline - io.now(), 0.001)))
            ev = look(refresh: refresh)
        }
        return ev
    }
}
