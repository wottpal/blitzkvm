import CoreGraphics
import Foundation

/// What an approver shows for a request, on the Mac and the iPhone alike:
/// plain values, so the rules (a grant only when grantable, a password only
/// when the ask takes one) are testable without views.
public struct ApprovalSummary: Equatable {
    public struct ProcessLine: Equatable, Identifiable {
        public let id: Int
        public let name: String
        public let pid: Int
        public let path: String?
        /// The arguments, joined and shortened.
        public let arguments: String?
        public let signer: String?
        /// Signed by Apple or a Developer ID; ad hoc and unsigned code is flagged.
        public let trusted: Bool

        /// A signature to warn about (ad hoc, unsigned, unknown kinds); a
        /// process the remote Mac named no signer for isn't flagged.
        public var flagged: Bool { signer != nil && !trusted }
    }

    public struct Fact: Equatable, Identifiable {
        public var id: String { label }
        public let label: String
        public let value: String

        public init(label: String, value: String) { self.label = label; self.value = value }
    }

    /// The password the JetKVM types for this ask, and whether one is stored.
    public struct Password: Equatable {
        public let kind: String
        public let name: String
        public let stored: Bool

        public init(kind: String, name: String, stored: Bool) { self.kind = kind; self.name = name; self.stored = stored }
    }

    public let title: String
    public let detail: String?
    public let kind: String
    public let kindName: String
    public let symbol: String
    public let targetName: String
    public let brokerName: String
    public let code: String
    /// What to compare the code with, or what approving does.
    public let codeHint: String
    /// "alex (uid 501) · ttys003"
    public let requester: String?
    public let chain: [ProcessLine]
    public let evidence: [Fact]
    public let canGrant: Bool
    public let password: Password?
    public let expires: Int64
    /// Unlock asks: the approver that asked for it ("this Mac", "this
    /// iPhone"), and whether that was another device.
    public let requestedBy: String?
    public let requestedElsewhere: Bool
    /// The prompt's window on the remote screen and that display's size, in
    /// points from the top left, where the remote computer measured them.
    public let promptWindow: CGRect?
    public let display: CGSize?
    /// The label of the fact that says the same in words.
    public static let dialogFact = "Dialog"

    /// `me` is this device's approver id.
    public init(ask: Ask, code: String, roster: Roster?, brokerName: String, passwordStored: Bool, me: String? = nil) {
        title = ask.title
        detail = ask.detail.flatMap { $0.isEmpty ? nil : $0 }
        kind = ask.kind
        kindName = Self.kindName(ask.kind)
        symbol = Self.symbol(ask.kind)
        targetName = roster?.target(ask.target)?.name ?? "Unknown computer"
        self.brokerName = brokerName
        self.code = code
        codeHint = Kind.isTyping(ask.kind)
            ? "Approving lets the JetKVM answer the prompt on \(targetName)."
            : "Check that the remote computer shows code \(code)."
        canGrant = ask.isGrantable
        password = ask.secret == SecretKind.none ? nil
            : Password(kind: ask.secret, name: Self.passwordName(ask.secret), stored: passwordStored)
        expires = ask.expires
        if let id = ask.requestedBy {
            requestedBy = id == me ? Self.thisDevice : roster?.approver(id)?.name ?? "an approver no longer listed"
            requestedElsewhere = id != me
        } else {
            requestedBy = nil
            requestedElsewhere = false
        }

        if let r = ask.requester {
            var who = "\(r.user) (uid \(r.uid))"
            if let tty = r.tty, !tty.isEmpty { who += " · \(tty)" }
            requester = who
            chain = r.chain.prefix(8).enumerated().map { i, p in
                let signer = p.signer.map(Self.signer)
                return ProcessLine(id: i, name: p.name, pid: p.pid, path: p.path, arguments: p.args.flatMap(Self.abbreviate),
                                   signer: signer?.label, trusted: signer?.trusted ?? false)
            }
        } else {
            requester = nil
            chain = []
        }

        var facts: [Fact] = []
        if let e = ask.evidence {
            facts.append(Fact(label: "Screen", value: e.locked ? "Locked" : "Unlocked"))
            if let s = e.secureInput {
                facts.append(Fact(label: "Secure input", value: s.team.map { "\(s.bundle) (\($0))" } ?? s.bundle))
            }
            if let w = e.window {
                let n = Self.number
                var place = "\(n(w.w)) × \(n(w.h)) at \(n(w.x)), \(n(w.y))"
                if let d = e.display { place += " of \(n(d.w)) × \(n(d.h))" }
                facts.append(Fact(label: Self.dialogFact, value: place))
            }
        }
        evidence = facts
        // Whole numbers only: a coordinate no screen has stays out (as in `number`).
        let sane: (Double) -> Bool = { $0.isFinite && abs($0) < 1_000_000 }
        promptWindow = ask.evidence?.window.flatMap { w in
            [w.x, w.y, w.w, w.h].allSatisfy(sane) && w.w > 0 && w.h > 0 ? CGRect(x: w.x, y: w.y, width: w.w, height: w.h) : nil
        }
        display = ask.evidence?.display.flatMap { d in
            sane(d.w) && sane(d.h) && d.w > 0 && d.h > 0 ? CGSize(width: d.w, height: d.h) : nil
        }
    }

