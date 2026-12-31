import Foundation
import JetKVMCore

protocol EngineProcessDelegate: AnyObject {
    /// Called on a background queue for every video access unit.
    func engine(_ engine: EngineProcess, didReceive header: AccessUnitHeader, data: Data)
    /// Called on the same queue for every audio packet (AudioPacketHeader
    /// and payload); must only hand it over.
    func engine(_ engine: EngineProcess, didReceiveAudio frame: Data)
    /// Called on the main queue.
    func engine(_ engine: EngineProcess, didUpdate snapshot: SessionSnapshot)
    func engine(_ engine: EngineProcess, didUpdateStats stats: [String: Any])
    func engine(_ engine: EngineProcess, didFinishCommand id: Int64, error: String?, invalid: String?)
    func engine(_ engine: EngineProcess, didReceiveSerial text: String)
    func engine(_ engine: EngineProcess, didUpdateUpload progress: UploadProgress)
    /// Clipboard sync (pkg/hostlink): the remote Mac's new clipboard, the
    /// sync's state ("connecting", "active", "error", "off") and a setup step.
    func engine(_ engine: EngineProcess, didReceiveClipboard items: [String: Data])
    func engine(_ engine: EngineProcess, didUpdateClipboardState state: String, message: String?)
    func engine(_ engine: EngineProcess, didReportClipboardSetup step: String)
    /// What the JetKVM says about AI agents: its event ("apiActivity",
    /// "apiAccessState") and the event's parameters.
    func engine(_ engine: EngineProcess, didReceiveAgentEvent method: String, params: [String: Any])
    func engineDidRestart(_ engine: EngineProcess, reason: String)
}

/// For a session that only makes calls.
extension EngineProcessDelegate {
    func engine(_ engine: EngineProcess, didReceive header: AccessUnitHeader, data: Data) {}
    func engine(_ engine: EngineProcess, didReceiveAudio frame: Data) {}
    func engine(_ engine: EngineProcess, didUpdateStats stats: [String: Any]) {}
    func engine(_ engine: EngineProcess, didFinishCommand id: Int64, error: String?, invalid: String?) {}
    func engine(_ engine: EngineProcess, didReceiveSerial text: String) {}
    func engine(_ engine: EngineProcess, didUpdateUpload progress: UploadProgress) {}
    func engine(_ engine: EngineProcess, didReceiveClipboard items: [String: Data]) {}
    func engine(_ engine: EngineProcess, didUpdateClipboardState state: String, message: String?) {}
    func engine(_ engine: EngineProcess, didReportClipboardSetup step: String) {}
    func engine(_ engine: EngineProcess, didReceiveAgentEvent method: String, params: [String: Any]) {}
    func engineDidRestart(_ engine: EngineProcess, reason: String) {}
}

struct EngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Runs and supervises the Go helper (`blitzkvm-engine`): one process per
/// device session. If it crashes, it is restarted with backoff and the last
/// connect command is replayed, so the window survives engine failures. On
/// iOS, which has no helper processes, the engine runs in the app
/// (cmd/blitzkvm-mobile), on a thread per session, over a socket pair.
final class EngineProcess {
    weak var delegate: EngineProcessDelegate?

    #if os(macOS)
    private let executableURL: URL
    private var process: Process?
    #else
    /// The app's end of the running engine's socket pair.
    private var process: FileHandle?
    #endif
    private let ioQueue = DispatchQueue(label: "jetkvm.engine.io", qos: .userInteractive)
    /// Guards process and stdinHandle, which writers on other threads use.
    private let writeLock = NSLock()
    private var stdinHandle: FileHandle?
    private var readHandles: [FileHandle] = []
    // Main-thread state.
    private var lastConnect: EngineCommand?
    /// The running clipboard sync, replayed after a restart like lastConnect.
    private var clipboardStart: EngineCommand?
    private var videoPaused = false
    private var stopped = false
    private var restartDelay: TimeInterval = 0.5
    private var nextCommandID: Int64 = 1
    private(set) var restarts = 0
    /// Awaited commands and RPCs by ID (main thread).
    private var waiting: [Int64: CheckedContinuation<Data?, Error>] = [:]

