import Foundation

// What AI agents may do through this Mac. An agent connection is what one
// entry in an agent's MCP configuration runs (`BlitzKVM mcp --connection
// <name>`): the JetKVMs it reaches, and a role on each. The app keeps the
// list, creates one API token per connection and JetKVM (which enforces its
// role) and stores the secret in the Keychain; the bridge (AgentBridge)
// reads both.

/// What a JetKVM lets an API token do. Each includes the ones before.
public enum AgentRole: String, Codable, CaseIterable, Comparable, Sendable {
    /// Sees the screen.
    case view
    /// Works on the computer like a person at the desk.
    case control
    /// Manages the JetKVM too, with a root shell on it.
    case admin

    private var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (a: AgentRole, b: AgentRole) -> Bool { a.rank < b.rank }

    public var title: String {
        switch self {
        case .view: "View"
        case .control: "Control"
        case .admin: "Admin"
        }
    }
}

/// One entry in an agent's MCP configuration.
public struct AgentConnection: Codable, Equatable, Identifiable, Sendable {
    public enum Scope: String, Codable, Sendable {
        /// Every JetKVM in the library, those added later too.
        case all
        /// Those in `roles`.
        case selected
    }

    public var id: String
    /// Names it on the command line and to the JetKVM (AgentConnection.isValid).
    public var name: String
    public var scope: Scope
    /// The role on every JetKVM without one of its own in `roles`.
    public var role: AgentRole
    /// By JetKVM device ID. `selected`: the JetKVMs, each with its role.
    /// `all`: those whose role differs.
    public var roles: [String: AgentRole]
    /// `all`: the JetKVMs left out, by device ID.
    public var excluded: Set<String>
    /// Counts the saved changes, so that an editor that was open meanwhile
    /// doesn't undo one (a JetKVM taken away). 0: never saved.
    public var revision = 0

    public init(id: String = UUID().uuidString, name: String, scope: Scope = .all, role: AgentRole = .control,
                roles: [String: AgentRole] = [:], excluded: Set<String> = []) {
        self.excluded = excluded
        self.id = id
        self.name = name
        self.scope = scope
        self.role = role
        self.roles = roles
    }

    /// Keys that came later may be missing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        scope = try c.decode(Scope.self, forKey: .scope)
        role = try c.decode(AgentRole.self, forKey: .role)
        roles = try c.decode([String: AgentRole].self, forKey: .roles)
        excluded = try c.decodeIfPresent(Set<String>.self, forKey: .excluded) ?? []
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
    }

    /// The name of the connection that `BlitzKVM mcp` uses without a name.
    public static let defaultName = "blitzkvm"

    /// 1 to 32 lowercase letters, digits and dashes, so it needs no quotes
    /// in a shell or a configuration file.
    public static func isValid(name: String) -> Bool {
        (1...32).contains(name.utf8.count) && name.first != "-"
            && name.utf8.allSatisfy { (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }
    }

    /// The role on a JetKVM, nil: none.
    public func role(on deviceID: String) -> AgentRole? {
        guard scope == .all else { return roles[deviceID] }
        return excluded.contains(deviceID) ? nil : roles[deviceID] ?? role
    }

    /// A JetKVM's own ID replaces the ID of its library entry. When it was
    /// added twice (`wasKnown`: by its own ID already), the lower rights
    /// count.
    public mutating func adopt(_ deviceID: String, for entry: String, wasKnown: Bool = false) {
        if let role = roles.removeValue(forKey: entry) {
            roles[deviceID] = min(role, roles[deviceID] ?? (wasKnown && scope == .all ? self.role : role))
        }
        if excluded.remove(entry) != nil { excluded.insert(deviceID) }
    }

    /// Lets a connection for all JetKVMs use one again that was taken away.
    public mutating func include(_ deviceID: String) { excluded.remove(deviceID) }

    /// Takes a JetKVM away; one for all JetKVMs stays one for all others.
    public mutating func remove(_ deviceID: String) {
        roles[deviceID] = nil
        if scope == .all { excluded.insert(deviceID) }
    }

    /// It is for one JetKVM and stays so: its tools need no `device`.
    public var isSingleDevice: Bool { scope == .selected && roles.count == 1 }

    /// The highest role it has anywhere: the tools it offers.
    public var highestRole: AgentRole? {
        scope == .all ? ([role] + roles.filter { !excluded.contains($0.key) }.values).max() : roles.values.max()
    }
}

