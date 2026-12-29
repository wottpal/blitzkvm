import Darwin
import XCTest
@testable import JetKVMCore

/// JetKVMs as the bridge sees them over HTTP. Each host has a token; what
/// arrives is recorded.
private final class FakeJetKVMs: AgentHTTP, @unchecked Sendable {
    struct Host {
        var token = "secret"
        var tokenID = "t"
        var proves = true
        var tools = AgentTools.catalog.map(\.object)
        /// Fails the next calls of a tool, in order.
        var failures: [AgentHTTPError] = []
        var status = 200
        var delay: Duration = .zero
    }

    struct Request: Equatable {
        var host: String
        var path: String
        var token: String?
        var tool: String?
        var arguments: [String: String] = [:]
    }

    private let lock = NSLock()
    private var hosts: [String: Host]
    private var log: [Request] = []

    init(_ hosts: [String: Host]) { self.hosts = hosts }

    var requests: [Request] { lock.withLock { log } }
    var calls: [Request] { requests.filter { $0.tool != nil } }
    func change(_ host: String, _ edit: (inout Host) -> Void) { lock.withLock { edit(&hosts[host]!) } }

    func post(_ url: URL, body: Data, token: String?, pin: String?, timeout: TimeInterval) async throws -> (status: Int, body: Data) {
        let name = url.host()!
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let params = object["params"] as? [String: Any]
        let tool = object["method"] as? String == "tools/call" ? params?["name"] as? String : nil
        let found: Host? = lock.withLock { hosts[name] }
        guard let host = found else { throw AgentHTTPError.notSent("no such host") }
        if tool != nil, host.delay > .zero { try await Task.sleep(for: host.delay) }
        let failure: AgentHTTPError? = lock.withLock {
            log.append(Request(host: name, path: url.path(), token: token, tool: tool,
                               arguments: (params?["arguments"] as? [String: Any] ?? [:]).mapValues { "\($0)" }))
            return tool != nil && !hosts[name]!.failures.isEmpty ? hosts[name]!.failures.removeFirst() : nil
        }
        if let failure { throw failure }
        func answer(_ object: [String: Any], _ status: Int = 200) throws -> (status: Int, body: Data) {
            (status, try JSONSerialization.data(withJSONObject: object))
        }
        if url.path() == "/api/proof" {
            guard host.proves else { return try answer([:], 404) }
            guard object["token"] as? String == host.tokenID else { return try answer([:], 401) }
            let nonce = stride(from: 0, to: 64, by: 2).map { i -> UInt8 in
                let text = object["nonce"] as! String
                let start = text.index(text.startIndex, offsetBy: i)
                return UInt8(text[start..<text.index(start, offsetBy: 2)], radix: 16)!
            }
            return try answer(["proof": AgentRoute.proof(token: host.token, id: host.tokenID, nonce: Data(nonce))])
        }
        guard token == host.token else { return try answer(["error": ["message": "no"]], 401) }
        guard host.status == 200 else { return try answer(["error": ["message": "off"]], host.status) }
        if object["method"] as? String == "tools/list" { return try answer(["result": ["tools": host.tools]]) }
        return try answer(["result": ["content": [["type": "text", "text": "\(name) did \(tool!)"]]]])
    }
}

/// The app's files, changeable while the bridge runs.
private final class FakeApp: @unchecked Sendable {
    private let lock = NSLock()
    private var _list: AgentAccessList
    private var _secrets: [String: String]
    var devices: [Device]
    var tunnel = ["100.100.1.1", "fd7a:115c:a1e0::9"]

    var list: AgentAccessList {
        get { lock.withLock { _list } }
        set { lock.withLock { _list = newValue } }
    }
    var secrets: [String: String] {
        get { lock.withLock { _secrets } }
        set { lock.withLock { _secrets = newValue } }
    }