    public init(_ request: OpenRequest, broker: PairedBroker?, passwordStored: Bool, me: String? = nil) {
        self.init(ask: request.ask, code: request.verified.code, roster: broker?.decodedRoster,
                  brokerName: broker?.name ?? "JetKVM", passwordStored: passwordStored, me: me)
    }

    /// How an approver names itself.
    #if os(iOS)
    public static let thisDevice = "this iPhone"
    #elseif os(watchOS)
    public static let thisDevice = "this Watch"
    #else
    public static let thisDevice = "this Mac"
    #endif

    /// A screen coordinate from the ask, whole; "?" for one no screen has
    /// (Int(_:) would trap on it).
    static func number(_ value: Double) -> String {
        value.isFinite && abs(value) < 1_000_000 ? String(Int(value)) : "?"
    }

    /// What approving does, as the question the answers answer ("Run this
    /// with sudo on Mac mini?").
    public var question: String {
        switch kind {
        case Kind.sudo: "Run this with sudo on \(targetName)?"
        case Kind.confirm: "Confirm this on \(targetName)?"
        case Kind.onePassword: "Authorize 1Password on \(targetName)?"
        case Kind.securityAgent:
            password.map { "Type your \($0.name) on \(targetName)?" } ?? "Answer the password dialog on \(targetName)?"
        case Kind.unlock: "Unlock \(targetName)?"
        default: "Approve this on \(targetName)?"
        }
    }

    /// The prompt's window in a picture of the remote screen, in the
    /// picture's coordinates from the top left: only where the remote
    /// computer measured it, the picture has the shape of the display it
    /// measured on, and enough of the window is in it.
    public func promptRect(in picture: CGSize) -> CGRect? {
        guard let window = promptWindow, let display, window.width >= 20, window.height >= 20, picture.height > 0,
              abs(picture.width / picture.height - display.width / display.height) < 0.03 else { return nil }
        let k = picture.width / display.width
        let rect = CGRect(x: window.minX * k, y: window.minY * k, width: window.width * k, height: window.height * k)
            .intersection(CGRect(origin: .zero, size: picture))
        return rect.isNull || rect.width < 20 || rect.height < 20 ? nil : rect
    }

    /// The notification: "Mac mini: sudo shutdown -r now", "Code 47".
    public var notificationTitle: String { "\(targetName): \(title)" }
    public var notificationBody: String { "Code \(code)" }

    /// The reason in the Touch ID dialog ("BlitzKVM is trying to …"), with
    /// the code to compare where there is one (a cut title ends in "…").
    public var authenticationReason: String {
        let short = title.count > 60 ? title.prefix(59) + "…" : Substring(title)
        return Kind.isTyping(kind) ? "approve “\(short)” on \(targetName)" : "approve “\(short)” (code \(code)) on \(targetName)"
    }

    /// Arguments on one line, at most `limit` characters.
    public static func abbreviate(_ args: [String]) -> String? {
        let limit = 160
        let line = args.map { arg in
            let flat = arg.replacingOccurrences(of: "\n", with: " ")
            return flat.contains(" ") || flat.isEmpty ? "\"\(flat)\"" : flat
        }.joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }

    /// "0:42"
    public static func timeLeft(_ seconds: Int64) -> String {
        let s = max(0, seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    public static func kindName(_ kind: String) -> String {
        switch kind {
        case Kind.sudo: "sudo"
        case Kind.confirm: "Confirmation"
        case Kind.onePassword: "1Password"
        case Kind.securityAgent: "Password dialog"
        case Kind.unlock: "Unlock screen"
        default: kind
        }
    }

    public static func symbol(_ kind: String) -> String {
        switch kind {
        case Kind.sudo: "apple.terminal"
        case Kind.confirm: "checkmark.shield"
        case Kind.onePassword: "key.horizontal"
        case Kind.securityAgent: "lock.shield"
        case Kind.unlock: "lock.open"
        default: "questionmark.circle"
        }
    }

    /// "Mac password", "1Password password".
    public static func passwordName(_ secret: String) -> String {
        switch secret {
        case SecretKind.mac: "Mac password"
        case SecretKind.onePassword: "1Password password"
        default: secret
        }
    }

    /// The passwords a target can have stored, in display order.
    public static let passwordKinds = [SecretKind.mac, SecretKind.onePassword]

    static func signer(_ raw: String) -> (label: String, trusted: Bool) {
        switch raw {
        case "apple": return ("Apple", true)
        case "adhoc": return ("Ad hoc signed", false)
        case "unsigned": return ("Unsigned", false)
        default:
            if raw.hasPrefix("developer:") { return ("Developer ID \(raw.dropFirst("developer:".count))", true) }
            return (raw, false)
        }
    }
}
