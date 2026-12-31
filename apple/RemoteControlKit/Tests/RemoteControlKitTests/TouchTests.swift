import CoreGraphics
import Testing
@testable import RemoteControlKit

private func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

/// Plays fingers and keeps what came out.
private struct Hand {
    var touch: TouchInterpreter
    var events: [TouchInterpreter.Event] = []

    init(_ mode: PointerMode) { touch = TouchInterpreter(mode: mode) }

    mutating func down(_ id: Int, _ at: CGPoint, _ t: Double) { events += touch.began(id, at: at, time: t) }
    mutating func move(_ points: [Int: CGPoint], _ t: Double) { events += touch.moved(points, time: t) }
    mutating func up(_ id: Int, _ at: CGPoint, _ t: Double) { events += touch.ended(id, at: at, time: t) }
    mutating func wait(_ t: Double) { events += touch.tick(t) }

    /// Without the ones every gesture begins with.
    var actions: [TouchInterpreter.Event] { events.filter { $0 != .touched } }
    var buttons: [TouchInterpreter.Event] {
        events.filter { switch $0 { case .press, .release, .click: true; default: false } }
    }
    var moves: Int { events.filter { if case .move = $0 { true } else { false } }.count }
}

@Suite struct TrackpadTests {
    @Test func tapClicksOnLift() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 100), 0)
        #expect(h.actions.isEmpty)
        h.up(1, p(101, 100), 0.1)
        #expect(h.actions == [.click(.left)])
    }

    @Test func aSloppyTapIsStillATap() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 100), 0)
        h.move([1: p(106, 102)], 0.08)
        h.up(1, p(107, 102), 0.15)
        #expect(h.buttons == [.click(.left)])
    }

    @Test func aFlickDoesntClick() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 100), 0)
        h.move([1: p(160, 100)], 0.05)
        h.up(1, p(180, 100), 0.08)
        #expect(h.buttons.isEmpty)
        #expect(h.moves > 0)
    }

    @Test func thePointerMovesFromTheFirstPointsAndLosesNone() {
        var h = Hand(.trackpad)
        h.down(1, p(0, 0), 0)
        for i in 1...50 { h.move([1: p(CGFloat(i), 0)], Double(i) * 0.008) }
        let total = h.events.reduce(CGFloat(0)) { if case .move(let d, _) = $1 { $0 + d.width } else { $0 } }
        #expect(total == 50)
        let firstMove = h.events.firstIndex { if case .move = $0 { true } else { false } }
        #expect(firstMove == 1) // right after .touched
    }

    @Test func twoQuickTapsAreTwoClicksWithoutWaiting() {
        var h = Hand(.trackpad)
        h.down(1, p(10, 10), 0); h.up(1, p(10, 10), 0.06)
        #expect(h.actions == [.click(.left)])
        h.down(1, p(12, 10), 0.15); h.up(1, p(12, 10), 0.2)
        #expect(h.actions == [.click(.left), .click(.left)])
    }

    @Test func holdAndLiftIsARightClick() {
        var h = Hand(.trackpad)
        h.down(1, p(50, 50), 0)
        #expect(h.touch.deadline == 0.35)
        h.wait(0.2)
        #expect(h.actions.isEmpty)
        h.wait(0.36)
        #expect(h.actions == [.armed(at: nil)])
        h.up(1, p(51, 50), 0.6)
        #expect(h.actions == [.armed(at: nil), .disarmed, .click(.right)])
    }

    @Test func holdAndMoveDragsAndReleases() {
        var h = Hand(.trackpad)
        h.down(1, p(50, 50), 0)
        h.wait(0.36)
        h.move([1: p(52, 50)], 0.4)
        #expect(h.buttons.isEmpty) // a tremor is no drag
        h.move([1: p(60, 50)], 0.45)
        h.move([1: p(90, 50)], 0.5)
        h.up(1, p(90, 50), 0.6)
        #expect(h.buttons == [.press(.left), .release(.left)])
    }

    @Test func aCancelledDragReleases() {
        var h = Hand(.trackpad)
        h.down(1, p(50, 50), 0); h.wait(0.36); h.move([1: p(70, 50)], 0.4)
        h.events += h.touch.cancelled()
        #expect(h.buttons == [.press(.left), .release(.left)])
        #expect(!h.touch.isActive)
    }

    @Test func changingModeMidDragReleases() {
        var h = Hand(.trackpad)
        h.down(1, p(50, 50), 0); h.wait(0.36); h.move([1: p(70, 50)], 0.4)
        h.events += h.touch.setMode(.direct)
        #expect(h.buttons == [.press(.left), .release(.left)])
        h.up(1, p(70, 50), 0.5)
        #expect(h.buttons.count == 2)
    }

    @Test func liftingTheDraggingFingerReleasesThoughAnotherStays() {
        var h = Hand(.trackpad)
        h.down(1, p(50, 50), 0); h.wait(0.36); h.move([1: p(70, 50)], 0.4)
        h.down(2, p(200, 200), 0.5)
        h.up(1, p(70, 50), 0.6)
        #expect(h.buttons == [.press(.left), .release(.left)])
        h.move([2: p(250, 250)], 0.7); h.up(2, p(250, 250), 0.8)
        #expect(h.buttons.count == 2)
    }

    @Test func twoFingerTapIsARightClickAndThreeAMiddleOne() {
        for (fingers, button) in [(2, PointerButton.right), (3, .middle)] {
            var h = Hand(.trackpad)
            for i in 0..<fingers { h.down(i, p(CGFloat(i) * 60, 10), Double(i) * 0.03) }
            for i in 0..<fingers { h.up(i, p(CGFloat(i) * 60 + 1, 11), 0.15 + Double(i) * 0.02) }
            #expect(h.actions == [.click(button)])
        }
    }

    @Test func twoFingersScrollWithoutAClick() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 300), 0); h.down(2, p(160, 300), 0.02)
        for i in 1...10 { let y = 300 - CGFloat(i) * 6; h.move([1: p(100, y), 2: p(161, y)], 0.02 + Double(i) * 0.016) }
        h.up(1, p(100, 240), 0.3); h.up(2, p(161, 240), 0.31)
        let scrolled = h.events.reduce(CGFloat(0)) { if case .scroll(let d, _) = $1 { $0 + d.height } else { $0 } }
        #expect(scrolled == -60)
        #expect(h.buttons.isEmpty)
        #expect(!h.events.contains { if case .zoom = $0 { true } else { false } })
    }

    @Test func pinchZoomsAndDoesntScroll() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 300), 0); h.down(2, p(200, 300), 0.02)
        for i in 1...10 { let d = CGFloat(i) * 5; h.move([1: p(100 - d, 300), 2: p(200 + d, 300)], 0.02 + Double(i) * 0.016) }
        let zoom = h.events.reduce(CGFloat(1)) { if case .zoom(let f, _) = $1 { $0 * f } else { $0 } }
        #expect(abs(zoom - 2) < 0.12) // the first points decided it
        #expect(!h.events.contains { if case .scroll = $0 { true } else { false } })
        h.up(1, p(50, 300), 0.3)
        #expect(h.events.contains { if case .viewportEnded = $0 { true } else { false } })
        let n = h.events.count
        h.move([2: p(400, 300)], 0.4); h.up(2, p(400, 300), 0.5)
        #expect(h.events.count == n) // the last finger does nothing
    }

    @Test func aSecondFingerTurnsMovingIntoScrolling() {
        var h = Hand(.trackpad)
        h.down(1, p(100, 300), 0); h.move([1: p(150, 300)], 0.1); h.move([1: p(200, 300)], 0.8)
        h.down(2, p(260, 300), 1)
        h.move([1: p(200, 320), 2: p(260, 320)], 1.1)
        #expect(h.events.contains { if case .scroll = $0 { true } else { false } })
        h.up(1, p(200, 320), 1.2); h.up(2, p(260, 320), 1.2)
        #expect(h.buttons.isEmpty)
    }

    @Test(arguments: [(CGSize(width: 0, height: -60), TouchInterpreter.Direction.up), (CGSize(width: 0, height: 60), .down),
                      (CGSize(width: -60, height: 5), .left), (CGSize(width: 60, height: 5), .right)])
    func threeFingersSwipeOnce(d: CGSize, direction: TouchInterpreter.Direction) {
        var h = Hand(.trackpad)
        for i in 0..<3 { h.down(i, p(CGFloat(i) * 60, 300), Double(i) * 0.02) }
        for step in 1...3 {
            let f = CGFloat(step) / 1.5
            h.move([0: p(d.width * f, 300 + d.height * f), 1: p(60 + d.width * f, 300 + d.height * f), 2: p(120 + d.width * f, 300 + d.height * f)], 0.05 * Double(step + 1))
        }
        for i in 0..<3 { h.up(i, p(CGFloat(i) * 60, 300), 0.3) }
        #expect(h.actions == [.swipe(direction)])
    }
}

