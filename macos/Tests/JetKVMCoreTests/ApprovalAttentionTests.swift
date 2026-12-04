import XCTest
@testable import JetKVMCore

final class ApprovalAttentionTests: XCTestCase {
    private func attention(fullScreen: Bool = true, key: Bool = true, onActiveSpace: Bool = true, appActive: Bool = true,
                           idle: TimeInterval = 2) -> ApprovalAttention {
        ApprovalAttention(fullScreen: fullScreen, key: key, onActiveSpace: onActiveSpace, appActive: appActive, idle: idle)
    }

    func testWatchingNeedsEverything() {
        XCTAssertTrue(attention().isWatching)
        // In a window next to other apps the prompt may be covered.
        XCTAssertFalse(attention(fullScreen: false).isWatching)
        // Open, but another window or app has the keyboard.
        XCTAssertFalse(attention(key: false).isWatching)
        XCTAssertFalse(attention(appActive: false).isWatching)
        // Full screen on another Space (another desktop is in view).
        XCTAssertFalse(attention(onActiveSpace: false).isWatching)
    }

    func testAnIdleUserMayHaveLeft() {
        XCTAssertTrue(attention(idle: 29.9).isWatching)
        XCTAssertFalse(attention(idle: 30).isWatching)
        XCTAssertFalse(attention(idle: 600).isWatching)
    }
}
