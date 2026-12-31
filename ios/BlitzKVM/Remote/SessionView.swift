import ApprovalKit
import RemoteControlKit
import SwiftUI

/// A session: the remote screen, and near the hands what steers it. Where
/// each part goes is SessionLayout's to say.
struct SessionView: View {
    let session: RemoteSession
    let close: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var keyboardShown = false
    /// iOS's keyboard although there is room for the computer's.
    @State private var prefersSystem = false
    @State private var composing = false
    @State private var draft = ""
    @FocusState private var composeFocused: Bool
    @State private var keyboardHeight: CGFloat = 0
    @State private var composeHeight: CGFloat = 0
    @State private var askPower: RemoteSession.Power?
    @State private var askDiscard = false
    @State private var incomplete: ComposeLine.Incomplete?
    @State private var password = ""
    /// What the picture was used for as a trackpad: no need to explain it.
    @AppStorage("usedPictureGestures") private var usedOnPicture = ""
    @AppStorage("typingScale") private var typingScale = 0.0
    @Environment(AppModel.self) private var model
    @AppStorage("touchMode") private var touchMode = PointerMode.trackpad
    @AppStorage("pointerSpeed") private var pointerSpeed = 1.0

    var body: some View {
        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            let size = CGSize(width: proxy.size.width + safe.leading + safe.trailing, height: proxy.size.height + safe.top + safe.bottom)
            let layout = SessionLayout(input(proxy, size: size, safe: safe))
            content(layout, size: size, safe: safe)
                .frame(width: size.width, height: size.height)
                .offset(x: -safe.leading, y: -safe.top)
                .animation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 1), value: layout)
        }
        .ignoresSafeArea(.keyboard)
        .background(.black)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        // The Dock and the menu bar are at the picture's edges.
        .defersSystemGestures(on: .all)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window = session.stage.window else { return }
            let frame = window.convert(end, from: window.screen.coordinateSpace)
            keyboardHeight = max(window.bounds.maxY - frame.minY, 0)
        }
        .onAppear {
            session.pointer.speed = pointerSpeed
            session.pointer.typingScale = typingScale > 0 ? typingScale : nil
            session.pointer.onTypingScale = { typingScale = $0 }
            session.stage.capture.becomeFirstResponder()
        }
        .onDisappear {
            session.pointer.onZoom = { _ in }
            session.pointer.onTypingScale = { _ in }
            session.pointer.onGesture = { _ in }
        }
        .sheet(item: Binding(get: { model.overSession }, set: { model.overSession = $0 })) { request in
            if let approvals = model.session {
                NavigationStack {
                    ReviewView(requestID: request.id)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { model.overSession = nil } } }
                }
                .approvals(approvals)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: session.leave()
            case .active: session.comeBack()
            case .inactive: session.aboutToLeave()
            @unknown default: break
            }
        }
        // What was typed for one prompt isn't for the next.
        .onChange(of: session.prompt) { password = "" }
        .onChange(of: composing) { _, on in
            // A modifier left on would go with the draft, and its key is gone.
            if on { session.keyboard.releaseModifiers() }
            if on { composeFocused = true } else { session.stage.capture.becomeFirstResponder() }
        }
        .onChange(of: composeFocused) { _, on in
            // Put away by iOS (a swipe, a connected keyboard).
            if !on, composing, !asksAboutDraft { composing = false }
        }
        .onChange(of: asksAboutDraft) { _, asks in
            if !asks, composing { composeFocused = true }
        }
        .alert("Password for \(session.device.name)", isPresented: Binding(get: { session.prompt != nil }, set: { if !$0 { session.prompt = nil } }), presenting: session.prompt) { prompt in
            SecureField("Password", text: $password)
            Button("Connect") {
                session.submit(password: password, for: prompt)
                password = ""
            }
            Button("Cancel", role: .cancel) { close() }
        } message: { _ in
            Text(session.wrongPassword ? "That password wasn't right. It's the JetKVM's own, not the computer's." : "The JetKVM's own password, not the computer's. It stays in this iPhone's keychain.")
        }
        .confirmationDialog("Disconnect and discard what you wrote?", isPresented: $askDiscard, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive, action: close)
        }
        .confirmationDialog(powerTitle, isPresented: Binding(get: { askPower != nil }, set: { if !$0 { askPower = nil } }), titleVisibility: .visible, presenting: askPower) { action in
            Button(powerButton(action), role: action == .press ? nil : .destructive) { session.power(action) }
        } message: { action in
            Text(action == .press ? "\(session.device.name) reacts as to its own power button: it starts, sleeps or shuts down."
                : "\(session.device.name) stops at once. Unsaved work is lost.")
        }
    }

    private var asksAboutDraft: Bool { incomplete != nil || askDiscard }

    /// A draft outlives its line: it's still there with the keyboard hidden.
    private func disconnect() {
        if draft.isEmpty { close() } else { askDiscard = true }
    }

    // MARK: Layout

    private func input(_ proxy: GeometryProxy, size: CGSize, safe: EdgeInsets) -> SessionLayout.Input {
        let aspect = session.videoSize.height > 0 ? session.videoSize.width / session.videoSize.height : 16 / 9
        let fold = fold(proxy, safe)
        let laptop = fold != nil
        let keyboard: SessionLayout.Keyboard
        if usesSystem(size) && keyboardShown || composing {
            let row = KeyRow.height(width: size.width, composing: composing, isLow: isLow(size)) + (composing ? composeHeight : 0)
            keyboard = .system(height: max(keyboardHeight, safe.bottom) + row)
        } else {
            keyboard = keyboardShown || laptop ? .computer : .none
        }
        return .init(size: size, safe: .init(top: safe.top, leading: safe.leading, bottom: safe.bottom, trailing: safe.trailing), fold: fold,
                     aspect: aspect, keyboard: keyboard, cameraTrailing: cameraTrailing)
    }

    private func usesSystem(_ size: CGSize) -> Bool { prefersSystem || size.width < SessionLayout.keysMinimumWidth }

    /// The fold while it's bent, where it runs from side to side.
    private func fold(_ proxy: GeometryProxy, _ safe: EdgeInsets) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        return proxy.reservedRegions(kind: .division)
            .first { $0.isActive && $0.frame.width > $0.frame.height }
            .map { $0.frame.offsetBy(dx: safe.leading, dy: safe.top) }
    }

    private var cameraTrailing: Bool {
        session.stage.window?.windowScene?.effectiveGeometry.interfaceOrientation == .landscapeLeft
    }

    @ViewBuilder
    private func content(_ layout: SessionLayout, size: CGSize, safe: EdgeInsets) -> some View {
        ZStack(alignment: .topLeading) {
            Stage(view: session.stage, frame: layout.stage, mode: mode(layout), typing: showsKeyRow(size))

            // Whatever isn't the picture is the deck: opaque, since a zoomed
            // picture runs on under it.
            if let top = deckTop(layout, size) {
                Rectangle()
                    .fill(Color(white: 0.09))
                    .frame(width: size.width, height: max(size.height - top, 0))
                    .offset(y: top)
            }

            Group {
                if let pad = layout.trackpad { TrackpadPanel(session: session).place(pad) }
                if let left = layout.leftClick { ClickButton(session: session, button: .left, stacked: left.width < 140).place(left) }
                if let right = layout.rightClick { ClickButton(session: session, button: .right, stacked: right.width < 140).place(right) }
                if let keys = layout.keys { Keys.computer(session.keyboard).place(keys).transition(.opacity) }
            }
            .modifier(Dimmed(when: session.isAway))

            overlays(layout)
            if showsKeyRow(size), safe.top >= 44, size.height > size.width { 
                // A zoomed picture ends below the camera, not around it.
                Rectangle().fill(.black).frame(width: size.width, height: safe.top)
                TypingHeader(session: session, close: disconnect).place(CGRect(x: 0, y: 0, width: size.width, height: safe.top))
            }

            switch layout.controls {
            case .row(let r): controls(layout, size, vertical: false).place(r)
            case .column(let r): controls(layout, size, vertical: true).place(r)
            case .none: EmptyView()
            }
            if explains(layout, size), case .column(let r) = layout.controls {
                // The strip across from the controls has the camera in its
                // middle.
                PictureHint(session: session, vertical: true, used: $usedOnPicture)
                    .place(CGRect(x: size.width - r.maxX - 12, y: size.height - safe.bottom - 130, width: r.width + 24, height: 122))
            }

            if showsKeyRow(size) {
                VStack(spacing: 0) {
                    if composing {
                        ComposeLine(session: session, tools: isLow(size) ? KeyRowTools(composing: $composing, hide: hideKeyboard) : nil,
                                    text: $draft, focused: $composeFocused, incomplete: $incomplete)
                            .padding(.bottom, isLow(size) ? 6 : 0)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composeHeight = $0 }
                    }
                    if !(composing && isLow(size)) {
                        KeyRow(session: session, width: size.width - safe.leading - safe.trailing, composing: $composing, hide: hideKeyboard)
                    }
                }
                .padding(.leading, safe.leading)
                .padding(.trailing, safe.trailing)
                .frame(width: size.width, height: size.height - max(keyboardHeight, safe.bottom), alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .foregroundStyle(.white)
        // The one place that decides which keyboard is up: also when the
        // iPhone is turned or folded.
        .onChange(of: keyboardShown && usesSystem(size), initial: true) { _, on in session.stage.capture.showsKeyboard = on }
    }

    /// A phone sideways: iOS's keyboard leaves little.
    private func isLow(_ size: CGSize) -> Bool { size.height < 500 }

    private func showsKeyRow(_ size: CGSize) -> Bool { composing || keyboardShown && usesSystem(size) }

    /// With a trackpad below it, the picture is touched where one means.
    private func mode(_ layout: SessionLayout) -> PointerMode {
        session.relativePointer ? .trackpad : layout.trackpad == nil ? touchMode : .direct
    }

    /// Whether to say that the picture is the trackpad here.
    private func explains(_ layout: SessionLayout, _ size: CGSize) -> Bool {
        layout.trackpad == nil && !showsKeyRow(size) && touchMode == .trackpad && !PictureHint.left(usedOnPicture).isEmpty && session.isConnected && session.hasPicture
    }

    private func deckTop(_ layout: SessionLayout, _ size: CGSize) -> CGFloat? {
        layout.stage.maxY < size.height - 1 ? layout.stage.maxY : nil
    }

    // MARK: Keyboard

    private func toggleKeyboard(laptop: Bool) {
        if laptop {
            // The computer's keys are there anyway: this changes to iOS's.
            prefersSystem.toggle()
            keyboardShown = prefersSystem
        } else {
            keyboardShown.toggle()
        }
        session.stage.capture.becomeFirstResponder()
    }

    private func hideKeyboard() {
        composing = false
        keyboardShown = false
        prefersSystem = false
        session.stage.capture.becomeFirstResponder()
    }

    // MARK: Controls

    @ViewBuilder
    private func controls(_ layout: SessionLayout, _ size: CGSize, vertical: Bool) -> some View {
        let arrangement = vertical ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
        arrangement {
            ControlButton(symbol: "xmark", label: "Disconnect", action: disconnect)
            SessionTitle(session: session, vertical: vertical)
                .frame(maxWidth: vertical || explains(layout, size) ? nil : .infinity, maxHeight: vertical ? .infinity : nil, alignment: vertical ? .top : .leading)
            if !vertical, explains(layout, size) { PictureHint(session: session, vertical: false, used: $usedOnPicture) }
            Group {
                ZoomButton(session: session)
                ShortcutsMenu(session: session) { ShortcutsFace() }
                ControlButton(symbol: keyboardSymbol(layout), label: keyboardLabel(layout), isOn: keyboardShown && !layout.isLaptop) {
                    toggleKeyboard(laptop: layout.isLaptop)
                }
                MoreMenu(session: session, touchMode: $touchMode, askPower: $askPower) { ControlFace(symbol: "ellipsis") }
            }
            .modifier(Dimmed(when: session.isAway))
        }
    }

    private func keyboardSymbol(_ layout: SessionLayout) -> String { layout.isLaptop ? "globe" : "keyboard" }

    private func keyboardLabel(_ layout: SessionLayout) -> String {
        layout.isLaptop ? "Use iPhone's Keyboard" : keyboardShown ? "Hide Keyboard" : "Show Keyboard"
    }

    // MARK: Over the picture

    @ViewBuilder
    private func overlays(_ layout: SessionLayout) -> some View {
        ZStack {
            if let notice = session.notice {
                NoticeView(notice: notice, compact: layout.stage.height < 260) { session.perform($0) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(session.hasPicture ? 0.62 : 0))
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: session.notice)
        .place(layout.stage)

        VStack(spacing: 8) {
            ApprovalBanner(session: session)
            if let text = session.keyboard.untypeable {
                Pill(symbol: "keyboard.badge.exclamationmark", text: "\(session.device.name)'s keyboard layout has no \(text)")
            }
            if let p = session.keyboard.progress {
                Button { session.keyboard.cancelTyping() } label: {
                    Pill(symbol: "stop.fill", text: "Typing \(p.typed) of \(p.total)")
                }
                .buttonStyle(PressedStyle())
                .accessibilityHint("Stops typing")
            }
            if let toast = session.toast { Pill(symbol: nil, text: toast) }
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .animation(.spring(response: 0.3, dampingFraction: 1), value: session.toast)
        .animation(.spring(response: 0.3, dampingFraction: 1), value: session.keyboard.untypeable)
        .place(layout.stage)
    }

    private var powerTitle: String {
        switch askPower {
        case .hold: "Force \(session.device.name) off?"
        case .reset: "Reset \(session.device.name)?"
        default: "Press \(session.device.name)'s power button?"
        }
    }

    private func powerButton(_ action: RemoteSession.Power) -> String {
        switch action {
        case .press: "Press Power Button"
        case .hold: "Force Off"
        case .reset: "Reset"
        }
    }
}

private extension View {
    func place(_ rect: CGRect) -> some View {
        frame(width: max(rect.width, 0), height: max(rect.height, 0)).offset(x: rect.minX, y: rect.minY)
    }
}

// MARK: Parts

/// Does nothing until the connection is back, and looks it.
private struct Dimmed: ViewModifier {
    let when: Bool
    func body(content: Content) -> some View {
        content
            .opacity(when ? 0.35 : 1)
            .disabled(when)
            .animation(.easeOut(duration: 0.2), value: when)
    }
}

struct ControlFace: View {
    let symbol: String
    var isOn = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(isOn ? .black : .white)
            .frame(width: 44, height: 44)
            .background(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.1)), in: .circle)
            .contentShape(.circle)
    }
}