    init(_ connection: AgentConnection, devices: [(id: String, name: String, addresses: [String])], role: AgentRole = .control) {
        self.devices = devices.map { Device(name: $0.name, addresses: $0.addresses, deviceID: $0.id) }
        var list = AgentAccessList(connections: [connection])
        var secrets: [String: String] = [:]
        for device in devices {
            let grant = AgentGrant(connectionID: connection.id, deviceID: device.id, tokenID: "t", role: role)
            list.add(grant)
            secrets[grant.account] = "secret"
        }
        _list = list
        _secrets = secrets
    }

    /// Runs when the bridge looks for tunnels: in the middle of a call.
    var midway: (() -> Void)?

    func bridge(_ http: any AgentHTTP, connection: String = "blitzkvm") -> AgentBridge {
        AgentBridge(connection: connection, source: AgentBridge.Source(
            access: { self.list }, devices: { self.devices }, secret: { self.secrets[$0] },
            network: AgentRoute.Network(tunnelAddresses: { self.midway?(); return self.tunnel }, resolve: { ["mini.x.ts.net": ["100.64.0.10"], "evil.x.ts.net": ["203.0.113.5"]][$0] ?? [] }),
            http: http))
    }
}

private func text(_ result: [String: Any]) -> String {
    (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
}

private func failed(_ result: [String: Any]) -> Bool { result["isError"] as? Bool == true }

final class AgentBridgeTests: XCTestCase {
    private let all = AgentConnection(id: "c", name: "blitzkvm")
    private let two = [(id: "d1", name: "Mac mini", addresses: ["192.168.1.40", "mini.x.ts.net"]),
                       (id: "d2", name: "Workshop PC", addresses: ["192.168.1.41"])]

    private func twoHosts() -> FakeJetKVMs {
        FakeJetKVMs(["192.168.1.40": .init(), "100.64.0.10": .init(), "192.168.1.41": .init()])
    }

    // MARK: Which computer

    func testCallsTheNamedComputerAndSaysWhich() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        let bridge = app.bridge(http)
        let result = try await bridge.call("click", arguments: ["device": "workshop pc", "x": 1, "y": 2])
        XCTAssertFalse(failed(result))
        XCTAssertEqual(text(result), "Computer: Workshop PC\n192.168.1.41 did click")
        XCTAssertEqual(http.calls, [.init(host: "192.168.1.41", path: "/api/mcp", token: "secret", tool: "click", arguments: ["x": "1", "y": "2"])])
    }

    func testNoGuessingWhichComputer() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        let bridge = app.bridge(http)
        for arguments: [String: Any] in [[:], ["device": "mac"], ["device": "Mac mini 2"], ["device": 1], ["device": ""]] {
            let result = try await bridge.call("press_key", arguments: arguments.merging(["keys": "a"]) { $1 })
            XCTAssertTrue(failed(result), "\(arguments)")
            XCTAssertTrue(text(result).contains("\"Mac mini\", \"Workshop PC\""), text(result))
        }
        XCTAssertEqual(http.requests, [])
    }

    func testTwoComputersWithOneName() async throws {
        let app = FakeApp(all, devices: [(id: "d1", name: "PC", addresses: ["192.168.1.40"]), (id: "d2", name: "pc", addresses: ["192.168.1.41"])])
        let http = twoHosts(), bridge = app.bridge(http)
        let ambiguous = try await bridge.call("screenshot", arguments: ["device": "PC"])
        XCTAssertTrue(failed(ambiguous))
        XCTAssertTrue(text(ambiguous).contains("\"PC (d1)\", \"pc (d2)\""), text(ambiguous))
        let named = try await bridge.call("screenshot", arguments: ["device": "pc (d2)"])
        XCTAssertFalse(failed(named))
        XCTAssertEqual(http.calls.map(\.host), ["192.168.1.41"])
    }

    func testOneComputerNeedsNoDevice() async throws {
        let app = FakeApp(AgentConnection(id: "c", name: "blitzkvm", scope: .selected, roles: ["d2": .control]), devices: two)
        let http = twoHosts(), bridge = app.bridge(http)
        let result = try await bridge.call("screenshot", arguments: [:])
        XCTAssertEqual(text(result), "192.168.1.41 did screenshot")
        let other = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(failed(other), "a computer outside the connection")
        let names = await bridge.tools().compactMap { $0["name"] as? String }
        XCTAssertFalse(names.contains("list_devices"))
    }

    // MARK: Where the token goes

    func testPrefersTailscale() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        _ = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertEqual(http.calls.map(\.host), ["100.64.0.10"])
    }

    func testFallsBackToTheLocalNetworkOnlyWithProof() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        app.tunnel = [] // Tailscale is off
        let good = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertFalse(failed(good))
        XCTAssertEqual(http.calls.map(\.host), ["192.168.1.40"])

        // Another device at that address, and old firmware.
        for edit: (inout FakeJetKVMs.Host) -> Void in [{ $0.token = "someone else's" }, { $0.proves = false }] {
            let http = twoHosts()
            http.change("192.168.1.40", edit)
            let refused = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
            XCTAssertTrue(failed(refused))
            XCTAssertTrue(text(refused).contains("can't prove"), text(refused))
            XCTAssertTrue(http.requests.allSatisfy { $0.token == nil }, "sent the token: \(http.requests)")
        }
    }

    func testTailscaleWorksWithOldFirmware() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        for host in ["192.168.1.40", "100.64.0.10"] { http.change(host) { $0.proves = false } }
        let result = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertFalse(failed(result))
        XCTAssertEqual(Set(http.requests.filter { $0.token != nil }.map(\.host)), ["100.64.0.10"])
    }

    func testUnreachableSaysWhy() async throws {
        let app = FakeApp(all, devices: two), http = FakeJetKVMs([:])
        app.tunnel = []
        let result = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(failed(result))
        XCTAssertTrue(text(result).contains("with Tailscale off"), text(result))
    }

    /// Another VPN has an address in Tailscale's IPv4 range.
    func testAnotherVPNGetsNoToken() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        app.tunnel = ["100.65.0.50"]
        http.change("100.64.0.10") { $0.proves = false }
        app.devices[0].addresses = ["100.64.0.10"]
        let result = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(failed(result))
        XCTAssertTrue(http.requests.allSatisfy { $0.token == nil })
    }

    /// A route that worked is proved again: the Mac may be elsewhere now.
    func testEachRequestInTheLocalNetworkIsProved() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        _ = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        let before = http.requests.count
        http.change("192.168.1.41") { $0.proves = false }
        let result = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertTrue(failed(result))
        XCTAssertTrue(http.requests.dropFirst(before).allSatisfy { $0.token == nil })
    }

    func testTailscaleGoingOffStopsItsRoute() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        _ = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        app.tunnel = []
        let result = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertFalse(failed(result))
        XCTAssertEqual(http.calls.map(\.host), ["100.64.0.10", "192.168.1.40"])
    }

    // MARK: Never twice

    func testInputThatMayHaveArrivedIsNotRepeated() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        http.change("192.168.1.41") { $0.failures = [.lost("reset")] }
        let result = try await app.bridge(http).call("type_text", arguments: ["device": "Workshop PC", "text": "a"])
        XCTAssertTrue(failed(result))
        XCTAssertTrue(text(result).contains("not sent again"), text(result))
        XCTAssertEqual(http.calls.count, 1)
    }

    func testInputThatNeverLeftGoesAgain() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        http.change("100.64.0.10") { $0.failures = [.notSent("refused")] }
        let result = try await app.bridge(http).call("type_text", arguments: ["device": "Mac mini", "text": "a"])
        XCTAssertFalse(failed(result))
        XCTAssertEqual(http.calls.count, 2)
    }

    func testReadsAreRepeated() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        http.change("192.168.1.41") { $0.failures = [.lost("reset")] }
        let result = try await app.bridge(http).call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertFalse(failed(result))
        XCTAssertEqual(http.calls.count, 2)
    }

    // MARK: Rights

    func testRightsCountAtOnce() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        let bridge = app.bridge(http)
        let before = try await bridge.call("click", arguments: ["device": "Mac mini", "x": 1, "y": 1])
        XCTAssertFalse(failed(before))

        // Lowered in the app; the JetKVM still has the old token.
        app.list.connections[0].roles["d1"] = .view
        let lowered = try await bridge.call("click", arguments: ["device": "Mac mini", "x": 1, "y": 1])
        XCTAssertTrue(failed(lowered))
        XCTAssertTrue(text(lowered).contains("may only see the screen"), text(lowered))
        let look = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertFalse(failed(look))

        app.list.connections = []
        let deleted = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(failed(deleted))
        XCTAssertEqual(http.calls.map(\.tool), ["click", "screenshot"])
    }

    /// Taken away while the call waits for its turn.
    func testRightsAreReadAgainBeforeSending() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        http.change("192.168.1.41") { $0.delay = .milliseconds(300) }
        let bridge = app.bridge(http)
        async let first = bridge.call("press_key", arguments: ["device": "Workshop PC", "keys": "a"])
        try await Task.sleep(for: .milliseconds(100))
        async let second = bridge.call("press_key", arguments: ["device": "Workshop PC", "keys": "b"])
        try await Task.sleep(for: .milliseconds(50))
        app.list.connections = []
        let results = try await [failed(first), failed(second)]
        XCTAssertEqual(results, [false, true])
        XCTAssertEqual(http.calls.map { $0.arguments["keys"] }, ["a"])
    }

    /// Changed in the app while the bridge looks for a route.
    func testChangesMidwayCount() async throws {
        let changes: [(String, (FakeApp) -> Void)] = [
            ("role", { $0.list.connections[0].roles["d1"] = .view }),
            ("device", { $0.devices = [] }),
            ("connection", { $0.list.connections = [] }),
            ("revoked", { $0.list.grants[0].revokedElsewhere = true }),
        ]
        for (name, change) in changes {
            let app = FakeApp(all, devices: two), http = twoHosts()
            app.midway = { change(app) }
            let result = try await app.bridge(http).call("click", arguments: ["device": "Mac mini", "x": 1, "y": 1])
            XCTAssertTrue(failed(result), name)
            XCTAssertEqual(http.calls, [], name)
        }
    }

    /// The names moved to other computers while the call waited.
    func testAWaitingCallKeepsItsComputer() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        let arguments = ["device": "Workshop PC", "keys": "a"]
        let turn = await bridge.turn(for: "press_key", arguments: arguments)
        app.devices[0].name = "Workshop PC"
        app.devices[1].name = "Renamed"
        let result = try await bridge.call("press_key", arguments: arguments, turn: turn)
        XCTAssertTrue(text(result).contains("nothing was sent"), text(result))
        XCTAssertEqual(http.calls, [])
    }

    /// It named no computer when it came, and does now: it has no place in
    /// line, so it doesn't run.
    func testAnUnknownNameStaysRefused() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        let arguments = ["device": "New name", "keys": "a"]
        let turn = await bridge.turn(for: "press_key", arguments: arguments)
        app.devices[1].name = "New name"
        let result = try await bridge.call("press_key", arguments: arguments, turn: turn)
        XCTAssertTrue(text(result).contains("no computer"), text(result))
        XCTAssertEqual(http.calls, [])
    }

    /// Another connection took over the name in the middle of a call.
    func testAReplacedConnectionGetsNoOldCall() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        app.midway = {
            let new = AgentConnection(id: "new", name: "blitzkvm")
            app.list = AgentAccessList(connections: [new], grants: [AgentGrant(connectionID: "new", deviceID: "d1", tokenID: "t", role: .control)])
        }
        let result = try await app.bridge(http).call("press_key", arguments: ["device": "Mac mini", "keys": "a"])
        XCTAssertTrue(failed(result))
        XCTAssertEqual(http.calls, [])
    }

    /// The address was changed in the app: the old one gets nothing more.
    func testAChangedAddressCountsAtOnce() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        _ = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        app.devices[1].addresses = ["192.168.1.40"]
        _ = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertEqual(http.calls.map(\.host), ["192.168.1.41", "192.168.1.40"])
        app.devices[1].addresses = ["https://192.168.1.40"]
        app.devices[1].certificateSHA256 = nil
        let result = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertTrue(failed(result))
        XCTAssertEqual(http.calls.count, 2)
    }

    /// Firmware without the proof types on after a cancelled call: the next
    /// input waits for its end. Newer firmware stops, and so does the call.
    func testCancelledTypingKeepsItsPlace() async throws {
        for proves in [false, true] {
            let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
            http.change("100.64.0.10") { $0.proves = proves; $0.delay = .milliseconds(400) }
            let start = Date()
            let typing = Task { try await bridge.call("type_text", arguments: ["device": "Mac mini", "text": "long"]) }
            try await Task.sleep(for: .milliseconds(100))
            typing.cancel()
            _ = try? await typing.value
            let took = Date().timeIntervalSince(start)
            if proves { XCTAssertLessThan(took, 0.3) } else { XCTAssertGreaterThan(took, 0.35) }
            XCTAssertEqual(http.calls.count, proves ? 0 : 1)
        }
    }

    /// The JetKVM finishes a drag whatever becomes of the request: the next
    /// input waits for it, on any firmware.
    func testInputWaitsForACancelledDrag() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        http.change("100.64.0.10") { $0.delay = .milliseconds(300) }
        let drag = Task { try await bridge.call("drag", arguments: ["device": "Mac mini", "from_x": 1, "from_y": 1, "to_x": 2, "to_y": 2]) }
        try await Task.sleep(for: .milliseconds(100))
        drag.cancel()
        _ = try await bridge.call("click", arguments: ["device": "Mac mini", "x": 1, "y": 1])
        XCTAssertEqual(http.calls.map(\.tool), ["drag", "click"])
    }

    /// Cancelled just before it would be sent.
    func testACancelledCallIsNotSent() async throws {
        for proves in [false, true] {
            let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
            http.change("100.64.0.10") { $0.proves = proves }
            app.midway = { withUnsafeCurrentTask { $0?.cancel() } }
            let call = Task { try await bridge.call("press_key", arguments: ["device": "Mac mini", "keys": "a"]) }
            _ = try? await call.value
            XCTAssertTrue(call.isCancelled)
            XCTAssertEqual(http.calls, [])
        }
    }

    func testANameThatIsAnotherOnesID() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        app.devices[1].name = "d1"
        let result = try await app.bridge(http).call("press_key", arguments: ["device": "d1", "keys": "a"])
        XCTAssertTrue(text(result).contains("more than one"), text(result))
        XCTAssertEqual(http.calls, [])
    }

    /// A new token with another role has other tools.
    func testToolsFollowTheToken() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts(), bridge = app.bridge(http)
        http.change("192.168.1.41") { $0.tools = AgentTools.catalog.filter { $0.role == .view }.map(\.object) }
        _ = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        app.list.grants[1].tokenID = "u"
        app.secrets["d2/u"] = "another"
        http.change("192.168.1.41") { ($0.tools, $0.tokenID, $0.token) = (AgentTools.catalog.map(\.object), "u", "another") }
        let result = try await bridge.call("press_key", arguments: ["device": "Workshop PC", "keys": "a"])
        XCTAssertFalse(failed(result), text(result))
    }

    func testWaitingAndRevokedTokensSayWhatToDo() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        app.list.grants.removeAll { $0.deviceID == "d2" }
        let waiting = try await app.bridge(http).call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertTrue(text(waiting).contains("connect to it in BlitzKVM once"), text(waiting))

        http.change("100.64.0.10") { $0.token = "another" }
        let revoked = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(text(revoked).contains("no longer accepts"), text(revoked))

        http.change("100.64.0.10") { $0.token = "secret"; $0.status = 403 }
        let off = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(text(off).contains("Agent access is off"), text(off))

        app.secrets = [:]
        let locked = try await app.bridge(http).call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(text(locked).contains("Keychain"), text(locked))
    }

    // MARK: Firmware

    func testOldFirmwareGetsNoArgumentItWouldIgnore() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        http.change("192.168.1.41") { host in
            host.tools = [["name": "type_text", "inputSchema": ["properties": ["text": [:]]]]]
        }
        let bridge = app.bridge(http)
        let layout = try await bridge.call("type_text", arguments: ["device": "Workshop PC", "text": "a", "layout": "en-US"])
        XCTAssertTrue(failed(layout))
        XCTAssertTrue(text(layout).contains("doesn't know the argument \"layout\""), text(layout))
        let missing = try await bridge.call("press_key", arguments: ["device": "Workshop PC", "keys": "a"])
        XCTAssertTrue(text(missing).contains("doesn't have the tool"), text(missing))
        XCTAssertEqual(http.calls, [])
        let plain = try await bridge.call("type_text", arguments: ["device": "Workshop PC", "text": "a"])
        XCTAssertFalse(failed(plain))
    }

    func testMisspelledArgument() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        let result = try await app.bridge(http).call("press_key", arguments: ["device": "Mac mini", "key": "a"])
        XCTAssertTrue(failed(result))
        XCTAssertTrue(text(result).contains("keys, repeat, seconds"), text(result))
        XCTAssertEqual(http.calls, [])
    }

    // MARK: list_devices

    func testListDevices() async throws {
        let app = FakeApp(all, devices: two + [(id: "d3", name: "Off", addresses: ["192.168.1.99"])]), http = twoHosts()
        app.devices.append(Device(name: "Never connected", addresses: ["192.168.1.50"]))
        let result = try await app.bridge(http).call("list_devices", arguments: [:])
        let object = try JSONSerialization.jsonObject(with: Data(text(result).utf8)) as! [String: Any]
        let devices = object["devices"] as! [[String: Any]]
        XCTAssertEqual(devices.map { $0["name"] as? String }, ["Mac mini", "Workshop PC", "Off"])
        XCTAssertEqual(devices.map { $0["ready"] as? Bool }, [true, true, false])
        XCTAssertEqual(devices[0]["through"] as? String, "Tailscale")
        XCTAssertNotNil(devices[2]["problem"])
    }

    func testUnknownConnection() async throws {
        let app = FakeApp(all, devices: two), http = twoHosts()
        let bridge = app.bridge(http, connection: "nope")
        let result = try await bridge.call("screenshot", arguments: [:])
        XCTAssertTrue(text(result).contains("no agent connection named \"nope\""), text(result))
        let tools = await bridge.tools()
        XCTAssertEqual(tools.count, 1)
    }
}

