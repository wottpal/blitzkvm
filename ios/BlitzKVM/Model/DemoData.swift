#if DEBUG
import ApprovalKit
import CryptoKit
import Foundation
import UIKit

/// `-demo` (Debug builds, Simulator or iPhone): a paired JetKVM with five
/// open requests and an answered one, held in memory with keys of its own,
/// to look at the screens without hardware. Its relay is unroutable
/// (.invalid), so nothing leaves the device, and the real pairings, keys and
/// passwords stay untouched (they're only loaded without `-demo`). On an
/// iPhone: `xcrun devicectl device process launch --device <name>
/// --terminate-existing com.fmdlabs.blitzkvm -demo`.
///
/// The demo's clock stands still at launch, so its requests stay open
/// while someone looks at them (their countdown still runs out).
enum DemoData {
    static var requested: Bool { ProcessInfo.processInfo.arguments.contains("-demo") }

    /// `-demo-open <n>` opens the n-th request's review, the open ones first,
    /// then the answered: 0 sudo, 1 password dialog, 2 1Password, 3 confirm,
    /// 4 unlock, 5 an answered 1Password prompt.
    static var openIndex: Int? { argument("-demo-open").flatMap(Int.init) }

    /// `-demo-screen requests|settings` starts on that tab.
    static var screen: AppModel.Screen? {
        switch argument("-demo-screen") {
        case "requests": .requests
        case "settings": .settings
        default: nil
        }
    }