/// The modifier's sign, and that it opens a menu: the plain sign is on the
/// key.
private struct ShortcutsFace: View {
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "command").font(.system(size: 15, weight: .medium))
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(.white.opacity(0.7))
        }
        .foregroundStyle(.white)
        .frame(width: 44, height: 44)
        .background(.white.opacity(0.1), in: .circle)
        .contentShape(.circle)
    }
}

private struct ControlButton: View {
    let symbol: String
    let label: String
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { ControlFace(symbol: symbol, isOn: isOn) }
            .buttonStyle(PressedStyle())
            .accessibilityLabel(label)
    }
}

/// Between the whole screen and readable text.
private struct ZoomButton: View {
    let session: RemoteSession
    var inHeader = false
    @State private var zoomed = false

    private var symbol: String { zoomed ? "arrow.down.right.and.arrow.up.left" : "plus.magnifyingglass" }

    var body: some View {
        Button { session.pointer.toggleZoom() } label: {
            if inHeader { Image(systemName: symbol).modifier(HeaderFace()) } else { ControlFace(symbol: symbol) }
        }
        .buttonStyle(PressedStyle())
        .accessibilityLabel(zoomed ? "Show the Whole Screen" : "Zoom to the Pointer")
        .onAppear { session.pointer.onZoom = { zoomed = $0 } }
    }
}

