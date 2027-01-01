import ApprovalKit
import SwiftUI

/// Pairs the Apple Watch: this iPhone scans the code a Mac shows and hands
/// it over, since a Watch has no camera. The Watch asks to join by itself.
struct AddWatchView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var pasted = ""
    @State private var sent: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let sent {
                    ContentUnavailableView {
                        Label("Open BlitzKVM on Your Watch", systemImage: "applewatch.radiowaves.left.and.right")
                    } description: {
                        Text("It asks to join \(sent). Then add it on your Mac, where the code is shown: compare the ID on both, and turn off “Also an owner”.")
                    } actions: {
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        Section {
                            QRScannerPanel { take($0, typed: false) }
                                .aspectRatio(1, contentMode: .fit)
                                .listRowInsets(EdgeInsets())
                        } footer: {
                            Text("On your Mac, choose BlitzKVM › Settings › Approvals › Pair iPhone… and scan the code here.")
                        }
                        Section("Or Paste the Code") {
                            TextField("blitzkvm-pair:…", text: $pasted)
                                .font(.footnote.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .onChange(of: pasted) { _, text in take(text, typed: true) }
                            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                        }
                    }
                }
            }
            .navigationTitle("Add Apple Watch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
        }
    }

    private func take(_ text: String, typed: Bool) {
        guard let invite = PairingCode.invite(from: text) else {
            error = typed && !text.isEmpty ? "That isn't a BlitzKVM pairing code." : nil
            return
        }
        guard RelayTransport.url(invite.relay) != nil else {
            error = "\(invite.name) has no relay. The Watch needs one, as the iPhone does."
            return
        }
        do {
            try WatchLink.shared.send(code: invite.qrString)
            sent = invite.name
        } catch {
            self.error = "The Watch couldn't be reached: \(error.localizedDescription)"
        }
    }
}
