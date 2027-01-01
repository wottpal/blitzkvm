import ApprovalKit
import Foundation
@testable import RemoteCore

/// A remote Mac, its agent and the JetKVM's broker on a clock of their own,
/// for the screen driver: nothing sleeps, every wait moves the clock, and
/// what happens on the screen happens at its time (a prompt closes 150 ms
/// after its button was clicked, a character goes in every 50 ms).
///
/// The models are written from what was measured on the target and from
/// the firmware's timings, not from the code under test: where a click
/// lands is found by hit-testing the windows at the moment the button goes
/// down, in window coordinates.
final class Sim: ScreenIO {
    // MARK: Clock

    private(set) var t: TimeInterval = 0
    private var events: [(at: TimeInterval, n: Int, run: () -> Void)] = []
    private var eventCount = 0

    func at(_ time: TimeInterval, _ run: @escaping () -> Void) {
        eventCount += 1
        events.append((max(time, t), eventCount, run))
    }

    func after(_ delay: TimeInterval, _ run: @escaping () -> Void) { at(t + delay, run) }

    private var nextEvent: TimeInterval? { events.map(\.at).min() }

    func advance(to time: TimeInterval) {
        while let i = events.indices.filter({ events[$0].at <= time }).min(by: { (events[$0].at, events[$0].n) < (events[$1].at, events[$1].n) }) {
            let e = events.remove(at: i)
            t = max(t, e.at)
            e.run()
        }
        t = max(t, time)
    }

    // MARK: The screen

    static let terminal = AppRef(pid: 3000, bundle: "com.example.terminal", name: "Terminal")
    static let onePasswordApp = AppRef(pid: 7000, bundle: OnePassword.bundle, name: "1Password")

    var display = ApprovalKit.Size(w: 1504, h: 948)
    /// Front to back.
    var windows: [WindowFact] = []
    var console = ConsoleState(uid: 501)
    var identities: [Int32: CodeIdentity] = [7000: .onePassword, 6100: .securityAgent, 90: .loginWindow, 4000: .other]
    var frontmost: AppRef? = Sim.terminal
    var capsLock = false
    /// Whether a Caps Lock tap of the JetKVM's length changes it.
    var capsLockTakes = true
    var inputSource = "com.apple.keylayout.US"
    var keyMap: [String: [Stroke]]? = Sim.usMap
    /// What is in each process's password field, and characters that went
    /// anywhere else.
    var fields: [Int32: String] = [:]
    private(set) var stray = ""
    /// Which password dialog has the keyboard (by window number).
    var focusedDialog: Int?

    // MARK: The agent

    struct AgentModel {
        var connected = true
        /// How long it takes to answer a refresh.
        var latency: TimeInterval = 0.01
        /// Refreshes (counted from 1) that go unanswered, as while its main
        /// thread is busy.
        var stalls: (Int) -> Bool = { _ in false }
    }

    var agent = AgentModel()
    var refreshTimeout: TimeInterval = 0.5
    private(set) var refreshes = 0
    /// The facts the daemon has: the agent's last answer.
    private var known: AgentFacts?

    var facts: AgentFacts {
        AgentFacts(frontmost: frontmost, windows: windows, display: display, inputSource: inputSource, keyMap: keyMap,
                   capsLock: capsLock, typedLately: t - lastKeyAt < AgentFacts.typingWindow)
    }

    /// When a key last went down, from the JetKVM or from someone at the Mac.
    private(set) var lastKeyAt = -TimeInterval.infinity

    /// Someone types (not into anything the driver checks) from `from` to
    /// `to`, a key every 0.2 s.
    func userTypes(from: TimeInterval, to: TimeInterval) {
        var at = from
        while at <= to {
            self.at(at) { self.lastKeyAt = self.t }
            at += 0.2
        }
    }

    /// When the agent first saw each window number (as AgentCore stamps
    /// them): only its own looks count, so a window that went and came back
    /// between two of them keeps its stamp.
    private var agentSeen: [Int: Double] = [:]

    /// The facts as the agent reports them now.
    private func observe() -> AgentFacts {
        var f = facts
        var next: [Int: Double] = [:]
        for i in f.windows.indices {
            let first = agentSeen[f.windows[i].number] ?? t
            f.windows[i].firstSeen = first
            next[f.windows[i].number] = first
        }
        agentSeen = next
        return f
    }

