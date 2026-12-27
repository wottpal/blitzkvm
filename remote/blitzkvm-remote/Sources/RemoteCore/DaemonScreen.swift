import ApprovalKit
import Foundation

/// A 1Password prompt: its window number, and when the agent first saw that
/// number (nil from an agent that doesn't say). The same number back after
/// it was missing is another prompt.
struct PromptKey: Hashable {
    var number: Int
    var firstSeen: Double?

    init(_ w: WindowFact) { number = w.number; firstSeen = w.firstSeen }
}

/// Which prompt on the screen an ask is for.
enum ScreenKey: Equatable {
    case prompt(PromptKey) // a 1Password prompt
    case dialog(Int32) // the password dialog of this process
    case unlock
}

/// What the daemon asked for one prompt on the screen. A prompt is asked
/// for once; again only after the broker refused the ask or it couldn't go
/// out (with a backoff), or once more after its answer failed for a
/// technical reason. A denied or expired one is never asked for again.
struct ScreenTrack {
    /// The open ask.
    var askID: String?
    /// Why no more asks go out for it (denied, expired, done, failed).
    var settled: String?
    /// It was raised again after a failure.
    var retried = false
    /// The 1Password prompt was a locked one when it came up
    /// (OnePassword.isLocked): its asks take 1Password's password.
    var locked: Bool?
    /// Asks in a row that the broker refused or that couldn't go out.
    var refusals = 0
    /// Refusals without a reason code (a broker from before codes): the
    /// reason may pass, or may not; after a few, no more asks.
    var codeless = 0
    /// The earliest the next ask goes out (Config.uptime).
    var notBefore: TimeInterval = 0
}

/// The password dialog that has the keyboard: its process and, once the
/// agent shows exactly one, its window.
struct DialogTrack {
    var pid: Int32
    var window: Int?
    var track = ScreenTrack()
    /// When it was first seen, and the agent's facts count then.
    var since: TimeInterval
    var factsThen: Int
}

/// How a screen ask ended.
enum ScreenEnd {
    case denied, expired, done, withdrawn
    /// The broker refused the ask; `later`: the same ask may pass later
    /// (its clock isn't set, it has too many requests); `codeless`: the
    /// broker gave no reason code.
    case refused(later: Bool, codeless: Bool)
    case failed(again: Bool)
}

/// A broker that refuses without a code is asked this many times more for
/// the same prompt, then no more.
let maxCodelessRetries = 3

/// Screen asks: raised from what the daemon reads itself (secure input and
/// the lock, by signature) and what the agent reports (prompt windows,
/// whose owners the daemon checks by signature), and acted on with steps.
extension Daemon {
    /// A process's signature, cached per pid and start time.
    func identity(_ pid: Int32) -> CodeIdentity? {
        guard let info = config.processes.info(pid) else { return nil }
        if let cached = identities[pid], cached.start == info.start { return cached.identity }
        if identities.count > 64 { identities.removeAll() }
        let id = config.processes.identity(pid)
        identities[pid] = (info.start, id)
        return id
    }

    func isOnePassword(_ pid: Int32) -> Bool {
        identity(pid)?.isDeveloper(team: OnePassword.team, identifier: OnePassword.bundle) == true
    }

    func evidence() -> ScreenEvidence {
        let console = config.console()
        // Whose prompt-layer windows are 1Password's, by signature, now.
        let owners = Set(facts?.windows.filter(OnePassword.isPromptShaped).map(\.pid) ?? []).filter(isOnePassword)
        return ScreenEvidence(console: console, holder: console.secureInputPID.flatMap(identity), facts: facts, onePassword: owners)
    }

    /// An agent that can say how the password is typed.
    var agentCanType: Bool { agent != nil && facts?.keyMap?.isEmpty == false }

    func poll() {
        polls += 1
        let console = config.console()
        // Fast user switching: only the console user's agent tells the truth.
        if !config.userMode, let agent, let uid = console.uid, agent.peer.uid != uid {
            Log.info("agent of uid \(agent.peer.uid) dropped: uid \(uid) has the console")
            agent.conn.close()
        }
        withdrawVanished(console)
        noteMissingAgent(console)
        noteMaintenance()
        raise(console)
    }

