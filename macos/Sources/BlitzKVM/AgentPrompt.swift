import Foundation
import JetKVMCore

/// The text a person pastes to their agent to set a connection up. An agent
/// reads it, so it is in Simplified Technical English: one instruction per
/// sentence, one word per thing. It holds no secret; the bridge has the
/// token from the Keychain.
enum AgentPrompt {
    /// This app's binary: what an agent's configuration runs.
    static var command: String { Bundle.main.executablePath ?? "/Applications/BlitzKVM.app/Contents/MacOS/BlitzKVM" }

    static func arguments(for connection: AgentConnection) -> [String] { ["mcp", "--connection", connection.name] }

    /// `devices`: the names of the computers it covers now.
    static func text(for connection: AgentConnection, devices: [String], style: AgentPromptStyle) -> String {
        let steps = switch style {
        case .generic: generic(connection, devices)
        case .mcporter: mcporter(connection, devices)
        }
        return """
        Set up the MCP server "\(connection.name)" on this Mac. With it, you can \(ability(connection)) through BlitzKVM.

        \(steps.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n"))

        Rules:
        - Do not send keyboard, mouse or power input during this setup.
        - The server needs no token and no password. BlitzKVM keeps the token in the Keychain. Do not look for it, and do not ask me for it.
        - If a step fails, stop and show me the error message.
        """
    }

    private static func generic(_ connection: AgentConnection, _ devices: [String]) -> [String] {
        let arguments = arguments(for: connection)
        let test = connection.isSingleDevice
            ? ["Call the tool screenshot."]
            : ["Call the tool list_devices. It shows which computers are ready.", "Call the tool screenshot for one computer that is ready."]
        return [
            """
            Look in your user configuration for an MCP server with the name "\(connection.name)". If it exists, show it to me and ask me before you replace it.
            """,
            """
            Add this server to your user configuration, not to the configuration of a project:
               - Transport: stdio
               - Command: \(command)
               - Arguments: \(json(arguments))
            """,
            "Connect to the server. If you must restart for this, tell me now, and continue with the next step after the restart.",
        ] + test + ["Tell me which steps were successful."]
    }

    private static func mcporter(_ connection: AgentConnection, _ devices: [String]) -> [String] {
        let name = connection.name
        let call = "mcporter call \(name).screenshot"
        let test = connection.isSingleDevice
            ? ["Take a screenshot: `\(call) --save-images \"$(mktemp -d)\"`"]
            : ["Show which computers are ready: `mcporter call \(name).list_devices`",
               "Take a screenshot of one computer that is ready: `\(call) device=\(quoted(devices.first ?? "<name>")) --save-images \"$(mktemp -d)\"`"]
        return [
            "Run `mcporter config get \(name)`. The error \"Unknown server\" is correct here: continue with the next step. If the server exists, show it to me and ask me before you replace it, because the next command replaces it without a question.",
            """
            Add the server to the user configuration of mcporter:
               mcporter config add \(name) --scope home --command \(quoted(command)) -- \(arguments(for: connection).joined(separator: " "))
            """,
            "Make sure that mcporter finds the tools: `mcporter list \(name)`",
        ] + test + ["Tell me which steps were successful."]
    }

    private static func ability(_ connection: AgentConnection) -> String {
        let computers = connection.isSingleDevice ? "my computer" : "my computers"
        return connection.highestRole == .view ? "see the screen of \(computers)" : "see and operate \(computers)"
    }

    private static func json(_ arguments: [String]) -> String {
        "[" + arguments.map { "\"\($0)\"" }.joined(separator: ", ") + "]"
    }

    /// For a shell, whatever the path or the computer's name holds.
    private static func quoted(_ text: String) -> String {
        let oneLine = text.components(separatedBy: .newlines).joined(separator: " ")
        let plain = oneLine.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "/._-".unicodeScalars.contains($0) }
        return plain && !oneLine.isEmpty ? oneLine : "'" + oneLine.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
