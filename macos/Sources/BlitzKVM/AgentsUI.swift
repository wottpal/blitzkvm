import AppKit
import JetKVMCore
import SwiftUI

/// Where the overlay over the picture takes clicks.
struct OverlayControls: PreferenceKey {
    static let space = "agentOverlay"
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    /// Marks a button in `presence` or `newlyCovered`. Anything else there
    /// lets clicks through to the remote computer.
    func overlayControl() -> some View {
        background(GeometryReader { Color.clear.preference(key: OverlayControls.self, value: [$0.frame(in: .named(OverlayControls.space))]) })
    }
}

/// What a presence view over the picture can do.
struct AgentPresenceActions {
    /// Refuses agents' input until `resume`.
    var takeControl: () -> Void
    var resume: () -> Void
}

/// The agent screens. The first connection starts in the tab itself. After
/// that, keep every grant next to the connection that can take it away.
@MainActor
enum AgentsUI {
    /// Settings › Agents.
    static func settings(_ model: AgentsModel) -> AnyView {
        AnyView(ConnectionsPane(model: model))
    }

    /// In Device Settings › JetKVM, for the JetKVM of the window. `showAgents`
    /// opens Settings › Agents.
    static func deviceSections(_ model: AgentsModel, device: AgentDevice, showAgents: @escaping () -> Void) -> AnyView {
        AnyView(DeviceGrants(model: model, device: device, showAgents: showAgents))
    }

    /// Over the top of the picture while `presence` isn't idle. Only what is
    /// marked with overlayControl() takes clicks.
    static func presence(_ presence: AgentPresence, actions: AgentPresenceActions) -> AnyView {
        AnyView(ActivityStrip(presence: presence, actions: actions))
    }

    /// In the same place, once, when connections to all JetKVMs took in this
    /// newly added one.
    static func newlyCovered(_ device: AgentDevice, connections: [String], showAgents: @escaping () -> Void,
                             dismiss: @escaping () -> Void) -> AnyView {
        AnyView(PictureStrip(symbol: "link", color: .cyan) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(device.name) joined \(connections.formatted(.list(type: .and).locale(.englishInUserRegion))).")
                    .fontWeight(.medium)
                Text(connections.count == 1 ? "This connection includes new JetKVMs." : "These connections include new JetKVMs.")
                    .foregroundStyle(.secondary)
            }
        } controls: {
            Button("Review") { dismiss(); showAgents() }
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.plain).help("Dismiss")
        })
    }

    /// Sheets and other states that need a click, for the demo window and the
    /// snapshots.
    static func screens(_ model: AgentsModel) -> [(name: String, view: AnyView)] {
        var views: [(String, AnyView)] = []
        func editor(_ name: String, _ connection: AgentConnection, new: Bool) {
            views.append((name, AnyView(ConnectionEditor(model: model, original: connection, mode: new ? .new : .edit,
                                                          style: .generic) { saved, style in
                if let style { _ = copySetupPrompt(model, saved, style) }
            })))
        }
        func sample(_ name: String, _ decision: AccessDecision) {
            views.append((name, AnyView(DecisionSheet(decision: decision) { decision.apply(to: model) })))
        }
        let fresh = AgentConnection(name: model.freeName())
        editor("create", fresh, new: true)
        if let first = model.connections.first {
            editor("edit", first, new: false)
            if model.covered(by: first).count > 4 {
                views.append(("devices", AnyView(GrantDetails(model: model, connection: first))))
            }
            sample("delete", .delete(first))
            views.append(("copied", AnyView(ConnectionsPane(model: model, copied: first.name, style: .mcporter))))
        }
        if let selected = model.connections.first(where: { $0.scope == .selected }) {
            editor("selected", selected, new: false)
        }
        var admin = fresh
        admin.role = .admin
        editor("admin-role", admin, new: true)
        sample("admin", .admin(admin))
        if let device = model.devices.first, let access = model.access[device.id] {
            if let token = access.tokens.first { sample("revoke", .revoke(token, device)) }
            if !access.isOn { sample("enable", .enable(device)) }
        }
        if let device = model.devices.first(where: { device in
            model.connections.contains { model.state($0, on: device) == .waiting }
        }) { sample("finish", .finish(device, nil)) }
        return views
    }
}