    /// Raises what the screen shows now. Runs with every poll, and at once
    /// when the agent's facts change: a prompt needn't wait for the next poll.
    func raise(_ console: ConsoleState? = nil) {
        let console = console ?? config.console()
        if (console.secureInputPID != nil) != (secureInputSince != nil) {
            secureInputSince = console.secureInputPID == nil ? nil : config.uptime()
        }
        guard roster != nil, link.isReady else { return }
        pollOnePassword(console)
        bindDialogAsks()
        pollSecurityAgent(console)
    }

    /// Nobody held secure input until a moment ago: longer than the agent
    /// and this daemon take to see a prompt that came up with it.
    var secureInputIsNew: Bool { secureInputSince.map { config.uptime() - $0 <= 2 * config.pollInterval + 1 } == true }

    /// The installer's flag that keeps sudo approvals off stayed after an
    /// install or update failed: said once an hour, since nothing else on
    /// this Mac says it (sudo just asks for the password).
    func noteMaintenance() {
        guard let since = TargetStore(paths: config.paths).failedMaintenance() else { return }
        sayOnce("maintenance", every: 3600, "sudo approvals are off: " + Maintenance.offNote(since: since)
            + " (the maintenance flag stayed after the install)")
    }

    /// Withdraws an undecided ask from the broker and its approvers.
    func withdraw(_ p: PendingAsk, _ why: String) {
        link.send(LinkMessage(op: "cancel", id: p.ask.id))
        finish(p, .unavailable, "")
        Log.info("\(p.ask.kind) \(p.ask.id) withdrawn: \(why)")
        screenEnded(p, .withdrawn)
    }

    /// Binds each undecided password-dialog ask to its dialog: the first
    /// window the agent shows of its process while it is the only one.
    /// Another window in its place, or a second one, withdraws the ask: an
    /// approval given for one dialog must never type into another.
    func bindDialogAsks() {
        guard let facts else { return }
        for p in pending.values where !p.decided && !p.driving && p.ask.kind == Kind.securityAgent {
            guard let pid = p.plan?.holderPID else { continue }
            let dialogs = PasswordDialog.windows(in: facts, pid: pid)
            if let bound = p.plan?.window {
                guard dialogs.count > 1 || dialogs.first.map({ $0.number != bound.number }) == true else { continue }
                withdraw(p, "its dialog \(bound.summary) isn't the only one up any more ("
                    + dialogs.map(\.summary).joined(separator: "; ") + ")")
            } else if dialogs.count == 1 {
                p.plan?.window = dialogs[0]
                if dialogTrack?.track.askID == p.ask.id { dialogTrack?.window = dialogs[0].number }
                Log.info("securityagent \(p.ask.id) is bound to dialog \(dialogs[0].summary)")
            } else if dialogs.count > 1 {
                withdraw(p, "\(dialogs.count) dialogs of pid \(pid) at once, and the ask wasn't bound to one")
            }
        }
    }

    /// Without an agent no 1Password prompt is seen at all: the log says so
    /// while someone is logged in.
    func noteMissingAgent(_ console: ConsoleState) {
        guard agent == nil, console.uid != nil else {
            agentMissingSince = nil
            return
        }
        let t = config.uptime()
        guard let since = agentMissingSince else {
            agentMissingSince = t
            return
        }
        if t - since >= 10 {
            sayOnce("no agent", "no agent is connected: 1Password prompts aren't seen, and nothing can be typed")
        }
    }

    // MARK: Raising

    /// The delay before the next ask after `refusals` in a row.
    func backoff(_ refusals: Int) -> TimeInterval {
        guard !config.askBackoff.isEmpty else { return 0 }
        return config.askBackoff[min(max(refusals, 1), config.askBackoff.count) - 1]
    }

