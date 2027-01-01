import ApprovalKit
import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Around the stack: the screens it opens don't get what a row inside
        // it was given, and crash without the session.
        if let session = model.session { stack.approvals(session) } else { stack }
    }

    private var stack: some View {
        NavigationStack {
            Form {
                ControlSettings()
                if model.session != nil { ApprovalSettings() }
                about
            }
            .navigationTitle("Settings")
            .task { await model.refreshNotificationStatus() }
        }
    }

    private var about: some View {
        Section("About") {
            LabeledContent("Version", value: Self.version)
            NavigationLink("Licenses") { LicensesView() }
            if let url = URL(string: "https://github.com/wottpal/blitzkvm") {
                Link("Source Code", destination: url)
            }
        }
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }
}

private struct LicensesView: View {
    // Lay out only the paragraphs near the screen, even at the largest text sizes.
    private static let paragraphs: [String] = {
        guard let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ["This build is missing its licenses."]
        }
        return text.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
    }()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(Self.paragraphs.indices, id: \.self) { index in
                    let paragraph = Self.paragraphs[index]
                    if paragraph.hasPrefix("## ") || paragraph.hasPrefix("# ") {
                        Text(verbatim: String(paragraph.drop(while: { $0 == "#" || $0 == " " })))
                            .font(.headline).accessibilityAddTraits(.isHeader)
                    } else {
                        Text(verbatim: paragraph)
                    }
                }
            }
            .textSelection(.enabled)
            .padding()
        }
        .navigationTitle("Licenses")
    }
}

/// How this iPhone controls computers.
private struct ControlSettings: View {
    @Environment(AppModel.self) private var model
    @AppStorage("pointerSpeed") private var speed = 1.0
    @State private var haptics = Haptics.enabled
    @State private var faceID = AppModel.asksFaceIDToConnect
    @State private var pictures = Computers.keepsPictures

    var body: some View {
        Section("Control") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Pointer Speed")
                Slider(value: $speed, in: 0.5...2, step: 0.1) { Text("Pointer Speed") } minimumValueLabel: {
                    Image(systemName: "tortoise").foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Image(systemName: "hare").foregroundStyle(.secondary)
                }
            }
            Toggle("Haptic Feedback", isOn: $haptics).onChange(of: haptics) { _, on in Haptics.enabled = on }
        }
        Section {
            Toggle("Ask for Face ID to Connect", isOn: $faceID).onChange(of: faceID) { _, on in AppModel.asksFaceIDToConnect = on }
            Toggle("Show Last Pictures", isOn: $pictures).onChange(of: pictures) { _, on in
                Computers.keepsPictures = on
                if !on { model.computers.forgetPictures() }
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text("The last picture of each computer is small, stays on this iPhone and is encrypted while it's locked.")
        }
    }
}

