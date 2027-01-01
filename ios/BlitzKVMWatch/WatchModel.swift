import ApprovalKit
import Combine
import LocalAuthentication
import Observation
import UserNotifications
import WatchConnectivity
import WatchKit

/// The Watch as an approver of its own: its keys, its place in the roster
/// and its own way through the relay, so it answers with the iPhone locked
/// or away. The iPhone only hands it the pairing code (a Watch has no
/// camera) and, through iOS, the notifications.
@MainActor @Observable
final class WatchModel {
    static let shared = WatchModel()

    enum Answer: Equatable { case sending, approved, denied, failed(String) }

    private(set) var center: ApprovalCenter?
    private(set) var keysError: String?
    /// What this Watch answered, by request, until the request leaves.
    private(set) var answers: [String: Answer] = [:]
    private(set) var pairingError: String?
    /// The request on screen.
    var path: [String] = []

    /// Settings › Read to the End First: Approve waits until the whole
    /// request was on screen (off unless turned on).
    static let readsToEndKey = "readsToEnd"
    static var readsToEnd: Bool { UserDefaults.standard.bool(forKey: readsToEndKey) }

    @ObservationIgnored private var transport: RelayTransport?
    @ObservationIgnored private var outboxAck: [String: Int64] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private let link = PhoneLink()

    init() {
        do {
            let keys = try ApproverKeys.loadOrCreate(in: AppConfig.keychain())
            let center = ApprovalCenter(keys: keys, name: WKInterfaceDevice.current().name, platform: "ios", file: AppConfig.brokersFile)
            let transport = RelayTransport(keys: keys)
            center.transport = transport
            self.center = center
            self.transport = transport
        } catch {
            keysError = "Set a passcode on this Apple Watch: BlitzKVM keeps its approval key behind it."
        }
        link.onCode = { [weak self] code in self?.join(code) }
        link.activate()
    }

    func isAdmitted(_ broker: PairedBroker) -> Bool { broker.decodedRoster?.approver(center?.keys.id ?? "") != nil }

    // MARK: Receiving

    /// Fetches what the brokers queued; `sync` first asks them for the
    /// roster and the open requests. One runs at a time.
    func refresh(sync: Bool = false) async {
        if let refreshing {
            await refreshing.value
            if !sync { return }
        }
        let task = Task { await fetch(sync: sync) }
        refreshing = task
        await task.value
        refreshing = nil
    }

    private func fetch(sync: Bool) async {
        guard let center, let transport else { return }
        if sync {
            for b in center.brokers {
                transport.forgetLastSend()
                center.sync(b.id)
                _ = await transport.result(of: transport.lastSend)
            }
        }
        for b in center.brokers {
            guard let relay = RelayTransport.relay(for: b),
                  let (boxes, last) = try? await relay.outbox(approver: center.keys.id, transport: center.keys.transport,
                                                              ack: outboxAck[b.id] ?? 0) else { continue }
            for box in boxes { center.receive(box: box, from: b.id) }
            outboxAck[b.id] = last
        }
        center.expire()
    }

    /// While the app is on screen: the relay has no socket for a Watch.
    func poll() async {
        await refresh(sync: true)
        var round = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            round += 1
            // The roster that admits this Watch is sent once: ask again
            // every 8 s while it's missing.
            await refresh(sync: round % 4 == 0 && center?.brokers.contains { !isAdmitted($0) } == true)
        }
    }

    /// The request a notification names, fetched when it isn't here yet.
    func request(_ id: String) async -> OpenRequest? {
        for attempt in 0..<4 {
            if let r = center?.requests.first(where: { $0.id == id }) { return r }
            await refresh(sync: attempt == 0)
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return center?.requests.first { $0.id == id }
    }

    // MARK: Deciding

    /// Approves once watchOS vouches for the wearer: the passcode was
    /// entered and the Watch hasn't left the wrist since.
    func approve(_ r: OpenRequest, grant: Bool = false) async {
        guard let center, r.ask.secret == SecretKind.none, isWaiting(r.id) else { return }
        await answer(r, .approved) {
            let context = LAContext()
            // The Simulator has no passcode; its keys are software keys.
            #if !targetEnvironment(simulator)
            _ = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithWristDetection, localizedReason: "Approve")
            #endif
            try center.approve(r, grant: grant, secret: nil, presence: center.keys.presence(with: context))
        }
    }

    func deny(_ r: OpenRequest) async {
        guard let center, isWaiting(r.id) else { return }
        await answer(r, .denied) { try center.deny(r) }
    }

    private func answer(_ r: OpenRequest, _ outcome: Answer, _ send: () async throws -> Void) async {
        guard let transport, answers[r.id] == nil || isFailed(r.id) else { return }
        answers[r.id] = .sending
        do {
            transport.forgetLastSend()
            try await send()
            guard await transport.result(of: transport.lastSend) else { throw WireError.invalid("no relay") }
            answers[r.id] = outcome
            WKInterfaceDevice.current().play(outcome == .approved ? .success : .click)
        } catch {
            center?.answerNotSent(r)
            answers[r.id] = .failed(error is LAError ? "Not confirmed." : "Not sent. Try again.")
            WKInterfaceDevice.current().play(.failure)
        }
        await refresh()
    }

    /// Nobody answered it yet. An answered one stays open until the JetKVM
    /// says how it ended, and takes no second answer.
    private func isWaiting(_ id: String) -> Bool { center?.requests.first { $0.id == id }?.waits == true }

    private func isFailed(_ id: String) -> Bool { if case .failed = answers[id] { true } else { false } }

    // MARK: Pairing

    private static let lastCodeKey = "lastPairingCode"

    /// The code the iPhone scanned on the owner's Mac: this Watch enrolls
    /// with its own keys, and the owner admits it there.
    func join(_ code: String) {
        // watchOS hands over the last code again at every launch; it works once.
        guard UserDefaults.standard.string(forKey: Self.lastCodeKey) != code else { return }
        guard let center, let invite = PairingCode.invite(from: code), let url = RelayTransport.url(invite.relay) else { return }
        UserDefaults.standard.set(code, forKey: Self.lastCodeKey)
        if let known = center.broker(invite.broker.id) {
            if isAdmitted(known) { return }
            center.remove(brokerID: known.id)
        }
        pairingError = nil
        Task {
            do {
                let box = try center.join(invite)
                try await RelayHTTP(base: url, brokerID: invite.broker.id).enroll(box: box, pairing: Pairing.hash(invite.token.data))
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            } catch {
                center.remove(brokerID: invite.broker.id)
                pairingError = "Pairing failed. Show a new code on your Mac and scan it with your iPhone."
            }
        }
    }
}

/// The iPhone's messages: a pairing code to join with.
private final class PhoneLink: NSObject, WCSessionDelegate {
    var onCode: (@MainActor (String) -> Void)?

    func activate() {
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private func take(_ context: [String: Any]) {
        guard let code = context[AppConfig.watchPairingKey] as? String else { return }
        Task { @MainActor in self.onCode?(code) }
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        take(session.receivedApplicationContext)
    }

    func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) { take(context) }
}

extension OpenRequest {
    /// Nobody answered it yet, as far as this Watch knows, itself included.
    var waits: Bool { state == "pending" && answered == nil }
}
