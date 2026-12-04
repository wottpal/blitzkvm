import XCTest
@testable import ApprovalKit

final class ChannelLimitTests: XCTestCase {
    /// The frame with the largest picture a broker may send must pass: a
    /// frame over the channel's limit fails the receive, the channel
    /// reconnects, and the broker sends the same picture again.
    func testTheLargestScreenFitsAMessage() throws {
        let jpeg = Data(repeating: 0xA5, count: ScreenShot.maxJPEG)
        // What the broker seals: the signed screen and the JPEG, as JSON.
        let envelope = String(repeating: "e", count: 1024) // a signed "screen" envelope is well under 1 KiB
        let payload = try JSONSerialization.data(withJSONObject: ["op": "screen", "screen": envelope, "jpeg": B64.encode(jpeg)])
        // HPKE adds the encapsulated key and the tag; 256 bytes covers both.
        let box = payload + Data(count: 256)
        let frame = try JSONSerialization.data(withJSONObject: ["op": "box", "box": B64.encode(box)])
        XCTAssertGreaterThan(frame.count, 64 << 10, "the old limit of 64 KiB was too small for this frame")
        XCTAssertLessThan(frame.count, BoxChannel.maxMessage)
    }
}
