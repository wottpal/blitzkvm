@testable import BlitzKVM
import JetKVMCore
import XCTest

/// A JetKVM's side of agent access, in memory.
@MainActor
private final class FakeJetKVM: AgentCalls {
    var enabled = false
    var tokens: [(id: String, role: String)] = []
    var calls: [String] = []
    /// The roles that tokens were asked for with.
    var asked: [String] = []
    var failing: Set<String> = []
    /// Runs while a call is on its way.
    var during: [String: () -> Void] = [:]
    private var next = 0

    private func run(_ method: String) async throws {
        calls.append(method)
        await Task.yield()
        during[method]?()
        if failing.contains(method) { throw EngineError(message: "storage is full") }
    }

    func call(_ method: String, params: JSONValue?) async throws {
        try await run(method)
        if method == "setApiAccessEnabled", case .bool(let on)? = params?["enabled"] { enabled = on }
        if method == "revokeApiToken", case .string(let id)? = params?["id"] {
            guard tokens.contains(where: { $0.id == id }) else { throw EngineError(message: "unknown token: \(id)") }
            tokens.removeAll { $0.id == id }
        }
    }

    func call<T: Decodable>(_ method: String, params: JSONValue?, as type: T.Type) async throws -> T {
        if method == "createApiToken", case .string(let role)? = params?["role"] { asked.append(role) }
        var answer: [String: Any] = ["enabled": enabled, "personControl": false, "tokens": tokens.map { ["id": $0.id, "name": $0.id, "role": $0.role] }]
        try await run(method)
        if method == "createApiToken", case .string(let role)? = params?["role"] {
            next += 1
            tokens.append(("t\(next)", role))
            answer = ["id": "t\(next)", "token": "jk_\(next)"]
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: answer))
    }
}

/// The service with a stand-in for the JetKVM and the Keychain.
@MainActor
final class AgentsServiceUnitTests: XCTestCase {
    private final class Secrets { var items: [String: String] = [:]; var failsToStore = false; var failsToDelete = false }

    private var folder: URL!
    private var url: URL { folder.appendingPathComponent("agents.json") }
    private let secrets = Secrets()
    private let kvm = FakeJetKVM()
    private lazy var service = make()
    private let mini = Device(id: "entry", name: "Mac mini", addresses: ["192.168.1.40"], deviceID: "d1")

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private func make() -> AgentsService {
        AgentsService(url: url, secrets: AgentSecrets(store: { [secrets] in
            if !secrets.failsToStore { secrets.items[$1] = $0 }
            return !secrets.failsToStore
        }, delete: { [secrets] in
            if !secrets.failsToDelete { secrets.items[$0] = nil }
            return !secrets.failsToDelete
        }, accounts: { [secrets] in Array(secrets.items.keys) }), computer: "Test Mac")
    }

    /// Lets the service's tasks run until nothing works any more.
    private func settle() async {
        for _ in 0..<200 { await Task.yield() }
        while service.states.values.contains(where: { $0.values.contains(.working) }) { await Task.yield() }
        for _ in 0..<50 { await Task.yield() }
    }

