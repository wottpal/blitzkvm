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
    var needsPassword = false
    private(set) var wrongPassword = false
    /// A short confirmation over the picture.
    private(set) var toast: String?
    private(set) var isFitted = false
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
    @ObservationIgnored private var unverifiedPassword: String?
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
    @ObservationIgnored private var lastInput = 0.0
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var suspendTask: Task<Void, Never>?
    @ObservationIgnored private var leftAt: Date?

    var isConnected: Bool { snapshot.Phase == "connected" }
    var system: RemoteSystem { device.profile == .pc ? .pc : .mac }
    var brokerID: String? { computers.preferences[device.id]?.brokerID }

    static var playsSound: Bool {
        get { UserDefaults.standard.bool(forKey: "playsSound") }
        set { UserDefaults.standard.set(newValue, forKey: "playsSound") }
    }

    init(device: Device, computers: Computers) {
        id = device.id
        self.device = device
        self.computers = computers
        address = device.addresses.first ?? ""
        password = Keychain.password(account: device.credentialAccount)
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
            self?.setLive(false)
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
        pointer.onClick = { [weak self] in self?.keyboard.consumeModifiers() }
        pointer.onSwipe = { [weak self] in self?.swipe($0) }
        pointer.naturalScrolling = !device.invertScroll
        let capture = stage.capture
        capture.onEdit = { [weak self] in self?.keyboard.apply($0) }
        capture.onKey = { [weak self] usage, pressed in
            guard let self else { return }
            // A connected keyboard has ⌘ where a PC has Ctrl's job.
            let usage = self.device.profile.apply(usage)
            if pressed { self.keyboard.press(usage) } else { self.keyboard.release(usage) }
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
        guard !suspended else { return }
        decoder.reset()
        engine.connect(baseURL: address, password: unverifiedPassword ?? password, deviceID: device.deviceID, certSHA256: device.certificateSHA256,
                       autoQuality: device.adaptiveQuality, qualityLevel: device.qualityLevel, clientRefresh: true,
                       audio: Self.playsSound, enableDeviceAudio: Self.playsSound)
    }

    private func update(_ new: SessionSnapshot) {
        let was = snapshot
        snapshot = new
        refresh.update(new)
        keyboard.use(layout: chosenLayout ?? new.KeyboardLayout.flatMap { $0.isEmpty ? nil : $0 }, system: system)
        if new.Phase != was.Phase { AppLog.log("\(device.name): \(new.Phase) (\(new.Status))") }
        if new.Phase == "auth_failed", was.Phase != "auth_failed", !new.Status.contains("locked") {
            wrongPassword = unverifiedPassword != nil || password != nil
            unverifiedPassword = nil
            needsPassword = true
        }
        if new.Phase == "connected", was.Phase != "connected" { connected() }
        if new.Phase != "connected", was.Phase == "connected" {
            setLive(false)
            audio.streamEnded()
        }
        if new.Phase == "connected" { learnIdentity(new) }
        tick()
    }

    private func connected() {
        connectedAt = Self.now
        roaming.connected()
        setLive(true)
        needsPassword = false
        if let accepted = unverifiedPassword {
            // Kept only once the JetKVM took it.
            password = accepted
            unverifiedPassword = nil
            Keychain.setPassword(accepted, account: device.credentialAccount)
        }
        device.lastConnected = Date()
        saveDevice()
        Task { await restoreDisplayIfLeftBehind() }
        Task {
            if let state = try? await engine.call("getApprovalsState", as: DeviceApprovals.self) {
                computers.update(device.id) { $0.brokerID = state.enabled ? state.broker.id : nil }
            }
        }
    }

    private func learnIdentity(_ s: SessionSnapshot) {
        if let id = s.DeviceID, !id.isEmpty, device.deviceID == nil, computers.mayAdopt(deviceID: id, for: device.id) {
            let before = device.credentialAccount
            device.deviceID = id
            engine.pin(deviceID: id)
            // The password follows the device, whatever its address.
            if let password { Keychain.setPassword(password, account: device.credentialAccount) }
            saveDevice()
            if before != device.credentialAccount { Keychain.deletePassword(account: before) }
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
        saved.deviceID = device.deviceID
        saved.certificateSHA256 = device.certificateSHA256
        saved.lastConnected = device.lastConnected
        computers.save(saved)
        device = saved
    }

    func submit(password: String) {
        unverifiedPassword = password
        needsPassword = false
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
        case .password: needsPassword = true
        case .trustCertificate:
            device.certificateSHA256 = nil
            saveDevice()
            connect()
        }
    }

    private func setLive(_ on: Bool) {
        pointer.isLive = on
        keyboard.isLive = on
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
        case "paused": return notice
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
            guard snapshot.Status.contains("locked") else { return needsPassword ? nil : Notice(title: "Password needed", detail: "\(name)'s JetKVM asks for its password.", symbol: "lock.fill", busy: false, action: .password) }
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
        guard !ended, !suspended, background == .invalid else { return }
        leftAt = Date()
        keyboard.releaseAll()
        pointer.releaseAll()
        decoder.paused = true
        engine.setVideoPaused(true)
        audio.setEnabled(false)
        background = UIApplication.shared.beginBackgroundTask(withName: "Session") { [weak self] in
            MainActor.assumeIsolated { self?.suspend() }
        }
        suspendTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            if !Task.isCancelled { self?.suspend() }
        }
    }

    /// Ends the connection cleanly, so the JetKVM is free for others and the
    /// iPhone's battery isn't used.
    private func suspend() {
        guard !suspended, background != .invalid else { return }
        suspended = true
        setLive(false)
        probe?.cancel()
        probe = nil
        engine.send(command: EngineCommand(cmd: "disconnect"))
        endBackground(after: 0.4)
    }

    private func endBackground(after delay: Double) {
        let task = background
        background = .invalid
        suspendTask?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { UIApplication.shared.endBackgroundTask(task) }
    }

    func comeBack() {
        guard !ended, leftAt != nil else { return }
        let away = leftAt.map { Date().timeIntervalSince($0) } ?? 0
        leftAt = nil
        if background != .invalid { endBackground(after: 0) }
        decoder.paused = false
        engine.setVideoPaused(false)
        applySound()
        guard suspended else { return }
        suspended = false
        connectedAt = 0
        snapshot = SessionSnapshot(Phase: "idle", Status: "")
        if away > 600 {
            // Someone may work there by now: ask before taking over.
            snapshot = SessionSnapshot(Phase: "paused", Status: "")
            notice = Notice(title: "Session paused", detail: "Connecting again ends any other session with \(device.name).", symbol: "pause.circle.fill", busy: false, action: .reconnect)
            return
        }
        find()
    }

    func end() async {
        guard !ended else { return }
        await keepPicture()
        keyboard.releaseAll()
        pointer.releaseAll()
        await restoreDisplay()
        ended = true
        setLive(false)
        timer?.invalidate()
        monitor?.cancel()
        probe?.cancel()
        refresh.stop()
        audio.stop()
        engine.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

    func show(_ text: String) {
        toastTask?.cancel()
        toast = text
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.2))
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
        if isConnected { connect() }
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
        /// Remote pixels per point of the iPhone's screen.
        var density: CGFloat { switch self { case .larger: 1.1; case .balanced: 1.45; case .more: 1.9 } }
    }

    /// The remote display takes the shape of the space its picture has.
    func fitDisplay(_ fit: Fit) {
        let space = pointer.viewport.frame.size
        guard isConnected, space.width > 0 else { return }
        // Mode never gets smaller than 640×400 nor other than wide.
        let shape = CGSize(width: max(space.width, space.height), height: min(space.width, space.height))
        let mode = RemoteDisplay.mode(fitting: Double(shape.width * fit.density), Double(shape.height * fit.density), refresh: 60)
        Task {
            do {
                let hex = try await engine.call("getEDID", as: String.self)
                guard let current = RemoteDisplay.bytes(hex: hex) else { throw RemoteDisplay.EDIDError.invalid }
                computers.update(device.id) { if $0.originalEDID == nil { $0.originalEDID = hex } }
                let edid = try RemoteDisplay.edid(current, advertising: mode.size, refresh: mode.refresh)
                resizeUntil = Self.now + 15
                try await engine.call("setEDID", params: .object(["edid": .string(RemoteDisplay.hex(edid))]))
                isFitted = true
            } catch {
                resizeUntil = 0
                show("The display couldn't be resized: \(error.localizedDescription)")
            }
        }
    }

    /// Back to the display the computer had.
    func restoreDisplay() async {
        guard isConnected, let original = computers.preferences[device.id]?.originalEDID else { return }
        do {
            resizeUntil = Self.now + 15
            let engine = engine
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await engine.call("setEDID", params: .object(["edid": .string(original)])) }
                group.addTask {
                    try await Task.sleep(for: .seconds(3))
                    throw CancellationError()
                }
                try await group.next()
                group.cancelAll()
            }
            computers.update(device.id) { $0.originalEDID = nil }
            isFitted = false
        } catch {
            AppLog.log("\(device.name): the display's size couldn't be restored: \(error.localizedDescription)")
        }
    }

    /// The last session ended without putting the display back (the app was
    /// closed). One that was only paused keeps its size.
    private func restoreDisplayIfLeftBehind() async {
        if !isFitted { await restoreDisplay() }
    }
}
