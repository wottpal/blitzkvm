import XCTest
@testable import ApprovalKit

/// How a request reads on an approver (the Mac's panel, the iPhone's review).
final class SummaryTests: XCTestCase {
    let target = SoftwareSigner()

    /// A roster that names the target "Mac mini" and one other approver.
    func roster(approvers: [Approver] = []) -> Roster {
        let broker = SoftwareSigner()
        let info = BrokerInfo(id: broker.id, key: B64Data(broker.publicKey), seal: B64Data(SealKey().publicKey))
        return Roster(seq: 1, issued: 1_700_000_000, broker: info, owners: [], approvers: approvers,
                      targets: [Target(name: "Mac mini", key: target.publicKey)])
    }

    func summary(_ ask: Ask, roster: Roster? = nil, stored: Bool = false, me: String? = nil) -> ApprovalSummary {
        ApprovalSummary(ask: ask, code: "42", roster: roster ?? self.roster(), brokerName: "Desk JetKVM", passwordStored: stored, me: me)
    }

    func ask(kind: String = Kind.sudo, secret: String = SecretKind.none, grantable: Bool = false, requester: Requester? = nil,
             evidence: Evidence? = nil, window: Rect? = nil, display: Size? = nil, requestedBy: String? = nil) -> Ask {
        Ask(target: target.id, kind: kind, title: "sudo shutdown -r now", detail: "Restart now", requester: requester,
            evidence: evidence ?? (window != nil || display != nil ? Evidence(locked: false, window: window, display: display) : nil),
            secret: secret, grantable: grantable, requestedBy: requestedBy, issued: 1_700_000_000)
    }

    func testGrantOnlyWhenGrantable() {
        XCTAssertTrue(summary(ask(grantable: true)).canGrant)
        XCTAssertFalse(summary(ask(grantable: false)).canGrant)
        XCTAssertFalse(summary(ask(kind: Kind.securityAgent, secret: SecretKind.mac)).canGrant)
    }

    func testPasswordOnlyWhenTheAskTakesOne() {
        XCTAssertNil(summary(ask()).password)
        XCTAssertEqual(summary(ask(kind: Kind.securityAgent, secret: SecretKind.mac), stored: true).password,
                       ApprovalSummary.Password(kind: SecretKind.mac, name: "Mac password", stored: true))
        let op = summary(ask(kind: Kind.onePassword, secret: SecretKind.onePassword)).password
        XCTAssertEqual(op?.name, "1Password password")
        XCTAssertEqual(op?.stored, false)
    }

    func testTargetCodeRequesterAndEvidence() {
        let requester = Requester(uid: 501, user: "alex", tty: "ttys003", chain: [
            ApprovalKit.Process(pid: 4242, name: "sudo", path: "/usr/bin/sudo", args: ["sudo", "shutdown", "-r", "now"], signer: "apple"),
            ApprovalKit.Process(pid: 4100, name: "zsh", path: "/bin/zsh", signer: "developer:ABCDE12345"),
            ApprovalKit.Process(pid: 4000, name: "agent", signer: "unsigned"),
            ApprovalKit.Process(pid: 1, name: "launchd"),
        ])
        let evidence = Evidence(locked: false, secureInput: SecureInput(pid: 7000, bundle: "com.1password.1password", team: "2BUA8C4S2C"),
                                window: Rect(x: 552, y: 219, w: 400, h: 346), display: Size(w: 1504, h: 948))
        let s = summary(ask(requester: requester, evidence: evidence))
        XCTAssertEqual(s.title, "sudo shutdown -r now")
        XCTAssertEqual(s.detail, "Restart now")
        XCTAssertEqual(s.targetName, "Mac mini")
        XCTAssertEqual(s.code, "42")
        XCTAssertEqual(s.kindName, "sudo")
        XCTAssertEqual(s.requester, "alex (uid 501) · ttys003")
        XCTAssertEqual(s.chain.map(\.name), ["sudo", "zsh", "agent", "launchd"])
        XCTAssertEqual(s.chain[0].arguments, "sudo shutdown -r now")
        XCTAssertEqual(s.chain[1].signer, "Developer ID ABCDE12345")
        XCTAssertEqual(s.chain.map(\.flagged), [false, false, true, false], "a process without a signer isn't flagged")
        XCTAssertEqual(s.evidence.map(\.label), ["Screen", "Secure input", "Dialog"])
        XCTAssertEqual(s.evidence[1].value, "com.1password.1password (2BUA8C4S2C)")
        XCTAssertEqual(s.evidence[2].value, "400 × 346 at 552, 219 of 1504 × 948")
    }

    func testUnknownTargetAndNoRequester() {
        var a = ask()
        a.target = SoftwareSigner().id
        let s = summary(a)
        XCTAssertEqual(s.targetName, "Unknown computer")
        XCTAssertNil(s.requester)
        XCTAssertTrue(s.chain.isEmpty)
        XCTAssertTrue(s.evidence.isEmpty)
    }