// MARK: Connections

private struct ConnectionsPane: View {
    @ObservedObject var model: AgentsModel
    @State var copied: String?
    @State var style: AgentPromptStyle = .generic
    @State private var editing: AgentConnection?
    @State private var reviewing: AgentConnection?
    @State private var decision: AccessDecision?
    @State private var copyFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = model.error {
                IssueLine(message: error) { model.error = nil }
            }
            if model.connections.isEmpty {
                ConnectionEditor(model: model, original: AgentConnection(name: model.freeName()),
                                 mode: .first, style: style, saved: saved)
            } else {
                HStack {
                    Text("MCP connections").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("New Connection…", systemImage: "plus") {
                        editing = AgentConnection(name: model.freeName())
                    }
                }
                LimitedHeight(limit: model.error == nil ? 440 : 410) {
                    VStack(spacing: 12) {
                        ForEach(model.connections) { connection in
                            connectionGroup(connection)
                        }
                    }
                    .padding(1)
                }
                prompt
            }
        }
        .padding(20)
        .frame(width: 540)
        .sheet(item: $editing) { connection in
            ConnectionEditor(model: model, original: connection,
                             mode: model.connections.contains { $0.id == connection.id } ? .edit : .new,
                             style: style, saved: saved)
        }
        .sheet(item: $reviewing) { connection in
            GrantDetails(model: model, connection: connection)
        }
        .sheet(item: $decision) { action in
            DecisionSheet(decision: action) { action.apply(to: model) }
        }
        .onChange(of: model.connections) {
            if !model.connections.contains(where: { $0.name == copied }) { copied = nil }
        }
    }

    private func connectionGroup(_ connection: AgentConnection) -> some View {
        let devices = model.covered(by: connection), leftOut = model.leftOut(of: connection)
        return AccessBox {
            HStack(spacing: 9) {
                AccessIcon(symbol: "link", color: .indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.name).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(connection.scope == .all ? Self.allButThese(leftOut) :
                            devices.isEmpty ? "No JetKVMs selected" : devices.count == 1 ? "One JetKVM" : "\(devices.count) selected JetKVMs")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("Edit…") { editing = connection }
                    .accessibilityLabel("Edit \(connection.name)")
                Button("Delete Connection", systemImage: "trash") { decision = .delete(connection) }
                    .labelStyle(.iconOnly).help("Delete \(connection.name)…")
                    .accessibilityLabel("Delete \(connection.name)")
                Button("Copy Prompt") { copy(connection) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Copy setup prompt for \(connection.name)")
            }
            .padding(.vertical, 11)
            if devices.isEmpty && connection.scope == .all {
                Divider()
                Text("New JetKVMs will use \(connection.role.title). Add one in the Devices window.")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 9)
            }
            if devices.count > 4 {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            ForEach(AgentRole.allCases, id: \.self) { role in
                                let count = devices.filter { connection.role(on: $0.id) == role }.count
                                if count > 0 {
                                    HStack(spacing: 4) {
                                        Text("\(count)")
                                        RoleLabel(role: role)
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                        }
                        Text(summary(devices, for: connection)).foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    Spacer()
                    Button("Review \(devices.count) JetKVMs…") { reviewing = connection }
                }
                .padding(.vertical, 10)
            } else {
                GrantRows(model: model, connection: connection) { decision = $0 }
            }
        }
    }

    private static func allButThese(_ leftOut: [AgentDevice]) -> String {
        switch leftOut.count {
        case 0: "All JetKVMs, including new ones"
        case 1: "All JetKVMs except \(leftOut[0].name), including new ones"
        default: "All JetKVMs except \(leftOut.count), including new ones"
        }
    }

    private func summary(_ devices: [AgentDevice], for connection: AgentConnection) -> String {
        let statuses = devices.map { device -> String in
            if model.access[device.id]?.isOn == false { return "off" }
            switch model.state(connection, on: device) {
            case .failed: return "failed"
            case .waiting: return "waiting"
            case .working: return "setting up"
            case .ready: return "ready"
            case nil: return "checking"
            }
        }
        + model.leftOut(of: connection).map { _ in "without access" }
        let counts = Dictionary(grouping: statuses, by: { $0 })
        return ["failed", "off", "waiting", "setting up", "checking", "ready", "without access"].compactMap { status in
            counts[status].map { "\($0.count) \(status)" }
        }.joined(separator: " · ")
    }

    private var prompt: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Setup prompt", systemImage: "doc.on.clipboard").fontWeight(.medium)
                Spacer()
                StylePicker(style: Binding(get: { style }, set: {
                    style = $0
                    copied = nil
                    copyFailed = false
                }))
            }
            if copyFailed {
                Text("Couldn’t copy the prompt. Try again.").foregroundStyle(.red)
            } else if let copied {
                Label("Copied the prompt for \(copied). Paste it into your agent.",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.primary, .green)
            } else {
                SettingsFooter("Paste the prompt into Claude Code, Codex or another agent to set up the connection. The prompt contains no secrets.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func saved(_ connection: AgentConnection, _ chosenStyle: AgentPromptStyle?) {
        editing = nil
        if let chosenStyle {
            style = chosenStyle
            copy(connection)
        }
    }

    private func copy(_ connection: AgentConnection) {
        copyFailed = !copySetupPrompt(model, connection, style)
        copied = copyFailed ? nil : connection.name
    }
}

