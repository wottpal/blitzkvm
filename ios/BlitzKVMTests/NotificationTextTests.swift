import ApprovalKit
import UserNotifications
import XCTest
@testable import BlitzKVM

/// What the notification service extension shows for a push.
final class NotificationTextTests: XCTestCase {
    func text(_ f: Fixture, _ userInfo: [AnyHashable: Any], brokers: [PairedBroker]? = nil, now: Int64? = nil) throws -> NotificationText? {
        let push = try XCTUnwrap(ApprovalPush(userInfo: userInfo))
        return PushedMessage(push, seal: f.phone.seal, brokers: try brokers ?? [f.pairedBroker()], now: now ?? f.now)
            .map(NotificationText.init)
    }

    func testRequestShowsTargetTitleAndCode() throws {
        let f = try Fixture()
        let ask = f.ask()
        let askEnv = try f.askEnvelope(ask)
        let box = try f.box(["op": "request", "request": try f.json(try f.requestEnvelope(askEnv))])
        let text = try XCTUnwrap(try text(f, f.userInfo(box: box)))
        XCTAssertEqual(text.title, "Mac mini: sudo shutdown -r now")
        XCTAssertEqual(text.body, "Code \(Wire.code(askDigest: askEnv.digest)) · sudo")
        XCTAssertEqual(text.thread, f.brokerID)
        XCTAssertEqual(text.requestID, ask.id)
        XCTAssertEqual(text.body.count, "Code 00 · sudo".count, "two-digit code")
    }

    /// The Watch approves from a notification only without a password, and
    /// shows there what the short text leaves out.
    func testWhatTheWatchGets() throws {
        let f = try Fixture()
        func text(_ secret: String, signer: String) throws -> NotificationText {
            var ask = f.ask(secret: secret)
            ask.detail = "Restart it"
            ask.requester = Requester(uid: 501, user: "alex", chain: [ApprovalKit.Process(pid: 2, name: "sudo", signer: "apple"),
                                                                     ApprovalKit.Process(pid: 1, name: "node", signer: signer)])
            return try XCTUnwrap(try self.text(f, f.userInfo(box: try f.requestBox(ask))))
        }
        let plain = try text(SecretKind.none, signer: "apple")
        XCTAssertTrue(plain.approvable)
        XCTAssertEqual(plain.extras, [AppConfig.detailKey: "Restart it", AppConfig.chainKey: "sudo ← node"])
        XCTAssertEqual(try text(SecretKind.none, signer: "unsigned").extras[AppConfig.warningKey], "node: Unsigned")
        let password = try f.requestBox(f.ask(kind: Kind.securityAgent, title: "x", secret: SecretKind.mac))
        XCTAssertEqual(try self.text(f, f.userInfo(box: password))?.approvable, false)
    }

    /// The relay plays the attacker: it knows a request's id and writes the
    /// push. Only the text the request itself gives counts as shown.
    func testAForgedNotificationIsntTheRequest() throws {
        let f = try Fixture()
        var ask = f.ask(secret: SecretKind.none)
        ask.requester = Requester(uid: 501, user: "alex", chain: [ApprovalKit.Process(pid: 1, name: "node", signer: "unsigned")])
        let text = try XCTUnwrap(try self.text(f, f.userInfo(box: try f.requestBox(ask))))
        func content(_ change: (UNMutableNotificationContent) -> Void = { _ in }) -> UNNotificationContent {
            let c = UNMutableNotificationContent()
            c.title = text.title
            c.body = text.body
            c.userInfo = text.extras
            c.userInfo[AppConfig.requestKey] = text.requestID
            change(c)
            return c
        }
        XCTAssertTrue(text.isShown(by: content()))
        XCTAssertNotNil(text.extras[AppConfig.warningKey])
        XCTAssertFalse(text.isShown(by: content { $0.title = "Mac mini: sudo brew update" }))
        XCTAssertFalse(text.isShown(by: content { $0.subtitle = "Only a test" }))
        XCTAssertFalse(text.isShown(by: content { $0.body = "Code 12 · sudo" }))
        XCTAssertFalse(text.isShown(by: content { $0.userInfo[AppConfig.warningKey] = nil }), "a warning left out")
        XCTAssertFalse(text.isShown(by: content { $0.userInfo[AppConfig.detailKey] = "Harmless" }))
        XCTAssertFalse(text.isShown(by: content { $0.userInfo[AppConfig.requestKey] = nil }))
        // Nor does a push get such keys past the extension.
        let pushed = UNMutableNotificationContent()
        pushed.userInfo = ["bka": ["b": "x"], AppConfig.requestKey: "id", AppConfig.detailKey: "Harmless",
                           AppConfig.chainKey: "sudo", AppConfig.warningKey: "none"]
        NotificationText.strip(pushed)
        XCTAssertEqual(pushed.userInfo.keys.compactMap { $0 as? String }, ["bka"])
    }

