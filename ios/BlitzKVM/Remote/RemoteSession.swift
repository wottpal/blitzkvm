import ApprovalKit
import AVFAudio
import JetKVMCore
import Network
import Observation
import RemoteControlKit
import UIKit

/// One session with a computer, from the tap in the list to the last frame.
@MainActor @Observable
final class RemoteSession: Identifiable {
    /// What the picture waits for, in words, with what can be done about it.
    struct Notice: Equatable {
        enum Action: Equatable { case reconnect, wake, password, trustCertificate }
        var title: String
        var detail: String
        var symbol: String
        var busy = true
        var action: Action?
    }

    nonisolated let id: String
    private(set) var device: Device
    private(set) var snapshot = SessionSnapshot(Phase: "idle", Status: "")
    private(set) var notice: Notice?
    /// "LAN", "Tailscale", ...: the way the picture takes, and the round trip.
    private(set) var route: String?
    private(set) var roundTrip: Int?
    private(set) var videoSize = CGSize.zero
    /// The prompt on screen (Login.prompt).
    var prompt: Int?
    private(set) var wrongPassword = false
    /// A short confirmation over the picture.
    private(set) var toast: String?
    private(set) var hasPicture = false

    let pointer = RemotePointer()
    let keyboard = RemoteKeyboard()
    @ObservationIgnored let stage: StageView
    @ObservationIgnored private let computers: Computers
    @ObservationIgnored private let engine = EngineProcess()
    @ObservationIgnored private let bridge = EngineBridge()
    @ObservationIgnored private let decoder = VideoDecoder()
    @ObservationIgnored private let audio = AudioPlayer()
    @ObservationIgnored private var refresh: StillRefresh!
    @ObservationIgnored private var address: String
    @ObservationIgnored private var chosenLayout: String?
    @ObservationIgnored private var password: String?
    @ObservationIgnored private var login = Login()
    @ObservationIgnored private var roaming: AddressRoaming
    @ObservationIgnored private var probe: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var networkKey: String?
    @ObservationIgnored private var path: String?
    @ObservationIgnored private var connectedAt = 0.0
    @ObservationIgnored private let shownAt = Locked(0.0)
    @ObservationIgnored private var waitingSince: Double?
    @ObservationIgnored private var resizeUntil = 0.0
    @ObservationIgnored private var displayWork: Task<Void, Never>?
    /// This session gave the computer its display size.
    @ObservationIgnored private var fittedHere = false
    /// The engine's session that `connect` replaced: what it still says is
    /// about the past.
    @ObservationIgnored private var replaced: Int64 = 0
    @ObservationIgnored private var connectID: Int64 = 0
    @ObservationIgnored private var approvalsTask: Task<Void, Never>?
    @ObservationIgnored private var lastInput = 0.0
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var suspendTask: Task<Void, Never>?
    @ObservationIgnored private var leftAt: Date?

    var isConnected: Bool { snapshot.Phase == "connected" }
    var system: RemoteSystem { device.profile == .pc ? .pc : .mac }
    /// Whether an approval request is this computer's.
    func asks(_ request: OpenRequest) -> Bool { computers.device(broker: request.brokerID, target: request.ask.target)?.id == device.id }
    /// Movements instead of positions, for a BIOS that knows no other mouse.
    /// They can't go where a finger points, so the picture is a trackpad.
    var relativePointer = false { didSet { pointer.relative = relativePointer } }
    /// The computer's display has a size from this app.
    var isFitted: Bool { computers.preferences[device.id]?.originalEDID != nil }
    /// Long enough without a connection to say so: what steers it dims.
    var isAway: Bool { !isConnected && notice != nil }

    static var playsSound: Bool {
        get { UserDefaults.standard.bool(forKey: "playsSound") }
        set { UserDefaults.standard.set(newValue, forKey: "playsSound") }
    }