    func pollOnePassword(_ console: ConsoleState) {
        guard let facts else { return }
        var prompts: [WindowFact] = []
        for w in facts.windows where w.layer == OnePassword.layer {
            // Any app's menus are at this layer: only a window with a
            // prompt's shape, or one that says it is 1Password's, is looked
            // at. Every reason such a window isn't asked for gets a line:
            // this is where a prompt goes unseen.
            let shaped = OnePassword.isPromptShaped(w)
            let claims = w.bundle == OnePassword.bundle || w.owner == "1Password"
            guard shaped || claims else { continue }
            guard isOnePassword(w.pid) else {
                // Said of 1Password's own processes too (a helper with
                // another identifier): the prompt may be theirs.
                let id = identity(w.pid)
                if claims || id?.team == OnePassword.team {
                    sayOnce("impostor \(w.number)", "onepassword: window \(w.summary) looks like 1Password's, but its owner is signed \(id?.signer ?? "by nobody") as \(Display.safe(id?.identifier ?? "nothing", maxBytes: 128)), not as 1Password's app: ignored")
                }
                continue
            }
            guard shaped else {
                sayOnce("shape \(w.number)", "onepassword: 1Password's window \(w.summary) isn't a prompt (400 wide, 15 % either way, 294 to 520 high, visible): not asking")
                continue
            }
            prompts.append(w)
        }
        // A track lasts as long as its window, or its open ask.
        let present = Set(facts.windows.map(PromptKey.init))
        promptTracks = promptTracks.filter { present.contains($0.key) || $0.value.askID.map { pending[$0] != nil } == true }
        for prompt in prompts {
            let key = PromptKey(prompt)
            var track = promptTracks[key] ?? ScreenTrack()
            defer { promptTracks[key] = track }
            guard track.askID == nil, track.settled == nil else { continue }
            guard let display = facts.display else {
                sayOnce("display \(prompt.number)", "onepassword: prompt \(prompt.summary), but the agent names no main display: not asking")
                continue
            }
            // A prompt behind the lock screen can't be clicked: wait for unlock.
            guard !console.locked else {
                sayOnce("locked \(prompt.number)", "onepassword: prompt \(prompt.summary) is behind the lock screen: asking once it is unlocked")
                continue
            }
            // The JetKVM's pointer reaches the main display only.
            guard OnePassword.isOnDisplay(prompt.rect, display) else {
                sayOnce("offscreen \(prompt.number)", "onepassword: prompt \(prompt.summary) isn't wholly on the main display (\(Int(display.w))×\(Int(display.h))), where the JetKVM's pointer can click it: not asking")
                continue
            }
            // The master password only for a locked prompt: an unlocked one
            // takes a click, and the password never leaves the approver.
            // Decided once, when the prompt is first seen: its field may
            // lose the keyboard later.
            let locked = track.locked ?? OnePassword.isLocked(prompt, held: console.secureInputPID != nil, lately: secureInputIsNew)
            track.locked = locked
            guard !locked || facts.keyMap?.isEmpty == false else {
                sayOnce("keymap \(prompt.number)", "onepassword: prompt \(prompt.summary) wants 1Password's password, but the agent has no key map to type it with: not asking")
                continue
            }
            guard config.uptime() >= track.notBefore else { continue }
            // Which process asked, 1Password doesn't tell: the newest op
            // run from a shell is a guess, and the ask says so (no
            // requester field, which would read as fact).
            // Which prompt it is (the CLI's, the SSH agent's, another app's)
            // the window doesn't say without screen recording.
            var detail = "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app)."
            if let chain = requestingOp() {
                let args = chain.first?.process.args ?? []
                let command = args.isEmpty ? chain.first?.name ?? "op" : Display.command(args, maxBytes: 512)
                detail += "\nProbably requested by: \(command), as it says itself (\(Chain.summary(chain)))"
            }
            let previous = facts.frontmost?.bundle == OnePassword.bundle ? nil : facts.frontmost
            guard let p = send(kind: Kind.onePassword, title: "1Password access requested", detail: detail, requester: nil,
                               evidence: Evidence(locked: false, window: prompt.rect, display: display),
                               secret: locked ? SecretKind.onePassword : SecretKind.none,
                               lifetime: Daemon.onePasswordLifetime) else {
                track.refusals += 1
                let wait = backoff(track.refusals)
                track.notBefore = config.uptime() + wait
                Log.info(String(format: "onepassword: the ask for prompt %@ couldn't go out (%@): trying again in %.0f s", prompt.summary, sendProblem, wait))
                continue
            }
            p.plan = ScreenPlan(kind: Kind.onePassword, window: prompt, display: display, previousApp: previous,
                                consoleUID: console.uid)
            p.screen = .prompt(key)
            track.askID = p.ask.id
            Log.info("onepassword \(p.ask.id) is for prompt \(prompt.summary)" + (locked ? ", locked" : "") + (track.retried ? ", asked once more" : ""))
        }
    }

