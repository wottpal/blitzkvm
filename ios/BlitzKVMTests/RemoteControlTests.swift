import JetKVMCore
import RemoteControlKit
import XCTest
@testable import BlitzKVM

/// What reaches the engine, frame by frame.
@MainActor
private final class Wire {
    var frames: [(FrameType, [UInt8])] = []

    func take(_ data: Data) {
        var parser = FrameParser()
        for (type, payload) in (try? parser.feed(data)) ?? [] { if let type { frames.append((type, [UInt8](payload))) } }
    }

    /// Keys as "+04" and "-04".
    var keys: [String] { frames.filter { $0.0 == .key }.map { ($0.1[1] == 1 ? "+" : "-") + String(format: "%02X", $0.1[0]) } }
    var pointer: [(x: Int, y: Int, buttons: UInt8)] {
        frames.filter { $0.0 == .absPointer }.map { f in
            func value(_ i: Int) -> Int { f.1[i..<i + 4].reduce(0) { $0 << 8 | Int($1) } }
            return (value(0), value(4), f.1[8])
        }
    }
}

@MainActor
final class RemotePointerTests: XCTestCase {
    private let wire = Wire()

    private func pointer() -> RemotePointer {
        let p = RemotePointer()
        p.send = { [wire] in wire.take($0) }
        p.setStage(CGRect(x: 0, y: 0, width: 400, height: 225), typing: false, animated: false)
        p.setContent(CGSize(width: 1600, height: 900))
        p.isLive = true
        return p
    }

    func testDirectTapClicksUnderTheFinger() {
        let p = pointer()
        p.handle([.touched, .moveTo(CGPoint(x: 100, y: 56.25)), .click(.left)], onPicture: true)
        let last = wire.pointer.last!
        XCTAssertEqual(last.buttons, 1)
        XCTAssertEqual(Double(last.x), 32767 * 400 / 1599, accuracy: 2)
        XCTAssertEqual(Double(last.y), 32767 * 225 / 899, accuracy: 2)
        // It hovered there before it pressed.
        XCTAssertEqual(wire.pointer.dropLast().last?.buttons, 0)
        XCTAssertEqual(wire.pointer.dropLast().last?.x, last.x)
    }

    func testAClickIsReleasedByItself() async {
        let p = pointer()
        p.handle([.touched, .click(.right)], onPicture: false)
        XCTAssertEqual(wire.pointer.last?.buttons, 2)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(wire.pointer.last?.buttons, 0)
    }

    func testAWobblyTapClicksWhereThePointerWas() {
        let p = pointer()
        p.handle([.touched, .move(by: CGSize(width: 6, height: 0), speed: 300), .click(.left)], onPicture: false)
        XCTAssertEqual(Double(wire.pointer.last!.x), 16384, accuracy: 1)
    }

    func testOnlyALiveSessionGetsInput() {
        let p = pointer()
        p.handle([.touched, .press(.left)], onPicture: false)
        p.isLive = false
        let n = wire.frames.count
        p.handle([.move(by: CGSize(width: 50, height: 0), speed: 300), .click(.left), .scroll(by: CGSize(width: 0, height: 80), from: nil)], onPicture: false)
        p.button(.left, down: true)
        XCTAssertEqual(wire.frames.count, n)
        // Back: the button from before isn't down any more.
        p.isLive = true
        p.handle([.move(by: CGSize(width: 50, height: 0), speed: 300)], onPicture: false)
        XCTAssertEqual(wire.pointer.last?.buttons, 0)
    }

    func testLeavingReleasesADrag() {
        let p = pointer()
        p.handle([.touched, .press(.left)], onPicture: false)
        XCTAssertEqual(wire.pointer.last?.buttons, 1)
        p.releaseAll()
        XCTAssertEqual(wire.pointer.last?.buttons, 0)
    }

    func testFingersScrollThePictureWithThem() {
        let p = pointer()
        p.handle([.touched, .scroll(by: CGSize(width: 0, height: 20), from: nil)], onPicture: false)
        XCTAssertEqual(wire.frames.last?.0, .wheel)
        XCTAssertEqual(wire.frames.last?.1[0], 1) // up, as the content goes down
    }

    func testRelativeMovementsForABIOS() {
        let p = pointer()
        p.relative = true
        p.handle([.touched, .move(by: CGSize(width: 10, height: -10), speed: 200)], onPicture: false)
        XCTAssertEqual(wire.frames.last?.0, .relPointer)
        XCTAssertTrue(wire.pointer.isEmpty)
    }

