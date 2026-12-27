import ApprovalKit
import Darwin
import XCTest
@testable import RemoteCore

/// Screen asks through the daemon: an agent reports a 1Password prompt, the
/// daemon checks its owner, asks, and after the approval clicks through the
/// broker; secure input raises a password-dialog ask.
final class DaemonScreenTests: DaemonCase {
    func testOnePasswordPromptEndToEnd() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(frontmost: terminal, windows: [prompt], display: display, keyMap: ["a": [[4, 0]]])
        broker.onStep = { [agent] step in if step.click != nil { agent.facts.windows = [] } }

        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        XCTAssertEqual(req.ask.title, "1Password access requested")
        // An unlocked prompt takes a click: no password goes with it.
        XCTAssertEqual(req.ask.secret, SecretKind.none)
        XCTAssertEqual(req.ask.evidence?.window, prompt.rect)
        XCTAssertEqual(req.ask.evidence?.display, display)
        XCTAssertEqual(req.ask.evidence?.locked, false)
        // Which process asked is a guess: in the detail, said as one, and
        // not in the requester field.
        XCTAssertNil(req.ask.requester)
        XCTAssertTrue(req.ask.detail?.contains("\nProbably requested by: op item get Example, as it says itself (op ← zsh ← node") == true,
                      req.ask.detail ?? "")
        // One ask per appearance.
        settle()
        XCTAssertEqual(broker.messages("ask").count, 1)