    /// The `op` process probably behind a 1Password prompt: the newest one
    /// run from a shell. A guess, for the approver's information only.
    func requestingOp() -> [ChainEntry]? {
        // 1Password's own op only: any process can call itself op.
        let ops = config.processes.all().filter { $0.comm == "op" && identity($0.pid)?.team == OnePassword.team }
            .sorted { $0.start > $1.start }
        for op in ops {
            let chain = Chain.build(from: op.pid, inspector: config.processes)
            if Chain.reachesShell(chain) { return chain }
        }
        return nil
    }

    func pollSecurityAgent(_ console: ConsoleState) {
        let t = config.uptime()
        guard let pid = console.secureInputPID, !console.locked, let holder = identity(pid), holder.isApple(Holders.securityAgent) else {
            // The dialog asked for is the same one while its window stays,
            // also when its field lets go of the keyboard for a moment.
            if let d = dialogTrack {
                let up = d.window.map { w in facts?.windows.contains { $0.number == w && $0.pid == d.pid } == true } ?? false
                if !up { dialogTrack = nil }
            }
            // A dialog that shows while another process (or nobody) has the
            // keyboard can't be typed into: the log says why nothing asks,
            // once that has lasted (a dialog takes the keyboard a moment
            // after it shows).
            if !console.locked, let facts, let dialog = PasswordDialog.visible(in: facts).first {
                if unheldDialog?.window != dialog.number { unheldDialog = (dialog.number, t) }
                if let since = unheldDialog?.since, t - since >= config.withdrawAfter {
                    let who = console.secureInputPID.map { "pid \($0) (\(Display.safe(identity($0)?.identifier ?? "unsigned", maxBytes: 128)))" } ?? "nobody"
                    sayOnce("unheld \(dialog.number)", "securityagent: dialog window \(dialog.summary) is up, but secure input is with \(who), not with a SecurityAgent: not asking")
                }
            } else {
                unheldDialog = nil
            }
            return
        }
        unheldDialog = nil
        // The dialog it is: with two dialogs of the same process, a
        // password approved for one could go into the other.
        let dialogs = facts.map { PasswordDialog.windows(in: $0, pid: pid) } ?? []
        if let d = dialogTrack, d.pid != pid || (d.window != nil && dialogs.count == 1 && dialogs[0].number != d.window) {
            dialogTrack = nil // another dialog
        }
        var d = dialogTrack ?? DialogTrack(pid: pid, since: t, factsThen: factsCount)
        defer { dialogTrack = d }
        if dialogTrack == nil {
            // The agent's facts may be from before the dialog: ask it now
            // (its answer raises the ask, no waiter needed).
            agent?.conn.send(LocalMessage(op: "refresh"))
        }
        guard d.track.askID == nil, d.track.settled == nil else { return }
        // One ask at a time for this process's dialogs: the one before is
        // still open, or still being typed for. Unless that one was for
        // another window, it is this dialog's (the keyboard was away for a
        // moment): how it ends counts for this dialog.
        if let open = pending.values.first(where: { $0.ask.kind == Kind.securityAgent && $0.plan?.holderPID == pid }) {
            let asked = open.plan?.window?.number
            if asked == nil || dialogs.count != 1 || asked == dialogs[0].number {
                d.track.askID = open.ask.id
                if d.window == nil { d.window = asked }
            }
            return
        }
        guard dialogs.count <= 1 else {
            sayOnce("dialogs \(pid)", "securityagent: \(dialogs.count) dialogs of pid \(pid) at once (\(dialogs.map(\.summary).joined(separator: "; "))): asking for none")
            return
        }
        // Typing needs the agent's key map: without one the approval would
        // only fail after it was given.
        guard agentCanType else {
            sayOnce("no key map", "securityagent: a password dialog has the keyboard, but no agent with a key map is connected: not asking")
            return
        }
        // Its window, from facts the agent sent after the dialog had the
        // keyboard; without any for a while, the ask goes out unbound.
        if dialogs.isEmpty || factsCount == d.factsThen {
            guard t - d.since >= config.dialogGrace else { return }
        }
        if d.window == nil { d.window = dialogs.first?.number }
        guard t >= d.track.notBefore else { return }
        // Only what root verified: which app opened the dialog isn't known;
        // the app in front is a hint, and the ask says so.
        var detail = "A macOS password dialog (\(Display.safe(holder.identifier ?? "SecurityAgent", maxBytes: 128))) has the keyboard."
        if let front = facts?.frontmost?.name {
            detail += "\nIn front when it came up: \(Display.safe(front, maxBytes: 128)). Approve only if you started what asks."
        }
        guard let p = send(kind: Kind.securityAgent, title: "macOS asks for your password", detail: detail, requester: nil,
                           evidence: Evidence(locked: false, secureInput: SecureInput(pid: Int(pid), bundle: holder.identifier ?? "",
                                                                                      team: nil), display: facts?.display),
                           secret: SecretKind.mac) else {
            d.track.refusals += 1
            let wait = backoff(d.track.refusals)
            d.track.notBefore = t + wait
            Log.info(String(format: "securityagent: the ask for the dialog of pid %d couldn't go out (%@): trying again in %.0f s", pid, sendProblem, wait))
            return
        }
        p.plan = ScreenPlan(kind: Kind.securityAgent, window: dialogs.first, holderPID: pid, consoleUID: console.uid)
        p.screen = .dialog(pid)
        d.track.askID = p.ask.id
        Log.info("securityagent \(p.ask.id) is for " + (dialogs.first.map { "dialog \($0.summary)" } ?? "the dialog of pid \(pid) (the agent shows no window of it)")
            + (d.track.retried ? ", asked once more" : ""))
    }