    func testTypingZoomsToThePointerAndBack() {
        let p = pointer()
        p.setStage(CGRect(x: 0, y: 0, width: 400, height: 420), typing: true, animated: false)
        XCTAssertFalse(p.viewport.isFit)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 400, height: 420).contains(p.pointerInView))
        p.setStage(CGRect(x: 0, y: 0, width: 400, height: 225), typing: false, animated: false)
        XCTAssertTrue(p.viewport.isFit)
    }

    func testAZoomOfOnesOwnStays() {
        let p = pointer()
        p.setStage(CGRect(x: 0, y: 0, width: 400, height: 420), typing: true, animated: false)
        p.handle([.touched, .zoom(by: 1.5, at: CGPoint(x: 200, y: 200))], onPicture: true)
        p.setStage(CGRect(x: 0, y: 0, width: 400, height: 225), typing: false, animated: false)
        XCTAssertFalse(p.viewport.isFit)
    }
}

@MainActor
final class RemoteKeyboardTests: XCTestCase {
    private let wire = Wire()

    private func keyboard(_ layout: String = "de-DE", _ system: RemoteSystem = .mac) -> RemoteKeyboard {
        let k = RemoteKeyboard()
        k.send = { [wire] in wire.take($0) }
        k.use(layout: layout, system: system)
        k.isLive = true
        return k
    }

    private func settle(_ k: RemoteKeyboard) async {
        for _ in 0..<400 where k.keysHeld { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func testTypesWithTheComputersLayout() async {
        let k = keyboard()
        k.type("z@é")
        await settle(k)
        XCTAssertEqual(wire.keys, ["+1C", "-1C", "+E2", "+0F", "-0F", "-E2", "+2E", "-2E", "+08", "-08"])
    }

    func testAltGrOnAPC() async {
        let k = keyboard("de-DE", .pc)
        k.type("@")
        await settle(k)
        XCTAssertEqual(wire.keys, ["+E6", "+14", "-14", "-E6"])
    }

    func testAModifierHoldsForOneCharacterOfSeveral() async {
        let k = keyboard()
        k.modifierDown(.command); k.modifierUp(.command)
        k.type("ab")
        await settle(k)
        XCTAssertEqual(wire.keys, ["+E3", "+04", "-04", "-E3", "+05", "-05"])
        XCTAssertTrue(k.modifiers.active.isEmpty)
    }

    func testAKeyStaysDownUntilItsLifted() async {
        let k = keyboard()
        k.press(HID.left)
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(wire.keys, ["+50"])
        k.release(HID.left)
        XCTAssertEqual(wire.keys, ["+50", "-50"])
    }

    func testChordsDontRepeatAHeldModifier() async {
        let k = keyboard()
        k.modifierDown(.command)
        k.chord([.command, .shift], 0x04)
        await settle(k)
        k.modifierUp(.command)
        XCTAssertEqual(wire.keys, ["+E3", "+E1", "+04", "-04", "-E1", "-E3"])
    }

    func testCorrectionsDeleteThenType() async {
        let k = keyboard("en-US")
        k.apply(TextEdit(from: "teh", to: "the"))
        await settle(k)
        XCTAssertEqual(wire.keys, ["+2A", "-2A", "+2A", "-2A", "+0B", "-0B", "+08", "-08"])
    }

    func testStoppingALongTextLeavesNothingDown() async {
        let k = keyboard()
        k.type(String(repeating: "A", count: 200))
        XCTAssertEqual(k.progress?.total, 200)
        try? await Task.sleep(for: .milliseconds(80))
        k.cancelTyping()
        let n = wire.keys.count
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(wire.keys.count, n)
        XCTAssertNil(k.progress)
        var down: Set<Substring> = []
        for key in wire.keys { if key.first == "+" { down.insert(key.dropFirst()) } else { down.remove(key.dropFirst()) } }
        XCTAssertTrue(down.isEmpty, "\(down)")
    }

    func testLeavingReleasesALockedModifier() {
        let k = keyboard()
        k.modifierDown(.command); k.modifierUp(.command); k.modifierDown(.command); k.modifierUp(.command)
        XCTAssertEqual(k.modifiers[.command], .locked)
        k.releaseAll()
        XCTAssertEqual(wire.keys, ["+E3", "-E3"])
        XCTAssertTrue(k.modifiers.active.isEmpty)
    }

    func testNamesWhatTheLayoutLacks() async {
        let k = keyboard()
        k.type("a😀b")
        await settle(k)
        XCTAssertEqual(k.untypeable, "😀")
        XCTAssertEqual(wire.keys, ["+04", "-04", "+05", "-05"])
    }

    /// Nothing typed while the connection is down comes out later.
    func testNothingIsQueuedWithoutASession() async {
        let k = keyboard()
        k.isLive = false
        k.type("secret")
        k.tap(HID.returnKey)
        k.isLive = true
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(wire.keys.isEmpty)
    }
}

@MainActor
final class KeyCaptureTests: XCTestCase {
    func testEditsReachTheRemote() {
        let c = KeyCapture()
        var edits: [TextEdit] = []
        c.onEdit = { edits.append($0) }
        c.insertText("ls")
        c.deleteBackward()
        c.insertText("\n")
        XCTAssertEqual(edits, [TextEdit(deletions: 0, insertion: "ls"), TextEdit(deletions: 1, insertion: ""), TextEdit(deletions: 0, insertion: "\n")])
    }

    /// Delete works though nothing was typed: the computer has text there.
    func testDeleteWithoutTypingFirst() {
        let c = KeyCapture()
        var deleted = 0
        c.onEdit = { deleted += $0.deletions }
        for _ in 0..<60 { c.deleteBackward() }
        XCTAssertEqual(deleted, 60)
        XCTAssertTrue(c.hasText)
    }

    func testComposedTextWaitsUntilItsFinal() {
        let c = KeyCapture()
        var edits: [TextEdit] = []
        c.onEdit = { edits.append($0) }
        c.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
        c.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
        XCTAssertTrue(edits.isEmpty)
        c.insertText("你好")
        XCTAssertEqual(edits.map(\.insertion).joined(), "你好")
        XCTAssertEqual(edits.map(\.deletions).reduce(0, +), 0)
    }
}

@MainActor
final class ComputersTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    func testSavesAndSortsByLastUse() {
        let c = Computers(folder: folder)
        c.save(Device(name: "B", addresses: ["b.local"], lastConnected: Date(timeIntervalSince1970: 10)))
        c.save(Device(name: "A", addresses: ["a.local"], lastConnected: Date(timeIntervalSince1970: 20)))
        c.save(Device(name: "New", addresses: ["n.local"]))
        XCTAssertEqual(Computers(folder: folder).devices.map(\.name), ["A", "B", "New"])
    }

    func testRecognizesASavedJetKVM() {
        let c = Computers(folder: folder)
        c.save(Device(name: "Mac", addresses: ["192.168.1.40"], deviceID: "id-1"))
        XCTAssertNotNil(c.existing(deviceID: "id-1", addresses: ["10.0.0.1"]))
        XCTAssertNotNil(c.existing(deviceID: nil, addresses: ["192.168.1.40"]))
        // The same private address elsewhere is another JetKVM.
        XCTAssertNil(c.existing(deviceID: "id-2", addresses: ["192.168.1.40"]))
    }

    func testRemovingForgetsThePictureAndPreferences() {
        let c = Computers(folder: folder)
        let d = Device(name: "Mac", addresses: ["a"])
        c.save(d)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        c.setPicture(image, for: d.id)
        c.update(d.id) { $0.brokerID = "broker" }
        XCTAssertEqual(c.device(broker: "broker")?.id, d.id)
        XCTAssertNotNil(Computers(folder: folder).pictures[d.id])
        c.remove(d)
        let again = Computers(folder: folder)
        XCTAssertTrue(again.devices.isEmpty && again.pictures.isEmpty && again.preferences.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("picture-\(d.id).jpg").path))
    }