private struct SessionTitle: View {
    let session: RemoteSession
    /// Beside the picture: narrow, below Disconnect.
    let vertical: Bool

    private var facts: [String] {
        session.isConnected ? [session.route, session.roundTrip.map { "\($0) ms" }].compactMap { $0 } : []
    }

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: 1) {
                    Text(session.device.name).font(.caption2.weight(.semibold)).lineLimit(2).multilineTextAlignment(.center)
                    ForEach(facts, id: \.self) { Text($0).font(.caption2).monospacedDigit().foregroundStyle(.white.opacity(0.65)).lineLimit(1) }
                }
                .minimumScaleFactor(0.8)
                .frame(width: 64)
                .dynamicTypeSize(...DynamicTypeSize.large)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.device.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !facts.isEmpty {
                        Text(facts.joined(separator: " · ")).font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.65)).lineLimit(1)
                    }
                }
                .padding(.leading, 6)
                // As large as the row is high.
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct HeaderFace: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 14, weight: .semibold))
            .frame(width: 36, height: 36)
            .background(.white.opacity(0.14), in: .circle)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
    }
}

/// While typing, the session's controls are under the keyboard: whose keys
/// these are and the way out stand beside the camera then, where the clock
/// used to be.
private struct TypingHeader: View {
    let session: RemoteSession
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button(action: close) {
                Image(systemName: "xmark").modifier(HeaderFace())
            }
            .buttonStyle(PressedStyle())
            .accessibilityLabel("Disconnect")
            HStack(spacing: 5) {
                Circle().fill(session.isConnected ? Color.green : .orange).frame(width: 7, height: 7)
                Text(session.device.name).font(.footnote.weight(.semibold)).lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(session.device.name), \(session.isConnected ? "connected" : "not connected")")
            // The camera is in the middle.
            Spacer(minLength: 132)
            ZoomButton(session: session, inHeader: true)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }
}

