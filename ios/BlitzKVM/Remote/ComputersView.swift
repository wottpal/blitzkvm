import JetKVMCore
import RemoteControlKit
import SwiftUI

/// The start: every computer by its last picture, one tap from its screen.
struct ComputersView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    let zoom: Namespace.ID
    @State private var editing: Device?
    @State private var removing: Device?
    @State private var failed = false

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Group {
                if model.computers.devices.isEmpty { empty } else { grid }
            }
            .navigationTitle("Computers")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add Computer", systemImage: "plus") { model.adding = AddRequest() }
                }
            }
        }
        .sheet(item: $model.adding) { AddComputerView(request: $0) }
        .sheet(item: $editing) { EditComputerView(device: $0) }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { device in
            Button("Remove", role: .destructive) { withAnimation { failed = !model.computers.remove(device) } }
        } message: { _ in
            Text("Its addresses, password and last picture are removed from this iPhone. Nothing changes on the JetKVM.")
        }
        .alert("The computer couldn't be removed", isPresented: $failed) {} message: { Text("The iPhone may be out of storage. Nothing was changed.") }
        .task(id: scenePhase == .active && model.remote == nil) {
            if scenePhase == .active, model.remote == nil { await model.computers.watch() }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 560), spacing: 20)], spacing: 26) {
                ForEach(model.computers.devices) { device in
                    ComputerCard(device: device, zoom: zoom) { model.open(device) }
                        .contextMenu {
                            Button("Connect", systemImage: "play.display") { model.open(device) }
                            Button("Edit", systemImage: "pencil") { editing = device }
                            Button("Remove", systemImage: "trash", role: .destructive) { removing = device }
                        }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
        .refreshable { await model.computers.check() }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("No Computers", systemImage: "desktopcomputer")
        } description: {
            Text("Add the computer behind your JetKVM to see its screen and control it from here.")
        } actions: {
            Button("Add Computer") { model.adding = AddRequest() }.buttonStyle(.borderedProminent).controlSize(.large)
        }
    }
}

private struct ComputerCard: View {
    @Environment(AppModel.self) private var model
    let device: Device
    let zoom: Namespace.ID
    let open: () -> Void

    var body: some View {
        let reach = model.computers.reach[device.id] ?? .checking
        Button(action: open) {
            VStack(alignment: .leading, spacing: 10) {
                picture(dimmed: reach == .offline)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(device.name).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 8)
                    status(reach)
                }
                .padding(.horizontal, 4)
            }
            .contentShape(.rect)
        }
        .buttonStyle(CardStyle())
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(device.name), \(reach == .online ? "online" : reach == .offline ? "offline" : "checking")")
        .accessibilityHint("Opens its screen")
    }

    private func picture(dimmed: Bool) -> some View {
        Rectangle().fill(Color(.secondarySystemFill))
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image = model.computers.pictures[device.id] {
                    // The whole screen, whatever its shape.
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.black)
                        .saturation(dimmed ? 0 : 1)
                        .opacity(dimmed ? 0.45 : 1)
                } else {
                    Image(systemName: device.profile == .pc ? "desktopcomputer" : "macmini")
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .clipShape(.rect(cornerRadius: 20, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.primary.opacity(0.1), lineWidth: 1) }
            .overlay(alignment: .bottomTrailing) {
                if let date = model.computers.preferences[device.id]?.lastPicture, model.computers.pictures[device.id] != nil {
                    // An old picture must not pass for a live one.
                    (Date().timeIntervalSince(date) < 60 ? Text("Preview just now")
                        : Text("Preview \(date, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))"))
                        .font(.caption2.weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.6), in: .capsule)
                        .padding(10)
                }
            }
            .matchedTransitionSource(id: device.id, in: zoom)
    }

    private func status(_ reach: Computers.Reach) -> some View {
        HStack(spacing: 6) {
            switch reach {
            case .online:
                Circle().fill(.green).frame(width: 8, height: 8)
                Text("Online").foregroundStyle(.primary)
            case .offline:
                Circle().strokeBorder(.secondary, lineWidth: 1.5).frame(width: 8, height: 8)
                Text("Offline")
            case .checking:
                Text("Checking…")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

private struct CardStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.9), value: configuration.isPressed)
    }
}