final class AgentToolsTests: XCTestCase {
    func testCatalogIsTheEmulators() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../pkg/emulator/mcp_tools.json")
        let theirs = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! NSArray
        let ours = try JSONSerialization.jsonObject(with: Data(agentToolCatalogJSON.utf8)) as! NSArray
        XCTAssertEqual(ours, theirs)
        XCTAssertEqual(AgentTools.catalog.count, theirs.count)
    }

    func testListByRoleAndScope() {
        func names(_ connection: AgentConnection) -> Set<String> { Set(AgentTools.list(for: connection).compactMap { $0["name"] as? String }) }
        XCTAssertEqual(names(AgentConnection(name: "a", role: .view)), ["list_devices", "screenshot", "zoom"])
        XCTAssertTrue(names(AgentConnection(name: "a")).contains("type_text"))
        XCTAssertFalse(names(AgentConnection(name: "a")).contains("shell"))
        XCTAssertTrue(names(AgentConnection(name: "a", roles: ["d": .admin])).contains("shell"))
        for tool in AgentTools.list(for: AgentConnection(name: "a", role: .admin)) where tool["name"] as? String != "list_devices" {
            let schema = tool["inputSchema"] as! [String: Any]
            XCTAssertTrue((schema["required"] as! [String]).contains("device"), "\(tool["name"]!)")
            XCTAssertNotNil((schema["properties"] as! [String: Any])["device"])
        }
        for tool in AgentTools.list(for: AgentConnection(name: "a", scope: .selected, roles: ["d": .admin])) {
            XCTAssertNil(((tool["inputSchema"] as! [String: Any])["properties"] as! [String: Any])["device"])
        }
    }

    /// The list says nothing about which JetKVMs there are.
    func testListIsStable() throws {
        func json(_ c: AgentConnection) throws -> Data { try JSONSerialization.data(withJSONObject: AgentTools.list(for: c), options: .sortedKeys) }
        XCTAssertEqual(try json(AgentConnection(name: "a")), try json(AgentConnection(name: "a", roles: ["d1": .view])))
    }
}

