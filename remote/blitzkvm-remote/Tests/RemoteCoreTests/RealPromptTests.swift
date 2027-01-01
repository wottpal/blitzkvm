import ApprovalKit
import XCTest
@testable import RemoteCore

/// 1Password's prompts with the windows the target showed (remote.log, and
/// element positions read through Accessibility on macOS 27.3, 1Password
/// 8.12.50): every approval of the ones marked "failed" ended with
/// "1Password's password field didn't take the keyboard; nothing was typed".
final class RealPromptTests: XCTestCase {
    static let settings = AppRef(pid: 6400, bundle: "com.apple.systempreferences", name: "System Settings")
    static let small = ApprovalKit.Size(w: 1504, h: 948), large = ApprovalKit.Size(w: 3152, h: 1312)

    struct Real {
        var name: String
        var window: (x: Double, y: Double, h: Double)
        var display: ApprovalKit.Size
        var source: PromptModel.Source
        var locked: Bool
    }

    static let unlocked = [
        Real(name: "the CLI, one line", window: (552, 218, 325), display: small, source: .cli, locked: false),
        Real(name: "the CLI, one line, large display", window: (1376, 309, 325), display: large, source: .cli, locked: false),
        Real(name: "the CLI, two lines", window: (552, 218, 346), display: small, source: .cli, locked: false),
        Real(name: "the SSH agent (failed)", window: (552, 218, 390), display: small, source: .ssh, locked: false),
        Real(name: "the SSH agent, large display (failed)", window: (1376, 309, 390), display: large, source: .ssh, locked: false),
        Real(name: "395 pt (failed)", window: (552, 218, 395), display: small, source: .ssh, locked: false),
    ]
    static let locked = [
        Real(name: "the CLI, 393 pt (failed)", window: (552, 222, 393), display: small, source: .cli, locked: true),
        Real(name: "the CLI, account box and password field (failed)", window: (552, 218, 402), display: small, source: .cli, locked: true),
        Real(name: "426 pt (failed)", window: (552, 218, 426), display: small, source: .ssh, locked: true),
        Real(name: "the SSH agent (failed)", window: (552, 218, 446), display: small, source: .ssh, locked: true),
    ]

    func show(_ real: Real, front: AppRef = settings) -> (Sim, PromptModel) {
        let sim = Sim()
        sim.display = real.display
        sim.frontmost = front
        return (sim, PromptModel(sim, x: real.window.x, y: real.window.y, h: real.window.h, lines: .two, locked: real.locked, source: real.source))
    }

    func drive(_ sim: Sim, _ p: PromptModel, secret: Bool) -> ScreenDriver.Report {
        sim.secret = secret ? p.password : nil
        return ScreenDriver(io: sim, plan: ScreenPlan(kind: Kind.onePassword, window: sim.seen(p.number), display: sim.display, hasSecret: secret,
                                                      previousApp: sim.frontmost, consoleUID: 501, approved: 0)).run()
    }

    /// What the daemon makes of a prompt as it comes up: a locked one's
    /// field takes the keyboard with it, an unlocked one has none.
    func looksLocked(_ sim: Sim) -> Bool {
        OnePassword.isLocked(sim.windows[0], held: sim.console.secureInputPID != nil, lately: true)
    }

    /// Unlocked: one click authorizes, no password is asked for or typed,
    /// and the SSH agent's "for all applications" stays as it was.
    func testUnlockedPromptsAreAuthorized() {
        for real in Self.unlocked {
            let (sim, p) = show(real)
            XCTAssertFalse(looksLocked(sim), real.name)
            let report = drive(sim, p, secret: looksLocked(sim))
            XCTAssertTrue(report.ok, "\(real.name): \(report.note)\n\(sim.logs.joined(separator: "\n"))")
            XCTAssertTrue(p.authorized && !p.forAllApplications, real.name)
            XCTAssertEqual(p.hits, [.authorize], real.name)
            XCTAssertTrue(sim.keys.isEmpty, real.name)
            XCTAssertEqual(sim.violations(prompts: [81]), [], real.name)
            XCTAssertLessThan(sim.t, 1, real.name)
        }
    }

