import XCTest
@testable import JetKVMCore

final class DeviceReachabilityTests: XCTestCase {
    private let lan = DeviceReachability<String>.Answer.online(address: "192.168.1.40")

    func testAFirstAnswerShowsAtOnce() {
        var r = DeviceReachability<String>()
        XCTAssertEqual(r.state(of: "a"), .checking)
        r.record(lan, for: "a")
        XCTAssertEqual(r.state(of: "a"), .online(address: "192.168.1.40"))
        XCTAssertEqual(r.delay(for: ["a"]), 30)
    }

    /// The MacBook wakes: the first probe leaves before Wi-Fi is back.
    func testOneMissedProbeIsNotOffline() {
        var r = DeviceReachability<String>()
        r.record(lan, for: "a")
        r.record(.none, for: "a")
        XCTAssertEqual(r.state(of: "a"), .online(address: "192.168.1.40"))
        XCTAssertEqual(r.delay(for: ["a"]), 1) // asked again at once
        r.record(lan, for: "a")
        XCTAssertEqual(r.state(of: "a"), .online(address: "192.168.1.40"))
        XCTAssertEqual(r.delay(for: ["a"]), 30)
        // The next miss is a first one again.
        r.record(.none, for: "a")
        XCTAssertEqual(r.state(of: "a"), .online(address: "192.168.1.40"))
    }

    func testTwoMissedProbesAreOffline() {
        var r = DeviceReachability<String>()
        r.record(.none, for: "a")
        XCTAssertEqual(r.state(of: "a"), .checking)
        XCTAssertEqual(r.delay(for: ["a"]), 1)
        r.record(.none, for: "a")
        XCTAssertEqual(r.state(of: "a"), .offline)
        // An offline device is asked often, so it shows soon after it is back.
        XCTAssertEqual(r.delay(for: ["a"]), 5)
        r.record(.none, for: "a")
        XCTAssertEqual(r.delay(for: ["a"]), 5)
        r.record(lan, for: "a")
        XCTAssertEqual(r.state(of: "a"), .online(address: "192.168.1.40"))
        XCTAssertEqual(r.delay(for: ["a"]), 30)
    }

    func testRecheckAsksOfflineDevicesAnew() {
        var r = DeviceReachability<String>()
        r.record(lan, for: "home")
        r.record(.none, for: "away")
        r.record(.none, for: "away")
        r.record(.none, for: "home") // a first miss
        r.recheck()
        XCTAssertEqual(r.state(of: "away"), .checking)
        XCTAssertEqual(r.state(of: "home"), .online(address: "192.168.1.40"))
        // Both get their retry again: the new network may still be coming up.
        r.record(.none, for: "away")
        r.record(.none, for: "home")
        XCTAssertEqual(r.state(of: "away"), .checking)
        XCTAssertEqual(r.state(of: "home"), .online(address: "192.168.1.40"))
        r.record(.none, for: "away")
        r.record(.none, for: "home")
        XCTAssertEqual(r.state(of: "away"), .offline)
        XCTAssertEqual(r.state(of: "home"), .offline)
    }

    func testTheNextRoundFollowsTheDevicesAsked() {
        var r = DeviceReachability<String>()
        r.record(lan, for: "a")
        r.record(.none, for: "b")
        r.record(.none, for: "b")
        r.record(.otherDevice, for: "c")
        XCTAssertEqual(r.state(of: "c"), .otherDevice)
        XCTAssertEqual(r.delay(for: ["a"]), 30)
        XCTAssertEqual(r.delay(for: ["a", "b"]), 5)
        XCTAssertEqual(r.delay(for: ["a", "c"]), 5)
        XCTAssertEqual(r.delay(for: [String]()), 30)
        // A device with an open window isn't asked: its miss doesn't hurry the others.
        r.record(.none, for: "a")
        XCTAssertEqual(r.delay(for: ["a", "b"]), 1)
        XCTAssertEqual(r.delay(for: ["b"]), 5)
    }
}
