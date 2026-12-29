import Foundation

/// What an agent sees: the JetKVM's own MCP tools, each with a `device` to
/// say which computer it means, and list_devices.
public enum AgentTools {
    public struct Tool {
        public let name: String
        public let role: AgentRole
        /// name, description and inputSchema, as tools/list has them.
        let object: [String: Any]

        var properties: [String: Any] {
            (object["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        }
    }

    public static let listDevices = "list_devices"
    public static let deviceArgument = "device"

    public static let catalog: [Tool] = {
        let objects = (try? JSONSerialization.jsonObject(with: Data(agentToolCatalogJSON.utf8))) as? [[String: Any]] ?? []
        return objects.compactMap { object in
            guard let name = object["name"] as? String, let role = (object["role"] as? String).flatMap(AgentRole.init(rawValue:)) else { return nil }
            return Tool(name: name, role: role, object: object.filter { $0.key != "role" })
        }
    }()

    static func tool(_ name: String) -> Tool? { catalog.first { $0.name == name } }

    /// Tools that only look, so a client may run them freely, and the bridge
    /// may repeat them when a connection breaks.
    static let readOnly: Set<String> = ["screenshot", "zoom", "list_methods", listDevices]

    /// Tools that newer firmware stops when their request ends.
    static let typing: Set<String> = ["type_text", "paste_text", "press_key"]

    /// tools/list for a connection. It depends on the connection alone, not
    /// on which JetKVMs exist or answer: clients cache it, and some miss a
    /// change.
    static func list(for connection: AgentConnection?) -> [[String: Any]] {
        guard let connection, let highest = connection.highestRole else { return [listDevicesTool] }
        var tools = catalog.filter { $0.role <= highest }.map { tool in
            var object = tool.object
            if !connection.isSingleDevice {
                var schema = object["inputSchema"] as? [String: Any] ?? ["type": "object"]
                var properties = schema["properties"] as? [String: Any] ?? [:]
                properties[deviceArgument] = ["type": "string", "description": "The computer: a name from list_devices."]
                schema["properties"] = properties
                schema["required"] = [deviceArgument] + (schema["required"] as? [String] ?? [])
                object["inputSchema"] = schema
            }
            if readOnly.contains(tool.name) { object["annotations"] = ["readOnlyHint": true] }
            return object
        }
        if !connection.isSingleDevice { tools.insert(listDevicesTool, at: 0) }
        return tools
    }

    private static let listDevicesTool: [String: Any] = [
        "name": listDevices,
        "description": "List the computers that this server can operate, with the role on each: view (see the screen), "
            + "control (operate the computer) or admin (also manage its JetKVM). It tells which ones answer now.",
        "inputSchema": ["type": "object", "properties": [String: Any]()],
        "annotations": ["readOnlyHint": true],
    ]

    static func instructions(for connection: AgentConnection?, devices: [String]) -> String {
        guard let connection else { return "This server has no computers yet. A person must set it up in BlitzKVM." }
        let about = "Start with the screenshot tool. All coordinates are pixels in the screenshot image of the same computer. "
            + "Each action returns a new screenshot. A person can watch the screen, and can take control of the keyboard and "
            + "mouse at any time. When OS Services reads the screen, a result with a screenshot also lists the windows and the "
            + "controls of the focused window, one per line with x,y and widthxheight in screenshot pixels. * marks the focused "
            + "window, and indentation shows nesting. For exact text, use copy_text, paste_text and terminal; they need OS "
            + "Services on the connected computer."
        if connection.isSingleDevice {
            return "This server operates the computer \(devices.first.map { "\"\($0)\"" } ?? "") that is connected to a JetKVM, "
                + "through its screen, keyboard and mouse. " + about
        }
        return "This server operates computers that are connected to JetKVMs, through their screens, keyboards and mice. "
            + "Each tool needs the computer in device: a name from list_devices. Always make sure that you use the computer "
            + "that the person means. Each result starts with the name of its computer. " + about
    }

    /// Why a JetKVM can't take a call, from its own tools/list (nil: it
    /// can). Firmware before 0.5.12-fork.4 ignores an argument it doesn't
    /// know, and would type with another layout, say.
    static func problem(calling name: String, arguments: [String: Any], on device: String, tools: [[String: Any]]) -> String? {
        guard let tool = tools.first(where: { $0["name"] as? String == name }) else {
            return "The firmware of \(device) doesn't have the tool \(name). A person can update it in BlitzKVM."
        }
        let known = (tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        guard let unknown = arguments.keys.sorted().first(where: { known[$0] == nil }) else { return nil }
        if Self.tool(name)?.properties[unknown] != nil {
            return "The firmware of \(device) doesn't know the argument \"\(unknown)\" of \(name). Call it without, or ask a person to update the firmware in BlitzKVM."
        }
        // A tool without arguments takes any: some clients send a filler.
        if known.isEmpty { return nil }
        return "\(name) does not have the argument \"\(unknown)\". Its arguments: \(known.keys.sorted().joined(separator: ", "))"
    }
}
