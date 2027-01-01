import ApprovalKit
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

    enum Screen: Hashable { case request(String), settings }
    /// An answer on its way. Once sent, the request says how it stands.
    enum Answer: Equatable { case sending, failed(String) }
    /// What keeps requests from coming, by broker.
    enum Trouble { case unreachable, removed, noRelay }

    private(set) var center: ApprovalCenter?
    private(set) var keysError: (title: String, text: String)?
    private(set) var answers: [String: Answer] = [:]
    private(set) var trouble: [String: Trouble] = [:]
    private(set) var pairingError: String?
    /// The wearer turned the passcode prompt down: pairing waits for a tap.
    private(set) var pairingDeclined = false
    var path: [Screen] = []

    /// Settings › Read to the End First: Approve waits until the whole
    /// request was on screen (off unless turned on).
    static let readsToEndKey = "readsToEnd"
    static var readsToEnd: Bool { UserDefaults.standard.bool(forKey: readsToEndKey) }

    @ObservationIgnored private var transport: RelayTransport?
    @ObservationIgnored private var outboxAck: [String: Int64] = [:]
    @ObservationIgnored private var refreshing = Set<String>()
    @ObservationIgnored private var syncNext = Set<String>()
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var code: String?
    @ObservationIgnored private var isJoining = false
    @ObservationIgnored private let link = PhoneLink()

    init() {
        loadKeys()
        link.onCode = { [weak self] code in self?.take(code) }
        link.activate()
    }

    /// Again each time the app opens, until it works: a passcode may have
    /// been set meanwhile.
    private func loadKeys() {
        guard center == nil else { return }
        do {
            let keys = try ApproverKeys.loadOrCreate(in: AppConfig.keychain())
            let center = ApprovalCenter(keys: keys, name: WKInterfaceDevice.current().name, platform: "ios", file: AppConfig.brokersFile)
            let transport = RelayTransport(keys: keys)
            center.transport = transport
            self.center = center
            self.transport = transport
            keysError = nil
        } catch {
            keysError = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
                ? ("No Keys", "BlitzKVM couldn't load its approval keys: \(error.localizedDescription)")
                : ("No Passcode", "Set a passcode on this Apple Watch: BlitzKVM keeps its approval key behind it.")
        }
    }

    func isAdmitted(_ broker: PairedBroker) -> Bool { broker.decodedRoster?.approver(center?.keys.id ?? "") != nil }

    /// Some JetKVM takes this Watch's answers, as far as it knows.
    var answersSomewhere: Bool { center?.brokers.contains { isAdmitted($0) && trouble[$0.id] != .removed } == true }

    /// A request, open or ended.
    func find(_ id: String) -> OpenRequest? { center.flatMap { c in (c.requests + c.history).first { $0.id == id } } }

    // MARK: Receiving

    /// Fetches what each broker queued; `sync` first asks it for the roster
    /// and the open requests. Each on its own: one relay that doesn't answer
    /// holds up no other.
    private func refresh(sync: Bool = false) {
        for b in center?.brokers ?? [] { Task { await refresh(b, sync: sync) } }
    }

    private func refresh(_ b: PairedBroker, sync: Bool) async {
        guard let center, let transport else { return }
        guard let relay = RelayTransport.relay(for: b) else {
            trouble[b.id] = .noRelay
            return
        }
        if sync { syncNext.insert(b.id) } // the one under way may be past its sync
        guard refreshing.insert(b.id).inserted else { return }
        defer { refreshing.remove(b.id) }
        if syncNext.remove(b.id) != nil {
            transport.forgetLastSend()
            center.sync(b.id)
            _ = await transport.result(of: transport.lastSend)
        }
        do {
            let (boxes, last) = try await relay.outbox(approver: center.keys.id, transport: center.keys.transport, ack: outboxAck[b.id] ?? 0)
            for box in boxes { center.receive(box: box, from: b.id) }
            outboxAck[b.id] = last
            trouble[b.id] = nil
        } catch {
            // Before an owner admitted it, it only waits.
            trouble[b.id] = !isAdmitted(b) ? nil : Self.isRefusal(error) ? .removed : .unreachable
        }
        center.expire()
        WatchDelegate.registerCategories()
    }

    /// The relay knows no such approver.
    private static func isRefusal(_ error: Error) -> Bool { error as? WireError == .invalid("relay outbox: 403") }

    /// While the app is on screen: the relay has no socket for a Watch.
    func poll() async {
        isActive = true
        defer { isActive = false }
        loadKeys()
        Task { await join() }
        refresh(sync: true)
        var round = 0
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            round += 1
            center?.expire()
            // The roster that admits this Watch is sent once: ask again
            // every 8 s while it's missing.
            for b in center?.brokers ?? [] {
                let sync = round % 4 == 0 && !isAdmitted(b)
                Task { await refresh(b, sync: sync) }
            }
        }
    }

    /// The request a notification names, fetched when it isn't here yet.
    func request(_ id: String) async -> OpenRequest? {
        center?.expire()
        for attempt in 0..<40 {
            if let r = find(id) { return r }
            if attempt % 4 == 0 { refresh(sync: attempt == 0) }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    // MARK: Deciding

    /// The presence key once watchOS vouches for the wearer: the passcode
    /// was entered and the Watch hasn't left the wrist since.
    private func presence(_ reason: String) async throws -> EnvelopeSigner? {
        let context = LAContext()
        // The Simulator has no passcode; its keys are software keys.
        #if !targetEnvironment(simulator)
        _ = try await context.evaluatePolicy(.deviceOwnerAuthenticationWithWristDetection, localizedReason: reason)
        #endif
        return center?.keys.presence(with: context)
    }

    func approve(_ r: OpenRequest) async {
        guard r.ask.secret == SecretKind.none else { return }
        await answer(r) { center in
            guard let presence = try await self.presence("Approve") else { return }
            guard self.isWaiting(r.id) else { return } // it may have ended meanwhile
            self.transport?.forgetLastSend()
            try center.approve(r, grant: false, secret: nil, presence: presence)
        }
    }

    func deny(_ r: OpenRequest) async {
        await answer(r) { center in
            self.transport?.forgetLastSend()
            try center.deny(r)
        }
    }

    /// Sends an answer and waits for what the JetKVM makes of it: the relay
    /// takes one also for a JetKVM that is away, or for a request that
    /// another device answered first.
    private func answer(_ r: OpenRequest, _ send: (ApprovalCenter) async throws -> Void) async {
        guard let center, let transport, answers[r.id] != .sending, isWaiting(r.id) else { return }
        answers[r.id] = .sending
        do {
            try await send(center)
            guard let answered = find(r.id)?.answered else { // it ended first
                answers[r.id] = nil
                return
            }
            // `send` ends with the center's send: no other one came between.
            guard await transport.result(of: transport.lastSend) else { throw WireError.invalid("no relay") }
            answers[r.id] = nil
            for _ in 0..<20 where find(r.id)?.state == "pending" {
                refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
            let state = find(r.id)?.state ?? ""
            let counted = answered == DecisionValue.approve ? ["approved", "done"].contains(state) : state == "denied"
            WKInterfaceDevice.current().play(!counted ? .failure : answered == DecisionValue.approve ? .success : .click)
        } catch {
            center.answerNotSent(r)
            answers[r.id] = .failed(error is LAError ? "Not confirmed." : "Not sent. Try again.")
            WKInterfaceDevice.current().play(.failure)
        }
    }

    /// Nobody answered it yet, and its time isn't up. An answered one stays
    /// open until the JetKVM says how it ended, and takes no second answer.
    private func isWaiting(_ id: String) -> Bool {
        center?.expire()
        return center?.requests.first { $0.id == id }?.waits == true
    }

    // MARK: Pairing

    private static let lastCodeKey = "lastPairingCode"

    /// The code the iPhone scanned on the owner's Mac. watchOS hands over
    /// the last one again at every launch; it works once.
    private func take(_ code: String) {
        guard UserDefaults.standard.string(forKey: Self.lastCodeKey) != code else { return }
        self.code = code
        pairingDeclined = false
        if isActive { Task { await join() } }
    }

    /// Enrolls with this Watch's own keys; the owner then admits it on the
    /// Mac. Only with the app open, since signing may ask for the passcode.
    /// A code that didn't get to the relay is tried again next time.
    private func join() async {
        guard let code, let center, !isJoining, !pairingDeclined else { return }
        isJoining = true
        defer {
            isJoining = false
            if let next = self.code, next != code { Task { await join() } } // a newer one came meanwhile
        }
        pairingError = nil
        func done() {
            UserDefaults.standard.set(code, forKey: Self.lastCodeKey)
            if self.code == code { self.code = nil }
        }
        guard let invite = PairingCode.invite(from: code), let url = RelayTransport.url(invite.relay) else { return done() }
        let id = invite.broker.id, relay = RelayHTTP(base: url, brokerID: id)
        do {
            // A removed Watch never gets the roster without it: the relay knows.
            var isApprover = false
            if let known = center.broker(id), isAdmitted(known) {
                do {
                    _ = try await relay.outbox(approver: center.keys.id, transport: center.keys.transport, ack: outboxAck[id] ?? 0)
                    if known.relay == invite.relay { return done() }
                    isApprover = true // at a new relay: the roster comes from there
                } catch where Self.isRefusal(error) {}
            }
            guard let presence = try await presence("Pair with \(invite.name)") else { return }
            center.remove(brokerID: id)
            trouble[id] = nil
            outboxAck[id] = nil
            let box = try center.join(invite, presence: presence)
            if isApprover {
                done()
                return refresh(sync: true)
            }
            try await relay.enroll(box: box, pairing: Pairing.hash(invite.token.data))
            done()
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            if let b = center.broker(id), !isAdmitted(b) { center.remove(brokerID: id) }
            if error is LAError {
                pairingDeclined = true
            } else if error is URLError {
                pairingError = "The relay couldn't be reached. Open BlitzKVM again to retry."
            } else {
                done()
                pairingError = "Pairing failed. Show a new code on your Mac and scan it with your iPhone."
            }
        }
    }

    func retryPairing() {
        pairingDeclined = false
        Task { await join() }
    }

    /// Forgets a JetKVM here; an owner removes the Watch on the Mac.
    func remove(_ broker: PairedBroker) {
        center?.remove(brokerID: broker.id)
        trouble[broker.id] = nil
        outboxAck[broker.id] = nil
        WatchDelegate.registerCategories()
    }
}

extension OpenRequest {
    /// Nobody answered it yet, as far as this Watch knows, itself included.
    var waits: Bool { state == "pending" && answered == nil }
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
