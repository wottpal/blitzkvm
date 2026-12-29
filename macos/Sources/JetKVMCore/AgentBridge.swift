import Foundation

/// The MCP server that BlitzKVM runs for an agent (`BlitzKVM mcp`): it
/// offers the tools of the connection's JetKVMs and passes each call on to
/// the JetKVM it names. The app needn't run; the bridge reads its files for
/// every call, so what the person changes there counts at once.
public actor AgentBridge {
    /// Where the bridge gets the app's data; tests have their own.
    public struct Source: Sendable {
        public var access: @Sendable () throws -> AgentAccessList
        public var devices: @Sendable () -> [Device]
        /// A token's secret, by AgentGrant.account.
        public var secret: @Sendable (String) -> String?
        public var network: AgentRoute.Network
        public var http: any AgentHTTP

        public init(access: @escaping @Sendable () throws -> AgentAccessList, devices: @escaping @Sendable () -> [Device],
                    secret: @escaping @Sendable (String) -> String?, network: AgentRoute.Network = .system,
                    http: any AgentHTTP = AgentURLSession()) {
            self.access = access
            self.devices = devices
            self.secret = secret
            self.network = network
            self.http = http
        }
    }

    /// Something the agent should read, as a failed tool call.
    struct Problem: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    public static let probeTimeout: TimeInterval = 3
    /// More than any tool takes (30 s of key presses and a screenshot).
    static let callTimeout: TimeInterval = 90
    /// How long a less preferred route waits for a better one.
    static let preferenceWindow: Duration = .milliseconds(300)
    /// A route that just worked is used again without another probe.
    static let routeLifetime: TimeInterval = 20

    private let connectionName: String
    private let source: Source
    /// The last good route, for the addresses it came from.
    private struct KnownRoute {
        let route: AgentRoute
        let addresses: [String]
        let pin: String?
        /// The firmware has /api/proof, and with it stops typing when the
        /// request ends.
        let stopsTyping: Bool
        var at: Date
    }
    private var routes: [String: KnownRoute] = [:]
    /// By device and token: another role has other tools.
    private var toolLists: [String: [[String: Any]]] = [:]
    /// The last input to each computer, by device ID.
    private var lanes: [String: Task<Void, Never>] = [:]

    /// A place in the line of input to one computer.
    struct Turn: Sendable {
        /// The computer the call meant when it came, or why it meant none.
        let target: Result<Target, Problem>
        let previous: Task<Void, Never>?
        let done: AsyncStream<Void>.Continuation
    }

    public init(connection: String, source: Source) {
        connectionName = connection
        self.source = source
    }

    // MARK: The connection

    struct Target: Sendable {
        let connectionID: String
        let device: Device
        let id: String
        /// Unique among the connection's JetKVMs.
        let name: String
        let role: AgentRole
    }

    private struct Setup {
        let list: AgentAccessList
        let connection: AgentConnection
        let targets: [Target]
    }

    private func setup() throws -> Setup {
        let list: AgentAccessList
        do {
            list = try source.access()
        } catch {
            throw Problem("BlitzKVM's agent settings can't be read: \(error.localizedDescription)")
        }
        guard let connection = list.connection(named: connectionName) else {
            throw Problem("BlitzKVM has no agent connection named \"\(connectionName)\". A person must create it in BlitzKVM › Settings › Agents.")
        }
        var targets: [Target] = []
        for device in source.devices() {
            guard let id = device.deviceID, let role = connection.role(on: id), !targets.contains(where: { $0.id == id }) else { continue }
            let name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
            targets.append(Target(connectionID: connection.id, device: device, id: id, name: name.isEmpty ? id : name, role: role))
        }
        // Two with one name: the ID tells them apart.
        let names = Dictionary(grouping: targets, by: { $0.name.lowercased() })
        targets = targets.map { target in
            guard names[target.name.lowercased()]!.count > 1 else { return target }
            return Target(connectionID: connection.id, device: target.device, id: target.id, name: "\(target.name) (\(target.id))", role: target.role)
        }
        return Setup(list: list, connection: connection, targets: targets)
    }

    private func target(_ argument: Any?, in setup: Setup) throws -> Target {
        let names = setup.targets.map { "\"\($0.name)\"" }.joined(separator: ", ")
        guard !setup.targets.isEmpty else {
            throw Problem("The connection \"\(connectionName)\" has no computers. A person can add them in BlitzKVM › Settings › Agents.")
        }
        guard let argument else {
            if setup.connection.isSingleDevice { return setup.targets[0] }
            throw Problem("Say which computer you mean, in device: \(names).")
        }
        guard let name = argument as? String else { throw Problem("device must be a name: \(names).") }
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Exactly: a near miss could be the wrong computer.
        let found = setup.targets.filter { $0.name.lowercased() == wanted || $0.id.lowercased() == wanted }
        guard found.count == 1 else {
            throw Problem(found.isEmpty ? "There is no computer \"\(name)\". The computers: \(names)." : "\"\(name)\" could mean more than one computer. The computers: \(names).")
        }
        return found[0]
    }

    // MARK: Server

    public func instructions() -> String {
        let setup = try? setup()
        return AgentTools.instructions(for: setup?.connection, devices: setup?.targets.map(\.name) ?? [])
    }

    public func tools() -> [[String: Any]] {
        AgentTools.list(for: try? setup().connection)
    }

    /// Takes the next place in line for input, so that calls to one computer
    /// run in the order they came, however long each takes to start. nil for
    /// what only looks.
    func turn(for name: String, arguments: [String: Any]) -> Turn? {
        guard !AgentTools.readOnly.contains(name), AgentTools.tool(name) != nil else { return nil }
        let (stream, done) = AsyncStream<Void>.makeStream()
        let target: Target
        do {
            target = try self.target(arguments[AgentTools.deviceArgument], in: setup())
        } catch {
            return Turn(target: .failure(error as? Problem ?? Problem(error.localizedDescription)), previous: nil, done: done)
        }
        let previous = lanes[target.id]
        lanes[target.id] = Task { for await _ in stream {} }
        return Turn(target: .success(target), previous: previous, done: done)
    }

    /// Runs a tool. Every failure is a result the agent can read.
    public func call(_ name: String, arguments: [String: Any]) async throws -> [String: Any] {
        try await call(name, arguments: arguments, turn: turn(for: name, arguments: arguments))
    }

    func call(_ name: String, arguments: [String: Any], turn: Turn?) async throws -> [String: Any] {
        defer { turn?.done.finish() }
        await turn?.previous?.value
        try Task.checkCancellation()
        do {
            let setup = try setup()
            if name == AgentTools.listDevices { return try await listDevices(setup) }
            guard let tool = AgentTools.tool(name) else { throw Problem("Unknown tool: \(name)") }
            let meant = try turn?.target.get()
            let target = try target(arguments[AgentTools.deviceArgument], in: setup)
            // The person changed something while this waited for its turn.
            if let meant, meant.id != target.id || meant.connectionID != target.connectionID {
                throw Problem("The computers changed before \(name) could run, so nothing was sent. Call list_devices, then try again.")
            }
            var result: [String: Any]
            do {
                result = try await run(tool, arguments: arguments.filter { $0.key != AgentTools.deviceArgument }, on: target)
            } catch let problem as Problem where !setup.connection.isSingleDevice {
                throw Problem("\(target.name): \(problem.text)")
            }
            if !setup.connection.isSingleDevice {
                let label: [String: Any] = ["type": "text", "text": "Computer: \(target.name)"]
                result["content"] = [label] + (result["content"] as? [Any] ?? [])
            }
            return result
        } catch let problem as Problem {
            return ["content": [["type": "text", "text": problem.text]], "isError": true]
        }
    }

    private func listDevices(_ setup: Setup) async throws -> [String: Any] {
        let entries = try await withThrowingTaskGroup(of: (Int, [String: Any]).self) { group in
            for (index, target) in setup.targets.enumerated() {
                group.addTask {
                    var entry: [String: Any] = ["name": target.name, "role": target.role.rawValue]
                    do {
                        let access = try await self.access(to: target)
                        let route = try await self.route(to: target, access: access).route
                        _ = try await self.deviceTools(target, access: access, route: route, fresh: true)
                        entry["ready"] = true
                        entry["through"] = route.kind.rawValue
                    } catch let problem as Problem {
                        entry["ready"] = false
                        entry["problem"] = problem.text
                    }
                    return (index, entry)
                }
            }
            var entries: [(Int, [String: Any])] = []
            for try await entry in group { entries.append(entry) }
            return entries.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let data = try JSONSerialization.data(withJSONObject: ["devices": entries], options: [.sortedKeys, .withoutEscapingSlashes])
        return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
    }

    // MARK: A call

    private struct Access: Sendable {
        /// As the library has it now.
        let device: Device
        let tokenID: String
        let secret: String
        let role: AgentRole
    }

    /// The token for a JetKVM and what it may do now. Read again right
    /// before each call: rights taken away count at once.
    private func access(to target: Target) throws -> Access {
        let setup = try setup()
        guard setup.connection.id == target.connectionID, let now = setup.targets.first(where: { $0.id == target.id }) else {
            throw Problem("A person took this computer away from the connection \"\(connectionName)\".")
        }
        guard let grant = setup.list.grant(connection: setup.connection.id, device: target.id), let role = setup.list.allowedRole(grant) else {
            throw Problem("BlitzKVM hasn't set up this computer's JetKVM for agents yet. A person must connect to it in BlitzKVM once, or finish the setup in BlitzKVM › Settings › Agents.")
        }
        guard grant.revokedElsewhere != true else {
            throw Problem("Someone revoked this connection's token on the JetKVM. A person can create a new one in BlitzKVM › Settings › Agents.")
        }
        guard let secret = source.secret(grant.account) else {
            throw Problem("BlitzKVM can't read this JetKVM's token from the Keychain. A person must unlock this Mac, or set the connection up again in BlitzKVM › Settings › Agents.")
        }
        return Access(device: now.device, tokenID: grant.tokenID, secret: secret, role: role)
    }

    private func run(_ tool: AgentTools.Tool, arguments: [String: Any], on target: Target) async throws -> [String: Any] {
        let repeatable = AgentTools.readOnly.contains(tool.name)
        let body = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool.name, "arguments": arguments],
        ] as [String: Any])
        var attempts = 0
        while true {
            attempts += 1
            let access = try allowed(tool, on: target)
            let known = try await route(to: target, access: access), route = known.route
            if let problem = AgentTools.problem(calling: tool.name, arguments: arguments, on: target.name,
                                                tools: try await deviceTools(target, access: access, route: route, fresh: false)) {
                throw Problem(problem)
            }
            do {
                try await confirm(route, access: access)
                // The person may have changed something meanwhile. Nothing
                // waits between here and the request.
                guard Self.same(try allowed(tool, on: target), access) else { throw AgentHTTPError.notSent("its settings changed") }
                try Task.checkCancellation()
                // Where the JetKVM goes on after the request ends (a drag,
                // and typing on older firmware), the request goes on too,
                // and the next input waits for it.
                let stops = repeatable || arguments["seconds"] != nil || (known.stopsTyping && AgentTools.typing.contains(tool.name))
                let answer = try await post(route, body: body, token: access.secret, stopsWithCaller: stops)
                routes[target.id]?.at = Date()
                return try result(of: answer)
            } catch let error as AgentHTTPError {
                routes[target.id] = nil
                switch error {
                case .notSent where attempts < 3, .lost where repeatable && attempts < 3:
                    continue
                case .notSent(let why):
                    throw Problem("The JetKVM can't be reached: \(why)")
                case .lost(let why):
                    throw Problem(repeatable ? "The connection to the JetKVM broke: \(why)"
                        : "The connection to the JetKVM broke during \(tool.name), which may have been carried out in full, in part or not at all (\(why)). It was not sent again. Take a screenshot to see the state before you go on.")
                }
            }
        }
    }

    private func post(_ route: AgentRoute, body: Data, token: String, stopsWithCaller: Bool) async throws -> (status: Int, body: Data) {
        let http = source.http, url = route.base.appendingPathComponent("api/mcp")
        if stopsWithCaller { return try await http.post(url, body: body, token: token, pin: route.pin, timeout: Self.callTimeout) }
        return try await Task { try await http.post(url, body: body, token: token, pin: route.pin, timeout: Self.callTimeout) }.value
    }

    /// Nothing that decides where a token goes has changed.
    private static func same(_ a: Access, _ b: Access) -> Bool {
        a.tokenID == b.tokenID && a.device.addresses == b.device.addresses && a.device.certificateSHA256 == b.device.certificateSHA256
    }

    /// The token for a tool, if the connection may use it there now.
    private func allowed(_ tool: AgentTools.Tool, on target: Target) throws -> Access {
        let access = try access(to: target)
        guard tool.role <= access.role else {
            throw Problem("This connection may only \(access.role == .view ? "see the screen" : "operate the computer") here: \(tool.name) needs the role \(tool.role.rawValue). A person can change it in BlitzKVM › Settings › Agents.")
        }
        return access
    }

    /// Right before each request with the token: a route that was good a
    /// moment ago may lead elsewhere now (another network, Tailscale off).
    private func confirm(_ route: AgentRoute, access: Access) async throws {
        switch route.kind {
        case .https: return // the certificate is checked with the request
        case .tailnet:
            guard AgentRoute.tailscaleIsOn(source.network.tunnelAddresses()) else { throw AgentHTTPError.notSent("Tailscale is off") }
        case .lan:
            guard case .good = await Self.probe(route, access: access, http: source.http) else { throw AgentHTTPError.notSent("the JetKVM is no longer at this address") }
        }
    }

    /// The JSON-RPC result, or what went wrong in words.
    private func result(of answer: (status: Int, body: Data)) throws -> [String: Any] {
        let object = (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any]
        let message = (object?["error"] as? [String: Any])?["message"] as? String
        switch answer.status {
        case 401:
            throw Problem("The JetKVM no longer accepts this connection's token. A person can create a new one in BlitzKVM › Settings › Agents.")
        case 403:
            throw Problem("Agent access is off on this JetKVM. A person can turn it on in BlitzKVM, in the device's settings.")
        default:
            if let result = object?["result"] as? [String: Any], answer.status == 200 { return result }
            throw Problem(message ?? "The JetKVM answered with an error (HTTP \(answer.status)).")
        }
    }

    /// The JetKVM's own tools: what its firmware knows.
    private func deviceTools(_ target: Target, access: Access, route: AgentRoute, fresh: Bool) async throws -> [[String: Any]] {
        let key = "\(target.id)/\(access.tokenID)"
        if !fresh, let known = toolLists[key] { return known }
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#.utf8)
        do {
            try await confirm(route, access: access)
            guard Self.same(try self.access(to: target), access) else { throw AgentHTTPError.notSent("its settings changed") }
            let answer = try await source.http.post(route.base.appendingPathComponent("api/mcp"), body: body, token: access.secret,
                                                    pin: route.pin, timeout: 15)
            let tools = try result(of: answer)["tools"] as? [[String: Any]] ?? []
            toolLists[key] = tools
            return tools
        } catch let error as AgentHTTPError {
            routes[target.id] = nil
            throw Problem("The JetKVM can't be reached: \(error.reason)")
        }
    }

    // MARK: Route

    private func route(to target: Target, access: Access) async throws -> KnownRoute {
        let device = access.device
        if let known = routes[target.id], known.addresses == device.addresses, known.pin == device.certificateSHA256,
           Date().timeIntervalSince(known.at) < Self.routeLifetime { return known }
        let candidates = AgentRoute.routes(for: device, network: source.network)
        let http = source.http
        let found = await withTaskGroup(of: (Int, Probe)?.self) { group in
            for (index, candidate) in candidates.enumerated() {
                group.addTask { (index, await Self.probe(candidate, access: access, http: http)) }
            }
            var good: (index: Int, stopsTyping: Bool)?
            var unproven = false
            var windowOpen = false
            while let next = await group.next() {
                guard let (index, probe) = next else { break } // the window closed
                switch probe {
                case .good(let stopsTyping):
                    if index <= good?.index ?? index { good = (index, stopsTyping) }
                    if index == 0 { group.cancelAll(); return (good, unproven) }
                    if !windowOpen {
                        windowOpen = true
                        group.addTask { try? await Task.sleep(for: Self.preferenceWindow); return nil }
                    }
                case .unproven: unproven = true
                case .silent: break
                }
            }
            group.cancelAll()
            return (good, unproven)
        }
        try Task.checkCancellation()
        if let good = found.0 {
            let known = KnownRoute(route: candidates[good.index], addresses: device.addresses, pin: device.certificateSHA256,
                                   stopsTyping: good.stopsTyping, at: Date())
            routes[target.id] = known
            return known
        }
        let hasTailnet = device.addresses.contains { $0.lowercased().contains(".ts.net") || AgentRoute.isTailnet($0) }
        if found.1 {
            throw Problem("Something answers at this JetKVM's local address, but it can't prove that it is this JetKVM, so BlitzKVM sent it no token. Its firmware may be too old for that, its agent access may be off, or it is another device. "
                + (hasTailnet ? "Turn on Tailscale on this Mac, or check" : "Check") + " the JetKVM in BlitzKVM.")
        }
        throw Problem("The JetKVM doesn't answer. It may be off, or this Mac is on another network"
            + (hasTailnet ? " with Tailscale off." : "."))
    }

    private enum Probe: Equatable { case good(stopsTyping: Bool), unproven, silent }

    /// Whether the JetKVM is at a route. Sends no secret.
    private static func probe(_ route: AgentRoute, access: Access, http: any AgentHTTP) async -> Probe {
        var nonce = Data(count: 32)
        let made = nonce.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard made == errSecSuccess else { return .silent }
        let hex = nonce.map { String(format: "%02x", $0) }.joined()
        let body = Data(#"{"token":"\#(access.tokenID)","nonce":"\#(hex)"}"#.utf8)
        guard let answer = try? await http.post(route.base.appendingPathComponent("api/proof"), body: body, token: nil, pin: route.pin,
                                                timeout: probeTimeout) else { return .silent }
        // Through Tailscale or a pinned certificate, any answer will do:
        // older firmware has no proof.
        guard route.kind == .lan else { return .good(stopsTyping: answer.status != 404) }
        // Off or revoked: it says so without a proof, and must not get the
        // token either.
        guard let proof = ((try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any])?["proof"] as? String,
              proof == AgentRoute.proof(token: access.secret, id: access.tokenID, nonce: nonce) else { return .unproven }
        return .good(stopsTyping: true)
    }
}

extension AgentHTTPError {
    var reason: String {
        switch self {
        case .notSent(let why), .lost(let why): why
        }
    }
}
