import JetKVMCore
import SwiftUI

/// The add sheet, filled in when a link brought a computer.
struct AddRequest: Identifiable {
    let id = UUID()
    var invite: DeviceInvite?
}

/// Adds a computer: found nearby, scanned from BlitzKVM on a Mac, or by its
/// address.
struct AddComputerView: View {
    let request: AddRequest
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("localNetworkExplained") private var explained = false
    @State private var nearby = NearbyDevices()
    @State private var path: [Step] = []
    @State private var failed = false

    enum Step: Hashable {
        case scan
        case scanned(DeviceInvite)
        case details(name: String, address: String, deviceID: String?)
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let invite = request.invite {
                    DetailsForm(draft: invite.device, addresses: invite.addresses) { save($0, password: $1, trusted: false) }
                } else if explained {
                    ways
                } else {
                    primer
                }
            }
            .navigationTitle("Add Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .navigationDestination(for: Step.self) { step in
                switch step {
                case .scan: ScanView { path = [.scanned($0)] }
                case .scanned(let invite):
                    DetailsForm(draft: invite.device, addresses: invite.addresses,
                                known: model.computers.existing(deviceID: invite.deviceID, addresses: invite.addresses)?.name) { save($0, password: $1) }
                        .navigationTitle(invite.name)
                case .details(let name, let address, let id):
                    DetailsForm(draft: Device(name: name, addresses: address.isEmpty ? [] : [address], deviceID: id), addresses: address.isEmpty ? [] : [address]) { save($0, password: $1) }
                        .navigationTitle(name.isEmpty ? "Enter Address" : name)
                }
            }
        }
        .onDisappear { nearby.stop() }
        .alert("The computer couldn't be saved", isPresented: $failed) {} message: { Text("The iPhone may be out of storage. Nothing was changed.") }
    }

    /// Before iOS asks: why, and which answer finds the JetKVM.
    private var primer: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "network").font(.system(size: 52, weight: .light)).foregroundStyle(.tint)
            Text("Find your JetKVM").font(.title2.bold())
            Text("iOS asks next whether BlitzKVM may find devices on your local network. Choose Allow: that's how it reaches a JetKVM at home or at work.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Spacer()
            Button { withAnimation { explained = true } } label: { Text("Continue").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: 480)
    }

    private var ways: some View {
        List {
            Section {
                ForEach(nearby.found) { found in
                    let saved = model.computers.existing(deviceID: found.deviceID, addresses: [found.address])
                    Button {
                        path.append(.details(name: found.name, address: found.address, deviceID: found.deviceID))
                    } label: {
                        LabeledContent {
                            if saved != nil { Text("Added") } else { Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary) }
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(found.name).foregroundStyle(.primary)
                                    Text(found.address).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: "rectangle.connected.to.line.below") }
                        }
                    }
                    .disabled(saved != nil)
                }
                if nearby.isDenied {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Local Network is off for BlitzKVM, so iOS keeps it from finding or reaching a JetKVM here.").font(.subheadline)
                        if let url = URL(string: UIApplication.openSettingsURLString) { Button("Open Settings") { UIApplication.shared.open(url) } }
                    }
                } else if nearby.found.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Looking for JetKVMs…").foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Nearby")
            } footer: {
                if nearby.found.isEmpty, !nearby.isDenied {
                    Text("A JetKVM shows up when this iPhone is on the same network and it runs firmware 0.5.11 or later.")
                }
            }
            Section {
                NavigationLink(value: Step.scan) { Label("Scan Code from Your Mac", systemImage: "qrcode.viewfinder") }
                NavigationLink(value: Step.details(name: "", address: "", deviceID: nil)) { Label("Enter Address", systemImage: "character.cursor.ibeam") }
            } footer: {
                Text("In BlitzKVM on your Mac, right-click a device and choose Add to iPhone. The code brings all its addresses, for home and away.")
            }
        }
        .onAppear { nearby.start() }
    }

    private func save(_ new: Device, password: String, trusted: Bool = true) {
        guard let device = model.computers.add(new, trusted: trusted) else {
            failed = true
            return
        }
        if !password.isEmpty { model.computers.setPassword(password, of: device) }
        dismiss()
        // Once the sheet is gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { model.open(device) }
    }

    private struct DetailsForm: View {
        @State var draft: Device
        let addresses: [String]
        /// The saved computer these addresses are added to.
        var known: String?
        let save: (Device, String) -> Void
        @State private var address = ""
        @State private var password = ""
        @State private var system = ModifierProfile.mac
        @FocusState private var focus: Field?

        enum Field { case address, name }

        var body: some View {
            Form {
                if addresses.isEmpty {
                    Section {
                        TextField("192.168.1.40 or a name", text: $address)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focus, equals: .address)
                    } header: {
                        Text("Address")
                    } footer: {
                        Text("As in your browser: an IP address, a .local name or a Tailscale name. Put https:// in front if it uses that. You can add more later.")
                    }
                } else {
                    Section {
                        ForEach(addresses, id: \.self) { Text($0).foregroundStyle(.secondary) }
                    } header: {
                        Text(addresses.count == 1 ? "Address" : "Addresses")
                    } footer: {
                        if let known { Text("\(known) is saved already and gets these addresses. If any is new, enter the JetKVM's password again, so it isn't sent to an address you didn't check.") }
                    }
                }
                Section("Computer") {
                    TextField("Name", text: $draft.name).focused($focus, equals: .name)
                    Picker("System", selection: $system) {
                        Text("Mac").tag(ModifierProfile.mac)
                        Text("Windows or Linux").tag(ModifierProfile.pc)
                    }
                }
                Section {
                    SecureField("None", text: $password)
                } header: {
                    Text("JetKVM Password")
                } footer: {
                    Text("Only if the JetKVM asks for one in the browser.")
                }
                Section {
                    Button { submit() } label: { Text("Add and Connect").frame(maxWidth: .infinity) }
                        .disabled(addresses.isEmpty && !Address.areUsable(address))
                }
            }
            .onAppear {
                system = draft.profile
                if addresses.isEmpty { focus = .address }
            }
        }

        private func submit() {
            if addresses.isEmpty { draft.addresses = Device.parseAddresses(address) }
            draft.modifierProfile = system.rawValue
            draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if draft.name.isEmpty { draft.name = draft.addresses[0] }
            save(draft, password)
        }
    }
}

