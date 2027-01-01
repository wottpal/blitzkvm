import ApprovalKit
import Foundation
import JetKVMCore
import LocalAuthentication
import Observation
import UIKit
import UserNotifications

/// A request to show the pairing sheet, with an invite when one came in a
/// link.
struct PairingSheet: Identifiable {
    let id = UUID()
    var invite: PairingInvite?
}

/// The app: the saved computers and the open session, the approver's keys,
/// and the navigation state that notifications and links change.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    enum Screen: Hashable { case computers, requests, settings }

    var screen: Screen = .computers
    let computers = Computers()
    /// The computer on screen.
    private(set) var remote: RemoteSession?
    /// A request to review over the open session.
    var overSession: OpenRequest?
    var adding: AddRequest?
    /// A request to open (a notification was tapped).
    var openRequest: String?
    var pairingSheet: PairingSheet?
    private(set) var session: ApproverSession?
    private(set) var keysError: String?
    private(set) var notifications = NotificationStatus()

    init() { loadKeys() }

    /// With a session of the caller's (tests).
    init(session: ApproverSession) { self.session = session }

    /// Loads the keys (made in the Secure Enclave the first time).
    func loadKeys() {
        #if DEBUG
        if DemoData.requested, let demo = try? DemoData.session() {
            session = demo
            let all = demo.center.requests + demo.center.history
            if let i = DemoData.openIndex, all.indices.contains(i) { openRequest = all[i].id }
            if let screen = DemoData.screen { self.screen = screen }
            return
        }
        #endif
        let store = AppConfig.keychain()
        do {
            // Software keys on the Simulator, whose Secure Enclave makes none.
            let keys = try ApproverKeys.loadOrCreate(in: store)
            let name = UserDefaults.standard.string(forKey: ApproverSession.nameKey) ?? UIDevice.current.model
            session = ApproverSession(keys: keys, store: store, name: name, file: AppConfig.brokersFile)
            keysError = nil
        } catch {
            session = nil
            if !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) {
                keysError = "BlitzKVM keeps its approval key in the Secure Enclave behind Face ID. Set up Face ID and a passcode in Settings, then try again."
            } else {
                keysError = "The approval keys couldn't be created or loaded: \(error.localizedDescription)"
            }
        }
    }

    /// New keys after Face ID changed (the old ones stopped working): every
    /// JetKVM is forgotten here, and the iPhone pairs again.
    func resetKeys() {
        session?.forgetEverything()
        ApproverKeys.reset(in: AppConfig.keychain())
        openRequest = nil
        loadKeys()
    }

    // MARK: Remote control

    static var asksFaceIDToConnect: Bool {
        get { UserDefaults.standard.bool(forKey: "asksFaceIDToConnect") }
        set { UserDefaults.standard.set(newValue, forKey: "asksFaceIDToConnect") }
    }

    func open(_ device: Device) {
        guard remote == nil else { return }
        guard Self.asksFaceIDToConnect else { return start(device) }
        Task {
            // The passcode too: a mask or a wet finger shouldn't lock you out.
            if (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Connect to \(device.name)")) == true { start(device) }
        }
    }

    private func start(_ device: Device) {
        guard remote == nil else { return }
        let session = RemoteSession(device: device, computers: computers)
        remote = session
        session.start()
    }

    func closeRemote() {
        guard let session = remote else { return }
        remote = nil
        overSession = nil
        session.close()
    }

    // MARK: Lifecycle

    func launched() {
        guard let session, !session.center.brokers.isEmpty else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func becameActive() {
        Task { await refreshNotificationStatus() }
        guard let session else { return }
        session.center.expire()
        Task { await session.refresh(sync: true) }
    }

    func refreshNotificationStatus() async {
        notifications = await NotificationStatus.current()
    }

    func didRegister(deviceToken: Data) {
        session?.setDeviceToken(deviceToken.map { String(format: "%02x", $0) }.joined())
    }

    // MARK: Routing

    func open(url: URL) {
        if var invite = DeviceInvite(url.absoluteString) {
            // A link can come from anyone. It's shown and added by hand, and
            // it can't say that its addresses are a JetKVM saved here, whose
            // stored password would then go to them.
            invite.deviceID = nil
            invite.certificateSHA256 = nil
            screen = .computers
            if remote == nil { adding = AddRequest(invite: invite) }
            return
        }
        guard let invite = PairingCode.invite(from: url.absoluteString) else { return }
        screen = .requests
        pairingSheet = PairingSheet(invite: invite)
    }

    func startPairing() { pairingSheet = PairingSheet() }

    /// A push while the app is in front: take its box and fetch the rest.
    func receivedInForeground(_ userInfo: [AnyHashable: Any]) {
        guard let session else { return }
        session.receive(push: userInfo)
        Task { await session.refresh() }
    }

    func handle(_ response: UNNotificationResponse) async {
        guard let session else { return }
        let userInfo = response.notification.request.content.userInfo
        switch response.actionIdentifier {
        case AppConfig.denyAction:
            // The app may have been launched in the background for this.
            var task = UIBackgroundTaskIdentifier.invalid
            task = UIApplication.shared.beginBackgroundTask(withName: "Deny") {
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            await session.deny(notification: userInfo, identifier: response.notification.request.identifier)
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        case UNNotificationDefaultActionIdentifier:
            let request = await session.request(for: userInfo, identifier: response.notification.request.identifier)
            if remote != nil {
                // Over the session, whichever computer asks.
                overSession = request
            } else {
                screen = .requests
                if let request { openRequest = request.id }
            }
        default:
            break
        }
    }
}