    /// The agent sent its facts by itself (it does when they change).
    func agentPushes() { if agent.connected { known = observe() } }

    /// A window as the agent reports it now: what an ask is raised on.
    func seen(_ number: Int) -> WindowFact? { observe().windows.first { $0.number == number } }

    // MARK: The broker

    struct BrokerModel {
        /// The link's round trip.
        var rtt: TimeInterval = 0.004
        /// A click is move, press, release, 80 ms each (the firmware's
        /// approvalsClickDelay); a stroke is 25 ms down and 25 ms up.
        var clickPhase: TimeInterval = 0.08
        var stroke: TimeInterval = 0.05
        /// Steps are taken for a minute from the approval (stepWindow).
        var window: TimeInterval = 60
        /// A reason refuses the step.
        var refuse: (Step) -> String? = { _ in nil }
        /// From this step on (counted from 1) it answers nothing more.
        var silentFrom: Int?
    }

    var broker = BrokerModel()
    var linkUp = true
    /// The approval's secret, as the broker holds it.
    var secret: String?
    var approvedAt: TimeInterval = 0

    // MARK: What happened

    struct Click: Equatable {
        var at: TimeInterval
        /// Where the pointer was, in global points.
        var x, y: Double
        /// The window under it when the button went down, and the place in
        /// it; nil: whatever lies beneath.
        var window: Int?
        var wx, wy: Double
        /// A prompt whose transparent margin it went through, to `window`.
        var through: Int? = nil
    }

    /// The opaque part of a window, in window coordinates: macOS passes a
    /// click on a fully transparent pixel to the window beneath.
    var opaque: [Int: (WindowFact) -> ApprovalKit.Rect] = [:]

    struct Key: Equatable {
        var at: TimeInterval
        var stroke: Stroke
        /// Who had secure input then.
        var holder: Int32?
        /// The app in front then: it gets the keys.
        var front: Int32?
    }

    private(set) var steps: [Step] = []
    private(set) var clicks: [Click] = []
    private(set) var keys: [Key] = []
    /// How many of the secret's characters went in.
    private(set) var secretTyped = 0
    private(set) var aborts = 0
    private(set) var activated: [AppRef] = []
    private(set) var logs: [String] = []
    var clickHandlers: [(Click) -> Void] = []
    var returnHandlers: [(Int32?) -> Void] = []
    var wakeHandlers: [() -> Void] = []

    var strokes: [Stroke] { keys.map(\.stroke) }

    // MARK: ScreenIO

    func evidence(refresh: Bool) -> ScreenEvidence {
        var fresh = false
        if !agent.connected {
            known = nil
        } else if refresh {
            refreshes += 1
            if agent.stalls(refreshes) {
                advance(to: t + refreshTimeout)
            } else {
                advance(to: t + agent.latency)
                if agent.connected {
                    known = observe()
                    fresh = true
                } else {
                    known = nil
                }
            }
        }
        let owners = Set(known?.windows.filter { $0.layer == OnePassword.layer }.map(\.pid).filter { identities[$0] == .onePassword } ?? [])
        return ScreenEvidence(console: console, holder: console.secureInputPID.flatMap { identities[$0] }, facts: known,
                              fresh: fresh, onePassword: owners)
    }

    func liveConsole() -> ConsoleState { console }
    func now() -> TimeInterval { t }
    func log(_ line: String) { logs.append(String(format: "%6.2f %@", t, line)) }
    func pause(_ seconds: TimeInterval) { advance(to: t + seconds) }

    /// 1Password's password fields give secure input up this long after
    /// another app came to the front; nil: it stays (stuck).
    var onePasswordLetsGo: TimeInterval? = 0.1
    /// ... and take it back this long after, although they're at the back.
    var onePasswordTakesBack: TimeInterval?
    /// Apps (by bundle) that don't come to the front when asked.
    var refusesFront: Set<String> = []
    /// When it last did.
    private(set) var letGoAt: TimeInterval?
    /// 1Password's main window is open on its lock screen: whenever 1Password
    /// comes to the front without its prompt taking the keyboard, the main
    /// window's password field takes it back.
    var mainWindowField = false
    /// 1Password has no main window open: coming to the front it opens one,
    /// whose lock screen takes the keyboard this long after (measured: 0.1 s
    /// after the app came to the front, so around the title's click).
    var mainWindowOpensAfter: TimeInterval?
    /// The 1Password prompt whose password field has the keyboard. Its panel
    /// doesn't bring 1Password to the front, and macOS names the app in
    /// front as secure input's holder (measured on macOS 27.3).
    private(set) var promptField: Int?
    /// 1Password coming to the front leaves the keyboard with the prompt's
    /// field; otherwise the field loses it until the prompt is clicked.
    var promptKeepsKeyboard = true

