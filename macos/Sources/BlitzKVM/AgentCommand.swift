import Foundation
import JetKVMCore

/// `BlitzKVM mcp [--connection <name>]`: the bridge an agent starts, without
/// a window. It is the app's own binary because the Keychain knows it: the
/// secrets the app stored open for it without asking.
enum AgentCommand {
    /// Runs the bridge if the arguments ask for it, and then never returns.
    static func runIfAsked(_ args: [String]) {
        guard args.count > 1, args[1] == "mcp" else { return }
        var name = AgentConnection.defaultName
        var rest = args.dropFirst(2)
        while let arg = rest.popFirst() {
            switch arg {
            case "--connection":
                guard let value = rest.popFirst() else { stop("--connection needs a name") }
                name = value
            case "--help", "-h":
                print("usage: BlitzKVM mcp [--connection <name>]\n\nAn MCP server on standard input and output, for the agent connection <name>\n(default: \(AgentConnection.defaultName)) from BlitzKVM › Settings › Agents.")
                exit(0)
            default:
                stop("unknown argument \(arg)")
            }
        }
        serve(name)
    }

    private static func stop(_ message: String) -> Never {
        FileHandle.standardError.write(Data("BlitzKVM mcp: \(message)\n".utf8))
        exit(64)
    }

    private static func serve(_ name: String) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let bridge = AgentBridge(connection: name, source: AgentBridge.Source(
            access: { try AgentAccessList.load(from: AgentAccessList.defaultURL()) },
            devices: { DeviceStore.read(DeviceStore.defaultURL()) },
            secret: { Keychain.agentSecret(account: $0) }))
        let output = FileHandle.standardOutput
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let server = MCPServer(bridge: bridge, version: version) { message in
            // The client is gone when this fails; standard input ends too.
            try? output.write(contentsOf: message + Data([0x0A]))
        }
        Thread.detachNewThread {
            while let line = readLine(strippingNewline: true) { server.receive(Data(line.utf8)) }
            server.close()
            // Closing connections stops what the JetKVMs still type.
            Thread.sleep(forTimeInterval: 0.2)
            exit(0)
        }
        dispatchMain()
    }
}