    private static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func session() throws -> ApproverSession {
        let store = MemoryBlobStore()
        // Software keys: a Secure Enclave key would ask for Face ID to sign
        // the demo's pairing, before the app has a screen to show it on.
        let keys = ApproverKeys(presence: SoftwareSigner(), transport: SoftwareSigner(), seal: SealKey(), hardwareBacked: false)
        let session = ApproverSession(keys: keys, store: store, name: "iPhone", file: nil)
        let broker = SoftwareSigner(), brokerSeal = SealKey(), target = SoftwareSigner()
        let owner = SoftwareSigner()
        let relay = "https://relay.example.invalid"
        let info = BrokerInfo(id: broker.id, key: B64Data(broker.publicKey), seal: B64Data(brokerSeal.publicKey))
        let ownerApprover = Approver(name: "Studio MacBook", platform: "macos", presence: owner.publicKey,
                                     transport: SoftwareSigner().publicKey, seal: SealKey().publicKey)

        func json(_ env: Envelope) throws -> Any { try JSONSerialization.jsonObject(with: Wire.encoder.encode(env)) }
        func box(_ message: [String: Any]) throws -> Data {
            try Box.seal(JSONSerialization.data(withJSONObject: message), to: keys.seal.publicKey)
        }

        let invite: [String: Any] = [
            "v": 1, "name": "Desk JetKVM", "relay": relay, "owner": ownerApprover.id, "token": B64.encode(Wire.randomBytes(32)),
            "broker": ["id": info.id, "key": B64.encode(info.key.data), "seal": B64.encode(info.seal.data)],
        ]
        guard let parsed = PairingInvite(qrString: PairingInvite.scheme + B64.encode(try JSONSerialization.data(withJSONObject: invite))) else {
            throw UserError("demo invite")
        }
        _ = try session.center.join(parsed)
        let now = Int64(Date().timeIntervalSince1970)
        let roster = Roster(seq: 2, issued: now, broker: info, relay: relay, owners: [ownerApprover.id],
                            approvers: [ownerApprover, keys.approver(name: "iPhone", platform: "ios")],
                            targets: [Target(name: "Mac mini", key: target.publicKey)])
        session.center.receive(box: try box(["op": "roster", "roster": try json(try Envelope.sign(roster, type: "roster", with: owner))]),
                               from: info.id)

        let asks = [
            Ask(target: target.id, kind: Kind.sudo, title: "sudo shutdown -r now", detail: "Restart the Mac mini",
                requester: Requester(uid: 501, user: "alex", tty: "ttys003", chain: [
                    ApprovalKit.Process(pid: 4242, name: "sudo", path: "/usr/bin/sudo", args: ["sudo", "shutdown", "-r", "now"], signer: "apple"),
                    ApprovalKit.Process(pid: 4180, name: "zsh", path: "/bin/zsh", args: ["-zsh"], signer: "apple"),
                    ApprovalKit.Process(pid: 3990, name: "Ghostty", path: "/Applications/Ghostty.app/Contents/MacOS/ghostty",
                                        signer: "developer:ABCDE12345"),
                ]), grantable: true, issued: now, lifetime: 110),
            Ask(target: target.id, kind: Kind.securityAgent, title: "System Settings wants to make changes",
                requester: Requester(uid: 501, user: "alex", chain: [
                    ApprovalKit.Process(pid: 812, name: "SecurityAgent", path: "/System/Library/Frameworks/Security.framework/Versions/A/MachServices/SecurityAgent.bundle/Contents/MacOS/SecurityAgent", signer: "apple"),
                ]),
                evidence: Evidence(locked: false, secureInput: SecureInput(pid: 812, bundle: "com.apple.SecurityAgent", team: nil),
                                   window: Rect(x: 552, y: 219, w: 400, h: 346), display: Size(w: 1504, h: 948)),
                secret: SecretKind.mac, issued: now, lifetime: 90),
            // As the remote daemon words it (DaemonScreen.swift), with the
            // long command an agent's `op` run brings.
            Ask(target: target.id, kind: Kind.onePassword, title: "1Password access requested",
                detail: "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app).\n"
                    + "Probably requested by: op item create --vault 'Studio' --category login --title 'Grafana: grafana-ios' "
                    + "--url https://grafana.example.com --generate-password=letters,digits,32 username=grafana-ios "
                    + "'notesPlain=Read-only login for the Grafana iOS app. Role '\\''Viewer'\\'': reads every dashboard "
                    + "and data source; no admin rights.' --format json, as it says itself "
                    + "(op ← zsh ← 2.1.337 ← zsh ← login ← ghostty ← launchd)",
                evidence: Evidence(locked: false, secureInput: nil, window: Rect(x: 1304, y: 298, w: 400, h: 346),
                                   display: Size(w: 3008, h: 1268)),
                secret: SecretKind.onePassword, issued: now, lifetime: 60),
            Ask(target: target.id, kind: Kind.confirm, title: "Deploy the website to production?",
                detail: "Branch main, 3 commits since the last deploy",
                requester: Requester(uid: 501, user: "alex", tty: "ttys005", chain: [
                    ApprovalKit.Process(pid: 5120, name: "blitzkvm-remote", path: "/Library/Application Support/BlitzKVM/Remote/blitzkvm-remote",
                                        args: ["blitzkvm-remote", "confirm", "Deploy the website to production?", "--grant"],
                                        signer: "developer:79UD4HPFRD"),
                    ApprovalKit.Process(pid: 5101, name: "node", path: "/opt/homebrew/bin/node", args: ["node", "scripts/deploy.mjs"],
                                        signer: "adhoc"),
                    ApprovalKit.Process(pid: 4180, name: "zsh", path: "/bin/zsh", args: ["-zsh"], signer: "apple"),
                ]), grantable: true, issued: now, lifetime: 120),
            Ask(target: target.id, kind: Kind.unlock, title: "Unlock Mac mini", detail: "Requested by Studio MacBook",
                evidence: Evidence(locked: true, secureInput: SecureInput(pid: 160, bundle: "com.apple.loginwindow", team: nil)),
                secret: SecretKind.mac, requestedBy: ownerApprover.id, issued: now, lifetime: 120),
            // Answered: shows in Recent, with the JetKVM's note.
            Ask(target: target.id, kind: Kind.onePassword, title: "1Password access requested",
                detail: "A 1Password prompt is on the screen (for the CLI, the SSH agent or another app).\n"
                    + "Probably requested by: op vault user list 'Studio' --format json, as it says itself "
                    + "(op ← zsh ← 2.1.337 ← zsh ← login ← ghostty ← launchd)",
                evidence: Evidence(locked: false, window: Rect(x: 1304, y: 298, w: 400, h: 346), display: Size(w: 3008, h: 1268)),
                secret: SecretKind.onePassword, issued: now - 40, lifetime: 60),
        ]
        for ask in asks {
            let askEnv = try Envelope.sign(ask, type: "ask", with: target)
            let payload: [String: Any] = ["v": 1, "ask": try json(askEnv), "seal": B64.encode(SealKey().publicKey),
                                          "issued": ask.issued, "expires": ask.expires]
            let request = try Envelope.sign(bytes: JSONSerialization.data(withJSONObject: payload), type: "request", with: broker)
            session.center.receive(box: try box(["op": "request", "request": try json(request)]), from: info.id)
            // The JetKVM's picture of the screen, as the broker sends it.
            let jpeg = screen(showing: ask)
            let shot = ScreenShot(v: 1, request: ask.id, taken: now, sha256: B64Data(Data(SHA256.hash(data: jpeg))))
            session.center.receive(box: try box(["op": "screen", "screen": try json(try Envelope.sign(shot, type: "screen", with: broker)),
                                                 "jpeg": B64.encode(jpeg)]), from: info.id)
        }
        if let last = asks.last {
            session.center.receive(box: try box(["op": "status", "id": last.id, "state": "done", "by": ownerApprover.id,
                                                 "note": "authorized"]), from: info.id)
        }
        let launched = now
        session.center.now = { launched }
        return session
    }

