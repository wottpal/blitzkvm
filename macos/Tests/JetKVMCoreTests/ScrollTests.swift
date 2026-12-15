import XCTest
@testable import JetKVMCore

final class ScrollTests: XCTestCase {
    func testSmallDragAndReversalRespondImmediately() {
        var wheel = ScrollAccumulator()
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 3, precise: true, at: 0).y, 1)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: -3, precise: true, at: 0.01).y, -1)
    }

    func testFastSwipeDoesNotProduceMultiNotchBursts() {
        var wheel = ScrollAccumulator()
        let output = [12, 45, 93, 128, 86, 24].enumerated().map { i, delta in
            Int(wheel.add(deltaX: 0, deltaY: Double(delta), precise: true, at: Double(i) / 60).y)
        }
        XCTAssertEqual(output, [1, 0, 0, 1, 0, 0])
        // A large coalesced sample can't leave a queue of ticks behind it.
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 800, precise: true, at: 0.16).y, 1)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 0, precise: true, at: 0.17).y, 0)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 1, precise: true, at: 0.18).y, 0)
    }

    func testScrollRateFollowsSpeedNotEventFrequency() {
        for hz in [30, 60, 90, 120, 240] {
            var previous = 0
            for speed in [48, 240, 960, 4800] {
                var wheel = ScrollAccumulator()
                let ticks = (0..<hz).compactMap { i -> Int? in
                    let tick = wheel.add(deltaX: 0, deltaY: Double(speed) / Double(hz), precise: true,
                                         at: Double(i) / Double(hz)).y
                    XCTAssertTrue(tick == 0 || tick == 1)
                    return tick == 1 ? i : nil
                }
                XCTAssertGreaterThan(ticks.count, previous, "\(speed) pt/s at \(hz) Hz")
                XCTAssertLessThanOrEqual(ticks.count, 24)
                XCTAssertEqual(Double(ticks.count), Double(speed) / (16 + Double(speed) / 24), accuracy: 1)
                // At a steady speed adjacent intervals differ by at most one sample.
                let gaps = zip(ticks.dropFirst(), ticks).map { $0 - $1 }
                if let longest = gaps.max(), let shortest = gaps.min() {
                    XCTAssertLessThanOrEqual(longest - shortest, 1)
                }
                previous = ticks.count
            }
        }
    }

    func testScrollRejectsDriftAndResetsBetweenGestures() {
        var wheel = ScrollAccumulator()
        XCTAssertEqual(wheel.add(deltaX: 1, deltaY: -10, precise: true, at: 0).x, 0)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 1, precise: true, at: 0.01).y, 0)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 1, precise: true, at: 0.02).y, 1)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 1, precise: true, at: 0.03).y, 0)
        XCTAssertEqual(wheel.add(deltaX: 0, deltaY: 1, precise: true, at: 0.4).y, 1)
        wheel.reset()
        XCTAssertEqual(wheel.add(deltaX: -1, deltaY: 0, precise: true, at: 0.41).x, -1)
        XCTAssertEqual(wheel.add(deltaX: -500, deltaY: 500, precise: false, at: 0.42).x, -127)
    }
}