        try approve(req)
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, true, done.note ?? "")
        let click = try XCTUnwrap(broker.messages("step").first?.step?.click)
        XCTAssertEqual(click.x, (552 + 400 - 77) / 1504, accuracy: 1e-9)
        XCTAssertEqual(click.y, (301 + 346 - 40) / 948, accuracy: 1e-9)
        XCTAssertTrue(eventually { agent.activated == [self.terminal] }, "the previous app comes back")
        // What it did and why is in the log.
        waitLog("onepassword \(req.id): click on the button (77,40 from the bottom right) at 323,306 in window 81 (pid 7000) 400×346 at 552,301 on 1504×948")
        waitLog("onepassword \(req.id) done: authorized")
    }

    func testPromptFromAnImpostorIsIgnored() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        var fake = prompt
        fake.pid = 5000 // claims 1Password's window, but its signature isn't
        agent.facts = AgentFacts(windows: [fake], display: display)
        waitLog("looks like 1Password's, but its owner is signed by nobody as nothing, not as 1Password's app: ignored")
        settle()
        XCTAssertTrue(broker.messages("ask").isEmpty)
    }

    func testPromptWithdrawnWhenItGoes() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(windows: [prompt], display: display)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        agent.facts = AgentFacts(windows: [], display: display)
        XCTAssertNotNil(broker.waitMessage("cancel") { $0.id == req.id })
        waitLog("onepassword \(req.id) withdrawn: it left the screen")
    }

    func testPasswordDialogRaisesAnAsk() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        XCTAssertEqual(req.ask.secret, SecretKind.mac)
        XCTAssertEqual(req.ask.evidence?.secureInput?.pid, 6100)
        XCTAssertEqual(req.ask.evidence?.secureInput?.bundle, "com.apple.SecurityAgent")
        XCTAssertEqual(req.ask.detail, "A macOS password dialog (com.apple.SecurityAgent) has the keyboard.",
                       "only what root verified")
        // Secure input held by anyone else raises nothing.
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 5002))
        settle()
        XCTAssertEqual(broker.messages("ask").count, 1)
    }

    /// An approver's signed request to unlock (its transport key).
    func unlockRequest(_ keys: World.ApproverKeys? = nil, signer: SoftwareSigner? = nil, target: String? = nil,
                       issued: Int64? = nil) throws -> Envelope {
        let k = keys ?? world.a
        let u = UnlockRequest(broker: world.brokerInfo.id, target: target ?? Wire.kid(world.target), approver: k.id,
                              issued: issued ?? Int64(Date().timeIntervalSince1970))
        return try Envelope.sign(u, type: "unlock", with: signer ?? k.transport)
    }

    func testUnlockOnlyWhenLocked() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        broker.send(LinkMessage(op: "unlock", unlock: try unlockRequest()))
        waitLog("unlock asked, but the screen isn't locked")
        setConsole(ConsoleState(uid: getuid(), locked: true, secureInputPID: 6100))
        broker.send(LinkMessage(op: "unlock", unlock: try unlockRequest(world.b)))
        waitLog("unlock asked, but another process (pid 6100) has the keyboard")
        XCTAssertTrue(broker.messages("ask").isEmpty)
        setConsole(ConsoleState(uid: getuid(), locked: true))
        broker.send(LinkMessage(op: "unlock", unlock: try unlockRequest()))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.unlock))
        try deny(req)
        broker.send(LinkMessage(op: "unlock", unlock: try unlockRequest()))
        waitLog("unlock asked again within 30 s")
        XCTAssertEqual(broker.messages("ask").count, 1, "the same approver again within 30 s")
        XCTAssertEqual(req.ask.title, "Unlock Mac mini")
        XCTAssertEqual(req.ask.evidence?.locked, true)
        XCTAssertEqual(req.ask.requestedBy, world.a.id)
        XCTAssertEqual(req.ask.detail, "Requested by Owner's iPhone")
    }

    /// The relay or the JetKVM can't make a locked Mac ask for its password.
    func testUnlockNeedsAnApproversSignature() throws {
        let agent = try typingAgent()
        defer { agent.close() }
        setConsole(ConsoleState(uid: getuid(), locked: true))
        let stranger = SoftwareSigner()
        let cases: [(String, Envelope?)] = [
            ("unsigned", nil),
            ("signed by the presence key", try unlockRequest(signer: world.a.presence)),
            ("signed by a stranger", try unlockRequest(signer: stranger)),
            ("for another target", try unlockRequest(target: "0123456789abcdef01234567")),
            ("stale", try unlockRequest(issued: Int64(Date().timeIntervalSince1970) - 120)),
        ]
        for (name, env) in cases {
            let before = logged("unlock")
            broker.send(LinkMessage(op: "unlock", unlock: env))
            XCTAssertTrue(eventually { self.logged("unlock") > before }, "\(name): the refusal is logged")
            XCTAssertTrue(broker.messages("ask").isEmpty, name)
        }
        let good = try unlockRequest()
        broker.send(LinkMessage(op: "unlock", unlock: good))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.unlock))
        try deny(req)
        daemon.queue.sync { daemon.lastUnlock = [:] } // past the cooldown: only the replay check is left
        // A replay of the same request raises nothing more.
        broker.send(LinkMessage(op: "unlock", unlock: good))
        waitLog("unlock request replayed")
        XCTAssertEqual(broker.messages("ask").count, 1)
        // A fresh request from the other approver does.
        broker.send(LinkMessage(op: "unlock", unlock: try unlockRequest(world.b)))
        let second = broker.waitRequest(kind: Kind.unlock, excluding: [req.id])
        XCTAssertEqual(second?.ask.requestedBy, world.b.id)
    }

    // MARK: Agent trust

    /// Without a Developer ID to check the agent against (and without
    /// --insecure-agent), no agent counts: screen asks are unavailable.
    func testUnsignedAgentIsRefused() throws {
        try restartDaemon { $0.insecureAgent = false; $0.agentRequirement = nil }
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        XCTAssertTrue(eventually { agent.closed }, "the daemon hangs up")
        agent.facts = AgentFacts(windows: [prompt], display: display)
        settle()
        XCTAssertTrue(broker.messages("ask").isEmpty)
        XCTAssertNil(daemon.queue.sync { daemon.agent })
    }

    func testAgentWithAnotherSignatureIsRefused() throws {
        try restartDaemon { $0.insecureAgent = false; $0.agentRequirement = CodeSigning.agentRequirement(team: "ABCDE12345") }
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        XCTAssertTrue(eventually { agent.closed }, "this test runner isn't signed by that team")
        XCTAssertNil(daemon.queue.sync { daemon.agent })
    }

    /// A key map with a stroke that types no character (Return, ⌘) is
    /// dropped whole: the broker would refuse it, and it could send the rest
    /// of a password elsewhere.
    func testInvalidKeyMapIsDropped() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        agent.facts = AgentFacts(display: display, keyMap: ["a": [[4, 0]], "b": [[5, 0x02]]])
        XCTAssertTrue(eventually { daemon.queue.sync { daemon.facts?.keyMap?.count == 2 } })
        for bad: [String: [Stroke]] in [["a": [[4, 0]], "\n": [[0x28, 0]]], // Return
                                        ["a": [[0x2B, 0]]], // Tab
                                        ["a": [[4, 0x08]]], // Command
                                        ["a": [[4, 0], [4, 0], [4, 0]]], // three strokes
                                        ["a": []],
                                        ["ab": [[4, 0]]]] {
            agent.facts = AgentFacts(display: display, keyMap: bad)
            XCTAssertTrue(eventually { daemon.queue.sync { daemon.facts?.keyMap == nil && daemon.facts?.display == display } }, "\(bad)")
            agent.facts = AgentFacts(display: display, keyMap: ["a": [[4, 0]]])
            XCTAssertTrue(eventually { daemon.queue.sync { daemon.facts?.keyMap != nil } })
        }
    }

    // MARK: Typing

    /// Approves the password dialog's ask with a password, while the agent
    /// has a key map; returns the request.
    func approvePasswordDialog(agent: TestAgent) throws -> VerifiedRequest {
        let dialog = WindowFact(number: 900, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 542, y: 320, w: 420, h: 260, alpha: 1)
        agent.facts = AgentFacts(windows: [dialog], display: display, keyMap: Self.typingMap)
        setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100))
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.securityAgent))
        try approve(req, secret: "ab")
        return req
    }

    /// The password field loses the keyboard while the broker types: the
    /// daemon sees it on its own console read, aborts at once, and erases
    /// nothing into the app that has the keyboard now.
    func testAbortWhenTheKeyboardMovesWhileTyping() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.holdSecret = true
        broker.onStep = { [unowned self] step in
            if step.secret != nil { setConsole(ConsoleState(uid: getuid(), secureInputPID: 5002)) }
        }
        let req = try approvePasswordDialog(agent: agent)
        XCTAssertNotNil(broker.waitMessage("abort") { $0.id == req.id })
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertTrue(done.note?.contains("some characters were typed and not erased") == true, done.note ?? "")
        XCTAssertFalse(broker.messages("step").contains { $0.step?.erase != nil })
    }

    /// The field is back by the time the broker stopped: the characters it
    /// typed (its count, not the secret's padded length) are erased.
    func testAbortThenEraseWhatTheBrokerTyped() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        broker.holdSecret = true
        broker.abortTyped = 1
        broker.onStep = { [unowned self] step in
            if step.secret != nil { setConsole(ConsoleState(uid: getuid(), locked: true, secureInputPID: 6100)) }
        }
        broker.onAbort = { [unowned self] in setConsole(ConsoleState(uid: getuid(), secureInputPID: 6100)) }
        let req = try approvePasswordDialog(agent: agent)
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, false)
        XCTAssertEqual(broker.messages("step").compactMap { $0.step?.erase }, [1])
    }

    /// A prompt whose field took the keyboard as it came up is a locked one,
    /// whatever its height: its ask takes the password, 1Password comes to
    /// the front, and the password goes in after the two clicks.
    func testLockedPromptIsToldByItsFieldTakingTheKeyboard() throws {
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        let onePassword = AppRef(pid: 7000, bundle: OnePassword.bundle, name: "1Password")
        agent.facts = AgentFacts(frontmost: terminal, windows: [], display: display, keyMap: Self.typingMap)
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.facts != nil } })
        var locked = prompt
        locked.h = 367
        setConsole(ConsoleState(uid: getuid(), secureInputPID: terminal.pid)) // the front app is named, not 1Password
        agent.facts.windows = [locked]
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        XCTAssertEqual(req.ask.secret, SecretKind.onePassword)
        var clicks = 0
        broker.onStep = { [unowned self, agent] step in
            if step.click != nil {
                clicks += 1
                setConsole(ConsoleState(uid: getuid(), secureInputPID: clicks == 2 ? 7000 : nil))
            }
            if step.keys?.first == [0x28, 0] {
                agent.facts.windows = []
                setConsole(ConsoleState(uid: getuid()))
            }
        }
        try approve(req, secret: "ab")
        XCTAssertTrue(eventually { agent.activated.first == onePassword }, "1Password comes to the front")
        XCTAssertTrue(broker.messages("step").isEmpty, "nothing is clicked before it is there")
        agent.facts.frontmost = onePassword
        let done = try waitDone(req)
        XCTAssertEqual(done.ok, true, done.note ?? "")
        XCTAssertEqual(done.note, "unlocked 1Password and authorized")
        waitLog("bringing 1Password to the front for its password")
    }

    /// An app that has had secure input all along (Terminal's Secure
    /// Keyboard Entry) doesn't make an unlocked prompt a locked one.
    func testUnlockedPromptWhileAnAppHasSecureInput() throws {
        setConsole(ConsoleState(uid: getuid(), secureInputPID: terminal.pid))
        settle()
        Thread.sleep(forTimeInterval: daemon.queue.sync { 2 * daemon.config.pollInterval + 1.1 })
        let agent = try TestAgent(socket: paths.socket)
        defer { agent.close() }
        var ssh = prompt
        ssh.h = 390
        agent.facts = AgentFacts(frontmost: terminal, windows: [ssh], display: display, keyMap: Self.typingMap)
        let req = try XCTUnwrap(broker.waitRequest(kind: Kind.onePassword))
        XCTAssertEqual(req.ask.secret, SecretKind.none)
    }
}