    #if os(macOS)
    init(executableURL: URL) {
        self.executableURL = executableURL
    }
    #endif

    deinit {
        stop()
    }

    #if os(macOS)
    /// Finds the helper next to the app binary (Contents/Helpers or
    /// Contents/MacOS), or at $BLITZKVM_ENGINE for development.
    static func locateHelper() -> URL? {
        if let path = ProcessInfo.processInfo.environment["BLITZKVM_ENGINE"], FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let bundle = Bundle.main.bundleURL
        let candidates = [
            bundle.appendingPathComponent("Contents/Helpers/blitzkvm-engine"),
            bundle.appendingPathComponent("Contents/MacOS/blitzkvm-engine"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("blitzkvm-engine"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    #endif

    func start() throws {
        stopped = false
        try launch()
    }

    func stop() {
        stopped = true
        writeLock.lock()
        #if os(macOS)
        let p = process
        #else
        // Ends both ways at once: the engine and the reader see it.
        if let process { shutdown(process.fileDescriptor, SHUT_RDWR) }
        #endif
        process = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        let handles = readHandles
        readHandles = []
        writeLock.unlock()
        // Readability handlers must be removed explicitly: at EOF Foundation
        // keeps calling them with empty data, spinning a CPU core.
        handles.forEach { $0.readabilityHandler = nil }
        #if os(macOS)
        p?.terminate()
        #endif
        // The termination handler ignores a process stopped on purpose, so
        // fail what is still awaited here (e.g. an upload when the window
        // closes).
        let abandoned = waiting
        waiting = [:]
        abandoned.values.forEach { $0.resume(throwing: EngineError(message: "the session was closed")) }
    }

    #if os(macOS)
    /// Terminates the helper as a crash would (used by the self-test).
    func simulateCrash() {
        writeLock.lock()
        let pid = process?.processIdentifier ?? 0
        writeLock.unlock()
        if pid > 0 { kill(pid, SIGKILL) }
    }

    private func launch() throws {
        let p = Process()
        p.executableURL = executableURL
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        // Each launch gets its own parser: a restarted helper starts a fresh
        // byte stream, and the old pipe's handler may still be draining.
        var parser = FrameParser()
        let queue = ioQueue
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil // EOF
                return
            }
            queue.sync {
                do {
                    let frames = try parser.feed(data)
                    self?.dispatch(frames)
                } catch {
                    AppLog.log("engine protocol error: \(error)")
                    handle.readabilityHandler = nil
                    p.terminate()
                }
            }
        }
        // The helper logs JSON lines (and Go crash output) to stderr.
        var pending = Data()
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                if !pending.isEmpty { AppLog.write(String(decoding: pending, as: UTF8.self), prefix: "[engine] ") }
                return
            }
            pending.append(data)
            // Only complete lines, so a line split across reads stays whole.
            guard let end = pending.lastIndex(of: UInt8(ascii: "\n")) else { return }
            let lines = pending[...end]
            pending = Data(pending[pending.index(after: end)...])
            AppLog.write(String(decoding: lines, as: UTF8.self), prefix: "[engine] ")
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.handleTermination(proc) }
        }
        try p.run()
        writeLock.lock()
        process = p
        stdinHandle = input.fileHandleForWriting
        readHandles = [output.fileHandleForReading, errors.fileHandleForReading]
        writeLock.unlock()
        // A new helper sends video until told otherwise.
        if videoPaused { send(command: EngineCommand(cmd: "setVideoPaused", paused: true)) }
    }

    #else
    private func launch() throws {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw EngineError(message: "the engine couldn't start (\(errno))") }
        for fd in fds {
            var on: Int32 = 1, size: Int32 = 1 << 20
            // A closed end is an error to handle, not a signal.
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        // Two descriptors for the app's end: the reader's stays valid until
        // it has seen the end, whenever stop() closes the writer's.
        let engineEnd = fds[1], reader = dup(fds[0])
        guard reader >= 0 else {
            close(fds[0]); close(fds[1])
            throw EngineError(message: "the engine couldn't start (\(errno))")
        }
        let handle = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        writeLock.lock()
        process = handle
        stdinHandle = handle
        writeLock.unlock()
        Self.thread("engine") { _ = BKEngineRun(engineEnd) }
        let queue = ioQueue
        Self.thread("engine reader") { [weak self] in
            var parser = FrameParser()
            var buffer = [UInt8](repeating: 0, count: 256 << 10)
            while true {
                let n = read(reader, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                let data = Data(buffer[0..<n])
                let ok = queue.sync { () -> Bool in
                    do {
                        self?.dispatch(try parser.feed(data))
                        return true
                    } catch {
                        AppLog.log("engine protocol error: \(error)")
                        return false
                    }
                }
                guard ok else { break }
            }
            shutdown(reader, SHUT_RDWR)
            close(reader)
            DispatchQueue.main.async { self?.handleTermination(handle) }
        }
        if videoPaused { send(command: EngineCommand(cmd: "setVideoPaused", paused: true)) }
    }

    private static func thread(_ name: String, _ body: @escaping () -> Void) {
        let thread = Thread(block: body)
        thread.name = "blitzkvm \(name)"
        thread.qualityOfService = .userInteractive
        thread.stackSize = 1 << 20
        thread.start()
    }
    #endif

    #if os(macOS)
    private typealias Running = Process
    private static func reason(_ p: Process) -> String {
        "engine \(p.processIdentifier) ended (\(p.terminationReason == .uncaughtSignal ? "signal" : "exit") \(p.terminationStatus))"
    }
    #else
    private typealias Running = FileHandle
    private static func reason(_ p: FileHandle) -> String { "the engine ended" }
    #endif

    private func handleTermination(_ proc: Running) {
        writeLock.lock()
        let isCurrent = process === proc
        if isCurrent {
            process = nil
            stdinHandle = nil
        }
        writeLock.unlock()
        guard isCurrent else { return }
        // Requests to the dead helper get no answer.
        let abandoned = waiting
        waiting = [:]
        abandoned.values.forEach { $0.resume(throwing: EngineError(message: "the engine restarted")) }
        guard !stopped else { return }
        restarts += 1
        let why = Self.reason(proc)
        AppLog.log("\(why); restarting")
        delegate?.engineDidRestart(self, reason: why)
        let delay = restartDelay
        restartDelay = min(restartDelay * 2, 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            do {
                try self.launch()
                if var connect = self.lastConnect {
                    connect.id = nil
                    self.send(command: connect)
                }
                if var clipboard = self.clipboardStart {
                    clipboard.id = nil
                    self.send(command: clipboard)
                }
            } catch {
                self.delegate?.engineDidRestart(self, reason: "relaunch failed: \(error)")
            }
        }
    }

    /// Runs on ioQueue.
    private func dispatch(_ frames: [(FrameType?, Data)]) {
        for (type, payload) in frames {
            switch type {
            case .accessUnit:
                if let (header, annexB) = AccessUnitHeader.parse(payload) {
                    delegate?.engine(self, didReceive: header, data: annexB)
                }
            case .audio:
                delegate?.engine(self, didReceiveAudio: payload)
            case .event:
                handleEvent(payload)
            case .commandDone, .rpcResult:
                // RPC results share the id/error shape, plus a result (which
                // some commands have too).
                if let result = try? JSONDecoder().decode(CommandResult.self, from: payload) {
                    let value = (try? JSONSerialization.jsonObject(with: payload) as? [String: Any])?["result"]
                    let resultData = value.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
                    DispatchQueue.main.async {
                        if let continuation = self.waiting.removeValue(forKey: result.id) {
                            if let error = result.error, !error.isEmpty {
                                continuation.resume(throwing: EngineError(message: error))
                            } else {
                                continuation.resume(returning: resultData)
                            }
                            return
                        }
                        self.delegate?.engine(self, didFinishCommand: result.id, error: result.error, invalid: result.invalid)
                    }
                }
            default:
                break
            }
        }
    }

    private func handleEvent(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "snapshot":
            guard let raw = object["snapshot"],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return }
            DispatchQueue.main.async {
                if snapshot.Phase == "connected" { self.restartDelay = 0.5 }
                self.delegate?.engine(self, didUpdate: snapshot)
            }
        case "serial":
            guard let text = object["text"] as? String else { return }
            DispatchQueue.main.async { self.delegate?.engine(self, didReceiveSerial: text) }
        case "uploadProgress":
            guard let raw = object["upload"],
                  let data = try? JSONSerialization.data(withJSONObject: raw),
                  let progress = try? JSONDecoder().decode(UploadProgress.self, from: data) else { return }
            DispatchQueue.main.async { self.delegate?.engine(self, didUpdateUpload: progress) }
        case "clipboard":
            guard let items = ClipboardPolicy.items(fromClip: object["clip"]) else { return }
            DispatchQueue.main.async { self.delegate?.engine(self, didReceiveClipboard: items) }
        case "clipboardState":
            let state = object["text"] as? String ?? "off"
            let message = object["message"] as? String
            DispatchQueue.main.async { self.delegate?.engine(self, didUpdateClipboardState: state, message: message) }
        case "clipboardSetup":
            guard let step = object["message"] as? String else { return }
            DispatchQueue.main.async { self.delegate?.engine(self, didReportClipboardSetup: step) }
        case "agent":
            guard let event = object["agent"] as? [String: Any], let method = event["method"] as? String else { return }
            let params = event["params"] as? [String: Any] ?? [:]
            DispatchQueue.main.async { self.delegate?.engine(self, didReceiveAgentEvent: method, params: params) }
        case "stats":
            // {"stats": {"stats": {...client stats...}, "engineDroppedUnits": n}}
            guard let wrapper = object["stats"] as? [String: Any] else { return }
            var flat = wrapper["stats"] as? [String: Any] ?? [:]
            flat["engineDroppedUnits"] = wrapper["engineDroppedUnits"]
            DispatchQueue.main.async { self.delegate?.engine(self, didUpdateStats: flat) }
        default:
            break
        }
    }

    // MARK: Sending

    /// Offers H.265: JetKVM then streams it (it picks H.265 whenever the
    /// offer contains it), and it measured sharper than H.264 at every bitrate
    /// on the device's encoder; every Apple-silicon Mac decodes it in
    /// hardware. The offer still lists H.264 for firmware without H.265.
    /// `--h264` (self-tests only) offers H.264 alone, for the emulator's live
    /// test pattern, which only its H.264 encoder can produce.
    static var offerH265 = true

    /// Settings › Connection: try a direct path to a device reached over the
    /// Tailscale it runs itself (the engine's pkg/client/direct.go).
    /// (`bool(forKey:)` also reads `-directPath NO` from the command line.)
    static var directPath: Bool {
        UserDefaults.standard.object(forKey: directPathKey) == nil || UserDefaults.standard.bool(forKey: directPathKey)
    }
    static let directPathKey = "directPath"

    /// `clientRefresh`: the window refreshes still pictures itself
    /// (StillRefresh) where the firmware offers it. `audio`: the device's
    /// audio comes along; `enableDeviceAudio`: the session may turn it on.
    /// `gateInput`: input reaches only the session that acceptInput named.
    @discardableResult
    func connect(baseURL: String, password: String?, deviceID: String?, certSHA256: String?, autoQuality: Bool, qualityLevel: String?,
                 clientRefresh: Bool, audio: Bool, enableDeviceAudio: Bool, gateInput: Bool = false) -> Int64 {
        let command = EngineCommand(cmd: "connect", baseURL: baseURL, password: password, deviceID: deviceID,
                                    certSHA256: certSHA256, offerH265: Self.offerH265, autoQuality: autoQuality,
                                    qualityLevel: autoQuality ? nil : qualityLevel, clientRefresh: clientRefresh,
                                    audio: audio, enableDeviceAudio: enableDeviceAudio,
                                    noDirectPath: Self.directPath ? nil : true, gateInput: gateInput ? true : nil)
        lastConnect = command
        return send(command: command)
    }

    /// Pins a device ID learned after connecting, so a restarted helper
    /// verifies it too (the running helper pins it itself).
    func pin(deviceID: String) {
        lastConnect?.deviceID = deviceID
    }

    /// Pins a certificate authority learned on first connect (see pin(deviceID:)).
    func pin(certSHA256: String) {
        lastConnect?.certSHA256 = certSHA256
    }

    /// Turns automatic quality on or off, also for a restarted helper.
    func setAutoQuality(_ on: Bool) {
        lastConnect?.autoQuality = on
        send(command: EngineCommand(cmd: "setAutoQuality", autoQuality: on))
    }

    /// Fixes the quality level (automatic off), also for a restarted helper.
    func setQualityLevel(_ name: String) {
        lastConnect?.autoQuality = false
        lastConnect?.qualityLevel = name
        send(command: EngineCommand(cmd: "setQualityLevel", qualityLevel: name))
    }

    /// Starts or stops the device's audio, also for a restarted helper.
    func setAudio(_ on: Bool) {
        lastConnect?.audio = on
        send(command: EngineCommand(cmd: "setAudio", audio: on))
    }

    /// Stops the helper sending video while none is shown (the window is
    /// hidden), also for a restarted helper; resumed, video restarts at a
    /// keyframe.
    func setVideoPaused(_ paused: Bool) {
        guard paused != videoPaused else { return }
        videoPaused = paused
        send(command: EngineCommand(cmd: "setVideoPaused", paused: paused))
    }

    /// Starts clipboard sync (params: pkg/engine's clipboardParams), also for
    /// a restarted helper; nil stops it.
    func setClipboardSync(_ params: JSONValue?) {
        if let params {
            let command = EngineCommand(cmd: "clipboardStart", params: params)
            clipboardStart = command
            send(command: command)
        } else if clipboardStart != nil {
            clipboardStart = nil
            send(command: EngineCommand(cmd: "clipboardStop"))
        }
    }

    /// Asks the device for a keyframe. Any thread; no reply.
    func requestKeyframe() {
        if let frame = try? EngineProtocol.command(EngineCommand(cmd: "requestKeyframe")) {
            write(frame)
        }
    }

    /// Sends a command and waits for its completion. Returns the RPC result
    /// (JSON) for "rpc" commands; throws the engine's or device's error.
    /// `assigned` receives the command's ID before it is sent (to match
    /// progress events). Main thread only.
    @MainActor @discardableResult
    func run(_ command: EngineCommand, assigned: ((Int64) -> Void)? = nil) async throws -> Data? {
        dispatchPrecondition(condition: .onQueue(.main))
        var command = command
        let id = nextCommandID
        nextCommandID += 1
        command.id = id
        assigned?(id)
        return try await withCheckedThrowingContinuation { continuation in
            writeLock.lock()
            let running = process != nil
            writeLock.unlock()
            guard running else {
                continuation.resume(throwing: EngineError(message: "the engine is not running"))
                return
            }
            waiting[id] = continuation
            send(command: command)
        }
    }

    /// Calls a device JSON-RPC method and decodes its result.
    @MainActor
    func call<T: Decodable>(_ method: String, params: JSONValue? = nil, as type: T.Type) async throws -> T {
        let data = try await run(EngineCommand(cmd: "rpc", method: method, params: params)) ?? Data("null".utf8)
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Calls a device JSON-RPC method that returns nothing of interest.
    @MainActor
    func call(_ method: String, params: JSONValue? = nil) async throws {
        try await run(EngineCommand(cmd: "rpc", method: method, params: params))
    }


    @discardableResult
    func send(command: EngineCommand) -> Int64 {
        var command = command
        if command.id == nil {
            command.id = nextCommandID
            nextCommandID += 1
        }
        if let frame = try? EngineProtocol.command(command) {
            write(frame)
        }
        return command.id ?? 0
    }

    func write(_ frame: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard let handle = stdinHandle else { return }
        do {
            try handle.write(contentsOf: frame)
        } catch {
            // Broken pipe: the termination handler restarts the helper.
        }
    }
}
