import XCTest
@testable import JetKVMCore

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [[String: Any]] = []

    func add(_ data: Data) {
        XCTAssertFalse(data.contains(0x0A), "a message must be one line")
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        lock.withLock { messages.append(object) }
    }

    var all: [[String: Any]] { lock.withLock { messages } }

    func wait(_ count: Int, for seconds: Double = 5) async -> [[String: Any]] {
        let end = Date() + seconds
        while all.count < count, Date() < end { try? await Task.sleep(for: .milliseconds(5)) }
        return all
    }
}

/// One JetKVM that takes its time over every tool call.
private final class SlowJetKVM: AgentHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    var events: [String] { lock.withLock { log } }
    private func note(_ text: String) { lock.withLock { log.append(text) } }

    func post(_ url: URL, body: Data, token: String?, pin: String?, timeout: TimeInterval) async throws -> (status: Int, body: Data) {
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        guard let params = object["params"] as? [String: Any], object["method"] as? String == "tools/call" else {
            let answer: [String: Any] = ["result": ["tools": AgentTools.catalog.map(\.object)]]
            return (200, try JSONSerialization.data(withJSONObject: answer))
        }
        let what = ((params["arguments"] as! [String: Any])["keys"] as? String) ?? params["name"] as! String
        note("start \(what)")
        do { try await Task.sleep(for: .milliseconds(what == "long" ? 5000 : 40)) } catch { note("stopped \(what)"); throw error }
        note("end \(what)")
        return (200, try JSONSerialization.data(withJSONObject: ["result": ["content": [["type": "text", "text": what]]]]))
    }
}

final class MCPServerTests: XCTestCase {
    private let output = Output()
    private let kvm = SlowJetKVM()
    private lazy var server: MCPServer = {
        let connection = AgentConnection(id: "c", name: "blitzkvm")
        let grant = AgentGrant(connectionID: "c", deviceID: "d", tokenID: "t", role: .control)
        let list = AgentAccessList(connections: [connection], grants: [grant])
        let bridge = AgentBridge(connection: "blitzkvm", source: .init(
            access: { list }, devices: { [Device(name: "Mac", addresses: ["100.64.0.1"], deviceID: "d")] }, secret: { _ in "s" },
            network: .init(tunnelAddresses: { ["fd7a:115c:a1e0::9"] }, resolve: { _ in [] }), http: kvm))
        let output = output
        return MCPServer(bridge: bridge, version: "1") { output.add($0) }
    }()

