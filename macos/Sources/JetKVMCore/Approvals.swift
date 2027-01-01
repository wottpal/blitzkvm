import ApprovalKit
import CoreImage
import Foundation

// Remote approvals (approval/PROTOCOL.md, BlitzKVM firmware D20): what the
// app decides without a window server. ApprovalKit holds the protocol; the
// app (ApprovalService.swift) owns the channels, the panel and Touch ID.

// MARK: Routes

/// Which channel carries a box to a broker.
public enum ApprovalRoute: String, Equatable, Sendable {
    /// The WebSocket to the JetKVM itself.
    case direct
    /// The relay's WebSocket.
    case relay
}

/// Boxes for a broker whose channels are both down: sent when one connects,
/// dropped after 30 s (a request expires anyway, and the broker refuses a
/// decision whose clock is off by a minute).
public struct ApprovalOutbox {
    public static let maxAge: TimeInterval = 30
    private var queued: [String: [(box: Data, at: TimeInterval)]] = [:]

    public init() {}

    /// The direct channel when it is connected, else the relay's, else
    /// none (hold the box).
    public static func route(directConnected: Bool, relayConnected: Bool) -> ApprovalRoute? {
        directConnected ? .direct : relayConnected ? .relay : nil
    }

    public mutating func hold(_ box: Data, for broker: String, at now: TimeInterval) {
        prune(at: now)
        queued[broker, default: []].append((box, now))
    }

    /// The boxes still fresh for `broker`, oldest first; they leave the queue.
    public mutating func take(for broker: String, at now: TimeInterval) -> [Data] {
        prune(at: now)
        return queued.removeValue(forKey: broker)?.map(\.box) ?? []
    }

    public mutating func prune(at now: TimeInterval) {
        for (broker, boxes) in queued {
            let fresh = boxes.filter { now - $0.at < Self.maxAge }
            queued[broker] = fresh.isEmpty ? nil : fresh
        }
    }

    public func count(for broker: String) -> Int { queued[broker]?.count ?? 0 }
}

public enum ApprovalAddress {
    /// The JetKVM's base URL for a device address, as a broker's `direct`
    /// keeps it: "192.168.1.40" → "http://192.168.1.40",
    /// "https://kvm.example:8443/" → "https://kvm.example:8443".
    public static func base(_ address: String) -> String? {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let withScheme = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard var c = URLComponents(string: withScheme), let host = c.host, !host.isEmpty,
              c.scheme == "http" || c.scheme == "https" else { return nil }
        c.path = ""
        c.query = nil
        c.fragment = nil
        return c.string
    }

    /// A relay URL the user typed: https with a host, without a trailing
    /// slash (http only on this Mac, for a relay in development); nil for
    /// anything else.
    public static func relay(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed), let host = c.host, !host.isEmpty, c.query == nil,
              c.scheme == "https" || (c.scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host))
        else { return nil }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }
}

// MARK: Requests

/// How a request ended, as the panel says it.
public struct ApprovalOutcome: Equatable {
    public let title: String
    public let detail: String?
    /// The JetKVM could not answer the prompt.
    public let failed: Bool

    /// `byName` is the deciding approver's name, `byMe` whether that is this Mac.
    public init(state: String, byName: String?, byMe: Bool, note: String?) {
        let word: String
        switch state {
        case "approved": word = "Approved"
        case "denied": word = "Denied"
        case "done": word = "Done"
        case "failed": word = "Failed"
        case "expired": word = "Expired"
        case "cancelled": word = "Cancelled on the remote computer"
        case "unconfirmed": word = "Not confirmed"
        default: word = state.capitalized
        }
        failed = state == "failed"
        let note = note.flatMap { $0.isEmpty ? nil : $0 }
        if let byName, !byMe, state == "approved" || state == "denied" || state == "done" || state == "failed" {
            title = "Handled on \(byName)"
            detail = [word, note].compactMap { $0 }.joined(separator: ": ")
        } else {
            title = word
            detail = note
        }
    }
}

// MARK: JetKVM Setup

/// getApprovalsState's answer (approval/broker State).
public struct DeviceApprovals: Decodable, Equatable {
    public struct ApproverState: Decodable, Equatable {
        public var id: String
        public var name: String
        public var platform: String
        public var owner: Bool
        public var direct: Bool?

        public init(id: String, name: String, platform: String, owner: Bool, direct: Bool? = nil) {
            self.id = id; self.name = name; self.platform = platform; self.owner = owner; self.direct = direct
        }
    }

    public var enabled: Bool
    public var broker: BrokerInfo
    public var seq: UInt64?
    public var relay: String?
    public var relayConnected: Bool?
    /// The connected daemon's target id.
    public var target: String?
    public var approvers: [ApproverState]?
    public var pending: Int?

