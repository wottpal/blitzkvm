import ApprovalKit
import SwiftUI

/// The open requests; a single one opens by itself.
struct RequestsView: View {
    @ObservedObject var center: ApprovalCenter
    @Environment(WatchModel.self) private var model
    private var waiting: [OpenRequest] { center.requests.filter(\.waits) }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            Group {
                if center.brokers.isEmpty {
                    empty("Not Paired", "applewatch.radiowaves.left.and.right",
                          model.pairingError ?? "On your iPhone, open BlitzKVM › Settings › Approvals and choose Add Apple Watch.")
                } else if !center.brokers.contains(where: model.isAdmitted) {
                    joining
                } else if waiting.isEmpty {
                    empty("All Clear", "checkmark.shield", "Requests from your computers show here.")
                } else {
                    List(waiting) { r in
                        NavigationLink(value: r.id) { row(r) }
                    }
                }
            }
            .navigationTitle("Requests")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink { WatchSettingsView() } label: { Label("Settings", systemImage: "gear") }
                }
            }
            .navigationDestination(for: String.self) { ReviewView(center: center, id: $0) }
        }
        .onChange(of: waiting.map(\.id), initial: true) { old, ids in
            if model.path.isEmpty, ids.count == 1, old != ids || old.count == 1 { model.path = ids }
        }
    }

    private func empty(_ title: String, _ symbol: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text))
    }

    private var joining: some View {
        ScrollView {
            VStack(spacing: 6) {
                ProgressView()
                Text("Add this Watch on your Mac").font(.headline).multilineTextAlignment(.center)
                Text("Compare the ID:").font(.footnote).foregroundStyle(.secondary)
                Text(grouped(center.keys.id)).font(.footnote.monospaced()).multilineTextAlignment(.center)
            }
        }
    }

    private func grouped(_ id: String) -> String {
        stride(from: 0, to: id.count, by: 4).map { String(id.dropFirst($0).prefix(4)) }.joined(separator: " ")
    }

    private func row(_ r: OpenRequest) -> some View {
        let s = ApprovalSummary(r, broker: center.broker(r.brokerID), passwordStored: false, me: center.keys.id)
        return VStack(alignment: .leading, spacing: 2) {
            Label(s.targetName, systemImage: s.symbol).font(.footnote).foregroundStyle(.secondary)
            Text(s.title).font(.headline).lineLimit(2)
        }
    }
}

struct WatchSettingsView: View {
    @AppStorage(WatchModel.readsToEndKey) private var readsToEnd = false

    var body: some View {
        Form {
            Section {
                Toggle("Read to the End First", isOn: $readsToEnd)
                    .onChange(of: readsToEnd) { WatchDelegate.registerCategories() }
            } footer: {
                Text("Approve works only after you scrolled through the whole request, and no longer in notifications.")
            }
        }
        .navigationTitle("Settings")
    }
}

/// One request: what is asked, by what, the code to compare, and the two
/// answers, always in reach.
struct ReviewView: View {
    @ObservedObject var center: ApprovalCenter
    let id: String
    @Environment(WatchModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var reachedEnd = false
    @AppStorage(WatchModel.readsToEndKey) private var readsToEnd = false
    private var seen: Bool { reachedEnd || !readsToEnd }

    var body: some View {
        let open = center.requests.first { $0.id == id }
        let r = open ?? center.history.first { $0.id == id }
        Group {
            if let r {
                if open?.waits == true, model.answers[id] == nil || isFailed { review(r) } else { outcome(r) }
            } else {
                ContentUnavailableView("Gone", systemImage: "clock.badge.xmark", description: Text("This request ended."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var isFailed: Bool { if case .failed = model.answers[id] { true } else { false } }

    private func review(_ r: OpenRequest) -> some View {
        let s = ApprovalSummary(r, broker: center.broker(r.brokerID), passwordStored: false, me: center.keys.id)
        let needsPhone = s.password != nil
        return ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if case let .failed(why) = model.answers[id] {
                    Label(why, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                }
                Text(s.question).font(.footnote).foregroundStyle(.secondary)
                Text(s.title)
                    .font(s.kind == Kind.sudo ? .body.monospaced() : .headline)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = s.detail { Text(detail).font(.footnote) }
                if !s.chain.isEmpty {
                    Text(s.chain.map(\.name).joined(separator: " ← ")).font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(s.chain.filter(\.flagged)) { p in
                    Label("\(p.name): \(p.signer ?? "")", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.orange)
                }
                if needsPhone {
                    Label("Approve on your iPhone or Mac: it needs a stored password.", systemImage: "iphone")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Color.clear.frame(height: 1).onScrollVisibilityChange { if $0 { reachedEnd = true } }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle { Text(Date(timeIntervalSince1970: TimeInterval(s.expires)), style: .timer).monospacedDigit() }
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button("Deny", systemImage: "xmark") { Task { await model.deny(r) } }
                    .tint(.red)
                Text(s.code).font(.title3.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 12)
                    .background(.black, in: Capsule()) // a long command scrolls under it
                    .accessibilityLabel("Code \(s.code)")
                // An arrow until the whole request was on screen.
                Button("Approve", systemImage: seen || needsPhone ? "checkmark" : "arrow.down") { Task { await model.approve(r) } }
                    .tint(needsPhone || !seen ? .gray : .green)
                    .disabled(needsPhone || !seen)
            }
        }
    }

    private func outcome(_ r: OpenRequest) -> some View {
        let answer = model.answers[id]
        let (title, symbol, tint): (String, String, Color) = switch (answer, r.state) {
        // The JetKVM's word first: another device may have been faster.
        case (_, "failed"): ("Failed", "exclamationmark.triangle.fill", .orange)
        case (_, "unconfirmed"): ("Not Confirmed", "questionmark.circle.fill", .orange)
        case (.approved, "approved"), (.approved, "done"), (.approved, "pending"): ("Approved", "checkmark.circle.fill", .green)
        case (.denied, "denied"), (.denied, "pending"): ("Denied", "xmark.circle.fill", .red)
        case (_, "approved"), (_, "done"): ("Approved Elsewhere", "checkmark.circle", .secondary)
        case (_, "denied"): ("Denied Elsewhere", "xmark.circle", .secondary)
        case (_, "pending"): ("Sending…", "paperplane", .secondary)
        case (_, "expired"): ("Expired", "clock.badge.xmark", .secondary)
        default: ("Withdrawn", "clock.badge.xmark", .secondary)
        }
        return VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 52)).foregroundStyle(tint).contentTransition(.symbolEffect(.replace))
            Text(title).font(.headline)
        }
        .task(id: answer) {
            guard answer == .approved || answer == .denied else { return }
            try? await Task.sleep(for: .seconds(1.8))
            if !Task.isCancelled { dismiss() }
        }
    }
}