@MainActor
private func copySetupPrompt(_ model: AgentsModel, _ connection: AgentConnection, _ style: AgentPromptStyle) -> Bool {
    let prompt = model.prompt(for: connection, style: style)
    NSPasteboard.general.clearContents()
    let copied = NSPasteboard.general.setString(prompt, forType: .string)
    NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                         userInfo: [.announcement: copied ? "Prompt copied for \(connection.name)" : "Copy failed",
                                    .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    return copied
}

private struct GrantDetails: View {
    @ObservedObject var model: AgentsModel
    /// As it was when this opened.
    let connection: AgentConnection
    private var current: AgentConnection { model.connections.first { $0.id == connection.id } ?? connection }
    @State private var decision: AccessDecision?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(current.name).font(.title2.weight(.semibold))
            LimitedHeight(limit: 470) {
                AccessBox {
                    GrantRows(model: model, connection: current) { decision = $0 }
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
        .sheet(item: $decision) { action in
            DecisionSheet(decision: action) { action.apply(to: model) }
        }
    }
}

private struct GrantRows: View {
    @ObservedObject var model: AgentsModel
    let connection: AgentConnection
    let confirm: (AccessDecision) -> Void

    var body: some View {
        let devices = model.covered(by: connection)
        let waiting = devices.contains { model.state(connection, on: $0) == .waiting }
        ForEach(devices) { device in
            Divider()
            GrantLine(model: model, connection: connection, device: device, showWaiting: waiting, confirm: confirm)
        }
        ForEach(model.leftOut(of: connection)) { device in
            Divider()
            HStack(spacing: 8) {
                Text(device.name).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Text("No access")
                Button("Include Again") { include(device) }
                    .accessibilityLabel("Include \(device.name) again")
            }
            .foregroundStyle(.secondary)
            .font(.callout)
            .controlSize(.small)
            .padding(.vertical, 8)
        }
        if waiting {
            Divider()
            SettingsFooter("BlitzKVM creates a token on each waiting JetKVM the next time you connect. Choose Finish Now to connect sooner.")
                .padding(.vertical, 9)
        }
    }
}

private extension GrantRows {
    func include(_ device: AgentDevice) {
        var changed = connection
        changed.include(device.id)
        // Admin again is as deliberate as the first time.
        if changed.role(on: device.id) == .admin { confirm(.admin(changed)) } else { model.save(changed) }
    }
}

private struct GrantLine: View {
    @ObservedObject var model: AgentsModel
    let connection: AgentConnection
    let device: AgentDevice
    let showWaiting: Bool
    let confirm: (AccessDecision) -> Void

    private var state: AgentAccessState? { model.state(connection, on: device) }
    private var off: Bool { model.access[device.id]?.isOn == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(device.name).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let role = connection.role(on: device.id) {
                    RoleLabel(role: role).frame(width: 83, alignment: .leading)
                }
                HStack(spacing: 8) { status }.frame(width: showWaiting ? 156 : 104, alignment: .trailing)
            }
            if case .failed(let reason) = state {
                Text(reason).foregroundStyle(.red).textSelection(.enabled)
            }
            if off {
                HStack {
                    Text("Agent access is off on this JetKVM.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Turn On…") { confirm(.enable(device)) }
                }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.vertical, 8)
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .ready:
            if off {
                Label("Off", systemImage: "pause.circle").foregroundStyle(.secondary)
            } else {
                Label("Ready", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary, .green)
            }
        case .working:
            Label("Setting up…", systemImage: "hourglass").foregroundStyle(.secondary)
        case .waiting, .failed:
            if state == .waiting { Text("Waiting").foregroundStyle(.secondary) }
            Button(state == .waiting ? "Finish Now…" : "Try Again…") { confirm(.finish(device, connection)) }
                .accessibilityLabel("\(state == .waiting ? "Finish setup for" : "Retry setup for") \(device.name)")
        case nil:
            Text("Checking…").foregroundStyle(.secondary)
        }
    }
}