/// Where the picture itself is the trackpad: its gestures, beside it, a few
/// at a time until each has been used.
private struct PictureHint: View {
    let session: RemoteSession
    let vertical: Bool
    @Binding var used: String

    static func left(_ used: String) -> [GestureHint] { GestureHint.allCases.filter { !used.contains($0.rawValue) } }

    var body: some View {
        Group {
            if vertical {
                VStack(spacing: 14) {
                    ForEach(Self.left(used).prefix(2)) { g in
                        VStack(spacing: 4) {
                            Image(systemName: g.symbol).font(.body)
                            Text(g.shortText).font(.caption2.weight(.medium)).multilineTextAlignment(.center)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .frame(maxHeight: .infinity, alignment: .bottom)
            } else if let next = Self.left(used).first {
                Label(next == .move ? "Slide on the picture to move, tap to click" : next.text, systemImage: next.symbol)
                    .font(.subheadline)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity)
            }
        }
        .foregroundStyle(.white.opacity(0.75))
        .dynamicTypeSize(...DynamicTypeSize.large)
        .allowsHitTesting(false)
        .transition(.opacity)
        .onAppear {
            session.pointer.onGesture = { g in
                if !used.contains(g.rawValue) { withAnimation(.easeOut(duration: 0.4)) { used += g.rawValue + " " } }
            }
        }
    }
}

/// A surface for the pointer, with its gestures explained until they've
/// been used.
private struct TrackpadPanel: View {
    let session: RemoteSession
    @State private var active = false
    @AppStorage("usedGestures") private var used = ""

    var body: some View {
        Trackpad(pointer: session.pointer, active: $active)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.white.opacity(active ? 0.11 : 0.07))
                    .strokeBorder(.white.opacity(active ? 0.22 : 0.1), lineWidth: 1)
                    .animation(.easeOut(duration: active ? 0.05 : 0.25), value: active)
            }
            .overlay {
                if session.isConnected {
                    ViewThatFits(in: .vertical) {
                        hints(all: true)
                        // A lower pad explains one thing at a time.
                        hints(all: false)
                        Color.clear
                    }
                    .allowsHitTesting(false)
                }
            }
            .onAppear {
                session.pointer.onGesture = { g in
                    if !used.contains(g.rawValue) { withAnimation(.easeOut(duration: 0.4)) { used += g.rawValue + " " } }
                }
            }
    }