    /// An approver asked to unlock. Only a request it signed (its transport
    /// key, checked against this daemon's own roster, fresh, once, and not
    /// more than every 30 s per approver) raises an ask: the relay and the
    /// JetKVM can't make a locked Mac ask for its password.
    func takeUnlock(_ env: Envelope?) {
        guard let env, let roster = roster?.roster else { return Log.info("unlock asked without a signed request") }
        let request: UnlockRequest
        do {
            request = try UnlockRequest.verify(env, roster: roster, target: signer.id, now: now())
        } catch {
            return Log.info("unlock request refused: \(error)")
        }
        let t = now()
        unlockNonces = unlockNonces.filter { $0.value > t }
        guard unlockNonces[request.nonce.data] == nil else { return Log.info("unlock request replayed") }
        unlockNonces[request.nonce.data] = t + 2 * Limits.clockSkew
        if let last = lastUnlock[request.approver], t - last < Self.unlockCooldown {
            return Log.info("unlock asked again within \(Self.unlockCooldown) s")
        }
        if raiseUnlock(by: request.approver) { lastUnlock[request.approver] = t }
    }

    static let unlockCooldown: Int64 = 30

    /// Raises the unlock ask: only on a locked screen whose keyboard (if
    /// anyone's) is the login window's, and only while an agent can say how
    /// the password is typed.
    @discardableResult
    func raiseUnlock(by approver: String) -> Bool {
        let console = config.console()
        guard console.locked else { Log.info("unlock asked, but the screen isn't locked"); return false }
        var secureInput: SecureInput?
        if let pid = console.secureInputPID {
            guard identity(pid)?.isApple(Holders.loginWindow) == true else {
                Log.info("unlock asked, but another process (pid \(pid)) has the keyboard")
                return false
            }
            secureInput = SecureInput(pid: Int(pid), bundle: "com.apple.loginwindow", team: nil)
        }
        guard agentCanType else {
            sayOnce("unlock no key map", "unlock asked, but no agent with a key map is connected: not asking")
            return false
        }
        guard !pending.values.contains(where: { $0.ask.kind == Kind.unlock }) else {
            Log.info("unlock asked, but an unlock ask is open already")
            return false
        }
        let name = roster?.roster.approver(approver)?.name ?? approver
        guard let p = send(kind: Kind.unlock, title: "Unlock \(Display.safe(config.computerName, maxBytes: 256))",
                           detail: "Requested by \(Display.safe(name, maxBytes: 256))", requester: nil,
                           evidence: Evidence(locked: true, secureInput: secureInput, display: facts?.display),
                           secret: SecretKind.mac, requestedBy: approver) else {
            Log.info("unlock asked, but the ask can't go out (\(sendProblem))")
            return false
        }
        p.plan = ScreenPlan(kind: Kind.unlock, consoleUID: console.uid)
        p.screen = .unlock
        return true
    }

