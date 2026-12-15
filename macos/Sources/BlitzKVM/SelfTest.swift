import AppKit
import CoreVideo
import JetKVMCore

/// `--selftest N`: connect, run for N seconds, print a JSON report and exit.
/// Against the emulator's test pattern it also measures latency from the
/// timestamp burned into each frame to the moment the frame is decoded.
/// `--crash-engine-after S` kills the helper mid-run to prove recovery.
/// `--hide-after S` minimizes the window for 2 s and measures how soon the
/// picture resumes once it is shown again. `--max-freeze-ms N` fails the run
/// if the picture stood still longer than N ms while the window was visible
/// (a hidden window stops decoding by design, minimized or covered alike).
/// `--set-quality-after S:level,…` changes the stream quality during the run;
/// `--toggle-status-bar-after S` shows or hides the status bar (not saved).
/// `--type-pauses` checks the still refreshes the window asks for while
/// typing (see typePauses). `--expect-audio opus|pcmu|none` plays the
/// device's audio at zero volume and fails unless it came in that codec,
/// decoded and played (or, for none, nothing came).
final class SelfTest {
    private weak var controller: DeviceWindowController?
    private let seconds: Double
    private let crashEngineAfter: Double?
    private let snapshotPath: String?
    var injectInput = false
    var hideAfter: Double?
    var maxFreezeMs: Double?
    var qualityChanges: [(Double, String)] = []
    var toggleStatusBarAfter: Double?
    private var beforeToggle: [String: Any]?
    /// Full screen: plays a closed MacBook whose monitor sleeps and wakes
    /// (see runFullScreenShrink).
    var shrinkFullScreenAfter: Double?
    private var fullScreenReport: [String: Any] = [:]
    private var fullScreenOK = false
    private var shownAt: Date?
    /// Stall overlay changes: seconds into the run, title (nil: hidden).
    private var overlayEvents: [(Double, String?)] = []
    private var resumedAfterShowMs: Double?
    private var inputInjected = false
    /// ⌘ pressed twice captured the keyboard (with --inject-input).
    private var doubleCommandCaptured = false
    /// Also exercises virtual media, the serial console and address probing
    /// through the app's models and windows.
    var exerciseExtras = false
    /// `--setup`: the JetKVM Setup action to run (see Options.setup).
    var setupAction: String?
    var setupSnapshotPath: String?
    /// Sends the wake-only signal a second into the run (a sleeping target).
    var wake = false
    /// Once the window refreshes still pictures itself (an emulator with
    /// --refresh-regions --still-screen), types two short bursts, with a
    /// pause after each, through the window's input path (without capturing
    /// this Mac's keyboard). Passes when each pause brought one region
    /// refresh that covers what the burst changed, nothing came while
    /// typing, and the long pause at the end brought a full refresh (the
    /// emulator on this Mac is a LAN-like link).
    var typePauses = false
    var expectAudio: String?
    private struct Burst {
        var first: Double
        var last: Double
        /// The picture before the burst and once its refresh came.
        var before: CVPixelBuffer?
        var changed: PixelRect?
    }
    private var bursts: [Burst] = []
    private var refreshes: [(at: Double, refresh: RefreshPlanner.Refresh, error: String?)] = []
    private var refreshActiveAt: Double?
    private var latestFrame: CVPixelBuffer?
    private var setupReport: [String: Any]?
    private var clipboardReport: [String: Any]?
    private var setupOK = false
    private var finished = false
    private var extras: [String: Any] = [:]
    private var extrasOK = false
    private let lock = NSLock()
    private var latenciesMs: [Double] = []
    private var decodedFrames = 0
    private var framesAfterCrash = 0
    private var crashed = false
    private var restartReasons: [String] = []
    private var firstFrameAt: Date?
    private var lastFrameAt: Date?
    /// Gaps between decoded frames over 250 ms while the window was visible:
    /// picture freezes.
    private var freezesMs: [Double] = []
    /// Time the window spent hidden (sampled every 50 ms), in total and as
    /// of the last frame.
    private var hiddenSince: Date?
    private var hiddenTotal: TimeInterval = 0
    private var hiddenAtLastFrame: TimeInterval = 0
    private var visibilityTimer: Timer?
    private let started = Date()
    /// The addresses the window used, in turn (roaming moves it).
    private var addresses: [String] = []

