import ApprovalKit
import SwiftUI

/// One request: what, where, who asked, the matching code, and the answer.
/// This view owns the state and the actions; `ReviewLayout` draws them from
/// `ReviewProps`.
struct ReviewView: View {
    let requestID: String
    @Environment(AppModel.self) private var model
    @Environment(ApproverSession.self) private var session
    @EnvironmentObject private var center: ApprovalCenter
    @State private var busy: ReviewProps.Action?
    @State private var error: String?
    @State private var addingPassword = false
    @State private var approvedCount = 0

    private var request: OpenRequest? {
        center.requests.first { $0.id == requestID } ?? center.history.first { $0.id == requestID }
    }

    var body: some View {
        Group {
            if let request {
                ReviewLayout(props: props(request))
            } else if session.isRefreshing {
                ProgressView()
            } else {
                ContentUnavailableView("Request Closed", systemImage: "clock.badge.xmark",
                                       description: Text("It was answered on another device or expired."))
            }
        }
        .navigationTitle("Review")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // When the picture isn't enough: the computer itself.
            if model.remote == nil, let request, let device = model.computers.device(broker: request.brokerID, target: request.ask.target) {
                ToolbarItem(placement: .primaryAction) {
                    Button("Open \(device.name)'s Screen", systemImage: "play.display") { model.open(device) }
                }
            }
        }
        // Polls until the JetKVM said how it ended: an approved unlock is
        // still being typed, and its "done" comes without a push.
        .task(id: request?.awaitsBroker() == true) {
            await session.poll(every: 3) { request?.awaitsBroker() == true }
        }
        .sensoryFeedback(.success, trigger: approvedCount)
        .alert("Couldn't Complete", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $addingPassword) {
            if let r = request {
                PasswordSheet(targetID: r.ask.target,
                              targetName: center.roster(r.brokerID)?.target(r.ask.target)?.name ?? "Unknown computer",
                              kind: r.ask.secret)
                    .environment(session)
            }
        }
    }

    private func props(_ r: OpenRequest) -> ReviewProps {
        let stored = r.ask.secret != SecretKind.none && session.hasPassword(target: r.ask.target, kind: r.ask.secret)
        let c = ApprovalSummary(r, broker: center.broker(r.brokerID), passwordStored: stored, me: session.keys.id)
        let outcome: RequestOutcome? = if !r.isPending {
            RequestOutcome(state: r.state, by: session.approverName(r.by, brokerID: r.brokerID), target: c.targetName)
        } else if let sent = session.sent[r.id], !sent.isSending {
            RequestOutcome(sent: sent, target: c.targetName)
        } else {
            nil
        }
        let screen = center.screens[r.id].flatMap { shot in
            UIImage(data: shot.jpeg).map { ReviewProps.Screen(image: $0, taken: shot.taken) }
        }
        return ReviewProps(
            request: r, content: c, screen: screen, outcome: outcome,
            note: r.isPending ? nil : r.note.flatMap { $0.isEmpty ? nil : $0 },
            busy: busy ?? session.sent[r.id]?.sendingAction,
            // An ask that takes a password fails on the remote Mac without
            // one (blitzkvm-remote's ScreenDriver): approving attaches it,
            // or asks for it first when none is stored.
            approve: { grant in
                if let need = c.password, !need.stored {
                    addingPassword = true
                } else {
                    approve(r, grant: grant, attach: c.password != nil)
                }
            },
            deny: { deny(r) },
            addPassword: { addingPassword = true })
    }

    private func approve(_ r: OpenRequest, grant: Bool, attach: Bool) {
        busy = grant ? .grant : .approve
        Task {
            defer { busy = nil }
            do {
                try await session.approve(r, grant: grant, attachSecret: attach)
                approvedCount += 1
            } catch let e where ErrorText.isCancellation(e) {
            } catch {
                self.error = ErrorText.describe(error)
            }
        }
    }

    private func deny(_ r: OpenRequest) {
        busy = .deny
        Task {
            defer { busy = nil }
            do {
                try await session.deny(r)
            } catch {
                self.error = ErrorText.describe(error)
            }
        }
    }
}

/// Everything the review layout shows and can do. The values are final: the
/// layout decides only how they look.
struct ReviewProps {
    enum Action { case approve, grant, deny }

    /// The JetKVM's picture of the remote screen, taken when the request
    /// came in.
    struct Screen {
        let image: UIImage
        let taken: Date
    }

    let request: OpenRequest
    /// The request as plain values: title, kind, code, chain, evidence…
    let content: ApprovalSummary
    let screen: Screen?
    /// How the request ended, or this iPhone's answer while the remote
    /// computer acts on it; nil while it waits for an answer here.
    let outcome: RequestOutcome?
    /// The JetKVM's note on how it ended ("authorized", a failure's reason).
    let note: String?
    /// The answer being sent (Face ID, then the relay): show progress on
    /// that button and take no other answer meanwhile.
    let busy: Action?
    /// `grant`: approve for 10 minutes (only when `content.canGrant`). An
    /// ask that takes a password gets the stored one; without one, this
    /// opens `addPassword` instead.
    let approve: (_ grant: Bool) -> Void
    let deny: () -> Void
    /// Opens the sheet that stores the password `content.secret` names.
    let addPassword: () -> Void

    /// The request waits for this iPhone's answer.
    var canAnswer: Bool { outcome == nil }
}

private extension SentDecision {
    var isSending: Bool {
        if case .sending = self { true } else { false }
    }

    /// An answer still on its way, also one sent before this view opened:
    /// no second answer may follow it.
    var sendingAction: ReviewProps.Action? {
        if case let .sending(approving) = self { approving ? .approve : .deny } else { nil }
    }
}