    /// Withdraws an undecided screen ask whose prompt has been gone for 2 s
    /// (dismissed by hand, or answered at the keyboard).
    func withdrawVanished(_ console: ConsoleState) {
        let t = config.uptime()
        for p in pending.values where !p.decided && p.plan != nil {
            let gone: Bool
            switch p.ask.kind {
            case Kind.onePassword:
                // The same window: a number back after it was missing is
                // another prompt.
                let asked = p.plan?.window.map(PromptKey.init)
                gone = facts.map { f in !f.windows.contains { w in
                    w.number == asked?.number && w.layer == OnePassword.layer && (asked?.firstSeen == nil || w.firstSeen == asked?.firstSeen)
                } } ?? false
            case Kind.securityAgent:
                let dialogGone = p.plan?.window.map { w in facts.map { !$0.windows.contains { $0.number == w.number } } ?? false } ?? false
                gone = console.secureInputPID != p.plan?.holderPID || dialogGone
            case Kind.unlock: gone = !console.locked
            default: gone = false
            }
            guard gone else {
                p.missingSince = nil
                continue
            }
            let since = p.missingSince ?? t
            p.missingSince = since
            if t - since >= config.withdrawAfter { withdraw(p, "it left the screen") }
        }
    }

    /// Notes how a screen ask ended, for what is asked next for its prompt.
    func screenEnded(_ p: PendingAsk, _ end: ScreenEnd) {
        guard let key = p.screen else { return }
        var track: ScreenTrack
        switch key {
        case .prompt(let prompt):
            guard let t = promptTracks[prompt], t.askID == p.ask.id else { return }
            track = t
        case .dialog(let pid):
            guard let d = dialogTrack, d.pid == pid, d.track.askID == p.ask.id else { return }
            track = d.track
        case .unlock:
            return // only an approver raises one
        }
        track.askID = nil
        let kind = p.ask.kind, id = p.ask.id
        switch end {
        case .refused(let later, let codeless):
            guard later else {
                // Another ask for the same prompt would be refused the same.
                track.settled = "refused"
                Log.info("\(kind) \(id): not asking again for what is on the screen (the JetKVM would refuse it again)")
                break
            }
            if codeless {
                // The reason may be one that never passes: a few more asks,
                // not one every 30 s for as long as the prompt stays.
                track.codeless += 1
                guard track.codeless <= maxCodelessRetries else {
                    track.settled = "refused"
                    Log.info("\(kind) \(id): not asking again for what is on the screen (the JetKVM refused it \(track.codeless) times without saying why)")
                    break
                }
            }
            track.refusals += 1
            let wait = backoff(track.refusals)
            track.notBefore = config.uptime() + wait
            Log.info(String(format: "%@ %@: asking again in %.0f s if it is still on the screen", kind, id, wait))
        case .denied:
            track.settled = "denied"
        case .expired:
            track.settled = "expired"
            Log.info("\(kind) \(id): not asking again for what is on the screen")
        case .done:
            track.settled = "done"
        case .withdrawn:
            break // should it come back, it is asked for again
        case .failed(let again):
            if again, !track.retried {
                track.retried = true
                track.refusals = 0
                track.notBefore = config.uptime() + config.retryDelay
                Log.info("\(kind) \(id): asking once more if it is still on the screen")
            } else {
                track.settled = "failed"
                Log.info("\(kind) \(id): not asking again for what is on the screen" + (again ? " (it was asked twice)" : ""))
            }
        }
        switch key {
        case .prompt(let prompt): promptTracks[prompt] = track
        case .dialog: dialogTrack?.track = track
        case .unlock: break
        }
    }

