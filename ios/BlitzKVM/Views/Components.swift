import ApprovalKit
import SwiftUI

/// A kind's symbol on a tinted rounded square.
struct KindIcon: View {
    let kind: String
    var size: CGFloat = 36

    var body: some View {
        Image(systemName: ApprovalSummary.symbol(kind))
            .font(.system(size: size * 0.46, weight: .medium))
            .foregroundStyle(.tint)
            .frame(width: size, height: size)
            .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// "0:42 left", ticking; "Expired" at the end.
struct TimeLeft: View {
    /// Unix seconds, as an ask keeps them.
    let expires: Int64

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = Int64((Double(expires) - context.date.timeIntervalSince1970).rounded(.up))
            Text(seconds > 0 ? "\(ApprovalSummary.timeLeft(seconds)) left" : "Expired")
                .monospacedDigit()
                .foregroundStyle(seconds > 0 && seconds <= 15 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
        }
    }
}

/// A row that explains a state: development keys, no relay, waiting.
struct NoticeRow: View {
    let symbol: String
    let tint: Color
    let title: String
    let text: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(text).font(.footnote).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }
}

struct OwnerBadge: View {
    var body: some View {
        Text("Owner")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(.tint)
            .background(.tint.opacity(0.12), in: Capsule())
    }
}

/// How a request ended, or where it stands.
struct RequestOutcome {
    let title: String
    let symbol: String
    let tint: Color

    init(state: String, by: String?, target: String) {
        let suffix = by.map { " by \($0)" } ?? ""
        switch state {
        case "approved":
            self.init("Approved\(suffix)", "checkmark.circle.fill", .green)
        case "denied":
            self.init("Denied\(suffix)", "xmark.circle.fill", .red)
        case "done":
            self.init("Done on \(target)", "checkmark.circle.fill", .green)
        case "failed":
            self.init("Failed on \(target)", "exclamationmark.triangle.fill", .orange)
        case "expired":
            self.init("Expired", "clock.badge.xmark", .secondary)
        case "cancelled":
            self.init("Cancelled on \(target)", "minus.circle.fill", .secondary)
        case "unconfirmed":
            self.init("Answer not confirmed", "questionmark.circle.fill", .orange)
        default:
            self.init("Waiting for an answer", "clock", .secondary)
        }
    }

    init(sent: SentDecision, target: String) {
        switch sent {
        case .sending: self.init("Sending…", "arrow.up.circle", .secondary)
        case .approved(let grant): self.init(grant ? "Approved for 10 minutes · waiting for \(target)" : "Approved · waiting for \(target)",
                                             "checkmark.circle", .green)
        case .denied: self.init("Denied", "xmark.circle", .red)
        }
    }

    private init(_ title: String, _ symbol: String, _ tint: Color) {
        self.title = title; self.symbol = symbol; self.tint = tint
    }

    var label: some View {
        Label(title, systemImage: symbol).foregroundStyle(tint)
    }
}

extension OpenRequest {
    var isPending: Bool { state == "pending" }
    /// Nobody answered it yet, as far as this iPhone knows, itself included.
    var needsAnswer: Bool { isPending && answered == nil }
}

/// Where the unlock this iPhone asked for stands, under the computers.
enum UnlockNote {
    /// `request` is nil until the computer raises one (it doesn't when its
    /// screen isn't locked).
    static func text(_ request: OpenRequest?, sent: SentDecision?, target: String) -> String {
        guard let request else { return "Asked \(target) to unlock. If its screen is locked, a request comes up to approve." }
        let note = request.note.flatMap { $0.isEmpty ? nil : $0 }
        switch request.state {
        // Sent isn't taken yet: another approver may have been faster.
        case "pending":
            switch sent {
            case nil: return "\(target) is locked. Approve its request to unlock it."
            case .sending?: return "Sending your answer…"
            case .approved?, .denied?: return "Answer sent. Waiting for the JetKVM…"
            }
        case "approved": return "Approved. " + (note ?? "The JetKVM unlocks \(target)…")
        case "denied": return "Denied. \(target) stays locked."
        case "done": return "\(target) is unlocked."
        case "failed": return "\(target) didn't unlock" + (note.map { ": \($0)" } ?? ".")
        case "unconfirmed": return note ?? "The JetKVM didn't confirm your answer."
        case "expired": return "The request to unlock \(target) expired."
        default: return "The request to unlock \(target) was withdrawn" + (note.map { ": \($0)" } ?? ".")
        }
    }
}
