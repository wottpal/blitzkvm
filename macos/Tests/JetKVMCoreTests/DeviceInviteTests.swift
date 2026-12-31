import XCTest
@testable import JetKVMCore

final class DeviceInviteTests: XCTestCase {
    private func device() -> Device {
        var d = Device(name: "Büro-Mac ✨", addresses: ["192.168.1.40", "mac-mini-jetkvm.example.ts.net"], deviceID: "0123456789abcdef", modifierProfile: .pc)
        d.certificateSHA256 = "ab12"
        return d
    }

    func testRoundTrip() throws {
        let invite = DeviceInvite(device())
        XCTAssertTrue(invite.link.hasPrefix("blitzkvm-device:"))
        XCTAssertNotNil(URL(string: invite.link))
        let read = try XCTUnwrap(DeviceInvite(invite.link))
        XCTAssertEqual(read, invite)
        XCTAssertEqual(read.device.addresses, device().addresses)
        XCTAssertEqual(read.device.profile, .pc)
        XCTAssertEqual(read.device.certificateSHA256, "ab12")
        XCTAssertNotEqual(read.device.id, device().id)
    }

    /// Only these fields leave the Mac: a new one has to be put here on
    /// purpose, since anyone who sees the code can read it.
    func testCarriesNothingElse() throws {
        var d = device()
        d.clipboardSync = ClipboardSync(user: "user", computerName: "Mac", hostKey: "key")
        let body = DeviceInvite(d).link.dropFirst("blitzkvm-device:".count).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let data = try XCTUnwrap(Data(base64Encoded: body + String(repeating: "=", count: (4 - body.count % 4) % 4)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["n", "a", "i", "c", "s"])
    }

    func testLeavesOutALoginInAnAddress() {
        var d = device()
        d.addresses = ["http://user:secret@192.168.1.40:8080/a@b", "user:s@cret@mac.example.ts.net", "https://mac.example.ts.net", "[fd7a::1]"]
        XCTAssertEqual(DeviceInvite(d).addresses, ["http://192.168.1.40:8080/a@b", "mac.example.ts.net", "https://mac.example.ts.net", "[fd7a::1]"])
    }

    func testRejectsWhatIsntOne() {
        for text in ["", "blitzkvm-device:", "blitzkvm-device:%%%", "blitzkvm-pair:abc", "https://example.com", "blitzkvm-device:e30",
                     "blitzkvm-device:" + String(repeating: "A", count: 9000)] {
            XCTAssertNil(DeviceInvite(text), text)
        }
        var empty = DeviceInvite(device())
        empty.addresses = ["  "]
        XCTAssertNil(DeviceInvite(empty.link))
    }
}
