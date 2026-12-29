import Combine
import Foundation
import JetKVMCore

/// Calls on a JetKVM over its session: EngineProcess, or a stand-in in tests.
@MainActor
protocol AgentCalls: AnyObject {
    func call(_ method: String, params: JSONValue?) async throws
    func call<T: Decodable>(_ method: String, params: JSONValue?, as type: T.Type) async throws -> T
}

extension EngineProcess: AgentCalls {}

/// Where the tokens' secrets are: the Keychain, or a stand-in in tests.
struct AgentSecrets {
    var store: (_ secret: String, _ account: String) -> Bool
    var delete: (_ account: String) -> Bool
    var accounts: () -> [String]

    static let keychain = AgentSecrets(store: { Keychain.setAgentSecret($0, account: $1) }, delete: { Keychain.deleteAgentSecret(account: $0) },
                                       accounts: { Keychain.agentAccounts() })
}

/// Agent access for real: keeps agents.json (which the bridge reads) and the
/// tokens' secrets in the Keychain, and creates and revokes the tokens on
/// each JetKVM. Only a session like the web interface's may do that, so it
/// happens over a window that is connected, or over a short session of its
/// own (finish).
///
/// `list` is always what the file has: every change goes through `change`,
/// which saves it or leaves everything as it was.
@MainActor
final class AgentsService: AgentsModel {
    static let shared = AgentsService()

    private let url: URL
    private let secrets: AgentSecrets
    private let computer: String
    private(set) var list = AgentAccessList()
    /// agents.json is there but can't be read: nothing may overwrite it.
    private var unreadable = false
    private var loaded = false
    private var library: [Device] = []
    /// Connected windows by device ID.
    private var engines: [String: any AgentCalls] = [:]
    /// Those whose tokens were looked at since they connected.
    private var visited = Set<String>()
    private var syncing = Set<String>()
    private var again = Set<String>()
    private var failures: [String: String] = [:]
    /// What the list should hold and may not, while it can't be saved: the
    /// JetKVMs where access was on or had tokens, and tokens this app revoked.
    private var opened = Set<String>()
    private var revokedHere = Set<String>()
    private var sessions: [String: AgentSetupSession] = [:]
    /// A session without a window learned a JetKVM's ID: the library entry's
    /// ID and the JetKVM's.
    var onIdentityLearned: ((_ entry: String, _ deviceID: String) -> Void)?

    init(url: URL = AgentAccessList.defaultURL(), secrets: AgentSecrets = .keychain, computer: String? = nil) {
        self.url = url
        self.secrets = secrets
        self.computer = computer ?? ApprovalService.computerName
    }

    // MARK: The list

    /// Applies a change, and with it takes back every token that may do more
    /// than its connection now says. Saves both or changes nothing; then the
    /// secrets of those tokens go. Returns whether it is saved.
    @discardableResult
    private func change(_ edit: (inout AgentAccessList) -> Void) -> Bool {
        guard !unreadable else { return false }
        var next = list
        edit(&next)
        next.dropExcess()
        guard next != list else { return true }
        do {
            try next.save(to: url)
        } catch {
            self.error = "BlitzKVM couldn't save its agent settings, so nothing was changed: \(error.localizedDescription)"
            AppLog.log("agents: can't save: \(error)")
            return false
        }
        let kept = Set(next.grants.map(\.account))
        let gone = list.grants.map(\.account).filter { !kept.contains($0) }
        list = next
        gone.forEach(forgetSecret)
        return true
    }

    private func forgetSecret(_ account: String) {
        guard !secrets.delete(account) else { return }
        // No grant names it, so the bridge doesn't use it; the next launch
        // tries again.
        error = "BlitzKVM couldn't delete an old token from the Keychain. It tries again when it starts."
        AppLog.log("agents: a token's secret stayed in the Keychain")
    }