    private func hints(all: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(GestureHint.allCases.filter { !used.contains($0.rawValue) }.prefix(all ? 4 : 1)) { g in
                Label(g.text, systemImage: g.symbol).font(.subheadline).labelStyle(HintLabel()).transition(.opacity)
            }
        }
        .foregroundStyle(.white.opacity(0.6))
        .padding(16)
    }

    private struct HintLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 12) {
                configuration.icon.frame(width: 24)
                configuration.title
            }
        }
    }
}

/// A mouse button: down as long as it's touched, so one thumb can hold it
/// while another finger drags on the trackpad.
private struct ClickButton: View {
    let session: RemoteSession
    let button: PointerButton
    /// Too narrow for the symbol beside the name.
    let stacked: Bool
    @GestureState private var isDown = false

    private var name: String { button == .left ? "Click" : "Right Click" }
    private var symbol: String { button == .left ? "cursorarrow.click" : "contextualmenu.and.cursorarrow" }

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.white.opacity(isDown ? 0.3 : 0.1))
            .overlay {
                let arrangement = stacked ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 8))
                ViewThatFits {
                    arrangement {
                        Image(systemName: symbol)
                        Text(name).lineLimit(1)
                    }
                    Image(systemName: symbol)
                }
                .padding(6)
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                .accessibilityHidden(true)
                .font((stacked ? Font.footnote : .subheadline).weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).updating($isDown) { _, down, _ in down = true })
            .onChange(of: isDown) { _, down in session.pointer.button(button, down: down) }
            // Folded or turned while it was held.
            .onDisappear { session.pointer.letGo(button) }
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { session.pointer.click(button) }
    }
}

