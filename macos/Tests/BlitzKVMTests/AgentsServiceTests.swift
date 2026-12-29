@testable import BlitzKVM
import JetKVMCore
import XCTest

/// Agent access from end to end, without a window: the service, the engine,
/// the Keychain and the bridge against emulated JetKVMs. `make
/// selftest-agents` runs it, with a folder of its own ($BLITZKVM_FOLDER) and
/// the emulator ($BLITZKVM_EMULATOR); a plain `swift test` skips it.
@MainActor
final class AgentsServiceTests: XCTestCase {
    /// One emulated JetKVM and what it received.
    private final class JetKVM: @unchecked Sendable {
        let address: String
        let id: String
        private let process = Process()
        private let lock = NSLock()
        private var output = Data()

        init(_ port: Int, id: String, _ flags: [String] = ["--token-proof"]) throws {
            address = "127.0.0.1:\(port)"
            self.id = id
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["BLITZKVM_EMULATOR"]!)
            process.arguments = ["serve", "--listen", address, "--device-id", id, "--agents", "--ice-loopback-only", "--log-inputs"] + flags
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                if data.isEmpty { handle.readabilityHandler = nil }
                self?.lock.withLock { self?.output.append(data) }
            }
            try process.run()
        }

        var log: String { lock.withLock { String(decoding: output, as: UTF8.self) } }
        /// The MCP tools called, in order.
        var calls: [String] {
            log.split(separator: "\n").compactMap { line in
                let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: String]
                return object?["Channel"] == "mcp" ? object?["Type"] : nil
            }
        }

        func stop() { process.terminate(); process.waitUntilExit() }
    }

    private var jetKVMs: [JetKVM] = []
    private let service = AgentsService.shared

    override func setUp() async throws {
        guard AppFolder.isOverridden, ProcessInfo.processInfo.environment["BLITZKVM_EMULATOR"] != nil else {
            throw XCTSkip("needs make selftest-agents")
        }
    }

    override func tearDown() async throws {
        service.connections.forEach(service.delete)
        jetKVMs.forEach { $0.stop() }
        jetKVMs = []
    }

    private func start(_ port: Int, id: String, _ flags: [String] = ["--token-proof"]) async throws -> JetKVM {
        let kvm = try JetKVM(port, id: id, flags)
        jetKVMs.append(kvm)
        try await until("\(id) is up") { await AddressProbe.httpFetch(timeout: 1)(kvm.address) != nil }
        return kvm
    }

    private func until(_ what: String, _ seconds: Double = 20, _ condition: () async -> Bool) async throws {
        let end = Date() + seconds
        while !(await condition()) {
            guard Date() < end else { throw NSError(domain: "timed out: \(what)", code: 1) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func library(_ kvms: [(JetKVM, String)]) -> [Device] {
        kvms.map { Device(id: "entry-\($0.0.id)", name: $0.1, addresses: [$0.0.address], deviceID: $0.0.id) }
    }

    private func bridge(_ name: String, _ devices: [Device]) -> AgentBridge {
        AgentBridge(connection: name, source: .init(access: { try AgentAccessList.load(from: AgentAccessList.defaultURL()) },
                                                    devices: { devices }, secret: { Keychain.agentSecret(account: $0) }))
    }

    private func text(_ result: [String: Any]) -> String {
        (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    /// Tokens still to revoke on a JetKVM.
    private func left(_ id: String) -> Int { service.list.revocations.filter { $0.deviceID == id }.count }

    private func finish(_ id: String) async throws {
        service.finish(try XCTUnwrap(service.devices.first { $0.id == id }))
        try await until("\(id) is settled") { !self.service.states.values.contains { $0[id] == .working } }
    }

    func testFromConnectionToToolCallAndBack() async throws {
        let mini = try await start(18091, id: "mini"), pc = try await start(18092, id: "pc")
        let devices = library([(mini, "Mac mini"), (pc, "Workshop PC")])
        service.update(library: devices)
        let connection = AgentConnection(name: "blitzkvm", roles: ["pc": .view])
        service.save(connection)
        XCTAssertEqual(service.states[connection.id], ["mini": .waiting, "pc": .waiting])
        let bridge = bridge("blitzkvm", devices)
        let early = try await bridge.call("screenshot", arguments: ["device": "Mac mini"])
        XCTAssertTrue(text(early).contains("connect to it in BlitzKVM once"), text(early))

        try await finish("mini")
        try await finish("pc")
        XCTAssertEqual(service.states[connection.id], ["mini": .ready, "pc": .ready])

        let typed = try await bridge.call("type_text", arguments: ["device": "Mac mini", "text": "hi", "layout": "en-US"])
        XCTAssertEqual(text(typed), "Computer: Mac mini\ntype_text done")
        let refused = try await bridge.call("type_text", arguments: ["device": "Workshop PC", "text": "hi"])
        XCTAssertTrue(text(refused).contains("may only see the screen"), text(refused))
        let seen = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertEqual((seen["content"] as! [[String: Any]]).last?["type"] as? String, "image")
        try await until("the calls arrive") { mini.calls == ["type_text"] && pc.calls == ["screenshot"] }

        // The JetKVM's own role check, past the bridge's: the token is View.
        let grant = try XCTUnwrap(service.list.grant(connection: connection.id, device: "pc"))
        let secret = try XCTUnwrap(Keychain.agentSecret(account: grant.account))
        let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"type_text","arguments":{"text":"x"}}}"#.utf8)
        let direct = try await AgentURLSession().post(URL(string: "http://\(pc.address)/api/mcp")!, body: body, token: secret, pin: nil, timeout: 5)
        XCTAssertTrue(String(decoding: direct.body, as: UTF8.self).contains("Unknown tool"), String(decoding: direct.body, as: UTF8.self))

        // Deleted: gone for the bridge and from the Keychain at once, and on
        // the JetKVM with the next session.
        service.delete(connection)
        let after = try await bridge.call("screenshot", arguments: ["device": "Workshop PC"])
        XCTAssertTrue(text(after).contains("no agent connection"), text(after))
        XCTAssertNil(Keychain.agentSecret(account: grant.account))
        XCTAssertEqual(left("mini"), 1)
        XCTAssertEqual(left("pc"), 1)
        let still = try await AgentURLSession().post(URL(string: "http://\(pc.address)/api/mcp")!, body: body, token: secret, pin: nil, timeout: 5)
        XCTAssertEqual(still.status, 200)
        service.finish(try XCTUnwrap(service.devices.first { $0.id == "pc" }))
        try await until("the JetKVM hears of it") { self.left("pc") == 0 }
        let revoked = try await AgentURLSession().post(URL(string: "http://\(pc.address)/api/mcp")!, body: body, token: secret, pin: nil, timeout: 5)
        XCTAssertEqual(revoked.status, 401)
        XCTAssertEqual(left("mini"), 1)
    }

    /// Another role is another token; the old one goes.
    func testRoleChangeReplacesTheToken() async throws {
        let mini = try await start(18093, id: "mini2")
        let devices = library([(mini, "Mac mini")])
        service.update(library: devices)
        service.save(AgentConnection(name: "blitzkvm"))
        var connection = try XCTUnwrap(service.connections.first)
        try await finish("mini2")
        let first = try XCTUnwrap(service.list.grant(connection: connection.id, device: "mini2"))
        connection.role = .admin
        service.save(connection)
        XCTAssertEqual(service.states[connection.id]?["mini2"], .waiting)
        try await finish("mini2")
        let second = try XCTUnwrap(service.list.grant(connection: connection.id, device: "mini2"))
        XCTAssertEqual(second.role, .admin)
        XCTAssertNotEqual(first.tokenID, second.tokenID)
        XCTAssertNil(Keychain.agentSecret(account: first.account))
        XCTAssertEqual(left("mini2"), 0)
        let shell = try await bridge("blitzkvm", devices).call("shell", arguments: ["device": "Mac mini", "input": "ls"])
        XCTAssertFalse(shell["isError"] as? Bool == true, text(shell))
    }

    /// A connection that breaks after the request: one call, no second.
    func testBrokenConnectionRepeatsNoInput() async throws {
        let mini = try await start(18094, id: "mini3", ["--token-proof", "--drop-mcp-calls"])
        let devices = library([(mini, "Mac mini")])
        service.update(library: devices)
        service.save(AgentConnection(name: "blitzkvm"))
        try await finish("mini3")
        let result = try await bridge("blitzkvm", devices).call("press_key", arguments: ["device": "Mac mini", "keys": "a"])
        XCTAssertTrue(text(result).contains("not sent again"), text(result))
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(mini.calls, ["dropped"])
    }

    /// Old firmware in the local network can't prove itself: no token.
    func testNoProofNoToken() async throws {
        let old = try await start(18095, id: "old", ["--old-mcp-tools"])
        let devices = library([(old, "Old")])
        service.update(library: devices)
        service.save(AgentConnection(name: "blitzkvm"))
        try await finish("old")
        let result = try await bridge("blitzkvm", devices).call("screenshot", arguments: ["device": "Old"])
        XCTAssertTrue(text(result).contains("can't prove"), text(result))
        XCTAssertEqual(old.calls, [])
    }

    /// Deleted from the library: its token goes, and coming back it is new.
    func testDeletedDeviceLosesItsToken() async throws {
        let mini = try await start(18097, id: "mini5")
        let devices = library([(mini, "Mac mini")])
        service.update(library: devices)
        let connection = AgentConnection(name: "blitzkvm")
        service.save(connection)
        try await finish("mini5")
        let grant = try XCTUnwrap(service.list.grant(connection: connection.id, device: "mini5"))
        XCTAssertNotNil(Keychain.agentSecret(account: grant.account))
        service.update(library: [])
        XCTAssertNil(Keychain.agentSecret(account: grant.account))
        XCTAssertNil(service.list.grant(connection: connection.id, device: "mini5"))
        XCTAssertEqual(left("mini5"), 1)
        service.update(library: devices)
        XCTAssertEqual(service.newlyCovered["mini5"], ["blitzkvm"])
    }

    /// Revoked in the JetKVM's web interface: it stays so until the person
    /// asks for that connection again.
    func testRevokedOnTheJetKVMStaysRevoked() async throws {
        let mini = try await start(18098, id: "mini6")
        let devices = library([(mini, "Mac mini")])
        service.update(library: devices)
        let first = AgentConnection(name: "first"), second = AgentConnection(name: "second")
        service.save(first)
        try await finish("mini6")
        // As a session in the web interface does.
        let engine = EngineProcess(executableURL: try XCTUnwrap(EngineProcess.locateHelper()))
        try engine.start()
        engine.connect(baseURL: mini.address, password: nil, deviceID: "mini6", certSHA256: nil, autoQuality: false, qualityLevel: nil,
                       clientRefresh: false, audio: false, enableDeviceAudio: false)
        let id = try XCTUnwrap(service.list.grant(connection: first.id, device: "mini6")).tokenID
        try await until("revoked in another session") {
            (try? await engine.call("revokeApiToken", params: .object(["id": .string(id)]))) != nil
        }
        engine.stop()
        service.save(second)
        try await finish("mini6")
        XCTAssertEqual(service.states[second.id]?["mini6"], .ready)
        guard case .failed(let why)? = service.states[first.id]?["mini6"] else { return XCTFail("\(service.states)") }
        XCTAssertTrue(why.contains("revoked on the JetKVM"), why)
        // Asked for by itself, it comes back.
        try await finish("mini6")
        XCTAssertEqual(service.states[first.id]?["mini6"], .ready)
    }

    func testUnreachableAndNew() async throws {
        let mini = try await start(18096, id: "mini4")
        var devices = library([(mini, "Mac mini")])
        service.update(library: devices)
        let connection = AgentConnection(name: "blitzkvm")
        service.save(connection)
        XCTAssertNil(service.newlyCovered["mini4"], "it was there before")
        devices.append(Device(name: "Off", addresses: ["127.0.0.1:18099"], deviceID: "off"))
        service.update(library: devices)
        XCTAssertEqual(service.newlyCovered["off"], ["blitzkvm"])
        service.dismissNewlyCovered("off")
        service.update(library: devices)
        XCTAssertNil(service.newlyCovered["off"], "said once")
        try await finish("off")
        guard case .failed(let why)? = service.states[connection.id]?["off"] else { return XCTFail("\(service.states)") }
        XCTAssertTrue(why.contains("doesn't answer"), why)
    }
}
