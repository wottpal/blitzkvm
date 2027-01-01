import ApprovalKit
import JetKVMCore
import SwiftUI

/// What the approval panel shows and what its buttons do, apart from where
/// the requests come from (the service, or samples for a design preview).
@MainActor
struct ApprovalPanelContent {
    /// A request that waits for an answer, or whose answer is on its way.
    struct Request: Identifiable {
        let id: String
        let summary: ApprovalSummary
        /// "pending", or "approved" while the JetKVM answers the prompt.
        let state: String
        /// What this Mac answered ("Approved", "Denied"), until the broker
        /// says how it went.
        let answered: String?
        /// The approver that approved it (state "approved").
        let approvedBy: String?
        /// The remote screen when the request came in, once it has arrived.
        let screen: Screen?
        var waitsForAnswer: Bool { state == "pending" && answered == nil }
    }

    struct Screen {
        let jpeg: Data
        let taken: Date
    }

    /// A request that ended a moment ago.
    struct Ended: Identifiable {
        let id: String
        let summary: ApprovalSummary
        let outcome: ApprovalOutcome
    }

    /// Oldest first.
    var open: [Request]
    var ended: [Ended]
    /// Approves with Touch ID (or the Mac's password). `typed` is the
    /// password for the JetKVM to type when none is stored, `remember`
    /// whether to store it. Throws what to show; a cancelled Touch ID
    /// prompt throws an error `ApprovalService.isCancellation` knows.
    var approve: (_ id: String, _ grant: Bool, _ typed: String?, _ remember: Bool) async throws -> Void
    var deny: (_ id: String) throws -> Void

    /// The `n` open requests that have room, in their order: answered ones
    /// that wait for the JetKVM never keep out one that waits for an answer.
    static func shown(_ open: [Request], _ n: Int) -> [Request] {
        let keep = Set((open.filter(\.waitsForAnswer) + open.filter { !$0.waitsForAnswer }).prefix(n).map(\.id))
        return open.filter { keep.contains($0.id) }
    }
}

extension ApprovalPanelContent {
    init(service: ApprovalService, center: ApprovalCenter) {
        let requests = center.requests.sorted { $0.received < $1.received }
        open = requests.map { r in
            Request(id: r.id, summary: service.summary(r), state: r.state, answered: service.answered[r.id],
                    approvedBy: service.approverName(r.by, brokerID: r.brokerID), screen: center.screens[r.id].map { Screen(jpeg: $0.jpeg, taken: $0.taken) })
        }
        ended = service.ended.map(\.request).filter { r in !requests.contains { $0.id == r.id } }.map { r in
            Ended(id: r.id, summary: service.summary(r),
                  outcome: ApprovalOutcome(state: r.state, byName: service.approverName(r.by, brokerID: r.brokerID),
                                           byMe: r.by == service.keys?.id, note: r.note))
        }
        approve = { [weak service, weak center] id, grant, typed, remember in
            guard let service, let r = center?.requests.first(where: { $0.id == id }) else { return }
            try await service.approve(r, grant: grant, typed: typed, remember: remember)
        }
        deny = { [weak service, weak center] id in
            guard let service, let r = center?.requests.first(where: { $0.id == id }) else { return }
            try service.deny(r)
        }
    }
}

/// Briefly after the cards change, buttons take no click: a card that just
/// moved under the pointer isn't approved by a click meant for another.
/// Disable the answer buttons while `isSettling`.
struct ClickSettle: ViewModifier {
    /// Changes whenever a card appears, leaves or changes its height.
    let key: [String]
    @Binding var isSettling: Bool
    @State private var changes = 0

    func body(content: Content) -> some View {
        content.onChange(of: key) {
            changes += 1
            let change = changes
            isSettling = true
            Task {
                try? await Task.sleep(for: .milliseconds(700))
                if change == changes { isSettling = false }
            }
        }
    }
}

extension ApprovalPanelContent {
    /// The key for `ClickSettle`: the shown requests, and whether each has
    /// its picture of the screen (it moves the cards below it).
    func settleKey(shown: Int) -> [String] {
        Self.shown(open, shown).map { $0.id + ($0.screen == nil ? "" : "+") + $0.state + ($0.answered ?? "") }
    }
}