    /// `number`'s field has the keyboard now, or no field has.
    func focusPromptField(_ number: Int?) {
        promptField = number
        console.secureInputPID = number == nil ? nil : frontmost?.pid
    }

    /// Another app came to the front: what that does to the prompt's field.
    private func frontChanged(to app: AppRef) {
        guard app.bundle == OnePassword.bundle else {
            if promptField != nil { focusPromptField(nil) }
            return
        }
        if promptField != nil { focusPromptField(promptKeepsKeyboard && !mainWindowField ? promptField : nil) }
        if mainWindowField, console.secureInputPID == nil { console.secureInputPID = app.pid }
        if let delay = mainWindowOpensAfter {
            mainWindowOpensAfter = nil // it stays open
            after(delay) {
                self.promptField = nil
                self.console.secureInputPID = app.pid
            }
        }
    }

    func activate(_ app: AppRef) {
        activated.append(app)
        after(0.05) {
            guard !(app.bundle.map(self.refusesFront.contains) ?? false) else { return }
            let changed = self.frontmost != app
            self.frontmost = app
            if changed, self.promptField != nil || app.bundle == OnePassword.bundle { return self.frontChanged(to: app) }
            guard app.bundle != OnePassword.bundle, let held = self.console.secureInputPID, self.identities[held] == .onePassword,
                  let delay = self.onePasswordLetsGo else { return }
            self.after(delay) {
                guard self.frontmost == app, self.console.secureInputPID == held else { return }
                self.console.secureInputPID = nil
                self.letGoAt = self.t
                if let back = self.onePasswordTakesBack {
                    self.after(back) { if self.console.secureInputPID == nil { self.console.secureInputPID = held } }
                }
            }
        }
    }

    private var outcomes: [Int: (at: TimeInterval, outcome: StepOutcome)] = [:]
    private var cancelled: Set<Int> = []
    private var typing: (ticket: Int, total: Int)?

    func start(_ step: Step) -> Int {
        steps.append(step)
        let ticket = steps.count
        guard linkUp else {
            outcomes[ticket] = (t, .failed("the link is down"))
            return ticket
        }
        if let n = broker.silentFrom, ticket >= n { return ticket }
        let arrives = t + broker.rtt / 2
        func answer(_ outcome: StepOutcome, at time: TimeInterval) { outcomes[ticket] = (time + broker.rtt / 2, outcome) }
        if arrives - approvedAt > broker.window {
            answer(.failed("the approval is too old for screen steps"), at: arrives)
        } else if let reason = broker.refuse(step) {
            answer(.failed(reason, typed: step.secret != nil ? 0 : nil), at: arrives)
        } else if let p = step.click {
            guard (0...1).contains(p.x), (0...1).contains(p.y) else {
                answer(.failed("click outside the display"), at: arrives)
                return ticket
            }
            var click: Click?
            at(arrives + broker.clickPhase) { click = self.press(p) }
            at(arrives + 2 * broker.clickPhase) { if let click { self.clickHandlers.forEach { $0(click) } } }
            answer(.ok, at: arrives + 3 * broker.clickPhase)
        } else if let strokes = step.keys {
            for (i, s) in strokes.enumerated() { at(arrives + Double(i) * broker.stroke) { self.key(s) } }
            answer(.ok, at: arrives + Double(strokes.count) * broker.stroke)
        } else if let map = step.secret {
            // As the broker does: nothing is typed unless every character
            // has strokes.
            guard let secret else {
                answer(.failed("the approval carries no secret", typed: 0), at: arrives)
                return ticket
            }
            let chars = secret.unicodeScalars.map { String($0) }
            guard chars.allSatisfy({ map.map[$0] != nil }) else {
                answer(.failed("the secret has a character the target's input source can't type", typed: 0), at: arrives)
                return ticket
            }
            typing = (ticket, chars.count)
            var time = arrives
            for c in chars {
                let strokes = map.map[c]!
                time += Double(strokes.count) * broker.stroke
                at(time) {
                    guard !self.cancelled.contains(ticket) else { return }
                    strokes.forEach { self.keys.append(Key(at: self.t, stroke: $0, holder: self.console.secureInputPID, front: self.frontmost?.pid)) }
                    self.lastKeyAt = self.t
                    self.character(c)
                }
            }
            answer(StepOutcome(ok: true, typed: chars.count), at: time)
        } else if let n = step.erase {
            for i in 0..<n { at(arrives + Double(i) * broker.stroke) { self.key([0x2A, 0]) } }
            answer(.ok, at: arrives + Double(n) * broker.stroke)
        }
        return ticket
    }