final class AgentRouteTests: XCTestCase {
    private func routes(_ addresses: [String], pin: String? = nil, tunnel: [String] = ["100.100.1.1", "fd7a:115c:a1e0::9"], resolved: [String] = ["100.64.0.10"]) -> [AgentRoute] {
        var device = Device(name: "d", addresses: addresses)
        device.certificateSHA256 = pin
        return AgentRoute.routes(for: device, network: .init(tunnelAddresses: { tunnel }, resolve: { _ in resolved }))
    }

    func testTailnetAddresses() {
        for address in ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::1"] { XCTAssertTrue(AgentRoute.isTailnet(address), address) }
        for address in ["100.63.255.255", "100.128.0.1", "192.168.1.1", "fd7a:115c:a1e1::1", "mini.ts.net", ""] { XCTAssertFalse(AgentRoute.isTailnet(address), address) }
    }

    func testOrderAndKinds() {
        let found = routes(["192.168.1.40", "https://kvm.example.com", "mini.x.ts.net:8080", "jetkvm.local"], pin: "webpki")
        XCTAssertEqual(found.map(\.kind), [.tailnet, .https, .lan, .lan])
        XCTAssertEqual(found.map(\.base.absoluteString), ["http://100.64.0.10:8080", "https://kvm.example.com", "http://192.168.1.40", "http://jetkvm.local"])
        XCTAssertEqual(found[1].pin, "webpki")
    }