private struct RoleLabel: View {
    let role: AgentRole
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: role == .admin ? "key.fill" : role == .view ? "eye" : "keyboard")
                .frame(width: 17).accessibilityHidden(true)
            Text(role.title)
        }
        .foregroundStyle(role == .admin ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
    }
}

// MARK: Creating and editing

/// A connection while it is edited. Switching between all and selected
/// JetKVMs keeps what was chosen for each.
struct ConnectionDraft: Equatable {
    enum RoleChoice: Hashable { case standard, role(AgentRole), none }

    var connection: AgentConnection
    private(set) var selected: Set<String>
    /// The JetKVMs it was shown with, by ID.
    private var rows: Set<String>
    private let original: AgentConnection

    init(_ original: AgentConnection, devices: [AgentDevice]) {
        self.original = original
        rows = Set(devices.map(\.id))
        connection = original
        // Keep exceptions even when the user briefly picks their role as the default.
        connection.roles = original.roles.filter { $0.value != original.role }
        selected = Set(devices.map(\.id).filter { original.role(on: $0) != nil })
    }

    /// What saving it means.
    var result: AgentConnection {
        var result = connection
        if connection.scope == .selected {
            result.roles = Dictionary(uniqueKeysWithValues: selected.map { ($0, connection.roles[$0] ?? connection.role) })
        } else {
            result.roles = connection.roles.filter { $0.value != connection.role }
        }
        return result
    }

    func includes(_ id: String) -> Bool { connection.scope == .all ? !connection.excluded.contains(id) : selected.contains(id) }

    mutating func select(_ id: String, _ on: Bool) {
        if on {
            selected.insert(id)
            connection.excluded.remove(id)
        } else {
            selected.remove(id)
        }
    }

    func choice(_ id: String) -> RoleChoice {
        if connection.scope == .all, connection.excluded.contains(id) { return .none }
        return connection.roles[id].map(RoleChoice.role) ?? .standard
    }

    mutating func choose(_ choice: RoleChoice, for id: String) {
        select(id, choice != .none)
        connection.roles[id] = nil
        switch choice {
        case .standard: break
        case .role(let role): connection.roles[id] = role
        case .none: connection.excluded.insert(id)
        }
    }

    /// Two JetKVMs turned out to be one while it was open: what the person
    /// chose for each can't be told any more, so it must not be saved.
    private(set) var isStale = false

