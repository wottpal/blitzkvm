import JetKVMCore
import XCTest
@testable import BlitzKVM

final class InputControllerTests: XCTestCase {
    /// A matched 1504-wide remote on a 1512 pt Retina screen in full screen:
    /// 8 px of margin left and right of the video.
    private let layout = VideoLayout(x: 8, y: 0, width: 3008, height: 1896, nearest: true)

    private func pointerReports(_ moves: [(Double, Double, UInt8)]) -> [Data] {
        let input = InputController()
        var sent: [Data] = []
        input.send = { sent.append($0) }
        for (px, py, buttons) in moves { input.mouse(at: (px, py), in: layout, buttons: buttons) }
        return sent
    }

    func testTheMarginKeepsThePointerOnTheVideoEdge() {
        // A fast move: the last event inside the video is 8 px short of its
        // edge, the next one is in the margin.
        let sent = pointerReports([(3008, 948, 0), (3022, 948, 0)])
        XCTAssertEqual(sent.last, EngineProtocol.absolutePointer(x: 32767, y: 16384, buttons: 0))
    }

    // MARK: Shortcuts for This Mac

    private let option = LocalShortcut.option
    private let fn = LocalShortcut.function

    private func isolatedDefaults() -> UserDefaults {
        let name = "ShortcutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testFirstCaptureAsksOnceAndNeverOpensSettingsByItself() {
        var prompts = 0
        let access = AccessibilityAccess(defaults: isolatedDefaults(), check: { prompt in
            if prompt { prompts += 1 }
            return false
        }, openSettings: { XCTFail() })
        let input = InputController(access: access)
        input.viewOnly = true
        input.setCaptured(true)
        XCTAssertEqual(prompts, 0)
        input.viewOnly = false
        input.setCaptured(true)
        input.ensureEventTap()
        input.focusLost()
        input.setCaptured(true)
        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(input.needsAccessibility)
    }