    /// A link shows the computer; only the person adds it.
    func testALinkAddsNothingByItself() throws {
        let model = AppModel()
        let before = model.computers.devices
        let url = try XCTUnwrap(URL(string: DeviceInvite(Device(name: "Other", addresses: ["evil.example"])).link))
        model.open(url: url)
        XCTAssertEqual(model.computers.devices, before)
        XCTAssertEqual(model.adding?.invite?.addresses, ["evil.example"])
        XCTAssertNil(model.remote)
    }

    /// The attack: a link with the ID and the address of a saved JetKVM and
    /// a stranger's address. Adding it must not lead the stored password
    /// there.
    func testALinkCantReachAStoredPassword() throws {
        let c = Computers(folder: folder)
        let mine = Device(name: "Mac", addresses: ["192.168.1.40"], deviceID: "id-1")
        c.save(mine)
        var bait = DeviceInvite(mine)
        bait.addresses = ["evil.example", "192.168.1.40"]
        let model = AppModel()
        model.open(url: try XCTUnwrap(URL(string: bait.link)))
        let shown = try XCTUnwrap(model.adding?.invite)
        XCTAssertNil(shown.deviceID)

        let added = c.add(shown.device, trusted: false)
        XCTAssertNotEqual(added.id, mine.id)
        XCTAssertNotEqual(added.credentialAccount, mine.credentialAccount)
        XCTAssertEqual(c.device(mine.id)?.addresses, ["192.168.1.40"])
        // Connected, the stranger claims the ID: it isn't believed, or the
        // next connection would use the stored password.
        XCTAssertFalse(c.mayAdopt(deviceID: "id-1", for: added.id))
        XCTAssertTrue(c.mayAdopt(deviceID: "id-2", for: added.id))
    }

    func testAScannedCodeAddsAddressesToASavedComputer() {
        let c = Computers(folder: folder)
        let mine = Device(name: "Mac", addresses: ["192.168.1.40"], deviceID: "id-1")
        c.save(mine)
        let updated = c.add(Device(name: "Mac", addresses: ["192.168.1.40", "mac.example.ts.net"], deviceID: "id-1"), trusted: true)
        XCTAssertEqual(updated.id, mine.id)
        XCTAssertEqual(c.devices.count, 1)
        XCTAssertEqual(updated.addresses, ["192.168.1.40", "mac.example.ts.net"])
    }
}
