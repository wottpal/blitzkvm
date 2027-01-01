import XCTest

final class BundleTests: XCTestCase {
    func testLicensesMatchThePhoneBuild() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Licenses", withExtension: "txt"))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains("AMD FidelityFX Super Resolution 1"))
        XCTAssertTrue(text.contains("Go standard library and runtime"))
        XCTAssertTrue(text.contains("github.com/pion/webrtc/"))
        XCTAssertFalse(text.contains("## Sparkle"))
        XCTAssertFalse(text.contains("# JetKVM firmware"))
    }
}
