import ApprovalKit
import Darwin
import XCTest
@testable import RemoteCore

/// A daemon in --user-mode against a fake broker on localhost, with made-up
/// processes and console, an agent the test plays, and the log in hand.
/// Everything that waits is tuned down, so a flow takes tenths of a second.
class DaemonCase: XCTestCase {
    var dir: URL!
    var paths: Paths!
    var world: World!
    var broker: FakeBroker!
    var daemon: Daemon!
    var processes: FakeProcesses!
    var config: Daemon.Config!
    private var console = ConsoleState(uid: getuid())
    private let stateLock = NSLock()
    private var logLines: [String] = []
    private var skew: TimeInterval = 0

    static let typingMap: [String: [Stroke]] = ["a": [[4, 0]], "b": [[5, 0]]]
    let terminal = AppRef(pid: 3000, bundle: "com.example.terminal", name: "Terminal")

    override func setUpWithError() throws {
        Log.toStderr = false
        Log.sink = { [weak self] line in
            guard let self else { return }
            stateLock.lock(); logLines.append(line); stateLock.unlock()
        }
        dir = makeTempDir()
        paths = Paths(state: dir, socket: dir.appendingPathComponent("s").path)
        let store = TargetStore(paths: paths)
        let target = try store.loadOrCreateKey()
        world = World(target: target.publicKey)
        try store.installGenesis(world.roster(seq: 1), targetID: target.id)
        broker = try FakeBroker(world: world, roster: world.roster(seq: 1))
        processes = FakeProcesses()
        processes.add(ProcInfo(pid: 7000, ppid: 1, uid: getuid(), comm: "1Password", start: 10), identity: .onePassword)
        processes.add(ProcInfo(pid: 6100, ppid: 1, uid: 0, comm: "SecurityAgent", start: 10), identity: .securityAgent)
        processes.add(ProcInfo(pid: 90, ppid: 1, uid: 0, comm: "loginwindow", start: 5), identity: .loginWindow)
        // An op run from a shell run by an agent.
        processes.add(ProcInfo(pid: 5002, ppid: 5001, uid: getuid(), comm: "op", start: 30, tty: "ttys004"),
                      path: "/opt/homebrew/bin/op", args: ["op", "item", "get", "Example"],
                      identity: CodeIdentity(identifier: "com.1password.op", team: OnePassword.team))
        // Another process calling itself op is never named.
        processes.add(ProcInfo(pid: 5003, ppid: 5001, uid: getuid(), comm: "op", start: 40, tty: "ttys004"),
                      path: "/tmp/op", args: ["op", "item", "get", "Decoy"], identity: .other)
        processes.add(ProcInfo(pid: 5001, ppid: 5000, uid: getuid(), comm: "zsh", start: 20), path: "/bin/zsh", args: ["zsh"],
                      identity: CodeIdentity(identifier: "com.apple.zsh", apple: true))
        processes.add(ProcInfo(pid: 5000, ppid: 1, uid: getuid(), comm: "node", start: 15), path: "/usr/local/bin/node",
                      args: ["node", "agent"], identity: nil)

        var config = Daemon.Config(paths: paths)
        config.userMode = true
        config.endpoint = .fixed(host: "127.0.0.1", port: broker.port)
        config.processes = processes
        config.console = { [unowned self] in stateLock.lock(); defer { stateLock.unlock() }; return console }
        config.uptime = { [unowned self] in
            stateLock.lock(); defer { stateLock.unlock() }
            return ProcessInfo.processInfo.systemUptime + skew
        }
        config.computerName = "Mac mini"
        // The test agent isn't signed: these tests take it at its word.
        config.insecureAgent = true
        // Everything that waits, in tenths of a second.
        config.pollInterval = 0.03
        config.withdrawAfter = 0.15
        config.dialogGrace = 0.15
        config.askBackoff = [0.2, 0.4]
        config.retryDelay = 0.05
        config.linkTuning.minBackoff = 0.05
        config.driverTuning.poll = 0.02
        config.driverTuning.watch = 0.01
        config.driverTuning.refresh = 0.15
        config.driverTuning.agentWait = 0.3
        config.driverTuning.promptGone = 0.2
        config.driverTuning.clickPoll = 0.02
        config.driverTuning.settle = 0.1
        config.driverTuning.accepted = 0.3
        config.driverTuning.wake = 0.2
        config.driverTuning.unlocked = 0.3
        config.driverTuning.capsLock = 0.2
        config.driverTuning.stepTimeout = 2
        self.config = config
        try startDaemon()
    }

    func startDaemon() throws {
        daemon = try Daemon(config: config)
        try daemon.start()
        XCTAssertTrue(broker.waitReady())
        XCTAssertTrue(eventually { daemon.queue.sync { daemon.link.isReady } })
    }

    func restartDaemon(_ change: (inout Daemon.Config) -> Void) throws {
        daemon.stop()
        change(&config)
        try startDaemon()
    }

    override func tearDown() {
        daemon?.stop()
        broker?.close()
        Log.sink = nil
        try? FileManager.default.removeItem(at: dir)
    }

