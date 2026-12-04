import AppKit
import ApprovalKit
import JetKVMCore
import SwiftUI

/// The floating panel that shows approval requests, oldest first: over
/// other apps and full-screen windows, without taking the keyboard until
/// its password field needs it. It closes once no request is left.
@MainActor
final class ApprovalPanelController {
    private unowned let service: ApprovalService
    private var panel: NSPanel?

    init(service: ApprovalService) {
        self.service = service
    }

    private var isEmpty: Bool { (service.center?.requests.isEmpty ?? true) && service.ended.isEmpty }

    func show() {
        guard !isEmpty else { return }
        let panel = self.panel ?? Self.makePanel(rootView: ApprovalPanelView(service: service))
        self.panel = panel
        if !panel.isVisible { Self.place(panel) }
        panel.orderFrontRegardless()
    }

    /// Closes the panel when nothing is left to show.
    func update() {
        if isEmpty { panel?.orderOut(nil) }
    }

    static func makePanel(rootView: some View) -> NSPanel {
        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = [.preferredContentSize]
        // No .fullSizeContentView: with it, sizing to the preferred content
        // size loops at some heights on macOS 26 and AppKit raises ("more
        // Update Constraints in Window passes than there are views").
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                            styleMask: [.titled, .closable, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.contentViewController = host
        panel.title = "Approval Requests"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        // Any click (Approve too, not only the password field) makes it key,
        // so a device window that had the keyboard lets go before Touch ID
        // or the Mac's password is asked for. Showing it never takes focus.
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return panel
    }

    /// Top right of the screen in use, below the menu bar, like a notification.
    static func place(_ panel: NSPanel) {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return }
        if let view = panel.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            panel.setContentSize(view.fittingSize)
        }
        let size = panel.frame.size
        let area = screen.visibleFrame
        panel.setFrameTopLeftPoint(NSPoint(x: area.maxX - size.width - 16, y: area.maxY - 12))
    }
}

/// The panel's content: the service's requests.
struct ApprovalPanelView: View {
    @ObservedObject var service: ApprovalService

    var body: some View {
        if let center = service.center {
            ServiceRequests(service: service, center: center)
        }
    }
}

private struct ServiceRequests: View {
    @ObservedObject var service: ApprovalService
    @ObservedObject var center: ApprovalCenter

    var body: some View {
        ApprovalRequestsView(content: ApprovalPanelContent(service: service, center: center))
    }
}

/// A process of the requester chain: name and pid, signer, path, arguments.
struct ProcessLineView: View {
    let line: ApprovalSummary.ProcessLine

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(line.name).font(.callout.weight(.medium))
                Text("pid \(String(line.pid))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 4)
                if let signer = line.signer {
                    Label(signer, systemImage: line.trusted ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(line.trusted ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                }
            }
            if let path = line.path {
                Text(path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let args = line.arguments {
                Text(args)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
    }
}

/// "0:42", every second.
struct TimeLeftLabel: View {
    let expires: Int64

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = expires - Int64(context.date.timeIntervalSince1970)
            Text(ApprovalSummary.timeLeft(left))
                .font(.callout.monospacedDigit())
                .foregroundStyle(left <= 10 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .accessibilityLabel("\(max(0, left)) seconds left")
        }
    }
}