    /// The device library changed, or was read at launch. `complete`: it
    /// lists all there are, so a JetKVM that isn't in it was deleted.
    func update(library: [Device], complete: Bool = true) {
        self.library = library
        load()
        adoptIDs()
        let known = Set(library.compactMap(\.deviceID))
        if complete, !list.grants.allSatisfy({ known.contains($0.deviceID) }) || !list.knownDevices.isSubset(of: known) {
            note { list in
                list.grants.filter { !known.contains($0.deviceID) }.forEach { list.retire($0) }
                list.knownDevices.formIntersection(known)
            }
        }
        newlyCovered = newlyCovered.filter { known.contains($0.key) }
        noteNewDevices(known)
        publish()
        // Those new here (also again), and those deleted here with a token to
        // revoke.
        visited.formIntersection(known)
        engines.keys.filter { !visited.contains($0) || !known.contains($0) }.forEach(sync)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        do {
            list = try AgentAccessList.load(from: url)
        } catch {
            unreadable = true
            self.error = "BlitzKVM can't read its agent settings (\(url.lastPathComponent)), so it leaves them alone: \(error.localizedDescription)"
            AppLog.log("agents: can't read \(url.path): \(error)")
            return
        }
        // Left by a crash between the Keychain and the file.
        let used = Set(list.grants.map(\.account))
        secrets.accounts().filter { !used.contains($0) }.forEach(forgetSecret)
    }

    /// What was set for a JetKVM before its own ID was known follows the ID.
    /// Returns whether that is so now.
    @discardableResult
    private func adoptIDs() -> Bool {
        change { list in
            for device in self.library { if let id = device.deviceID { list.adopt(id, for: device.id) } }
        }
    }

    /// Like `change`, for what the person didn't do: without agents, that is
    /// no reason to write a file.
    private func note(_ edit: (inout AgentAccessList) -> Void) {
        guard !unreadable else { return }
        if list.isUnused { edit(&list) } else { change(edit) }
    }

    /// A JetKVM that connections to all JetKVMs take in for the first time
    /// is said once.
    private func noteNewDevices(_ known: Set<String>) {
        let new = known.subtracting(list.knownDevices)
        guard !unreadable, !new.isEmpty else { return }
        for id in new {
            let names = list.connections.filter { $0.scope == .all && $0.role(on: id) != nil }.map(\.name)
            if !names.isEmpty { newlyCovered[id] = names }
        }
        note { $0.knownDevices.formUnion(new) }
    }

    private func isInLibrary(_ deviceID: String) -> Bool { library.contains { $0.deviceID == deviceID } }

    private func name(_ deviceID: String) -> String { library.first { $0.deviceID == deviceID }?.name ?? "JetKVM" }

    // MARK: What the screens show

    private func publish() {
        connections = list.connections
        var seen = Set<String>()
        devices = library.filter { seen.insert($0.deviceID ?? $0.id).inserted }.map { device in
            let id = device.deviceID ?? device.id
            return AgentDevice(id: id, name: device.name, entryIDs: Set(library.filter { ($0.deviceID ?? $0.id) == id }.map(\.id)), isKnown: device.deviceID != nil, isConnected: engines[id] != nil)
        }
        var states: [String: [String: AgentAccessState]] = [:]
        for connection in list.connections {
            states[connection.id] = [:]
            for device in devices {
                guard let role = connection.role(on: device.id) else { continue }
                states[connection.id]![device.id] = state(connection, role: role, on: device.id)
            }
        }
        self.states = states
    }

    private func state(_ connection: AgentConnection, role: AgentRole, on device: String) -> AgentAccessState {
        let grant = list.grant(connection: connection.id, device: device)
        if grant?.role == role, grant?.revokedElsewhere != true { return .ready }
        if syncing.contains(device) || sessions[device] != nil { return .working }
        if grant?.revokedElsewhere == true { return .failed("The token of “\(connection.name)” was revoked on the JetKVM.") }
        if let failure = failures[device] { return .failed(failure) }
        return .waiting
    }

    // MARK: Actions

