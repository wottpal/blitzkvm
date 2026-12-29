import AppKit
import JetKVMCore
import SwiftUI

// The agent screens with sample data, to work on them without a JetKVM:
// `--open agents-demo` shows them live, and `--snapshot-agents <dir>` writes
// each as a PNG (2x, light and dark) and exits, without a window.

/// Agent settings that live in memory: every action works, nothing else
/// changes.
@MainActor
final class AgentsDemo: AgentsModel {
    enum Scenario: String, CaseIterable, Identifiable {
        /// JetKVMs, and no connection yet.
        case empty
        /// No JetKVM either.
        case noDevices = "no-devices"
        case one
        /// The usual case of someone with several computers.
        case several
        /// A JetKVM taken away from the connection to all.
        case leftOut = "left-out"
        /// Waiting, failed, access off, long names, many JetKVMs.
        case trouble

        var id: Self { self }
    }

    init(_ scenario: Scenario) {
        super.init()
        load(scenario)
    }

    func load(_ scenario: Scenario) {
        let mini = AgentDevice(id: "d1", name: "Mac mini", isConnected: true)
        let pc = AgentDevice(id: "d2", name: "Workshop PC")
        let server = AgentDevice(id: "d3", name: "Proxmox Server")
        (connections, devices, states, access, newlyCovered, error) = ([], [], [:], [:], [:], nil)
        let now = Date()
        func token(_ id: String, _ name: String, _ role: AgentRole, used: TimeInterval?, connection: String? = nil,
                   expires: TimeInterval? = nil) -> AgentToken {
            AgentToken(id: id, name: name, role: role, lastUsed: used.map { now - $0 }, expires: expires.map { now + $0 }, connectionID: connection)
        }
        switch scenario {
        case .noDevices:
            break
        case .empty:
            devices = [mini, pc]
            access = ["d1": AgentDeviceAccess(isOn: false, tokens: [])]
        case .one:
            devices = [mini]
            connections = [AgentConnection(id: "c1", name: "blitzkvm")]
            states = ["c1": ["d1": .ready]]
            access = ["d1": AgentDeviceAccess(isOn: true, tokens: [
                token("t1", "blitzkvm · MacBook Pro", .control, used: 140, connection: "c1"),
            ])]
        case .several:
            devices = [mini, pc, server]
            connections = [
                AgentConnection(id: "c1", name: "blitzkvm"),
                AgentConnection(id: "c2", name: "watch-only", scope: .selected, role: .view, roles: ["d1": .view, "d3": .view]),
                AgentConnection(id: "c3", name: "server-setup", scope: .selected, role: .admin, roles: ["d3": .admin]),
            ]
            states = ["c1": ["d1": .ready, "d2": .ready, "d3": .ready], "c2": ["d1": .ready, "d3": .ready], "c3": ["d3": .ready]]
            access = ["d1": AgentDeviceAccess(isOn: true, tokens: [
                token("t1", "blitzkvm · MacBook Pro", .control, used: 140, connection: "c1"),
                token("t2", "watch-only · MacBook Pro", .view, used: nil, connection: "c2"),
                token("t3", "Home Assistant", .view, used: 86_400 * 3, expires: 86_400 * 12),
            ])]
            newlyCovered = ["d3": ["blitzkvm"]]
        case .leftOut:
            devices = [mini, pc]
            connections = [AgentConnection(id: "c1", name: "blitzkvm", excluded: ["d2"])]
            states = ["c1": ["d1": .ready]]
            access = ["d1": AgentDeviceAccess(isOn: true, tokens: [token("t1", "blitzkvm · MacBook Pro", .control, used: 140, connection: "c1")])]
        case .trouble:
            devices = [mini, pc, server, AgentDevice(id: "d4", name: "The JetKVM behind the very old rack in the basement"),
                       AgentDevice(id: "d5", name: "Never connected", isKnown: false)]
                + (6...9).map { AgentDevice(id: "d\($0)", name: "Test bench \($0 - 5)") }
            connections = [
                AgentConnection(id: "c1", name: "blitzkvm", roles: ["d3": .view]),
                AgentConnection(id: "c2", name: "a-connection-with-the-longest-na", scope: .selected, role: .control, roles: ["d2": .control, "d4": .admin]),
                AgentConnection(id: "c3", name: "nothing-selected", scope: .selected, role: .control),
            ]
            states = ["c1": ["d1": .ready, "d2": .waiting, "d3": .working, "d4": .failed("The JetKVM didn't answer. Is it switched on?"),
                             "d5": .waiting, "d6": .ready, "d7": .ready, "d8": .ready, "d9": .waiting],
                      "c2": ["d2": .waiting, "d4": .ready]]
            access = ["d1": AgentDeviceAccess(isOn: false, tokens: [
                token("t1", "blitzkvm · MacBook Pro", .control, used: 140, connection: "c1"),
                token("t9", "An expired token from the web interface", .admin, used: 86_400 * 90, expires: -86_400),
            ])]
            error = "The Keychain didn't store the token (-25308). Nothing was changed."
        }
    }