private struct ScanView: View {
    let found: (DeviceInvite) -> Void
    @State private var wrong = false

    var body: some View {
        VStack(spacing: 18) {
            QRScannerPanel { code in
                if let invite = DeviceInvite(code) { found(invite) } else { wrong = true }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 420)
            Text(wrong ? "That code isn't a computer from BlitzKVM." : "In BlitzKVM on your Mac, right-click a device and choose Add to iPhone.")
                .foregroundStyle(wrong ? .primary : .secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(24)
        .navigationTitle("Scan Code")
    }
}

struct EditComputerView: View {
    @State var device: Device
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var addresses = ""
    @State private var system = ModifierProfile.mac
    @State private var password = ""
    @State private var forget = false
    @State private var failed = false

    init(device: Device) { _device = State(initialValue: device) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Computer") {
                    TextField("Name", text: $device.name)
                    Picker("System", selection: $system) {
                        Text("Mac").tag(ModifierProfile.mac)
                        Text("Windows or Linux").tag(ModifierProfile.pc)
                    }
                    Toggle("Natural Scrolling", isOn: Binding(get: { !device.invertScroll }, set: { device.invertScroll = !$0 }))
                }
                Section {
                    TextField("Addresses", text: $addresses, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Addresses")
                } footer: {
                    Text("One per line, the preferred first: the address at home, then the one for away, such as its Tailscale name. A session moves between them by itself.")
                }
                Section {
                    SecureField(hasPassword && !hasNewAddress ? "Stored" : "None", text: $password)
                    if hasPassword { Button("Forget Password", role: .destructive) { forget = true; password = "" }.disabled(forget) }
                } header: {
                    Text("JetKVM Password")
                } footer: {
                    if hasPassword, hasNewAddress { Text("With a new address, the stored password is forgotten, so it can't go to the wrong device. Enter it here, or when you connect.") }
                }
            }
            .navigationTitle("Edit Computer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!Address.areUsable(addresses)) }
            }
            .alert("The changes couldn't be saved", isPresented: $failed) {} message: { Text("The iPhone may be out of storage. Nothing was changed.") }
            .onAppear {
                addresses = device.addresses.joined(separator: "\n")
                system = device.profile
            }
        }
    }

    private var hasPassword: Bool { !forget && model.computers.password(of: device) != nil }
    private var hasNewAddress: Bool { model.computers.isNew(Device.parseAddresses(addresses), for: device.id) }

    private func save() {
        device.addresses = Device.parseAddresses(addresses)
        device.modifierProfile = system.rawValue
        device.name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if device.name.isEmpty { device.name = device.addresses[0] }
        guard model.computers.edit(device, password: password.isEmpty ? nil : password, forgets: forget) else {
            failed = true
            return
        }
        dismiss()
    }
}

/// Addresses as they're typed, checked as the engine will read them.
enum Address {
    static func areUsable(_ text: String) -> Bool {
        let all = Device.parseAddresses(text)
        return !all.isEmpty && all.allSatisfy(isUsable)
    }

    static func isUsable(_ address: String) -> Bool {
        guard let url = URLComponents(string: address.contains("://") ? address : "http://" + address),
              ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host else { return false }
        return !host.isEmpty && host != "." && url.user == nil
    }
}