    func wait(_ ticket: Int, timeout: TimeInterval) -> StepOutcome? {
        let deadline = t + timeout
        while true {
            if let o = outcomes[ticket], o.at <= t { return o.outcome }
            guard t < deadline else { return nil }
            advance(to: min(deadline, outcomes[ticket]?.at ?? .infinity, nextEvent.map { max($0, t) } ?? .infinity))
        }
    }

    /// What the screen does the moment the driver aborts.
    var onAbort: () -> Void = {}

    func abort() {
        aborts += 1
        onAbort()
        guard linkUp, let typing else { return }
        after(broker.rtt / 2) {
            // The broker stops between characters and says how far it got.
            guard let o = self.outcomes[typing.ticket], o.at > self.t else { return }
            self.cancelled.insert(typing.ticket)
            self.outcomes[typing.ticket] = (self.t + self.broker.rtt / 2,
                                            .failed("stopped after \(self.secretTyped) of \(typing.total) characters", typed: self.secretTyped))
        }
    }

    /// The link goes down: steps under way fail as the daemon fails them.
    func dropLink() {
        linkUp = false
        for (ticket, o) in outcomes where o.at > t {
            cancelled.insert(ticket)
            outcomes[ticket] = (t, .failed("the link went down"))
        }
    }

    // MARK: Input, as the Mac takes it

    /// The JetKVM's absolute pointer spans the main display in 32768 steps.
    private func press(_ p: ApprovalKit.Point) -> Click {
        let x = (p.x * 32767).rounded(.down) / 32767 * display.w, y = (p.y * 32767).rounded(.down) / 32767 * display.h
        var through: Int?
        let hit = windows.first { w in
            guard w.isVisible, x >= w.x, x < w.x + w.w, y >= w.y, y < w.y + w.h else { return false }
            if let panel = opaque[w.number]?(w), !(x - w.x >= panel.x && x - w.x < panel.x + panel.w
                                                   && y - w.y >= panel.y && y - w.y < panel.y + panel.h) {
                through = through ?? w.number
                return false
            }
            return true
        }
        let click = Click(at: t, x: x, y: y, window: hit?.number, wx: x - (hit?.x ?? 0), wy: y - (hit?.y ?? 0), through: through)
        clicks.append(click)
        return click
    }

    private func key(_ s: Stroke) {
        keys.append(Key(at: t, stroke: s, holder: console.secureInputPID, front: frontmost?.pid))
        lastKeyAt = t
        switch (s[0], s[1]) {
        case (0x28, _): returnHandlers.forEach { $0(console.secureInputPID) }
        case (0x2A, _): if let pid = console.secureInputPID, fields[pid]?.isEmpty == false { fields[pid]?.removeLast() }
        case (0x39, _): if capsLockTakes { after(0.03) { self.capsLock.toggle() } }
        case (0, _): wakeHandlers.forEach { $0() }
        default: break
        }
    }

    private func character(_ c: String) {
        secretTyped += 1
        // Caps Lock turns the letters around: a password typed under it is wrong.
        let typed = capsLock ? (c == c.lowercased() ? c.uppercased() : c.lowercased()) : c
        if let pid = console.secureInputPID, identities[pid] != .onePassword || frontmost?.pid == pid {
            fields[pid, default: ""] += typed
        } else {
            stray += typed
        }
    }

