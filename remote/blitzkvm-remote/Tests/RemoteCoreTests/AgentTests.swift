import ApprovalKit
import Carbon
import Darwin
import XCTest
@testable import RemoteCore

/// The agent's loop (AgentCore) against a real daemon in --user-mode, with
/// made-up eyes and hands: facts when they change and when asked, its log
/// in the daemon's file, and no stall while 1Password's signature is
/// checked.
final class AgentTests: DaemonCase {
    let agentQueue = DispatchQueue(label: "agent under test")
    private let lock = NSLock()
    private var _facts = AgentFacts(display: display, keyMap: DaemonCase.typingMap)
    private var _collected = 0
    private var _activated: [AppRef] = []

    var facts: AgentFacts {
        get { lock.lock(); defer { lock.unlock() }; return _facts }
        set { lock.lock(); _facts = newValue; lock.unlock() }
    }

    var collected: Int { lock.lock(); defer { lock.unlock() }; return _collected }

    func makeAgent(housekeeping: @escaping () -> Void = {}) -> AgentCore {
        AgentCore(socket: paths.socket, checkServerIsRoot: false, queue: agentQueue, interval: 0.03, reconnect: 0.05,
                  hooks: .init(collect: { [unowned self] in
                      lock.lock(); _collected += 1; lock.unlock()
                      return facts
                  }, activate: { [unowned self] app in
                      lock.lock(); _activated.append(app); lock.unlock()
                  }, housekeeping: housekeeping))
    }

    func daemonFacts() -> AgentFacts? { daemon.queue.sync { daemon.facts } }

    /// One refresh through the daemon, as the screen driver asks for it:
    /// true when the agent answered in time.
    func refresh(within timeout: TimeInterval) -> Bool {
        let answered = DispatchSemaphore(value: 0)
        let seq = daemon.queue.sync { daemon.refreshFacts { answered.signal() } }
        let ok = answered.wait(timeout: .now() + timeout) == .success
        if !ok, let seq { daemon.queue.sync { daemon.refreshWaiters[seq] = nil } }
        return ok
    }

    func testFactsWhenTheyChangeAndWhenAsked() throws {
        let agent = makeAgent()
        agent.start()
        defer { agent.stop() }
        XCTAssertTrue(eventually { self.daemonFacts() == self.facts }, "the first facts")
        let sent = daemon.queue.sync { daemon.factsCount }
        settle(polls: 5)
        XCTAssertEqual(daemon.queue.sync { daemon.factsCount }, sent, "nothing changed, nothing sent")
        XCTAssertGreaterThan(collected, 3, "it looks twice a second all the same")

        facts.windows = [prompt]
        XCTAssertTrue(eventually { self.daemonFacts()?.windows.map(\.number) == [prompt.number] })
        XCTAssertNotNil(broker.waitRequest(kind: Kind.onePassword), "the agent's word raises the ask")

        // Asked, it answers at once, changed or not.
        XCTAssertTrue(refresh(within: 1))
        XCTAssertEqual(daemon.queue.sync { daemon.factsCount }, sent + 2)

        daemon.queue.sync { _ = daemon.agent?.conn.send(LocalMessage(op: "activate", app: terminal)) }
        XCTAssertTrue(eventually { self.lock.lock(); defer { self.lock.unlock() }; return self._activated == [self.terminal] })

        // The daemon restarts: the agent finds it again and says everything anew.
        try restartDaemon { _ in }
        XCTAssertTrue(eventually { self.daemonFacts()?.windows.map(\.number) == [prompt.number] }, "reconnected")
    }

    /// Finding 2 (c): each window carries when the agent first saw its
    /// number. It stays while the window does; a number that was missing
    /// from one look and is back is stamped anew.
    func testWindowsCarryWhenTheyWereFirstSeen() throws {
        let agent = makeAgent()
        facts.windows = [prompt]
        agent.start()
        defer { agent.stop() }
        func seen() -> Double?? { daemonFacts()?.windows.first { $0.number == prompt.number }.map(\.firstSeen) }
        XCTAssertTrue(eventually { seen() != nil })
        let first = try XCTUnwrap(try XCTUnwrap(seen()))
        XCTAssertTrue(refresh(within: 1))
        settle(polls: 3)
        XCTAssertEqual(seen(), first, "the same window, the same stamp")
        facts.windows = []
        XCTAssertTrue(eventually { self.daemonFacts()?.windows.isEmpty == true })
        facts.windows = [prompt]
        XCTAssertTrue(eventually { (seen() ?? nil).map { $0 > first } == true }, "back after it was missing: stamped anew")
    }

