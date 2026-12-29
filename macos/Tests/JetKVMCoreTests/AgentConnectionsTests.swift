import XCTest
@testable import JetKVMCore

final class AgentConnectionsTests: XCTestCase {
    func testNamesNeedNoQuotes() {
        for name in ["blitzkvm", "mac-mini", "a", "2nd", String(repeating: "a", count: 32)] {
            XCTAssertTrue(AgentConnection.isValid(name: name), name)
        }
        for name in ["", "Mac", "mac mini", "-x", "a_b", "ä", "a;b", "$(x)", String(repeating: "a", count: 33)] {
            XCTAssertFalse(AgentConnection.isValid(name: name), name)
        }
    }

    func testRolesByScope() {
        let all = AgentConnection(name: "a", scope: .all, role: .control, roles: ["d1": .view])
        XCTAssertEqual(all.role(on: "d1"), .view)
        XCTAssertEqual(all.role(on: "added later"), .control)
        XCTAssertFalse(all.isSingleDevice)
        XCTAssertEqual(all.highestRole, .control)

        let one = AgentConnection(name: "b", scope: .selected, role: .admin, roles: ["d1": .view])
        XCTAssertEqual(one.role(on: "d1"), .view)
        XCTAssertNil(one.role(on: "d2"))
        XCTAssertTrue(one.isSingleDevice)
        XCTAssertEqual(one.highestRole, .view)
        XCTAssertNil(AgentConnection(name: "c", scope: .selected).highestRole)
    }

    func testAllButOne() {
        var all = AgentConnection(name: "a", role: .view, roles: ["d1": .admin])
        all.remove("d1")
        XCTAssertNil(all.role(on: "d1"))
        XCTAssertEqual(all.role(on: "d2"), .view)
        XCTAssertEqual(all.scope, .all)
        XCTAssertEqual(all.highestRole, .view, "a left-out JetKVM's role offers no tools")
        var selected = AgentConnection(name: "b", scope: .selected, roles: ["d1": .view, "d2": .view])
        selected.remove("d1")
        XCTAssertNil(selected.role(on: "d1"))
        XCTAssertEqual(selected.excluded, [])
    }

    func testWorkCreatesReplacesAndRevokes() {
        let connection = AgentConnection(id: "c", name: "blitzkvm")
        var list = AgentAccessList(connections: [connection])
        XCTAssertEqual(list.work(on: "d1").create.map(\.role), [.control])
        list.add(AgentGrant(connectionID: "c", deviceID: "d1", tokenID: "t1", role: .control))
        XCTAssertTrue(list.work(on: "d1").isEmpty)

        // More needs another token; the old one goes once it is there.
        list.connections[0].roles["d1"] = .admin
        XCTAssertEqual(list.work(on: "d1").create.map(\.role), [.admin])
        list.dropExcess()
        XCTAssertEqual(list.work(on: "d1").revoke, [])
        let old = list.add(AgentGrant(connectionID: "c", deviceID: "d1", tokenID: "t2", role: .admin))
        XCTAssertEqual(old?.tokenID, "t1")
        XCTAssertEqual(list.work(on: "d1").revoke, ["t1"])
        XCTAssertTrue(list.work(on: "d1").create.isEmpty)
    }

    func testRightsShrinkAtOnce() {
        var list = AgentAccessList(connections: [AgentConnection(id: "c", name: "blitzkvm")])
        let grant = AgentGrant(connectionID: "c", deviceID: "d1", tokenID: "t1", role: .control)
        list.add(grant)
        XCTAssertEqual(list.allowedRole(grant), .control)
        list.connections[0].role = .view
        XCTAssertEqual(list.allowedRole(grant), .view, "lowered before the JetKVM has a new token")
        list.connections[0].role = .admin
        XCTAssertEqual(list.allowedRole(grant), .control, "never more than the token can")
        list.connections[0].scope = .selected
        XCTAssertNil(list.allowedRole(grant))
        list.dropExcess()
        XCTAssertEqual(list.revocations, [AgentRevocation(deviceID: "d1", tokenID: "t1")])
        XCTAssertTrue(list.grants.isEmpty)
    }

