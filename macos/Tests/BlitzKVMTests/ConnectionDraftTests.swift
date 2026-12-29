@testable import BlitzKVM
import JetKVMCore
import XCTest

/// What the connection editor saves.
final class ConnectionDraftTests: XCTestCase {
    private let devices = [AgentDevice(id: "d1", name: "Mac mini"), AgentDevice(id: "d2", name: "PC")]

    private func draft(_ connection: AgentConnection) -> ConnectionDraft {
        ConnectionDraft(connection, devices: devices)
    }

    func testAnUntouchedDraftIsTheOriginal() {
        for original in [AgentConnection(name: "a"), AgentConnection(name: "a", role: .admin, roles: ["d1": .view], excluded: ["d2"]),
                         AgentConnection(name: "a", scope: .selected, role: .view, roles: ["d1": .view, "d2": .control])] {
            XCTAssertEqual(draft(original).result, original)
        }
    }

    func testNoAccessStaysSoWhenSwitchingToSelected() {
        var draft = draft(AgentConnection(name: "a"))
        draft.choose(.none, for: "d2")
        XCTAssertEqual(draft.choice("d2"), .none)
        XCTAssertNil(draft.result.role(on: "d2"))
        XCTAssertEqual(draft.result.role(on: "new"), .control)
        draft.connection.scope = .selected
        XCTAssertEqual(draft.selected, ["d1"])
        XCTAssertNil(draft.result.role(on: "d2"))
        // Checked there, it is in for all too.
        draft.select("d2", true)
        draft.connection.scope = .all
        XCTAssertEqual(draft.result.role(on: "d2"), .control)
        XCTAssertEqual(draft.result.excluded, [])
    }

    func testChoicesPerJetKVM() {
        var draft = draft(AgentConnection(name: "a", excluded: ["d1"]))
        draft.choose(.role(.view), for: "d1")
        XCTAssertEqual(draft.result.role(on: "d1"), .view)
        XCTAssertEqual(draft.result.excluded, [])
        draft.choose(.standard, for: "d1")
        XCTAssertEqual(draft.result, AgentConnection(id: draft.connection.id, name: "a"))
    }

    /// Admin was asked for one thing; what is there now is another.
    func testAConfirmationIsForWhatItShowed() {
        let shown = ["e1", "e2"].map { AgentDevice(id: $0, name: $0, entryIDs: [$0], isKnown: false) }
        let merged = [AgentDevice(id: "d3", name: "e1", entryIDs: ["e1", "e2"])]
        let original = AgentConnection(name: "a")
        var draft = ConnectionDraft(original, devices: shown)
        draft.connection.scope = .selected
        draft.select("e2", false)
        draft.choose(.role(.admin), for: "e1")
        let asked = draft.result
        XCTAssertTrue(draft.isStill(asked))
        draft.follow(merged)
        XCTAssertFalse(draft.isStill(asked), "stale")
        XCTAssertFalse(ConnectionDraft(original, devices: merged).isStill(asked), "started over")
        // Also when a plain ID arrives: the sheet named the old one.
        var plain = ConnectionDraft(original, devices: shown)
        plain.choose(.role(.admin), for: "e1")
        let before = plain.result
        plain.follow([AgentDevice(id: "d1", name: "e1", entryIDs: ["e1"]), shown[1]])
        XCTAssertFalse(plain.isStill(before))
    }

    /// Whatever IDs arrive while the editor is open: the untouched draft is
    /// what is saved already, or can't be saved.
    func testAnUntouchedDraftIsWhatIsSaved() {
        var random = SystemRandomNumberGenerator()
        var saves = 0
        for round in 0..<20_000 {
            func role() -> AgentRole { AgentRole.allCases.randomElement(using: &random)! }
            func maybe(_ n: Int) -> Bool { Int.random(in: 0..<n, using: &random) == 0 }
            // d1 may be in the library, or only in the connection still.
            let isKnown = maybe(3), entries = ["e1", "e2", "e3"], shown = entries + (isKnown ? ["d1"] : [])
            var connection = AgentConnection(name: "a", scope: maybe(2) ? .all : .selected, role: role())
            for id in entries + ["d1"] where !maybe(id == "d1" && !isKnown ? 2 : 3) { connection.roles[id] = role() }
            if connection.scope == .all { for id in entries + ["d1"] where maybe(5) { connection.excluded.insert(id) } }
            var draft = ConnectionDraft(connection, devices: shown.map { AgentDevice(id: $0, name: $0, entryIDs: [$0 == "d1" ? "e0" : $0]) })
            var list = AgentAccessList(connections: [connection], knownDevices: isKnown ? ["d1"] : [])
            var ids: Set<String> = isKnown ? ["e0"] : [], left = entries
            // e1, and at times e2 later or at once, is the JetKVM d1.
            for step in maybe(2) ? [["e1"]] : maybe(2) ? [["e1"], ["e2"]] : [["e1", "e2"]] {
                for entry in step {
                    list.adopt("d1", for: entry)
                    ids.insert(entry)
                    left.removeAll { $0 == entry }
                }
                list.knownDevices.insert("d1")
                draft.follow([AgentDevice(id: "d1", name: "d1", entryIDs: ids)] + left.map { AgentDevice(id: $0, name: $0, entryIDs: [$0]) })
            }
            guard !draft.isStale else { continue }
            saves += 1
            for id in ["d1", "new"] + left {
                XCTAssertEqual(draft.result.role(on: id), list.connections[0].role(on: id), "round \(round) \(id), from \(connection)")
            }
        }
        XCTAssertGreaterThan(saves, 1000, "a plain new ID doesn't stop anybody")
    }

    /// The JetKVM connects while the editor is open: what shows is what is
    /// saved.
    func testAnIDLearnedWhileEditing() {
        let before = AgentDevice(id: "entry", name: "New", entryIDs: ["entry"], isKnown: false)
        let after = AgentDevice(id: "d3", name: "New", entryIDs: ["entry"])
        var draft = ConnectionDraft(AgentConnection(name: "a", scope: .selected, role: .admin, roles: ["entry": .view]), devices: [before])
        draft.follow([after])
        XCTAssertFalse(draft.isStale)
        XCTAssertEqual(draft.selected, ["d3"])
        XCTAssertEqual(draft.result.roles, ["d3": .view])
        draft.select("d3", false)
        XCTAssertEqual(draft.result.roles, [:])

        // Two entries turn out to be one JetKVM: nobody can tell what was meant.
        let twice = ["entry", "entry2"].map { AgentDevice(id: $0, name: $0, entryIDs: [$0], isKnown: false) }
        var both = ConnectionDraft(AgentConnection(name: "a", scope: .selected, roles: ["entry": .control, "entry2": .control]), devices: twice)
        both.follow([AgentDevice(id: "d3", name: "entry", entryIDs: ["entry", "entry2"])])
        XCTAssertTrue(both.isStale)

        var all = ConnectionDraft(AgentConnection(name: "a", excluded: ["entry"]), devices: [before])
        all.follow([after])
        XCTAssertEqual(all.choice("d3"), .none)
        XCTAssertNil(all.result.role(on: "d3"))
    }
}