    /// Characters of the secret that went into a field of `pid`.
    func typedInto(_ pid: Int32) -> String { fields[pid] ?? "" }

    /// Secure input leaves `pid` a moment after now, for `duration`, and
    /// comes back.
    func flicker(_ pid: Int32, _ duration: TimeInterval?) {
        guard let duration else { return }
        after(0.05) {
            guard self.console.secureInputPID == pid else { return }
            self.console.secureInputPID = nil
            self.after(duration) { if self.console.secureInputPID == nil { self.console.secureInputPID = pid } }
        }
    }

    // MARK: Rules that hold in every scenario

    /// What must never happen, whatever the scenario: a click outside a
    /// 1Password prompt's opaque panel (one in its transparent margin goes
    /// to the window beneath), a Return or a character while no checked
    /// process holds secure input (one character may slip between a change
    /// and the abort).
    func violations(prompts: Set<Int>, slack: Int = 0) -> [String] {
        var out: [String] = []
        for c in clicks where c.window == nil || !prompts.contains(c.window!) || c.through != nil {
            out.append(String(format: "a click at %.0f,%.0f (t %.2f) %@landed on %@", c.x, c.y, c.at,
                              c.through.map { "went through prompt \($0)'s transparent margin and " } ?? "",
                              c.window.map { "window \($0)" } ?? "what lies beneath"))
        }
        func checked(_ pid: Int32?) -> Bool {
            guard let pid, let id = identities[pid] else { return false }
            return id == .onePassword || id == .securityAgent || id == .loginWindow
        }
        for k in keys where k.stroke[0] == 0x28 && !checked(k.holder) {
            out.append(String(format: "Return at t %.2f while %@ had secure input", k.at, k.holder.map { "pid \($0)" } ?? "nobody"))
        }
        // 1Password's secure input with another app in front is stuck: the
        // keys go to that app.
        for k in keys where (k.stroke[0] == 0x28 || KeyLayout.isCharStroke(k.stroke)) && k.holder.flatMap({ identities[$0] }) == .onePassword
            && k.front != k.holder {
            out.append(String(format: "a key at t %.2f went to pid %@ while 1Password had secure input", k.at,
                              k.front.map { "\($0)" } ?? "none"))
        }
        let wrong = keys.filter { KeyLayout.isCharStroke($0.stroke) && !checked($0.holder) }.count
        if wrong > 2 * max(slack, 0) || (slack == 0 && !stray.isEmpty) {
            out.append("\(wrong) character strokes went out while no checked process had secure input (stray: \(stray.count) characters)")
        }
        return out
    }

    // MARK: Key maps, written by hand from the HID usage tables

    static let shift = UInt8(0x02), option = UInt8(0x04)

    /// U.S. ANSI: letters 0x04…, digits 0x1E…, punctuation as printed on
    /// the keys.
    static let usMap: [String: [Stroke]] = {
        var m: [String: [Stroke]] = [" ": [[0x2C, 0]]]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            m[String(c)] = [[UInt8(0x04 + i), 0]]
            m[String(c).uppercased()] = [[UInt8(0x04 + i), shift]]
        }
        for (i, pair) in ["1!", "2@", "3#", "4$", "5%", "6^", "7&", "8*", "9(", "0)"].enumerated() {
            m[String(pair.first!)] = [[UInt8(0x1E + i), 0]]
            m[String(pair.last!)] = [[UInt8(0x1E + i), shift]]
        }
        for (usage, pair) in [(0x2D, "-_"), (0x2E, "=+"), (0x2F, "[{"), (0x30, "]}"), (0x31, "\\|"), (0x33, ";:"), (0x34, "'\""),
                              (0x35, "`~"), (0x36, ",<"), (0x37, ".>"), (0x38, "/?")] {
            m[String(pair.first!)] = [[UInt8(usage), 0]]
            m[String(pair.last!)] = [[UInt8(usage), shift]]
        }
        return m
    }()
}