    @discardableResult
    override func save(_ connection: AgentConnection) -> Bool {
        guard !unreadable else { return false }
        error = nil
        let current = list.connections.first { $0.id == connection.id }
        guard current?.revision ?? 0 == connection.revision else {
            error = current == nil ? "“\(connection.name)” was deleted meanwhile, so your changes weren't saved."
                : "“\(current!.name)” changed while you edited it, so your changes weren't saved. Open it again to make them."
            return false
        }
        var saved = connection
        saved.revision += 1
        let done = change { list in
            if let i = list.connections.firstIndex(where: { $0.id == saved.id }) { list.connections[i] = saved } else { list.connections.append(saved) }
            // An editor may still know a JetKVM by its library entry.
            for device in self.library { if let id = device.deviceID { list.adopt(id, for: device.id) } }
        }
        follow()
        return done
    }

    override func delete(_ connection: AgentConnection) {
        guard !unreadable else { return }
        error = nil
        change { $0.connections.removeAll { $0.id == connection.id } }
        follow()
    }

    /// Shows a change, and tells the connected JetKVMs.
    private func follow() {
        publish()
        engines.keys.forEach(sync)
    }

    override func finish(_ device: AgentDevice, for connection: AgentConnection? = nil) {
        failures[device.id] = nil
        // A token that someone revoked on the JetKVM comes back only for the
        // connection asked for; without one, for the first that shows it,
        // and only when nothing else is waiting.
        let revoked = list.connections.compactMap { list.grant(connection: $0.id, device: device.id) }.filter { $0.revokedElsewhere == true }
        let wanted = connection.map { c in revoked.first { $0.connectionID == c.id } }
            ?? (list.work(on: device.id).create.isEmpty ? revoked.first : nil)
        if let wanted { change { $0.retire(wanted) } }
        if engines[device.id] != nil {
            publish()
            return sync(device.id)
        }
        guard sessions[device.id] == nil, let entry = library.first(where: { ($0.deviceID ?? $0.id) == device.id }) else { return publish() }
        let session = AgentSetupSession(device: entry)
        sessions[device.id] = session
        publish()
        Task {
            do {
                let id = try await session.connect()
                if entry.deviceID == nil, let i = library.firstIndex(where: { $0.id == entry.id }) {
                    library[i].deviceID = id
                    adoptIDs()
                    onIdentityLearned?(entry.id, id)
                }
                try await reconcile(id, engine: session.engine)
            } catch {
                failures[device.id] = error.localizedDescription
                AppLog.log("agents: \(entry.name): \(error.localizedDescription)")
            }
            session.close()
            sessions[device.id] = nil
            for id in [device.id, library.first { $0.id == entry.id }?.deviceID].compactMap({ $0 }) where engines[id] == nil { access[id] = nil }
            publish()
        }
    }

    override func setAccess(_ on: Bool, for device: AgentDevice) {
        perform(on: device) { engine in
            try await engine.call("setApiAccessEnabled", params: .object(["enabled": .bool(on)]))
        }
    }

    override func revoke(_ token: AgentToken, on device: AgentDevice) {
        if let id = token.connectionID {
            error = nil
            change { list in
                guard let i = list.connections.firstIndex(where: { $0.id == id }) else { return }
                list.connections[i].remove(device.id)
                list.connections[i].revision += 1
            }
            return follow()
        }
        perform(on: device) { engine in
            try await engine.call("revokeApiToken", params: .object(["id": .string(token.id)]))
        }
    }

    private func perform(on device: AgentDevice, _ action: @escaping (any AgentCalls) async throws -> Void) {
        guard let engine = engines[device.id] else { return error = "\(device.name) isn't connected." }
        error = nil
        Task {
            do {
                try await action(engine)
                try await readAccess(device.id, engine: engine)
                failures[device.id] = nil
                sync(device.id)
            } catch {
                self.error = "\(device.name): \(error.localizedDescription)"
            }
        }
    }

    // MARK: Sessions

    /// A window connected (or its session came back) and knows its JetKVM.
    func connected(_ deviceID: String, engine: any AgentCalls) {
        engines[deviceID] = engine
        failures[deviceID] = nil
        visited.remove(deviceID)
        publish()
        sync(deviceID)
    }