    init(controller: DeviceWindowController, seconds: Double, crashEngineAfter: Double?, snapshotPath: String?) {
        self.controller = controller
        self.seconds = seconds
        self.crashEngineAfter = crashEngineAfter
        self.snapshotPath = snapshotPath
        controller.capturesOnRequest = false // only inject() sends input
        controller.input.localShortcuts = { [] } // independent of the operator's shortcut settings
        controller.audio.setMuted(true) // self-tests play no sound
        // Hidden windows stop decoding: stay above other apps' windows, and
        // let the pointer pass through (only inject() sends input).
        controller.window?.level = .floating
        controller.window?.ignoresMouseEvents = true
        // For screenshots of the window: `screencapture -l <number>`.
        AppLog.log("selftest: window number \(controller.window?.windowNumber ?? 0)")
        controller.onFrameDecoded = { [weak self] buffer, header in self?.frameDecoded(buffer, header) }
        controller.onStallOverlay = { [weak self] content in
            guard let self else { return }
            self.overlayEvents.append((Date().timeIntervalSince(self.started), content?.title))
            AppLog.log("selftest: stall overlay \(content?.title ?? "hidden")")
        }
        addresses = [controller.address]
        controller.onAddressMove = { [weak self] address in self?.addresses.append(address) }
        controller.onRestart = { [weak self] reason in
            self?.lock.lock()
            self?.restartReasons.append(reason)
            self?.lock.unlock()
        }
    }