    /// A made-up remote desktop: a terminal with the command, a password
    /// dialog, a 1Password prompt where the ask says it is, or the lock
    /// screen. As wide as the JetKVM sends it, in the display's shape.
    private static func screen(showing ask: Ask) -> Data {
        let display = ask.evidence?.display
        let size = CGSize(width: 640, height: display.map { (640 * $0.h / $0.w).rounded() } ?? 400)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.7) { ctx in
            let cg = ctx.cgContext
            let colors = [UIColor(red: 0.16, green: 0.22, blue: 0.42, alpha: 1).cgColor, UIColor(red: 0.42, green: 0.25, blue: 0.48, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor(white: 0.12, alpha: 0.85).setFill()
            UIBezierPath(rect: CGRect(x: 0, y: 0, width: size.width, height: 14)).fill()
            let mono = UIFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            if ask.kind == Kind.unlock {
                UIColor(white: 0, alpha: 0.35).setFill()
                UIBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
                let time = "9:41" as NSString
                let font = UIFont.systemFont(ofSize: 64, weight: .semibold)
                let width = time.size(withAttributes: [.font: font]).width
                time.draw(at: CGPoint(x: (size.width - width) / 2, y: 60), withAttributes: [.font: font, .foregroundColor: UIColor.white])
                UIColor(white: 1, alpha: 0.3).setFill()
                UIBezierPath(roundedRect: CGRect(x: size.width / 2 - 70, y: size.height - 90, width: 140, height: 24), cornerRadius: 12).fill()
                return
            }
            // Behind the prompt: a terminal with the command that asked.
            let terminal = CGRect(x: 40, y: 34, width: size.width * 0.55, height: size.height - 70)
            UIColor(white: 0.08, alpha: 0.96).setFill()
            UIBezierPath(roundedRect: terminal, cornerRadius: 8).fill()
            if ask.kind == Kind.onePassword, let w = ask.evidence?.window, let d = display {
                ("alex@mac-mini ~ % op item create --vault 'Studio' …" as NSString)
                    .draw(at: CGPoint(x: terminal.minX + 10, y: terminal.minY + 20),
                          withAttributes: [.font: UIFont.monospacedSystemFont(ofSize: 8, weight: .regular),
                                           .foregroundColor: UIColor(white: 0.9, alpha: 1)])
                let k = size.width / d.w
                let prompt = CGRect(x: w.x * k, y: w.y * k, width: w.w * k, height: w.h * k)
                UIColor(white: 0.16, alpha: 1).setFill()
                UIBezierPath(roundedRect: prompt, cornerRadius: 6).fill()
                UIColor(red: 0.1, green: 0.45, blue: 0.95, alpha: 1).setFill()
                UIBezierPath(ovalIn: CGRect(x: prompt.midX - 9, y: prompt.minY + 12, width: 18, height: 18)).fill()
                UIBezierPath(roundedRect: CGRect(x: prompt.maxX - 44, y: prompt.maxY - 18, width: 36, height: 11), cornerRadius: 4).fill()
                return
            }
            if ask.kind == Kind.securityAgent {
                // Where the evidence says the dialog is, as the JetKVM would see it.
                let k = size.width / (display?.w ?? size.width)
                let dialog = ask.evidence?.window.map { CGRect(x: $0.x * k, y: $0.y * k, width: $0.w * k, height: $0.h * k) }
                    ?? CGRect(x: 200, y: 110, width: 240, height: 180)
                UIColor(white: 0.93, alpha: 1).setFill()
                UIBezierPath(roundedRect: dialog, cornerRadius: 10).fill()
                (ask.title as NSString).draw(in: dialog.insetBy(dx: 16, dy: 20),
                                             withAttributes: [.font: UIFont.boldSystemFont(ofSize: 11), .foregroundColor: UIColor.black])
                UIColor.white.setFill()
                UIBezierPath(roundedRect: CGRect(x: dialog.minX + 14, y: dialog.midY + 10, width: dialog.width - 28, height: 20),
                             cornerRadius: 5).fill()
                return
            }
            let window = CGRect(x: 60, y: 50, width: 520, height: 300)
            UIColor(white: 0.08, alpha: 0.96).setFill()
            UIBezierPath(roundedRect: window, cornerRadius: 10).fill()
            let lines = ["alex@mac-mini ~ % \(ask.title)", "BlitzKVM: approve on your iPhone or Mac…", "Password:"]
            for (i, line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: window.minX + 14, y: window.minY + 30 + CGFloat(i) * 16),
                                        withAttributes: [.font: mono, .foregroundColor: UIColor(white: 0.9, alpha: 1)])
            }
        }
    }
}
#endif
