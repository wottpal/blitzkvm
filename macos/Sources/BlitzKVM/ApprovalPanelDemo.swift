import AppKit
import ApprovalKit
import JetKVMCore
import SwiftUI

// The approval panel with sample requests, to work on it without a JetKVM:
// `--open approval-panel` shows it with a menu of the samples, and
// `--snapshot-approval-panel <dir>` writes every sample as a PNG (2x, light
// and dark) and exits, without a window.

enum DemoScenario: String, CaseIterable, Identifiable {
    case sudo
    case sudoLong = "sudo-long"
    case confirm
    case onePassword = "1password"
    case onePasswordAsk = "1password-ask"
    case passwordDialog = "password-dialog"
    case unlock
    case several
    case answering
    case ended

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sudo: "sudo"
        case .sudoLong: "sudo, long command"
        case .confirm: "Confirmation"
        case .onePassword: "1Password, password stored"
        case .onePasswordAsk: "1Password, asks for the password"
        case .passwordDialog: "Password dialog"
        case .unlock: "Unlock, asked elsewhere"
        case .several: "Five at once"
        case .answering: "Answered, JetKVM at work"
        case .ended: "Just ended"
        }
    }
}

@MainActor
final class ApprovalPanelDemo: ObservableObject {
    /// `-approvalPanelSample several` on the command line starts with that sample.
    static let shared = ApprovalPanelDemo(scenario: UserDefaults.standard.string(forKey: "approvalPanelSample")
        .flatMap(DemoScenario.init(rawValue:)) ?? .sudo)

    @Published var scenario = DemoScenario.sudo {
        didSet { load() }
    }
    @Published private(set) var open: [ApprovalPanelContent.Request] = []
    @Published private(set) var ended: [ApprovalPanelContent.Ended] = []
    private var panel: NSPanel?
    private var picker: NSPanel?

    init(scenario: DemoScenario = .sudo) {
        self.scenario = scenario
        load()
    }

    var content: ApprovalPanelContent {
        ApprovalPanelContent(open: open, ended: ended, approve: { [weak self] id, _, _, _ in
            try await Task.sleep(for: .milliseconds(400)) // Touch ID
            self?.answer(id, "Approved", state: "done")
        }, deny: { [weak self] id in
            self?.answer(id, "Denied", state: "denied")
        })
    }

    func show() {
        let panel = self.panel ?? ApprovalPanelController.makePanel(rootView: DemoPanelView(demo: self))
        self.panel = panel
        ApprovalPanelController.place(panel)
        panel.orderFrontRegardless()
        showPicker()
    }