    public init(enabled: Bool, broker: BrokerInfo, seq: UInt64? = nil, relay: String? = nil, relayConnected: Bool? = nil,
                target: String? = nil, approvers: [ApproverState]? = nil, pending: Int? = nil) {
        self.enabled = enabled; self.broker = broker; self.seq = seq; self.relay = relay
        self.relayConnected = relayConnected; self.target = target; self.approvers = approvers; self.pending = pending
    }
}

/// One approver as the setup sheet and Settings list it.
public struct ApproverLine: Equatable, Identifiable {
    public let id: String
    public let name: String
    public let platform: String
    public let owner: Bool
    public let isMe: Bool

    public init(id: String, name: String, platform: String, owner: Bool, isMe: Bool) {
        self.id = id; self.name = name; self.platform = platform; self.owner = owner; self.isMe = isMe
    }

    public var symbol: String { platform == "ios" ? "iphone" : "laptopcomputer" }

    /// A key id in groups of four ("1a2b 3c4d …"), as the iPhone shows its own.
    public static func grouped(_ id: String) -> String {
        stride(from: 0, to: id.count, by: 4).map { i in
            let start = id.index(id.startIndex, offsetBy: i)
            return String(id[start..<(id.index(start, offsetBy: 4, limitedBy: id.endIndex) ?? id.endIndex)])
        }.joined(separator: " ")
    }

    public static func lines(_ roster: Roster, me: String) -> [ApproverLine] {
        roster.approvers.map {
            ApproverLine(id: $0.id, name: $0.name, platform: $0.platform, owner: roster.isOwner($0.id), isMe: $0.id == me)
        }
    }

    /// "This Mac, Alex's iPhone"
    public static func names(_ lines: [ApproverLine]) -> String {
        lines.map { $0.isMe ? "This Mac" : $0.name }.joined(separator: ", ")
    }
}

/// The Approvals row of JetKVM Setup.
public enum ApprovalsSetupState: Equatable {
    /// Off, and clipboard sync isn't set up: approvals use its USB link and
    /// its login on the remote Mac.
    case needsClipboardSync
    /// Off: this Mac can turn it on and become its owner.
    case off
    /// On under a roster this Mac doesn't own (another owner set it up, or
    /// this Mac forgot it): it can turn it off.
    case managedElsewhere(approvers: [ApproverLine], paired: Bool)
    /// On, with this Mac an owner.
    case on(On)

    public struct On: Equatable {
        public var brokerID: String
        public var approvers: [ApproverLine]
        /// The remote side, once installed: the roster's target.
        public var target: Target?
        /// Its daemon is connected to the JetKVM.
        public var connected: Bool
        /// Installing needs clipboard sync's login.
        public var canInstall: Bool
    }

    /// From what the JetKVM says and what this Mac holds: `roster` is this
    /// Mac's copy for the device's broker, nil when it isn't paired.
    public static func evaluate(device: DeviceApprovals, hasClipboardSync: Bool, roster: Roster?, me: String) -> ApprovalsSetupState {
        guard device.enabled else { return hasClipboardSync ? .off : .needsClipboardSync }
        guard let roster, roster.broker.id == device.broker.id, roster.isOwner(me) else {
            let approvers = roster.map { ApproverLine.lines($0, me: me) }
                ?? (device.approvers ?? []).map { ApproverLine(id: $0.id, name: $0.name, platform: $0.platform, owner: $0.owner, isMe: $0.id == me) }
            return .managedElsewhere(approvers: approvers, paired: roster != nil)
        }
        let target = roster.targets.first
        return .on(On(brokerID: roster.broker.id, approvers: ApproverLine.lines(roster, me: me), target: target,
                      connected: target != nil && device.target == target?.id, canInstall: hasClipboardSync))
    }
}

// MARK: Pairing

/// QR codes for pairing invites.
public enum QRCode {
    /// The code as an image, one pixel per module (scale it without
    /// interpolation), or `scale` pixels per module.
    public static func image(_ string: String, scale: Int = 1) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard var image = filter.outputImage else { return nil }
        if scale > 1 {
            image = image.samplingNearest().transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent.integral)
    }

    /// Reads a QR code back (tests).
    public static func read(_ image: CGImage) -> String? {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return (detector?.features(in: CIImage(cgImage: image)).first as? CIQRCodeFeature)?.messageString
    }
}

public extension JSONValue {
    /// Any Encodable as a JSON value (an envelope as an RPC parameter).
    init(encoding value: some Encodable) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: Wire.encoder.encode(value))
    }
}
