import AppKit
@testable import BlitzKVM
import JetKVMCore
import XCTest

/// The overlay over the remote picture: its buttons work, and every other
/// point of it belongs to the remote computer.
@MainActor
final class AgentOverlayTests: XCTestCase {
    private func overlay(width: CGFloat, _ content: AgentOverlay.Content) -> (AgentOverlay, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let overlay = AgentOverlay(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        window.contentView = overlay
        overlay.show(content)
        overlay.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date() + 0.2)
        overlay.layoutSubtreeIfNeeded()
        return (overlay, window)
    }

    /// Every 4 points: the share the overlay takes, and the box around it.
    private func taken(_ overlay: AgentOverlay) -> (share: Double, box: NSRect) {
        var hits = 0, box = NSRect.null
        let points = stride(from: 2.0, to: overlay.bounds.width, by: 4).flatMap { x in stride(from: 2.0, to: overlay.bounds.height, by: 4).map { NSPoint(x: x, y: $0) } }
        for p in points where overlay.hitTest(overlay.convert(p, to: overlay.superview)) != nil {
            hits += 1
            box = box.union(NSRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4))
        }
        return (Double(hits) / Double(points.count), box)
    }

    func testOnlyControlsTakeClicks() {
        let now = Date()
        let presence = AgentPresence(agents: [.init(name: "blitzkvm · MacBook Pro", lastAction: "Pressed keys", at: now)])
        for width in [420.0, 1100.0] {
            let (overlay, window) = overlay(width: width, .init(presence: presence))
            let (share, box) = taken(overlay)
            print("width \(Int(width)): takes \(String(format: "%.2f", share * 100)) %, box \(box), host \(overlay.subviews.first?.frame ?? .zero)")
            XCTAssertGreaterThan(share, 0, "no button")
            XCTAssertLessThan(box.width, 260, "at \(width) it takes more than its button")
            XCTAssertLessThan(box.height, 60)
            window.close()
        }
    }

    /// The note about a new JetKVM has two buttons.
    func testNoticeButtons() {
        let notice = AgentOverlay.Notice(device: AgentDevice(id: "d", name: "Proxmox Server"), connections: ["blitzkvm"])
        let (overlay, window) = overlay(width: 900, .init(notice: notice))
        let (share, box) = taken(overlay)
        XCTAssertGreaterThan(share, 0)
        XCTAssertLessThan(box.width, 260)
        window.close()
    }

    /// A click on the button does what it says, and the
    /// keyboard stays where it was.
    func testTakeControlClicks() throws {
        let presence = AgentPresence(agents: [.init(name: "a", lastAction: "b", at: Date())])
        let (overlay, window) = overlay(width: 900, .init(presence: presence))
        var clicks = 0
        overlay.onTakeControl = { clicks += 1 }
        let before = window.firstResponder
        let (_, box) = taken(overlay)
        let at = overlay.convert(NSPoint(x: box.midX, y: box.midY), to: nil)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000)) // in a window that is up, but not in the way
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date() + 0.1)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            RunLoop.main.run(until: Date() + 0.1)
        }
        XCTAssertEqual(clicks, 1)
        XCTAssertTrue(window.firstResponder === before, "took the keyboard")
        window.close()
    }

    func testIdleTakesNothing() {
        let (overlay, window) = overlay(width: 800, .init())
        XCTAssertTrue(overlay.isHidden)
        XCTAssertEqual(taken(overlay).share, 0)
        window.close()
    }
}