    /// Decision (f): the agent's lines reach its log file through the
    /// daemon, also those from before it was connected, and say what the
    /// daemon decides on: the windows, the display, the keyboard.
    func testAgentLogsThroughTheDaemon() throws {
        let agent = makeAgent()
        agentQueue.sync { agent.log("from before the daemon listened") }
        facts.windows = [prompt]
        agent.start()
        defer { agent.stop() }
        func file() -> String { (try? String(contentsOf: paths.agentLog, encoding: .utf8)) ?? "" }
        XCTAssertTrue(eventually { file().contains("windows [") }, file())
        XCTAssertTrue(file().contains("from before the daemon listened"))
        XCTAssertTrue(file().contains("connected to \(paths.socket)"))
        XCTAssertTrue(file().contains("windows [1Password 81 (pid 7000) 400×346 at 552,301 layer 101], display 1504×948, input source none (2 characters)"),
                      file())
        // The same windows again say nothing more; a change does.
        let lines = file().split(separator: "\n").count
        settle(polls: 5)
        XCTAssertEqual(file().split(separator: "\n").count, lines)
        facts.windows = []
        XCTAssertTrue(eventually { file().contains("windows [], display 1504×948") })
    }

    /// S11: the check of 1Password's signature reads the whole app and can
    /// take seconds. The agent answers a refresh meanwhile (a click needs
    /// the answer within half a second).
    func testAgentAnswersWhileOnePasswordIsVerified() throws {
        let verifying = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        // Counted under a lock, not on the agent's queue: a check that
        // blocks that queue must fail this test, not hang it.
        let lock = NSLock()
        var started = 0
        func starts() -> Int { lock.lock(); defer { lock.unlock() }; return started }
        let keep = KeepRunning(queue: agentQueue, hooks: .init(
            wanted: { true }, running: { false }, locate: { URL(fileURLWithPath: "/Applications/1Password.app") },
            verify: { _ in
                verifying.signal()
                _ = release.wait(timeout: .now() + 20) // a slow disk
                return true
            },
            start: { _ in lock.lock(); started += 1; lock.unlock() }))
        let agent = makeAgent(housekeeping: { keep.tick() })
        agent.start()
        defer {
            release.signal()
            agent.stop()
        }
        XCTAssertEqual(verifying.wait(timeout: .now() + 5), .success, "the check runs")
        XCTAssertTrue(eventually(2) { self.daemonFacts() != nil }, "the agent connects and reports while the check runs")
        XCTAssertTrue(refresh(within: 0.5), "the agent answers while the check runs")
        XCTAssertEqual(starts(), 0)
        release.signal()
        XCTAssertTrue(eventually(2) { starts() == 1 }, "then 1Password is started")
    }
}

/// When 1Password is started again, on a clock the test moves.
final class KeepRunningTests: XCTestCase {
    func testWhenItStartsTheApp() {
        let queue = DispatchQueue(label: "keep"), work = DispatchQueue(label: "keep work")
        var now: TimeInterval = 100
        var wanted = false, running = false, genuine = false
        var verified = 0, started = 0
        let keep = KeepRunning(queue: queue, work: work, now: { now }, hooks: .init(
            wanted: { wanted }, running: { running }, locate: { URL(fileURLWithPath: "/Applications/1Password.app") },
            verify: { _ in verified += 1; return genuine }, start: { _ in started += 1 }))
        /// A tick at `t`, and everything it set off.
        func tick(at t: TimeInterval) {
            queue.sync { now = t; keep.tick() }
            work.sync {}
            queue.sync {}
        }
        tick(at: 100)
        XCTAssertEqual(verified, 0, "the switch is off")
        wanted = true
        running = true
        tick(at: 106)
        XCTAssertEqual(verified, 0, "it runs")
        running = false
        tick(at: 108)
        XCTAssertEqual(verified, 0, "checked every 5 s only")
        tick(at: 112)
        XCTAssertEqual([verified, started], [1, 0], "an app with another signature is never started")
        tick(at: 118)
        tick(at: 124)
        XCTAssertEqual(verified, 1, "and its signature isn't read again for 30 s")
        genuine = true
        tick(at: 143)
        XCTAssertEqual([verified, started], [2, 1])
        tick(at: 150)
        XCTAssertEqual(started, 1, "not twice within 30 s")
        tick(at: 174)
        XCTAssertEqual(started, 2, "it quit again")
    }
}