    /// One JetKVM, connected, with a connection to all.
    private func start(_ role: AgentRole = .control) async throws -> AgentConnection {
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        XCTAssertTrue(service.save(AgentConnection(name: "agent", role: role)))
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), [role.rawValue])
        return try XCTUnwrap(service.connections.first)
    }

    private func lock(_ on: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: on ? 0o500 : 0o700], ofItemAtPath: folder.path)
    }

    /// Memory, file, Keychain and JetKVM agree.
    private func assertConsistent(_ what: String = "", line: UInt = #line) throws {
        XCTAssertEqual(service.list, try AgentAccessList.load(from: url), what, line: line)
        XCTAssertEqual(Set(service.list.grants.map(\.account)), Set(secrets.items.keys), what, line: line)
    }

    // MARK: Tests

    func testNoAgentsAsksOnce() async throws {
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.calls, ["getApiAccess"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testFirstConnectionTurnsAccessOn() async throws {
        _ = try await start()
        XCTAssertTrue(kvm.enabled)
        try assertConsistent()
    }

    /// Someone turned access off while there were tokens: creating another
    /// connection doesn't let those in again.
    func testAccessTurnedOffStaysOff() async throws {
        _ = try await start()
        kvm.enabled = false
        service.save(AgentConnection(name: "second"))
        await settle()
        XCTAssertFalse(kvm.enabled)
        XCTAssertEqual(kvm.tokens.count, 1)
        let second = try XCTUnwrap(service.connections.last)
        guard case .failed(let why)? = service.states[second.id]?["d1"] else { return XCTFail("\(service.states)") }
        XCTAssertTrue(why.contains("Agent access is off"), why)
        // Turned on by the person, it goes on.
        service.setAccess(true, for: service.devices[0])
        await settle()
        XCTAssertEqual(service.states[second.id]?["d1"], .ready)
    }

    /// The role was set before the JetKVM's own ID was known.
    func testRoleOfAnUnknownJetKVMFollowsItsID() async throws {
        var new = mini
        new.deviceID = nil
        service.update(library: [new])
        service.save(AgentConnection(name: "a", role: .admin, roles: [service.devices[0].id: .view]))
        service.save(AgentConnection(name: "b", scope: .selected, roles: [service.devices[0].id: .control]))
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view", "control"])
    }

    /// An editor that was open while its connection changed.
    func testAnOldDraftUndoesNothing() async throws {
        var draft = try await start()
        service.revoke(try XCTUnwrap(service.access["d1"]?.tokens.first), on: service.devices[0])
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        draft.name = "renamed"
        XCTAssertFalse(service.save(draft))
        XCTAssertNotNil(service.error)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)

        let deleted = try XCTUnwrap(service.connections.first)
        service.delete(deleted)
        XCTAssertFalse(service.save(deleted))
        XCTAssertEqual(service.connections, [])
        try assertConsistent()
    }

    func testRevokedAloneComesBackAlone() async throws {
        let first = try await start()
        service.save(AgentConnection(name: "second"))
        await settle()
        let second = service.connections[1]
        kvm.tokens = []
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0, "nobody asked")
        service.finish(service.devices[0], for: second)
        await settle()
        XCTAssertEqual(service.states[second.id]?["d1"], .ready)
        XCTAssertNotEqual(service.states[first.id]?["d1"], .ready)
        XCTAssertEqual(kvm.tokens.count, 1)
        service.finish(service.devices[0])
        await settle()
        XCTAssertEqual(service.states[first.id]?["d1"], .ready)
        try assertConsistent()
    }

    /// Deleted from the library, or taken away, while the JetKVM makes the
    /// token.
    func testChangesWhileATokenIsMade() async throws {
        for change in ["library", "connection", "role"] {
            kvm.tokens = []
            service.update(library: [mini])
            service.connected("d1", engine: kvm)
            kvm.during["createApiToken"] = { [service, kvm] in
                kvm.during = [:]
                switch change {
                case "library": service.update(library: [])
                case "connection": service.delete(service.connections[0])
                default:
                    var lower = service.connections[0]
                    lower.role = .view
                    service.save(lower)
                }
            }
            service.save(AgentConnection(name: "a", role: .admin))
            await settle()
            XCTAssertEqual(kvm.tokens.map(\.role), change == "role" ? ["view"] : [], change)
            XCTAssertEqual(service.list.revocations, [], change)
            try assertConsistent(change)
            service.connections.forEach(service.delete)
            await settle()
        }
    }

    /// The JetKVM makes no new token: the old one that could do more is gone
    /// all the same.
    func testALowerRoleCountsEvenIfCreatingFails() async throws {
        var connection = try await start(.admin)
        kvm.failing = ["createApiToken"]
        connection.role = .view
        service.save(connection)
        XCTAssertEqual(secrets.items, [:], "at once")
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        guard case .failed? = service.states[connection.id]?["d1"] else { return XCTFail("\(service.states)") }
        try assertConsistent()
    }

    func testAFailedRevokeIsShownAndTriedAgain() async throws {
        let connection = try await start()
        kvm.failing = ["revokeApiToken"]
        service.delete(connection)
        await settle()
        XCTAssertEqual(secrets.items, [:])
        XCTAssertTrue(service.error?.contains("couldn't be revoked yet") == true, service.error ?? "nil")
        XCTAssertEqual(service.access["d1"]?.tokens.count, 1, "still listed")
        XCTAssertEqual(service.list.revocations.count, 1)
        kvm.failing = []
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        XCTAssertEqual(service.list.revocations, [])
    }

    /// No change is half made when the file can't be written.
    func testFailedSavesChangeNothing() async throws {
        let connection = try await start()
        let before = service.list
        try lock(true)
        service.delete(connection)
        XCTAssertNotNil(service.error)
        XCTAssertEqual(service.connections, [connection])
        service.update(library: [])
        XCTAssertEqual(service.list, before)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 1)
        try assertConsistent()
        // Creating: the JetKVM keeps no token that this Mac doesn't know.
        service.update(library: [mini])
        try lock(false)
        kvm.during["createApiToken"] = { [self] in try? lock(true) }
        service.save(AgentConnection(name: "second"))
        await settle()
        try lock(false)
        XCTAssertEqual(kvm.tokens.count, 1)
        XCTAssertEqual(secrets.items.count, 1)
        // And it works again afterwards.
        kvm.during = [:]
        service.update(library: [])
        XCTAssertEqual(secrets.items, [:])
        try assertConsistent()
    }

    /// Turned off by a person, it stays so while roles change and tokens go.
    func testAccessTurnedOffSurvivesALowerRole() async throws {
        var connection = try await start(.admin)
        service.setAccess(false, for: service.devices[0])
        await settle()
        connection.role = .view
        XCTAssertTrue(service.save(connection))
        await settle()
        XCTAssertFalse(kvm.enabled)
        XCTAssertEqual(kvm.tokens.count, 0)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertFalse(kvm.enabled, "also with no token left")
        service.setAccess(true, for: service.devices[0])
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
    }

    func testANewRoleDoesNotBringBackARevokedToken() async throws {
        var connection = try await start(.admin)
        kvm.tokens = []
        service.connected("d1", engine: kvm)
        await settle()
        for role in [AgentRole.view, .control, .admin] {
            connection = try XCTUnwrap(service.connections.first)
            connection.role = role
            XCTAssertTrue(service.save(connection))
            await settle()
            XCTAssertEqual(kvm.tokens.count, 0, role.rawValue)
        }
        connection = try XCTUnwrap(service.connections.first)
        connection.role = .view
        service.save(connection)
        service.finish(service.devices[0], for: connection)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
        try assertConsistent()
    }

    /// The ID couldn't be saved: no token by the wrong role meanwhile.
    /// The library has the JetKVM twice: the screens see one, with both IDs.
    func testAddedTwiceIsOneJetKVM() async throws {
        var second = mini
        second.id = "entry2"
        service.update(library: [mini, second])
        XCTAssertEqual(service.devices.map(\.id), ["d1"])
        XCTAssertEqual(service.devices[0].entryIDs, ["entry", "entry2"])
    }

    func testAnIDThatCannotBeSavedMakesNoToken() async throws {
        var new = mini
        new.deviceID = nil
        service.update(library: [new])
        service.save(AgentConnection(name: "a", role: .admin, roles: [new.id: .view]))
        try lock(true)
        service.update(library: [mini])
        XCTAssertNotNil(service.error)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        try lock(false)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
    }

    /// Another JetKVM's ID can't be saved: revoking here goes on.
    func testRevokingDoesNotWaitForAnotherJetKVMsID() async throws {
        let connection = try await start(.admin)
        service.disconnected("d1", engine: kvm)
        var other = Device(id: "entry2", name: "PC", addresses: ["192.168.1.41"])
        service.update(library: [mini, other])
        service.save(AgentConnection(name: "b", scope: .selected, roles: ["entry2": .view]))
        service.delete(connection)
        try lock(true)
        other.deviceID = "d2"
        service.update(library: [mini, other])
        service.connected("d1", engine: kvm)
        await settle()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(kvm.tokens.count, 0)
    }

    /// Off with another Mac's token at first sight, then that one goes too.
    func testAccessFirstSeenOffWithTokensStaysOff() async throws {
        kvm.tokens = [("theirs", "control")]
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        service.save(AgentConnection(name: "a"))
        await settle()
        XCTAssertFalse(kvm.enabled)
        kvm.tokens = []
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertFalse(kvm.enabled)
        XCTAssertEqual(kvm.tokens.count, 0)
    }

    /// Revoked on the JetKVM while this Mac was away, and then the role was
    /// lowered here: that asks for no new token.
    func testRevokedWhileAwayStaysRevokedAfterALowerRole() async throws {
        var connection = try await start(.admin)
        service.disconnected("d1", engine: kvm)
        kvm.tokens = []
        connection.role = .view
        XCTAssertTrue(service.save(connection))
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        guard case .failed(let why)? = service.states[connection.id]?["d1"] else { return XCTFail("\(service.states)") }
        XCTAssertTrue(why.contains("revoked on the JetKVM"), why)
        service.finish(service.devices[0])
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
        XCTAssertEqual(service.list.revocations, [])
        try assertConsistent()
    }

    /// Lowered while away and not revoked there: it gets its new token.
    func testLowerRoleWhileAwayGetsItsToken() async throws {
        var connection = try await start(.admin)
        service.disconnected("d1", engine: kvm)
        connection.role = .view
        service.save(connection)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
        try assertConsistent()
    }

    /// That it was revoked there can't be saved: no token, now or once
    /// saving works again.
    func testRevokedWhileAwayWithFailingSaves() async throws {
        for unlocksWhile in ["createApiToken", "getApiAccess", "never"] {
            kvm.tokens = []
            service.update(library: [mini])
            service.save(AgentConnection(name: "a", role: .admin))
            service.connected("d1", engine: kvm)
            await settle()
            var connection = try XCTUnwrap(service.connections.first)
            service.disconnected("d1", engine: kvm)
            kvm.tokens = []
            connection.role = .control
            XCTAssertTrue(service.save(connection))
            try lock(true)
            var reads = 0
            kvm.during[unlocksWhile] = { [self] in
                reads += 1
                if unlocksWhile == "createApiToken" || reads == 2 { try? lock(false) }
            }
            service.connected("d1", engine: kvm)
            await settle()
            XCTAssertEqual(kvm.tokens.count, 0, unlocksWhile)
            try lock(false)
            kvm.during = [:]
            service.connected("d1", engine: kvm)
            await settle()
            XCTAssertEqual(kvm.tokens.count, 0, "\(unlocksWhile), later")
            XCTAssertEqual(service.list.grants.first?.revokedElsewhere, true, unlocksWhile)
            service.finish(service.devices[0])
            await settle()
            XCTAssertEqual(kvm.tokens.map(\.role), ["control"], unlocksWhile)
            service.delete(service.connections[0])
            await settle()
        }
    }

    func testAccessSeenOffBeforeTheFirstConnectionStaysOff() async throws {
        kvm.tokens = [("theirs", "admin")]
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        await settle()
        kvm.tokens = []
        service.save(AgentConnection(name: "a"))
        await settle()
        XCTAssertFalse(kvm.enabled)
    }

    func testASelectedJetKVMGetsItsTokenOnceItsIDIsSaved() async throws {
        var new = mini
        new.deviceID = nil
        service.update(library: [new])
        service.save(AgentConnection(name: "a", scope: .selected, roles: [new.id: .view]))
        try lock(true)
        service.update(library: [mini])
        try lock(false)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
        try assertConsistent()
    }

    /// The JetKVM's ID arrives while its tokens are read or made, and can't
    /// be saved: no token by the wrong role, not even for a moment.
    func testAnIDThatArrivesMidway() async throws {
        for when in ["getApiAccess", "setApiAccessEnabled", "createApiToken"] {
            kvm.enabled = false
            kvm.tokens = []
            var entry = Device(id: "entry-\(when)", name: "Mac mini", addresses: ["192.168.1.40"])
            service.update(library: [entry])
            service.save(AgentConnection(name: "a", role: .admin, roles: [entry.id: .view]))
            // The window knows the ID before the library does.
            var other = mini
            other.id = "same-jetkvm"
            service.update(library: [entry, other])
            entry.deviceID = "d1"
            var saved: [AgentRole] = []
            kvm.during[when] = { [self] in
                kvm.during = [when: { [self] in saved += (try? AgentAccessList.load(from: url))?.grants.map(\.role) ?? [] }]
                try? lock(true)
                service.update(library: [entry])
            }
            service.connected("d1", engine: kvm)
            await settle()
            XCTAssertFalse(saved.contains(.admin), when)
            // Only one that was asked for already can have the old role.
            XCTAssertEqual(kvm.asked, when == "createApiToken" ? ["admin"] : [], when)
            kvm.asked = []
            XCTAssertFalse(kvm.tokens.contains { $0.role == "admin" }, "\(when): \(kvm.tokens)")
            XCTAssertEqual(service.list.grants, [], when)
            kvm.during = [:]
            try lock(false)
            service.connected("d1", engine: kvm)
            await settle()
            XCTAssertEqual(kvm.tokens.map(\.role), ["view"], when)
            kvm.asked = []
            service.connections.forEach(service.delete)
            service.update(library: [])
            await settle()
            service.disconnected("d1", engine: kvm)
            service = make() // as if access had never been on
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// That access was seen off with tokens couldn't be saved.
    func testAccessSeenOffCountsWithoutBeingSaved() async throws {
        service.update(library: [mini])
        service.save(AgentConnection(name: "a", scope: .selected))
        kvm.tokens = [("theirs", "admin")]
        try lock(true)
        service.connected("d1", engine: kvm)
        await settle()
        try lock(false)
        kvm.tokens = []
        service.save(AgentConnection(name: "b"))
        await settle()
        XCTAssertFalse(kvm.enabled)
    }

    /// A token this Mac revoked, whose entry couldn't leave the list, isn't
    /// taken for one that someone else revoked.
    func testOwnRevokingIsNotSomeoneElses() async throws {
        var connection = try await start(.admin)
        kvm.during["revokeApiToken"] = { [self] in
            kvm.during = [:]
            try? lock(true)
        }
        connection.role = .view
        service.save(connection)
        await settle()
        try lock(false)
        service.connected("d1", engine: kvm)
        await settle()
        XCTAssertEqual(kvm.tokens.map(\.role), ["view"])
        try assertConsistent()
    }

    /// Taken away, then included again: with a token of its own.
    func testTakenAwayAndIncludedAgain() async throws {
        _ = try await start()
        service.revoke(try XCTUnwrap(service.access["d1"]?.tokens.first), on: service.devices[0])
        await settle()
        var connection = try XCTUnwrap(service.connections.first)
        XCTAssertEqual(connection.scope, .all)
        XCTAssertEqual(service.leftOut(of: connection).map(\.id), ["d1"])
        XCTAssertEqual(kvm.tokens.count, 0)
        connection.include("d1")
        XCTAssertTrue(service.save(connection))
        await settle()
        XCTAssertEqual(service.leftOut(of: connection), [])
        XCTAssertEqual(kvm.tokens.map(\.role), ["control"])
        try assertConsistent()
    }

    func testAddedAgainWhileConnected() async throws {
        let connection = try await start()
        service.update(library: [])
        await settle()
        for _ in 0..<200 { await Task.yield() }
        service.update(library: [mini])
        await settle()
        XCTAssertEqual(service.states[connection.id]?["d1"], .ready)
        XCTAssertEqual(kvm.tokens.count, 1)
        try assertConsistent()
    }

    func testDeletedWhileConnectedIsRevokedAtOnce() async throws {
        _ = try await start()
        service.update(library: [])
        await settle()
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(kvm.tokens.count, 0)
        XCTAssertEqual(service.list.revocations, [])
        try assertConsistent()
    }

    func testNoFileWithoutAgents() async throws {
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        kvm.enabled = true
        await settle()
        service.update(library: [])
        await settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAFullKeychainLeavesNoToken() async throws {
        secrets.failsToStore = true
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        service.save(AgentConnection(name: "a"))
        await settle()
        XCTAssertEqual(kvm.tokens.count, 0)
        XCTAssertEqual(service.list.grants, [])
    }

    /// A secret without a grant (a crash, a failed deletion) goes at launch.
    func testLeftSecretsGoAtLaunch() async throws {
        _ = try await start()
        secrets.items["d1/left"] = "jk_left"
        service = make()
        service.update(library: [mini])
        XCTAssertEqual(secrets.items.count, 1)
        try assertConsistent()
    }

    /// The device list couldn't be read in full: nothing counts as deleted.
    func testAnIncompleteLibraryDeletesNothing() async throws {
        _ = try await start()
        service.update(library: [], complete: false)
        XCTAssertEqual(service.list.grants.count, 1)
        XCTAssertEqual(secrets.items.count, 1)
    }

    func testANewerFileIsLeftAlone() async throws {
        let newer = Data(#"{"version":2,"connections":[],"grants":[],"revocations":[],"knownDevices":[],"more":true}"#.utf8)
        try newer.write(to: url)
        secrets.items["d1/theirs"] = "jk_theirs"
        service.update(library: [mini])
        service.connected("d1", engine: kvm)
        XCTAssertFalse(service.save(AgentConnection(name: "a")))
        XCTAssertNotNil(service.error)
        await settle()
        XCTAssertEqual(try Data(contentsOf: url), newer)
        XCTAssertEqual(secrets.items.count, 1)
        XCTAssertFalse(kvm.calls.contains("createApiToken"))
    }
}
