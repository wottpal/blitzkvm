import ApprovalKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Namespace private var zoom

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.screen) {
            Tab("Computers", systemImage: "desktopcomputer", value: AppModel.Screen.computers) {
                ComputersView(zoom: zoom)
            }
            if let session = model.session {
                Tab("Requests", systemImage: "checkmark.shield", value: AppModel.Screen.requests) {
                    RequestsView().approvals(session)
                }
                .badge(pending(session))
            } else {
                // Without its keys the app still controls computers.
                Tab("Requests", systemImage: "checkmark.shield", value: AppModel.Screen.requests) {
                    KeysUnavailableView(message: model.keysError ?? "The approval keys aren't loaded.") { model.loadKeys() }
                }
            }
            Tab("Settings", systemImage: "gearshape", value: AppModel.Screen.settings) {
                SettingsView()
            }
        }
        .sheet(item: $model.pairingSheet) { sheet in
            if let session = model.session { PairView(invite: sheet.invite).environment(model).approvals(session) }
        }
        .fullScreenCover(item: Binding(get: { model.remote }, set: { if $0 == nil { model.closeRemote() } })) { session in
            SessionView(session: session) { model.closeRemote() }
                .environment(model)
                .navigationTransition(.zoom(sourceID: session.id, in: zoom))
                .interactiveDismissDisabled()
        }
    }

    private func pending(_ session: ApproverSession) -> Int { session.center.requests.filter(\.needsAnswer).count }
}

extension View {
    func approvals(_ session: ApproverSession) -> some View {
        environment(session).environmentObject(session.center)
    }
}

private struct KeysUnavailableView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Keys Unavailable", systemImage: "lock.trianglebadge.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("Try Again", action: retry).buttonStyle(.borderedProminent)
        }
    }
}
