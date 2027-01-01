import Observation
import WatchConnectivity

/// The paired Apple Watch: hands it a pairing code this iPhone scanned. The
/// Watch then enrolls with keys of its own; nothing else passes here.
@MainActor @Observable
final class WatchLink: NSObject, WCSessionDelegate {
    static let shared = WatchLink()

    /// A Watch is paired with this iPhone and has the app.
    private(set) var isInstalled = false

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Reaches the Watch at once when its app is open, else when it opens.
    func send(code: String) throws {
        try WCSession.default.updateApplicationContext([AppConfig.watchPairingKey: code])
    }

    private nonisolated func update(_ session: WCSession) {
        let installed = session.activationState == .activated && session.isPaired && session.isWatchAppInstalled
        Task { @MainActor in self.isInstalled = installed }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) { update(session) }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) { update(session) }
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