    func setConsole(_ c: ConsoleState) {
        stateLock.lock()
        console = c
        stateLock.unlock()
    }

    /// Moves the daemon's clock forward (what it says once a minute, its
    /// backoffs).
    func skip(_ seconds: TimeInterval) {
        stateLock.lock()
        skew += seconds
        stateLock.unlock()
    }

    // MARK: The log

    var log: [String] { stateLock.lock(); defer { stateLock.unlock() }; return logLines }

    func logged(_ needle: String) -> Int { log.filter { $0.contains(needle) }.count }

    @discardableResult
    func waitLog(_ needle: String, file: StaticString = #filePath, line: UInt = #line) -> String? {
        let found = eventually(5) { self.logged(needle) > 0 }
        XCTAssertTrue(found, "no log line with \"\(needle)\" in:\n\(log.joined(separator: "\n"))", file: file, line: line)
        return log.first { $0.contains(needle) }
    }

    // MARK: Waiting without sleeping longer than it takes

    /// Lets the daemon poll `n` more times: what it hasn't done by then, it
    /// doesn't do.
    func settle(polls n: Int = 4) {
        let start = daemon.queue.sync { daemon.polls }
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.polls } >= start + n })
    }

    /// An agent with a key map (asks that type need one).
    func typingAgent(_ facts: AgentFacts = AgentFacts()) throws -> TestAgent {
        let agent = try TestAgent(socket: paths.socket)
        var facts = facts
        if facts.display == nil { facts.display = display }
        if facts.keyMap == nil { facts.keyMap = Self.typingMap }
        agent.facts = facts
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.facts?.keyMap != nil } })
        return agent
    }

    func approve(_ req: VerifiedRequest, secret: String? = nil) throws {
        let env = try req.decide(DecisionValue.approve, secret: secret, approver: world.a.id, signer: world.a.presence, now: now())
        broker.send(LinkMessage.decision(req.id, env))
    }

    /// Denies a request and waits until the daemon has let it go.
    func deny(_ req: VerifiedRequest) throws {
        let env = try req.decide(DecisionValue.deny, approver: world.a.id, signer: world.a.transport, now: now())
        broker.send(LinkMessage.decision(req.id, env))
        XCTAssertTrue(eventually { self.daemon.queue.sync { self.daemon.pending[req.id] == nil } })
    }

    func waitDone(_ req: VerifiedRequest, file: StaticString = #filePath, line: UInt = #line) throws -> LinkMessage {
        try XCTUnwrap(broker.waitMessage("done") { $0.id == req.id }, "no done for \(req.id):\n\(log.joined(separator: "\n"))", file: file, line: line)
    }
}

/// The agent's side of the socket: answers refreshes with `facts`, records
/// activations.
final class TestAgent {
    private let conn: LineConn
    private let lock = NSLock()
    private var _facts = AgentFacts()
    private var _activated: [AppRef] = []
    private var _closed = false
    private var _answers = true
    private var _refreshes = 0

    init(socket: String) throws {
        conn = LineConn(fd: try Sockets.connectUnix(path: socket), queue: DispatchQueue(label: "test agent"))
        conn.start(onLine: { [weak self] in self?.handle($0) }, onClose: { [weak self] in
            guard let self else { return }
            lock.lock(); _closed = true; lock.unlock()
        })
        conn.send(LocalMessage(op: "agent"))
    }

    /// The daemon hung up on it.
    var closed: Bool { lock.lock(); defer { lock.unlock() }; return _closed }

    func close() { conn.close() }

    /// Setting them sends them, as the agent does when they change.
    var facts: AgentFacts {
        get { lock.lock(); defer { lock.unlock() }; return _facts }
        set {
            lock.lock(); _facts = newValue; lock.unlock()
            conn.send(LocalMessage(op: "facts", facts: newValue))
        }
    }

    /// The screen changed, and the agent hasn't said so yet: only a refresh
    /// tells.
    func changeQuietly(_ change: (inout AgentFacts) -> Void) {
        lock.lock(); change(&_facts); lock.unlock()
    }

    /// Off: refreshes go unanswered, as while the agent's loop is busy.
    var answersRefreshes: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _answers }
        set { lock.lock(); _answers = newValue; lock.unlock() }
    }

    var refreshes: Int { lock.lock(); defer { lock.unlock() }; return _refreshes }
    var activated: [AppRef] { lock.lock(); defer { lock.unlock() }; return _activated }

    func log(_ text: String) { conn.send(LocalMessage(op: "log", text: text)) }

    private func handle(_ data: Data) {
        guard let m = try? JSONDecoder().decode(LocalMessage.self, from: data) else { return }
        switch m.op {
        case "refresh":
            lock.lock(); _refreshes += 1; lock.unlock()
            if answersRefreshes { conn.send(LocalMessage(op: "facts", facts: facts, seq: m.seq)) }
        case "activate": if let app = m.app { lock.lock(); _activated.append(app); lock.unlock() }
        default: break
        }
    }
}