    /// Whether a confirmation for `connection` is still about this draft: it
    /// may have changed, or started over, behind the sheet.
    func isStill(_ connection: AgentConnection) -> Bool { !isStale && result == connection }

    /// JetKVMs got their own IDs meanwhile: what was chosen follows, as it
    /// does in the saved connection (AgentConnection.adopt).
    mutating func follow(_ devices: [AgentDevice]) {
        for device in devices {
            let before = device.entryIDs.union([device.id]).intersection(rows)
            guard before != [device.id], let entry = before.first else { continue }
            guard before.count == 1, original.roles[device.id] == nil, !original.excluded.contains(device.id) else {
                isStale = true
                continue
            }
            connection.adopt(device.id, for: entry)
            if selected.remove(entry) != nil { selected.insert(device.id) }
        }
        rows = Set(devices.map(\.id))
    }
}

private struct ConnectionEditor: View {
    enum Mode { case first, new, edit }

    @ObservedObject var model: AgentsModel
    let original: AgentConnection
    let mode: Mode
    @State private var style: AgentPromptStyle
    let saved: (AgentConnection, AgentPromptStyle?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ConnectionDraft
    @State private var approving: AccessDecision?
    @State private var saveError: String?

    init(model: AgentsModel, original: AgentConnection, mode: Mode, style: AgentPromptStyle,
         saved: @escaping (AgentConnection, AgentPromptStyle?) -> Void) {
        self.model = model
        self.original = original
        self.mode = mode
        _style = State(initialValue: style)
        self.saved = saved
        _draft = State(initialValue: ConnectionDraft(original, devices: model.devices))
    }

    private var problem: String? {
        if draft.isStale { return "Two of your JetKVMs turned out to be the same one. Cancel, then open this again." }
        if draft.connection.name.hasPrefix("-") { return "Start the name with a lowercase letter or digit." }
        return model.problem(withName: draft.connection.name, of: draft.connection)
    }

    private var copying: Bool { mode != .edit || draft.connection.name != original.name }

    private var selected: Set<String> { draft.selected }
    private var result: AgentConnection { draft.result }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                AccessIcon(symbol: "terminal", color: .indigo, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(mode == .first ? "Connect an AI agent" : mode == .new ? "New connection" : "Edit connection")
                        .font(.title2.weight(.semibold))
                    Text(mode == .edit ? "Removing access takes effect immediately, even offline." :
                            "Choose what Claude Code, Codex or another MCP client can do.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            AccessBox {
                HStack {
                    Text("Connection name")
                    Spacer()
                    TextField("Connection name", text: $draft.connection.name)
                        .labelsHidden().multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder)
                        .frame(width: 290)
                }
                .padding(.vertical, 10)
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.red).padding(.bottom, 8)
                } else if mode == .edit && copying {
                    SettingsFooter("Paste the new prompt into your agent to update its MCP entry.").padding(.bottom, 8)
                }
                Divider()
                HStack {
                    Text("Default role")
                    Spacer()
                    Picker("Default role", selection: $draft.connection.role) {
                        ForEach(AgentRole.allCases, id: \.self) { role in
                            Text(role.title).tag(role)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 290)
                }
                .padding(.top, 10)
                SettingsFooter(roleDescription).padding(.vertical, 8)
            }
            devices
            if mode != .first, let saveError {
                IssueLine(message: saveError) { self.saveError = nil }
            }
            if copying {
                HStack {
                    Text("Setup prompt")
                    Spacer()
                    StylePicker(style: $style)
                }
            }
            HStack(alignment: .center, spacing: 10) {
                if mode == .first {
                    SettingsFooter("Paste the prompt into your agent. It contains no secrets.")
                }
                Spacer(minLength: 0)
                if mode != .first { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                Button(buttonTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || (draft.connection.scope == .selected && selected.isEmpty))
            }
        }
        .padding(mode == .first ? 0 : 20)
        .frame(width: mode == .first ? 500 : 540)
        .sheet(item: $approving) { decision in
            DecisionSheet(decision: decision) {
                if case .admin(let confirmed) = decision, problem == nil, draft.isStill(confirmed) { save(confirmed) }
            }
        }
        .onChange(of: model.devices) {
            draft.follow(model.devices)
            if case .admin(let asked)? = approving, !draft.isStill(asked) { approving = nil }
            // The first one has no Cancel: it starts over.
            if draft.isStale, mode == .first { draft = ConnectionDraft(original, devices: model.devices) }
        }
    }

    private var buttonTitle: String {
        if mode != .edit { return "Create & Copy Prompt" }
        return copying ? "Save & Copy Prompt" : "Save"
    }

    private var roleDescription: String {
        switch draft.connection.role {
        case .view: "Agents can see the screen only."
        case .control: "Agents can see the screen, use the keyboard and mouse, switch power on or off, mount disk images, and use a terminal or serial console where there is one."
        case .admin: "Agents get Control and can manage the JetKVM, including a root shell on it."
        }
    }

    private var devices: some View {
        VStack(alignment: .leading, spacing: 7) {
            AccessBox {
                HStack {
                    Text("JetKVMs")
                    if model.devices.count > 4 {
                        Text(draft.connection.scope == .all ? "(\(model.devices.count))" : "(\(selected.count) of \(model.devices.count))")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("JetKVMs", selection: $draft.connection.scope) {
                        Text("All, Including New").tag(AgentConnection.Scope.all)
                        Text("Selected Only").tag(AgentConnection.Scope.selected)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 290)
                    .disabled(model.devices.isEmpty && draft.connection.scope == .all)
                }
                .padding(.vertical, 10)
                if model.devices.isEmpty {
                    Divider()
                    SettingsFooter("Add a JetKVM in the Devices window. It will join this connection when you connect.")
                        .padding(.vertical, 10)
                } else {
                    LimitedHeight(limit: 146) {
                        VStack(spacing: 0) {
                            ForEach(model.devices) { device in
                                Divider()
                                deviceRow(device)
                            }
                        }
                    }
                }
            }
            if draft.connection.scope == .selected && selected.isEmpty {
                SettingsFooter("Select at least one JetKVM.")
            } else if draft.connection.scope == .all || selected.count > 1 {
                SettingsFooter("An agent’s “Always allow” rules apply to every JetKVM in a connection. Give sensitive computers their own connection.")
            }
            if mode != .first || result.highestRole == .admin {
                SettingsFooter("Roles help prevent mistakes. They can’t stop malicious software running under your Mac account.")
            }
        }
    }

    private func deviceRow(_ device: AgentDevice) -> some View {
        let included = draft.connection.scope == .all || selected.contains(device.id)
        return HStack(spacing: 8) {
            if draft.connection.scope == .selected {
                Toggle(device.name, isOn: Binding(get: { selected.contains(device.id) }, set: { draft.select(device.id, $0) }))
                .toggleStyle(.checkbox)
            } else {
                Image(systemName: "desktopcomputer").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(device.name)
            }
            Spacer(minLength: 0)
            if included {
                Picker("Role for \(device.name)", selection: Binding(get: { draft.choice(device.id) }, set: { draft.choose($0, for: device.id) })) {
                    Text("\(draft.connection.role.title) (default)").tag(ConnectionDraft.RoleChoice.standard)
                    Divider()
                    ForEach(AgentRole.allCases, id: \.self) { role in
                        Text(role.title).tag(ConnectionDraft.RoleChoice.role(role))
                    }
                    if draft.connection.scope == .all {
                        Divider()
                        Text("No Access").tag(ConnectionDraft.RoleChoice.none)
                    }
                }
                .labelsHidden().frame(width: 146).controlSize(.small)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 8)
    }

    private func submit() {
        guard problem == nil else { return }
        let connection = result
        if connection.highestRole == .admin && (mode != .edit || connection != original) {
            approving = .admin(connection)
        } else {
            save(connection)
        }
    }

    private func save(_ connection: AgentConnection) {
        guard model.save(connection) else {
            saveError = model.error
            return
        }
        saved(connection, copying ? style : nil)
    }
}

private struct StylePicker: View {
    @Binding var style: AgentPromptStyle

    var body: some View {
        Picker("Setup prompt", selection: $style) {
            ForEach(AgentPromptStyle.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden().fixedSize()
    }
}

// MARK: Device Settings

private struct DeviceGrants: View {
    @ObservedObject var model: AgentsModel
    let device: AgentDevice
    let showAgents: () -> Void
    @State private var decision: AccessDecision?

    var body: some View {
        Section {
            if let access = model.access[device.id] {
                Toggle(isOn: Binding(get: { access.isOn }, set: { model.setAccess($0, for: device) })) {
                    Text("Allow agent and API access")
                    Text(access.isOn ? "Applies to all tokens on this JetKVM." : "All tokens are blocked until you turn access on.")
                }
                .toggleStyle(.switch)
                if access.tokens.isEmpty {
                    Text("No API tokens on this JetKVM.").foregroundStyle(.secondary)
                } else {
                    ForEach(access.tokens) { token in
                        tokenLine(token)
                    }
                }
            } else {
                Text(device.isConnected ? "Checking agent access…" : "Connect to this JetKVM to see its API tokens.")
                    .foregroundStyle(.secondary)
            }
            if let error = model.error {
                IssueLine(message: error) { model.error = nil }
            }
        } header: {
            HStack {
                Text("Agents")
                Spacer()
                Button("Manage Connections…", action: showAgents).controlSize(.small)
            }
        }
        .sheet(item: $decision) { action in
            DecisionSheet(decision: action) { action.apply(to: model) }
        }
    }

    private func tokenLine(_ token: AgentToken) -> some View {
        let expired = token.expires.map { $0 <= Date() } ?? false
        let used = token.lastUsed.map { "Used " + $0.formatted(.relative(presentation: .named).locale(.englishInUserRegion)) } ?? "Never used"
        return HStack(spacing: 10) {
            Image(systemName: token.connectionID == nil ? "key" : "link")
                .foregroundStyle(.secondary).frame(width: 18)
                .accessibilityLabel(token.connectionID == nil ? "API token" : "Connection on this Mac")
            VStack(alignment: .leading, spacing: 3) {
                Text(token.name).fontWeight(.medium)
                HStack(spacing: 5) {
                    Text(used)
                    if let date = token.expires {
                        Text("·")
                        Text("\(expired ? "Expired" : "Expires") \(date.formatted(.dateTime.day().month().year().locale(.englishInUserRegion)))")
                            .fontWeight(expired ? .semibold : .regular)
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            RoleLabel(role: token.role).font(.callout).frame(width: 75, alignment: .leading)
            Button("Revoke…") { decision = .revoke(token, device) }
                .accessibilityLabel("Revoke \(token.name)")
        }
        .padding(.vertical, 2)
    }
}

// MARK: Confirmations

private enum AccessDecision: Identifiable {
    case finish(AgentDevice, AgentConnection?)
    case enable(AgentDevice)
    case revoke(AgentToken, AgentDevice)
    case delete(AgentConnection)
    case admin(AgentConnection)

    var id: String { title }

    var title: String {
        switch self {
        case .finish(let device, _): "Connect to \(device.name) now?"
        case .enable(let device): "Turn on access for \(device.name)?"
        case .revoke(let token, _): "Revoke “\(token.name)”?"
        case .delete(let connection): "Delete “\(connection.name)”?"
        case .admin(let connection): "Allow Admin for “\(connection.name)”?"
        }
    }

    var explanation: String {
        switch self {
        case .finish:
            "Connecting ends anyone else’s session on this JetKVM. If you wait, BlitzKVM will create the tokens automatically the next time you connect."
        case .enable:
            "Every valid API token on this JetKVM will work again, including tokens created outside BlitzKVM."
        case .revoke(let token, let device):
            token.connectionID == nil ? "This token will stop working on \(device.name) immediately. You can’t undo this." :
                "Its connection loses \(device.name) immediately. You can include \(device.name) again in Settings › Agents."
        case .delete:
            "Agents using this connection lose access immediately, even to JetKVMs that are offline. Remove the entry from your agent’s MCP settings too."
        case .admin(let connection):
            "Agents with Admin can control the computer and run commands as root on the JetKVM." +
                (connection.scope == .all && connection.role == .admin ? " New JetKVMs will also grant Admin automatically." : "")
        }
    }

    var action: String {
        switch self {
        case .finish: "Connect Now"
        case .enable: "Turn On"
        case .revoke: "Revoke Token"
        case .delete: "Delete Connection"
        case .admin: "Allow Admin"
        }
    }

    @MainActor func apply(to model: AgentsModel) {
        switch self {
        case .finish(let device, let connection): model.finish(device, for: connection)
        case .enable(let device): model.setAccess(true, for: device)
        case .revoke(let token, let device): model.revoke(token, on: device)
        case .delete(let connection): model.delete(connection)
        case .admin(let connection): model.save(connection)
        }
    }
}

private struct DecisionSheet: View {
    let decision: AccessDecision
    let proceed: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .trailing, spacing: 20) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 30)).foregroundStyle(.yellow).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 7) {
                    Text(decision.title).font(.headline)
                    Text(decision.explanation).font(.callout)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(decision.action, role: .destructive) {
                    dismiss()
                    proceed()
                }
            }
        }
        .padding(22)
        .frame(width: 414)
    }
}