/// The agent's window list from the window server's, and what counts as a
/// prompt or a dialog in it.
final class WindowListTests: XCTestCase {
    func entry(_ number: Int, _ owner: String, pid: Int32, layer: Int, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
               alpha: Double? = 1) -> [String: Any] {
        var e: [String: Any] = ["kCGWindowNumber": number, "kCGWindowOwnerName": owner, "kCGWindowOwnerPID": pid,
                                "kCGWindowLayer": layer, "kCGWindowBounds": ["X": x, "Y": y, "Width": w, "Height": h]]
        if let alpha { e["kCGWindowAlpha"] = alpha }
        return e
    }

    func testFactsFromTheWindowServersList() {
        let list = [
            entry(81, "1Password", pid: 7000, layer: 101, 552, 301, 400, 346),
            entry(12, "Terminal", pid: 3000, layer: 0, 0, 25, 1504, 900), // a normal window: not reported
            entry(13, "Dock", pid: 400, layer: 20, 0, 900, 1504, 48),
            entry(900, "SecurityAgent", pid: 6100, layer: 1000, 542, 320, 420, 260),
            entry(901, "authorizationhost", pid: 6200, layer: 0, 500, 300, 420, 200),
            entry(85, "1Password", pid: 7000, layer: 101, 552, 301, 400, 346, alpha: 0),
            entry(86, "Other", pid: 4000, layer: 101, 0, 0, 400, 346, alpha: nil),
            ["kCGWindowNumber": 99, "kCGWindowLayer": 101], // no owner, no bounds
        ]
        let facts = WindowList.facts(list) { $0 == 7000 ? OnePassword.bundle : nil }
        XCTAssertEqual(facts.map(\.number), [81, 900, 901, 85, 86])
        XCTAssertEqual(facts[0], WindowFact(number: 81, pid: 7000, owner: "1Password", bundle: OnePassword.bundle, layer: 101,
                                            x: 552, y: 301, w: 400, h: 346, alpha: 1))
        XCTAssertEqual(facts[3].alpha, 0)
        XCTAssertNil(facts[4].alpha)
        // S19: what nobody sees is no prompt.
        XCTAssertEqual(OnePassword.prompts(in: AgentFacts(windows: facts)) { $0 == 7000 }.map(\.number), [81])
        // An agent from before `alpha` says nothing about it: its windows count as visible.
        let old = try? JSONDecoder().decode(WindowFact.self, from: Data(#"{"number":81,"pid":7000,"layer":101,"x":552,"y":301,"w":400,"h":346}"#.utf8))
        XCTAssertEqual(old.map(OnePassword.isPromptShaped), true)
    }

    /// S16: dialogs are the windows someone can type a password into.
    func testDialogs() {
        let dialog = WindowFact(number: 900, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 542, y: 320, w: 420, h: 260, alpha: 1)
        let facts = AgentFacts(windows: [
            dialog,
            WindowFact(number: 902, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 24, h: 24, alpha: 1),
            WindowFact(number: 903, pid: 6100, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 1504, h: 948, alpha: 0),
            WindowFact(number: 904, pid: 6100, owner: "SecurityAgent", layer: 101, x: 0, y: 0, w: 400, h: 346, alpha: 1),
            WindowFact(number: 905, pid: 6300, owner: "SecurityAgent", layer: 1000, x: 0, y: 0, w: 420, h: 260, alpha: 1),
        ])
        XCTAssertEqual(PasswordDialog.windows(in: facts, pid: 6100), [dialog])
        XCTAssertEqual(PasswordDialog.visible(in: facts).map(\.number), [900, 905])
    }
}

/// The agent's log file as the daemon writes it.
final class LogFileTests: XCTestCase {
    func testBoundsAndMode() throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("agent.log")
        let log = LogFile(url: url, maxBytes: 400, burst: 3, window: 10)
        func lines() -> [String] { ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        for i in 0..<5 { log.write("line \(i)", now: 1) }
        XCTAssertEqual(lines().count, 3, "three in ten seconds")
        log.write("later", now: 12)
        XCTAssertEqual(lines().suffix(2).map { String($0.split(separator: " ", maxSplits: 1)[1]) }, ["(2 lines dropped: too many at once)", "later"])
        var st = stat()
        XCTAssertEqual(stat(url.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600, "its owner's alone")
        // Past its size it starts over.
        for i in 0..<40 { log.write(String(repeating: "x", count: 50), now: 100 + Double(i) * 10) }
        XCTAssertLessThan(try Data(contentsOf: url).count, 600)

        // A link where the log should be isn't followed.
        let elsewhere = dir.appendingPathComponent("elsewhere")
        let link = dir.appendingPathComponent("link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: elsewhere)
        LogFile(url: link).write("through the link")
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere.path))
    }
}

/// S17: the key map beyond ASCII.
final class KeyMapBeyondASCIITests: XCTestCase {
    func testGermanTypesItsOwnLetters() throws {
        let ansi = try XCTUnwrap(KeyLayout.keyboardType(kKeyboardANSI))
        let data = try XCTUnwrap(KeyLayout.layoutData(id: "com.apple.keylayout.German"), "German isn't installed")
        let m = KeyLayout.map(layout: data, keyboardType: ansi)
        let shift = KeyLayout.shift, option = KeyLayout.option
        // Where the keys are on a German keyboard, by the HID usage tables.
        XCTAssertEqual(m["\u{00FC}"], [[0x2F, 0]], "ü, right of P")
        XCTAssertEqual(m["\u{00DC}"], [[0x2F, shift]], "Ü")
        XCTAssertEqual(m["\u{00F6}"], [[0x33, 0]], "ö, right of L")
        XCTAssertEqual(m["\u{00E4}"], [[0x34, 0]], "ä")
        XCTAssertEqual(m["\u{00DF}"], [[0x2D, 0]], "ß, right of 0")
        XCTAssertEqual(m["\u{00A7}"], [[0x20, shift]], "§, Shift-3")
        XCTAssertEqual(m["\u{20AC}"], [[0x08, option]], "€, Option-E")
        XCTAssertTrue(KeyLayout.isValid(m), "every entry is one the broker takes")
        for (c, strokes) in m {
            XCTAssertEqual(c.unicodeScalars.count, 1)
            XCTAssertTrue(KeyLayout.isTypable(c.unicodeScalars.first!), "\(c.unicodeScalars.first!.value)")
            XCTAssertTrue(strokes.allSatisfy(KeyLayout.isCharStroke))
        }
    }

    /// The map travels in one line to the broker and with the agent's
    /// facts: both take 64 KiB at most.
    func testTheMapStaysSmall() throws {
        let ansi = try XCTUnwrap(KeyLayout.keyboardType(kKeyboardANSI))
        for id in ["com.apple.keylayout.US", "com.apple.keylayout.German"] {
            let m = KeyLayout.map(layout: try XCTUnwrap(KeyLayout.layoutData(id: id)), keyboardType: ansi)
            let step = try JSONEncoder.wire.encode(LinkMessage(op: "step", id: String(repeating: "0", count: 32), seq: 1,
                                                               step: Step(secret: KeyMap(map: m))))
            XCTAssertLessThan(step.count, 16 << 10, "\(id): \(m.count) characters")
            XCTAssertLessThan(m.count, 400, id)
        }
    }

    func testWhatAPasswordMayHave() {
        for c in ["a", "~", " ", "\u{00FC}", "\u{20AC}", "\u{00A7}"] { XCTAssertTrue(KeyLayout.isTypable(c.unicodeScalars.first!), c) }
        for v: UInt32 in [0x00, 0x08, 0x0A, 0x1B, 0x7F, 0x85, 0xA0, 0x0301, 0x200B, 0x202E, 0x2028, 0xF700, 0xF72C, 0x1F600] {
            XCTAssertFalse(KeyLayout.isTypable(Unicode.Scalar(v)!), String(v, radix: 16))
        }
    }
}