    init(device: Device, computers: Computers) {
        id = device.id
        self.device = device
        self.computers = computers
        address = device.addresses.first ?? ""
        password = computers.password(of: device)
        roaming = AddressRoaming(current: address, answered: false, at: Self.now)
        stage = StageView(pointer: pointer)
        refresh = StillRefresh(engine: engine)
        wire()
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func wire() {
        engine.delegate = bridge
        #if DEBUG
        // The emulator's live test picture is H.264 only: launch with -h264 YES.
        EngineProcess.offerH265 = !UserDefaults.standard.bool(forKey: "h264")
        #endif
        let decoder = decoder, audio = audio, shownAt = shownAt, refresh = refresh!, engine = engine
        bridge.onVideo = { decoder.decode($0, annexB: $1) }
        bridge.onAudio = { audio.receive($0) }
        bridge.onSnapshot = { [weak self] in self?.update($0) }
        bridge.onStats = { [weak self] in self?.update(stats: $0) }
        bridge.onRestart = { [weak self] in
            decoder.reset()
            guard let self, !self.ended else { return }
            // The new engine connects by itself; until then there is no
            // session, for the views neither.
            self.setLive(false)
            self.prompt = nil
            if self.isConnected { self.audio.streamEnded() }
            self.snapshot = SessionSnapshot(Phase: "reconnecting", Status: "")
            self.tick()
        }
        bridge.onCommandFailed = { [weak self] id, error in
            guard let self, id == self.connectID else { return }
            // Refused before it began: the address can't be used.
            self.snapshot = SessionSnapshot(Phase: "fatal_error", Status: "\(self.address): \(error)")
            self.tick()
        }
        decoder.onKeyframeNeeded = { engine.requestKeyframe() }
        let video = stage.video
        decoder.onFrame = { [weak self] buffer, header in
            let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
            let shown = video?.display(buffer)
            shownAt.withLock { $0 = Self.uptime() }
            if let shown { refresh.frameShown(width: Int(size.width), height: Int(size.height), changed: shown.visible, keyframe: header.keyframe) }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.pictureArrived(size) } }
        }
        pointer.send = { engine.write($0) }
        keyboard.send = { engine.write($0) }
        let input: () -> Void = { [weak self] in
            guard let self else { return }
            self.lastInput = Self.now
            self.refresh.inputSent(keysHeld: self.keyboard.keysHeld)
            self.stage.video?.inputSent()
        }
        pointer.onInput = input
        keyboard.onInput = input
        pointer.onClick = { [weak self] in
            self?.keyboard.consumeModifiers()
            // Typing goes on somewhere else now.
            self?.stage.capture.forgetTyped()
        }
        keyboard.onKey = { [weak self] in self?.stage.capture.forgetTyped() }
        pointer.onSwipe = { [weak self] in self?.swipe($0) }
        pointer.naturalScrolling = !device.invertScroll
        let capture = stage.capture
        capture.typedLength = { [weak self] in self?.keyboard.table.typedLength(of: $0) ?? 1 }
        capture.onEdit = { [weak self] in self?.keyboard.apply($0) }
        capture.onKey = { [weak self] usage, pressed in
            guard let self else { return }
            // A connected keyboard has ⌘ where a PC has Ctrl's job.
            let usage = self.device.profile.apply(usage)
            if pressed { self.keyboard.press(usage, from: .hardware) } else { self.keyboard.release(usage, from: .hardware) }
        }
        keyboard.use(layout: nil, system: system)
    }

    private nonisolated static func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

    // MARK: Connecting

    func start() {
        do { try engine.start() } catch {
            notice = Notice(title: "The session couldn't start", detail: error.localizedDescription, symbol: "exclamationmark.triangle", busy: false)
            return
        }
        applySound()
        UIApplication.shared.isIdleTimerDisabled = true
        notice = connecting
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        watchNetwork()
        find()
    }

    /// The first connection goes to whichever address answers.
    private func find() {
        probe?.cancel()
        let order = roaming.order(device.addresses, at: Self.now), device = device
        probe = Task {
            let result = await AddressProbe.choose(addresses: order, expectedDeviceID: device.deviceID,
                                                   fetch: AddressProbe.httpFetch(certSHA256: device.certificateSHA256))
            guard !Task.isCancelled, !ended else { return }
            probe = nil
            if case .success(let answer) = result {
                roaming.moved(to: answer.address, at: Self.now)
                address = answer.address
            }
            // Without an answer, the engine says why it can't connect.
            connect()
        }
    }

    private func connect() {
        guard !suspended, !ended else { return }
        // What was meant for the session before must not reach this one.
        dropInput()
        if isConnected { audio.streamEnded() }
        replaced = snapshot.ConnectedAt ?? 0
        snapshot = SessionSnapshot(Phase: "connecting", Status: "")
        decoder.reset()
        connectID = engine.connect(baseURL: address, password: login.password(for: address) ?? password, deviceID: device.deviceID,
                                   certSHA256: device.certificateSHA256 ?? login.certificate(for: address),
                                   autoQuality: device.adaptiveQuality, qualityLevel: device.qualityLevel, clientRefresh: true,
                                   audio: Self.playsSound, enableDeviceAudio: Self.playsSound, gateInput: true)
    }

    private func update(_ new: SessionSnapshot) {
        guard !ended, !suspended, replaced == 0 || new.ConnectedAt != replaced else { return }
        let was = snapshot
        snapshot = new
        refresh.update(new)
        keyboard.use(layout: chosenLayout ?? new.KeyboardLayout.flatMap { $0.isEmpty ? nil : $0 }, system: system)
        if new.Phase != was.Phase { AppLog.log("\(device.name): \(new.Phase) (\(new.Status))") }
        if new.Phase == "auth_failed", was.Phase != "auth_failed", !new.Status.contains("locked") {
            wrongPassword = login.password(for: address) != nil || password != nil
            login.asked(at: address, certificate: new.MetCertSHA256)
            prompt = login.prompt
        }
        // The prompt is the attempt's that asked.
        if new.Phase != "auth_failed", prompt != nil { prompt = nil }
        if new.Phase == "connected", was.Phase != "connected" || new.ConnectedAt != was.ConnectedAt {
            // Also after a drop too short to be seen.
            dropInput()
            connected()
        }
        if new.Phase != "connected", was.Phase == "connected" {
            dropInput()
            audio.streamEnded()
        }
        if new.Phase == "connected" { learnIdentity(new) }
        tick()
    }

    private func connected() {
        connectedAt = Self.now
        roaming.connected()
        // From here on, and no key sooner: what was still under way for the
        // session before ends in the engine.
        engine.send(command: EngineCommand(cmd: "acceptInput", connectedAt: snapshot.ConnectedAt))
        setLive(true)
        prompt = nil
        // Kept only once the JetKVM took it, and again should that have
        // failed the last time.
        let accepted = login.accepted(at: address)
        if let accepted { password = accepted }
        if let password, accepted != nil || computers.password(of: device) != password { computers.setPassword(password, of: device) }
        device.lastConnected = Date()
        saveDevice()
        // Left behind by a session that ended without putting it back (the
        // app was closed). One that was only paused keeps its size.
        if !fittedHere { restoreDisplay() }
        learnApprovals()
    }

    /// Which requests are about this computer: its JetKVM's broker and, once
    /// that has spoken up, the computer's own daemon behind it.
    private func learnApprovals() {
        approvalsTask?.cancel()
        let session = snapshot.ConnectedAt
        approvalsTask = Task {
            while !Task.isCancelled {
                let state = try? await call("getApprovalsState", as: DeviceApprovals.self)
                guard !Task.isCancelled, !ended, isConnected, snapshot.ConnectedAt == session else { return }
                // Unsure is no: it's asked again.
                computers.update(device.id) {
                    $0.brokerID = state?.enabled == true ? state?.broker.id : nil
                    $0.targetID = state?.enabled == true ? state?.target : nil
                }
                try? await Task.sleep(for: .seconds(state?.enabled == true ? 15 : 60))
            }
        }
    }

    private func learnIdentity(_ s: SessionSnapshot) {
        if let id = s.DeviceID, !id.isEmpty, device.deviceID == nil {
            device.deviceID = id
            engine.pin(deviceID: id)
            computers.learned(deviceID: id, for: device.id)
        }
        if let cert = s.CertSHA256, !cert.isEmpty, device.certificateSHA256 == nil {
            device.certificateSHA256 = cert
            engine.pin(certSHA256: cert)
            saveDevice()
        }
    }

    /// Edits made elsewhere (its name) stay.
    private func saveDevice() {
        guard var saved = computers.device(device.id) else { return }
        saved.certificateSHA256 = device.certificateSHA256
        saved.lastConnected = device.lastConnected
        computers.save(saved)
        device = saved
    }

    func submit(password: String, for prompt: Int) {
        self.prompt = nil
        // Typed for another prompt, or another address answers by now: it's
        // asked again.
        _ = login.submit(password, for: prompt, to: address)
        // A second wrong one is news again.
        snapshot = SessionSnapshot(Phase: "connecting", Status: "")
        notice = connecting
        connect()
    }

    func perform(_ action: Notice.Action) {
        switch action {
        case .reconnect:
            snapshot = SessionSnapshot(Phase: "idle", Status: "")
            notice = waitReason()
            find()
        case .wake: wake()
        case .password: prompt = login.prompt
        case .trustCertificate:
            device.certificateSHA256 = nil
            login.end()
            saveDevice()
            connect()
        }
    }

    private func setLive(_ on: Bool) {
        pointer.isLive = on
        keyboard.isLive = on
        stage.capture.forgetTyped()
    }

    /// Ends every press and forgets what waits to be typed, here and, while
    /// it's still there, on the remote computer.
    private func dropInput() {
        guard pointer.isLive || keyboard.isLive else { return }
        keyboard.releaseAll()
        pointer.releaseAll()
        setLive(false)
    }

    // MARK: Every quarter second

    private func tick() {
        guard !ended else { return }
        roam()
        let reason = suspended ? nil : waitReason()
        guard let reason else {
            waitingSince = nil
            if notice != nil { notice = nil }
            return
        }
        let since = waitingSince ?? Self.now
        waitingSince = since
        // A hiccup that's over in a moment needs no words.
        if notice != nil || !hasPicture || Self.now - since >= 0.7, notice != reason { notice = reason }
    }

    private var connecting: Notice {
        Notice(title: "Connecting to \(device.name)", detail: address, symbol: "antenna.radiowaves.left.and.right")
    }

    private func waitReason() -> Notice? {
        let name = device.name
        switch snapshot.Phase {
        case "connected": break
        case "paused":
            return Notice(title: "Session paused", detail: "Connecting again ends any other session with \(name).", symbol: "pause.circle.fill", busy: false, action: .reconnect)
        case "idle", "connecting":
            return hasPicture ? Notice(title: "Reconnecting", detail: "Picking up where you left.", symbol: "arrow.triangle.2.circlepath") : connecting
        case "rebooting":
            return Notice(title: "The JetKVM is restarting", detail: "\(name) keeps running. The picture comes back by itself.", symbol: "restart")
        case "reconnecting", "disconnected":
            if !hasPicture, connectedAt == 0 {
                return Notice(title: "\(name) doesn't answer", detail: "Is the JetKVM on, and this iPhone in its network or VPN? Still trying \(address).",
                              symbol: "wifi.exclamationmark")
            }
            return Notice(title: "Reconnecting", detail: "The connection to \(name) dropped.", symbol: "arrow.triangle.2.circlepath")
        case "other_session":
            return Notice(title: "In use elsewhere", detail: "Another app or browser took over \(name). Connecting again ends that session.",
                          symbol: "person.2.fill", busy: false, action: .reconnect)
        case "auth_failed":
            guard snapshot.Status.contains("locked") else { return prompt != nil ? nil : Notice(title: "Password needed", detail: "\(name)'s JetKVM asks for its password.", symbol: "lock.fill", busy: false, action: .password) }
            return Notice(title: "Too many wrong passwords", detail: snapshot.Status.prefix(1).uppercased() + snapshot.Status.dropFirst() + ".",
                          symbol: "lock.fill", busy: false, action: .reconnect)
        default:
            if snapshot.Status.contains("certificate changed") {
                return Notice(title: "Different certificate", detail: "Someone may be intercepting the connection, or the JetKVM's certificate was renewed. No password was sent. Trust it only if you renewed it.",
                              symbol: "exclamationmark.shield.fill", busy: false, action: .trustCertificate)
            }
            return Notice(title: "Stopped connecting", detail: snapshot.Status.prefix(1).uppercased() + snapshot.Status.dropFirst() + ".",
                          symbol: "exclamationmark.triangle.fill", busy: false, action: .reconnect)
        }
        let now = Self.now, picture = shownAt.withLock { $0 }, last = max(picture, connectedAt)
        guard now - last > 0.4 else { return nil }
        if now < resizeUntil {
            return Notice(title: "Resizing the display", detail: "\(name) detects its new screen size. This takes a few seconds.", symbol: "arrow.up.left.and.arrow.down.right")
        }
        if let signal = snapshot.VideoSignal, !signal.isEmpty, signal != "ready" {
            return Notice(title: "No picture from \(name)", detail: "It's asleep, switched off, or its HDMI cable is unplugged.", symbol: "display.trianglebadge.exclamationmark",
                          busy: false, action: .wake)
        }
        if picture < connectedAt {
            let slow = now - connectedAt > 5
            return Notice(title: "Starting the picture", detail: slow ? "Connected, but no picture yet. \(name) may be asleep." : "Connected to \(name).",
                          symbol: "play.display", action: slow ? .wake : nil)
        }
        guard now - last > 1.6 else { return nil }
        return Notice(title: "Waiting for the picture", detail: "The connection is slow or paused.", symbol: "hourglass", action: now - last > 6 ? .wake : nil)
    }

    private func pictureArrived(_ size: CGSize) {
        if !hasPicture {
            hasPicture = true
            // For the list, should the app end without a word.
            Task {
                try? await Task.sleep(for: .seconds(2))
                if !ended { await keepPicture() }
            }
        }
        guard size != videoSize else { return }
        videoSize = size
        resizeUntil = 0
        pointer.setContent(size)
    }

    private func update(stats: [String: Any]) {
        refresh.update(stats: stats)
        path = stats["Path"] as? String
        let rtt = stats["RoundTripMs"] as? Double ?? 0
        pointer.latency = 0.07 + rtt / 1000
        let name: String? = switch path {
        case "lan": "LAN"
        case "tailscale": "Tailscale"
        case "vpn": "VPN"
        case "internet": "Internet"
        default: nil
        }
        if route != name { route = name }
        let ms = rtt > 0 ? Int(rtt.rounded()) : nil
        if roundTrip != ms { roundTrip = ms }
    }

    // MARK: Addresses

    private func roam() {
        let now = Self.now
        let state = AddressRoaming.Session(phase: snapshot.Phase, path: path)
        guard probe == nil, !suspended, connectedAt > 0 || snapshot.Phase != "idle",
              roaming.probeDue(device.addresses, session: state, at: now) else { return }
        let order = roaming.order(device.addresses, at: now), device = device
        probe = Task {
            let result = await AddressProbe.choose(addresses: order, expectedDeviceID: device.deviceID,
                                                   fetch: AddressProbe.httpFetch(certSHA256: device.certificateSHA256))
            guard !Task.isCancelled, !ended, !suspended else { return }
            probe = nil
            let now = Self.now
            let state = AddressRoaming.Session(phase: snapshot.Phase, path: path)
            switch roaming.decide(device.addresses, answer: try? result.get().address, session: state, at: now) {
            case .stay: break
            case .reconnect: engine.send(command: EngineCommand(cmd: "reconnect"))
            case .move(let to):
                // Not in the middle of a word or a drag: the next probe asks
                // again.
                guard !isConnected || (now - lastInput >= 2 && !keyboard.keysHeld && !pointer.isDragging) else { return }
                AppLog.log("\(device.name): from \(address) to \(to)")
                roaming.moved(to: to, at: now)
                address = to
                connect()
            }
        }
    }

    private func watchNetwork() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let interfaces = path.availableInterfaces.filter { $0.type != .other && $0.type != .loopback }.map(\.name)
            let key = Set(path.gateways.map { "\($0)" } + interfaces).sorted().joined(separator: " ")
            MainActor.assumeIsolated {
                guard let self else { return }
                if let old = self.networkKey, old != key { self.roaming.networkChanged(at: Self.now) }
                self.networkKey = key
            }
        }
        monitor.start(queue: .main)
        self.monitor = monitor
    }

    // MARK: Leaving and coming back

    /// The app isn't in front any more. The picture stops at once, and iOS
    /// gives the connection a little longer, for a quick look elsewhere.
    func leave() {
        guard !ended, leftAt == nil else { return }
        leftAt = Date()
        dropInput()
        decoder.paused = true
        engine.setVideoPaused(true)
        audio.setEnabled(false)
        background = UIApplication.shared.beginBackgroundTask(withName: "Session") { [weak self] in
            // Time is up: this must be over when it returns.
            MainActor.assumeIsolated {
                self?.suspend()
                self?.endBackground()
            }
        }
        guard background != .invalid else { return suspend() }
        suspendTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.suspend()
            // The goodbye reaches the JetKVM before iOS stops the app.
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { self?.endBackground() }
        }
    }

    /// Ends the connection cleanly, so the JetKVM is free for others and the
    /// iPhone's battery isn't used.
    private func suspend() {
        guard !suspended, !ended else { return }
        suspended = true
        dropInput()
        probe?.cancel()
        probe = nil
        engine.send(command: EngineCommand(cmd: "disconnect"))
    }

    private func endBackground() {
        suspendTask?.cancel()
        suspendTask = nil
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    /// Sessions that go on by themselves after a pause. One that ended for a
    /// reason (someone else took over, a wrong password) waits for the
    /// person.
    private static let resumable: Set<String> = ["idle", "connecting", "connected", "reconnecting", "disconnected", "rebooting"]

    func comeBack() {
        guard !ended, let left = leftAt else { return }
        leftAt = nil
        endBackground()
        decoder.paused = false
        engine.setVideoPaused(false)
        applySound()
        guard suspended else {
            // Never cut off: the same session goes on.
            if isConnected { setLive(true) }
            return
        }
        suspended = false
        guard Self.resumable.contains(snapshot.Phase) else { return }
        connectedAt = 0
        if Date().timeIntervalSince(left) > 600 {
            // Someone may work there by now: ask before taking over.
            snapshot = SessionSnapshot(Phase: "paused", Status: "")
            return tick()
        }
        snapshot = SessionSnapshot(Phase: "idle", Status: "")
        find()
    }

    /// Over, at once: from here on it sends no input, and nothing it still
    /// has to do touches what the next session uses.
    func close() {
        guard !ended else { return }
        dropInput()
        ended = true
        timer?.invalidate()
        monitor?.cancel()
        probe?.cancel()
        approvalsTask?.cancel()
        toastTask?.cancel()
        refresh.stop()
        audio.stop()
        endBackground()
        stage.capture.tearDown()
        keyboard.tearDown()
        pointer.tearDown()
        UIApplication.shared.isIdleTimerDisabled = false
        if Self.playsSound { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        // Holds the session until the computer has its display back, also
        // when the app is left right after.
        var time = UIBackgroundTaskIdentifier.invalid
        let engine = engine
        func finish() {
            engine.stop()
            guard time != .invalid else { return }
            UIApplication.shared.endBackgroundTask(time)
            time = .invalid
        }
        time = UIApplication.shared.beginBackgroundTask(withName: "Close") { MainActor.assumeIsolated { finish() } }
        Task {
            await keepPicture()
            // A change under way first: only then is it known what to undo.
            await displayWork?.value
            restoreDisplay()
            await displayWork?.value
            finish()
        }
    }

    /// The app is about to leave the screen: the GPU is still at hand.
    func aboutToLeave() {
        guard !ended, isConnected else { return }
        Task { await keepPicture() }
    }

    private func keepPicture() async {
        guard hasPicture, let image = await stage.thumbnail() else { return }
        computers.setPicture(image, for: device.id)
    }

    // MARK: Actions

    func show(_ text: String, for seconds: Double = 2.2) {
        toastTask?.cancel()
        toast = text
        toastTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { toast = nil }
        }
    }

    /// A nudge of the pointer and a tap of Shift wake a sleeping display,
    /// the JetKVM's own signal a suspended computer.
    func wake() {
        guard isConnected else { return }
        engine.write(EngineProtocol.relativePointer(dx: 1, dy: 0, buttons: 0))
        engine.write(EngineProtocol.relativePointer(dx: -1, dy: 0, buttons: 0))
        keyboard.tap(0xE1)
        Task { try? await engine.call("wakeHost") }
        show("Wake signal sent")
    }

    enum Power: String, CaseIterable, Identifiable {
        case press = "power-short", hold = "power-long", reset = "reset"
        var id: String { rawValue }
    }

    var hasPowerControl: Bool { snapshot.ActiveExtension == "atx-power" }

    func power(_ action: Power) {
        Task {
            do {
                try await engine.call("setATXPowerAction", params: .object(["action": .string(action.rawValue)]))
                show(action == .reset ? "Reset pressed" : action == .hold ? "Power button held" : "Power button pressed")
            } catch { show("That didn't work: \(error.localizedDescription)") }
        }
    }

    func setQuality(_ level: String?) {
        device.adaptiveQuality = level == nil
        if let level {
            device.qualityLevel = level
            engine.setQualityLevel(level)
        } else {
            engine.setAutoQuality(true)
        }
        guard var saved = computers.device(device.id) else { return }
        (saved.autoQuality, saved.qualityLevel) = (device.autoQuality, device.qualityLevel)
        computers.save(saved)
    }

    /// The layout the computer uses: the JetKVM keeps it, for everyone who
    /// types through it.
    func setLayout(_ code: String) {
        chosenLayout = code
        keyboard.use(layout: code, system: system)
        Task {
            do { try await engine.call("setKeyboardLayout", params: .object(["layout": .string(code)])) } catch {
                show("The JetKVM didn't take the layout: \(error.localizedDescription)")
            }
        }
    }

    func setSound(_ on: Bool) {
        Self.playsSound = on
        applySound()
        // The JetKVM adds its sound only while a session starts.
        if isConnected {
            notice = Notice(title: "Reconnecting", detail: on ? "For the sound." : "Without the sound.", symbol: "speaker.wave.2")
            connect()
        }
    }

    private func applySound() {
        if Self.playsSound {
            // Beside other apps' sound, and silent with the ring switch.
            try? AVAudioSession.sharedInstance().setCategory(.ambient, options: .mixWithOthers)
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        audio.setEnabled(Self.playsSound)
    }

    private func swipe(_ direction: TouchInterpreter.Direction) {
        // What three fingers do on a Mac's trackpad, and its like on a PC.
        let arrow: UInt8 = switch direction { case .up: HID.up; case .down: HID.down; case .left: HID.right; case .right: HID.left }
        if system == .mac {
            keyboard.chord(.control, arrow)
        } else {
            switch direction {
            case .up: keyboard.chord(.command, HID.tab)
            case .down: keyboard.chord(.command, 0x07) // Win-D
            case .left, .right: keyboard.chord([.control, .command], arrow)
            }
        }
    }

    // MARK: The display's size

    enum Fit: CaseIterable, Identifiable {
        case larger, balanced, more
        var id: Self { self }
        /// How many pixels the desktop gets, whatever its shape: 1280×960
        /// is the middle one upright.
        var pixels: CGFloat { switch self { case .larger: 800_000; case .balanced: 1_230_000; case .more: 1_900_000 } }
        func size(for space: CGSize) -> CGSize {
            // Displays are wide, whatever the picture's place.
            let aspect = min(max(max(space.width, space.height) / min(space.width, space.height), 4 / 3), 2.2)
            let width = (pixels * aspect).squareRoot()
            return CGSize(width: width, height: width / aspect)
        }
    }

    /// The remote display takes the shape of the space its picture has.
    func fitDisplay(_ fit: Fit) {
        let space = pointer.viewport.frame.size
        guard isConnected, space.width > 0, space.height > 0 else { return }
        let wanted = fit.size(for: space)
        let mode = RemoteDisplay.mode(fitting: Double(wanted.width), Double(wanted.height), refresh: 60)
        changeDisplay { [self] in
            guard !ended else { return }
            let hex = try await call("getEDID", as: String.self)
            guard !ended else { return }
            guard let current = RemoteDisplay.bytes(hex: hex) else { throw RemoteDisplay.EDIDError.invalid }
            // Remembered on disk first: without it, nobody could undo this.
            guard computers.update(device.id, { if $0.originalEDID == nil { $0.originalEDID = hex } }) else {
                throw EngineError(message: "this iPhone couldn't note the original size")
            }
            let edid = try RemoteDisplay.edid(current, advertising: mode.size, refresh: mode.refresh)
            resizeUntil = Self.now + 15
            try await call("setEDID", params: .object(["edid": .string(RemoteDisplay.hex(edid))]))
            fittedHere = true
        }
    }

    /// Back to the display the computer had.
    func restoreDisplay() {
        guard isConnected, computers.preferences[device.id]?.originalEDID != nil else { return }
        changeDisplay { [self] in
            guard let original = computers.preferences[device.id]?.originalEDID else { return }
            resizeUntil = Self.now + 15
            try await call("setEDID", params: .object(["edid": .string(original)]))
            computers.update(device.id) { $0.originalEDID = nil }
            fittedHere = false
        }
    }

    /// One change of the display after the other, in the order asked for.
    private func changeDisplay(_ change: @escaping () async throws -> Void) {
        let before = displayWork
        displayWork = Task {
            await before?.value
            do { try await change() } catch {
                resizeUntil = 0
                AppLog.log("\(device.name): display: \(error.localizedDescription)")
                if !ended { show("The display couldn't be resized: \(error.localizedDescription)") }
            }
        }
    }

    /// A call that ends after `seconds`, answered or not.
    private func call<T: Decodable & Sendable>(_ method: String, params: JSONValue? = nil, within seconds: Double = 4, as type: T.Type) async throws -> T {
        let engine = engine
        return try await withCheckedThrowingContinuation { continuation in
            var done = false
            func finish(_ result: Result<T, Error>) {
                guard !done else { return }
                done = true
                continuation.resume(with: result)
            }
            Task {
                do { finish(.success(try await engine.call(method, params: params, as: type))) } catch { finish(.failure(error)) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                finish(.failure(EngineError(message: "the JetKVM didn't answer")))
            }
        }
    }

    private func call(_ method: String, params: JSONValue) async throws {
        _ = try await call(method, params: params, as: JSONValue.self)
    }
}