private struct NoticeView: View {
    let notice: RemoteSession.Notice
    let compact: Bool
    let perform: (RemoteSession.Notice.Action) -> Void

    var body: some View {
        VStack(spacing: compact ? 6 : 10) {
            if !compact || notice.action == nil {
                Image(systemName: notice.symbol)
                    .font(.system(size: compact ? 22 : 30, weight: .medium))
                    .symbolEffect(.pulse, isActive: notice.busy)
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.bottom, 2)
            }
            Text(notice.title).font(.headline)
            Text(notice.detail)
                .font(compact ? .footnote : .subheadline)
                .foregroundStyle(.white.opacity(0.72))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let action = notice.action {
                Button(title(action)) { perform(action) }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .background(.white, in: .capsule)
                    .buttonStyle(PressedStyle())
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: 340)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
    }

    private func title(_ action: RemoteSession.Notice.Action) -> String {
        switch action {
        case .reconnect: "Connect"
        case .wake: "Wake"
        case .password: "Enter Password"
        case .trustCertificate: "Trust New Certificate"
        }
    }
}

private struct Pill: View {
    let symbol: String?
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            if let symbol { Image(systemName: symbol) }
            Text(text).monospacedDigit().multilineTextAlignment(.center)
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Color(white: 0.16).opacity(0.94), in: .capsule)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// The computer on screen asks for something: answered without leaving it.
private struct ApprovalBanner: View {
    let session: RemoteSession
    @Environment(AppModel.self) private var model

    var body: some View {
        if let approvals = model.session {
            Watcher(session: session, approvals: approvals, center: approvals.center) { model.overSession = $0 }
        }
    }

    private struct Watcher: View {
        let session: RemoteSession
        let approvals: ApproverSession
        @ObservedObject var center: ApprovalCenter
        let open: (OpenRequest) -> Void

        private var pending: OpenRequest? { center.requests.first { session.asks($0) && $0.isPending && approvals.sent[$0.id] == nil } }

        var body: some View {
            Group {
                if let request = pending {
                    Button { open(request) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: ApprovalSummary.symbol(request.ask.kind)).font(.system(size: 17, weight: .semibold))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(request.ask.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text("Code \(request.verified.code)").font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.7))
                            }
                            Spacer(minLength: 8)
                            Text("Review").font(.subheadline.weight(.semibold)).foregroundStyle(.black)
                                .padding(.horizontal, 14).frame(height: 34).background(.white, in: .capsule)
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 8)
                        .padding(.vertical, 8)
                        .background(Color(white: 0.16).opacity(0.96), in: .rect(cornerRadius: 24, style: .continuous))
                    }
                    .buttonStyle(PressedStyle())
                    .frame(maxWidth: 440)
                    .padding(.horizontal, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.9), value: pending?.id)
            .task { await approvals.poll(every: 4) }
        }
    }
}