    /// The window's session ended.
    func disconnected(_ deviceID: String, engine: any AgentCalls) {
        guard engines[deviceID] === engine else { return }
        engines[deviceID] = nil
        access[deviceID] = nil
        publish()
    }

    /// The JetKVM says that agent access changed (its web interface).
    func accessChanged(_ deviceID: String) {
        guard let engine = engines[deviceID], !syncing.contains(deviceID) else { return }
        Task { try? await readAccess(deviceID, engine: engine) }
    }

    /// Brings a connected JetKVM in line with the list, one run at a time.
    /// One that isn't in the library (yet) waits for `update`.
    private func sync(_ deviceID: String) {
        guard let engine = engines[deviceID], isInLibrary(deviceID) || !list.work(on: deviceID).revoke.isEmpty else { return }
        if isInLibrary(deviceID) { visited.insert(deviceID) }
        guard syncing.insert(deviceID).inserted else {
            again.insert(deviceID)
            return
        }
        publish()
        Task {
            do {
                try await reconcile(deviceID, engine: engine)
                failures[deviceID] = nil
            } catch {
                // A session that ended is no failure: the next one goes on.
                if engines[deviceID] === engine { failures[deviceID] = error.localizedDescription }
                AppLog.log("agents: \(deviceID): \(error.localizedDescription)")
            }
            syncing.remove(deviceID)
            publish()
            if again.remove(deviceID) != nil { sync(deviceID) }
        }
    }

    private struct DeviceState: Decodable {
        struct Token: Decodable {
            var id: String
            var name: String
            var role: String
            var lastUsedAt: String?
            var expiresAt: String?
        }
        var enabled: Bool
        var personControl: Bool?
        var tokens: [Token]
    }

    /// `isNoted`: what the JetKVM says about this Mac's tokens is saved.
    @discardableResult
    private func readAccess(_ deviceID: String, engine: any AgentCalls) async throws -> (state: DeviceState, isNoted: Bool) {
        // A token made while the answer is on its way isn't in it.
        let before = Set(list.grants.filter { $0.deviceID == deviceID }.map(\.tokenID))
        let state: DeviceState
        do {
            state = try await engine.call("getApiAccess", params: nil, as: DeviceState.self)
        } catch let error as EngineError where error.message.contains("Method not found") {
            throw EngineError(message: "This JetKVM's firmware is too old for agents. It needs version 0.5.12 or later.")
        }
        // Tokens of this Mac that the JetKVM no longer has were revoked
        // there: nobody but the person brings them back.
        if state.enabled || !state.tokens.isEmpty { opened.insert(deviceID) }
        if opened.contains(deviceID), !list.openedDevices.contains(deviceID) { note { $0.openedDevices.insert(deviceID) } }
        let there = Set(state.tokens.map(\.id))
        let made = Set(list.grants.filter { $0.deviceID == deviceID }.map(\.tokenID)).subtracting(before)
        let isNoted = change { $0.noteRevoked(on: deviceID, there: there.union(made).union(self.revokedHere)) }
        let own = Dictionary(list.grants.filter { $0.deviceID == deviceID }.map { ($0.tokenID, $0.connectionID) }, uniquingKeysWith: { a, _ in a })
        // With those still to revoke: they work until the JetKVM has done it.
        access[deviceID] = AgentDeviceAccess(isOn: state.enabled, personHasControl: state.personControl ?? false, tokens: state.tokens.map {
            AgentToken(id: $0.id, name: $0.name, role: AgentRole(rawValue: $0.role) ?? .admin, lastUsed: Self.date($0.lastUsedAt),
                       expires: Self.date($0.expiresAt), connectionID: own[$0.id])
        })
        return (state, isNoted)
    }

