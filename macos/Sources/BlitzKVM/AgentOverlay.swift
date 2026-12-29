import AppKit
import JetKVMCore
import SwiftUI

/// Who works on the computer besides the person: over the top of the picture
/// while an agent acts or the person has taken control, and once when
/// connections to all JetKVMs took this one in. Only what the design makes
/// clickable takes clicks; the rest reaches the remote computer.
final class AgentOverlay: NSView {
    struct Notice: Equatable {
        var device: AgentDevice
        var connections: [String]
    }

    struct Content: Equatable {
        var presence = AgentPresence()
        var notice: Notice?

        var isEmpty: Bool { presence.isIdle && notice == nil }
    }

    var onTakeControl: (() -> Void)?
    var onResume: (() -> Void)?
    var onShowAgents: (() -> Void)?
    var onDismissNotice: (() -> Void)?

    private(set) var content = Content()
    private var host: Host?

    /// Buttons work, and the keyboard stays with the remote computer.
    private final class Host: NSHostingView<AnyView> {
        override var acceptsFirstResponder: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        rebuild()
    }

    private func rebuild() {
        guard !content.isEmpty else {
            isHidden = true
            host?.removeFromSuperview()
            host = nil
            window?.invalidateCursorRects(for: self)
            return
        }
        let host = host ?? {
            let h = Host(rootView: AnyView(EmptyView()))
            h.sizingOptions = [.intrinsicContentSize]
            addSubview(h)
            return h
        }()
        self.host = host
        host.rootView = view(width: bounds.width)
        isHidden = false
        needsLayout = true
    }

    private func view(width: CGFloat) -> AnyView {
        let actions = AgentPresenceActions(takeControl: { [weak self] in self?.onTakeControl?() }, resume: { [weak self] in self?.onResume?() })
        return AnyView(VStack(spacing: 8) {
            if !content.presence.isIdle { AgentsUI.presence(content.presence, actions: actions) }
            if let notice = content.notice {
                AgentsUI.newlyCovered(notice.device, connections: notice.connections, showAgents: { [weak self] in self?.onShowAgents?() },
                                dismiss: { [weak self] in self?.onDismissNotice?() })
            }
        }
        .frame(maxWidth: max(width, 1))
        .coordinateSpace(name: OverlayControls.space)
        .onPreferenceChange(OverlayControls.self) { [weak self] rects in
            guard let self else { return }
            controls = rects
            window?.invalidateCursorRects(for: self)
        })
    }

    private var laidOutWidth: CGFloat = 0

    override func layout() {
        super.layout()
        guard let host else { return }
        if laidOutWidth != bounds.width {
            laidOutWidth = bounds.width
            host.rootView = view(width: bounds.width)
        }
        let size = host.fittingSize
        host.frame = NSRect(x: (bounds.width - min(size.width, bounds.width)) / 2, y: 0,
                            width: min(size.width, bounds.width), height: min(size.height, bounds.height))
        window?.invalidateCursorRects(for: self)
    }

    /// The design's buttons (overlayControl), in the host's coordinates.
    private var controls: [CGRect] = []

    /// Nothing but the buttons: by itself, SwiftUI's hosting view answers
    /// for its whole frame.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let host else { return nil }
        let inside = host.convert(convert(point, from: superview), from: self)
        guard controls.contains(where: { $0.contains(inside) }) else { return nil }
        return super.hitTest(point)
    }

    /// The video hides the pointer; over a button it shows.
    override func resetCursorRects() {
        guard !isHidden, let host else { return }
        for rect in controls { addCursorRect(convert(rect, from: host), cursor: .pointingHand) }
    }
}