    func testKindNames() throws {
        let f = try Fixture()
        let cases = [(Kind.onePassword, "1Password"), (Kind.securityAgent, "Password dialog"), (Kind.unlock, "Unlock screen"),
                     (Kind.confirm, "Confirmation")]
        for (kind, name) in cases {
            let secret = Kind.isTyping(kind) ? SecretKind.mac : SecretKind.none
            let text = try XCTUnwrap(try text(f, f.userInfo(box: try f.requestBox(f.ask(kind: kind, title: "x", secret: secret)))))
            XCTAssertTrue(text.body.hasSuffix(" · \(name)"), text.body)
        }
    }

    func testAnythingThatDoesNotCheckOutKeepsTheGenericText() throws {
        let f = try Fixture()
        let ask = f.ask()
        // No box in the push (it didn't fit).
        XCTAssertNil(try text(f, f.userInfo(box: nil)))
        // A broker this iPhone isn't paired with.
        XCTAssertNil(try text(f, f.userInfo(box: try f.requestBox(ask), broker: SoftwareSigner().id)))
        // Paired, but not admitted yet (no roster).
        var unadmitted = try f.pairedBroker()
        unadmitted.roster = nil
        XCTAssertNil(try text(f, f.userInfo(box: try f.requestBox(ask)), brokers: [unadmitted]))
        // Sealed to someone else.
        let other = try f.box(["op": "request", "request": try f.json(try f.requestEnvelope(try f.askEnvelope(ask)))],
                              to: SealKey().publicKey)
        XCTAssertNil(try text(f, f.userInfo(box: other)))
        // Signed by another broker key, or another target key.
        let forgedBroker = try f.box(["op": "request", "request": try f.json(try f.requestEnvelope(try f.askEnvelope(ask), signer: SoftwareSigner()))])
        XCTAssertNil(try text(f, f.userInfo(box: forgedBroker)))
        let forgedTarget = try f.box(["op": "request", "request": try f.json(try f.requestEnvelope(try f.askEnvelope(ask, signer: SoftwareSigner())))])
        XCTAssertNil(try text(f, f.userInfo(box: forgedTarget)))
        // Expired by the time it arrives.
        XCTAssertNil(try text(f, f.userInfo(box: try f.requestBox(ask)), now: ask.expires))
        // A status that isn't an end, or names no request.
        XCTAssertNil(try text(f, f.userInfo(box: try f.box(["op": "status", "id": ask.id, "state": "pending"]))))
        XCTAssertNil(try text(f, f.userInfo(box: try f.box(["op": "status", "id": "not a request id", "state": "done"]))))
        // The genuine one still works.
        XCTAssertNotNil(try text(f, f.userInfo(box: try f.requestBox(ask))))
    }