    private static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// Makes the JetKVM match the list: revokes and creates its tokens.
    private func reconcile(_ deviceID: String, engine: any AgentCalls) async throws {
        // With an old ID in the list, a role or an exception would be missed.
        let isAdopted = adoptIDs()
        let wasIdle = list.work(on: deviceID).isEmpty
        let state: DeviceState, isNoted: Bool
        do {
            (state, isNoted) = try await readAccess(deviceID, engine: engine)
        } catch where wasIdle {
            return // no agents here, and nothing to say about old firmware
        }
        guard !list.work(on: deviceID).isEmpty else { return }
        // What must go goes first, whatever becomes of the rest.
        let absent = Set(list.work(on: deviceID).revoke).subtracting(state.tokens.map(\.id))
        await revokeLeft(deviceID, absent: absent, isNoted: isNoted, engine: engine)
        var failure: Error?
        do {
            try await createMissing(deviceID, isOn: state.enabled, hasTokens: !state.tokens.isEmpty, isSaved: isAdopted && isNoted, engine: engine)
        } catch {
            failure = error
        }
        // Those that new ones replaced, or that went meanwhile.
        await revokeLeft(deviceID, absent: absent, isNoted: isNoted, engine: engine)
        try await readAccess(deviceID, engine: engine)
        if let failure { throw failure }
    }

    private func createMissing(_ deviceID: String, isOn: Bool, hasTokens: Bool, isSaved: Bool, engine: any AgentCalls) async throws {
        guard !list.work(on: deviceID).create.isEmpty else { return }
        // What the list doesn't know, a new token could ignore.
        guard isSaved else { throw EngineError(message: "BlitzKVM couldn't save its agent settings.") }
        var isOn = isOn
        // One at a time, looking at the list anew: the person may change it
        // meanwhile, and an ID may arrive.
        while isInLibrary(deviceID), let next = try nextToCreate(on: deviceID) {
            if !isOn {
                // Off without tokens is how a JetKVM comes. Otherwise someone
                // turned it off, and turning it on is for a person too.
                guard !hasTokens, !opened.contains(deviceID), !list.openedDevices.contains(deviceID) else {
                    throw EngineError(message: "Agent access is off on this JetKVM. Turn it on in its device settings; its other tokens then work again too.")
                }
                try await engine.call("setApiAccessEnabled", params: .object(["enabled": .bool(true)]))
                change { $0.openedDevices.insert(deviceID) }
                isOn = true
                continue // the list may be another by now
            }
            try await create(next.connection, role: next.role, on: deviceID, engine: engine)
        }
    }

    private func nextToCreate(on deviceID: String) throws -> (connection: AgentConnection, role: AgentRole)? {
        guard adoptIDs() else { throw EngineError(message: "BlitzKVM couldn't save its agent settings.") }
        return list.work(on: deviceID).create.first
    }

    private func revoke(_ tokenID: String, engine: any AgentCalls) async throws {
        do {
            try await engine.call("revokeApiToken", params: .object(["id": .string(tokenID)]))
        } catch let error as EngineError where error.message.contains("unknown token") {}
        revokedHere.insert(tokenID)
    }

    /// `absent`: those the JetKVM doesn't have any more. They stay on the
    /// list until what that means is saved (noteRevoked).
    private func revokeLeft(_ deviceID: String, absent: Set<String>, isNoted: Bool, engine: any AgentCalls) async {
        for tokenID in list.work(on: deviceID).revoke {
            if absent.contains(tokenID) {
                guard isNoted else { continue }
            } else {
                do {
                    try await revoke(tokenID, engine: engine)
                } catch {
                    self.error = "\(name(deviceID)): a token that lost its access couldn't be revoked yet (\(error.localizedDescription)). This Mac no longer has it, and BlitzKVM tries again with the next connection."
                    AppLog.log("agents: \(deviceID): can't revoke \(tokenID): \(error.localizedDescription)")
                    continue
                }
            }
            change { $0.revocations.removeAll { $0.deviceID == deviceID && $0.tokenID == tokenID } }
        }
    }

    private struct CreatedToken: Decodable {
        var id: String
        var token: String
    }