    func start() {
        if let crashEngineAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + crashEngineAfter) { [weak self] in
                self?.lock.lock()
                self?.crashed = true
                self?.lock.unlock()
                self?.controller?.engine.simulateCrash()
            }
        }
        if injectInput {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.inject() }
        }
        if let toggleStatusBarAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + toggleStatusBarAfter) { [weak self] in
                guard let self, let c = self.controller else { return }
                self.beforeToggle = self.windowReport(c)
                AppLog.log("selftest: status bar \(c.isStatusBarVisible ? "hidden" : "shown")")
                c.setStatusBarVisible(!c.isStatusBarVisible)
            }
        }
        if let shrinkFullScreenAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + shrinkFullScreenAfter) { [weak self] in self?.runFullScreenShrink() }
        }
        for (after, level) in qualityChanges {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                AppLog.log("selftest: stream quality \(level)")
                self?.controller?.setQualityLevel(level)
            }
        }
        if let hideAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter) { [weak self] in
                self?.controller?.window?.miniaturize(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter + 2) { [weak self] in
                self?.controller?.window?.deminiaturize(nil)
                self?.lock.lock()
                self?.shownAt = Date()
                self?.lock.unlock()
            }
        }
        if exerciseExtras {
            Task { @MainActor [weak self] in await self?.runExtras() }
        }
        if setupAction != nil {
            Task { @MainActor [weak self] in await self?.runSetup() }
        }
        if wake {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                AppLog.log("selftest: wake signal")
                self?.controller?.wakeComputer()
            }
        }
        if typePauses {
            Task { @MainActor [weak self] in await self?.typeWithPauses() }
        }
        visibilityTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.sampleVisibility() }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.finish() }
    }

    private func sampleVisibility() {
        guard let controller else { return }
        let hidden = controller.decoder.paused
        lock.lock()
        defer { lock.unlock() }
        if hidden, hiddenSince == nil {
            hiddenSince = Date()
        } else if !hidden, let since = hiddenSince {
            hiddenTotal += Date().timeIntervalSince(since)
            hiddenSince = nil
        }
    }

    /// Feeds synthetic AppKit events through the real view handlers: types
    /// "a", Shift+"a", and clicks the middle of the video. The Makefile
    /// checks that the emulator received them.
    private func inject() {
        guard let controller, let window = controller.window else { return }
        let view = controller.videoView!
        func key(_ type: NSEvent.EventType, code: UInt16, chars: String, flags: NSEvent.ModifierFlags = []) -> NSEvent? {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                             isARepeat: false, keyCode: code)
        }
        // ⌘ pressed twice captures the keyboard (focus alone doesn't).
        let wasCaptured = controller.input.captured
        controller.capturesOnRequest = true
        let commandDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
        for flags in [commandDown, [], commandDown, []] {
            if let e = key(.flagsChanged, code: 0x37, chars: "", flags: flags) { view.flagsChanged(with: e) }
        }
        doubleCommandCaptured = !wasCaptured && controller.input.captured
        controller.capturesOnRequest = false
        controller.input.setCaptured(true)
        let shiftDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x2)
        if let e = key(.keyDown, code: 0x00, chars: "a") { view.keyDown(with: e) }
        if let e = key(.keyUp, code: 0x00, chars: "a") { view.keyUp(with: e) }
        if let e = key(.flagsChanged, code: 0x38, chars: "", flags: shiftDown) { view.flagsChanged(with: e) }
        if let e = key(.keyDown, code: 0x00, chars: "A", flags: shiftDown) { view.keyDown(with: e) }
        if let e = key(.keyUp, code: 0x00, chars: "A", flags: shiftDown) { view.keyUp(with: e) }
        if let e = key(.flagsChanged, code: 0x38, chars: "") { view.flagsChanged(with: e) }
        // Cycle forward and back with Command held. Only this test view
        // receives the events, so the operator's Mac never switches apps.
        if let e = key(.flagsChanged, code: 0x37, chars: "", flags: commandDown) { view.flagsChanged(with: e) }
        for flags in [commandDown, commandDown.union(shiftDown)] {
            if flags.contains(.shift), let e = key(.flagsChanged, code: 0x38, chars: "", flags: flags) {
                view.flagsChanged(with: e)
            }
            if let e = key(.keyDown, code: 0x30, chars: "\t", flags: flags) { _ = view.performKeyEquivalent(with: e) }
            if let e = key(.keyUp, code: 0x30, chars: "\t", flags: flags) { view.keyUp(with: e) }
        }
        if let e = key(.flagsChanged, code: 0x38, chars: "", flags: commandDown) { view.flagsChanged(with: e) }
        if let e = key(.flagsChanged, code: 0x37, chars: "") { view.flagsChanged(with: e) }
        let center = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                type == .leftMouseDown ? view.mouseDown(with: e) : view.mouseUp(with: e)
            }
        }
        // A tiny drag followed by a large inertial delta must reach the
        // emulator as exactly one notch. Deliver only to this test view.
        let start = DispatchTime.now().uptimeNanoseconds
        for (index, points) in [Int32(3), 120].enumerated() {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                   wheel1: points, wheel2: 0, wheel3: 0) else { return }
            if index == 1 {
                cg.timestamp = start + 80_000_000
                cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(CGMomentumScrollPhase.begin.rawValue))
            }
            guard let event = NSEvent(cgEvent: cg) else { return }
            view.scrollWheel(with: event)
        }
        inputInjected = true
    }

    private var elapsed: Double { Date().timeIntervalSince(started) }

    /// See typePauses.
    @MainActor
    private func typeWithPauses() async {
        guard let controller else { return }
        controller.stillRefresh.onSent = { [weak self] refresh, error in self?.refreshSent(refresh, error: error) }
        guard await waitUntil(15, { controller.stillRefresh.isActive }) else { return }
        refreshActiveAt = elapsed
        // The start's full refresh comes after a second of stillness.
        try? await Task.sleep(for: .seconds(2))
        for (burst, (keys, pause)) in [(4, 1.5), (3, 0.0)].enumerated() {
            lock.withLock { bursts.append(Burst(first: elapsed, last: elapsed, before: latestFrame)) }
            for i in 0..<keys {
                if i > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                let usage = UInt8(4 + burst * 4 + i) // a, b, c, d, then e, f, g
                controller.input.send(EngineProtocol.key(hid: usage, pressed: true))
                controller.input.send(EngineProtocol.key(hid: usage, pressed: false))
            }
            lock.withLock { bursts[burst].last = elapsed }
            try? await Task.sleep(for: .seconds(pause))
        }
    }

    private func refreshSent(_ refresh: RefreshPlanner.Refresh, error: String?) {
        let at = elapsed
        AppLog.log("selftest: still refresh \(refresh.isFull ? "full" : "\(refresh.rects)") at \(String(format: "%.2f", at)) s\(error.map { ": \($0)" } ?? "")")
        lock.lock()
        defer { lock.unlock() }
        refreshes.append((at, refresh, error))
        // The first region refresh after a burst: what the burst changed.
        if !refresh.isFull, let i = bursts.lastIndex(where: { $0.last < at }), bursts[i].changed == nil,
           let before = bursts[i].before, let now = latestFrame {
            bursts[i].changed = VideoView.changedRect(before, now)
        }
    }

    /// Problems with the refreshes typePauses saw (empty: passed).
    private func refreshProblems() -> [String] {
        var problems: [String] = []
        guard refreshActiveAt != nil else { return ["client refresh never turned on"] }
        guard bursts.count == 2 else { return ["typed \(bursts.count) of 2 bursts"] }
        for (i, burst) in bursts.enumerated() {
            let end = i + 1 < bursts.count ? bursts[i + 1].first : seconds
            if refreshes.contains(where: { $0.at > burst.first && $0.at <= burst.last }) {
                problems.append("burst \(i + 1): a refresh while typing")
            }
            let regions = refreshes.filter { !$0.refresh.isFull && $0.at > burst.last && $0.at < end }
            guard let region = regions.first else {
                problems.append("burst \(i + 1): no region refresh after it")
                continue
            }
            if region.at < burst.last + 0.35 { problems.append("burst \(i + 1): region refresh only \(region.at - burst.last) s after the last key") }
            let covered = region.refresh.rects.reduce(PixelRect.empty) { $0.union($1) }
            if let changed = burst.changed, changed.isEmpty || !covered.contains(changed) {
                problems.append("burst \(i + 1): changed \(changed), refreshed \(region.refresh.rects)")
            } else if burst.changed == nil {
                problems.append("burst \(i + 1): no frames to compare")
            }
        }
        if let last = bursts.last, !refreshes.contains(where: { $0.refresh.isFull && $0.at >= last.last + 2.9 }) {
            problems.append("no full refresh after the long pause")
        }
        problems += refreshes.compactMap { r in r.error.map { "refresh at \(r.at) s failed: \($0)" } }
        return problems
    }

    @MainActor
    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    /// Upload, mount, eject and delete an image; type into the serial
    /// console and read the echo; probe the address with and without the
    /// right certificate pin. Each step is reported.
    @MainActor
    private func runExtras() async {
        guard let controller else { return }
        var ok = true
        func step(_ name: String, _ passed: Bool, _ detail: Any? = nil) {
            extras[name] = detail.map { ["ok": passed, "detail": $0] as [String: Any] } ?? passed
            ok = ok && passed
        }
        guard await waitUntil(10, { controller.snapshot.Phase == "connected" }) else {
            step("connected", false, controller.snapshot.Status)
            return
        }

        // Address probe, with the pinning the device library uses.
        let address = controller.address
        let identity = await AddressProbe.httpFetch(timeout: 3)(address)
        step("probe", identity?.deviceId?.isEmpty == false, identity?.deviceId ?? "no answer")
        if address.hasPrefix("https://") {
            let pin = controller.snapshot.CertSHA256 ?? ""
            step("tlsPinLearned", pin.count == 64, pin)
            let pinned = await AddressProbe.httpFetch(timeout: 3, certSHA256: pin)(address)
            step("probeWithPin", pinned != nil)
            let wrong = await AddressProbe.httpFetch(timeout: 3, certSHA256: String(repeating: "0", count: 64))(address)
            step("probeRefusesWrongPin", wrong == nil)
        }

        // Virtual media through the window's model.
        controller.showVirtualMedia()
        let media = controller.mediaModel
        let name = "selftest-\(ProcessInfo.processInfo.processIdentifier).img"
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        let size = 300 * 1024
        try? Data(repeating: 0x5A, count: size).write(to: file)
        await media.upload(file)
        step("upload", media.files.contains { $0.filename == name && $0.size == Int64(size) }, media.error ?? media.files.map(\.filename))
        if let stored = media.files.first(where: { $0.filename == name }) {
            await media.mount(stored, mode: .cdrom)
            step("mount", media.mounted?.filename == name, media.error ?? "")
            await media.eject()
            step("eject", media.mounted == nil, media.error ?? "")
            await media.delete(stored)
            step("delete", !media.files.contains { $0.filename == name }, media.error ?? "")
        }

        // Serial console: turn the extension on, type, read the echo.
        do {
            try await controller.engine.run(EngineCommand(cmd: "setExtension", text: "serial-console"))
            controller.showSerialConsole()
            try await controller.engine.run(EngineCommand(cmd: "serialSend", text: "selftest-serial\r"))
            let echoed = await waitUntil(5) { controller.serialLog.text.contains("selftest-serial") }
            step("serial", echoed, String(controller.serialLog.text.suffix(80)))
        } catch {
            step("serial", false, error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: file)
        extrasOK = ok
    }

    private func frameDecoded(_ buffer: CVPixelBuffer, _ header: AccessUnitHeader) {
        let now = Date()
        var latency: Double?
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        if let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            if let ms = TimestampBarcode.decode(luma: base.assumingMemoryBound(to: UInt8.self), stride: stride,
                                                width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) {
                latency = now.timeIntervalSince1970 * 1000 - Double(ms)
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        lock.lock()
        decodedFrames += 1
        if typePauses { latestFrame = buffer }
        if firstFrameAt == nil { firstFrameAt = now }
        if let gap = visibleGap(until: now) { freezesMs.append(gap) }
        if let shownAt, resumedAfterShowMs == nil { resumedAfterShowMs = now.timeIntervalSince(shownAt) * 1000 }
        lastFrameAt = now
        hiddenAtLastFrame = hidden(until: now)
        if crashed { framesAfterCrash += 1 }
        if let latency, latency >= 0, latency < 10_000 { latenciesMs.append(latency) }
        lock.unlock()
    }

    /// Seconds the window has been hidden up to `now` (lock held).
    private func hidden(until now: Date) -> TimeInterval {
        hiddenTotal + (hiddenSince.map { now.timeIntervalSince($0) } ?? 0)
    }

    /// How long the picture has stood still since the last frame while the
    /// window was visible, in ms, if that is a freeze (lock held).
    private func visibleGap(until now: Date) -> Double? {
        guard let lastFrameAt else { return nil }
        let gap = now.timeIntervalSince(lastFrameAt) - (hidden(until: now) - hiddenAtLastFrame)
        return gap > 0.25 ? gap * 1000 : nil
    }

    /// What a closed MacBook does to a full-screen window when its monitor
    /// sleeps and wakes: the screens go off, macOS shrinks the window onto
    /// its 1920×1080 placeholder, and when the monitor is back the window
    /// stays that small (it can't be resized in full screen). The window
    /// must fill the screen again, and the remote display must not have
    /// followed the detour.
    private func runFullScreenShrink() {
        guard let c = controller, let window = c.window, let screen = window.screen,
              window.styleMask.contains(.fullScreen) else {
            fullScreenReport["error"] = "the window is not in full screen"
            return
        }
        func size(_ rect: NSRect) -> String { "\(Int(rect.width))x\(Int(rect.height))" }
        let full = window.frame
        let before = c.requestedRemoteMode
        fullScreenReport["screen"] = size(screen.frame)
        fullScreenReport["before"] = size(full)
        fullScreenReport["requestedBefore"] = before?.description ?? "none"
        c.screensChanged(asleep: true)
        let small = NSRect(x: full.midX - full.width / 4, y: full.midY - full.height / 4, width: full.width / 2, height: full.height / 2).integral
        window.setFrame(small, display: true)
        // Off for longer than a screen change takes to settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + RemoteDisplay.screenSettle + 1.5) { [weak self] in
            guard let self else { return }
            // Off: the window keeps the placeholder's size and the remote its own.
            let asleepFrame = window.frame
            let asleepMode = c.requestedRemoteMode
            self.fullScreenReport["whileOff"] = size(asleepFrame)
            self.fullScreenReport["requestedWhileOff"] = asleepMode?.description ?? "none"
            c.screensChanged(asleep: false)
            // Past the settling time and the request's own delay.
            DispatchQueue.main.asyncAfter(deadline: .now() + RemoteDisplay.screenSettle + 1.5) { [weak self] in
                let after = c.requestedRemoteMode
                self?.fullScreenReport["afterWake"] = size(window.frame)
                self?.fullScreenReport["requestedAfterWake"] = after?.description ?? "none"
                self?.fullScreenOK = asleepFrame == small && window.frame == full
                    && before != nil && asleepMode == before && after == before
            }
        }
    }

    private func windowReport(_ c: DeviceWindowController) -> [String: Any] {
        let content = c.window?.contentLayoutRect.size ?? .zero
        var r: [String: Any] = [
            "videoArea": "\(Int(c.videoView.bounds.width))x\(Int(c.videoView.bounds.height))",
            "windowContent": "\(Int(content.width))x\(Int(content.height))",
            "statusBar": c.isStatusBarVisible,
        ]
        if let size = c.videoView.currentVideoSize { r["remoteSize"] = "\(Int(size.width))x\(Int(size.height))" }
        return r
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
    }

    /// Waits for the setup sheet (it opens on connect), lets it check, runs
    /// the action, lets it check again and finishes the run.
    @MainActor private func runSetup() async {
        func until(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !done() {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return true
        }
        guard let action = setupAction,
              await until(30, { controller?.setup?.isSettled == true }), let model = controller?.setup else {
            setupReport = ["error": "the setup sheet didn't settle"]
            return finish()
        }
        AppLog.log("selftest: setup before \(model.report)")
        var ok = true
        // Several actions run in turn: --setup clipboard,clipboard-roundtrip
        for action in action.split(separator: ",").map(String.init) where ok {
            AppLog.log("selftest: setup action \(action)")
            switch action {
            case "check":
                break
            case "install-tailscale":
                model.installTailscale()
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(600) {
                    switch model.tailscale.value {
                    case .needsLogin?, .running?: return !model.tailscale.isWorking
                    default: return model.tailscale.error != nil && !model.tailscale.isWorking
                    }
                } && model.tailscale.error == nil
            case "restart":
                model.restartJetKVM()
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(300) { !model.firmware.isWorking } && model.firmware.error == nil
            case "login":
                model.logIn()
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(60) {
                    switch model.tailscale.value {
                    case .needsLogin(_?)?, .running?: return !model.tailscale.isWorking
                    default: return model.tailscale.error != nil && !model.tailscale.isWorking
                    }
                } && model.tailscale.error == nil
            case let a where a.hasPrefix("install-firmware"):
                // install-firmware (the recommended build), =blitzkvm or =stock
                let kind = a.split(separator: "=").dropFirst().first.flatMap { FirmwareBuild.Kind(rawValue: String($0)) } ?? .blitzkvm
                guard let build = model.builds.first(where: { $0.build.kind == kind })?.build else {
                    ok = false
                    break
                }
                model.installFirmware(build)
                try? await Task.sleep(for: .seconds(1))
                ok = await until(600) { !model.firmware.isWorking } && model.firmware.error == nil
            case let a where a.hasPrefix("change-password="):
                guard let current = model.knownPassword else {
                    ok = false
                    break
                }
                model.changePassword(current: current, to: String(a.dropFirst("change-password=".count)))
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(30) { !model.password.isWorking } && model.password.error == nil
            case let a where a.hasPrefix("browser-access="):
                // browser-access=off or =on (BlitzKVM firmware D16)
                let enabled = a == "browser-access=on"
                guard model.hasBrowserAccessSwitch == true else {
                    ok = false
                    break
                }
                model.setBrowserAccess(enabled)
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(30) { !model.browserAccess.isWorking } && model.browserAccess.value == enabled
            case "remove-password":
                guard let current = model.knownPassword else {
                    ok = false
                    break
                }
                model.removePassword(current: current)
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(30) { !model.password.isWorking } && model.password.value == false
            case let a where a.hasPrefix("password="):
                model.createPassword(String(a.dropFirst("password=".count)))
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(30) { !model.password.isWorking } && model.password.value == true
            case "clipboard":
                model.setUpClipboard()
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(300) { !model.clipboard.isWorking } && model.clipboard.error == nil
                    && model.clipboard.value?.sync != nil
            case "clipboard-on", "clipboard-off":
                model.setClipboardEnabled(action == "clipboard-on")
                ok = controller?.device.clipboardSync?.enabled == (action == "clipboard-on")
            case "clipboard-remove":
                model.removeClipboard()
                try? await Task.sleep(for: .milliseconds(300))
                ok = await until(120) { !model.clipboard.isWorking } && model.clipboard.error == nil
                    && controller?.device.clipboardSync == nil
            case "clipboard-roundtrip":
                ok = await clipboardRoundtrip(until: until)
            case let a where a.hasPrefix("tab="):
                // Device Settings' tab for the snapshots that follow.
                let name = a.dropFirst("tab=".count).lowercased()
                guard let tab = DeviceSettingsTab.allCases.first(where: { $0.rawValue.lowercased().replacingOccurrences(of: " ", with: "") == name })
                else { ok = false; break }
                controller?.showSettings(tab)
                try? await Task.sleep(for: .milliseconds(500))
            case let a where a.hasPrefix("snapshot="):
                // The sheet as it is between two actions.
                model.refresh()
                try? await Task.sleep(for: .seconds(1)) // the checks, then a render
                _ = await until(30) { model.isSettled }
                ok = controller?.writeSetupSnapshot(to: URL(fileURLWithPath: String(a.dropFirst("snapshot=".count)))) == true
            default:
                ok = false
            }
        }
        model.refresh()
        try? await Task.sleep(for: .seconds(1))
        _ = await until(60) { model.isSettled }
        // The run also proves video (after a firmware install: again).
        _ = await until(30) { [weak self] in
            guard let self else { return true }
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.decodedFrames > 0
        }
        setupReport = model.report
        setupOK = ok && model.isSettled
        AppLog.log("selftest: setup after \(model.report)")
        finish()
    }

    /// Clipboard sync both ways: puts a token on this Mac's clipboard, types
    /// a command on the remote Mac that appends "-back" to its clipboard
    /// (the remote's frontmost window must be a shell prompt), and waits for
    /// the result here. This Mac's clipboard text is restored afterwards.
    @MainActor private func clipboardRoundtrip(until: (Double, () -> Bool) async -> Bool) async -> Bool {
        guard let controller, await until(60, { controller.clipboardLive.state == "active" }) else {
            clipboardReport = ["error": "sync didn't become active: \(controller?.clipboardLive.message ?? "")"]
            return false
        }
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            if let saved {
                pasteboard.clearContents()
                pasteboard.setString(saved, forType: .string)
            }
        }
        let token = "BlitzKVM self-test \(UUID().uuidString.prefix(8))"
        pasteboard.clearContents()
        pasteboard.setString(token, forType: .string)
        let sent = Date()
        try? await Task.sleep(for: .seconds(2))
        do {
            try await controller.engine.run(EngineCommand(cmd: "paste", text: "osascript -e 'set the clipboard to (the clipboard) & \"-back\"'\n",
                                                          delay: 20))
        } catch {
            clipboardReport = ["error": "typing on the remote Mac failed: \(error.localizedDescription)"]
            return false
        }
        let ok = await until(20) { pasteboard.string(forType: .string) == token + "-back" }
        clipboardReport = ["token": token, "back": pasteboard.string(forType: .string) ?? "", "ok": ok,
                           "seconds": (Date().timeIntervalSince(sent) * 10).rounded() / 10]
        return ok
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        guard let controller else { _exit(3) }
        lock.lock()
        let decoded = decodedFrames
        let afterCrash = framesAfterCrash
        let latencies = latenciesMs
        let restarts = restartReasons
        let firstFrame = firstFrameAt.map { $0.timeIntervalSince(started) }
        var freezes = freezesMs
        let resumed = resumedAfterShowMs
        if let gap = visibleGap(until: Date()) { freezes.append(gap) }
        let hiddenMs = hidden(until: Date()) * 1000
        lock.unlock()
        let stats = controller.decoder.snapshot()
        var report: [String: Any] = [
            "device": controller.address,
            "addresses": addresses.joined(separator: " > "),
            "phase": controller.snapshot.Phase,
            "status": controller.snapshot.Status,
            "decodedFrames": decoded,
            "presentedFrames": controller.videoView.presentedFrames,
            "unchangedFrames": controller.videoView.unchangedFrames,
            "decodeErrors": stats.errors,
            "keyframes": stats.keyframes,
            "skippedUnits": stats.skipped,
            "codec": controller.currentCodec,
            "lastDecodeMs": stats.lastDecodeMs,
            "engineRestarts": restarts,
            "backingScale": controller.window?.backingScaleFactor ?? 0,
            "layout": ["w": controller.videoView.layout.width, "h": controller.videoView.layout.height, "nearest": controller.videoView.layout.nearest],
        ]
        if let firstFrame { report["firstFrameSeconds"] = firstFrame }
        report["freezes"] = ["count": freezes.count, "longestMs": freezes.max() ?? 0, "totalMs": freezes.reduce(0, +)]
        report["scalingFilter"] = controller.videoView.scalingFilter.rawValue
        report["localPointer"] = controller.videoView.cursorRectPointer?.rawValue ?? "none"
        if let fps = controller.snapshot.VideoFPS { report["remoteRefresh"] = fps }
        if let signal = controller.snapshot.VideoSignal { report["videoSignal"] = signal }
        report["hiddenMs"] = hiddenMs.rounded()
        if hideAfter != nil { report["resumedAfterShowMs"] = resumed ?? -1 }
        report["stallOverlay"] = overlayEvents.map { ["at": ($0.0 * 10).rounded() / 10, "title": $0.1 ?? "hidden"] as [String: Any] }
        report.merge(windowReport(controller)) { $1 }
        if shrinkFullScreenAfter != nil { report["fullScreen"] = fullScreenReport }
        if let beforeToggle { report["beforeStatusBarToggle"] = beforeToggle }
        let longestFreeze = freezes.max() ?? 0
        if let p50 = percentile(latencies, 0.5), let p95 = percentile(latencies, 0.95) {
            report["encodeToDecodeMsP50"] = p50
            report["encodeToDecodeMsP95"] = p95
            report["latencySamples"] = latencies.count
        }
        if crashEngineAfter != nil { report["framesAfterEngineCrash"] = afterCrash }
        if injectInput {
            report["inputInjected"] = inputInjected
            report["doubleCommandCaptured"] = doubleCommandCaptured
        }
        if exerciseExtras {
            report["extras"] = extras
            report["extrasOK"] = extrasOK
        }
        var refreshProblems: [String] = []
        if typePauses {
            lock.lock()
            refreshProblems = self.refreshProblems()
            report["stillRefresh"] = [
                "activeAt": refreshActiveAt ?? -1,
                "bursts": bursts.map { ["first": $0.first, "last": $0.last, "changed": $0.changed.map { "\($0)" } ?? "none"] as [String: Any] },
                "refreshes": refreshes.map { r -> [String: Any] in
                    ["at": (r.at * 100).rounded() / 100, "qp": r.refresh.qp, "frames": r.refresh.frames,
                     "rects": r.refresh.rects.map { [$0.x0, $0.y0, $0.width, $0.height] }, "error": r.error ?? ""]
                },
                "problems": refreshProblems,
            ] as [String: Any]
            lock.unlock()
        }
        if let snapshotPath {
            report["snapshotWritten"] = controller.videoView.writeSnapshot(to: URL(fileURLWithPath: snapshotPath))
        }
        if setupAction != nil {
            report["setup"] = setupReport ?? ["error": "not finished"]
            if let clipboardReport { report["clipboardRoundtrip"] = clipboardReport }
            report["setupOK"] = setupOK
        }
        if let setupSnapshotPath {
            report["setupSnapshotWritten"] = controller.writeSetupSnapshot(to: URL(fileURLWithPath: setupSnapshotPath))
        }
        var audioOK = true
        if let expectAudio {
            let a = controller.audio.finishStats()
            func percentile(_ sorted: [Double], _ p: Double) -> Double {
                sorted.isEmpty ? -1 : (sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] * 100).rounded() / 100
            }
            report["audioCodec"] = a.codec ?? "none"
            report["audioPackets"] = a.packets
            report["audioPlayedFrames"] = a.buffer.playedFrames
            report["audio"] = [
                "bytes": a.bytes, "lost": a.lost, "late": a.late, "decodeErrors": a.decodeErrors, "engineStarts": a.engineStarts,
                "starts": a.buffer.starts, "stalls": a.buffer.stalls, "underruns": a.buffer.underruns,
                "skippedFrames": a.buffer.skippedFrames, "repeatedFrames": a.buffer.repeatedFrames, "overflowFrames": a.buffer.overflowFrames,
                "targetMs": (a.target * 1e4).rounded() / 10,
                // A packet's arrival in the app to its sound at the output.
                "latencyMsP50": percentile(a.delays.map { $0 * 1000 }, 0.5), "latencyMsP95": percentile(a.delays.map { $0 * 1000 }, 0.95),
                "ipcMsP50": percentile(a.ipcMs, 0.5), "ipcMsP95": percentile(a.ipcMs, 0.95),
                "decodeMicrosP50": percentile(a.decodeMicros, 0.5), "decodeMicrosP95": percentile(a.decodeMicros, 0.95),
                "cpuPercent": (a.cpuShare * 1e4).rounded() / 100,
            ] as [String: Any]
            if expectAudio == "none" {
                audioOK = a.packets == 0
            } else {
                audioOK = a.codec?.lowercased() == expectAudio && a.buffer.playedFrames > 0 && a.decodeErrors == 0
            }
            if !audioOK { FileHandle.standardError.write(Data("audio: expected \(expectAudio)\n".utf8)) }
        }
        if let stats = controller.lastStats["stats"] as? [String: Any] ?? Optional(controller.lastStats), !stats.isEmpty {
            report["engineStats"] = stats
        }
        let data = (try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        var ok = decoded > 0 && controller.videoView.presentedFrames > 0
        if crashEngineAfter != nil { ok = ok && afterCrash > 0 && !restarts.isEmpty }
        if exerciseExtras { ok = ok && extrasOK }
        if injectInput { ok = ok && doubleCommandCaptured }
        if setupAction != nil { ok = ok && setupOK }
        if typePauses { ok = ok && refreshProblems.isEmpty }
        if shrinkFullScreenAfter != nil { ok = ok && fullScreenOK }
        ok = ok && audioOK
        if let maxFreezeMs {
            // Hidden time says nothing about freezes; too much makes the run
            // inconclusive (the intended --hide-after pause aside).
            let unintended = hiddenMs - (hideAfter == nil ? 0 : 2000)
            if unintended > seconds * 250 {
                FileHandle.standardError.write(Data("window hidden for \(Int(hiddenMs)) ms of the run: inconclusive\n".utf8))
                ok = false
            } else if longestFreeze > maxFreezeMs {
                FileHandle.standardError.write(Data("picture froze for \(Int(longestFreeze)) ms (limit \(Int(maxFreezeMs)) ms)\n".utf8))
                ok = false
            }
        }
        controller.shutdown()
        AppLog.flush()
        // _exit: skip atexit/static teardown while VideoToolbox and pipe
        // threads are still running (exit() can crash there).
        _exit(ok ? 0 : 1)
    }
}
