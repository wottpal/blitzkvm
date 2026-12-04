import Foundation
import os

/// One log line to stderr (launchd writes the daemon's to a file) and to the
/// unified log (`log stream --predicate 'subsystem == "xyz.scio.blitzkvm.remote"'`).
/// Never log secrets: the daemon doesn't have them anyway.
public enum Log {
    static let logger = Logger(subsystem: "xyz.scio.blitzkvm.remote", category: "remote")
    private static let lock = NSLock()
    /// Tests turn stderr off.
    public static var toStderr = true
    private static var _sink: ((String) -> Void)?
    /// Every line also goes here (tests read what was logged).
    public static var sink: ((String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _sink }
        set { lock.lock(); _sink = newValue; lock.unlock() }
    }

    /// launchd's log file (stderr): root's alone, and emptied at start once
    /// it grew past 5 MB.
    public static func boundStderr() {
        var st = stat()
        guard fstat(2, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        _ = fchmod(2, 0o600)
        if st.st_size > 5 << 20 { _ = ftruncate(2, 0) }
    }

    public static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        sink?(message)
        guard toStderr else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        lock.lock()
        FileHandle.standardError.write(Data(line.utf8))
        lock.unlock()
    }
}

/// A log file the daemon writes itself (the agent's lines: the agent runs
/// as the user and can't write next to the daemon's log). Its owner's
/// alone, and emptied once it grew past `maxBytes`. Lines are dropped
/// beyond `burst` in `window` seconds, so a busy agent can't fill the disk.
public final class LogFile {
    let url: URL
    let maxBytes: Int
    let burst: Int
    let window: TimeInterval
    private var fd: Int32 = -1
    private var recent: [TimeInterval] = []
    private var dropped = 0

    public init(url: URL, maxBytes: Int = 5 << 20, burst: Int = 60, window: TimeInterval = 10) {
        self.url = url; self.maxBytes = maxBytes; self.burst = burst; self.window = window
    }

    deinit { if fd >= 0 { close(fd) } }

    /// Appends a line, with the time; `now` on a clock that goes forward.
    public func write(_ line: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        recent.removeAll { now - $0 >= window }
        guard recent.count < burst else {
            dropped += 1
            return
        }
        recent.append(now)
        if fd < 0 {
            // No symlink: a log in a directory someone else can write to
            // mustn't lead root elsewhere.
            fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return }
            _ = fchmod(fd, 0o600)
        }
        var st = stat()
        if fstat(fd, &st) == 0, st.st_size > maxBytes { _ = ftruncate(fd, 0) }
        var text = "\(ISO8601DateFormatter().string(from: Date())) \(line)\n"
        if dropped > 0 {
            text = "\(ISO8601DateFormatter().string(from: Date())) (\(dropped) lines dropped: too many at once)\n" + text
            dropped = 0
        }
        let data = Data(text.utf8)
        data.withUnsafeBytes { raw in _ = Darwin.write(fd, raw.baseAddress, raw.count) }
    }
}
