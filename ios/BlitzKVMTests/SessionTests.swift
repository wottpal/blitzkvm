import ApprovalKit
import SwiftUI
import XCTest
@testable import BlitzKVM

/// The session without the network: pairing state from an invite and a
/// roster, pushed requests, the review of a real OpenRequest, removal.
@MainActor
final class SessionTests: XCTestCase {
    func pairedSession(_ f: Fixture) throws -> ApproverSession {
        let session = ApproverSession(keys: f.phone, store: MemoryBlobStore(), name: "iPhone", file: nil)
        let invite = try XCTUnwrap(PairingCode.invite(from: try f.inviteCode()))
        _ = try session.center.join(invite)
        XCTAssertFalse(session.isAdmitted(f.brokerID))
        session.center.receive(box: try f.rosterBox(), from: f.brokerID)
        XCTAssertTrue(session.isAdmitted(f.brokerID))
        return session
    }

    func testPushedRequestReachesTheReview() throws {
        let f = try Fixture()
        let session = try pairedSession(f)
        let ask = f.ask(grantable: true)
        let id = session.receive(push: f.userInfo(box: try f.requestBox(ask)))
        XCTAssertEqual(id, ask.id)
        let r = try XCTUnwrap(session.center.requests.first)
        XCTAssertEqual(r.id, ask.id)
        let c = ApprovalSummary(r, broker: session.center.broker(r.brokerID), passwordStored: false)
        XCTAssertEqual(c.targetName, "Mac mini")
        XCTAssertEqual(c.brokerName, "Desk JetKVM")
        XCTAssertEqual(c.code, r.verified.code)
        XCTAssertTrue(c.canGrant)
        XCTAssertEqual(ApprovalSummary.thisDevice, "this iPhone")

        // The same push again (the outbox repeats it): still one request.
        session.receive(push: f.userInfo(box: try f.requestBox(ask)))
        XCTAssertEqual(session.center.requests.count, 1)
    }

    /// Unlock, approve, unlocked: the note and the review's polling follow
    /// the request until the JetKVM said how it ended.
    func testAnUnlockIsFollowedToItsEnd() throws {
        let f = try Fixture()
        let session = try pairedSession(f)
        let target = f.targetKey.id, asked = Date()
        func request() -> OpenRequest? { session.unlockRequest(brokerID: f.brokerID, target: target, since: asked) }
        func note(_ sent: SentDecision? = nil) -> String { UnlockNote.text(request(), sent: sent, target: "Mac mini") }
        func receive(_ state: String, note: String = "") throws {
            let id = try XCTUnwrap(request()?.id)
            session.center.receive(box: try f.box(["op": "status", "id": id, "state": state, "by": f.phone.id, "note": note]), from: f.brokerID)
        }
        XCTAssertTrue(note().hasPrefix("Asked Mac mini"))
        session.center.receive(box: try f.requestBox(f.ask(kind: Kind.unlock, title: "Unlock Mac mini", secret: SecretKind.mac)), from: f.brokerID)
        XCTAssertEqual(note(), "Mac mini is locked. Approve its request to unlock it.")
        XCTAssertEqual(note(.sending(approving: true)), "Sending your answer…")
        XCTAssertEqual(note(.approved(grant: false)), "Answer sent. Waiting for the JetKVM…")
        try receive("approved")
        XCTAssertEqual(note(), "Approved. The JetKVM unlocks Mac mini…")
        XCTAssertEqual(request()?.awaitsBroker(), true, "polling goes on: \"done\" comes without a push")
        try receive("done", note: "unlocked")
        XCTAssertEqual(note(), "Mac mini is unlocked.")
        XCTAssertEqual(request()?.awaitsBroker(), false)
        // An unlock asked for later isn't this one.
        XCTAssertNil(session.unlockRequest(brokerID: f.brokerID, target: target, since: Date()))
    }

    func testNotificationRequestKeyWins() throws {
        let f = try Fixture()
        let session = try pairedSession(f)
        var info = f.userInfo(box: nil)
        info[AppConfig.requestKey] = "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(session.receive(push: info), "0123456789abcdef0123456789abcdef")
    }

    func testTargetsAndApproverNames() throws {
        let f = try Fixture()
        let session = try pairedSession(f)
        XCTAssertEqual(session.targets.map(\.target.name), ["Mac mini"])
        XCTAssertEqual(session.approverName(f.owner.id, brokerID: f.brokerID), "Studio Mac")
        XCTAssertEqual(session.approverName(f.phone.id, brokerID: f.brokerID), "this iPhone")
        XCTAssertNil(session.approverName(nil, brokerID: f.brokerID))
    }

    func testRemovingAJetKVMForgetsItsPasswords() throws {
        let f = try Fixture()
        let session = try pairedSession(f)
        let target = f.targetKey.id
        try session.vault.store("pässwörd", target: target, kind: SecretKind.mac)
        XCTAssertTrue(session.hasPassword(target: target, kind: SecretKind.mac))
        session.remove(try XCTUnwrap(session.center.broker(f.brokerID)))
        XCTAssertTrue(session.center.brokers.isEmpty)
        XCTAssertFalse(session.hasPassword(target: target, kind: SecretKind.mac))
    }

    func testPairingWithoutRelayFailsBeforeJoining() async throws {
        let f = try Fixture()
        let session = ApproverSession(keys: f.phone, store: MemoryBlobStore(), name: "iPhone", file: nil)
        var invite = try XCTUnwrap(PairingCode.invite(from: try f.inviteCode()))
        invite.relay = nil
        session.pair(invite, name: "iPhone")
        for _ in 0..<50 where session.pairing == .idle { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.pairing, .failed(ApproverSession.noRelayMessage("Desk JetKVM")))
        XCTAssertTrue(session.center.brokers.isEmpty, "nothing is remembered")
    }

    /// The screens Settings opens need the session too: without it, SwiftUI
    /// ends the app.
    func testSettingsOpensPairedJetKVMsAndPasswords() async throws {
        let model = AppModel(session: try pairedSession(try Fixture()))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for (row, title) in [("Paired JetKVMs", "Approvals"), ("Mac mini", "Mac mini")] {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: SettingsView().environment(model))
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            // Approvals and Passwords come after Control and Privacy, one row each.
            let path = IndexPath(item: 0, section: row == "Mac mini" ? 3 : 2)
            var shown: UICollectionView?
            for _ in 0..<200 where shown == nil {
                try await Task.sleep(for: .milliseconds(50))
                shown = Self.find(UICollectionView.self, in: window).flatMap { $0.numberOfSections > path.section ? $0 : nil }
            }
            let list = try XCTUnwrap(shown, "Settings shows \(row)")
            list.scrollToItem(at: path, at: .centeredVertically, animated: false)
            list.layoutIfNeeded()
            list.delegate?.collectionView?(list, didSelectItemAt: path)
            var opened: String?
            for _ in 0..<200 where opened != title {
                try await Task.sleep(for: .milliseconds(50))
                opened = Self.find(UINavigationBar.self, in: window)?.topItem?.title
            }
            XCTAssertEqual(opened, title, "\(row) opens")
        }
    }

    private static func find<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        if let v = view as? V { return v }
        for sub in view.subviews { if let v = find(type, in: sub) { return v } }
        return nil
    }
}