    /// Locked: the password goes into the prompt's own field, with 1Password
    /// in front and secure input its own, whatever has the keyboard when the
    /// approval comes and whatever bringing 1Password to the front does to
    /// it: the prompt's field keeps it, loses it, or its main window's lock
    /// screen takes it.
    func testLockedPromptsTakeThePassword() {
        for real in Self.locked {
            for has in ["the prompt", "nobody", "the main window"] {
                for (keeps, main) in [(true, false), (false, false), (true, true)] {
                    for activates in [false, true] {
                        let context = "\(real.name), \(has) has the keyboard, keeps it \(keeps), main window \(main), a click brings 1Password \(activates)"
                        let (sim, p) = show(real)
                        XCTAssertTrue(looksLocked(sim), context)
                        p.activates = activates
                        sim.promptKeepsKeyboard = keeps
                        sim.mainWindowField = main
                        if has != "the prompt" { sim.focusPromptField(nil) }
                        if has == "the main window" { sim.frontmost = Sim.onePasswordApp; sim.console.secureInputPID = 7000 }
                        let report = drive(sim, p, secret: true)
                        XCTAssertTrue(report.ok, "\(context): \(report.note)\n\(sim.logs.joined(separator: "\n"))")
                        XCTAssertEqual(report.note, "unlocked 1Password and authorized", context)
                        XCTAssertEqual(p.hits, [.title, .field], context)
                        XCTAssertTrue(p.unlocked && p.authorized && !p.forAllApplications, context)
                        XCTAssertTrue(sim.keys.allSatisfy { $0.holder == 7000 && $0.front == 7000 }, "\(context): keys only into 1Password")
                        XCTAssertEqual(sim.violations(prompts: [81]), [], context)
                    }
                }
            }
        }
    }

    /// 1Password had no main window open and opens one as it comes to the
    /// front: the new window's field takes the keyboard before, during or
    /// after the title's click. One more click there takes it back.
    func testAMainWindowThatOpensOnTheWay() {
        for real in Self.locked {
            for delay in [0.02, 0.1, 0.2, 0.3, 0.4, 0.5] {
                let (sim, p) = show(real)
                sim.mainWindowOpensAfter = delay
                let context = "\(real.name), after \(delay) s"
                let report = drive(sim, p, secret: true)
                XCTAssertEqual(report.note, "unlocked 1Password and authorized", "\(context)\n\(sim.logs.joined(separator: "\n"))")
                XCTAssertEqual(p.hits, delay < 0.3 ? [.title, .field] : [.title, .title, .field], context)
                XCTAssertTrue(sim.keys.allSatisfy { $0.holder == 7000 && $0.front == 7000 }, context)
                XCTAssertEqual(sim.violations(prompts: [81]), [], context)
                XCTAssertEqual(sim.activated.last, Self.settings, "\(context): the front goes back")
            }
        }
    }

    /// Someone types into that new window's field before the second click:
    /// it isn't taken from them.
    func testSomeoneTypingIntoTheNewMainWindowIsLeftAlone() {
        let (sim, p) = show(Self.locked[0])
        sim.mainWindowOpensAfter = 0.4
        sim.userTypes(from: 0.8, to: 3)
        let report = drive(sim, p, secret: true)
        XCTAssertEqual(report.note, "someone is typing on the computer; nothing was typed")
        XCTAssertTrue(report.again && sim.keys.isEmpty)
        XCTAssertEqual(p.hits, [.title])
    }

    /// They begin while the second click still waits for the agent: what it
    /// clicks on must be as fresh.
    func testSomeoneWhoBeginsToTypeBeforeTheSecondClickIsLeftAlone() {
        let (sim, p) = show(Self.locked[0])
        sim.mainWindowOpensAfter = 0.4
        var stalled = false
        sim.agent.stalls = { [unowned sim] _ in
            guard !stalled, sim.logs.last?.contains("the title once more") == true else { return false }
            stalled = true
            sim.userTypes(from: sim.t, to: sim.t + 3)
            return true
        }
        let report = drive(sim, p, secret: true)
        XCTAssertTrue(stalled)
        XCTAssertEqual(report.note, "someone is typing on the computer; nothing was typed")
        XCTAssertTrue(report.again && sim.keys.isEmpty)
        XCTAssertEqual(p.hits, [.title])
    }

    /// The app in front is named as secure input's holder, and 1Password
    /// can't be brought there: no word on where the keys would go.
    func testNothingIsTypedOnTheFrontAppsSecureInput() {
        for real in Self.locked {
            let (sim, p) = show(real)
            sim.refusesFront = [OnePassword.bundle]
            let report = drive(sim, p, secret: true)
            XCTAssertEqual(report.note, "1Password didn't come to the front; nothing was typed", real.name)
            XCTAssertTrue(report.again && sim.steps.isEmpty, real.name)
        }
    }

