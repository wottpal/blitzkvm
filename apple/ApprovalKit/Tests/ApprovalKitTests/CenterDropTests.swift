import CryptoKit
import XCTest
@testable import ApprovalKit

/// Requests the center doesn't take, and ends the broker corrects.
@MainActor
final class CenterDropTests: XCTestCase {
    private let brokerKey = SoftwareSigner(), brokerSeal = SealKey(), target = SoftwareSigner()
    private var brokerInfo: BrokerInfo { BrokerInfo(id: brokerKey.id, key: B64Data(brokerKey.publicKey), seal: B64Data(brokerSeal.publicKey)) }

    private func center() throws -> (ApprovalCenter, ApproverKeys) {
        let k = ApproverKeys(presence: SoftwareSigner(), transport: SoftwareSigner(), seal: SealKey(), hardwareBacked: false)
        let center = ApprovalCenter(keys: k, name: "Mac", platform: "macos", file: nil)
        _ = try center.genesis(broker: brokerInfo, name: "x", direct: nil, relay: nil, presence: k.presence)
        try center.update(brokerKey.id, presence: k.presence) { $0.targets.append(Target(name: "Mac mini", key: self.target.publicKey)) }
        return (center, k)
    }

    private func request(issued: Int64, kind: String = Kind.sudo, to k: ApproverKeys) throws -> Data {
        let unlock = kind == Kind.unlock
        let ask = try Envelope.sign(Ask(target: target.id, kind: kind, title: "sudo true", secret: unlock ? SecretKind.mac : SecretKind.none,
                                        requestedBy: unlock ? k.id : nil, issued: issued), type: "ask", with: target)
        let req = try Envelope.sign(Request(ask: ask, seal: B64Data(SealKey().publicKey), issued: issued, expires: issued + 60),
                                    type: "request", with: brokerKey)
        let json = try JSONSerialization.jsonObject(with: Wire.encoder.encode(req))
        return try Box.seal(JSONSerialization.data(withJSONObject: ["op": "request", "request": json]), to: k.seal.publicKey)
    }

    private func status(_ id: String, _ state: String, note: String? = nil, to k: ApproverKeys) throws -> Data {
        var message: [String: Any] = ["op": "status", "id": id, "state": state]
        if let note { message["note"] = note }
        return try Box.seal(JSONSerialization.data(withJSONObject: message), to: k.seal.publicKey)
    }

    /// This Mac's clock is two minutes behind: the ask looks like one from
    /// the future. It is dropped, and the app hears why.
    func testADroppedRequestSaysWhy() throws {
        let (center, k) = try center()
        var drops: [String] = []
        center.onDrop = { drops.append($0) }
        let now = Int64(Date().timeIntervalSince1970)
        center.receive(box: try request(issued: now + 120, to: k), from: brokerKey.id)
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertEqual(drops.count, 1)
        XCTAssertTrue(drops[0].contains("future"), drops[0])
        // One that checks out is taken without a word.
        center.receive(box: try request(issued: now, to: k), from: brokerKey.id)
        XCTAssertEqual(center.requests.count, 1)
        XCTAssertEqual(drops.count, 1)
    }

    /// sudo: the broker says "done" with the decision, and "failed" when
    /// the remote computer then didn't take it.
    func testTheBrokerCorrectsAnEnd() throws {
        let (center, k) = try center()
        var ends: [(String, String?)] = []
        center.onStatus = { ends.append(($0.state, $0.note)) }
        center.receive(box: try request(issued: Int64(Date().timeIntervalSince1970), to: k), from: brokerKey.id)
        let id = try XCTUnwrap(center.requests.first?.id)
        center.receive(box: try status(id, "done", to: k), from: brokerKey.id)
        center.receive(box: try status(id, "failed", note: "request refused", to: k), from: brokerKey.id)
        XCTAssertEqual(ends.map(\.0), ["done", "failed"])
        XCTAssertEqual(ends.last?.1, "request refused")
        XCTAssertEqual(center.history.first?.state, "failed")
        XCTAssertEqual(center.history.count, 1)
        // Nothing else rewrites an end: not a second "failed", not a "done" after a denial.
        center.receive(box: try status(id, "failed", to: k), from: brokerKey.id)
        center.receive(box: try status(id, "done", to: k), from: brokerKey.id)
        XCTAssertEqual(ends.count, 2)
        XCTAssertEqual(center.history.first?.state, "failed")
    }

    /// Only an approval turns into "failed": a denial or an expiry stays what
    /// it was, and another broker can't touch this broker's request.
    func testOnlyAnApprovalIsCorrected() throws {
        let (center, k) = try center()
        let now = Int64(Date().timeIntervalSince1970)
        for end in ["denied", "expired"] {
            center.receive(box: try request(issued: now, to: k), from: brokerKey.id)
            let id = try XCTUnwrap(center.requests.first?.id)
            center.receive(box: try status(id, end, to: k), from: brokerKey.id)
            center.receive(box: try status(id, "failed", to: k), from: brokerKey.id)
            XCTAssertEqual(center.history.first { $0.id == id }?.state, end)
        }
        center.receive(box: try request(issued: now, to: k), from: brokerKey.id)
        let id = try XCTUnwrap(center.requests.first?.id)
        center.receive(box: try status(id, "done", to: k), from: brokerKey.id)
        center.receive(box: try status(id, "failed", to: k), from: SoftwareSigner().id)
        XCTAssertEqual(center.history.first { $0.id == id }?.state, "done")
    }