/// A token the app created on a JetKVM for a connection; its secret is in
/// the Keychain (AgentGrant.account).
public struct AgentGrant: Codable, Equatable, Sendable {
    public var connectionID: String
    public var deviceID: String
    /// The token's ID on the JetKVM.
    public var tokenID: String
    public var role: AgentRole
    /// The JetKVM no longer has the token: someone revoked it there. Only
    /// the person creates another.
    public var revokedElsewhere: Bool?

    public init(connectionID: String, deviceID: String, tokenID: String, role: AgentRole) {
        self.connectionID = connectionID
        self.deviceID = deviceID
        self.tokenID = tokenID
        self.role = role
    }

    /// The Keychain account of its secret.
    public var account: String { "\(deviceID)/\(tokenID)" }
}

/// A token to revoke once its JetKVM is reachable. Its secret is gone from
/// this Mac already, so nobody can use it.
public struct AgentRevocation: Codable, Hashable, Sendable {
    public var deviceID: String
    public var tokenID: String
    /// The connection that gets a token with a lower role instead.
    public var replacedFor: String?

    public init(deviceID: String, tokenID: String, replacedFor: String? = nil) {
        self.deviceID = deviceID
        self.tokenID = tokenID
        self.replacedFor = replacedFor
    }
}

/// The connections, their tokens and what is left to revoke: agents.json,
/// which the app writes and the bridge reads.
public struct AgentAccessList: Codable, Equatable, Sendable {
    /// Of the file: a newer one may hold what this version would lose.
    public static let version = 1
    public private(set) var version = AgentAccessList.version
    public var connections: [AgentConnection]
    public var grants: [AgentGrant]
    public var revocations: [AgentRevocation]
    /// The JetKVMs that were in the library already (their device IDs): any
    /// other is new to the connections for all JetKVMs.
    public var knownDevices: Set<String>
    /// The JetKVMs where agent access was on, or that had tokens, since this
    /// Mac has agents. Off there now means that someone turned it off.
    public var openedDevices: Set<String> = []

    /// Nothing here is worth a file.
    public var isUnused: Bool { connections.isEmpty && grants.isEmpty && revocations.isEmpty }

    public init(connections: [AgentConnection] = [], grants: [AgentGrant] = [], revocations: [AgentRevocation] = [],
                knownDevices: Set<String> = []) {
        self.knownDevices = knownDevices
        self.connections = connections
        self.grants = grants
        self.revocations = revocations
    }

    public func connection(named name: String) -> AgentConnection? {
        connections.first { $0.name == name }
    }

    public func grant(connection: String, device: String) -> AgentGrant? {
        grants.first { $0.connectionID == connection && $0.deviceID == device }
    }

    /// What the next session with a JetKVM has to change there.
    public struct Work: Equatable, Sendable {
        /// Connections that need a token (a first one, or one with another role).
        public var create: [(connection: AgentConnection, role: AgentRole)] = []
        public var revoke: [String] = []

        public var isEmpty: Bool { create.isEmpty && revoke.isEmpty }

        public static func == (a: Work, b: Work) -> Bool {
            a.revoke == b.revoke && a.create.map(\.connection) == b.create.map(\.connection) && a.create.map(\.role) == b.create.map(\.role)
        }
    }

    public func work(on deviceID: String) -> Work {
        var work = Work()
        for connection in connections {
            guard let role = connection.role(on: deviceID) else { continue }
            let grant = grant(connection: connection.id, device: deviceID)
            if grant?.role != role, grant?.revokedElsewhere != true { work.create.append((connection, role)) }
        }
        work.revoke = revocations.filter { $0.deviceID == deviceID }.map(\.tokenID)
        return work
    }

    /// Records a new token, and the one it replaces for revoking. Returns
    /// the replaced grant (its secret goes).
    @discardableResult
    public mutating func add(_ grant: AgentGrant) -> AgentGrant? {
        let old = self.grant(connection: grant.connectionID, device: grant.deviceID)
        if let old { retire(old) }
        grants.append(grant)
        return old
    }

    /// Takes away the grants that can do more than their connection says: it
    /// was deleted, lost the JetKVM or got a lower role there. One with too
    /// little stays until its successor is there. One that was revoked on the
    /// JetKVM can do nothing, and stays to say so.
    public mutating func dropExcess() {
        for grant in grants {
            let role = connections.first { $0.id == grant.connectionID }?.role(on: grant.deviceID)
            if let role, grant.role <= role || grant.revokedElsewhere == true { continue }
            retire(grant, replacedFor: role == nil ? nil : grant.connectionID)
        }
    }

