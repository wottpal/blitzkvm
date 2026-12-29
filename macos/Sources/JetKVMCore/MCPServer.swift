import Foundation

/// The Model Context Protocol over standard input and output, one JSON-RPC
/// message per line: the versions with an initialize handshake, and 2026-07-28,
/// where every request says its version by itself.
public final class MCPServer: @unchecked Sendable {
    static let modernVersion = "2026-07-28"
    /// Not 2025-03-26, the only one with batches: its clients get the one
    /// before, which they know too.
    static let handshakeVersions = ["2025-11-25", "2025-06-18", "2024-11-05"]
    private static let metaVersion = "io.modelcontextprotocol/protocolVersion"
    private static let metaCapabilities = "io.modelcontextprotocol/clientCapabilities"

    private let bridge: AgentBridge
    private let info: [String: Any]
    private let write: @Sendable (Data) -> Void
    private let lock = NSLock()
    /// Requests that run, by their ID as JSON.
    private var running: [String: Task<Void, Never>] = [:]
    private var closed = false
    private let lines: AsyncStream<Data>.Continuation
    private var reader: Task<Void, Never>?

    /// `write` gets one message at a time, without the newline.
    public init(bridge: AgentBridge, version: String, write: @escaping @Sendable (Data) -> Void) {
        self.bridge = bridge
        self.write = write
        info = ["name": "blitzkvm", "title": "BlitzKVM", "version": version]
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        lines = continuation
        reader = Task { [weak self] in
            for await line in stream { await self?.handle(line) }
        }
    }

    /// Takes a line from the client; messages are handled in order.
    public func receive(_ line: Data) { lines.yield(line) }

    /// The client is gone: nobody waits for what still runs, and its input
    /// has to stop.
    public func close() {
        lines.finish()
        reader?.cancel()
        lock.withLock { () -> [Task<Void, Never>] in
            closed = true
            return Array(running.values)
        }.forEach { $0.cancel() }
    }

    private func handle(_ line: Data) async {
        guard line.contains(where: { $0 != 0x20 && $0 != 0x0D && $0 != 0x09 }) else { return }
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            return fail(NSNull(), -32700, "Send one JSON-RPC 2.0 message per line.")
        }
        let params = message["params"] as? [String: Any] ?? [:]
        guard message["jsonrpc"] as? String == "2.0" else { return fail(NSNull(), -32600, "Send JSON-RPC 2.0 messages.") }
        guard let method = message["method"] as? String else {
            // A response: this server asks nothing.
            if message["result"] == nil, message["error"] == nil { fail(message["id"] ?? NSNull(), -32600, "A request needs a method.") }
            return
        }
        guard let id = message["id"], !(id is NSNull) else {
            if method == "notifications/cancelled", let request = params["requestId"] {
                lock.withLock { running[Self.key(request)] }?.cancel()
            }
            return
        }
        guard id is String || (id is NSNumber && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID()) else { return fail(NSNull(), -32600, "The id must be a string or a number.") }

        // Only the stateless version has server/discover.
        let version = (params["_meta"] as? [String: Any])?[Self.metaVersion]
        let modern = version != nil || method == "server/discover"
        if modern {
            guard let version else { return fail(id, -32602, "_meta needs \(Self.metaVersion).") }
            guard version as? String == Self.modernVersion else {
                return fail(id, -32022, "Unsupported protocol version", data: ["supported": [Self.modernVersion], "requested": version])
            }
            guard (params["_meta"] as? [String: Any])?[Self.metaCapabilities] is [String: Any] else {
                return fail(id, -32602, "_meta needs \(Self.metaCapabilities).")
            }
        }
        switch method {
        case "server/discover":
            reply(id, ["supportedVersions": [Self.modernVersion], "capabilities": ["tools": [String: Any]()],
                       "instructions": await bridge.instructions(), "ttlMs": 0, "cacheScope": "private"], modern: true)
        case "initialize" where !modern:
            let asked = params["protocolVersion"] as? String ?? ""
            let version = Self.handshakeVersions.contains(asked) ? asked : asked == "2025-03-26" ? "2024-11-05" : Self.handshakeVersions[0]
            reply(id, ["protocolVersion": version,
                       "capabilities": ["tools": [String: Any]()], "serverInfo": info,
                       "instructions": await bridge.instructions()], modern: false)
        case "ping" where !modern:
            reply(id, [:], modern: false)
        case "tools/list":
            var result: [String: Any] = ["tools": await bridge.tools()]
            if modern { (result["ttlMs"], result["cacheScope"]) = (0, "private") }
            reply(id, result, modern: modern)
        case "tools/call":
            guard let name = params["name"] as? String else { return fail(id, -32602, "tools/call needs a name.") }
            guard params["arguments"] == nil || params["arguments"] is [String: Any] else { return fail(id, -32602, "arguments must be an object.") }
            await call(id, name: name, arguments: params["arguments"] as? [String: Any] ?? [:], modern: modern)
        default:
            fail(id, -32601, "Method not found: \(method)")
        }
    }

    private func call(_ id: Any, name: String, arguments: [String: Any], modern: Bool) async {
        let key = Self.key(id)
        guard lock.withLock({ running[key] }) == nil else { return fail(id, -32600, "A request with this id is still running.") }
        // Before the next line is read, so input keeps its order.
        let turn = await bridge.turn(for: name, arguments: arguments)
        // Holds the task back until it is in `running`.
        let (start, go) = AsyncStream<Void>.makeStream()
        let task = Task { [self] in
            for await _ in start {}
            let result = try? await bridge.call(name, arguments: arguments, turn: turn)
            let cancelled = Task.isCancelled
            lock.withLock { running[key] = nil }
            // A cancelled request gets no answer.
            if let result, !cancelled { reply(id, result, modern: modern) }
        }
        let late = lock.withLock { () -> Bool in
            running[key] = task
            return closed
        }
        // Read before the client left, but not started: it must not.
        if late { task.cancel() }
        go.finish()
    }

    // MARK: Answers

    private func reply(_ id: Any, _ result: [String: Any], modern: Bool) {
        var result = result
        if modern {
            result["resultType"] = "complete"
            result["_meta"] = (result["_meta"] as? [String: Any] ?? [:]).merging(["io.modelcontextprotocol/serverInfo": info]) { $1 }
        }
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func fail(_ id: Any, _ code: Int, _ message: String, data: [String: Any]? = nil) {
        var error: [String: Any] = ["code": code, "message": message]
        if let data { error["data"] = data }
        send(["jsonrpc": "2.0", "id": id, "error": error])
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        lock.withLock { write(data) }
    }

    /// 1 and "1" are different IDs.
    private static func key(_ id: Any) -> String {
        id is String ? "s\(id)" : "n\(id)"
    }
}