    /// The samples' menu: a small floating bar at the top of the screen.
    private func showPicker() {
        if picker == nil {
            let host = NSHostingController(rootView: DemoScenarioPicker(demo: self))
            host.sizingOptions = [.preferredContentSize]
            let bar = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 44), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
            bar.contentViewController = host
            bar.isFloatingPanel = true
            bar.hidesOnDeactivate = false
            bar.isMovableByWindowBackground = true
            bar.backgroundColor = .clear
            bar.isOpaque = false
            bar.isReleasedWhenClosed = false
            picker = bar
        }
        guard let picker, let screen = NSScreen.main else { return }
        picker.contentViewController?.view.layoutSubtreeIfNeeded()
        if let size = picker.contentViewController?.view.fittingSize { picker.setContentSize(size) }
        picker.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.midX - picker.frame.width / 2, y: screen.visibleFrame.maxY - 8))
        picker.orderFrontRegardless()
    }

    private func load() {
        (open, ended) = Self.samples(scenario)
    }

    /// As the service does it: the answer shows until the broker reports,
    /// then the request moves to the ended ones.
    private func answer(_ id: String, _ answered: String, state: String) {
        guard let i = open.firstIndex(where: { $0.id == id }) else { return }
        let r = open[i]
        open[i] = .init(id: r.id, summary: r.summary, state: r.state, answered: answered, approvedBy: nil, screen: r.screen)
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            open.removeAll { $0.id == id }
            ended.insert(.init(id: id, summary: r.summary,
                               outcome: ApprovalOutcome(state: state, byName: "this Mac", byMe: true, note: nil)), at: 0)
        }
    }

    // MARK: Samples

    private static let target = Target(name: "Mac mini", key: Data(repeating: 7, count: 32))
    private static let phone = Approver(name: "Alex's iPhone", platform: "ios", presence: Data(repeating: 1, count: 32),
                                        transport: Data(), seal: Data())
    private static let roster = Roster(seq: 1, issued: 1, broker: BrokerInfo(id: "demo", key: B64Data(Data()), seal: B64Data(Data())),
                                       owners: [], approvers: [phone], targets: [target])

    private static func request(_ kind: String, _ title: String, detail: String? = nil, requester: Requester? = nil,
                                evidence: Evidence? = nil, secret: String = SecretKind.none, stored: Bool = false,
                                grantable: Bool = false, requestedBy: String? = nil, code: String, left: Int64 = 96,
                                state: String = "pending", answered: String? = nil, approvedBy: String? = nil,
                                screen: Bool = true) -> ApprovalPanelContent.Request {
        let now = Int64(Date().timeIntervalSince1970)
        let ask = Ask(target: target.id, kind: kind, title: title, detail: detail, requester: requester, evidence: evidence,
                      secret: secret, grantable: grantable, requestedBy: requestedBy, issued: now - (120 - left), lifetime: 120)
        let summary = ApprovalSummary(ask: ask, code: code, roster: roster, brokerName: "Desk JetKVM", passwordStored: stored)
        return .init(id: ask.id, summary: summary, state: state, answered: answered, approvedBy: approvedBy,
                     screen: screen ? .init(jpeg: screenJPEG, taken: Date().addingTimeInterval(-3)) : nil)
    }

    private static func terminalChain(_ command: [String]) -> Requester {
        Requester(uid: 501, user: "alex", tty: "ttys004", chain: [
            Process(pid: 48213, name: "sudo", path: "/usr/bin/sudo", args: command, signer: "apple"),
            Process(pid: 48190, name: "zsh", path: "/bin/zsh", args: ["-zsh"], signer: "apple"),
            Process(pid: 47002, name: "node", path: "/opt/homebrew/bin/node", args: ["node", "/opt/homebrew/bin/agent", "--resume"],
                    signer: "developer:Node.js Foundation (HX7739G8FX)"),
            Process(pid: 612, name: "Terminal", path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
                    signer: "apple"),
        ])
    }

    private static let dialogEvidence = Evidence(locked: false,
                                                 secureInput: SecureInput(pid: 733, bundle: "com.apple.SecurityAgent", team: nil),
                                                 window: Rect(x: 622, y: 310, w: 260, h: 276), display: Size(w: 1504, h: 948))

    static func samples(_ scenario: DemoScenario) -> ([ApprovalPanelContent.Request], [ApprovalPanelContent.Ended]) {
        let sudo = request(Kind.sudo, "sudo launchctl kickstart -k system/com.apple.audio.coreaudiod",
                           detail: "Run by zsh ← node ← Terminal\nin /Users/alex/Developer/website",
                           requester: terminalChain(["sudo", "launchctl", "kickstart", "-k", "system/com.apple.audio.coreaudiod"]),
                           grantable: true, code: "47")
        let onePassword = request(Kind.onePassword, "1Password access requested",
                                  detail: "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app).\n"
                                    + "Probably requested by: op read op://Private/Deploy key/credential, as it says itself (zsh ← Terminal)",
                                  evidence: Evidence(locked: false, window: Rect(x: 552, y: 300, w: 400, h: 348), display: Size(w: 1504, h: 948)),
                                  secret: SecretKind.onePassword, stored: true, code: "12", left: 51)
        let dialog = request(Kind.securityAgent, "macOS asks for your password",
                             detail: "A macOS password dialog (com.apple.SecurityAgent) has the keyboard.\n"
                                + "In front when it came up: System Settings. Approve only if you started what asks.",
                             evidence: dialogEvidence, secret: SecretKind.mac, stored: true, code: "83", left: 104)
        switch scenario {
        case .sudo:
            return ([sudo], [])
        case .sudoLong:
            let command = "sudo sh -c 'for d in /Library/LaunchDaemons/com.example.*.plist; do launchctl bootout system \"$d\" 2>/dev/null; "
                + "cp \"$d\" /var/backups/launchd/; launchctl bootstrap system \"$d\"; done; "
                + "defaults write /Library/Preferences/com.example.agent Verbose -bool true; killall -HUP exampled'"
            return ([request(Kind.sudo, command, detail: "Run by zsh ← node ← Terminal\nin /Users/alex/Developer/infrastructure/scripts",
                             requester: terminalChain(["sudo", "sh", "-c", "for d in /Library/LaunchDaemons/com.example.*.plist; do …"]),
                             grantable: true, code: "05", left: 9, screen: false)], [])
        case .confirm:
            return ([request(Kind.confirm, "Deploy the website to production?", detail: "Branch main, 3 commits since the last deploy",
                             requester: Requester(uid: 501, user: "alex", tty: "ttys002", chain: [
                                Process(pid: 5120, name: "blitzkvm-remote", path: "/usr/local/bin/blitzkvm-remote",
                                        args: ["blitzkvm-remote", "confirm", "Deploy the website to production?"],
                                        signer: "developer:Example Labs (ABCDE12345)"),
                                Process(pid: 5101, name: "deploy.sh", path: "/bin/bash", args: ["bash", "./deploy.sh"], signer: "apple"),
                             ]), grantable: true, code: "29")], [])
        case .onePassword:
            return ([onePassword], [])
        case .onePasswordAsk:
            return ([request(Kind.onePassword, "1Password access requested",
                             detail: "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app).",
                             secret: SecretKind.onePassword, stored: false, code: "64", left: 38)], [])
        case .passwordDialog:
            return ([dialog], [])
        case .unlock:
            return ([request(Kind.unlock, "Unlock Mac mini", detail: "Requested by Alex's iPhone",
                             evidence: Evidence(locked: true), secret: SecretKind.mac, stored: true,
                             requestedBy: phone.id, code: "70")], [])
        case .several:
            return ([sudo, onePassword, dialog,
                     request(Kind.sudo, "sudo softwareupdate --install --all", requester: terminalChain(["sudo", "softwareupdate"]),
                             grantable: true, code: "31"),
                     request(Kind.confirm, "Restart the build server?", code: "18")], [])
        case .answering:
            return ([request(Kind.sudo, "sudo brew services restart postgresql@17", requester: terminalChain(["sudo", "brew"]),
                             grantable: true, code: "47", answered: "Approved", screen: false),
                     request(Kind.onePassword, "1Password access requested", secret: SecretKind.onePassword, stored: true, code: "12",
                             state: "approved", approvedBy: "Alex's iPhone")], [])
        case .ended:
            func ended(_ r: ApprovalPanelContent.Request, _ state: String, by: String?, me: Bool, note: String? = nil) -> ApprovalPanelContent.Ended {
                .init(id: r.id, summary: r.summary, outcome: ApprovalOutcome(state: state, byName: by, byMe: me, note: note))
            }
            return ([], [ended(sudo, "approved", by: "this Mac", me: true),
                         ended(onePassword, "done", by: "Alex's iPhone", me: false),
                         ended(dialog, "failed", by: "this Mac", me: true, note: "The dialog closed before the password was typed.")])
        }
    }

    /// A stand-in for the remote screen: a desktop with a dialog in the middle.
    private static let screenJPEG: Data = {
        let size = NSSize(width: 1504, height: 948)
        let image = NSImage(size: size, flipped: false) { rect in
            NSGradient(colors: [NSColor(red: 0.16, green: 0.24, blue: 0.42, alpha: 1), NSColor(red: 0.45, green: 0.3, blue: 0.5, alpha: 1)])?
                .draw(in: rect, angle: 60)
            NSColor(white: 0.12, alpha: 0.9).setFill()
            NSRect(x: 0, y: rect.maxY - 26, width: rect.width, height: 26).fill()
            NSColor(white: 0.1, alpha: 0.95).setFill()
            NSBezierPath(roundedRect: NSRect(x: 180, y: 190, width: 820, height: 560), xRadius: 12, yRadius: 12).fill()
            NSColor(white: 0.95, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 622, y: 362, width: 260, height: 276), xRadius: 14, yRadius: 14).fill()
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: NSRect(x: 762, y: 380, width: 104, height: 28), xRadius: 7, yRadius: 7).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return Data() }
        return jpeg
    }()

    // MARK: Snapshots

    /// `<dir>/<scenario>-<light|dark>.png` for every scenario.
    static func writeSnapshots(to directory: String) {
        let dir = URL(fileURLWithPath: directory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for scenario in DemoScenario.allCases {
            for dark in [false, true] {
                let demo = ApprovalPanelDemo(scenario: scenario)
                let view = ApprovalRequestsView(content: demo.content).background(Color(nsColor: .windowBackgroundColor))
                snapshot(view, dark: dark, to: dir.appendingPathComponent("\(scenario.rawValue)-\(dark ? "dark" : "light").png"))
            }
        }
        print("approval panel snapshots in \(dir.path)")
    }

    private static func snapshot(_ view: some View, dark: Bool, to url: URL) {
        let host = NSHostingView(rootView: view)
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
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

private struct DemoPanelView: View {
    @ObservedObject var demo: ApprovalPanelDemo

    var body: some View {
        ApprovalRequestsView(content: demo.content)
    }
}

private struct DemoScenarioPicker: View {
    @ObservedObject var demo: ApprovalPanelDemo

    var body: some View {
        HStack(spacing: 10) {
            Text("Sample request")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Picker("Sample request", selection: $demo.scenario) {
                ForEach(DemoScenario.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
        .padding(6)
    }
}
