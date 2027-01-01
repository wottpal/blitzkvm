import ApprovalKit
import Carbon
import XCTest
@testable import RemoteCore

/// The screen driver across displays, prompt places, agents and brokers, on
/// the simulated clock (SimScreen.swift): where each click lands in the
/// prompt's window, which key strokes go out, the note an approver gets,
/// the log line that says why, and how long the flow took.
final class ScreenMatrixTests: XCTestCase {
    /// Every size Match Window makes, smallest to largest (README, "Sizes
    /// and rates"), and the test rig's.
    static let displays: [ApprovalKit.Size] = [(640, 400), (1280, 720), (1504, 948), (1664, 700), (1920, 1080), (2448, 1024),
                                               (3008, 1268), (3840, 2160)].map { .init(w: $0.0, h: $0.1) }

    /// Where a window of this size sits: the centre (where 1Password puts
    /// its prompt), flush with each edge, and in each corner.
    static func places(_ d: ApprovalKit.Size, w: Double, h: Double) -> [(name: String, x: Double, y: Double)] {
        let cx = ((d.w - w) / 2).rounded(), cy = ((d.h - h) / 2).rounded(), r = d.w - w, b = d.h - h
        return [("centre", cx, cy), ("left edge", 0, cy), ("right edge", r, cy), ("top edge", cx, 0), ("bottom edge", cx, b),
                ("top left", 0, 0), ("top right", r, 0), ("bottom left", 0, b), ("bottom right", r, b)]
    }

    /// The time a flow may take on the clock, from the approval to its
    /// `done`, with an agent that needs 0.4 s for every answer (10 ms is
    /// usual). Each is what the flow must wait for, and under a second
    /// more for the looks in between.
    enum Budget {
        /// Two looks, the click (0.25 s), the prompt goes (0.15 s).
        static let authorize = 2.0
        /// ... after 2 s on the first place, and 2 s more on the second.
        static let authorizeSecondPlace = 5.0
        /// Two clicks, 2 s each, and it gives up.
        static let promptStays = 7.0
        /// 1Password to the front, a click on the title, one on the field, the
        /// password (50 ms a stroke), Return, 5 s for 1Password to take it,
        /// 2 s for the prompt to go, then the two places of the button.
        static let lockedPrompt = 8.5
        static let lockedPromptWrongPassword = 12.0
        static let lockedPromptThenButton = 15.0
        /// The password, Return, and the dialog lets go (0.25 s).
        static let dialog = 4.0
        /// ... or keeps the keyboard for the 5 s it gets.
        static let dialogWrongPassword = 9.0
        /// A Shift tap, 3 s for the field at most, the password, Return,
        /// 10 s for the unlock at most.
        static let unlock = 6.0
        static let unlockWrongPassword = 15.0
        /// Nothing happens for want of the agent: 2 s of asking it.
        static let noAgent = 3.5
        /// A step the JetKVM never confirms: its 25 s, and the looks.
        static let silentBroker = 28.0
    }

    // MARK: Running

    /// The ask's plan, from the prompt as the agent reports it (with when it
    /// first saw the window).
    func plan(_ p: PromptModel, in sim: Sim, secret: Bool = false) -> ScreenPlan {
        ScreenPlan(kind: Kind.onePassword, window: sim.seen(p.number), display: sim.display, hasSecret: secret,
                   previousApp: Sim.terminal, consoleUID: 501)
    }

    func dialogPlan(_ d: DialogModel, in sim: Sim, bound: Bool = true, secret: Bool = true) -> ScreenPlan {
        ScreenPlan(kind: Kind.securityAgent, window: bound ? sim.windows.first { $0.number == d.number } : nil, holderPID: d.pid,
                   hasSecret: secret, consoleUID: 501)
    }

    /// Drives a plan as the daemon does at the approval.
    func drive(_ sim: Sim, _ plan: ScreenPlan, tuning: ScreenDriver.Tuning = .init()) -> (report: ScreenDriver.Report, took: TimeInterval) {
        var plan = plan
        plan.approved = sim.t
        sim.approvedAt = sim.t
        let start = sim.t
        let report = ScreenDriver(io: sim, plan: plan, tuning: tuning).run()
        return (report, sim.t - start)
    }

    func assertFailed(_ run: (report: ScreenDriver.Report, took: TimeInterval), _ note: String, in sim: Sim, within budget: TimeInterval,
                      _ context: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(run.report.ok, context, file: file, line: line)
        XCTAssertEqual(run.report.note, note, context, file: file, line: line)
        // The reason is in the log, with what the screen looked like.
        XCTAssertTrue(sim.logs.last?.contains("failed") == true && sim.logs.last?.contains(note) == true,
                      "\(context): no log line with the reason: \(sim.logs)", file: file, line: line)
        XCTAssertLessThanOrEqual(run.took, budget, "\(context): took too long", file: file, line: line)
    }

    func assertDone(_ run: (report: ScreenDriver.Report, took: TimeInterval), _ note: String, in sim: Sim, within budget: TimeInterval,
                    _ context: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(run.report.ok, "\(context): \(run.report.note)\n\(sim.logs.joined(separator: "\n"))", file: file, line: line)
        XCTAssertEqual(run.report.note, note, context, file: file, line: line)
        XCTAssertTrue(sim.logs.last?.contains("done") == true, context, file: file, line: line)
        XCTAssertLessThanOrEqual(run.took, budget, "\(context): took too long", file: file, line: line)
    }

    /// The pointer has 32768 places across the display: a click is off by
    /// less than one of them.
    func assertClick(_ c: Sim.Click?, window: Int, at x: Double, _ y: Double, on d: ApprovalKit.Size, _ context: String = "",
                     file: StaticString = #filePath, line: UInt = #line) {
        guard let c else { return XCTFail("\(context): no such click", file: file, line: line) }
        XCTAssertEqual(c.window, window, "\(context): the click's window", file: file, line: line)
        XCTAssertEqual(c.wx, x, accuracy: d.w / 32767 + 1e-6, "\(context): x in the window", file: file, line: line)
        XCTAssertEqual(c.wy, y, accuracy: d.h / 32767 + 1e-6, "\(context): y in the window", file: file, line: line)
    }

    func strokes(_ secret: String, _ map: [String: [Stroke]] = Sim.usMap) -> [Stroke] {
        secret.unicodeScalars.flatMap { map[String($0)]! }
    }

    static let returnKey: Stroke = [0x28, 0]

    // MARK: 1Password, unlocked

    /// Every display that holds it, every place, the CLI's and the SSH
    /// agent's prompt with one, two and three lines, a quick and a slow
    /// agent: the first click is on the Authorize button, 77 pt from the
    /// window's right and 40 pt from its bottom. Never a key, never the SSH
    /// agent's "for all applications".
    func testAuthorizeOnEveryDisplayAndPlace() {
        var runs = 0
        for d in Self.displays {
            for source in [PromptModel.Source.cli, .ssh] {
                for lines in [PromptModel.Lines.one, .two, .three] {
                    let h = PromptModel.height(locked: false, lines: lines, source: source)
                    guard h <= d.h else { continue }
                    for place in Self.places(d, w: 400, h: h) {
                        for latency in [0.01, 0.4] {
                            let context = "\(Int(d.w))×\(Int(d.h)) \(place.name), \(source), \(lines), agent \(latency) s"
                            let sim = Sim()
                            sim.display = d
                            sim.agent.latency = latency
                            let p = PromptModel(sim, x: place.x, y: place.y, lines: lines, source: source)
                            let run = drive(sim, plan(p, in: sim))
                            assertDone(run, "authorized", in: sim, within: Budget.authorize, context)
                            XCTAssertTrue(p.authorized && !p.forAllApplications, context)
                            XCTAssertEqual(p.hits, [.authorize], context)
                            assertClick(sim.clicks[at: 0], window: 81, at: 400 - 77, h - 40, on: d, context)
                            XCTAssertTrue(sim.keys.isEmpty, "\(context): no key for the authorize prompt, least of all Return")
                            XCTAssertEqual(sim.activated, [Sim.terminal], context)
                            XCTAssertEqual(sim.violations(prompts: [81]), [], context)
                            runs += 1
                        }
                    }
                }
            }
        }
        XCTAssertEqual(runs, (8 * 6 - 1) * 9 * 2, "all but the SSH agent's three lines on 640×400")
    }