    private func send(_ text: String) { server.receive(Data(text.utf8)) }
    private func call(_ id: String, _ keys: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"press_key","arguments":{"device":"Mac","keys":"\#(keys)"}}}"#
    }

    func testHandshake() async {
        send(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}"#)
        send(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        send(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#)
        send(#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#)
        send(#"{"jsonrpc":"2.0","id":3,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        let answers = await output.wait(4)
        XCTAssertEqual(answers.count, 4)
        let first = answers[0]["result"] as! [String: Any]
        XCTAssertEqual(first["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNil(first["resultType"])
        XCTAssertTrue((first["instructions"] as! String).contains("list_devices"))
        XCTAssertEqual(answers[1]["id"] as? String, "a")
        XCTAssertGreaterThan(((answers[1]["result"] as! [String: Any])["tools"] as! [Any]).count, 10)
        XCTAssertEqual((answers[2]["result"] as! [String: Any]).count, 0)
        XCTAssertEqual((answers[3]["result"] as! [String: Any])["protocolVersion"] as? String, "2025-11-25")
    }

    /// 2025-03-26 has batches, which this server doesn't take.
    func testVersionWithBatchesGetsTheOneBefore() async {
        send(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        let answers = await output.wait(1)
        XCTAssertEqual((answers[0]["result"] as! [String: Any])["protocolVersion"] as? String, "2024-11-05")
    }

    func testStatelessVersion() async {
        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
        send(#"{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{\#(meta)}}"#)
        send(#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{\#(meta)}}"#)
        send(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{\#(meta),"name":"screenshot","arguments":{"device":"Mac"}}}"#)
        send(#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2030-01-01"}}}"#)
        send(#"{"jsonrpc":"2.0","id":5,"method":"ping","params":{\#(meta)}}"#)
        let answers = Dictionary(uniqueKeysWithValues: await output.wait(5).map { ($0["id"] as! Int, $0) })
        XCTAssertEqual(answers.count, 5)
        for id in 1...3 {
            let result = answers[id]!["result"] as! [String: Any]
            XCTAssertEqual(result["resultType"] as? String, "complete")
            XCTAssertNotNil((result["_meta"] as! [String: Any])["io.modelcontextprotocol/serverInfo"])
        }
        XCTAssertEqual((answers[1]!["result"] as! [String: Any])["supportedVersions"] as? [String], ["2026-07-28"])
        XCTAssertEqual((answers[2]!["result"] as! [String: Any])["cacheScope"] as? String, "private")
        let refused = answers[4]!["error"] as! [String: Any]
        XCTAssertEqual(refused["code"] as? Int, -32022)
        XCTAssertEqual((refused["data"] as! [String: Any])["supported"] as? [String], ["2026-07-28"])
        XCTAssertEqual((answers[5]!["error"] as! [String: Any])["code"] as? Int, -32601)
    }

    func testBadMessages() async {
        for line in ["", "  ", "nonsense", "[]", #"{"jsonrpc":"2.0","id":1}"#, #"{"jsonrpc":"2.0","id":{},"method":"ping"}"#,
                     #"{"jsonrpc":"2.0","id":1,"method":"nope"}"#, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{}}"#,
                     #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"zoom","arguments":[]}}"#, #"{"jsonrpc":"2.0","id":9,"result":{}}"#,
                     call("1", "a").replacingOccurrences(of: "2.0", with: "1.0"), call("true", "a"),
                     #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"},"name":"press_key","arguments":{"device":"Mac","keys":"a"}}}"#,
                     #"{"jsonrpc":"2.0","id":5,"method":"server/discover"}"#] {
            send(line)
        }
        let codes = await output.wait(11).map { ($0["error"] as! [String: Any])["code"] as! Int }
        XCTAssertEqual(codes, [-32700, -32700, -32600, -32600, -32601, -32602, -32602, -32600, -32600, -32602, -32602])
        XCTAssertEqual(kvm.events, [])
    }

    /// Keys sent as separate calls without waiting arrive in order, one
    /// call at a time.
    func testInputKeepsItsOrder() async {
        let keys = (0..<12).map(String.init)
        for (i, key) in keys.enumerated() { send(call("\(i)", key)) }
        let answers = await output.wait(12)
        XCTAssertEqual(answers.compactMap { $0["id"] as? Int }, Array(0..<12))
        XCTAssertEqual(kvm.events, keys.flatMap { ["start \($0)", "end \($0)"] })
    }

    func testLookingDoesNotWaitForInput() async {
        send(call("1", "long"))
        send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"screenshot","arguments":{"device":"Mac"}}}"#)
        let answers = await output.wait(1, for: 2)
        XCTAssertEqual(answers.first?["id"] as? Int, 2)
        server.close()
    }

    func testCancelStopsInputAndTheNextGoesOn() async {
        send(call("1", "long"))
        send(call("2", "next"))
        try? await Task.sleep(for: .milliseconds(100))
        send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        let answers = await output.wait(1, for: 2)
        XCTAssertEqual(answers.compactMap { $0["id"] as? Int }, [2], "a cancelled request gets no answer")
        XCTAssertEqual(kvm.events, ["start long", "stopped long", "start next", "end next"])
    }

    /// Cancelled before its turn: it never reaches the computer.
    func testCancelBeforeItsTurn() async {
        send(call("1", "first"))
        send(call("2", "never"))
        send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":2}}"#)
        send(call("3", "last"))
        let answers = await output.wait(2, for: 2)
        XCTAssertEqual(answers.compactMap { $0["id"] as? Int }, [1, 3])
        XCTAssertFalse(kvm.events.contains("start never"))
    }

    /// Read just before the client left, and only then ready to run.
    func testNothingStartsAfterTheClientLeft() async throws {
        let begin = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let list = AgentAccessList(connections: [AgentConnection(id: "c", name: "blitzkvm")],
                                   grants: [AgentGrant(connectionID: "c", deviceID: "d", tokenID: "t", role: .control)])
        let bridge = AgentBridge(connection: "blitzkvm", source: .init(access: {
            begin.signal()
            _ = resume.wait(timeout: .now() + 2)
            return list
        }, devices: { [Device(name: "Mac", addresses: ["100.64.0.1"], deviceID: "d")] }, secret: { _ in "s" },
           network: .init(tunnelAddresses: { ["fd7a:115c:a1e0::9"] }, resolve: { _ in [] }), http: kvm))
        let server = MCPServer(bridge: bridge, version: "1") { _ in }
        server.receive(Data(call("1", "late").utf8))
        XCTAssertEqual(begin.wait(timeout: .now() + 1), .success)
        server.close()
        for _ in 0..<8 { resume.signal() }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(kvm.events, [])
    }

    func testClientGoneStopsInput() async {
        send(call("1", "long"))
        try? await Task.sleep(for: .milliseconds(100))
        server.close()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(kvm.events, ["start long", "stopped long"])
        XCTAssertEqual(output.all.count, 0)
    }
}