    func testTailnetNeedsATunnelAndATailnetAnswer() {
        XCTAssertEqual(routes(["mini.x.ts.net", "100.64.0.10"], tunnel: []).map(\.kind), [.lan, .lan], "only with proof")
        XCTAssertEqual(routes(["100.64.0.10"], tunnel: ["100.65.0.50"]).map(\.kind), [.lan], "another VPN in the same range")
        XCTAssertEqual(routes(["mini.x.ts.net"], resolved: ["203.0.113.5"]), [], "a resolver that lies")
        XCTAssertEqual(routes(["mini.x.ts.net"], resolved: ["fd7a:115c:a1e0::10"]).map(\.base.absoluteString), ["http://[fd7a:115c:a1e0::10]"])
    }

    func testHTTPSNeedsAPin() {
        XCTAssertEqual(routes(["https://kvm.example.com"]), [])
    }

    func testPathsAndLoginsGo() {
        XCTAssertEqual(routes(["http://u:p@192.168.1.40/x?y#z"]).map(\.base.absoluteString), ["http://192.168.1.40"])
    }

    /// From the firmware's test of the same values.
    func testProofValue() {
        XCTAssertEqual(AgentRoute.proof(token: "jk_test", id: "0123456789abcdef", nonce: Data(repeating: 7, count: 32)),
                       "471d277a1c893f665d8b7d24207c7b16c48b36df5918c8a28382c06e4458d2f9")
    }
}

