import ApprovalKit
import XCTest
@testable import JetKVMCore

/// The prompt's window as numbers, for the panel's close-up of the remote screen.
final class ApprovalSummaryWindowTests: XCTestCase {
    private func summary(window: Rect?, display: Size?) -> ApprovalSummary {
        let ask = Ask(target: "target", kind: Kind.onePassword, title: "1Password access requested",
                      evidence: Evidence(locked: false, window: window, display: display), secret: SecretKind.onePassword,
                      issued: 1_700_000_000)
        return ApprovalSummary(ask: ask, code: "12", roster: nil, brokerName: "JetKVM", passwordStored: true)
    }

    func testTheMeasuredWindowAndDisplay() {
        let s = summary(window: Rect(x: 552, y: 301, w: 400, h: 346), display: Size(w: 1504, h: 948))
        XCTAssertEqual(s.promptWindow, CGRect(x: 552, y: 301, width: 400, height: 346))
        XCTAssertEqual(s.display, CGSize(width: 1504, height: 948))
        XCTAssertEqual(s.evidence.first { $0.label == ApprovalSummary.dialogFact }?.value, "400 × 346 at 552, 301 of 1504 × 948")
    }

    func testNoWindowWithoutAMeasurement() {
        let s = summary(window: nil, display: Size(w: 1504, h: 948))
        XCTAssertNil(s.promptWindow)
        XCTAssertNotNil(s.display)
    }

    /// The numbers come from the remote computer: none of them may reach
    /// the panel's geometry as NaN, infinite, empty or absurd.
    func testNumbersNoScreenHasStayOut() {
        XCTAssertNil(summary(window: Rect(x: .nan, y: 0, w: 400, h: 346), display: Size(w: 1504, h: 948)).promptWindow)
        XCTAssertNil(summary(window: Rect(x: 0, y: .infinity, w: 400, h: 346), display: Size(w: 1504, h: 948)).promptWindow)
        XCTAssertNil(summary(window: Rect(x: 0, y: 0, w: 0, h: 346), display: Size(w: 1504, h: 948)).promptWindow)
        XCTAssertNil(summary(window: Rect(x: 0, y: 0, w: 4e9, h: 346), display: Size(w: 1504, h: 948)).promptWindow)
        XCTAssertNil(summary(window: Rect(x: 0, y: 0, w: 400, h: 346), display: Size(w: 0, h: 948)).display)
        XCTAssertNil(summary(window: Rect(x: 0, y: 0, w: 400, h: 346), display: Size(w: .nan, h: 948)).display)
    }

    func testAFailedOutcomeSaysSo() {
        XCTAssertTrue(ApprovalOutcome(state: "failed", byName: "this Mac", byMe: true, note: "the dialog closed").failed)
        XCTAssertFalse(ApprovalOutcome(state: "done", byName: "this Mac", byMe: true, note: nil).failed)
    }
}