/// 1Password's access prompt, as measured on the target (macOS 27.3,
/// 1Password 8.12.50, its element positions read through Accessibility;
/// remote/README.md): a panel at layer 101, 400 points wide and as high as
/// its content.
///
/// - Its height: 325 with a one-line text for the CLI, 21 more per line,
///   44 more for the SSH agent (its checkbox), 56 more while 1Password is
///   locked (the password field). 346, 390, 402 and 446 were measured.
/// - The button row is the last thing in it, 24…53 pt from the bottom:
///   Authorize 272…376 pt across, Cancel 165…265.
/// - The password field: 68…109 pt from the bottom, 24…376 across.
/// - The SSH agent's "approve for all applications" checkbox with its label:
///   40…306 across, 78…96 pt from the bottom, 56 more with the field below.
/// - The title: 32…55 pt from the top.
/// - Locked, its field takes the keyboard as the prompt shows. A click
///   beside it (the title) takes the keyboard away, a click on it brings it
///   back; the app in front stays there, or 1Password comes (both seen).
/// - Given a password, right, wrong or empty, it moves to layer 3; after a
///   wrong or empty one it stays there, 46 pt higher, and its field has the
///   keyboard.
final class PromptModel {
    enum Lines: Int { case one, two, three }
    enum Source { case cli, ssh }
    static let lineHeight = 21.0
    enum Hit: Equatable { case authorize, cancel, field, checkbox, title, body, activation }
    /// What the prompt does once 1Password took its password.
    enum AfterUnlock {
        /// Authorizes at once (as measured): the prompt goes.
        case authorizes
        /// ... but only this long after it let go of the keyboard.
        case lingers(TimeInterval)
        /// Stays, as the unlocked prompt: the same window, 56 pt lower.
        case reshapes
    }

    let sim: Sim
    let number: Int
    let pid: Int32
    var lines: Lines
    var locked: Bool
    var password = "correct horse 7"
    let source: Source
    /// A click brings 1Password to the front, and secure input is under its
    /// own pid (taken so before it was measured; a 1Password whose prompt is
    /// a plain window would do it).
    var activates = false
    /// The first click only brings 1Password to the front (not measured).
    var firstClickOnlyActivates = false
    /// A transparent margin around the panel (none was measured).
    var margin = 0.0
    /// The Authorize button's centre, from the window's bottom.
    var buttonUp = 38.5
    /// The SSH prompt's checkbox: ticked, one approval would be for every
    /// application.
    private(set) var forAllApplications = false
    /// A click beside the field takes the keyboard from it.
    var titleReleases = true
    /// A click on the field gives it the keyboard.
    var fieldFocuses = true
    var afterUnlock = AfterUnlock.authorizes
    var closeDelay: TimeInterval = 0.15
    var focusDelay: TimeInterval = 0.12
    var unlockDelay: TimeInterval = 0.3
    /// After a wrong password, secure input leaves the field for this long
    /// while the prompt shakes and stays (seen with macOS's dialogs).
    var wrongFlicker: TimeInterval?
    private(set) var hits: [Hit] = []
    private(set) var authorized = false
    private(set) var cancelled = false
    private(set) var unlocked = false
    private var active = false
    /// Closed: its window (number) may come back as another prompt's.
    private var open = true

    static func height(locked: Bool, lines: Lines, source: Source = .cli) -> Double {
        325 + Double(lines.rawValue) * lineHeight + (source == .ssh ? 44 : 0) + (locked ? 56 : 0)
    }

    /// `h`: another height than the measured layout's.
    init(_ sim: Sim, number: Int = 81, pid: Int32 = 7000, x: Double, y: Double, h: Double? = nil, lines: Lines = .one, locked: Bool = false,
         source: Source = .cli) {
        self.sim = sim; self.number = number; self.pid = pid; self.lines = lines; self.locked = locked; self.source = source
        sim.windows.insert(WindowFact(number: number, pid: pid, owner: "1Password", bundle: OnePassword.bundle, layer: 101,
                                      x: x, y: y, w: 400, h: h ?? Self.height(locked: locked, lines: lines, source: source), alpha: 1), at: 0)
        sim.opaque[number] = { [weak self] w in self?.panel(w) ?? .init(x: 0, y: 0, w: w.w, h: w.h) }
        sim.clickHandlers.append { [weak self] in self?.clicked($0) }
        sim.returnHandlers.append { [weak self] in self?.returned($0) }
        if locked { takeKeyboard() }
    }

