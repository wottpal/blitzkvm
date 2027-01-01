import ApprovalKit
import Foundation
import UserNotifications

/// What the relay's push carries: `{"bka":{"b":<broker id>,"x":<box b64>}}`;
/// `x` is missing when the box didn't fit (the app fetches its outbox).
struct ApprovalPush: Equatable {
    let brokerID: String
    let box: Data?

    init?(userInfo: [AnyHashable: Any]) {
        guard let bka = userInfo["bka"] as? [String: Any], let b = bka["b"] as? String, !b.isEmpty else { return nil }
        brokerID = b
        box = (bka["x"] as? String).flatMap(B64.decode)
    }
}

/// A pushed box, opened and checked against the paired broker's roster.
enum PushedMessage {
    /// `repeats`: how often the broker pushed it again (0: the first time).
    case request(VerifiedRequest, broker: PairedBroker, roster: Roster, repeats: Int)
    /// A request left pending: answered (here, elsewhere, at the computer),
    /// expired or withdrawn. Its notifications make room for a quiet one.
    case ended(requestID: String, state: String, by: String?, withdrawn: Bool, broker: PairedBroker, roster: Roster)
    /// A device asked to pair (owners only).
    case enrolling(name: String, broker: PairedBroker)

    private struct Message: Decodable {
        let op: String
        let request: Envelope?
        let enroll: Envelope?
        let `repeat`: Int?
        let id: String?
        let state: String?
        let by: String?
        let note: String?
    }

    /// Opens a push's box with the approver's seal key. Nil for anything
    /// that doesn't open, isn't from a paired broker or doesn't verify.
    init?(_ push: ApprovalPush, seal: SealKey, brokers: [PairedBroker], now: Int64) {
        guard let box = push.box, let broker = brokers.first(where: { $0.id == push.brokerID }),
              let roster = broker.decodedRoster, let data = try? seal.open(box),
              let m = try? Wire.decoder.decode(Message.self, from: data) else { return nil }
        switch m.op {
        case "request":
            guard let env = m.request, let verified = try? VerifiedRequest(env, roster: roster, now: now) else { return nil }
            self = .request(verified, broker: broker, roster: roster, repeats: max(0, m.repeat ?? 0))
        case "status":
            // Its box is sealed to this iPhone by the broker: as good as the
            // broker's word, which is all a status ever is.
            guard let id = m.id, id.count == 32, Data(hex: id) != nil, let state = m.state, state != "pending" else { return nil }
            // A disconnect carries a note. Never display arbitrary text from it.
            let withdrawn = state == "cancelled" && (m.note ?? "").isEmpty
            self = .ended(requestID: id, state: state, by: m.by, withdrawn: withdrawn, broker: broker, roster: roster)
        case "enrolling":
            // Self-signed by the new device's presence key, as the center checks it.
            guard let env = m.enroll, let peek = try? env.peek(Enroll.self),
                  let e = try? env.open(Enroll.self, type: "enroll", key: peek.approver.presence.data) else { return nil }
            self = .enrolling(name: e.approver.name, broker: broker)
        default:
            return nil
        }
    }
}

/// The text of an approval notification. Never carries a secret: asks
/// don't contain any, and stored passwords never leave the vault here.
struct NotificationText: Equatable {
    var title: String
    var body: String
    var thread: String
    var requestID: String?
    /// A repeat of a request (the first push is 0).
    var repeats = 0
    /// The request ended: no sound, no actions.
    var ended = false
    /// Nothing to tell: the request was withdrawn on the computer (answered
    /// or closed there, so the person at it knows). The extension clears the
    /// request's notifications and shows none where it may filter.
    var hidden = false
    /// Needs no password, so the Watch may approve it from the notification.
    var approvable = false
    /// For the Watch, which shows the whole request: its detail, the
    /// processes it came through, and code nobody vouches for.
    var extras: [String: String] = [:]

    init(title: String, body: String, thread: String, requestID: String?, repeats: Int = 0, ended: Bool = false) {
        self.title = title; self.body = body; self.thread = thread; self.requestID = requestID
        self.repeats = repeats; self.ended = ended
    }

    /// "<target>: <ask title>" / "Code <code> · <kind>".
    init(request: VerifiedRequest, roster: Roster, brokerID: String) {
        let target = roster.target(request.ask.target)?.name ?? "Computer"
        self.init(title: "\(target): \(request.ask.title)", body: "Code \(request.code) · \(ApprovalSummary.kindName(request.ask.kind))",
                  thread: brokerID, requestID: request.id)
        let s = ApprovalSummary(ask: request.ask, code: request.code, roster: roster, brokerName: "", passwordStored: false)
        approvable = s.password == nil
        extras[AppConfig.detailKey] = s.detail
        if !s.chain.isEmpty { extras[AppConfig.chainKey] = s.chain.map(\.name).joined(separator: " ← ") }
        let flagged = s.chain.filter(\.flagged).map { "\($0.name): \($0.signer ?? "")" }
        if !flagged.isEmpty { extras[AppConfig.warningKey] = flagged.joined(separator: "\n") }
    }

    /// The userInfo keys only the extension sets, from a request it checked.
    private static let checkedKeys = [AppConfig.requestKey, AppConfig.detailKey, AppConfig.chainKey, AppConfig.warningKey]

    /// Takes out what a push brought under those keys: the relay writes the
    /// push, and isn't trusted with what a request says.
    static func strip(_ content: UNMutableNotificationContent) {
        for key in checkedKeys { content.userInfo[key] = nil }
    }

    /// Whether a notification showed exactly this. The relay can send one
    /// the extension never sees, with a text of its own and a real request's
    /// id: an answer to that isn't an answer to this request.
    func isShown(by content: UNNotificationContent) -> Bool {
        var expected = extras
        expected[AppConfig.requestKey] = requestID
        return content.title == title && content.subtitle.isEmpty && content.body == body
            && Self.checkedKeys.allSatisfy { content.userInfo[$0] as? String == expected[$0] && (content.userInfo[$0] == nil) == (expected[$0] == nil) }
    }

    init(_ message: PushedMessage) {
        switch message {
        case let .request(verified, broker, roster, repeats):
            self.init(request: verified, roster: roster, brokerID: broker.id)
            self.repeats = repeats
        case let .ended(id, state, by, withdrawn, broker, roster):
            self.init(title: broker.name, body: Self.outcome(state, by: by.flatMap { roster.approver($0)?.name }, withdrawn: withdrawn),
                      thread: broker.id, requestID: id, ended: true)
            hidden = withdrawn
        case let .enrolling(name, broker):
            self.init(title: broker.name, body: "“\(name)” asks to pair. Admit it in BlitzKVM on the Mac that showed the pairing code.", thread: broker.id, requestID: nil)
        }
    }

    /// "Approved on Alex's MacBook Pro", "Expired", …
    static func outcome(_ state: String, by name: String?, withdrawn: Bool) -> String {
        let on = name.map { " on \($0)" } ?? ""
        switch state {
        case "approved", "done": return "Approved\(on)."
        case "denied": return "Denied\(on)."
        case "expired": return "Expired: nobody answered in time."
        case "failed": return "The action failed on the remote computer."
        case "cancelled": return withdrawn ? "Withdrawn: answered or closed on the computer." : "Cancelled because the computer disconnected."
        default: return "Ended without an answer."
        }
    }
}
