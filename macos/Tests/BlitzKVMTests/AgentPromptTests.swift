@testable import BlitzKVM
import JetKVMCore
import XCTest

final class AgentPromptTests: XCTestCase {
    private let all = AgentConnection(name: "blitzkvm")
    private let one = AgentConnection(name: "mac-mini", scope: .selected, roles: ["d1": .view])

    func testSaysWhatToRunAndHoldsNoSecret() {
        for style in AgentPromptStyle.allCases {
            let text = AgentPrompt.text(for: all, devices: ["Mac mini"], style: style)
            XCTAssertTrue(text.contains(AgentPrompt.command))
            XCTAssertTrue(text.contains("list_devices"))
            XCTAssertFalse(text.contains("jk_"))
            XCTAssertFalse(text.contains("Bearer"))
        }
    }

    func testOneComputer() {
        for style in AgentPromptStyle.allCases {
            let text = AgentPrompt.text(for: one, devices: ["Mac mini"], style: style)
            XCTAssertFalse(text.contains("list_devices"))
            XCTAssertFalse(text.contains("device="))
            XCTAssertTrue(text.contains("see the screen of my computer"))
        }
    }

    /// A computer's name goes into a shell command.
    func testNamesAreQuoted() {
        for (name, quoted) in [("Mini", "device=Mini"), ("Mac mini", "device='Mac mini'"), ("Sams' Mac", "device='Sams'\\'' Mac'"),
                               ("a; rm -rf ~", "device='a; rm -rf ~'"), ("$(x)\ny", "device='$(x) y'")] {
            XCTAssertTrue(AgentPrompt.text(for: all, devices: [name], style: .mcporter).contains(quoted + " "), name)
        }
    }

    /// Prints the texts to read and lint them (AGENT_PROMPTS=<dir>).
    func testWriteForReview() throws {
        guard let dir = ProcessInfo.processInfo.environment["AGENT_PROMPTS"] else { throw XCTSkip("only for review") }
        for (name, connection) in [("all", all), ("one", one)] {
            for style in AgentPromptStyle.allCases {
                try AgentPrompt.text(for: connection, devices: ["Sam's Mac mini"], style: style)
                    .write(toFile: "\(dir)/\(name)-\(style.rawValue).txt", atomically: true, encoding: .utf8)
            }
        }
    }
}