    /// A token that can do more than it should isn't kept for its successor.
    func testLowerRoleDropsTheTokenAtOnce() {
        var list = AgentAccessList(connections: [AgentConnection(id: "c", name: "a", role: .admin)])
        list.add(AgentGrant(connectionID: "c", deviceID: "d1", tokenID: "t1", role: .admin))
        list.connections[0].role = .view
        list.dropExcess()
        XCTAssertTrue(list.grants.isEmpty)
        XCTAssertEqual(list.work(on: "d1").revoke, ["t1"])
        XCTAssertEqual(list.work(on: "d1").create.map(\.role), [.view])
    }

    func testTheJetKVMsOwnIDReplacesItsEntrys() {
        var list = AgentAccessList(connections: [AgentConnection(name: "a", role: .admin, roles: ["entry": .view], excluded: ["other"]),
                                                 AgentConnection(name: "b", scope: .selected, roles: ["entry": .control])])
        list.adopt("d1", for: "entry")
        list.adopt("d2", for: "other")
        XCTAssertEqual(list.connections.map { $0.role(on: "d1") }, [.view, .control])
        XCTAssertNil(list.connections[0].role(on: "d2"))
        XCTAssertNil(list.connections[1].role(on: "entry"))
        var twice = AgentConnection(name: "c", scope: .selected, roles: ["d1": .admin, "entry": .view])
        twice.adopt("d1", for: "entry")
        XCTAssertEqual(twice.roles, ["d1": .view])
    }

    func testDeletedConnectionLeavesNoGrant() {
        var list = AgentAccessList(connections: [AgentConnection(id: "c", name: "blitzkvm")])
        list.add(AgentGrant(connectionID: "c", deviceID: "d1", tokenID: "t1", role: .control))
        list.connections = []
        list.dropExcess()
        XCTAssertTrue(list.grants.isEmpty)
        XCTAssertEqual(list.work(on: "d1").revoke, ["t1"])
        XCTAssertEqual(list.work(on: "d2").revoke, [])
    }

    func testFileRoundTripAndUnreadableFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/agents.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(try AgentAccessList.load(from: url), AgentAccessList())
        let list = AgentAccessList(connections: [AgentConnection(name: "blitzkvm", roles: ["d": .view])],
                                   grants: [AgentGrant(connectionID: "c", deviceID: "d", tokenID: "t", role: .view)],
                                   revocations: [AgentRevocation(deviceID: "d", tokenID: "x")])
        try list.save(to: url)
        XCTAssertEqual(try AgentAccessList.load(from: url), list)
        // Without the keys that came later.
        try Data(#"{"connections":[{"id":"c","name":"a","scope":"all","role":"view","roles":{}}],"grants":[],"revocations":[{"deviceID":"d","tokenID":"t"}]}"#.utf8).write(to: url)
        XCTAssertEqual(try AgentAccessList.load(from: url).connections, [AgentConnection(id: "c", name: "a", role: .view)])
        try Data(#"{"version":2,"connections":[],"grants":[],"revocations":[],"knownDevices":[],"more":1}"#.utf8).write(to: url)
        XCTAssertThrowsError(try AgentAccessList.load(from: url), "a newer version's")
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try AgentAccessList.load(from: url))
    }

    func testPresence() {
        var presence = AgentPresence()
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(presence.isIdle)
        presence.acted("a", action: "Took a screenshot", at: start)
        presence.acted("b", action: "Pressed keys", at: start + 5)
        presence.acted("a", action: "Clicked", at: start + 10)
        XCTAssertEqual(presence.agents.map(\.name), ["a", "b"])
        XCTAssertFalse(presence.expire(at: start + 24))
        XCTAssertTrue(presence.expire(at: start + 25))
        XCTAssertEqual(presence.agents.map(\.name), ["a"])
        presence.expire(at: start + 60)
        XCTAssertTrue(presence.isIdle)
        presence.personHasControl = true
        XCTAssertFalse(presence.isIdle)
    }
}