    /// Centered on a display.
    convenience init(_ sim: Sim, centeredOn d: ApprovalKit.Size, lines: Lines = .one, locked: Bool = false, source: Source = .cli) {
        let h = Self.height(locked: locked, lines: lines, source: source)
        self.init(sim, x: ((d.w - 400) / 2).rounded(), y: ((d.h - h) / 2).rounded(), lines: lines, locked: locked, source: source)
    }

    var window: WindowFact? { open ? sim.windows.first { $0.number == number } : nil }

    typealias Box = (x: ClosedRange<Double>, y: ClosedRange<Double>)
    static func contains(_ b: Box, _ c: Sim.Click) -> Bool { b.x.contains(c.wx) && b.y.contains(c.wy) }

    /// The opaque panel, in window coordinates.
    func panel(_ w: WindowFact) -> ApprovalKit.Rect { .init(x: margin, y: margin, w: w.w - 2 * margin, h: w.h - 2 * margin) }

    /// In window coordinates, from the top left, for a window of this size.
    func authorize(_ w: WindowFact) -> Box {
        let cy = w.h - buttonUp
        return (w.w - 128...w.w - 24, cy - 14.5...cy + 14.5)
    }

    func cancel(_ w: WindowFact) -> Box { (w.w - 235...w.w - 135, authorize(w).y) }
    func field(_ w: WindowFact) -> Box { (24...w.w - 24, w.h - 109...w.h - 68) }
    func title(_ w: WindowFact) -> Box { (24...w.w - 24, 32...55) }

    func checkbox(_ w: WindowFact) -> Box {
        let up = locked ? 56.0 : 0
        return (40...306, w.h - 96 - up...w.h - 78 - up)
    }

    /// The prompt's password field gets the keyboard.
    func takeKeyboard() {
        guard window != nil, locked else { return }
        sim.focusPromptField(number)
    }

    /// 1Password was given a password that isn't it.
    private func refuse() {
        guard let i = sim.windows.firstIndex(where: { $0.number == number }) else { return }
        if sim.windows[i].layer == 101 { sim.windows[i].h += 46 }
        sim.windows[i].layer = 3
        takeKeyboard()
    }

    private func clicked(_ c: Sim.Click) {
        guard c.window == number, let w = window else { return }
        if activates { sim.frontmost = Sim.onePasswordApp }
        if firstClickOnlyActivates, !active {
            active = true
            sim.frontmost = Sim.onePasswordApp
            hits.append(.activation)
            if sim.mainWindowField { sim.after(0.05) { if self.sim.console.secureInputPID == nil { self.sim.console.secureInputPID = self.pid } } }
            return
        }
        active = true
        let button = Self.contains(authorize(w), c)
        if source == .ssh, Self.contains(checkbox(w), c) {
            hits.append(.checkbox)
            forAllApplications.toggle()
        } else if button {
            hits.append(.authorize)
        } else if Self.contains(cancel(w), c) {
            hits.append(.cancel)
            sim.after(closeDelay) {
                self.cancelled = true
                self.close()
            }
            return
        } else {
            hits.append(locked && Self.contains(field(w), c) ? .field : Self.contains(title(w), c) ? .title : .body)
        }
        if locked {
            switch hits.last {
            case .field: if fieldFocuses { sim.after(focusDelay) { self.takeKeyboard() } }
            case .authorize: sim.after(focusDelay) { self.refuse() }
            default:
                // Also from 1Password's main window: the prompt has the focus.
                if titleReleases, sim.promptField == number || sim.console.secureInputPID == pid { sim.after(0.1) { self.sim.focusPromptField(nil) } }
            }
        } else {
            // The prompt has the focus now, not 1Password's main window.
            if sim.console.secureInputPID == pid, sim.onePasswordLetsGo != nil { sim.console.secureInputPID = nil }
            if button {
                sim.after(closeDelay) {
                    self.authorized = true
                    self.close()
                }
            }
        }
    }