    /// The broker pushes an open request again: the same text, marked as a
    /// repeat (which the extension silences when repeats are off).
    func testRepeatsAreMarked() throws {
        let f = try Fixture()
        let ask = f.ask()
        let env = try f.json(try f.requestEnvelope(try f.askEnvelope(ask)))
        let first = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "request", "request": env]))))
        let again = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "request", "request": env, "repeat": 3]))))
        XCTAssertEqual(first.repeats, 0)
        XCTAssertEqual(again.repeats, 3)
        XCTAssertEqual(again.title, first.title)
        XCTAssertEqual(again.requestID, ask.id)
        XCTAssertFalse(again.ended)
    }

    /// The push that ends a request: a quiet note of how it went, naming the
    /// approver from the roster.
    func testEndedSaysHowItWent() throws {
        let f = try Fixture()
        let ask = f.ask()
        let me = try XCTUnwrap(try f.pairedBroker().decodedRoster?.approvers.first)
        let approved = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "status", "id": ask.id, "state": "approved", "by": me.id]))))
        XCTAssertTrue(approved.ended)
        XCTAssertEqual(approved.requestID, ask.id)
        XCTAssertEqual(approved.title, "Desk JetKVM")
        XCTAssertEqual(approved.body, "Approved on \(me.name).")
        let expired = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "status", "id": ask.id, "state": "expired"]))))
        XCTAssertEqual(expired.body, "Expired: nobody answered in time.")
        let withdrawn = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "status", "id": ask.id, "state": "cancelled"]))))
        XCTAssertTrue(withdrawn.body.hasPrefix("Withdrawn"))
        // Only a withdrawn request goes without a note (where the extension may filter).
        XCTAssertTrue(withdrawn.hidden)
        let disconnected = try XCTUnwrap(try text(f, f.userInfo(box: try f.box([
            "op": "status", "id": ask.id, "state": "cancelled", "note": "the target disconnected"
        ]))))
        XCTAssertFalse(disconnected.hidden)
        XCTAssertTrue(disconnected.ended)
        XCTAssertTrue(disconnected.body.contains("disconnected"))
        XCTAssertEqual(withdrawn.requestID, ask.id, "its earlier notifications are still cleared")
        XCTAssertFalse(approved.hidden)
        XCTAssertFalse(expired.hidden)
        for state in ["denied", "done", "failed"] {
            let t = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "status", "id": ask.id, "state": state]))))
            XCTAssertFalse(t.hidden, state)
            if state == "failed" { XCTAssertTrue(t.body.contains("failed")) }
        }
        let request = try XCTUnwrap(try text(f, f.userInfo(box: try f.requestBox(ask))))
        XCTAssertFalse(request.hidden)
    }

    func testEnrollingNamesTheDevice() throws {
        let f = try Fixture()
        let newcomer = Fixture.softwareKeys()
        let enroll = try Envelope.sign(Enroll(token: Wire.randomBytes(32), approver: newcomer.approver(name: "Anna's iPhone", platform: "ios")),
                                       type: "enroll", with: newcomer.presence)
        let text = try XCTUnwrap(try text(f, f.userInfo(box: try f.box(["op": "enrolling", "enroll": try f.json(enroll)]))))
        XCTAssertEqual(text.title, "Desk JetKVM")
        XCTAssertEqual(text.body, "“Anna's iPhone” asks to pair. Admit it in BlitzKVM on the Mac that showed the pairing code.")
        XCTAssertNil(text.requestID)
    }

    func testPushParsing() {
        XCTAssertNil(ApprovalPush(userInfo: [:]))
        XCTAssertNil(ApprovalPush(userInfo: ["bka": ["x": "AAAA"]]))
        XCTAssertNil(ApprovalPush(userInfo: ["bka": ["b": ""]]))
        XCTAssertEqual(ApprovalPush(userInfo: ["bka": ["b": "abc"]])?.box, nil)
        XCTAssertEqual(ApprovalPush(userInfo: ["bka": ["b": "abc", "x": "AQID"]])?.box, Data([1, 2, 3]))
        XCTAssertNil(ApprovalPush(userInfo: ["bka": ["b": "abc", "x": "AQ=="]])?.box, "padded base64 is refused")
    }
}