// MARK: Over the picture

private struct ActivityStrip: View {
    let presence: AgentPresence
    let actions: AgentPresenceActions

    var body: some View {
        let paused = presence.personHasControl
        if !presence.isIdle {
            PictureStrip(symbol: paused ? "hand.raised.fill" : "terminal.fill", color: paused ? .yellow : .mint) {
                VStack(alignment: .leading, spacing: 3) {
                    if paused {
                        Text("You have control").fontWeight(.semibold).accessibilityHint("Agents can’t use the keyboard or mouse.")
                        if let agent = presence.agents.first {
                            Text("\(agent.name) · \(agent.lastAction)").lineLimit(2).foregroundStyle(.secondary)
                        } else {
                            Text("Agents can’t use the keyboard or mouse.").foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(presence.agents.prefix(2), id: \.name) { agent in
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 10) {
                                    Text(agent.name).fontWeight(.semibold)
                                    Text(agent.lastAction).foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(agent.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                    Text(agent.lastAction).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                        if presence.agents.count > 2 {
                            Text("And \(presence.agents.count - 2) more").foregroundStyle(.secondary)
                        }
                    }
                }
            } controls: {
                Button(paused ? "Resume" : "Take Control", action: paused ? actions.resume : actions.takeControl)
                    .help(paused ? "Allow agents to send input again" : "Pause keyboard and mouse input from all agents")
            }
        }
    }
}

private struct PictureStrip<Content: View, Controls: View>: View {
    let symbol: String
    let color: Color
    @ViewBuilder let content: Content
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(color)
                .accessibilityHidden(true).allowsHitTesting(false)
            content.font(.callout).allowsHitTesting(false)
            controls.fixedSize().overlayControl()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.black.opacity(0.8))
                .strokeBorder(.white.opacity(0.2), lineWidth: 0.5)
                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
        .padding(10)
    }
}

// MARK: Layout

private struct AccessBox<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.background.opacity(0.55))
                    .strokeBorder(.quaternary, lineWidth: 1)
            }
    }
}

private struct AccessIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size / 2, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size / 4, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct IssueLine: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer()
            Button("Dismiss Error", systemImage: "xmark.circle.fill", action: dismiss)
                .labelStyle(.iconOnly).buttonStyle(.plain).help("Dismiss Error")
        }
        .font(.callout).foregroundStyle(.red)
    }
}

/// The Settings window follows the tab’s height. Scroll only long lists.
private struct LimitedHeight<Content: View>: View {
    let limit: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }.frame(height: limit)
        }
        .frame(maxHeight: limit)
        .fixedSize(horizontal: false, vertical: true)
    }
}