    /// S7: the first click only brings 1Password to the front. With the
    /// button 61 pt up (a 1Password from before) the second click
    /// authorizes; otherwise it lands on the panel, and there is no third
    /// (finding 2): the approval fails, and the prompt is asked for once more.
    func testAuthorizeWhenTheFirstClickOnlyActivates() {
        for up in [38.5, 61] {
            let sim = Sim()
            sim.agent.latency = 0.4
            let p = PromptModel(sim, centeredOn: sim.display)
            p.firstClickOnlyActivates = true
            p.buttonUp = up
            let run = drive(sim, plan(p, in: sim))
            if up < 61 {
                assertFailed(run, "the 1Password prompt is still there", in: sim, within: Budget.promptStays)
                XCTAssertTrue(run.report.again)
                XCTAssertEqual(p.hits, [.activation, .body])
            } else {
                assertDone(run, "authorized", in: sim, within: Budget.authorizeSecondPlace)
                XCTAssertEqual(p.hits, [.activation, .authorize])
            }
            XCTAssertTrue(sim.keys.isEmpty)
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
    }

    /// S8, finding 2 (a): an approval is for the prompt in the place the
    /// approver saw it. Moved by up to 2 pt (rounding), the click goes where
    /// the button is now; moved further, resized, or recentred on a display
    /// that changed its size since the ask, nothing is clicked (and the
    /// prompt is asked for once more, where it is now).
    func testPromptThatMovedSinceTheAskIsNotClicked() {
        let changes: [(String, Bool, (Sim) -> Void)] = [
            ("moved by 1 pt", true, { $0.windows[0].x += 1; $0.windows[0].y -= 1 }),
            ("moved by 2 pt", true, { $0.windows[0].x -= 2; $0.windows[0].y += 2 }),
            ("moved by 3 pt", false, { $0.windows[0].x += 3 }),
            ("moved by 40 pt", false, { $0.windows[0].x += 40; $0.windows[0].y += 40 }),
            ("resized", false, { $0.windows[0].w = 420; $0.windows[0].h = 370 }),
            ("moved and resized", false, { $0.windows[0].x = 12; $0.windows[0].y = 500; $0.windows[0].w = 380; $0.windows[0].h = 330 }),
            ("the display shrank", false, { $0.display = .init(w: 1280, h: 720); $0.windows[0].x = 440; $0.windows[0].y = 187 }),
            ("the display grew", false, { $0.display = .init(w: 3008, h: 1268); $0.windows[0].x = 1304; $0.windows[0].y = 461 }),
        ]
        for (name, follows, change) in changes {
            for lines in [PromptModel.Lines.one, .two] {
                let sim = Sim()
                let p = PromptModel(sim, centeredOn: sim.display, lines: lines)
                let asked = plan(p, in: sim)
                change(sim)
                let now = sim.windows[0]
                let run = drive(sim, asked)
                guard follows else {
                    assertFailed(run, "the 1Password prompt changed; nothing was clicked", in: sim, within: 1, name)
                    XCTAssertTrue(run.report.again, name)
                    XCTAssertTrue(sim.steps.isEmpty, name)
                    continue
                }
                assertDone(run, "authorized", in: sim, within: Budget.authorizeSecondPlace, name)
                XCTAssertEqual(p.hits.last, .authorize, name)
                let last = sim.clicks.last
                assertClick(last, window: 81, at: now.w - 77, now.h - 40, on: sim.display, name)
                XCTAssertEqual(last?.x ?? -1, now.x + now.w - 77, accuracy: 0.2, "\(name): on the screen")
                XCTAssertEqual(last?.y ?? -1, now.y + now.h - 40, accuracy: 0.2, "\(name): on the screen")
                XCTAssertEqual(sim.violations(prompts: [81]), [], name)
            }
        }
    }

    /// S9: a prompt that isn't wholly on the main display (partly off it,
    /// or on a second display left of, right of, above or below it) is
    /// never clicked: the JetKVM's pointer spans the main display only.
    func testPromptOffTheMainDisplayIsNeverClicked() {
        let d = ApprovalKit.Size(w: 1504, h: 948)
        let places: [(String, Double, Double)] = [
            ("partly off the left", -10, 301), ("partly off the right", 1110, 301), ("partly off the top", 552, -1),
            ("partly off the bottom", 552, 624), ("on a display to the left", -1200, 300), ("on a display to the right", 1504 + 300, 200),
            ("on a display above", 552, -700), ("on a display below", 552, 948 + 100),
        ]
        for (name, x, y) in places {
            let sim = Sim()
            sim.display = d
            let p = PromptModel(sim, x: x, y: y)
            let run = drive(sim, plan(p, in: sim))
            assertFailed(run, "the 1Password prompt isn't on the main display", in: sim, within: 1, name)
            XCTAssertTrue(sim.steps.isEmpty, "\(name): nothing goes to the JetKVM")
            XCTAssertTrue(sim.activated.isEmpty, name)
        }
        // The locked prompt is 402 pt high with two lines: the smallest
        // display can't hold it.
        let sim = Sim()
        sim.display = .init(w: 640, h: 400)
        let p = PromptModel(sim, centeredOn: sim.display, lines: .two, locked: true)
        sim.secret = p.password
        let run = drive(sim, plan(p, in: sim, secret: true))
        assertFailed(run, "the 1Password prompt isn't on the main display", in: sim, within: 1)
        XCTAssertTrue(sim.steps.isEmpty)
    }

    /// The prompt never goes: the two places, 2 s each, and no more (finding
    /// 2 (b)). S10: a slow agent doesn't stretch the waits.
    func testPromptThatStaysIsLeftAfterTwoClicks() {
        for latency in [0.01, 0.4] {
            let sim = Sim()
            sim.agent.latency = latency
            let p = PromptModel(sim, centeredOn: sim.display)
            p.closeDelay = 3600
            let run = drive(sim, plan(p, in: sim))
            assertFailed(run, "the 1Password prompt is still there", in: sim, within: Budget.promptStays, "agent \(latency) s")
            XCTAssertEqual(p.hits, [.authorize, .body])
            XCTAssertTrue(run.report.again, "asking again may work")
            XCTAssertTrue(sim.keys.isEmpty)
            XCTAssertEqual(sim.activated, [Sim.terminal])
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
    }

    /// The prompt as it is when the approval comes: gone, another process's,
    /// not 1Password's by signature any more, another shape, transparent,
    /// behind the lock screen, on another user's console. Nothing is clicked.
    func testPromptThatChangedIsNeverClicked() {
        let cases: [(String, String, (Sim) -> Void)] = [
            ("gone", "the 1Password prompt went away", { $0.windows = [] }),
            ("another owner", "the 1Password prompt changed; nothing was clicked", { $0.windows[0].pid = 4000 }),
            ("another signature", "the 1Password prompt changed; nothing was clicked", { $0.identities[7000] = .other }),
            ("another shape", "the 1Password prompt changed; nothing was clicked", { $0.windows[0].w = 680; $0.windows[0].h = 420 }),
            ("transparent", "the 1Password prompt changed; nothing was clicked", { $0.windows[0].alpha = 0 }),
            ("locked", "the screen locked", { $0.console.locked = true }),
            ("another user", "another user has the console; nothing was clicked", { $0.console.uid = 502 }),
        ]
        for (name, note, change) in cases {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            let asked = plan(p, in: sim)
            change(sim)
            let run = drive(sim, asked)
            assertFailed(run, note, in: sim, within: 1, name)
            XCTAssertTrue(sim.steps.isEmpty, name)
            XCTAssertTrue(sim.activated.isEmpty, "\(name): nothing was clicked, nothing to give back")
        }
    }

    // MARK: 1Password, locked

    /// Every display that holds it, every place, both sources, a prompt
    /// that leaves the app in front where it is and one that brings 1Password
    /// there: a click on the title (200, 44) takes the keyboard from the
    /// password field, one on the field (320, 104 from the bottom) brings it
    /// back, and the password goes in stroke by stroke with 1Password in
    /// front, Return, and 1Password authorizes.
    func testLockedPromptOnEveryDisplayAndPlace() {
        for d in Self.displays {
            for source in [PromptModel.Source.cli, .ssh] {
                for lines in [PromptModel.Lines.one, .two] {
                    let h = PromptModel.height(locked: true, lines: lines, source: source)
                    guard h <= d.h else { continue }
                    for place in Self.places(d, w: 400, h: h) {
                        for activates in [false, true] {
                            let context = "\(Int(d.w))×\(Int(d.h)) \(place.name), \(source), \(lines), brings 1Password to the front \(activates)"
                            let sim = Sim()
                            sim.display = d
                            sim.agent.latency = 0.4
                            let p = PromptModel(sim, x: place.x, y: place.y, lines: lines, locked: true, source: source)
                            p.activates = activates
                            sim.secret = p.password
                            let run = drive(sim, plan(p, in: sim, secret: true))
                            assertDone(run, "unlocked 1Password and authorized", in: sim, within: Budget.lockedPrompt, context)
                            XCTAssertEqual(p.hits, [.title, .field], context)
                            assertClick(sim.clicks[at: 0], window: 81, at: 200, 44, on: d, context)
                            assertClick(sim.clicks[at: 1], window: 81, at: 320, h - 104, on: d, context)
                            XCTAssertEqual(sim.strokes, strokes(p.password) + [Self.returnKey], context)
                            XCTAssertTrue(p.unlocked && p.authorized && !p.forAllApplications, context)
                            XCTAssertEqual(sim.activated, [Sim.onePasswordApp, Sim.terminal], context)
                            XCTAssertEqual(sim.violations(prompts: [81]), [], context)
                        }
                    }
                }
            }
        }
    }

    /// S6: once 1Password took its password, the prompt stays as the
    /// unlocked one, 56 pt lower in the same window. The button is clicked
    /// where it is in that shape.
    func testLockedPromptThatBecomesTheUnlockedOne() {
        for lines in [PromptModel.Lines.one, .two] {
            let sim = Sim()
            sim.agent.latency = 0.4
            let p = PromptModel(sim, centeredOn: sim.display, lines: lines, locked: true)
            p.afterUnlock = .reshapes
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            assertDone(run, "unlocked 1Password and authorized", in: sim, within: Budget.lockedPromptThenButton, "\(lines)")
            XCTAssertEqual(p.hits, [.title, .field, .authorize])
            assertClick(sim.clicks.last, window: 81, at: 400 - 77, PromptModel.height(locked: false, lines: lines) - 40, on: sim.display)
            XCTAssertEqual(sim.strokes, strokes(p.password) + [Self.returnKey], "one Return, into 1Password's password field")
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
    }

    /// Once 1Password let go of the keyboard, its prompt goes a moment
    /// later by itself. Whenever that is, no click lands on what lies
    /// beneath it.
    func testNoClickBeneathAPromptThatGoesAfterUnlocking() {
        for ms in stride(from: 0, through: 600, by: 10) {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            p.afterUnlock = .lingers(Double(ms) / 1000)
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            assertDone(run, "unlocked 1Password and authorized", in: sim, within: Budget.lockedPrompt, "\(ms) ms")
            XCTAssertEqual(sim.violations(prompts: [81]), [], "the prompt went \(ms) ms after the unlock")
            XCTAssertEqual(p.hits, [.title, .field], "\(ms) ms: the title and the field, and nothing after")
        }
    }

    func testLockedPromptWithAWrongPassword() {
        let sim = Sim()
        sim.agent.latency = 0.4
        let p = PromptModel(sim, centeredOn: sim.display, locked: true)
        sim.secret = "not the password"
        let run = drive(sim, plan(p, in: sim, secret: true))
        assertFailed(run, "1Password didn't take the password", in: sim, within: Budget.lockedPromptWrongPassword)
        XCTAssertFalse(run.report.again, "the answer was wrong, not the screen")
        XCTAssertEqual(sim.strokes, strokes("not the password") + [Self.returnKey])
        XCTAssertEqual(p.hits, [.title, .field], "no click after the password")
        XCTAssertEqual(sim.violations(prompts: [81]), [])
    }

    /// No password came with the approval, and the prompt is a locked one:
    /// nothing is typed.
    func testLockedPromptWithoutAPassword() {
        let sim = Sim()
        let p = PromptModel(sim, centeredOn: sim.display, locked: true)
        let run = drive(sim, plan(p, in: sim, secret: false))
        assertFailed(run, "1Password is locked; unlock it, or start again what asked for it", in: sim, within: Budget.promptStays)
        XCTAssertTrue(sim.keys.isEmpty)
    }

    /// S14: the prompt's field never takes the keyboard, or another app
    /// keeps it (Terminal's Secure Keyboard Entry, stuck): nothing is typed.
    func testLockedPromptNeverTypesWithoutTheKeyboard() {
        for holder: Int32? in [nil, 4000] {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            p.fieldFocuses = false
            sim.focusPromptField(nil)
            sim.console.secureInputPID = holder
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            assertFailed(run, holder == nil ? "1Password's password field didn't take the keyboard; nothing was typed"
                : "another app kept the keyboard; nothing was typed", in: sim, within: 6)
            XCTAssertTrue(run.report.again && sim.keys.isEmpty)
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
    }

    // MARK: The agent

    /// No agent, an agent that never answers, and one that goes away after
    /// the click: nothing is clicked on its old word, and "authorized" is
    /// never said on no word at all.
    func testOnePasswordNeedsTheAgentsWordForEveryClick() {
        let absent = Sim()
        var p = PromptModel(absent, centeredOn: absent.display)
        let asked = plan(p, in: absent)
        absent.agent.connected = false
        var run = drive(absent, asked)
        assertFailed(run, "the agent didn't answer in time; nothing was clicked", in: absent, within: Budget.noAgent, "absent")
        XCTAssertTrue(absent.steps.isEmpty)

        let hung = Sim()
        p = PromptModel(hung, centeredOn: hung.display)
        hung.agentPushes()
        hung.agent.stalls = { _ in true }
        run = drive(hung, plan(p, in: hung))
        assertFailed(run, "the agent didn't answer in time; nothing was clicked", in: hung, within: Budget.noAgent, "hung")
        XCTAssertTrue(hung.steps.isEmpty)

        // It goes away right after the click, while the prompt stays (a
        // click on the panel): that isn't "authorized".
        let leaves = Sim()
        p = PromptModel(leaves, centeredOn: leaves.display)
        p.buttonUp = 61
        leaves.clickHandlers.append { _ in leaves.agent.connected = false }
        run = drive(leaves, plan(p, in: leaves))
        XCTAssertFalse(run.report.ok, "the prompt is still up: \(run.report.note)")
        XCTAssertFalse(p.authorized)
        XCTAssertEqual(leaves.clicks.count, 1, "no second click without the agent")
        XCTAssertEqual(run.report.note, "the agent didn't answer in time; nothing was clicked")
    }

    /// S11: the agent misses one refresh (its loop was busy for more than
    /// half a second), or reconnects while the approval is acted on. It is
    /// asked again, and the flow goes on.
    func testAnAgentThatStallsOnceOrReconnectsIsAskedAgain() {
        for stalled in 1...4 {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            p.buttonUp = 61
            sim.agentPushes()
            sim.agent.stalls = { $0 == stalled }
            let run = drive(sim, plan(p, in: sim))
            assertDone(run, "authorized", in: sim, within: Budget.authorizeSecondPlace + 1, "refresh \(stalled) stalled")
            XCTAssertEqual(p.hits, [.body, .authorize])
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
        // Gone when the approval comes, back 1.2 s later.
        let sim = Sim()
        let p = PromptModel(sim, centeredOn: sim.display)
        let asked = plan(p, in: sim)
        sim.agent.connected = false
        sim.after(1.2) { sim.agent.connected = true }
        let run = drive(sim, asked)
        assertDone(run, "authorized", in: sim, within: Budget.authorize + 1.5, "reconnects")
        XCTAssertTrue(sim.logs.contains { $0.contains("the agent answered after") }, "\(sim.logs)")

        // Gone with the first click (on the panel below a higher button),
        // back a second later: the second click waits for its word.
        let mid = Sim()
        let p2 = PromptModel(mid, centeredOn: mid.display)
        p2.buttonUp = 61
        var left = false
        mid.clickHandlers.append { _ in
            guard !left else { return }
            left = true
            mid.agent.connected = false
            mid.after(1) { mid.agent.connected = true }
        }
        let run2 = drive(mid, plan(p2, in: mid))
        assertDone(run2, "authorized", in: mid, within: Budget.authorizeSecondPlace, "reconnects between the clicks")
        XCTAssertEqual(p2.hits, [.body, .authorize])
        XCTAssertEqual(mid.violations(prompts: [81]), [])
    }

    // MARK: The password dialog

    /// One dialog: the Mac password in the input source's strokes, then
    /// Return, and the dialog lets go of the keyboard. With the U.S. map
    /// written by hand, and the maps the agent makes for U.S., German and
    /// German on an ISO keyboard.
    func testPasswordDialogTypesWithTheInputSourcesStrokes() throws {
        let shift = KeyLayout.shift, option = KeyLayout.option
        let ansi = try XCTUnwrap(KeyLayout.keyboardType(kKeyboardANSI)), iso = try XCTUnwrap(KeyLayout.keyboardType(kKeyboardISO))
        func layout(_ id: String, _ type: UInt32) throws -> [String: [Stroke]] {
            KeyLayout.map(layout: try XCTUnwrap(KeyLayout.layoutData(id: id), "\(id) isn't installed"), keyboardType: type)
        }
        let secret = "Zy@^<a1 \u{00FC}" // ü
        // By the HID usage tables: QWERTZ has Z where QWERTY has Y, @ is
        // Option-L, ^ a dead key (then Space) left of 1, < right of the left
        // Shift, ü right of P. On ISO the two keys left of 1 and right of
        // Shift trade places.
        let german: [Stroke] = [[0x1C, shift], [0x1D, 0], [0x0F, option], [0x64, 0], [0x2C, 0], [0x35, 0], [0x04, 0], [0x1E, 0],
                                [0x2C, 0], [0x2F, 0]]
        let germanISO: [Stroke] = [[0x1C, shift], [0x1D, 0], [0x0F, option], [0x35, 0], [0x2C, 0], [0x64, 0], [0x04, 0], [0x1E, 0],
                                   [0x2C, 0], [0x2F, 0]]
        let ascii = "Zy@^<a1 ]"
        let us: [Stroke] = [[0x1D, shift], [0x1C, 0], [0x1F, shift], [0x23, shift], [0x36, shift], [0x04, 0], [0x1E, 0], [0x2C, 0],
                            [0x30, 0]]
        let cases: [(String, [String: [Stroke]], String, [Stroke])] = [
            ("U.S. by hand", Sim.usMap, ascii, us),
            ("U.S.", try layout("com.apple.keylayout.US", ansi), ascii, us),
            ("German", try layout("com.apple.keylayout.German", ansi), secret, german),
            ("German, ISO keyboard", try layout("com.apple.keylayout.German", iso), secret, germanISO),
        ]
        for (name, map, password, expected) in cases {
            for latency in [0.01, 0.4] {
                let sim = Sim()
                sim.agent.latency = latency
                sim.keyMap = map
                let d = DialogModel(sim)
                d.password = password
                sim.secret = password
                let run = drive(sim, dialogPlan(d, in: sim))
                assertDone(run, "the dialog took the password", in: sim, within: Budget.dialog, name)
                XCTAssertEqual(sim.strokes, expected + [Self.returnKey], name)
                XCTAssertTrue(d.accepted, name)
                XCTAssertTrue(sim.clicks.isEmpty, "\(name): a dialog is never clicked")
                XCTAssertEqual(sim.violations(prompts: []), [], name)
            }
        }
    }

    /// S3: the process shows its next dialog the moment the first took the
    /// password, and never lets go of the keyboard between them. The first
    /// approval is done, and nothing more goes into the second dialog.
    func testASecondDialogRightAfterTheFirst() {
        let sim = Sim()
        let first = DialogModel(sim)
        sim.secret = first.password
        var second: DialogModel?
        first.next = { second = DialogModel(sim, number: 901) }
        let run = drive(sim, dialogPlan(first, in: sim))
        assertDone(run, "the dialog took the password", in: sim, within: Budget.dialog)
        XCTAssertTrue(first.accepted)
        XCTAssertNotNil(second)
        XCTAssertEqual(sim.typedInto(6100), "", "nothing was typed into the second dialog")
        XCTAssertEqual(sim.strokes, strokes(first.password) + [Self.returnKey])
    }

    /// Two dialogs at once, or another one in the approved one's place:
    /// nothing is typed. S16: a window of the same process that is no
    /// dialog (too small for a field, or transparent) doesn't count.
    func testPasswordGoesOnlyIntoTheApprovedDialog() {
        do {
            let sim = Sim()
            let d = DialogModel(sim)
            let asked = dialogPlan(d, in: sim)
            _ = DialogModel(sim, number: 901, focused: true, x: 100, y: 100)
            sim.secret = d.password
            assertFailed(drive(sim, asked), "another password dialog came up; nothing was typed", in: sim, within: 1, "two at once")
            XCTAssertTrue(sim.keys.isEmpty)
        }
        do {
            let sim = Sim()
            let d = DialogModel(sim)
            let asked = dialogPlan(d, in: sim)
            sim.windows = []
            _ = DialogModel(sim, number: 901)
            sim.secret = d.password
            assertFailed(drive(sim, asked), "another password dialog came up; nothing was typed", in: sim, within: 1, "another one")
            XCTAssertTrue(sim.keys.isEmpty)
        }
        for extra in [WindowFact(number: 902, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 24, h: 24, alpha: 1),
                      WindowFact(number: 903, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 1504, h: 948, alpha: 0)] {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.windows.append(extra)
            sim.secret = d.password
            let run = drive(sim, dialogPlan(d, in: sim))
            assertDone(run, "the dialog took the password", in: sim, within: Budget.dialog, "with window \(extra.number)")
            XCTAssertEqual(sim.strokes, strokes(d.password) + [Self.returnKey])
        }
    }

    func testPasswordDialogWithAWrongPassword() {
        let sim = Sim()
        sim.agent.latency = 0.4
        let d = DialogModel(sim)
        sim.secret = "wrong"
        let run = drive(sim, dialogPlan(d, in: sim))
        assertFailed(run, "the dialog is still there; was the password right?", in: sim, within: Budget.dialogWrongPassword)
        XCTAssertFalse(run.report.again)
        XCTAssertEqual(d.wrong, 1)
        XCTAssertEqual(sim.strokes, strokes("wrong") + [Self.returnKey], "typed once, never again")
    }

    /// S4: no agent, so no key map: nothing is typed (and the daemon
    /// doesn't ask in the first place, DaemonMatrixTests). An agent that
    /// never answers can't say which dialog is up.
    func testPasswordDialogWithoutTheAgent() {
        for bound in [true, false] {
            let sim = Sim()
            let d = DialogModel(sim)
            let asked = dialogPlan(d, in: sim, bound: bound)
            sim.agent.connected = false
            sim.secret = d.password
            assertFailed(drive(sim, asked), bound ? "the agent didn't answer in time; nothing was typed"
                : "the agent never showed the password dialog's window; nothing was typed", in: sim, within: Budget.noAgent, "bound \(bound)")
            XCTAssertTrue(sim.keys.isEmpty)
        }
        let sim = Sim()
        let d = DialogModel(sim)
        sim.agentPushes()
        sim.agent.stalls = { _ in true }
        sim.secret = d.password
        assertFailed(drive(sim, dialogPlan(d, in: sim)), "the agent didn't answer in time; nothing was typed", in: sim,
                     within: Budget.noAgent, "hung")
        XCTAssertTrue(sim.keys.isEmpty)
    }

    /// S11 again: one missed refresh, at any point of the flow, costs half
    /// a second, not the approval.
    func testPasswordDialogWithAnAgentThatStallsOnce() {
        for stalled in 1...5 {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.agentPushes()
            sim.agent.stalls = { $0 == stalled }
            sim.secret = d.password
            let run = drive(sim, dialogPlan(d, in: sim))
            assertDone(run, "the dialog took the password", in: sim, within: Budget.dialog, "refresh \(stalled) stalled")
            XCTAssertEqual(sim.strokes, strokes(d.password) + [Self.returnKey])
        }
    }

    /// Caps Lock is on: it is pressed first, and the password goes in only
    /// once it is off. If the press doesn't take, nothing is typed.
    func testCapsLock() {
        let sim = Sim()
        let d = DialogModel(sim)
        sim.capsLock = true
        sim.secret = d.password
        let run = drive(sim, dialogPlan(d, in: sim))
        assertDone(run, "the dialog took the password", in: sim, within: Budget.dialog)
        XCTAssertEqual(sim.strokes, [[0x39, 0]] + strokes(d.password) + [Self.returnKey])
        XCTAssertFalse(sim.capsLock)

        let stuck = Sim()
        let d2 = DialogModel(stuck)
        stuck.capsLock = true
        stuck.capsLockTakes = false
        stuck.secret = d2.password
        assertFailed(drive(stuck, dialogPlan(d2, in: stuck)), "Caps Lock is on and didn't go off; nothing was typed", in: stuck, within: 3)
        XCTAssertEqual(stuck.strokes, [[0x39, 0]], "the Caps Lock press, and no character")
    }

    /// S17: the password has a character the input source can't type. The
    /// JetKVM says so before it types anything.
    func testPasswordWithACharacterTheMapLacks() {
        let sim = Sim()
        let d = DialogModel(sim)
        sim.secret = "pass\u{00FC}word" // ü, on the U.S. layout
        let run = drive(sim, dialogPlan(d, in: sim))
        assertFailed(run, "the JetKVM couldn't type the password: the secret has a character the target's input source can't type",
                     in: sim, within: 1)
        XCTAssertTrue(sim.keys.isEmpty, "not a stroke, and no Return")
    }

    /// Secure input goes to another app while the password is typed: the
    /// step is aborted within a character, nothing is erased into that app,
    /// and Return never follows.
    func testAbortWhenAnotherAppTakesTheKeyboard() {
        for ms in stride(from: 60, through: 560, by: 50) {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.secret = d.password
            sim.after(Double(ms) / 1000) { sim.console.secureInputPID = 4000 }
            let run = drive(sim, dialogPlan(d, in: sim))
            XCTAssertFalse(run.report.ok)
            XCTAssertEqual(sim.aborts, 1, "\(ms) ms")
            XCTAssertTrue(run.report.note.hasPrefix("the password field lost the keyboard while the password was typed"), run.report.note)
            XCTAssertFalse(sim.strokes.contains(Self.returnKey), "\(ms) ms: no Return")
            XCTAssertFalse(sim.strokes.contains([0x2A, 0]), "\(ms) ms: no Backspace into the other app")
            XCTAssertLessThanOrEqual(sim.typedInto(4000).count, 1, "\(ms) ms: at most the character under way went astray")
            XCTAssertEqual(sim.violations(prompts: [], slack: 1), [], "\(ms) ms")
        }
    }

    /// The field loses the keyboard for a moment and has it back: what was
    /// typed is erased, exactly, and the field is empty again.
    func testAbortThenEraseExactlyWhatWasTyped() {
        let sim = Sim()
        let d = DialogModel(sim)
        sim.secret = d.password
        sim.after(0.3) { sim.console.secureInputPID = nil }
        sim.onAbort = { sim.console.secureInputPID = 6100 }
        let run = drive(sim, dialogPlan(d, in: sim))
        XCTAssertFalse(run.report.ok)
        XCTAssertTrue(run.report.note.hasSuffix("; erased what was typed"), run.report.note)
        // Finding 8: no count, in the note or the log: it is the password's length.
        XCTAssertFalse((sim.logs + [run.report.note]).contains { $0.range(of: "[0-9]+ (of [0-9]+ )?characters", options: .regularExpression) != nil },
                       "\(sim.logs)")
        XCTAssertEqual(sim.typedInto(6100), "", "the field is empty again")
        XCTAssertFalse(sim.strokes.contains(Self.returnKey))
        XCTAssertGreaterThan(sim.strokes.filter { $0 == [0x2A, 0] }.count, 0)
    }

    // MARK: The broker and the link

    /// The broker refuses a step, the link goes down while the password is
    /// typed, the broker stops answering, or the approval is too old: the
    /// note says which, and nothing further goes out.
    func testBrokerAndLinkFailures() {
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            sim.broker.refuse = { _ in "the request isn't approved for screen steps" }
            assertFailed(drive(sim, plan(p, in: sim)), "the JetKVM refused a step: the request isn't approved for screen steps", in: sim, within: 1)
            XCTAssertTrue(sim.clicks.isEmpty)
        }
        do {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.secret = d.password
            sim.after(0.25) { sim.dropLink() }
            let run = drive(sim, dialogPlan(d, in: sim))
            assertFailed(run, "the JetKVM couldn't type the password: the link went down", in: sim, within: 1.5, "link down")
            XCTAssertTrue(run.report.again)
            XCTAssertFalse(sim.strokes.contains(Self.returnKey))
        }
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            sim.linkUp = false
            assertFailed(drive(sim, plan(p, in: sim)), "the JetKVM refused a step: the link is down", in: sim, within: 1, "link down before")
        }
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            sim.broker.silentFrom = 1
            assertFailed(drive(sim, plan(p, in: sim)), "the JetKVM didn't confirm a step", in: sim, within: Budget.silentBroker, "silent")
            XCTAssertEqual(sim.steps.count, 1)
        }
        do {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.secret = d.password
            sim.broker.silentFrom = 1
            assertFailed(drive(sim, dialogPlan(d, in: sim)), "the JetKVM didn't confirm typing the password", in: sim,
                         within: Budget.silentBroker, "silent while typing")
            XCTAssertEqual(sim.aborts, 1, "whatever it is doing, it is told to stop")
        }
    }

    /// S10: the broker takes steps for a minute from the approval. An
    /// approval that waited behind another one for most of it is not acted
    /// on with a step the broker would refuse half-way.
    func testAnApprovalTooOldIsNotActedOn() {
        let sim = Sim()
        let d = DialogModel(sim)
        sim.secret = d.password
        var asked = dialogPlan(d, in: sim)
        asked.approved = 0
        sim.approvedAt = 0
        sim.advance(to: 52)
        let report = ScreenDriver(io: sim, plan: asked).run()
        XCTAssertFalse(report.ok)
        XCTAssertEqual(report.note, "the approval is 52 s old, too old to act on; nothing more was done")
        XCTAssertTrue(sim.steps.isEmpty)
        XCTAssertTrue(report.again)
    }

    // MARK: Unlock

    /// The lock screen with its password field up, and with the display
    /// asleep: a Shift tap, the password once the login window holds secure
    /// input, Return, and the screen unlocks.
    func testUnlock() {
        for fieldUp in [true, false] {
            for latency in [0.01, 0.4] {
                let sim = Sim()
                sim.agent.latency = latency
                let lock = LockModel(sim, fieldUp: fieldUp)
                sim.secret = lock.password
                let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
                assertDone(run, "unlocked", in: sim, within: Budget.unlock, "field up \(fieldUp), agent \(latency) s")
                XCTAssertEqual(sim.strokes, [[0, 0x02]] + strokes(lock.password) + [Self.returnKey])
                XCTAssertFalse(sim.console.locked)
                XCTAssertTrue(sim.clicks.isEmpty)
                XCTAssertEqual(sim.violations(prompts: []), [])
            }
        }
    }

    func testUnlockWhenThereIsNothingToUnlock() {
        let sim = Sim()
        sim.secret = "mac password 9"
        let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
        assertDone(run, "the screen was already unlocked", in: sim, within: 1)
        XCTAssertTrue(sim.steps.isEmpty)
    }

    /// Another process has secure input on the lock screen, takes it when
    /// the display wakes, or the field never comes up: no password.
    func testUnlockTypesOnlyIntoTheLoginWindow() {
        do {
            let sim = Sim()
            let lock = LockModel(sim, fieldUp: false)
            sim.console.secureInputPID = 4000
            sim.secret = lock.password
            let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
            assertFailed(run, "another process has the keyboard on the lock screen", in: sim, within: 1)
            XCTAssertTrue(sim.steps.isEmpty)
        }
        do {
            let sim = Sim()
            let lock = LockModel(sim, fieldUp: false)
            lock.holder = 4000
            sim.secret = lock.password
            let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
            assertFailed(run, "the lock screen's password field didn't come up", in: sim, within: 4.5)
            XCTAssertEqual(sim.strokes, [[0, 0x02]], "the Shift tap, and no character")
        }
        do {
            let sim = Sim()
            let lock = LockModel(sim, fieldUp: false)
            lock.wakeDelay = 3600
            sim.agent.latency = 0.4
            sim.secret = lock.password
            let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
            assertFailed(run, "the lock screen's password field didn't come up", in: sim, within: 4.5, "asleep for good")
            XCTAssertEqual(sim.strokes, [[0, 0x02]])
        }
    }

    /// S10: a wrong password at the lock screen ends after the 10 s the
    /// unlock gets, also with a slow agent (it took 35 s).
    func testUnlockWithAWrongPassword() {
        for latency in [0.01, 0.4] {
            let sim = Sim()
            sim.agent.latency = latency
            let lock = LockModel(sim, fieldUp: true)
            sim.secret = "wrong"
            let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
            assertFailed(run, "still locked; was the password right?", in: sim, within: Budget.unlockWrongPassword, "agent \(latency) s")
            XCTAssertFalse(run.report.again)
            XCTAssertEqual(lock.wrong, 1)
            XCTAssertEqual(sim.strokes, [[0, 0x02]] + strokes("wrong") + [Self.returnKey])
        }
    }

    /// The agent is gone or hangs at the lock screen: the lock and the
    /// keyboard are root's own reads, so only the key map is missed.
    func testUnlockAndTheAgent() {
        let hung = Sim()
        let lock = LockModel(hung, fieldUp: true)
        hung.agentPushes()
        hung.agent.stalls = { _ in true }
        hung.secret = lock.password
        var run = drive(hung, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
        assertDone(run, "unlocked", in: hung, within: Budget.unlock + 3, "the agent hangs: its last key map types")

        let absent = Sim()
        let lock2 = LockModel(absent, fieldUp: true)
        absent.agent.connected = false
        absent.secret = lock2.password
        run = drive(absent, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
        assertFailed(run, "no key map from the agent; nothing was typed", in: absent, within: Budget.noAgent, "absent")
        XCTAssertFalse(absent.strokes.contains { KeyLayout.isCharStroke($0) })
    }

    // MARK: Review findings

    /// Finding 1: 1Password held secure input (a field of its main window)
    /// before the click on an unlocked prompt: the button is clicked, and
    /// nothing is typed.
    func testUnlockedPromptWithSecureInputAlreadyHeld() {
        for activates in [false, true] {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            p.firstClickOnlyActivates = activates
            sim.console.secureInputPID = 7000
            let run = drive(sim, plan(p, in: sim))
            if activates {
                assertFailed(run, "the 1Password prompt is still there", in: sim, within: Budget.promptStays)
            } else {
                assertDone(run, "authorized", in: sim, within: Budget.authorize)
            }
            XCTAssertTrue(sim.keys.isEmpty)
            XCTAssertEqual(sim.violations(prompts: [81]), [])
        }
    }

    /// 1Password locked with its main window open and in front: its lock
    /// screen's field has the keyboard. The title takes it from there, the
    /// prompt's field gets it.
    func testLockedPromptWithItsMainWindowHoldingTheKeyboard() {
        for latency in [0.01, 0.4] {
            for lines in [PromptModel.Lines.one, .two] {
                let context = "agent \(latency) s, \(lines)"
                let sim = Sim()
                sim.agent.latency = latency
                sim.mainWindowField = true
                sim.frontmost = Sim.onePasswordApp
                let p = PromptModel(sim, centeredOn: sim.display, lines: lines, locked: true)
                sim.focusPromptField(nil)
                sim.console.secureInputPID = 7000
                sim.secret = p.password
                let run = drive(sim, plan(p, in: sim, secret: true))
                assertDone(run, "unlocked 1Password and authorized", in: sim, within: Budget.lockedPrompt, context)
                XCTAssertEqual(p.hits, [.title, .field], context)
                XCTAssertTrue(p.unlocked && p.authorized, context)
                XCTAssertEqual(sim.violations(prompts: [81]), [], context)
            }
        }
    }

    /// Its secure input stays after the click beside the field (stuck), or
    /// comes back at once: the keyboard may be anywhere in 1Password, so
    /// nothing is typed, and asking again wouldn't help.
    func testLockedPromptWhose1PasswordKeepsTheKeyboard() {
        for back: TimeInterval? in [nil, 0.01, 0.1] {
            let sim = Sim()
            sim.frontmost = Sim.onePasswordApp
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            if let back { sim.clickHandlers.append { _ in sim.after(0.1 + back) { sim.console.secureInputPID = 7000 } } } else { p.titleReleases = false }
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            assertFailed(run, "1Password kept the keyboard in another field; nothing was typed", in: sim, within: 5, "back \(back ?? -1)")
            XCTAssertFalse(run.report.again)
            XCTAssertEqual(sim.clicks.count, 2, "the title, and once more")
            XCTAssertTrue(sim.keys.isEmpty)
        }
    }

    /// After the clicks, before the password, another app comes to the front
    /// while 1Password's secure input stays (stuck): keys would go to that
    /// app, so none is sent. (While the password is typed only secure input
    /// is watched: a field gives it up when its app goes to the back.)
    func testLockedPromptNeverTypesWhileAnotherAppIsInFront() {
        for delay in stride(from: 0.02, through: 0.24, by: 0.02) {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            sim.clickHandlers.append { _ in if sim.clicks.count == 2 { sim.after(delay) { sim.frontmost = Sim.terminal } } }
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            XCTAssertFalse(run.report.ok, "\(delay)")
            XCTAssertFalse(sim.keys.contains { KeyLayout.isCharStroke($0.stroke) || $0.stroke[0] == 0x28 }, "\(delay)")
            XCTAssertEqual(sim.violations(prompts: [81]), [], "\(delay)")
        }
    }

    /// Someone types a password (at the Mac or through the JetKVM) while a
    /// field has the keyboard: no click until nobody typed for 2 s; while
    /// they keep typing, nothing happens and it is asked again.
    func testLockedPromptWaitsForNobodyTyping() {
        for until in [1.0, 30.0] {
            let context = "typing until \(until) s"
            let sim = Sim()
            sim.userTypes(from: 0, to: until)
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            sim.secret = p.password
            let run = drive(sim, plan(p, in: sim, secret: true))
            if until < 30 {
                assertDone(run, "unlocked 1Password and authorized", in: sim, within: Budget.lockedPrompt + 4, context)
                XCTAssertGreaterThan(sim.clicks.first?.at ?? 0, until + AgentFacts.typingWindow, "\(context): a click while someone typed")
                XCTAssertEqual(sim.violations(prompts: [81]), [], context)
            } else {
                assertFailed(run, "someone is typing on the computer; nothing was clicked", in: sim, within: 4.5, context)
                XCTAssertTrue(run.report.again && sim.activated.isEmpty && sim.steps.isEmpty, context)
            }
        }
    }

    /// The prompt goes, or another one comes up, on the way to its field:
    /// nothing is typed.
    func testLockedPromptThatChangesOnTheWay() {
        for second in [false, true] {
            for at in [0.03, 0.2, 0.5, 0.8] {
                let context = "\(second ? "a second prompt" : "it goes") after \(at) s"
                let sim = Sim()
                let p = PromptModel(sim, centeredOn: sim.display, locked: true)
                sim.secret = p.password
                let asked = plan(p, in: sim, secret: true)
                sim.after(at) { if second { _ = PromptModel(sim, number: 82, x: 40, y: 40) } else { p.close() } }
                let run = drive(sim, asked)
                XCTAssertFalse(run.report.ok, context)
                XCTAssertTrue(sim.keys.isEmpty, "\(context): \(run.report.note)")
                XCTAssertEqual(run.report.note, second ? "more than one 1Password prompt is up; nothing was typed" : "the 1Password prompt went away", context)
            }
        }
    }

    /// Finding 2: 1Password reuses the approved prompt's window (the same
    /// number) for its next prompt, right after the first click authorized
    /// the approved one: in the same place a moment later, or elsewhere at
    /// once. One approval authorizes one prompt: the next is never clicked.
    func testReusedWindowNumberIsNeverClickedForTheSameApproval() {
        let cases: [(String, TimeInterval, Double)] = [("same frame, 50 ms later", 0.05, 0), ("same frame, 0.3 s later", 0.3, 0),
                                                       ("another frame, at once", 0, 40), ("another frame, 0.3 s later", 0.3, 40)]
        for (name, gap, dy) in cases {
            for latency in [0.01, 0.1] {
                let context = "\(name), agent \(latency) s"
                let sim = Sim()
                sim.agent.latency = latency
                let a = PromptModel(sim, centeredOn: sim.display, lines: .one)
                let x = a.window?.x ?? 0, y = a.window?.y ?? 0
                var b: PromptModel?
                sim.clickHandlers.append { c in
                    guard b == nil, c.window == 81 else { return }
                    // A goes 150 ms after its click; B, with two lines (its
                    // button where the driver's second click would go),
                    // comes up in A's window.
                    sim.after(a.closeDelay + gap) { b = PromptModel(sim, number: 81, x: x, y: y + dy, lines: .two) }
                }
                let run = drive(sim, plan(a, in: sim))
                sim.advance(to: sim.t + 1) // B is up by now, whenever the driver stopped
                XCTAssertTrue(a.authorized, context)
                XCTAssertNotNil(b, context)
                XCTAssertEqual(b?.hits ?? [], [], "\(context): the next prompt was clicked (\(run.report.note))")
                XCTAssertNotEqual(b?.authorized, true, context)
                XCTAssertEqual(sim.violations(prompts: [81]), [], context)
            }
        }
        // Between the ask and the approval: the agent saw the window go, and
        // another prompt came in its place.
        let sim = Sim()
        let a = PromptModel(sim, centeredOn: sim.display)
        let x = a.window?.x ?? 0, y = a.window?.y ?? 0
        let asked = plan(a, in: sim)
        a.close()
        sim.agentPushes()
        sim.advance(to: 1)
        let b = PromptModel(sim, number: 81, x: x, y: y)
        assertFailed(drive(sim, asked), "the 1Password prompt changed; nothing was clicked", in: sim, within: 1)
        XCTAssertTrue(sim.steps.isEmpty)
        XCTAssertEqual(b.hits, [])
    }

    /// Finding 3: were there a transparent margin around the prompt's panel
    /// (none was measured), a click there would go to the window beneath. No
    /// click of any flow lands there, with one, two or three lines, locked or
    /// not. The simulator catches one that does.
    func testNoClickInThePromptsTransparentMargin() {
        for lines in [PromptModel.Lines.one, .two, .three] {
            for (locked, reshapes) in [(false, false), (true, false), (true, true)] {
                let context = "\(lines), locked \(locked), reshapes \(reshapes)"
                let sim = Sim()
                let p = PromptModel(sim, centeredOn: sim.display, lines: lines, locked: locked)
                if reshapes { p.afterUnlock = .reshapes }
                p.margin = 12
                sim.secret = p.password
                let run = drive(sim, plan(p, in: sim, secret: locked))
                XCTAssertTrue(run.report.ok, "\(context): \(run.report.note)")
                XCTAssertTrue(p.authorized, context)
                XCTAssertEqual(sim.violations(prompts: [81]), [], context)
            }
        }
        // A click 10 pt above the prompt's bottom is below its panel: it goes
        // through.
        let sim = Sim()
        let p = PromptModel(sim, centeredOn: sim.display)
        p.margin = 12
        let w = p.window!
        _ = sim.wait(sim.start(Step(click: .init(x: (w.x + 200) / sim.display.w, y: (w.y + w.h - 10) / sim.display.h))), timeout: 1)
        XCTAssertEqual(sim.clicks.last?.through, 81)
        XCTAssertEqual(sim.violations(prompts: [81]).count, 1)
    }

    /// Finding 6: no step's answer is waited for past 50 s after the
    /// approval (the broker takes steps for 60 s). A broker that stops
    /// answering at 45 s ends the flow at 50 s, not 25 s later.
    func testStepWaitsEndWithTheApprovalsTime() {
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            var asked = plan(p, in: sim)
            asked.approved = 0
            sim.approvedAt = 0
            sim.advance(to: 45)
            sim.broker.silentFrom = 1
            let report = ScreenDriver(io: sim, plan: asked).run()
            XCTAssertEqual(report.note, "the JetKVM didn't confirm a step")
            XCTAssertLessThanOrEqual(sim.t, 50.01)
        }
        do {
            let sim = Sim()
            let d = DialogModel(sim)
            sim.secret = d.password
            var asked = dialogPlan(d, in: sim)
            asked.approved = 0
            sim.approvedAt = 0
            sim.advance(to: 45)
            sim.broker.silentFrom = 1
            let report = ScreenDriver(io: sim, plan: asked).run()
            XCTAssertEqual(report.note, "the JetKVM didn't confirm typing the password")
            XCTAssertLessThanOrEqual(sim.t, 50.01)
        }
    }

    /// Finding 9: two 1Password prompts at once. Asking is fine, and so is
    /// a click on the approved unlocked prompt's button; its password and
    /// Return are never sent while another prompt could take them.
    func testTwoOnePasswordPromptsAtOnce() {
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            _ = PromptModel(sim, number: 82, x: 20, y: 20)
            sim.secret = p.password
            assertFailed(drive(sim, plan(p, in: sim, secret: true)), "more than one 1Password prompt is up; nothing was typed", in: sim,
                         within: 1, "up from the start")
            XCTAssertTrue(sim.steps.isEmpty)
        }
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            var other: PromptModel?
            sim.clickHandlers.append { _ in if other == nil { other = PromptModel(sim, number: 82, x: 20, y: 20) } }
            sim.secret = p.password
            assertFailed(drive(sim, plan(p, in: sim, secret: true)), "more than one 1Password prompt is up; nothing was typed", in: sim,
                         within: Budget.lockedPrompt, "comes up with the click")
            XCTAssertTrue(sim.keys.isEmpty)
        }
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display, locked: true)
            sim.secret = p.password
            sim.after(0.9) { _ = PromptModel(sim, number: 82, x: 20, y: 20) } // while the password is typed
            let run = drive(sim, plan(p, in: sim, secret: true))
            XCTAssertFalse(run.report.ok)
            XCTAssertFalse(sim.strokes.contains(Self.returnKey), "no Return: \(run.report.note)")
        }
        do {
            let sim = Sim()
            let p = PromptModel(sim, centeredOn: sim.display)
            let other = PromptModel(sim, number: 82, x: 20, y: 20)
            assertDone(drive(sim, plan(p, in: sim)), "authorized", in: sim, within: Budget.authorize, "unlocked")
            XCTAssertEqual(other.hits, [])
        }
    }

    /// Finding 11 (seen on macOS 27.2.1 with a wrong password): the dialog
    /// shakes and stays, and secure input leaves it for a moment. That is
    /// no success, for a dialog, the lock screen or locked 1Password, however
    /// long the moment lasts; nor is a dialog gone while the agent is.
    func testAWrongPasswordIsNeverReportedAsTaken() {
        for flicker in [0.05, 0.3, 1.0, 3.0] {
            do {
                let sim = Sim()
                let d = DialogModel(sim)
                d.wrongFlicker = flicker
                sim.secret = "wrong"
                let run = drive(sim, dialogPlan(d, in: sim))
                assertFailed(run, "the dialog is still there; was the password right?", in: sim, within: Budget.dialogWrongPassword,
                             "dialog, flicker \(flicker) s")
                XCTAssertEqual(d.wrong, 1)
            }
            do {
                let sim = Sim()
                let lock = LockModel(sim, fieldUp: true)
                lock.wrongFlicker = flicker
                sim.secret = "wrong"
                let run = drive(sim, ScreenPlan(kind: Kind.unlock, hasSecret: true, consoleUID: 501))
                assertFailed(run, "still locked; was the password right?", in: sim, within: Budget.unlockWrongPassword,
                             "lock screen, flicker \(flicker) s")
            }
            do {
                let sim = Sim()
                let p = PromptModel(sim, centeredOn: sim.display, locked: true)
                p.wrongFlicker = flicker
                sim.secret = "wrong"
                let run = drive(sim, plan(p, in: sim, secret: true))
                assertFailed(run, "1Password didn't take the password", in: sim, within: Budget.lockedPromptWrongPassword,
                             "1Password, flicker \(flicker) s")
                XCTAssertEqual(p.hits, [.title, .field], "no click after the password")
            }
        }
        let sim = Sim()
        let d = DialogModel(sim)
        sim.secret = d.password
        sim.returnHandlers.append { _ in sim.agent.connected = false }
        assertFailed(drive(sim, dialogPlan(d, in: sim)), "the agent didn't answer; can't tell whether the dialog took the password",
                     in: sim, within: Budget.dialogWrongPassword)
    }

    // MARK: Sweep

    /// `make -C remote test-matrix`: prompts at 20 000 random places and
    /// sizes on random displays, clicked where the button is; none lands
    /// outside the prompt.
    func testSweepOfPlacesAndSizes() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["BLITZKVM_APPROVALS_MATRIX"] == "1",
                          "set BLITZKVM_APPROVALS_MATRIX=1 (make -C remote test-matrix)")
        var rng = SystemRandomNumberGenerator()
        for i in 0..<20_000 {
            let d = ApprovalKit.Size(w: Double(Int.random(in: 40...240, using: &rng) * 16), h: Double(Int.random(in: 100...540, using: &rng) * 4))
            let locked = Bool.random(using: &rng), lines: PromptModel.Lines = Bool.random(using: &rng) ? .one : .two
            // Any height a prompt may have, locked or not: what it looks
            // like and what it is are independent.
            let w = Double(Int.random(in: 345...455, using: &rng)), h = Double.random(in: 294...520, using: &rng)
            let x = Double.random(in: -100...(d.w - w + 100), using: &rng).rounded(), y = Double.random(in: -100...(d.h - h + 100), using: &rng).rounded()
            let sim = Sim()
            sim.display = d
            let p = PromptModel(sim, x: x, y: y, lines: lines, locked: locked, source: Bool.random(using: &rng) ? .cli : .ssh)
            sim.windows[0].w = w
            sim.windows[0].h = h.rounded()
            sim.secret = p.password
            let onDisplay = x >= 0 && y >= 0 && x + w <= d.w && y + h.rounded() <= d.h
            // As the daemon asks: with the password when its field took the
            // keyboard as it came up.
            let secret = OnePassword.isLocked(sim.windows[0], held: sim.console.secureInputPID != nil, lately: true)
            guard secret == locked else {
                // Only an unlocked prompt of exactly a locked one's height.
                XCTAssertTrue(secret, "#\(i)")
                continue
            }
            let run = drive(sim, plan(p, in: sim, secret: secret))
            let context = "#\(i): \(sim.windows.first?.summary ?? "gone") on \(Int(d.w))×\(Int(d.h)), \(lines), locked \(locked)"
            XCTAssertEqual(sim.violations(prompts: [81]), [], context)
            if onDisplay {
                XCTAssertTrue(run.report.ok, "\(context): \(run.report.note)")
                XCTAssertTrue(p.authorized && !p.forAllApplications, context)
                XCTAssertEqual(sim.keys.isEmpty, !locked, context)
            } else {
                XCTAssertTrue(sim.steps.isEmpty, context)
            }
        }
    }
}