@Suite struct FingerCountTests {
    @Test func oneOfThreeFingersLeftIsNoSwipe() {
        var h = Hand(.trackpad)
        for i in 0..<3 { h.down(i, p(CGFloat(i) * 60, 300), Double(i) * 0.02) }
        h.up(1, p(60, 300), 0.2); h.up(2, p(120, 300), 0.22)
        h.move([0: p(60, 300)], 0.4)
        h.up(0, p(60, 300), 0.5)
        #expect(h.actions.isEmpty)
    }

    /// One of three slides and lifts first, the others rest: no tap.
    @Test func aFingerThatSlidAwayFirstIsNoTap() {
        var h = Hand(.trackpad)
        for i in 0..<3 { h.down(i, p(CGFloat(i) * 60, 300), Double(i) * 0.01) }
        h.move([2: p(144, 300)], 0.1)
        for i in [2, 1, 0] { h.up(i, p(i == 2 ? 144 : CGFloat(i) * 60, 300), 0.15) }
        #expect(h.actions.isEmpty)
    }

    /// Lifted at once, one finger still sliding: no tap either.
    @Test(arguments: [2, 3]) func aFingerThatSlidesOnIsNoTap(count: Int) {
        var h = Hand(.trackpad)
        for i in 0..<count { h.down(i, p(CGFloat(i) * 60, 300), Double(i) * 0.01) }
        for i in 1..<count { h.up(i, p(CGFloat(i) * 60, 300), 0.08) }
        h.move([0: p(60, 300)], 0.15)
        h.up(0, p(60, 300), 0.2)
        #expect(h.actions.isEmpty)
    }
}