/// AgentURLSession against a socket that does what it is told.
final class AgentURLSessionTests: XCTestCase {
    /// Accepts connections, reads each request to its end and answers with
    /// `reply` (nil: closes without an answer). Counts requests.
    private final class Server: @unchecked Sendable {
        let port: UInt16
        private let socket: Int32
        private let lock = NSLock()
        private var bodies: [String] = []
        var requests: [String] { lock.withLock { bodies } }

        init(reply: String?) throws {
            socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = socket
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 && listen(fd, 8) == 0 && getsockname(fd, $0, &length) == 0 }
            }
            guard bound else { throw POSIXError(.EADDRINUSE) }
            port = UInt16(bigEndian: address.sin_port)
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(fd, nil, nil)
                    guard client >= 0 else { return }
                    var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
                    while !Self.complete(data) {
                        let n = read(client, &buffer, buffer.count)
                        if n <= 0 { break }
                        data.append(contentsOf: buffer[0..<n])
                    }
                    if !data.isEmpty { lock.withLock { bodies.append(String(decoding: data, as: UTF8.self)) } }
                    if let reply { _ = reply.withCString { write(client, $0, strlen($0)) } }
                    Darwin.close(client)
                }
            }
        }

        deinit { Darwin.close(socket) }

        private static func complete(_ data: Data) -> Bool {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
            let length = head.split(separator: "\r\n").first { $0.hasPrefix("content-length:") }.flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            return data.count - end.upperBound >= length
        }

        func url(_ path: String = "/api/mcp") -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }
    }

    private func post(_ url: URL, token: String? = "secret", timeout: TimeInterval = 5) async -> Result<Int, Error> {
        do { return .success(try await AgentURLSession().post(url, body: Data("{}".utf8), token: token, pin: nil, timeout: timeout).status) } catch { return .failure(error) }
    }

    /// The promise behind "never twice": URLSession doesn't repeat either.
    func testABrokenConnectionIsLostAndNotRepeated() async throws {
        let server = try Server(reply: nil)
        for _ in 0..<3 {
            guard case .failure(AgentHTTPError.lost) = await post(server.url()) else { return XCTFail("not lost") }
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.requests.count, 3)
    }

    /// Statuses after which a client may try again by itself.
    func testNoStatusMakesItAskAgain() async throws {
        for status in [408, 421, 425, 429, 502, 503, 504] {
            let server = try Server(reply: "HTTP/1.1 \(status) No\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
            _ = await post(server.url())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(server.requests.count, 1, "\(status)")
        }
    }

    func testNobodyListens() async throws {
        let port = try Server(reply: nil).port // closed again
        try await Task.sleep(for: .milliseconds(50))
        let result = await post(URL(string: "http://127.0.0.1:\(port == 1 ? 2 : 1)/")!)
        guard case .failure(AgentHTTPError.notSent) = result else { return XCTFail("\(result)") }
    }

    func testRedirectKeepsTheTokenHere() async throws {
        let other = try Server(reply: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}")
        let server = try Server(reply: "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(other.url())\r\nContent-Length: 0\r\n\r\n")
        guard case .success(307) = await post(server.url()) else { return XCTFail("followed") }
        XCTAssertEqual(other.requests, [])
        XCTAssertTrue(server.requests[0].contains("Authorization: Bearer secret"))
    }

    func testNoAnswerInTimeIsLost() async throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, $0, &length) == 0 } }
        XCTAssertTrue(ok)
        let result = await post(URL(string: "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/")!, timeout: 1)
        guard case .failure(AgentHTTPError.lost) = result else { return XCTFail("\(result)") }
    }
}