    /// The JetKVM lists its tokens. One that was to be replaced by a lower
    /// role and isn't there was revoked there: no other takes its place
    /// until the person asks.
    public mutating func noteRevoked(on deviceID: String, there: Set<String>) {
        for i in grants.indices where grants[i].deviceID == deviceID && !there.contains(grants[i].tokenID) { grants[i].revokedElsewhere = true }
        for revocation in revocations where revocation.deviceID == deviceID && !there.contains(revocation.tokenID) {
            guard let id = revocation.replacedFor, grant(connection: id, device: deviceID) == nil,
                  let role = connections.first(where: { $0.id == id })?.role(on: deviceID) else { continue }
            var gone = AgentGrant(connectionID: id, deviceID: deviceID, tokenID: revocation.tokenID, role: role)
            gone.revokedElsewhere = true
            grants.append(gone)
        }
    }

    /// A JetKVM's own ID replaces the ID of its library entry, which stood
    /// in for it until the first connection.
    public mutating func adopt(_ deviceID: String, for entry: String) {
        guard deviceID != entry else { return }
        for i in connections.indices { connections[i].adopt(deviceID, for: entry, wasKnown: knownDevices.contains(deviceID)) }
    }

    public mutating func retire(_ grant: AgentGrant, replacedFor connection: String? = nil) {
        grants.removeAll { $0 == grant }
        guard !revocations.contains(where: { $0.deviceID == grant.deviceID && $0.tokenID == grant.tokenID }) else { return }
        revocations.append(AgentRevocation(deviceID: grant.deviceID, tokenID: grant.tokenID, replacedFor: connection))
    }

    /// What the bridge may do now with a grant: never more than the
    /// connection says, nor than its token can.
    public func allowedRole(_ grant: AgentGrant) -> AgentRole? {
        guard let role = connections.first(where: { $0.id == grant.connectionID })?.role(on: grant.deviceID) else { return nil }
        return min(role, grant.role)
    }

    // MARK: File

    /// Keys that came later may be missing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? Self.version
        connections = try c.decode([AgentConnection].self, forKey: .connections)
        grants = try c.decode([AgentGrant].self, forKey: .grants)
        revocations = try c.decode([AgentRevocation].self, forKey: .revocations)
        knownDevices = try c.decodeIfPresent(Set<String>.self, forKey: .knownDevices) ?? []
        openedDevices = try c.decodeIfPresent(Set<String>.self, forKey: .openedDevices) ?? []
    }

    public enum Unreadable: LocalizedError {
        case newer
        public var errorDescription: String? { "It was written by a newer version of BlitzKVM." }
    }

    public static func defaultURL() -> URL {
        AppFolder.url.appendingPathComponent("agents.json")
    }

    /// The list in `url`; an empty one when there is no file. Throws for a
    /// file it can't read, so nobody overwrites it.
    public static func load(from url: URL) throws -> AgentAccessList {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return AgentAccessList()
        }
        let list = try JSONDecoder().decode(AgentAccessList.self, from: data)
        guard list.version <= Self.version else { throw Unreadable.newer }
        return list
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Agents at work on a JetKVM, from its apiActivity and apiAccessState
/// events, as its web UI shows them.
public struct AgentPresence: Equatable, Sendable {
    /// The web UI's: an agent counts as at work this long after its last
    /// action.
    public static let idleAfter: TimeInterval = 20

    public struct Agent: Equatable, Sendable {
        /// The token's name: "blitzkvm · Mac Studio".
        public var name: String
        /// "Pressed keys", "Took a screenshot".
        public var lastAction: String
        public var at: Date

        public init(name: String, lastAction: String, at: Date) {
            self.name = name
            self.lastAction = lastAction
            self.at = at
        }
    }

    /// Who acted lately, the latest first.
    public private(set) var agents: [Agent] = []
    /// A person took control: agents' input is refused until they resume.
    public var personHasControl = false

    public init(agents: [Agent] = [], personHasControl: Bool = false) {
        self.agents = agents
        self.personHasControl = personHasControl
    }

    public var isIdle: Bool { agents.isEmpty && !personHasControl }

    public mutating func acted(_ name: String, action: String, at now: Date) {
        agents.removeAll { $0.name == name }
        agents.insert(Agent(name: name, lastAction: action, at: now), at: 0)
    }

    /// Forgets agents that did nothing for `idleAfter`. Returns whether any.
    @discardableResult
    public mutating func expire(at now: Date) -> Bool {
        let before = agents.count
        agents.removeAll { now.timeIntervalSince($0.at) >= Self.idleAfter }
        return agents.count != before
    }
}
