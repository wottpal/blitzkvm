import Foundation

/// The agent's loop without its AppKit calls (those are the hooks): connects
/// to the daemon, sends the session's facts twice a second when they
/// changed and at once when the daemon asks, and brings an app back to the
/// front on the daemon's word. Everything runs on `queue` (the main queue
/// in the agent: the input source is read there).
///
/// Its log lines go to the daemon too, which writes them to the agent's log
/// file next to its own: what the agent saw is half of why a prompt was or
/// wasn't asked for.
public final class AgentCore {
    public struct Hooks {
        /// The session's facts now.
        public var collect: () -> AgentFacts
        public var activate: (AppRef) -> Void
        /// Runs with every tick. It must come back at once: while it runs,
        /// the daemon's refresh waits, and a click needs that answer within
        /// half a second.
        public var housekeeping: () -> Void

        public init(collect: @escaping () -> AgentFacts, activate: @escaping (AppRef) -> Void = { _ in },
                    housekeeping: @escaping () -> Void = {}) {
            self.collect = collect; self.activate = activate; self.housekeeping = housekeeping
        }
    }

    let socket: String
    let checkServerIsRoot: Bool
    let queue: DispatchQueue
    let interval: TimeInterval
    let reconnect: TimeInterval
    let hooks: Hooks
    let now: () -> TimeInterval
    private var conn: LineConn?
    private var last: AgentFacts?
    private var nextConnect: TimeInterval = 0
    private var lastTick: TimeInterval?
    private var timer: DispatchSourceTimer?
    /// Lines from before the daemon listened.
    private var backlog: [String] = []
    private var described = ""

    public init(socket: String, checkServerIsRoot: Bool, queue: DispatchQueue = .main, interval: TimeInterval = 0.5,
                reconnect: TimeInterval = 2, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                hooks: Hooks) {
        self.socket = socket; self.checkServerIsRoot = checkServerIsRoot; self.queue = queue
        self.interval = interval; self.reconnect = reconnect; self.now = now; self.hooks = hooks
    }

    public func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: interval)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    public func stop() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.conn?.close()
        }
    }

    /// One log line: to this process's log and, through the daemon, to the
    /// agent's log file. On `queue`.
    public func log(_ line: String) {
        Log.info("agent: \(line)")
        if conn?.send(LocalMessage(op: "log", text: line)) != true {
            if backlog.count >= 100 { backlog.removeFirst() }
            backlog.append(line)
        }
    }

    func tick() {
        let t = now()
        // A tick that comes late kept the daemon's refresh waiting.
        if let lastTick, t - lastTick > max(3 * interval, 1) {
            log(String(format: "stalled for %.1f s (this loop runs every %.1f s): refreshes went unanswered meanwhile", t - lastTick, interval))
        }
        lastTick = t
        hooks.housekeeping()
        if conn == nil { connect() }
        guard let conn else { return }
        let facts = collect()
        if facts != last, conn.send(LocalMessage(op: "facts", facts: facts)) { noted(facts) }
    }

    private func collect() -> AgentFacts {
        let before = now()
        var facts = hooks.collect()
        let took = now() - before
        if took > 0.1 { log(String(format: "reading the session's facts took %.0f ms", took * 1000)) }
        stamp(&facts)
        return facts
    }

    /// When each window number was first seen (since it was last missing).
    private var seen: [Int: Double] = [:]

    /// Gives each window its `firstSeen`: a window number that was missing
    /// from one look and is back is another window to the daemon, which
    /// then won't act on an approval given for the one before.
    private func stamp(_ facts: inout AgentFacts) {
        let t = now()
        var next: [Int: Double] = [:]
        for i in facts.windows.indices {
            let first = seen[facts.windows[i].number] ?? t
            facts.windows[i].firstSeen = first
            next[facts.windows[i].number] = first
        }
        seen = next
    }

    /// Remembers what went out, and says what the daemon decides on when it
    /// changed: the windows it may ask for, the display, the keyboard.
    private func noted(_ facts: AgentFacts) {
        last = facts
        // Any app's menus are at the prompt's layer: only what the daemon
        // may ask for, or says why it doesn't, is worth a line.
        let told = facts.windows.filter {
            $0.bundle == OnePassword.bundle || $0.owner == "1Password" || $0.owner.map(PasswordDialog.owners.contains) == true
                || OnePassword.isPromptShaped($0)
        }
        var s = "windows [" + told.map { "\($0.owner ?? "?") \($0.summary) layer \($0.layer)" }.joined(separator: "; ") + "]"
        s += facts.display.map { ", display \(Int($0.w))×\(Int($0.h))" } ?? ", no display"
        s += ", input source \(facts.inputSource ?? "none") (\(facts.keyMap?.count ?? 0) characters)"
        if facts.capsLock { s += ", Caps Lock on" }
        if s != described {
            described = s
            log(s)
        }
    }

    private func connect() {
        guard now() >= nextConnect else { return }
        nextConnect = now() + reconnect
        guard let fd = try? Sockets.connectUnix(path: socket) else { return }
        // Only the root daemon gets to tell this agent what to bring to the front.
        if checkServerIsRoot, PeerCredentials.of(fd)?.uid != 0 {
            log("the socket isn't root's")
            close(fd)
            return
        }
        let c = LineConn(fd: fd, queue: queue)
        conn = c
        last = nil
        described = ""
        c.start(onLine: { [weak self] in self?.handle($0) }, onClose: { [weak self, weak c] in
            guard let self, self.conn === c else { return }
            self.conn = nil
            self.log("daemon connection closed")
        })
        c.send(LocalMessage(op: "agent"))
        let waiting = backlog
        backlog = []
        waiting.forEach { c.send(LocalMessage(op: "log", text: $0)) }
        log("connected to \(socket)")
    }

    private func handle(_ data: Data) {
        guard let m = try? JSONDecoder().decode(LocalMessage.self, from: data) else { return }
        switch m.op {
        case "refresh":
            let facts = collect()
            if conn?.send(LocalMessage(op: "facts", facts: facts, seq: m.seq)) == true { noted(facts) }
        case "activate":
            if let app = m.app { hooks.activate(app) }
        default:
            break
        }
    }
}