    private func create(_ connection: AgentConnection, role: AgentRole, on deviceID: String, engine: any AgentCalls) async throws {
        let created = try await engine.call("createApiToken", params: .object([
            "name": .string(tokenName(connection)), "role": .string(role.rawValue), "client": .string("other"),
        ]), as: CreatedToken.self)
        let grant = AgentGrant(connectionID: connection.id, deviceID: deviceID, tokenID: created.id, role: role)
        // Nothing keeps it: revoked at once, or else with the next session.
        func takeBack() async {
            _ = secrets.delete(grant.account)
            do { try await revoke(created.id, engine: engine) } catch { change { $0.revocations.append(AgentRevocation(deviceID: deviceID, tokenID: created.id)) } }
        }
        // The person may have changed their mind while the JetKVM made it.
        guard adoptIDs(), isInLibrary(deviceID), list.connections.first(where: { $0.id == connection.id })?.role(on: deviceID) == role else {
            return await takeBack()
        }
        guard secrets.store(created.token, grant.account) else {
            await takeBack()
            throw EngineError(message: "The Keychain didn't store the token.")
        }
        guard change({ $0.add(grant) }) else {
            await takeBack()
            throw EngineError(message: "BlitzKVM couldn't save its agent settings.")
        }
        AppLog.log("agents: \(connection.name) has a \(role.rawValue) token on \(deviceID)")
    }

    /// What the JetKVM shows while the agent works: which connection, on
    /// which Mac. The firmware takes 64 bytes.
    private func tokenName(_ connection: AgentConnection) -> String {
        var name = "\(connection.name) · \(computer)"
        while name.utf8.count > 64 { name.removeLast() }
        return name
    }
}

/// A session without a window, to create or revoke tokens on a JetKVM that
/// isn't connected. Like any session, it ends the one someone else has open.
@MainActor
private final class AgentSetupSession: NSObject, EngineProcessDelegate {
    private let device: Device
    private(set) var engine: EngineProcess!
    private var waiting: CheckedContinuation<String, Error>?

    init(device: Device) {
        self.device = device
        super.init()
    }

    /// Connects and returns the device ID the engine confirmed.
    func connect() async throws -> String {
        guard let helper = EngineProcess.locateHelper() else { throw EngineError(message: "The engine is missing from this build.") }
        let address: String
        switch await AddressProbe.choose(addresses: device.addresses, expectedDeviceID: device.deviceID,
                                         fetch: AddressProbe.httpFetch(certSHA256: device.certificateSHA256)) {
        case .success(let found): address = found.address
        case .failure(.unreachable): throw EngineError(message: "The JetKVM doesn't answer. Is it switched on?")
        case .failure(.identityMismatch): throw EngineError(message: "Another JetKVM answers at this address. Nothing was changed.")
        }
        engine = EngineProcess(executableURL: helper)
        engine.delegate = self
        try engine.start()
        let password = device.deviceID == nil ? nil : Keychain.password(account: device.credentialAccount)
        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(25))
            self?.end(.failure(EngineError(message: "The JetKVM didn't connect in time.")))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            // Changes nothing else on the JetKVM, as a view-only window.
            engine.connect(baseURL: address, password: password, deviceID: device.deviceID, certSHA256: device.certificateSHA256,
                           autoQuality: false, qualityLevel: nil, clientRefresh: false, audio: false, enableDeviceAudio: false)
            engine.setVideoPaused(true)
        }
    }

    func close() {
        engine?.stop()
        end(.failure(CancellationError()))
    }

    private func end(_ result: Result<String, Error>) {
        waiting?.resume(with: result)
        waiting = nil
    }

    nonisolated func engine(_ engine: EngineProcess, didUpdate snapshot: SessionSnapshot) {
        MainActor.assumeIsolated {
            switch snapshot.Phase {
            case "connected":
                // The ID follows a moment later.
                if let id = snapshot.DeviceID, !id.isEmpty { end(.success(id)) }
            case "auth_failed":
                end(.failure(EngineError(message: "BlitzKVM doesn't have this JetKVM's password. Connect to it once.")))
            case "fatal_error", "other_session":
                end(.failure(EngineError(message: snapshot.Status)))
            default: break
            }
        }
    }
}
