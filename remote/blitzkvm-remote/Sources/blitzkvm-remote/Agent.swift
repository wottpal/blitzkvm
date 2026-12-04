import AppKit
import ApprovalKit
import CoreGraphics
import Foundation
import Security
import RemoteCore

/// The per-user agent (gui LaunchAgent): reports what the user's session
/// shows to the daemon and brings an app back to the front when asked.
/// It uses only what needs no permission: NSWorkspace, window owners and
/// bounds (never their names or pixels), display bounds, the input source.
/// It never posts events, reads the screen, or scripts other apps: the
/// JetKVM's keyboard and pointer are the only input. With the user's switch
/// on, it also keeps 1Password running.
///
/// The loop itself is RemoteCore's AgentCore; here are its eyes and hands.
final class Agent {
    private var core: AgentCore!
    private var keep: KeepRunning!
    private var keyMap: (id: String, keyboardType: UInt32, map: [String: [Stroke]])?

    init(socket: String, checkServerIsRoot: Bool) {
        keep = KeepRunning(hooks: .init(
            wanted: {
                let domain = OnePassword.keepRunningDomain as CFString
                CFPreferencesAppSynchronize(domain) // `defaults write` from the app's SSH session
                return CFPreferencesGetAppBooleanValue(OnePassword.keepRunningKey as CFString, domain, nil)
            },
            running: { !NSRunningApplication.runningApplications(withBundleIdentifier: OnePassword.bundle).isEmpty },
            locate: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: OnePassword.bundle) },
            verify: Agent.isOnePassword,
            start: { [weak self] url in self?.startOnePassword(url) }))
        core = AgentCore(socket: socket, checkServerIsRoot: checkServerIsRoot, hooks: .init(
            collect: { [weak self] in self?.collect() ?? AgentFacts() },
            activate: { [weak self] in self?.activate($0) },
            housekeeping: { [weak self] in self?.keep.tick() }))
    }

    func run() -> Never {
        core.start()
        RunLoop.main.run()
        exit(0)
    }

    // MARK: Facts

    func collect() -> AgentFacts {
        var facts = AgentFacts()
        if let front = NSWorkspace.shared.frontmostApplication {
            facts.frontmost = AppRef(pid: front.processIdentifier, bundle: front.bundleIdentifier, name: front.localizedName)
        }
        facts.windows = promptWindows()
        let main = CGDisplayBounds(CGMainDisplayID())
        facts.display = .init(w: Double(main.width), h: Double(main.height))
        if let current = KeyLayout.current() {
            if keyMap?.id != current.id || keyMap?.keyboardType != current.keyboardType {
                keyMap = (current.id, current.keyboardType, KeyLayout.map(layout: current.layout, keyboardType: current.keyboardType))
            }
            facts.inputSource = current.id
            facts.keyMap = keyMap?.map
        }
        facts.capsLock = CGEventSource.flagsState(.hidSystemState).contains(.maskAlphaShift)
        facts.typedLately = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown) < AgentFacts.typingWindow
        return facts
    }

    /// On-screen windows at the prompt layer and the SecurityAgent's: owner,
    /// bounds and opacity only (window names would need Screen Recording).
    private func promptWindows() -> [WindowFact] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return WindowList.facts(list) { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    // MARK: 1Password

    /// `op` run without 1Password fails without a prompt, and a 1Password
    /// that `op` started quits once its prompt is gone: with the switch on,
    /// 1Password is started again (in the background) a few seconds after it
    /// quit, at most every 30 s (KeepRunning). It starts locked; its prompt
    /// then asks for the password, which an approval types.
    private func startOnePassword(_ url: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                self?.core.log(error.map { "starting 1Password failed: \($0.localizedDescription)" } ?? "started 1Password")
            }
        }
    }

    /// 1Password's app by its signature: another app can claim its bundle
    /// id. This reads the whole bundle: never on the main thread.
    static func isOnePassword(_ url: URL) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let text = "anchor apple generic and identifier \"\(OnePassword.bundle)\" and certificate leaf[subject.OU] = \"\(OnePassword.team)\""
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    // MARK: Activation

    /// Brings an app to the front the way the Dock does (an open with
    /// `activates`), which macOS honors where a plain activate may be refused.
    /// Only an app that runs: one that quit meanwhile isn't started again.
    private func activate(_ app: AppRef) {
        let running = NSRunningApplication(processIdentifier: app.pid).flatMap { $0.bundleIdentifier == app.bundle ? $0 : nil }
            ?? app.bundle.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }
        guard let url = running?.bundleURL else {
            return core.log("\(app.bundle ?? "pid \(app.pid)") isn't running: not bringing it to the front")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, error in
            guard let error else { return }
            DispatchQueue.main.async { self?.core.log("bringing back \(url.lastPathComponent) failed: \(error.localizedDescription)") }
        }
    }
}