@Suite struct DirectTests {
    @Test func tapClicksUnderTheFinger() {
        var h = Hand(.direct)
        h.down(1, p(100, 100), 0); h.up(1, p(103, 101), 0.1)
        #expect(h.actions == [.moveTo(p(100, 100)), .click(.left)])
    }

    @Test func aSecondTapHitsTheSameSpot() {
        var h = Hand(.direct)
        h.down(1, p(100, 100), 0); h.up(1, p(100, 100), 0.1)
        h.down(1, p(112, 108), 0.3); h.up(1, p(112, 108), 0.35)
        #expect(h.actions == [.moveTo(p(100, 100)), .click(.left), .moveTo(p(100, 100)), .click(.left)])
        h.down(1, p(160, 100), 0.5); h.up(1, p(160, 100), 0.55)
        #expect(h.actions.suffix(2).first == .moveTo(p(160, 100)))
    }

    @Test func oneFingerScrollsAlongOneAxis() {
        var h = Hand(.direct)
        h.down(1, p(100, 300), 0)
        h.move([1: p(103, 280)], 0.05); h.move([1: p(120, 250)], 0.1)
        h.up(1, p(120, 250), 0.2)
        #expect(h.actions == [.scroll(by: CGSize(width: 0, height: -20), from: p(100, 300)),
                              .scroll(by: CGSize(width: 0, height: -30), from: p(100, 300))])
    }

    @Test func holdThenMoveDragsFromWhereItWasHeld() {
        var h = Hand(.direct)
        h.down(1, p(100, 100), 0); h.wait(0.36); h.move([1: p(120, 100)], 0.5); h.up(1, p(130, 100), 0.6)
        #expect(h.actions == [.armed(at: p(100, 100)), .disarmed, .moveTo(p(100, 100)), .press(.left), .moveTo(p(120, 100)),
                              .moveTo(p(130, 100)), .release(.left)])
    }

    @Test func twoFingerTapRightClicksUnderTheFirst() {
        var h = Hand(.direct)
        h.down(1, p(100, 100), 0); h.down(2, p(170, 100), 0.03); h.up(1, p(100, 100), 0.1); h.up(2, p(170, 100), 0.12)
        #expect(h.actions == [.moveTo(p(100, 100)), .click(.right)])
    }

    @Test func twoFingersScrollWhereTheFirstCameDown() {
        var h = Hand(.direct)
        h.down(1, p(100, 100), 0); h.down(2, p(200, 100), 0.02)
        h.move([1: p(100, 130), 2: p(200, 130)], 0.1); h.move([1: p(100, 140), 2: p(200, 140)], 0.12)
        #expect(h.actions == [.scroll(by: CGSize(width: 0, height: 30), from: p(100, 100)), .scroll(by: CGSize(width: 0, height: 10), from: p(100, 100))])
    }

    @Test func oneFingerMovesAPictureLargerThanItsPlace() {
        var h = Hand(.direct)
        h.touch.canPan = true
        h.down(1, p(100, 100), 0)
        h.move([1: p(120, 130)], 0.05); h.move([1: p(130, 140)], 0.06)
        h.up(1, p(130, 140), 0.07)
        let panned = h.events.reduce(CGSize.zero) { if case .pan(let d) = $1 { CGSize(width: $0.width + d.width, height: $0.height + d.height) } else { $0 } }
        #expect(panned == CGSize(width: 30, height: 40))
        guard case .viewportEnded(let v) = h.events.last else { Issue.record("no end"); return }
        #expect(v.width > 100)
        #expect(h.buttons.isEmpty)
    }
}