    // MARK: Actions

    @discardableResult
    override func save(_ connection: AgentConnection) -> Bool {
        var connection = connection
        connection.revision += 1
        if let i = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[i] = connection
        } else {
            connections.append(connection)
        }
        var next: [String: AgentAccessState] = [:]
        for device in covered(by: connection) {
            next[device.id] = states[connection.id]?[device.id] ?? (device.isConnected ? .ready : .waiting)
        }
        states[connection.id] = next
        return true
    }

    override func delete(_ connection: AgentConnection) {
        connections.removeAll { $0.id == connection.id }
        states[connection.id] = nil
        for id in access.keys { access[id]?.tokens.removeAll { $0.connectionID == connection.id } }
    }

    override func finish(_ device: AgentDevice, for connection: AgentConnection? = nil) {
        set(.working, on: device)
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            set(.ready, on: device)
        }
    }

    private func set(_ state: AgentAccessState, on device: AgentDevice) {
        for connection in connections where states[connection.id]?[device.id] != nil && states[connection.id]?[device.id] != .ready {
            states[connection.id]?[device.id] = state
        }
    }

    override func setAccess(_ on: Bool, for device: AgentDevice) { access[device.id]?.isOn = on }

    override func revoke(_ token: AgentToken, on device: AgentDevice) {
        access[device.id]?.tokens.removeAll { $0.id == token.id }
        if var connection = connections.first(where: { $0.id == token.connectionID }) {
            connection.remove(device.id)
            save(connection)
        }
    }

    // MARK: Samples

    static let presences: [(name: String, presence: AgentPresence)] = {
        let now = Date()
        let one = AgentPresence.Agent(name: "blitzkvm · MacBook Pro", lastAction: "Pressed keys", at: now)
        let long = AgentPresence.Agent(name: "a-connection-with-the-longest-na · Sam's MacBook Pro", lastAction: "Took a screenshot", at: now)
        return [("agent", AgentPresence(agents: [one])),
                ("agents", AgentPresence(agents: [long, one])),
                ("person", AgentPresence(agents: [one], personHasControl: true)),
                ("person-alone", AgentPresence(personHasControl: true))]
    }()

    // MARK: Window

    private static var window: NSWindow?

    static func show() {
        let window = window ?? {
            let w = NSWindow(contentViewController: NSHostingController(rootView: AgentsDemoView()))
            w.title = "Agent screens, sample data"
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.setContentSize(NSSize(width: 1180, height: 860))
            w.isReleasedWhenClosed = false
            w.center()
            return w
        }()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Snapshots

    static func writeSnapshots(to path: String) {
        let dir = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func write(_ name: String, _ view: some View) {
            for dark in [false, true] {
                snapshot(view.background(Color(nsColor: .windowBackgroundColor)), dark: dark,
                         to: dir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        for scenario in Scenario.allCases {
            let model = AgentsDemo(scenario)
            write("settings-\(scenario.rawValue)", AgentsUI.settings(model))
            if let device = model.devices.first {
                write("device-\(scenario.rawValue)", AgentsDemoView.deviceForm(model, device))
            }
        }
        for sample in presences {
            for width in [420.0, 1100.0] {
                write("presence-\(sample.name)-\(Int(width))", AgentsDemoView.picture(width: width) {
                    AgentsUI.presence(sample.presence, actions: AgentPresenceActions(takeControl: {}, resume: {}))
                })
            }
        }
        write("newly-covered", AgentsDemoView.picture(width: 1100) {
            AgentsUI.newlyCovered(AgentDevice(id: "d3", name: "Proxmox Server"), connections: ["blitzkvm"], showAgents: {}, dismiss: {})
        })
        for scenario in [Scenario.several, .leftOut, .trouble] {
            for screen in AgentsUI.screens(AgentsDemo(scenario)) { write("screen-\(screen.name)-\(scenario.rawValue)", screen.view) }
        }
        print("agent screen snapshots in \(dir.path)")
    }

    private static func snapshot(_ view: some View, dark: Bool, to url: URL) {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // Lists and forms fill in after the first pass.
        RunLoop.main.run(until: Date() + 0.15)
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// The demo window: the sample data on top, then every
/// screen, live.
private struct AgentsDemoView: View {
    private enum Page: String, CaseIterable, Identifiable {
        case settings = "Settings › Agents", device = "Device Settings", picture = "Over the Picture", screens = "Sheets"
        var id: Self { self }
    }

    @State private var scenario = AgentsDemo.Scenario.several
    @State private var page = Page.settings
    @StateObject private var model = AgentsDemo(.several)
    @State private var presence = AgentsDemo.presences[0].presence

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Picker("Samples", selection: $scenario) { ForEach(AgentsDemo.Scenario.allCases) { Text($0.rawValue).tag($0) } }
                    .fixedSize()
                Picker("Screen", selection: $page) { ForEach(Page.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                Button("Start Over") { model.load(scenario) }
            }
            .padding(12)
            Divider()
            ScrollView { content.frame(maxWidth: .infinity).padding(24) }
        }
        .onChange(of: scenario) { model.load(scenario) }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .settings:
            AgentsUI.settings(model)
        case .device:
            if let device = model.devices.first { Self.deviceForm(model, device) } else { Text("No JetKVM in these samples.") }
        case .picture:
            VStack(spacing: 20) {
                HStack {
                    ForEach(AgentsDemo.presences, id: \.name) { sample in Button(sample.name) { presence = sample.presence } }
                }
                Self.picture(width: 1100) {
                    AgentsUI.presence(presence, actions: AgentPresenceActions(takeControl: { presence.personHasControl = true },
                                                                        resume: { presence.personHasControl = false }))
                }
                Self.picture(width: 1100) {
                    if let device = model.devices.last, let names = model.newlyCovered[device.id] {
                        AgentsUI.newlyCovered(device, connections: names, showAgents: { page = .settings },
                                        dismiss: { model.dismissNewlyCovered(device.id) })
                    }
                }
            }
        case .screens:
            VStack(spacing: 32) {
                ForEach(AgentsUI.screens(model), id: \.name) { screen in
                    VStack {
                        Text(screen.name).font(.headline)
                        screen.view.background(.background, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
        }
    }

    static func deviceForm(_ model: AgentsModel, _ device: AgentDevice) -> some View {
        Form { AgentsUI.deviceSections(model, device: device, showAgents: {}) }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 540)
    }

    /// Stands in for the remote picture.
    static func picture(width: CGFloat, @ViewBuilder _ overlay: () -> some View) -> some View {
        LinearGradient(colors: [Color(red: 0.16, green: 0.32, blue: 0.55), Color(red: 0.75, green: 0.55, blue: 0.6)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .frame(width: width, height: 260)
            .overlay(alignment: .top) { overlay().frame(maxWidth: width) }
            .clipped()
    }
}