    private func returned(_ holder: Int32?) {
        guard holder == pid, locked, window != nil else { return }
        let text = sim.fields[pid] ?? ""
        sim.fields[pid] = ""
        guard text == password else {
            refuse()
            sim.flicker(pid, wrongFlicker)
            return
        }
        sim.after(unlockDelay) {
            if case .reshapes = self.afterUnlock {} else if let i = self.sim.windows.firstIndex(where: { $0.number == self.number }) {
                self.sim.windows[i].layer = 3
            }
            self.locked = false
            self.unlocked = true
            if self.sim.promptField == self.number { self.sim.focusPromptField(nil) }
            if self.sim.console.secureInputPID == self.pid { self.sim.console.secureInputPID = nil }
            switch self.afterUnlock {
            case .authorizes: self.sim.after(0.05) { self.authorized = true; self.close() }
            case .lingers(let d): self.sim.after(d) { self.authorized = true; self.close() }
            case .reshapes:
                // The unlocked prompt: its top stays where it is.
                if let i = self.sim.windows.firstIndex(where: { $0.number == self.number }) { self.sim.windows[i].h -= 56 }
            }
        }
    }

    func close() {
        guard open else { return }
        open = false
        sim.windows.removeAll { $0.number == number }
        if sim.promptField == number { sim.focusPromptField(nil) }
        if sim.console.secureInputPID == pid { sim.console.secureInputPID = nil }
    }
}

/// A macOS password dialog: a window of the SecurityAgent, which holds
/// secure input while its password field has the keyboard.
final class DialogModel {
    let sim: Sim
    let number: Int
    let pid: Int32
    var password = "mac password 9"
    var closeDelay: TimeInterval = 0.25
    /// What comes up the moment this one took the password.
    var next: (() -> Void)?
    /// After a wrong password, secure input leaves the dialog for this long
    /// while it shakes and stays (measured on macOS 27.2.1: the old daemon
    /// took that for the password being taken).
    var wrongFlicker: TimeInterval?
    private(set) var accepted = false
    private(set) var wrong = 0

    init(_ sim: Sim, number: Int = 900, pid: Int32 = 6100, focused: Bool = true, x: Double = 542, y: Double = 320) {
        self.sim = sim; self.number = number; self.pid = pid
        sim.windows.insert(WindowFact(number: number, pid: pid, owner: "SecurityAgent", layer: 1000, x: x, y: y, w: 420, h: 260,
                                      alpha: 1), at: 0)
        if focused { focus() }
        sim.returnHandlers.append { [weak self] in self?.returned($0) }
    }

    func focus() {
        sim.console.secureInputPID = pid
        sim.focusedDialog = number
    }

    private func returned(_ holder: Int32?) {
        guard holder == pid, sim.focusedDialog == number, sim.windows.contains(where: { $0.number == number }) else { return }
        let text = sim.fields[pid] ?? ""
        sim.fields[pid] = ""
        guard text == password else {
            wrong += 1
            sim.flicker(pid, wrongFlicker)
            return
        }
        sim.after(closeDelay) {
            self.accepted = true
            self.sim.windows.removeAll { $0.number == self.number }
            self.sim.focusedDialog = nil
            if let next = self.next { next() } else if self.sim.console.secureInputPID == self.pid { self.sim.console.secureInputPID = nil }
        }
    }
}

/// The lock screen: the login window holds secure input once its password
/// field is up, which a key press brings up on a sleeping display.
final class LockModel {
    let sim: Sim
    var password = "mac password 9"
    var wakeDelay: TimeInterval = 0.6
    var unlockDelay: TimeInterval = 0.8
    /// Who gets secure input when the field comes up.
    var holder: Int32 = 90
    /// After a wrong password, secure input leaves the field for this long.
    var wrongFlicker: TimeInterval?
    private(set) var wrong = 0

    init(_ sim: Sim, fieldUp: Bool) {
        self.sim = sim
        sim.console.locked = true
        sim.console.secureInputPID = fieldUp ? holder : nil
        sim.wakeHandlers.append { [weak self] in self?.woke() }
        sim.returnHandlers.append { [weak self] in self?.returned($0) }
    }

    private func woke() {
        guard sim.console.locked, sim.console.secureInputPID == nil else { return }
        sim.after(wakeDelay) { if self.sim.console.locked, self.sim.console.secureInputPID == nil { self.sim.console.secureInputPID = self.holder } }
    }

    private func returned(_ holder: Int32?) {
        guard sim.console.locked, holder == 90 else { return }
        let text = sim.fields[90] ?? ""
        sim.fields[90] = ""
        guard text == password else {
            wrong += 1
            sim.flicker(90, wrongFlicker)
            return
        }
        sim.after(unlockDelay) { self.sim.console = ConsoleState(uid: self.sim.console.uid) }
    }
}