@Suite struct MotionTests {
    @Test func slowIsFinerAndFastGoesFurther() {
        #expect(PointerMotion.gain(10) == 0.5)
        #expect(abs(PointerMotion.gain(200) - 1) < 0.001)
        #expect(PointerMotion.gain(5000) == 2.2)
        #expect(stride(from: 0, through: 1200, by: 10).map { PointerMotion.gain(CGFloat($0)) }.isSorted)
    }

    @Test func slowMovementAddsUp() {
        var m = PointerMotion()
        var total: CGFloat = 0
        for _ in 0..<100 { total += m.pixels(CGSize(width: 0.1, height: 0), fingerSpeed: 12, scale: 0.4).width }
        #expect(abs(total - 10 * 0.5 / 0.4) <= 1) // 12.5 pixels, none lost to rounding
    }

    @Test func zoomMakesItFiner() {
        var a = PointerMotion(), b = PointerMotion()
        let d = CGSize(width: 40, height: 0)
        #expect(a.pixels(d, fingerSpeed: 200, scale: 0.5).width == 80)
        #expect(b.pixels(d, fingerSpeed: 200, scale: 2).width == 20)
    }

    @Test func glideEnds() {
        #expect(Glide(velocity: CGSize(width: 50, height: 0)) == nil)
        var g = Glide(velocity: CGSize(width: 2000, height: 0))!
        var x: CGFloat = 0, steps = 0
        while let d = g.step(1 / 60), steps < 1000 { x += d.width; steps += 1 }
        #expect(steps < 100)
        #expect(abs(x - 360) < 5)
    }
}

private extension Array where Element: Comparable {
    var isSorted: Bool { zip(self, dropFirst()).allSatisfy { $0 <= $1 } }
}

@Suite struct ModifierTests {
    /// ⌘C typed fast: Command is up before C is, and the next key is plain.
    @Test func aModifierUsedWithAKeyIsNoTap() {
        var m = ModifierKeys()
        _ = m.down(.command, at: 0)
        m.use()
        #expect(m.up(.command, at: 0.1) == [.init(0xE3, false)])
        #expect(m[.command] == .off)
    }

    @Test func aTapHoldsItForOneKey() {
        var m = ModifierKeys()
        #expect(m.down(.command, at: 0) == [.init(0xE3, true)])
        #expect(m.up(.command, at: 0.1).isEmpty)
        #expect(m[.command] == .once)
        #expect(m.consume() == [.init(0xE3, false)])
        #expect(m.active.isEmpty)
        #expect(m.consume().isEmpty)
    }

    @Test func aSecondTapLocksAndAThirdLetsGo() {
        var m = ModifierKeys()
        _ = m.down(.shift, at: 0); _ = m.up(.shift, at: 0.05)
        _ = m.down(.shift, at: 0.2); #expect(m.up(.shift, at: 0.25).isEmpty)
        #expect(m[.shift] == .locked)
        #expect(m.consume().isEmpty)
        #expect(m.active == .shift)
        _ = m.down(.shift, at: 5)
        #expect(m.up(.shift, at: 5.1) == [.init(0xE1, false)])
    }

    @Test func aSlowSecondTapTurnsItOff() {
        var m = ModifierKeys()
        _ = m.down(.control, at: 0); _ = m.up(.control, at: 0.05)
        _ = m.down(.control, at: 2)
        #expect(m.up(.control, at: 2.1) == [.init(0xE0, false)])
    }

    @Test func heldWhileTypingWorksLikeARealKey() {
        var m = ModifierKeys()
        _ = m.down(.command, at: 0)
        #expect(m.consume().isEmpty) // Tab
        #expect(m.consume().isEmpty) // Tab
        #expect(m.up(.command, at: 0.3) == [.init(0xE3, false)])
        #expect(m[.command] == .off)
    }

    /// Folding the iPhone takes the touch away: Command must not stay on.
    @Test func aCancelledTouchLeavesNothingOn() {
        var m = ModifierKeys()
        _ = m.down(.command, at: 0)
        #expect(m.cancel(.command) == [.init(0xE3, false)])
        #expect(m.active.isEmpty)
        #expect(m.up(.command, at: 0.1).isEmpty)
        #expect(m.cancel(.command).isEmpty)
        // Not the first half of a lock either.
        _ = m.down(.command, at: 0.2); _ = m.up(.command, at: 0.25)
        #expect(m[.command] == .once)
    }

    @Test func releaseAllReleasesWhatIsDown() {
        var m = ModifierKeys()
        _ = m.down(.command, at: 0); _ = m.up(.command, at: 0.1); _ = m.down(.shift, at: 0.2)
        #expect(Set(m.releaseAll().map(\.usage)) == [0xE1, 0xE3])
        #expect(m.releaseAll().isEmpty)
        #expect(m.up(.shift, at: 1).isEmpty)
    }
}