    /// An unlock whose "done" is late: approved isn't expired, and what the
    /// JetKVM says afterwards still counts.
    func testAnApprovedUnlockDoesntExpire() throws {
        let (center, k) = try center()
        var ends: [String] = []
        center.onStatus = { ends.append($0.state) }
        let start = Int64(Date().timeIntervalSince1970)
        center.receive(box: try request(issued: start, kind: Kind.unlock, to: k), from: brokerKey.id)
        let id = try XCTUnwrap(center.requests.first?.id)
        let expires = try XCTUnwrap(center.requests.first?.ask.expires)
        center.receive(box: try status(id, "approved", to: k), from: brokerKey.id)
        XCTAssertEqual(center.requests.first?.awaitsBroker(), true, "the JetKVM still types")
        center.now = { expires + 1 }
        center.expire()
        XCTAssertEqual(center.requests.first?.state, "approved")
        // No word for longer than the JetKVM may take: it goes, as approved.
        center.now = { expires + ApprovalCenter.outcomeWait }
        center.expire()
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertEqual(center.history.first?.state, "approved")
        XCTAssertEqual(center.history.first?.note, ApprovalCenter.noOutcome)
        XCTAssertEqual(center.history.first?.awaitsBroker(at: Date(timeIntervalSince1970: TimeInterval(expires + 180))), false,
                       "nothing is fetched for ever")
        center.receive(box: try status(id, "approved", to: k), from: brokerKey.id)
        XCTAssertTrue(center.requests.isEmpty, "a repeated box doesn't open it again")
        center.receive(box: try status(id, "done", note: "unlocked", to: k), from: brokerKey.id)
        XCTAssertEqual(center.history.first?.state, "done")
        XCTAssertEqual(center.history.first?.note, "unlocked")
        XCTAssertEqual(center.history.first?.awaitsBroker(), false)
        XCTAssertEqual(center.history.count, 1)
        XCTAssertEqual(ends, ["approved", "done"])
    }

    /// The app was away while the request was answered: its own "expired"
    /// is a guess, which the broker's queued statuses replace. The broker's
    /// own "expired" says nothing new, and then stands.
    func testTheBrokersWordReplacesAGuessedExpiry() throws {
        let (center, k) = try center()
        var ends: [String] = []
        center.onStatus = { ends.append($0.state) }
        let start = Int64(Date().timeIntervalSince1970)
        for last in ["done", "expired"] {
            ends = []
            center.now = { start }
            center.receive(box: try request(issued: start, kind: Kind.unlock, to: k), from: brokerKey.id)
            let r = try XCTUnwrap(center.requests.first)
            center.now = { r.ask.expires }
            center.expire()
            XCTAssertEqual(center.history.first?.state, "expired")
            XCTAssertEqual(center.history.first?.awaitsBroker(), true)
            if last == "done" {
                center.receive(box: try status(r.id, "approved", to: k), from: brokerKey.id)
                XCTAssertEqual(center.requests.first?.state, "approved", "open again: the JetKVM still types")
                center.expire()
                XCTAssertEqual(center.requests.count, 1)
            }
            center.receive(box: try status(r.id, last, to: k), from: brokerKey.id)
            XCTAssertEqual(center.history.first?.state, last)
            XCTAssertEqual(center.history.first?.awaitsBroker(), false)
            XCTAssertEqual(ends, last == "done" ? ["expired", "done"] : ["expired"])
            // A repeated box (pushed and queued) changes nothing any more.
            for again in ["approved", "pending"] { center.receive(box: try status(r.id, again, to: k), from: brokerKey.id) }
            XCTAssertEqual(center.history.first?.state, last)
        }
    }

    /// Answered here, then away until every status was gone: not "expired",
    /// and not called approved either, since the broker never said so. The
    /// broker's word still replaces it.
    func testAnAnsweredRequestDoesntExpire() throws {
        let (center, k) = try center()
        let start = Int64(Date().timeIntervalSince1970)
        for (answer, end) in [("approve", "unconfirmed"), ("deny", "unconfirmed"), ("not sent", "expired")] {
            center.now = { start }
            center.receive(box: try request(issued: start, kind: Kind.unlock, to: k), from: brokerKey.id)
            let r = try XCTUnwrap(center.requests.first)
            if answer == "deny" { try center.deny(r) } else { try center.approve(r, grant: false, secret: "x", presence: k.presence) }
            if answer == "not sent" { center.answerNotSent(r) }
            center.now = { start + 600 }
            center.expire()
            XCTAssertTrue(center.requests.isEmpty)
            XCTAssertEqual(center.history.first?.state, end)
            let word = ["approve": "Approved", "deny": "Denied"][answer]
            XCTAssertEqual(center.history.first?.note, word.map { "\($0) here, but the JetKVM didn't confirm it." })
            center.receive(box: try status(r.id, "done", to: k), from: brokerKey.id)
            XCTAssertEqual(center.history.first?.state, "done")
            XCTAssertNil(center.history.first?.note)
        }
    }

    /// sudo as the broker really reports it: "approved" ends it here, "done"
    /// is no news, and "failed" says the remote computer didn't take it.
    func testAFailureAfterAnApprovalShows() throws {
        let (center, k) = try center()
        var ends: [String] = []
        center.onStatus = { ends.append($0.state) }
        let start = Int64(Date().timeIntervalSince1970)
        for guessed in [false, true] {
            ends = []
            center.now = { start }
            center.receive(box: try request(issued: start, to: k), from: brokerKey.id)
            let r = try XCTUnwrap(center.requests.first)
            if guessed {
                center.now = { r.ask.expires }
                center.expire()
            }
            for s in ["approved", "done", "failed"] { center.receive(box: try status(r.id, s, to: k), from: brokerKey.id) }
            XCTAssertEqual(center.history.first?.state, "failed")
            XCTAssertEqual(ends, (guessed ? ["expired"] : []) + ["approved", "failed"])
        }
    }
}