/// Everything about approving a computer's requests.
private struct ApprovalSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(ApproverSession.self) private var session
    @EnvironmentObject private var center: ApprovalCenter
    @State private var name = ""
    @State private var repeats = AppConfig.repeatsNotifications
    @State private var resetting = false

    var body: some View {
        Section("Approvals") {
            NavigationLink { DevicesView() } label: {
                LabeledContent("Paired JetKVMs", value: center.brokers.isEmpty ? "None" : "\(center.brokers.count)")
            }
        }
        passwords
        notifications
        thisIPhone
            .onAppear { name = session.name }
            .onDisappear { session.rename(name) }
    }

    private var passwords: some View {
        Section {
            let targets = session.targets
            if targets.isEmpty {
                Text("No computers yet").foregroundStyle(.secondary)
            }
            ForEach(targets, id: \.target.id) { entry in
                NavigationLink {
                    TargetPasswordsView(targetID: entry.target.id, targetName: entry.target.name)
                } label: {
                    LabeledContent {
                        Text(storedSummary(entry.target.id))
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.target.name)
                                if targets.filter({ $0.target.name == entry.target.name }).count > 1 {
                                    Text(entry.broker.name).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "desktopcomputer")
                        }
                    }
                }
            }
        } header: {
            Text("Passwords")
        } footer: {
            Text("A stored password is sealed to this iPhone's Secure Enclave and read only with Face ID. It is sent only with an approval whose request asks for it.")
        }
    }

    private func storedSummary(_ target: String) -> String {
        let count = ApprovalSummary.passwordKinds.filter { session.hasPassword(target: target, kind: $0) }.count
        return count == 0 ? "None" : "\(count) stored"
    }

    @ViewBuilder
    private var notifications: some View {
        let status = model.notifications
        Section {
            LabeledContent("Notifications") {
                switch status.authorization {
                case .notDetermined:
                    Button("Allow") {
                        Task {
                            await Notifications.requestAuthorization()
                            await model.refreshNotificationStatus()
                        }
                    }
                case .denied:
                    Button("Off · Open Settings") { openNotificationSettings() }
                default:
                    Text("On")
                }
            }
            if status.timeSensitive != .notSupported {
                LabeledContent("Time Sensitive", value: status.timeSensitive == .enabled ? "On" : "Off")
            }
            Toggle("Repeat Until Answered", isOn: $repeats)
                .onChange(of: repeats) { _, on in AppConfig.repeatsNotifications = on }
            LabeledContent("Push", value: session.deviceToken == nil ? "Not registered" : "Registered")
        } header: {
            Text("Notifications")
        } footer: {
            if status.authorization == .denied {
                Text("Without notifications, requests only show while BlitzKVM is open.")
            } else if status.timeSensitive == .disabled {
                Text("Time Sensitive notifications are off, so a Focus can hold requests back until they expire.")
            } else {
                Text("Requests arrive as Time Sensitive notifications"
                    + (repeats ? " and alert again until answered: every 10 s for 1Password, every 20 s for the rest." : ".")
                    + " Deny right from the notification; approving opens BlitzKVM.")
            }
        }
    }

    private var thisIPhone: some View {
        Section {
            LabeledContent("Name") {
                TextField("Name", text: $name)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.words)
                    .onSubmit { session.rename(name) }
            }
            LabeledContent("Approver ID") {
                Text(Format.grouped(session.keys.id))
                    .font(.footnote.monospaced())
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
            if session.keys.hardwareBacked {
                LabeledContent("Keys", value: "Secure Enclave")
            } else {
                NoticeRow(symbol: "exclamationmark.triangle.fill", tint: .orange, title: "Development Keys",
                          text: "This build signs with software keys, not the Secure Enclave. For development only.")
            }
            Button("Reset Keys…", role: .destructive) { resetting = true }
                .confirmationDialog("Reset this iPhone's keys?", isPresented: $resetting, titleVisibility: .visible) {
                    Button("Reset Keys", role: .destructive) { model.resetKeys() }
                } message: {
                    Text("New keys replace these, which stop working when Face ID changes. Every JetKVM and stored password is forgotten here: pair again from your Mac.")
                }
        } header: {
            Text("This iPhone")
        } footer: {
            Text("Owners see this name when the iPhone asks to pair. A JetKVM keeps the name it was paired with.")
        }
    }

    private func openNotificationSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }
}

/// The passwords stored for one computer.
struct TargetPasswordsView: View {
    let targetID: String
    let targetName: String
    @Environment(ApproverSession.self) private var session
    @State private var editing: String?
    @State private var removing: String?

    var body: some View {
        Form {
            ForEach(ApprovalSummary.passwordKinds, id: \.self) { kind in
                Section {
                    let stored = session.hasPassword(target: targetID, kind: kind)
                    LabeledContent(ApprovalSummary.passwordName(kind), value: stored ? "Stored" : "Not stored")
                    Button(stored ? "Replace…" : "Set…") { editing = kind }
                    if stored {
                        Button("Remove", role: .destructive) { removing = kind }
                    }
                } footer: {
                    Text(kind == SecretKind.mac
                         ? "Typed into macOS password dialogs and the lock screen when you approve them."
                         : "Typed into 1Password's unlock prompt when you approve it.")
                }
            }
        }
        .navigationTitle(targetName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(get: { editing.map(KindItem.init) }, set: { editing = $0?.id })) { item in
            PasswordSheet(targetID: targetID, targetName: targetName, kind: item.id)
                .environment(session)
        }
        .confirmationDialog("Remove the \(removing.map(ApprovalSummary.passwordName) ?? "password")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let removing { session.removePassword(target: targetID, kind: removing) }
            }
        }
    }

    private struct KindItem: Identifiable { let id: String }
}
