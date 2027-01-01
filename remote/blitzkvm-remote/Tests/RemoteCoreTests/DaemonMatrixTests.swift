import ApprovalKit
import Darwin
import XCTest
@testable import RemoteCore

/// What the daemon asks for, when, and what it says in its log when it
/// doesn't: refused and unsent asks, prompts that were answered, dialogs
/// one after another, a missing agent, windows that are no prompts.
final class DaemonMatrixTests: DaemonCase {
    let dialog = WindowFact(number: 900, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 542, y: 320, w: 420, h: 260, alpha: 1)

    func onePasswordAsks() -> [(id: String, ask: Ask, at: Date)] { broker.asked.filter { $0.ask.kind == Kind.onePassword } }

    func testCoveredSudoKeepsCommandAndAnchorNameOutOfLog() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { return XCTFail("socketpair") }
        defer { close(fds[0]); close(fds[1]) }
        let client = Client(conn: LineConn(fd: fds[0], queue: daemon.queue), peer: PeerCredentials(uid: 0, pid: 6001))
        daemon.queue.sync {
            processes.add(ProcInfo(pid: 6000, ppid: 5001, uid: getuid(), comm: "sudo", start: 40),
                          path: "/usr/bin/sudo", args: ["sudo", "tool", "--token=argument-secret"])
            processes.procs[5000]?.path = "/tmp/anchor-secret"
            let anchor = Anchor(pid: 5000, start: 15, name: "anchor-secret")
            let key = Grants.Key(kind: Kind.sudo, uid: getuid(), anchor: anchor, tty: nil, session: nil)
            daemon.grants.add(key, minutes: 10, now: Double(daemon.now()))
            daemon.pam(client, LocalMessage(op: "pam", pid: 6000))
        }
        XCTAssertEqual(logged("approved by an earlier grant"), 1)
        XCTAssertEqual(logged("argument-secret"), 0)
        XCTAssertEqual(logged("anchor-secret"), 0)
    }

    // MARK: S2: refused asks

    /// The broker refuses an ask (its clock isn't set: code `clock`; too
    /// many requests, from a broker of before codes): the log says so with
    /// the reason, and the prompt is asked for again after the backoff, not
    /// with every poll.
    func testRefusedAskIsLoggedAndRaisedAgain() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.rejectNext = [("the JetKVM's clock isn't set yet", "clock"), ("too many requests", nil)]
        agent.facts = AgentFacts(frontmost: terminal, windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 3))
        let asks = onePasswordAsks()
        guard asks.count == 3 else { return XCTFail("\(asks.count) asks") }
        XCTAssertEqual(logged("onepassword \(asks[0].id) refused by the JetKVM: the JetKVM's clock isn't set yet (clock)"), 1)
        XCTAssertEqual(logged("onepassword \(asks[1].id) refused by the JetKVM: too many requests"), 1)
        XCTAssertEqual(logged("asking again in"), 2)
        XCTAssertGreaterThanOrEqual(asks[1].at.timeIntervalSince(asks[0].at), 0.19, "the first backoff")
        XCTAssertGreaterThanOrEqual(asks[2].at.timeIntervalSince(asks[1].at), 0.39, "the second, longer")
        // The third is the prompt's ask like any other.
        broker.onStep = { [agent] step in if step.click != nil { agent.facts.windows = [] } }
        try approve(req)
        XCTAssertEqual(try waitDone(req).ok, true)
    }

    /// The broker's code says whether the same ask may pass later. `busy`
    /// and `clock` may; an ask it refuses for the clocks being apart, for
    /// its target or as invalid would be refused again: the prompt isn't
    /// asked for again, and the log says why.
    func testAskRefusedForGoodIsNotRaisedAgain() throws {
        XCTAssertTrue(["clock", "busy", "expired", "internal", nil].allSatisfy(RejectCode.mayPassLater))
        XCTAssertFalse(["skew", "duplicate", "target", "off", "invalid", "something new"].contains(where: RejectCode.mayPassLater))
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.rejectNext = [("the clocks are 75 s apart", "skew")]
        agent.facts = AgentFacts(windows: [prompt], display: display)
        waitLog("refused by the JetKVM: the clocks are 75 s apart (skew)")
        waitLog("not asking again for what is on the screen (the JetKVM would refuse it again)")
        skip(120)
        settle()
        XCTAssertEqual(onePasswordAsks().count, 1)
        // Another prompt is asked for as ever.
        var second = prompt
        second.number = 82
        agent.facts = AgentFacts(windows: [prompt, second], display: display)
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword, number: 2))
    }

    /// The broker's request for a screen ask doesn't check out (here: not
    /// signed by the broker's key). The ask ends at once, the broker is
    /// told, and the prompt is asked for once more.
    func testRefusedRequestEndsTheScreenAsk() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.autoRequest = false
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let first = try XCTUnwrap(broker.wait { $0.askLog.first })
        broker.autoRequest = true // for the ask that follows
        let forged = try Envelope.sign(TestRequest(ask: try XCTUnwrap(broker.asks[first.id]), seal: B64Data(world.brokerSeal.publicKey),
                                                   issued: now(), expires: first.ask.expires), type: "request", with: SoftwareSigner())
        broker.send(LinkMessage(op: "request", request: forged))
        let done = try XCTUnwrap(broker.waitMessage("done") { $0.id == first.id })
        XCTAssertEqual(done.ok, false)
        XCTAssertTrue(done.note?.hasPrefix("request refused: ") == true, done.note ?? "")
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.pending[first.id] == nil } })
        waitLog("onepassword \(first.id): the JetKVM's request refused:")
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword, number: 2), "asked once more")
    }

    /// The daemon refuses the decision the broker took (here: signed with a
    /// key that isn't the approver's). Nothing is clicked, the broker hears
    /// `done` with the reason at once (it holds the session's input until
    /// then), and the prompt is asked for once more.
    func testRefusedDecisionEndsTheScreenAsk() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        let forged = try req.decide(DecisionValue.approve, approver: world.a.id, signer: SoftwareSigner(), now: now())
        broker.send(LinkMessage.decision(req.id, forged))
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertTrue(done.note?.hasPrefix("decision refused: ") == true, done.note ?? "")
        XCTAssertTrue(broker.messages("step").isEmpty, "nothing is clicked on a decision that doesn't check out")
        waitLog("onepassword \(req.id): decision refused:")
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword, number: 2), "asked once more")
        XCTAssertTrue(broker.messages("step").isEmpty)
    }

    // MARK: S3: answered prompts

    /// A denied prompt and one nobody answered stay on the screen: neither
    /// is asked for again, and the log says so.
    func testDeniedAndExpiredPromptsAreNotAskedAgain() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let denied = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        try deny(denied)
        waitLog("onepassword \(denied.id) denied by Owner's iPhone")

        var second = prompt
        second.number = 82
        second.x = 40
        agent.facts = AgentFacts(windows: [prompt, second], display: display)
        let expired = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 2))
        XCTAssertEqual(expired.ask.evidence?.window, second.rect)
        // Its time is up (60 s on the daemon's own timer).
        daemon.queue.sync { daemon.pending[expired.id]?.expiry?.perform() }
        waitLog("onepassword \(expired.id) expired: nobody answered in 60 s")
        waitLog("onepassword \(expired.id): not asking again for what is on the screen")
        XCTAssertNotNil(broker.waitMessage("cancel") { $0.id == expired.id })
        skip(120)
        settle()
        XCTAssertEqual(onePasswordAsks().count, 2, "both prompts are still up, and neither is asked for again")
    }

    /// Decision (c): an approval that failed for a technical reason (here
    /// the JetKVM refuses the click) is asked for once more while the prompt
    /// stays, and not a third time.
    func testFailedAnswerIsAskedForOnceMore() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(frontmost: terminal, windows: [prompt], display: display)
        broker.stepOK = false
        let first = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        try approve(first)
        XCTAssertEqual(try waitDone(first).note, "the JetKVM refused a step: refused")
        waitLog("onepassword \(first.id): asking once more if it is still on the screen")

        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 2))
        XCTAssertNotEqual(second.id, first.id)
        XCTAssertEqual(second.ask.evidence?.window, prompt.rect, "for the same prompt")
        waitLog("onepassword \(second.id) is for prompt 81 (pid 7000) 400×346 at 552,301, asked once more")
        try approve(second)
        XCTAssertEqual(try waitDone(second).ok, false)
        waitLog("onepassword \(second.id): not asking again for what is on the screen (it was asked twice)")
        skip(120)
        settle()
        XCTAssertEqual(onePasswordAsks().count, 2)
    }

    /// A wrong password is no technical reason: the dialog isn't asked for
    /// again.
    func testWrongPasswordIsNotAskedForAgain() throws {
        let agent = try typingAgent(AgentFacts(windows: [dialog]))
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        try approve(req, secret: "ab")
        XCTAssertEqual(try waitDone(req).note, "the dialog is still there; was the password right?")
        waitLog("securityagent \(req.id): not asking again for what is on the screen")
        skip(120)
        settle()
        XCTAssertEqual(broker.asked.count, 1)
        // Typed once, with the agent's map, then Return.
        XCTAssertEqual(broker.messages("step").compactMap { $0.step?.keys }, [[[0x28, 0]]])
        XCTAssertEqual(broker.messages("step").filter { $0.step?.secret != nil }.count, 1)
    }

    /// S3: the SecurityAgent shows its next dialog the moment the first took
    /// the password, and keeps secure input all along. The first approval is
    /// done, and the second dialog gets an ask of its own.
    func testSecondDialogOfTheSameProcessGetsItsOwnAsk() throws {
        let agent = try typingAgent(AgentFacts(windows: [dialog]))
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let first = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        waitLog("securityagent \(first.id) is for dialog 900 (pid 6100) 420×260 at 542,320")
        var next = dialog
        next.number = 901
        broker.onStep = { [agent] step in
            if step.keys == [[0x28, 0]] { agent.changeQuietly { $0.windows = [next] } } // the next dialog, same process
        }
        try approve(first, secret: "ab")
        let done = try waitDone(first)
        XCTAssertEqual(done.ok, true, done.note ?? "")
        XCTAssertEqual(done.note, "the dialog took the password")
        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent, number: 2))
        waitLog("securityagent \(second.id) is for dialog 901")
        XCTAssertNotEqual(second.id, first.id)
    }

    /// The dialog's field lets go of the keyboard for a while (a click
    /// beside it) and takes it back: the ask is withdrawn, and the dialog is
    /// asked for again. Denied, it stays denied through another such moment.
    func testDialogThatLosesTheKeyboardForAWhile() throws {
        let agent = try typingAgent(AgentFacts(windows: [dialog]))
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let first = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        setConsole(ConsoleState(uid: getuid()))
        XCTAssertNotNil(broker.waitMessage("cancel") { $0.id == first.id })
        waitLog("securityagent \(first.id) withdrawn: it left the screen")
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent, number: 2))
        try deny(second)
        setConsole(ConsoleState(uid: getuid()))
        settle(polls: 2)
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        settle()
        XCTAssertEqual(broker.asked.count, 2, "the same dialog, denied: not asked for a third time")
    }

    /// The agent shows no window for the dialog, so only the keyboard says
    /// it is there. It lets go for one poll while its ask is open, and is
    /// denied after: the ask was this dialog's, and it stays denied.
    func testDialogWithoutAWindowStaysDeniedThroughAFlicker() throws {
        try restartDaemon { $0.withdrawAfter = 5 } // the flicker is no withdrawal, however slow this Mac is
        let agent = try typingAgent()
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        waitLog("securityagent \(req.id) is for the dialog of pid 6100 (the agent shows no window of it)")
        setConsole(ConsoleState(uid: getuid()))
        settle(polls: 2)
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        settle(polls: 2)
        try deny(req)
        skip(5)
        settle()
        XCTAssertEqual(broker.asked.count, 1)
    }

    // MARK: S4: no agent, no typing asks

    /// Decision (d): without an agent with a key map, a password dialog and
    /// an unlock request raise no ask (the approval could only fail), and
    /// the log says so once a minute. Once the agent is there, the dialog
    /// is asked for.
    func testNoTypingAskWithoutAnAgent() throws {
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        waitLog("securityagent: a password dialog has the keyboard, but no agent with a key map is connected: not asking")
        settle(polls: 6)
        XCTAssertEqual(logged("no agent with a key map is connected"), 1, "once, not with every poll")
        skip(61)
        XCTAssertTrue(eventually { self.logged("no agent with a key map is connected") == 2 }, "and again a minute later")
        skip(11)
        waitLog("no agent is connected: 1Password prompts aren't seen, and nothing can be typed")
        XCTAssertTrue(broker.asked.isEmpty)

        // An agent without a key map is no better.
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(display: display)
        settle()
        XCTAssertTrue(broker.asked.isEmpty)
        agent.facts = AgentFacts(display: display, keyMap: Self.typingMap)
        XCTAssertNotNil(broker.waitRequest(kind: Kind.securityAgent))
    }

    func testNoUnlockAskWithoutAnAgent() throws {
        setConsole(ConsoleState(uid: getuid(), locked: true, secureInputPID: 90))
        let u = UnlockRequest(broker: world.brokerInfo.id, target: Wire.kid(world.target), approver: world.a.id,
                              issued: Int64(Date().timeIntervalSince1970))
        broker.send(LinkMessage(op: "unlock", unlock: try Envelope.sign(u, type: "unlock", with: world.a.transport)))
        waitLog("unlock asked, but no agent with a key map is connected: not asking")
        XCTAssertTrue(broker.asked.isEmpty)
        // Nothing was asked: the approver may ask again at once.
        XCTAssertTrue(daemon.queue.sync { daemon.lastUnlock.isEmpty })
    }

    /// A locked 1Password prompt wants its password typed: no key map, no ask.
    func testLockedPromptNeedsAKeyMap() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [lockedPrompt], display: display)
        waitLog("wants 1Password's password, but the agent has no key map to type it with: not asking")
        settle()
        XCTAssertTrue(broker.asked.isEmpty)
        agent.facts = AgentFacts(windows: [lockedPrompt], display: display, keyMap: Self.typingMap)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        XCTAssertEqual(req.ask.secret, SecretKind.onePassword)
    }

    // MARK: S16, S14: the SecurityAgent's windows

    /// A window of the SecurityAgent that is no dialog (too small for a
    /// field, or transparent) doesn't stand in the way; two dialogs do,
    /// until one is gone.
    func testOnlyDialogsCountAsDialogs() throws {
        let tiny = WindowFact(number: 902, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 24, h: 24, alpha: 1)
        let unseen = WindowFact(number: 903, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 1504, h: 948, alpha: 0)
        var other = dialog
        other.number = 901
        other.x = 40
        let agent = try typingAgent(AgentFacts(windows: [dialog, other, tiny, unseen]))
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        waitLog("securityagent: 2 dialogs of pid 6100 at once (900 (pid 6100) 420×260 at 542,320; 901 (pid 6100) 420×260 at 40,320): asking for none")
        settle()
        XCTAssertTrue(broker.asked.isEmpty)
        XCTAssertEqual(logged("dialogs of pid 6100 at once"), 1)

        // One closes: the other is asked for, with the two non-dialogs still up.
        agent.facts = AgentFacts(windows: [dialog, tiny, unseen], display: display, keyMap: Self.typingMap)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        XCTAssertEqual(daemon.queue.sync { daemon.pending[req.id]?.plan?.window?.number }, 900)
    }

    /// S14: a dialog is up, but secure input is with another app (Terminal's
    /// Secure Keyboard Entry): nothing can be typed into it, nothing is
    /// asked, and the log says why.
    func testDialogWhileAnotherAppHasSecureInput() throws {
        // Before the dialog shows: a poll in between would log "with nobody",
        // and the line comes once a minute.
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 5002))
        settle()
        let agent = try typingAgent(AgentFacts(windows: [dialog]))
        defer { agent.close() }
        waitLog("securityagent: dialog window 900 (pid 6100) 420×260 at 542,320 is up, but secure input is with pid 5002 (com.1password.op), not with a SecurityAgent: not asking")
        setConsole(ConsoleState(uid: getuid()))
        settle() // a poll that still holds the old console would take the next minute's line
        skip(61)
        waitLog("is up, but secure input is with nobody, not with a SecurityAgent: not asking")
        XCTAssertTrue(broker.asked.isEmpty)
    }

    /// The dialog has the keyboard before the agent has said that its
    /// window is up: the daemon asks the agent, and the ask is bound to the
    /// window from that answer.
    func testDialogAskWaitsForItsWindow() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        agent.changeQuietly { $0.windows = [self.dialog] }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        XCTAssertEqual(daemon.queue.sync { daemon.pending[req.id]?.plan?.window?.number }, 900)
        XCTAssertGreaterThanOrEqual(agent.refreshes, 1)
    }

    // MARK: S8, S9, S19: the prompt's place and looks

    /// Finding 2 (a): the prompt moved and the display changed between the
    /// ask and the approval. The approver saw it elsewhere: nothing is
    /// clicked, and it is asked for once more, where it is now; that
    /// approval clicks there.
    func testPromptThatMovedIsAskedForAgainWhereItIsNow() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(frontmost: terminal, windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        var moved = prompt
        moved.x = 440
        moved.y = 187
        let smaller = ApprovalKit.Size(w: 1280, h: 720)
        agent.facts = AgentFacts(frontmost: terminal, windows: [moved], display: smaller)
        try approve(req)
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertEqual(done.note, "the 1Password prompt changed; nothing was clicked")
        XCTAssertTrue(broker.messages("step").isEmpty)

        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 2))
        XCTAssertEqual(second.ask.evidence?.window, moved.rect)
        broker.onStep = { [agent] step in if step.click != nil { agent.facts.windows = [] } }
        try approve(second)
        XCTAssertEqual(try waitDone(second).ok, true)
        let click = try XCTUnwrap(broker.messages("step").first?.step?.click)
        XCTAssertEqual(click.x, (440 + 400 - 77) / 1280, accuracy: 1e-9)
        XCTAssertEqual(click.y, (187 + 346 - 40) / 720, accuracy: 1e-9)
    }

    /// Finding 2 (c): the agent saw the prompt's window go and come back
    /// (a new `firstSeen`) before the approval was acted on: nothing is
    /// clicked, and the window is another prompt with an ask of its own.
    func testAWindowNumberBackAfterItWasMissingIsAnotherPrompt() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        var first = prompt
        first.firstSeen = 100
        agent.facts = AgentFacts(frontmost: terminal, windows: [first], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        var next = prompt
        next.firstSeen = 101
        agent.changeQuietly { $0.windows = [next] } // the driver's refresh is the first to tell
        try approve(req)
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertEqual(done.note, "the 1Password prompt changed; nothing was clicked")
        XCTAssertTrue(broker.messages("step").isEmpty)
        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 2))
        waitLog("onepassword \(second.id) is for prompt 81 (pid 7000)")
        XCTAssertEqual(logged("onepassword \(second.id) is for prompt 81 (pid 7000) 400×346 at 552,301, asked once more"), 0,
                       "a prompt of its own, not the first one asked once more")
    }

    // MARK: Review findings

    /// Finding 4: a password dialog's ask that went out before the agent
    /// showed its window is bound to the first one it shows. Another dialog
    /// in its place withdraws the ask, and that dialog gets its own.
    func testUnboundDialogAskIsBoundToTheFirstDialogShown() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        waitLog("securityagent \(req.id) is for the dialog of pid 6100 (the agent shows no window of it)")
        agent.facts = AgentFacts(windows: [dialog], display: display, keyMap: Self.typingMap)
        waitLog("securityagent \(req.id) is bound to dialog 900 (pid 6100)")
        XCTAssertEqual(daemon.queue.sync { daemon.pending[req.id]?.plan?.window?.number }, 900)
        var other = dialog
        other.number = 901
        agent.facts = AgentFacts(windows: [other], display: display, keyMap: Self.typingMap)
        XCTAssertNotNil(broker.waitMessage("cancel") { $0.id == req.id })
        waitLog("securityagent \(req.id) withdrawn: its dialog 900 (pid 6100) 420×260 at 542,320 isn't the only one up any more (901 (pid 6100)")
        let second = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent, number: 2))
        XCTAssertEqual(daemon.queue.sync { daemon.pending[second.id]?.plan?.window?.number }, 901)
    }

    /// Finding 4: an approval for an ask that was never bound to a dialog's
    /// window types nothing.
    func testUnboundDialogAskTypesNothing() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        try approve(req, secret: "ab")
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertEqual(done.note, "the agent never showed the password dialog's window; nothing was typed")
        XCTAssertTrue(broker.messages("step").isEmpty)
    }

    /// Finding 5: a broker that refuses without a code (from before codes)
    /// is asked again three times, not for as long as the prompt stays.
    func testCodelessRefusalsAreRetriedThreeTimes() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.rejectNext = Array(repeating: (reason: "too many requests", code: nil), count: 8)
        agent.facts = AgentFacts(windows: [prompt], display: display)
        waitLog("not asking again for what is on the screen (the JetKVM refused it 4 times without saying why)")
        skip(120)
        settle()
        XCTAssertEqual(onePasswordAsks().count, 4, "the first ask and three more")
        XCTAssertEqual(logged("without saying why"), 1)
    }

    /// Finding 7: the broker's refusal of an ask that was decided and is
    /// being acted on doesn't end it (nor raise it again meanwhile).
    func testRefusalAfterTheDecisionIsIgnored() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(frontmost: terminal, windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        let b = broker!
        var sent = false
        b.onStep = { step in
            guard step.click != nil, !sent else { return }
            sent = true
            DispatchQueue.global().async { b.send(LinkMessage(op: "rejected", id: req.id, reason: "too many requests", code: "busy")) }
        }
        try approve(req) // the prompt stays: two clicks, then it fails
        let done = try waitDone(req)
        XCTAssertEqual(done.note, "the 1Password prompt is still there")
        waitLog("onepassword \(req.id): the JetKVM's refusal (too many requests (busy)) came after the decision: ignored")
        XCTAssertEqual(logged("\(req.id) refused by the JetKVM"), 0)
        XCTAssertEqual(broker.messages("step").count, 2, "the drive went on")
    }

    /// Finding 10: the installer's flag stayed after an update failed, so
    /// sudo approvals are off: the log says so, once an hour.
    func testAFailedInstallIsLoggedOnceAnHour() throws {
        try Data().write(to: paths.maintenance)
        try Data("failed: install: /usr/local is writable by others\n".utf8).write(to: paths.maintainStatus)
        waitLog("sudo approvals are off: BlitzKVM: approvals are off since an update failed on ")
        settle()
        XCTAssertEqual(logged("sudo approvals are off"), 1)
        skip(3601)
        XCTAssertTrue(eventually { self.logged("sudo approvals are off") == 2 })
    }

    /// S9: a prompt that isn't wholly on the main display can't be clicked:
    /// it isn't asked for (the approval could only fail), the log says so,
    /// and once it is on the display it is asked for.
    func testPromptOffTheMainDisplayIsNotAskedFor() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        var off = prompt
        off.x = -1200 // on a display to the left
        agent.facts = AgentFacts(windows: [off], display: display)
        waitLog("onepassword: prompt 81 (pid 7000) 400×346 at -1200,301 isn't wholly on the main display (1504×948), where the JetKVM's pointer can click it: not asking")
        settle()
        XCTAssertTrue(broker.asked.isEmpty)
        agent.facts = AgentFacts(windows: [prompt], display: display)
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword))
    }

    /// S19 and a prompt of another size: a transparent window of the
    /// prompt's shape raises no ask; neither does a 1Password window at the
    /// prompt's layer that has no prompt's size. Each gets a line, once.
    func testWindowsThatAreNoPromptsAreLogged() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        var unseen = prompt
        unseen.alpha = 0
        var tall = prompt
        tall.number = 83
        tall.h = 560
        // A prompt of a 1Password process that isn't the app (a helper
        // with another identifier), and some app's menu of a prompt's size
        // (menus are at the same layer): the first is worth a line.
        processes.add(ProcInfo(pid: 7100, ppid: 7000, uid: getuid(), comm: "1Password Helper", start: 11),
                      identity: CodeIdentity(identifier: "com.1password.helper", team: OnePassword.team))
        var helpers = prompt
        helpers.number = 84
        helpers.pid = 7100
        helpers.owner = "1Password Helper"
        helpers.bundle = "com.1password.helper"
        let menu = WindowFact(number: 85, pid: 5001, owner: "Terminal", bundle: "com.apple.Terminal", layer: 101, x: 10, y: 10, w: 380, h: 340, alpha: 1)
        agent.facts = AgentFacts(windows: [unseen, tall, helpers, menu], display: display)
        waitLog("onepassword: 1Password's window 81 (pid 7000) 400×346 at 552,301, transparent isn't a prompt")
        waitLog("onepassword: 1Password's window 83 (pid 7000) 400×560 at 552,301 isn't a prompt (400 wide, 15 % either way, 294 to 520 high, visible): not asking")
        waitLog("onepassword: window 84 (pid 7100) 400×346 at 552,301 looks like 1Password's, but its owner is signed developer:2BUA8C4S2C as com.1password.helper, not as 1Password's app: ignored")
        settle()
        XCTAssertTrue(broker.asked.isEmpty)
        XCTAssertEqual(logged("isn't a prompt"), 2, "once per window, not with every poll")
        XCTAssertEqual(logged("window 85"), 0, "a menu is nobody's prompt")
        // It fades in: now it is one.
        agent.facts = AgentFacts(windows: [prompt], display: display)
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword))
    }

    // MARK: Speed

    /// A prompt is asked for when the agent reports it, not with the next
    /// poll (here 5 s away).
    func testPromptIsAskedForAtOnce() throws {
        try restartDaemon { $0.pollInterval = 5 }
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.agent != nil } })
        let shown = Date()
        agent.facts = AgentFacts(windows: [prompt], display: display)
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword, number: 1, timeout: 2), "no ask without a poll")
        XCTAssertLessThan(onePasswordAsks().first?.at.timeIntervalSince(shown) ?? 99, 0.5)
    }

    // MARK: The link

    /// The link drops and comes back: the open ask is raised again, the
    /// denied prompt is not.
    func testAsksAfterTheLinkCameBack() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let denied = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        try deny(denied)
        var second = prompt
        second.number = 82
        second.x = 40
        agent.facts = AgentFacts(windows: [prompt, second], display: display)
        let open = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 2))

        broker.dropConnection()
        waitLog("onepassword \(open.id) dropped with the link; asking again once it is back")
        let again = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword, number: 3))
        XCTAssertEqual(again.ask.evidence?.window, second.rect, "the open one, not the denied one")
        settle()
        XCTAssertEqual(onePasswordAsks().count, 3)
    }

    /// A decision for an ask that ended here is said, not swallowed.
    func testDecisionForAnEndedAskIsLogged() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        try deny(req)
        try approve(req)
        waitLog("decision for \(req.id) ignored: no such ask (it ended here)")
    }

    // MARK: S22: the agent's refreshes

    /// An agent that hangs leaves no waiter behind with every look.
    func testRefreshWaitersDontPileUp() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.facts != nil } })
        agent.answersRefreshes = false
        let io = DaemonScreenIO(daemon: daemon, id: "none", refresh: 0.02)
        for _ in 0..<5 {
            let ev = io.evidence(refresh: true)
            XCTAssertFalse(ev.fresh)
            XCTAssertNotNil(ev.facts, "the facts it had")
        }
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.refreshWaiters.isEmpty } },
                      "\(daemon.queue.sync { daemon.refreshWaiters.count }) waiters left")
        // It answers again: fresh, with the prompt's owner checked.
        agent.answersRefreshes = true
        let ev = io.evidence(refresh: true)
        XCTAssertTrue(ev.fresh)
        XCTAssertEqual(ev.onePassword, [7000])
    }

    // MARK: The agent's log

    /// Decision (f): what the agent logs goes into its own file next to
    /// the daemon's, written by the daemon, made safe, the user's process
    /// can't fill it, and nobody but an accepted agent writes to it.
    func testAgentLogFile() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.log("windows [1Password 81 (pid 7000) 400×346 at 552,301 layer 101]")
        agent.log("a line\nwith a break\u{1B}[31m")
        func file() -> String { (try? String(contentsOf: paths.agentLog, encoding: .utf8)) ?? "" }
        XCTAssertTrue(eventually { file().contains("with a break") })
        let lines = file().split(separator: "\n").map(String.init)
        guard lines.count == 2 else { return XCTFail("one line each: \(lines)") }
        XCTAssertTrue(lines[0].hasSuffix("[\(getpid())] windows [1Password 81 (pid 7000) 400×346 at 552,301 layer 101]"), lines[0])
        XCTAssertTrue(lines[1].hasSuffix("a line\\nwith a break\\x1b[31m"), lines[1])
        var st = stat()
        XCTAssertEqual(stat(paths.agentLog.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        // A flood: 60 lines in 10 s, the rest is counted.
        for i in 0..<200 { agent.log("flood \(i)") }
        agent.log("last")
        // Lines are taken in order: once these facts are in, so is the flood.
        agent.facts = AgentFacts(display: display)
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.facts?.display == display } })
        XCTAssertEqual(file().split(separator: "\n").count, 60)
        skip(11)
        agent.log("after")
        XCTAssertTrue(eventually { file().contains("after") })
        XCTAssertTrue(file().contains("(143 lines dropped: too many at once)"), String(file().suffix(200)))

        // Anyone else's "log" is no request the daemon knows.
        let stranger = PendingResult(socket: paths.socket, LocalMessage(op: "log", text: "not from the agent"), timeout: 5)
        _ = stranger.wait()
        XCTAssertFalse(file().contains("not from the agent"))
    }
}
