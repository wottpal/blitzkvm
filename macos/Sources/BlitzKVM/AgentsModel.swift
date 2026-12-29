import Foundation
import JetKVMCore

/// A JetKVM as the agent settings see it.
struct AgentDevice: Identifiable, Equatable {
    /// Its device ID; the library entry's own ID until the first connection
    /// taught it (then `isKnown` is false and it can't have agents yet).
    var id: String
    var name: String
    /// The own IDs of its library entries (someone may have added it twice),
    /// which stay when the device ID is learned.
    var entryIDs: Set<String> = []
    var isKnown = true
    /// A window on this Mac is connected to it.
    var isConnected = false
}

/// Whether a connection's token is on a JetKVM.
enum AgentAccessState: Equatable {
    /// The agent can use it.
    case ready
    /// BlitzKVM must connect to it once to create the token: by itself the
    /// next time you connect, or now (AgentsModel.finish).
    case waiting
    case working
    case failed(String)
}

/// An API token on a JetKVM, whoever made it (its web interface too).
struct AgentToken: Identifiable, Equatable {
    var id: String
    var name: String
    var role: AgentRole
    var lastUsed: Date?
    var expires: Date?
    /// The connection of this Mac it belongs to.
    var connectionID: String?
}

/// Agent access on one JetKVM, read while it is connected.
struct AgentDeviceAccess: Equatable {
    /// The JetKVM lets agents in at all (its own switch).
    var isOn: Bool
    /// A person took control: agents' keyboard and mouse input waits.
    var personHasControl = false
    var tokens: [AgentToken]
}

/// How the setup prompt adds the connection to an agent.
enum AgentPromptStyle: String, CaseIterable, Identifiable {
    /// The command and arguments, for any MCP client.
    case generic
    /// Through mcporter's user configuration.
    case mcporter

    var id: Self { self }
    var title: String { self == .generic ? "Any MCP Client" : "mcporter" }
}

/// The state behind every agent screen, and what they can do. AgentsService
/// is the real one; AgentsDemo has samples.
@MainActor
class AgentsModel: ObservableObject {
    /// Posted to open Settings › Agents.
    static let showSettings = Notification.Name("BlitzKVM.showAgentSettings")

    @Published var connections: [AgentConnection] = []
    @Published var devices: [AgentDevice] = []
    /// By connection ID, then device ID; only JetKVMs the connection covers.
    @Published var states: [String: [String: AgentAccessState]] = [:]
    /// By device ID, for the JetKVMs connected now.
    @Published var access: [String: AgentDeviceAccess] = [:]
    /// JetKVMs that a connection to all JetKVMs just took in, until the
    /// person has seen it: by device ID, the connections' names.
    @Published var newlyCovered: [String: [String]] = [:]
    /// Why the last change failed.
    @Published var error: String?

    func state(_ connection: AgentConnection, on device: AgentDevice) -> AgentAccessState? {
        states[connection.id]?[device.id]
    }

    /// The JetKVMs a connection covers, in the library's order.
    func covered(by connection: AgentConnection) -> [AgentDevice] {
        devices.filter { connection.role(on: $0.id) != nil }
    }

    /// The JetKVMs taken away from a connection to all.
    func leftOut(of connection: AgentConnection) -> [AgentDevice] {
        connection.scope == .all ? devices.filter { connection.excluded.contains($0.id) } : []
    }

    /// Why `name` can't be a connection's name, nil if it can.
    func problem(withName name: String, of connection: AgentConnection) -> String? {
        if name.isEmpty { return "Give it a name." }
        if !AgentConnection.isValid(name: name) { return "Use up to 32 lowercase letters, digits and dashes." }
        if connections.contains(where: { $0.name == name && $0.id != connection.id }) { return "Another connection has this name." }
        return nil
    }

    /// A name that is still free: "blitzkvm" first.
    func freeName() -> String {
        let taken = Set(connections.map(\.name))
        if !taken.contains(AgentConnection.defaultName) { return AgentConnection.defaultName }
        return (2...).lazy.map { "\(AgentConnection.defaultName)-\($0)" }.first { !taken.contains($0) }!
    }

    // MARK: Actions

    /// Adds a connection or applies its changes (by ID; start from the one
    /// in `connections`, whose revision shows that nothing changed since).
    /// Returns whether it is saved; if not, `error` says why. Creating a
    /// token turns agent access on where the JetKVM has it off and no tokens.
    @discardableResult
    func save(_ connection: AgentConnection) -> Bool { false }
    /// Deletes a connection: its agent loses access at once.
    func delete(_ connection: AgentConnection) {}
    /// Connects to a waiting JetKVM now and creates its tokens. Ends a
    /// session someone else has open there (ask first). A token that was
    /// revoked on the JetKVM comes back only for `connection`, or without
    /// one for the first connection that shows this.
    func finish(_ device: AgentDevice, for connection: AgentConnection? = nil) {}
    /// The JetKVM's own switch for all agents and API tokens (connected only).
    func setAccess(_ on: Bool, for device: AgentDevice) {}
    /// Revokes a token on a JetKVM (connected only). One of this Mac's
    /// connections loses the JetKVM with it.
    func revoke(_ token: AgentToken, on device: AgentDevice) {}
    func dismissNewlyCovered(_ deviceID: String) { newlyCovered[deviceID] = nil }
    /// The text to paste to an agent, which then sets the connection up.
    /// It holds no secret.
    func prompt(for connection: AgentConnection, style: AgentPromptStyle) -> String {
        AgentPrompt.text(for: connection, devices: covered(by: connection).map(\.name), style: style)
    }
}