    func testPreviouslyAskedButUntrustedBuildOffersSettingsOnExplicitRequestOnly() {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: "askedForAccessibility") // survives a signing team change
        var prompts = 0, opens = 0
        var trusted = false
        let access = AccessibilityAccess(defaults: defaults, check: { prompt in
            if prompt { prompts += 1 }
            return trusted
        }, openSettings: { opens += 1 })
        let input = InputController(access: access)
        input.setCaptured(true)
        input.ensureEventTap()
        XCTAssertTrue(input.captured)
        XCTAssertTrue(input.needsAccessibility)
        XCTAssertEqual(opens, 0)
        XCTAssertFalse(access.request())
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(prompts, 0)
        input.focusLost()
        XCTAssertFalse(input.needsAccessibility)
        trusted = true
        XCTAssertTrue(access.request())
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(prompts, 0)
    }

    func testTapSwallowsBothAppSwitchChordsOnlyDuringActiveCapture() {
        let (input, sent) = captured([LocalShortcut(keyCode: nil, modifiers: option | fn)])
        let cmd = LocalShortcut.command | 0x08
        let both = cmd | LocalShortcut.shift | 0x02
        func passed(_ type: CGEventType, _ code: Int64, _ flags: UInt64, active: Bool = true) -> Bool {
            let event = CGEvent(source: nil)!
            event.type = type
            event.flags = CGEventFlags(rawValue: flags)
            event.setIntegerValueField(.keyboardEventKeycode, value: code)
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            return input.handleTap(type: type, event: event, posted: false, active: active) != nil
        }
        XCTAssertTrue(passed(.keyDown, 0x30, cmd, active: false))
        XCTAssertFalse(passed(.flagsChanged, 0x37, cmd))
        XCTAssertFalse(passed(.keyDown, 0x30, cmd))
        XCTAssertFalse(passed(.keyUp, 0x30, cmd))
        XCTAssertFalse(passed(.flagsChanged, 0x38, both))
        XCTAssertFalse(passed(.keyDown, 0x30, both))
        XCTAssertFalse(passed(.keyUp, 0x30, both))
        XCTAssertFalse(passed(.flagsChanged, 0x38, cmd))
        XCTAssertFalse(passed(.flagsChanged, 0x37, 0))
        let keys: [(UInt8, Bool)] = [(227, true), (43, true), (43, false), (225, true),
                                     (43, true), (43, false), (225, false), (227, false)]
        XCTAssertEqual(sent(), keys.map { EngineProtocol.key(hid: $0.0, pressed: $0.1) })
        XCTAssertFalse(input.keysHeld)
        input.focusLost()
        XCTAssertTrue(passed(.keyDown, 0x30, both))
    }

    /// A captured controller (no Accessibility prompt, no tap in tests).
    private func captured(_ shortcuts: [LocalShortcut]) -> (InputController, () -> [Data]) {
        let input = InputController(access: AccessibilityAccess(defaults: isolatedDefaults(), check: { _ in false },
                                                               openSettings: { XCTFail() }))
        var sent: [Data] = []
        input.send = { sent.append($0) }
        input.localShortcuts = { shortcuts }
        input.setCaptured(true)
        sent.removeAll()
        return (input, { sent })
    }

    // Create AppKit events without posting input to this Mac or a real device.
    private func scrollEvent(_ y: Int32, x: Int32 = 0, at time: Double = 1, phase: CGScrollPhase? = nil,
                             momentum: CGMomentumScrollPhase = .none, unit: CGScrollEventUnit = .pixel) -> NSEvent {
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!
        cg.timestamp = UInt64(time * 1e9)
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return NSEvent(cgEvent: cg)!
    }

    func testScrollStopsAtLiftAndDoesNotReplayMomentum() {
        let (input, sent) = captured([])
        input.scroll(scrollEvent(3, phase: .began))
        XCTAssertEqual(sent(), [EngineProtocol.wheel(y: 1, x: 0)])
        input.scroll(scrollEvent(0, at: 1.01, phase: .ended))
        let before = sent()
        for i in 1...120 {
            let event = scrollEvent(Int32(121 - i), at: 1.01 + Double(i) / 120, momentum: i == 1 ? .begin : .continuous)
            XCTAssertFalse(event.momentumPhase.isEmpty)
            input.scroll(event)
        }
        XCTAssertEqual(sent().count, before.count, "no wheel frames after lift")
        input.scroll(scrollEvent(-3, at: 2.02, phase: .began))
        XCTAssertEqual(sent().last, EngineProtocol.wheel(y: -1, x: 0))
    }

    func testScrollHonorsCaptureViewOnlyAndAxisSigns() {
        let (input, sent) = captured([])
        input.scroll(scrollEvent(3, x: -3, phase: .began))
        input.invertScroll = true
        input.scroll(scrollEvent(3, x: -3, at: 1.01, phase: .began))
        input.scroll(scrollEvent(-3, x: 2, unit: .line))
        XCTAssertEqual(sent(), [EngineProtocol.wheel(y: 1, x: 1), EngineProtocol.wheel(y: -1, x: -1),
                                EngineProtocol.wheel(y: 3, x: 2)])
        input.viewOnly = true
        input.scroll(scrollEvent(120))
        XCTAssertEqual(sent().count, 3)
        input.viewOnly = false
        input.setCaptured(false)
        let before = sent()
        input.scroll(scrollEvent(120))
        XCTAssertEqual(sent(), before)
    }

    func testScrollGesturesAreIndependentAndCancellationIsSilent() {
        let (input, sent) = captured([])
        input.scroll(scrollEvent(0, phase: .began))
        input.scroll(scrollEvent(1, at: 1.01, phase: .changed))
        input.scroll(scrollEvent(0, at: 1.02, phase: .ended))
        input.scroll(scrollEvent(1, at: 1.03, phase: .began))
        input.scroll(scrollEvent(-60, at: 1.04, phase: .cancelled))
        input.scroll(scrollEvent(1, at: 1.05))
        XCTAssertEqual(sent(), Array(repeating: EngineProtocol.wheel(y: 1, x: 0), count: 3))
    }

    func testAKeyShortcutStaysHere() {
        let (input, _) = captured([LocalShortcut(keyCode: 2, modifiers: LocalShortcut.control | option, keyLabel: "D")])
        XCTAssertEqual(input.route(.keyDown, keyCode: 2, flags: LocalShortcut.control | option, fromApp: false), .local)
        XCTAssertEqual(input.route(.keyUp, keyCode: 2, flags: LocalShortcut.control | option, fromApp: false), .local)
        XCTAssertEqual(input.route(.keyDown, keyCode: 2, flags: LocalShortcut.control, fromApp: false), .remote)
        XCTAssertEqual(input.route(.keyUp, keyCode: 2, flags: 0, fromApp: false), .remote)
    }

    /// Logi Options+ posts a button's ⌃⌥⇧⌘F12 as F12 with fn alone and adds
    /// the modifiers in its own tap: the tap ahead of it must leave the key
    /// to the tap behind it, where it is the shortcut.
    func testKeysAppsPostAreDecidedBehindTheOtherTaps() {
        XCTAssertFalse(InputController.tapHandles(posted: false, fromApp: true, hasPostedTap: true))
        XCTAssertTrue(InputController.tapHandles(posted: true, fromApp: true, hasPostedTap: true))
        XCTAssertTrue(InputController.tapHandles(posted: false, fromApp: false, hasPostedTap: true))
        XCTAssertFalse(InputController.tapHandles(posted: true, fromApp: false, hasPostedTap: true), "typed keys are decided once")
        XCTAssertTrue(InputController.tapHandles(posted: false, fromApp: true, hasPostedTap: false), "without the second tap, as before")

        let all = LocalShortcut.control | option | LocalShortcut.shift | LocalShortcut.command
        let (input, _) = captured([LocalShortcut(keyCode: 111, modifiers: all | fn, keyLabel: "F12")])
        XCTAssertEqual(input.route(.keyDown, keyCode: 111, flags: all | fn, fromApp: true), .local)
        XCTAssertEqual(input.route(.keyUp, keyCode: 111, flags: all | fn, fromApp: true), .local)
        XCTAssertEqual(input.route(.keyDown, keyCode: 111, flags: fn, fromApp: true), .remote, "as the tap ahead sees it")
    }

    func testModifiersAloneStayHereUntilAllAreUp() {
        let (input, sent) = captured([LocalShortcut(keyCode: nil, modifiers: option | fn)])
        // ⌥ goes down on the remote first: nothing says yet it's the shortcut.
        let optionDown = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(option | 0x20)),
                                          timestamp: 1, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: 0x3A)!
        XCTAssertTrue(input.handle(optionDown))
        XCTAssertEqual(sent().last, EngineProtocol.key(hid: 0xE2, pressed: true))
        // fn completes it: ⌥ is lifted on the remote, and from now on
        // everything stays here.
        XCTAssertEqual(input.route(.flagsChanged, keyCode: 63, flags: option | fn, fromApp: false), .local)
        XCTAssertEqual(sent().last, EngineProtocol.key(hid: 0xE2, pressed: false))
        XCTAssertEqual(input.route(.keyDown, keyCode: 0, flags: option | fn, fromApp: false), .local)
        XCTAssertEqual(input.route(.flagsChanged, keyCode: 63, flags: option, fromApp: false), .local)
        XCTAssertEqual(input.route(.flagsChanged, keyCode: 0x3A, flags: 0, fromApp: false), .local)
        // All up: the next ⌥ goes to the remote again.
        XCTAssertEqual(input.route(.flagsChanged, keyCode: 0x3A, flags: option, fromApp: false), .remote)
    }

    func testAShortcutThatKeepsControlCapturesAgainWhenFocusReturns() {
        let dictation = LocalShortcut(keyCode: nil, modifiers: option | fn, keepsControl: true)
        let (input, _) = captured([dictation])
        XCTAssertEqual(input.route(.flagsChanged, keyCode: 63, flags: option | fn, fromApp: false), .local)
        // The dictation app's window takes focus, then hands it back.
        input.focusLost()
        XCTAssertFalse(input.captured)
        XCTAssertTrue(input.focusRegained())
        XCTAssertTrue(input.captured)
        // Again within the time (its window comes back to say it's done).
        input.focusLost()
        XCTAssertTrue(input.focusRegained())
        // Not after it, nor once released on purpose (⌃⌘).
        input.focusLost()
        XCTAssertFalse(input.focusRegained(now: ProcessInfo.processInfo.systemUptime + InputController.keepsControlFor))
        input.setCaptured(true)
        _ = input.route(.flagsChanged, keyCode: 63, flags: option | fn, fromApp: false)
        input.setCaptured(false)
        XCTAssertFalse(input.focusRegained())
    }

    func testAShortcutThatDoesntKeepControlLeavesFocusAlone() {
        let (input, _) = captured([LocalShortcut(keyCode: nil, modifiers: option | fn)])
        _ = input.route(.flagsChanged, keyCode: 63, flags: option | fn, fromApp: false)
        input.focusLost()
        XCTAssertFalse(input.focusRegained())
        XCTAssertFalse(input.captured)
    }

    func testAnotherAppsPasteIsHandledHere() {
        let (input, _) = captured([])
        var pastes = 0
        input.onPasteFromApp = { pastes += 1; return true }
        XCTAssertEqual(input.route(.keyDown, keyCode: 9, flags: LocalShortcut.command, fromApp: true), .drop)
        XCTAssertEqual(input.route(.keyUp, keyCode: 9, flags: LocalShortcut.command, fromApp: true), .drop)
        XCTAssertEqual(pastes, 1)
        // Typed ⌘V pastes the remote's clipboard, as always.
        XCTAssertEqual(input.route(.keyDown, keyCode: 9, flags: LocalShortcut.command, fromApp: false), .remote)
        // Nothing to paste: the app's ⌘V goes on to the remote.
        input.onPasteFromApp = { false }
        XCTAssertEqual(input.route(.keyDown, keyCode: 9, flags: LocalShortcut.command, fromApp: true), .remote)
    }

    func testKeysAfterAnAppsPasteWaitForIt() {
        let (input, sent) = captured([])
        input.onPasteFromApp = { input.holdKeys(); return true }
        // The dictation app holds ⌘ (sent), pastes, then presses Return.
        let commandDown = EngineProtocol.key(hid: 0xE3, pressed: true)
        let commandDownEvent = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(LocalShortcut.command | 0x08)), timestamp: 1, windowNumber: 0,
                                                context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 0x37)!
        XCTAssertTrue(input.handle(commandDownEvent))
        XCTAssertEqual(sent().last, commandDown)
        XCTAssertEqual(input.route(.keyDown, keyCode: 9, flags: LocalShortcut.command, fromApp: true), .drop)
        // ⌘ is lifted at once; Return waits for the paste.
        XCTAssertEqual(sent().last, EngineProtocol.key(hid: 0xE3, pressed: false))
        let returnKey = { (down: Bool) in
            NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [], timestamp: 2, windowNumber: 0,
                             context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 0x24)!
        }
        XCTAssertTrue(input.handle(returnKey(true)))
        XCTAssertTrue(input.handle(returnKey(false)))
        let before = sent().count
        input.releaseHeldKeys()
        XCTAssertEqual(Array(sent().suffix(from: before)), [EngineProtocol.key(hid: 0x28, pressed: true), EngineProtocol.key(hid: 0x28, pressed: false)])
        // Not held any more.
        XCTAssertTrue(input.handle(returnKey(true)))
        XCTAssertEqual(sent().last, EngineProtocol.key(hid: 0x28, pressed: true))
    }

    func testRepeatedReportsAreSentOnce() {
        let sent = pointerReports([(1000, 500, 0), (1000, 500, 0), (1000, 500, 1), (1000, 500, 1), (1000, 500, 0)])
        XCTAssertEqual(sent.count, 3)
    }
}
