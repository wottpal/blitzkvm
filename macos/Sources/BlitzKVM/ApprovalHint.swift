import AppKit
import ApprovalKit
import JetKVMCore
import SwiftUI

/// A request from the remote computer the user is looking at (its window
/// full screen and in front, see `ApprovalAttention`): no panel on top and
/// no sound, only this pill at the top of the picture. The prompt itself is
/// in view and can be answered there.
///
/// Approve is offered only for prompts on the remote screen (1Password, a
/// password dialog, the lock screen), where the picture shows what asks.
/// sudo and confirm need what only the panel shows (the whole command, the
/// processes, unsigned code): their hint opens it.
@MainActor
final class ApprovalHintController {
    private unowned let service: ApprovalService
    private var panel: NSPanel?
    private weak var host: DeviceWindowController?

    init(service: ApprovalService) {
        self.service = service
    }

    func show(in controller: DeviceWindowController) {
        guard let window = controller.window else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if host !== controller {
            panel.parent?.removeChildWindow(panel)
            host = controller
        }
        place(panel, in: window)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    /// Hides the hint once no request is left for it.
    func update() {
        guard let panel else { return }
        if service.hinted.subtracting(service.hintHidden).isEmpty {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        } else if let window = host?.window {
            place(panel, in: window)
        }
    }

    /// Approves the request from the hint. The device window lets go of the
    /// keyboard first, so the Mac's password (Touch ID's fallback) is typed
    /// here and not on the remote computer; it takes it back afterwards.
    func approve(_ r: OpenRequest) async {
        let hadKeyboard = host?.input.captured ?? false
        host?.input.setCaptured(false)
        do {
            try await service.approve(r, grant: false, typed: nil, remember: false)
        } catch where ApprovalService.isCancellation(error) {
        } catch {
            AppLog.log("approvals: \(r.id) not approved from the hint: \(error.localizedDescription)")
            service.showPanel() // the whole request, to try again there
        }
        if hadKeyboard, let host, let window = host.window {
            window.makeKeyAndOrderFront(nil)
            host.input.setCaptured(true)
        }
    }

    private func makePanel() -> NSPanel {
        let host = NSHostingController(rootView: ApprovalHintView(service: service, controller: self))
        host.sizingOptions = [.preferredContentSize]
        // Borderless: it never becomes key, so the device window keeps the
        // keyboard while the hint is up.
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 52),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentViewController = host
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary]
        return panel
    }

    /// Top center of the device window.
    private func place(_ panel: NSPanel, in window: NSWindow) {
        if let view = panel.contentViewController?.view {
            view.layoutSubtreeIfNeeded()
            panel.setContentSize(view.fittingSize)
        }
        let frame = window.frame
        panel.setFrameTopLeftPoint(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.maxY - 10))
    }
}

private struct ApprovalHintView: View {
    @ObservedObject var service: ApprovalService
    let controller: ApprovalHintController

    var body: some View {
        if let center = service.center {
            HintRequests(service: service, center: center, controller: controller)
        }
    }
}

private struct HintRequests: View {
    @ObservedObject var service: ApprovalService
    @ObservedObject var center: ApprovalCenter
    let controller: ApprovalHintController
    @State private var busy = false
    /// The request shown changed a moment ago: Approve takes no click, so a
    /// click meant for one request doesn't approve the next.
    @State private var settling = false

    var body: some View {
        let shown = center.requests.filter { service.hinted.contains($0.id) && !service.hintHidden.contains($0.id) }
            .sorted { $0.received < $1.received }
        if let r = shown.first {
            let s = service.summary(r)
            HStack(spacing: 10) {
                Image(systemName: s.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(Self.line(s, more: shown.count - 1))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: 300, alignment: .leading)
                Button("Details") { service.showPanel() }
                    .help("Shows the whole request in the panel, with Deny.")
                if Self.approvesHere(s), r.state == "pending", service.answered[r.id] == nil, s.password?.stored ?? true {
                    Button {
                        busy = true
                        Task {
                            await controller.approve(r)
                            busy = false
                        }
                    } label: {
                        Label("Approve", systemImage: "touchid")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || settling)
                }
                Button {
                    service.dismissHint(r.id)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Hide this. The prompt on \(s.targetName) stays, to answer there.")
                .accessibilityLabel("Hide")
            }
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12)))
            .padding(6) // room for the shadow
            .modifier(ClickSettle(key: [r.id, r.state], isSettling: $settling))
            .environment(\.locale, .englishInUserRegion)
        }
    }

    /// Prompts on the remote screen, asked for there: what asks is in view.
    private static func approvesHere(_ s: ApprovalSummary) -> Bool {
        Kind.isTyping(s.kind) && !s.requestedElsewhere
    }

    /// "1Password on Mac mini · Touch ID lets the JetKVM answer it",
    /// "sudo on Mac mini · Code 47 · Details to approve · 2 more".
    private static func line(_ s: ApprovalSummary, more: Int) -> String {
        var parts = ["\(s.kindName) on \(s.targetName)"]
        parts.append(approvesHere(s) ? "Touch ID lets the JetKVM answer it" : "Code \(s.code) · Details to approve")
        if more > 0 { parts.append("\(more) more") }
        return parts.joined(separator: " · ")
    }
}

extension DeviceWindowController {
    /// How much of the user's attention this window has right now.
    func approvalAttention() -> ApprovalAttention {
        let anyInput = CGEventType(rawValue: ~0) ?? .null
        return ApprovalAttention(fullScreen: window?.styleMask.contains(.fullScreen) == true,
                                 key: window?.isKeyWindow == true,
                                 onActiveSpace: window?.isOnActiveSpace == true,
                                 appActive: NSApp.isActive,
                                 idle: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
    }
}
