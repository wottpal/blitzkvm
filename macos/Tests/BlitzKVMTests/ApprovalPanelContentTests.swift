import XCTest
@testable import BlitzKVM

@MainActor
final class ApprovalPanelContentTests: XCTestCase {
    /// Three answered requests whose outcome is late (up to 90 s past their
    /// expiry) don't hide a new one that still waits for an answer.
    func testAnsweredRequestsLeaveRoomForOneThatWaits() throws {
        let sample = try XCTUnwrap(ApprovalPanelDemo(scenario: .sudo).open.first)
        func request(_ id: String, answered: String? = nil) -> ApprovalPanelContent.Request {
            .init(id: id, summary: sample.summary, state: "pending", answered: answered, approvedBy: nil, screen: nil)
        }
        let late = ["a", "b", "c"].map { request($0, answered: "Approved") }
        XCTAssertEqual(ApprovalPanelContent.shown(late + [request("new")], 3).map(\.id), ["a", "b", "new"])
        XCTAssertEqual(ApprovalPanelContent.shown(late, 3).map(\.id), ["a", "b", "c"], "in their order while there is room")
        XCTAssertEqual(ApprovalPanelContent.shown(["1", "2", "3", "4"].map { request($0) }, 3).map(\.id), ["1", "2", "3"], "the oldest first")
    }
}
