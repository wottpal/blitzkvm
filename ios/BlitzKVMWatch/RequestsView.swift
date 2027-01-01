import ApprovalKit
import SwiftUI

/// The open requests; a single one opens by itself.
struct RequestsView: View {
    @ObservedObject var center: ApprovalCenter
    @Environment(WatchModel.self) private var model
    /// Opened by themselves: not again after the wearer went back.
    @State private var opened = Set<String>()
    private var waiting: [OpenRequest] { center.requests.filter(\.waits) }
    /// JetKVMs that send nothing: not admitted yet, removed or out of reach.
    private var quiet: [PairedBroker] { center.brokers.filter { !model.isAdmitted($0) || model.trouble[$0.id] != nil } }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            Group {
                if model.pairingDeclined, waiting.isEmpty {
                    ContentUnavailableView {
                        Label("Pairing Not Confirmed", systemImage: "lock")
                    } actions: {
                        Button("Try Again") { model.retryPairing() }
                    }
                } else if center.brokers.isEmpty {
                    empty("Not Paired", "applewatch.radiowaves.left.and.right",
                          model.pairingError ?? "On your iPhone, open BlitzKVM › Settings › Paired JetKVMs and choose Add Apple Watch.")
                } else if waiting.isEmpty, quiet.isEmpty, model.pairingError == nil {
                    empty("All Clear", "checkmark.shield", "Requests from your computers show here.")
                } else {
                    List {
                        ForEach(waiting) { r in
                            NavigationLink(value: WatchModel.Screen.request(r.id)) { row(r) }
                        }
                        if let error = model.pairingError { problem(error) }
                        ForEach(quiet) { b in
                            switch model.trouble[b.id] {
                            case .removed: problem("This Watch is no longer an approver of \(b.name). Pair it again, or remove \(b.name) in Settings.")
                            case .unreachable: problem("The relay of \(b.name) can't be reached. Its requests don't show here.")
                            case .noRelay: problem("\(b.name) has no relay any more. Its requests don't show here.")
                            case nil: joining(b)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Requests")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink(value: WatchModel.Screen.settings) { Label("Settings", systemImage: "gear") }
                }
            }
            .navigationDestination(for: WatchModel.Screen.self) { screen in
                switch screen {
                case let .request(id): ReviewView(center: center, id: id).id(id)
                case .settings: WatchSettingsView(center: center)
                }
            }
        }
        .onChange(of: waiting.map(\.id), initial: true) { openSingle() }
        .onChange(of: model.path.isEmpty) { openSingle() }
    }

    private func openSingle() {
        guard model.path.isEmpty, waiting.count == 1, let id = waiting.first?.id, opened.insert(id).inserted else { return }
        model.path = [.request(id)]
    }

    private func empty(_ title: String, _ symbol: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text))
    }

    private func problem(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
    }

    private func joining(_ b: PairedBroker) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Add this Watch on your Mac").font(.headline)
            Text("It asks to join \(b.name). Compare the ID:").font(.footnote).foregroundStyle(.secondary)
            Text(WatchSettingsView.grouped(center.keys.id)).font(.footnote.monospaced())
        }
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
    @ObservedObject var center: ApprovalCenter
    @Environment(WatchModel.self) private var model
    @AppStorage(WatchModel.readsToEndKey) private var readsToEnd = false

    var body: some View {
        Form {
            Section {
                Toggle("Read to the End First", isOn: $readsToEnd)
                    .onChange(of: readsToEnd) { WatchDelegate.registerCategories() }
            } footer: {
                Text("Approve works only after you scrolled through the whole request, and no longer in notifications.")
            }
            if !center.brokers.isEmpty {
                Section {
                    ForEach(center.brokers) { Text($0.name) }
                        .onDelete { rows in rows.map { center.brokers[$0] }.forEach(model.remove) }
                } header: {
                    Text("Paired JetKVMs")
                } footer: {
                    Text("Swipe to remove one here. To take this Watch off it, remove it on your Mac too.")
                }
            }
            Section("This Watch's ID") {
                Text(Self.grouped(center.keys.id)).font(.footnote.monospaced())
            }
        }
        .navigationTitle("Settings")
    }

    static func grouped(_ id: String) -> String {
        stride(from: 0, to: id.count, by: 4).map { String(id.dropFirst($0).prefix(4)) }.joined(separator: " ")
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
    /// A request opens by itself, maybe under a finger that was about to tap
    /// something else: the answers work a moment later.
    @State private var settled = false

    var body: some View {
        let open = center.requests.first { $0.id == id }
        let r = open ?? center.history.first { $0.id == id }
        Group {
            if let r {
                if open?.waits == true, model.answers[id] != .sending { review(r) } else { outcome(r) }
            } else {
                ContentUnavailableView("Gone", systemImage: "clock.badge.xmark", description: Text("This request ended."))
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task {
            try? await Task.sleep(for: .milliseconds(700))
            settled = true
        }
    }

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
                    .disabled(!settled)
                Text(s.code).font(.title3.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 12)
                    .background(.black, in: Capsule()) // a long command scrolls under it
                    .accessibilityLabel("Code \(s.code)")
                // An arrow until the whole request was on screen.
                Button("Approve", systemImage: seen || needsPhone ? "checkmark" : "arrow.down") { Task { await model.approve(r) } }
                    .tint(needsPhone || !seen ? .gray : .green)
                    .disabled(needsPhone || !seen || !settled)
            }
        }
    }

    /// How it stands, by the JetKVM's word: another device may have been
    /// faster, and an answer that was sent isn't one that counted.
    private func outcome(_ r: OpenRequest) -> some View {
        let mine = r.by == nil || r.by == center.keys.id
        let (title, symbol, tint): (String, String, Color) = switch r.state {
        case "pending" where model.answers[id] == .sending: ("Sending…", "paperplane", .secondary)
        case "pending": ("Waiting for the JetKVM…", "paperplane", .secondary)
        case "approved", "done": mine ? ("Approved", "checkmark.circle.fill", .green) : ("Approved Elsewhere", "checkmark.circle", .secondary)
        case "denied": mine ? ("Denied", "xmark.circle.fill", .red) : ("Denied Elsewhere", "xmark.circle", .secondary)
        case "failed": ("Failed", "exclamationmark.triangle.fill", .orange)
        case "unconfirmed": ("Not Confirmed", "questionmark.circle.fill", .orange)
        case "expired": ("Expired", "clock.badge.xmark", .secondary)
        default: ("Withdrawn", "clock.badge.xmark", .secondary)
        }
        let bad = ["failed", "unconfirmed"].contains(r.state)
        let ended = !center.requests.contains { $0.id == id }
        return VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 52)).foregroundStyle(tint).contentTransition(.symbolEffect(.replace))
            Text(title).font(.headline).multilineTextAlignment(.center)
            if let note = r.note, !note.isEmpty, bad || ended { Text(note).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }
        // Makes room for the next request, once nothing follows any more.
        .task(id: ended) {
            guard ended else { return }
            try? await Task.sleep(for: .seconds(bad ? 5 : 1.8))
            if !Task.isCancelled { dismiss() }
        }
    }
}