    /// Other fields never get the password: another app's, a field of
    /// 1Password's own that a click in the prompt doesn't take the keyboard
    /// from, and none when the prompt has no field after all (its checkbox
    /// isn't clicked either, nor its button).
    func testOtherFieldsNeverGetThePassword() {
        do {
            let (sim, p) = show(Self.locked[0])
            sim.clickHandlers.append { _ in sim.after(0.15) { sim.console.secureInputPID = 4000 } }
            XCTAssertEqual(drive(sim, p, secret: true).note, "another app kept the keyboard; nothing was typed")
            XCTAssertTrue(sim.keys.isEmpty)
        }
        do {
            let (sim, p) = show(Self.locked[0], front: Sim.onePasswordApp)
            p.titleReleases = false
            let report = drive(sim, p, secret: true)
            XCTAssertEqual(report.note, "1Password kept the keyboard in another field; nothing was typed")
            XCTAssertTrue(!report.again && sim.keys.isEmpty)
        }
        for real in Self.unlocked where real.source == .ssh {
            let (sim, p) = show(real)
            sim.mainWindowField = true
            XCTAssertEqual(drive(sim, p, secret: true).note, "1Password's password field didn't take the keyboard; nothing was typed", real.name)
            XCTAssertTrue(sim.keys.isEmpty && !p.forAllApplications && !p.authorized, real.name)
        }
    }

    /// Another app takes the front and the keyboard while the password is
    /// typed: typing stops at once, and no Return follows.
    func testAnotherAppTakingTheFrontStopsTheTyping() {
        let (sim, p) = show(Self.locked[2])
        sim.clickHandlers.append { _ in
            guard sim.clicks.count == 2 else { return }
            sim.after(0.7) { sim.frontmost = Self.settings; sim.console.secureInputPID = 6400 }
        }
        XCTAssertFalse(drive(sim, p, secret: true).ok)
        XCTAssertEqual(sim.aborts, 1)
        XCTAssertGreaterThan(sim.keys.count, 0)
        XCTAssertLessThanOrEqual(sim.keys.filter { $0.holder != 7000 }.count, 1)
        XCTAssertFalse(sim.strokes.contains([0x28, 0]))
    }

    /// After a wrong password the prompt leaves layer 101 and stays: that
    /// isn't "gone", and never "authorized". Nor is the button's click on a
    /// locked prompt that wasn't seen as one.
    func testAnAnsweredPromptHasntGone() {
        for real in Self.locked {
            var (sim, p) = show(real)
            sim.secret = "wrong"
            let plan = ScreenPlan(kind: Kind.onePassword, window: sim.seen(81), display: sim.display, hasSecret: true, previousApp: Self.settings,
                                  consoleUID: 501, approved: 0)
            XCTAssertEqual(ScreenDriver(io: sim, plan: plan).run(), .init(ok: false, note: "1Password didn't take the password"), real.name)
            XCTAssertEqual(sim.windows.first?.layer, 3)
            (sim, p) = show(real)
            XCTAssertEqual(drive(sim, p, secret: false),
                           .init(ok: false, note: "1Password is locked; unlock it, or start again what asked for it"), real.name)
            XCTAssertTrue(sim.keys.isEmpty, real.name)
        }
        let list: [[String: Any]] = [(81, 3, "1Password"), (82, 3, "Other"), (83, 0, "1Password")].map {
            ["kCGWindowNumber": $0.0, "kCGWindowOwnerName": $0.2, "kCGWindowOwnerPID": 7000, "kCGWindowLayer": $0.1,
             "kCGWindowBounds": ["X": 552, "Y": 218, "Width": 400, "Height": 492]]
        }
        XCTAssertEqual(WindowList.facts(list) { _ in nil }.map(\.number), [81], "the agent reports it where it went")
    }

    /// How a prompt is told locked: by its field's taking the keyboard as it
    /// shows, at any height; the measured heights help when the keyboard
    /// moved on, and an app that has had it all along says nothing.
    func testTellingALockedPrompt() {
        func locked(_ h: Double, held: Bool, lately: Bool) -> Bool {
            var w = prompt
            w.h = h
            return OnePassword.isLocked(w, held: held, lately: lately)
        }
        for h in [325.0, 346, 390, 395, 411, 432] { XCTAssertFalse(locked(h, held: false, lately: false), "\(h)") }
        for h in [325.0, 346, 390, 395] { XCTAssertFalse(locked(h, held: true, lately: false), "\(h): another app's field") }
        XCTAssertTrue(locked(393, held: true, lately: false), "1Password's own lock screen had the keyboard before")
        for h in [360.0, 390, 402, 446, 467] { XCTAssertTrue(locked(h, held: true, lately: true), "\(h)") }
        for h in [402.0, 426, 446] { XCTAssertTrue(locked(h, held: false, lately: false), "\(h): the keyboard moved on") }
    }
}