    // MARK: Acting

    func drive(_ p: PendingAsk) {
        guard let plan = p.plan else { return }
        p.driving = true
        p.expiry?.cancel()
        let io = DaemonScreenIO(daemon: self, id: p.ask.id, kind: plan.kind, refresh: config.driverTuning.refresh)
        let tuning = config.driverTuning
        // One driver at a time.
        drivers.async { [weak self] in
            let report = ScreenDriver(io: io, plan: plan, tuning: tuning).run()
            self?.queue.async {
                guard let self else { return }
                Log.info("\(plan.kind) \(p.ask.id) \(report.ok ? "done" : "failed"): \(report.note)")
                self.link.send(LinkMessage(op: "done", id: p.ask.id, ok: report.ok, note: report.note))
                if self.pending[p.ask.id] === p { self.pending[p.ask.id] = nil }
                self.screenEnded(p, report.ok ? .done : .failed(again: report.again))
            }
        }
    }
}

/// The driver's IO through the daemon: evidence from the console and the
/// agent, steps over the link (blocking the driver's thread, not the queue).
final class DaemonScreenIO: ScreenIO {
    private weak var daemon: Daemon?
    private let id: String
    private let kind: String
    private let refresh: TimeInterval
    private let lock = NSLock()
    private var outcomes: [Int: StepOutcome] = [:]
    private var signals: [Int: DispatchSemaphore] = [:]

    init(daemon: Daemon, id: String, kind: String = "screen", refresh: TimeInterval = 0.5) {
        self.daemon = daemon; self.id = id; self.kind = kind; self.refresh = refresh
    }

    func liveConsole() -> ConsoleState { daemon?.config.console() ?? ConsoleState() }

    func now() -> TimeInterval { daemon?.config.uptime() ?? ProcessInfo.processInfo.systemUptime }

    func log(_ line: String) { Log.info("\(kind) \(id): \(line)") }

    /// Straight onto the link, not through the daemon's queue: whatever
    /// waits there mustn't delay an abort while a password is typed.
    func abort() {
        guard let daemon else { return }
        _ = daemon.link.sendNow(LinkMessage(op: "abort", id: id))
    }

    func evidence(refresh wanted: Bool) -> ScreenEvidence {
        guard let daemon else { return ScreenEvidence(console: ConsoleState(), fresh: false) }
        var answered = false
        if wanted {
            let fresh = DispatchSemaphore(value: 0)
            let seq = daemon.queue.sync { daemon.refreshFacts { fresh.signal() } }
            answered = fresh.wait(timeout: .now() + refresh) == .success
            // An agent that hangs mustn't leave a waiter behind with every look.
            if !answered, let seq { daemon.queue.async { daemon.refreshWaiters[seq] = nil } }
        }
        return daemon.queue.sync {
            var ev = daemon.evidence()
            ev.fresh = answered && daemon.agent != nil
            return ev
        }
    }

    func start(_ step: Step) -> Int {
        guard let daemon else { return -1 }
        let sem = DispatchSemaphore(value: 0)
        let seq: Int = daemon.queue.sync {
            daemon.stepSeq += 1
            let seq = daemon.stepSeq
            lock.lock(); signals[seq] = sem; lock.unlock()
            let done: (StepOutcome) -> Void = { [weak self] outcome in
                guard let self else { return }
                self.lock.lock(); self.outcomes[seq] = outcome; self.lock.unlock()
                sem.signal()
            }
            if daemon.link.send(LinkMessage(op: "step", id: id, seq: seq, step: step)) {
                daemon.stepWaiters["\(id)#\(seq)"] = done
            } else {
                done(.failed("the link is down"))
            }
            return seq
        }
        return seq
    }

    func wait(_ ticket: Int, timeout: TimeInterval) -> StepOutcome? {
        lock.lock()
        let sem = signals[ticket]
        let ready = outcomes[ticket]
        lock.unlock()
        if let ready { return ready }
        guard let sem, sem.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return outcomes[ticket]
    }

    func activate(_ app: AppRef) {
        guard let daemon else { return }
        daemon.queue.async { daemon.agent?.conn.send(LocalMessage(op: "activate", app: app)) }
    }

    func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }
}