    func testWhoAskedForAnUnlock() {
        let other = Approver(name: "Studio MacBook", platform: "macos", presence: SoftwareSigner().publicKey,
                             transport: SoftwareSigner().publicKey, seal: SealKey().publicKey)
        let r = roster(approvers: [other])
        let elsewhere = summary(ask(kind: Kind.unlock, secret: SecretKind.mac, requestedBy: other.id), roster: r, me: "me")
        XCTAssertEqual(elsewhere.requestedBy, "Studio MacBook")
        XCTAssertTrue(elsewhere.requestedElsewhere)
        let here = summary(ask(kind: Kind.unlock, secret: SecretKind.mac, requestedBy: "me"), roster: r, me: "me")
        XCTAssertEqual(here.requestedBy, ApprovalSummary.thisDevice)
        XCTAssertFalse(here.requestedElsewhere)
    }

    /// An argument with a space must not pass for two, and one with a line
    /// break must not push the rest out of a row's lines.
    func testArgumentsAndTimes() throws {
        XCTAssertEqual(ApprovalSummary.abbreviate(["rm", "-rf", "My Files"]), #"rm -rf "My Files""#)
        XCTAssertEqual(ApprovalSummary.abbreviate(["sh", "-c", "echo hi\nrm -rf /"]), #"sh -c "echo hi rm -rf /""#)
        XCTAssertEqual(ApprovalSummary.abbreviate(["printf", ""]), #"printf """#)
        XCTAssertNil(ApprovalSummary.abbreviate([]))
        let long = try XCTUnwrap(ApprovalSummary.abbreviate(Array(repeating: "argument", count: 40)))
        XCTAssertEqual(long.count, 160)
        XCTAssertTrue(long.hasSuffix("…"))
        XCTAssertEqual(ApprovalSummary.timeLeft(42), "0:42")
        XCTAssertEqual(ApprovalSummary.timeLeft(90), "1:30")
        XCTAssertEqual(ApprovalSummary.timeLeft(-3), "0:00")
    }

    // MARK: The prompt's window, for a close-up of the remote screen

    func testTheMeasuredWindowAndDisplay() {
        let s = summary(ask(kind: Kind.onePassword, window: Rect(x: 552, y: 301, w: 400, h: 346), display: Size(w: 1504, h: 948)))
        XCTAssertEqual(s.promptWindow, CGRect(x: 552, y: 301, width: 400, height: 346))
        XCTAssertEqual(s.display, CGSize(width: 1504, height: 948))
        XCTAssertEqual(s.evidence.first { $0.label == ApprovalSummary.dialogFact }?.value, "400 × 346 at 552, 301 of 1504 × 948")
    }

    func testQuestionsAndThePromptInAPicture() {
        XCTAssertEqual(summary(ask()).question, "Run this with sudo on Mac mini?")
        XCTAssertEqual(summary(ask(kind: Kind.securityAgent, secret: SecretKind.mac)).question, "Type your Mac password on Mac mini?")
        XCTAssertEqual(summary(ask(kind: Kind.unlock, secret: SecretKind.mac, requestedBy: "x")).question, "Unlock Mac mini?")
        let s = summary(ask(kind: Kind.onePassword, window: Rect(x: 1304, y: 298, w: 400, h: 346), display: Size(w: 3008, h: 1268)))
        let rect = s.promptRect(in: CGSize(width: 640, height: 270))
        XCTAssertEqual(rect?.minX ?? 0, 277.4, accuracy: 0.1)
        XCTAssertEqual(rect?.width ?? 0, 85.1, accuracy: 0.1)
        XCTAssertNil(s.promptRect(in: CGSize(width: 640, height: 400)), "a picture of another shape isn't that display")
    }

    func testNoWindowWithoutAMeasurement() {
        let s = summary(ask(kind: Kind.onePassword, display: Size(w: 1504, h: 948)))
        XCTAssertNil(s.promptWindow)
        XCTAssertNotNil(s.display)
    }

    /// The numbers come from the remote computer: none of them may reach a
    /// view's geometry as NaN, infinite, empty or absurd.
    func testNumbersNoScreenHasStayOut() {
        func window(_ w: Rect, _ d: Size = Size(w: 1504, h: 948)) -> ApprovalSummary {
            summary(ask(kind: Kind.onePassword, window: w, display: d))
        }
        XCTAssertNil(window(Rect(x: .nan, y: 0, w: 400, h: 346)).promptWindow)
        XCTAssertNil(window(Rect(x: 0, y: .infinity, w: 400, h: 346)).promptWindow)
        XCTAssertNil(window(Rect(x: 0, y: 0, w: 0, h: 346)).promptWindow)
        XCTAssertNil(window(Rect(x: 0, y: 0, w: 4e9, h: 346)).promptWindow)
        XCTAssertNil(window(Rect(x: 0, y: 0, w: 400, h: 346), Size(w: 0, h: 948)).display)
        XCTAssertNil(window(Rect(x: 0, y: 0, w: 400, h: 346), Size(w: .nan, h: 948)).display)
    }
}