/// Keeps an app running (1Password, with the user's switch on): started
/// again a few seconds after it quit, at most every `startEvery` seconds,
/// and only the app whose signature checks out. That check reads the whole
/// app bundle and can take seconds, so it runs off the agent's queue: the
/// agent keeps answering the daemon meanwhile.
public final class KeepRunning {
    public struct Hooks {
        /// The user's switch.
        public var wanted: () -> Bool
        public var running: () -> Bool
        public var locate: () -> URL?
        /// The app at this URL is the one meant, by signature. Slow.
        public var verify: (URL) -> Bool
        public var start: (URL) -> Void

        public init(wanted: @escaping () -> Bool, running: @escaping () -> Bool, locate: @escaping () -> URL?,
                    verify: @escaping (URL) -> Bool, start: @escaping (URL) -> Void) {
            self.wanted = wanted; self.running = running; self.locate = locate; self.verify = verify; self.start = start
        }
    }

    let queue: DispatchQueue
    let work: DispatchQueue
    let checkEvery: TimeInterval
    let startEvery: TimeInterval
    let now: () -> TimeInterval
    let hooks: Hooks
    private var nextCheck: TimeInterval = 0
    private var lastTry: TimeInterval?
    private var verifying = false

    public init(queue: DispatchQueue = .main, work: DispatchQueue = .global(qos: .utility), checkEvery: TimeInterval = 5,
                startEvery: TimeInterval = 30, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                hooks: Hooks) {
        self.queue = queue; self.work = work; self.checkEvery = checkEvery; self.startEvery = startEvery
        self.now = now; self.hooks = hooks
    }

    /// On `queue`; comes back at once.
    public func tick() {
        let t = now()
        guard t >= nextCheck else { return }
        nextCheck = t + checkEvery
        guard !verifying, hooks.wanted(), !hooks.running(), lastTry.map({ t - $0 >= startEvery }) ?? true,
              let url = hooks.locate() else { return }
        lastTry = t
        verifying = true
        let hooks = self.hooks
        work.async { [weak self] in
            let ok = hooks.verify(url)
            self?.queue.async {
                guard let self else { return }
                self.verifying = false
                if ok, !hooks.running() { hooks.start(url) }
            }
        }
    }
}
