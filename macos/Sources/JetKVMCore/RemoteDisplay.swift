import Foundation

/// Display modes the JetKVM can advertise so the remote screen takes the
/// window's size ("Match Window"). The device's EDID gets a single detailed
/// timing of that size, and the host adopts it as the display's native mode.
///
/// Limits measured on a JetKVM (TC358749 HDMI bridge, RV1106) with a Mac host
/// (plan section 22):
/// - Two links (plan section 28). Above 33 Hz the bridge sends over CSI at
///   186.25 Mpx/s within its 165 MHz pixel clock: 2432×1004 for a 21:9
///   window at 60 Hz, 3008×1268 at 40 Hz, 1664×700 at 120 Hz (the bridge
///   locks up to 120 Hz). At 33 Hz or less its driver slows the link to
///   109.7 Mpx/s, and a pixel clock just under that streams any width up to
///   3840. Both are limited by the device's capture buffers
///   (`captureMaxBytes`) and its encoder (~160 Mpx/s).
/// - Width a multiple of 16: the device's encoder reads lines at a stride
///   rounded up to 16 pixels, so other widths come out sheared. Height a
///   multiple of 4. An odd height hung the device until it was power-cycled.
/// - The pixel clock stays near 1080p60's. The bridge starts sending each line
///   over CSI once its FIFO holds 300 entries of 2 pixels. A slow HDMI input
///   lets the output overtake it by the line's end (drift: width ×
///   (1 − clock / 186.25 MHz)), and past ~600 pixels the picture breaks into
///   stripes (measured clean up to 651, broken at 755). Lines are padded with
///   blanking to keep the clock up.
/// - Lines are at most 3.75 widths and 4000 pixels long; longer lines reach
///   the bridge but never stream. Small modes are padded vertically instead.
public enum RemoteDisplay {
    public struct Size: Equatable, CustomStringConvertible {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        public var description: String { "\(width)×\(height)" }
    }

    public static let minimum = Size(width: 640, height: 400)
    /// Bounds on each side on the fast link (above 33 Hz), as verified
    /// (3008×1268 at 40 Hz); the pixel clock limits the area within them.
    public static let maximum = Size(width: 3008, height: 1280)
    /// A fast-link line may end at most this many pixels behind the CSI
    /// output (see the type comment): 100 below the largest measured clean.
    static let maxFIFODrift = 550.0
    /// Bounds on the slow link: lines of at most 4000 pixels stream.
    public static let slowLinkMaximum = Size(width: 3840, height: 2160)
    public static let maxPixelClockKHz = 165_000
    /// The encoder (RV1106 VEPU) takes 12.9 ms per 1080p frame.
    static let maxEncodePixelsPerSecond = 160e6
    /// Capture buffers of stock firmware and fork releases before D10.
    public static let defaultCaptureMaxBytes = 1920 * 1080 * 3
    /// Refresh rates offered, fast link then slow link. Above 60 Hz the
    /// picture is smaller, and capture and encoding take less time: key press
    /// to screen 47 ms at 1280×720, 120 Hz, against 76 ms at 2400×1012, 60 Hz.
    public static let refreshRates = [120, 90, 75, 60, 50, 40, 30, 25, 24]

    /// A display mode: size and refresh rate.
    public struct Mode: Equatable, CustomStringConvertible {
        public var size: Size
        public var refresh: Int

        public init(_ size: Size, refresh: Int = 60) {
            self.size = size
            self.refresh = refresh
        }

        public var description: String { "\(size) at \(refresh) Hz" }
    }

    /// The mode for a view of `width`×`height` remote pixels: the same size
    /// rounded down to the steps at `refresh` Hz, or the largest of its shape
    /// that the bridge, the capture buffers and the encoder carry at that
    /// rate. `refresh` nil picks the largest size and then the highest rate
    /// that reaches it (60 Hz whenever the view fits at 60 Hz).
    public static func mode(fitting width: Double, _ height: Double, refresh: Int? = nil,
                            captureMaxBytes: Int = defaultCaptureMaxBytes) -> Mode {
        guard let refresh else {
            let modes = refreshRates.map { mode(fitting: width, height, refresh: $0, captureMaxBytes: captureMaxBytes) }
            let largest = modes.map { $0.size.width * $0.size.height }.max() ?? 0
            // The first (highest rate) within 1 % of the largest size.
            return modes.first { $0.size.width * $0.size.height * 100 >= largest * 99 } ?? modes[0]
        }
        guard width > 0, height > 0 else { return Mode(minimum, refresh: refresh) }
        let bounds = refresh <= slowLinkMaxRefresh ? slowLinkMaximum : maximum
        // The view's size within the bounds (keeping its shape), then ever
        // narrower sizes of that shape until one streams.
        let shrink = max(1, width / Double(bounds.width), height / Double(bounds.height))
        var size = clamped(width / shrink, height / shrink, maximum: bounds)
        let aspect = height / width
        while size.width > minimum.width && !fits(size, refresh: refresh, captureMaxBytes: captureMaxBytes) {
            let w = size.width - widthStep
            let h = Int(Double(w) * aspect) / heightStep * heightStep
            size = Size(width: w, height: min(max(h, minimum.height), bounds.height))
        }
        return Mode(size, refresh: refresh)
    }

    /// Whether `size` streams at `refresh` Hz.
    public static func fits(_ size: Size, refresh: Int, captureMaxBytes: Int = defaultCaptureMaxBytes) -> Bool {
        guard captureBytes(size) <= captureMaxBytes,
              Double(size.width * size.height * refresh) <= maxEncodePixelsPerSecond else { return false }
        if refresh <= slowLinkMaxRefresh {
            let t = slowLinkTiming(for: size, refresh: refresh)
            return size.width <= slowLinkMaximum.width && size.height <= slowLinkMaximum.height
                && t.pixelClockKHz <= Int(slowLinkPixelClockMHz * 1000)
        }
        let t = fastLinkTiming(for: size, refresh: refresh)
        return size.width <= maximum.width && size.height <= maximum.height && t.pixelClockKHz <= maxPixelClockKHz
            && Double(size.width) * (1 - Double(t.pixelClockKHz) / 1000 / fastCSIMegapixels) <= maxFIFODrift
    }
    /// The bytes one captured frame of `size` takes in a capture buffer
    /// (YUYV, 2 bytes per pixel). The capture driver pads a frame to a
    /// multiple of 16 lines: 3168×1320 takes 6336 × 1328 bytes, 25 KiB more
    /// than the fork's 8 MiB buffers. Firmware up to 0.5.11-fork.1 waits for
    /// a buffer that large forever, and the picture never starts.
    public static func captureBytes(_ size: Size) -> Int {
        size.width * 2 * ((size.height + 15) / 16 * 16)
    }
    public static let widthStep = 16
    public static let heightStep = 4

    /// The 60 Hz display size for a view of `width`×`height` remote pixels
    /// (see mode(fitting:)).
    public static func size(fitting width: Double, _ height: Double) -> Size {
        mode(fitting: width, height, refresh: 60, captureMaxBytes: .max).size
    }

    /// `width`×`height` grown to the minimum (keeping its shape) and snapped
    /// down to the steps within the bounds.
    private static func clamped(_ width: Double, _ height: Double, maximum: Size) -> Size {
        var w = width, h = height
        if w < Double(minimum.width) || h < Double(minimum.height) {
            let grow = max(Double(minimum.width) / w, Double(minimum.height) / h)
            w *= grow
            h *= grow
        }
        func snap(_ v: Double, _ step: Int, _ lo: Int, _ hi: Int) -> Int {
            min(max(Int((v + 1e-6) / Double(step)) * step, lo), hi)
        }
        return Size(width: snap(w, widthStep, minimum.width, maximum.width),
                    height: snap(h, heightStep, minimum.height, maximum.height))
    }

    /// A 60 Hz display timing (pixels, lines, kHz).
    public struct Timing: Equatable {
        public var width, height: Int
        public var hBlank, hFrontPorch, hSync: Int
        public var vBlank, vFrontPorch, vSync: Int
        public var pixelClockKHz: Int

        public var hTotal: Int { width + hBlank }
        public var vTotal: Int { height + vBlank }
    }

    /// The bridge's CSI output in megapixels per second (4 lanes, 16 bit per
    /// pixel). Its driver (tc35874x) runs the link at 745 Mbit/s a lane above
    /// 33 Hz and at 438.75 Mbit/s a lane at 33 Hz or less.
    public static let fastCSIMegapixels = 186.25
    public static let slowCSIMegapixels = 109.6875
    /// Refresh rates up to this use the slow link.
    public static let slowLinkMaxRefresh = 33
    /// Pixel clock for slow-link modes: just under the link's drain rate, so
    /// a line's pixels leave the FIFO about as fast as they arrive and any
    /// width streams (2 % margin for clock tolerance).
    static let slowLinkPixelClockMHz = 107.5

    /// The display timing for `size` at `refresh` Hz (pixels, lines, kHz).
    public static func timing(for size: Size, refresh: Int = 60) -> Timing {
        refresh <= slowLinkMaxRefresh ? slowLinkTiming(for: size, refresh: refresh) : fastLinkTiming(for: size, refresh: refresh)
    }

    /// Slow link: minimal horizontal blanking, lines padded vertically so the
    /// pixel clock sits just under the link rate.
    static func slowLinkTiming(for size: Size, refresh: Int) -> Timing {
        let w = size.width, h = size.height, hz = Double(refresh)
        let vSync = cvtVSync(width: w, height: h)
        let hTotal = w + 160
        let lineMicros = Double(hTotal) / slowLinkPixelClockMHz
        let minVTotal = h + max(Int(460 / lineMicros) + 1, 3 + vSync + 6)
        let vTotal = max(minVTotal, Int(slowLinkPixelClockMHz * 1e6 / (hz * Double(hTotal))))
        let clock10kHz = (hz * Double(vTotal) * Double(hTotal) / 1e4).rounded()
        return Timing(width: w, height: h, hBlank: hTotal - w, hFrontPorch: 48, hSync: 32,
                      vBlank: vTotal - h, vFrontPorch: 3, vSync: vSync, pixelClockKHz: Int(clock10kHz) * 10)
    }

    /// CVT 1.2 reduced-blanking vertical timing; lines padded to keep the
    /// pixel clock where the bridge streams cleanly (see the type comment).
    static func fastLinkTiming(for size: Size, refresh: Int) -> Timing {
        let w = size.width, h = size.height, hz = Double(refresh)
        let vSync = cvtVSync(width: w, height: h)
        let minVBlankMicros = 460.0
        let hPeriod = (1e6 / hz - minVBlankMicros) / Double(h)
        var vTotal = h + max(Int(minVBlankMicros / hPeriod) + 1, 3 + vSync + 6)
        var hTotal = w + 160
        // The CSI output (4 lanes, 2980 Mbit/s, 16 bit/pixel) may lead the
        // input by at most ~250 of the FIFO's 300 pixels per line.
        let targetMHz = min(165, max(hz * Double(vTotal * hTotal) / 1e6, 186.25 * (1 - 250 / Double(w))))
        // Lines in steps of 8 pixels, rounded up for the FIFO; at the clock
        // limit rounded down instead, so the clock stays within it.
        let lineSteps = targetMHz * 1e6 / (hz * Double(vTotal)) / 8
        hTotal = max(hTotal, Int(targetMHz < 165 ? lineSteps.rounded(.up) : lineSteps.rounded(.down)) * 8)
        let maxLine = min(4000, w * 15 / 4 / 8 * 8)
        if hTotal > maxLine {
            hTotal = max(w + 160, maxLine)
            let lines = targetMHz * 1e6 / (hz * Double(hTotal))
            vTotal = max(vTotal, Int(targetMHz < 165 ? lines.rounded(.up) : lines.rounded(.down)))
        }
        let clock10kHz = (hz * Double(vTotal) * Double(hTotal) / 1e4).rounded()
        return Timing(width: w, height: h, hBlank: hTotal - w, hFrontPorch: 48, hSync: 32,
                      vBlank: vTotal - h, vFrontPorch: 3, vSync: vSync, pixelClockKHz: Int(clock10kHz) * 10)
    }

    /// CVT's vertical sync width encodes the aspect ratio (10 for others).
    static func cvtVSync(width: Int, height: Int) -> Int {
        for (aw, ah, lines) in [(4, 3, 4), (16, 9, 5), (16, 10, 6), (5, 4, 7), (15, 9, 7)]
        where abs(Double(width * ah) / Double(aw) - Double(height)) < 1 {
            return lines
        }
        return 10
    }

    public enum EDIDError: Error, Equatable {
        case invalid
    }

    /// `edid` advertising only `size`, as its preferred (native) mode. The
    /// rest is kept, so the host still sees the same display (vendor,
    /// product, serial, name, audio): the first descriptor becomes the new
    /// timing; other timings, the standard and established modes, and the
    /// CTA extension's video modes are removed, so the host has no other
    /// mode to pick (the CTA preference block that ranks them stays). Physical size is set to 96 dpi, which hosts treat as
    /// a standard-density display. Applying it again gives the same bytes.
    public static func edid(_ edid: [UInt8], advertising size: Size, refresh: Int = 60) throws -> [UInt8] {
        let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        guard edid.count >= 128, edid.count % 128 == 0, Array(edid[0..<8]) == header else { throw EDIDError.invalid }
        var out = edid
        let t = timing(for: size, refresh: refresh)
        let mmWidth = Int((Double(size.width) * 25.4 / 96).rounded())
        let mmHeight = Int((Double(size.height) * 25.4 / 96).rounded())
        out[21] = UInt8(min(255, (mmWidth + 5) / 10))
        out[22] = UInt8(min(255, (mmHeight + 5) / 10))
        // Preferred timing is native; no other (GTF/continuous) modes.
        out[24] = (out[24] | 0x02) & ~0x01
        out.replaceSubrange(35..<38, with: [0, 0, 0])
        out.replaceSubrange(38..<54, with: [UInt8](repeating: 0x01, count: 16))
        var descriptors = [detailedTiming(t, mmWidth: mmWidth, mmHeight: mmHeight)]
        for i in 0..<4 {
            var d = Array(out[54 + 18 * i ..< 72 + 18 * i])
            // Keep display descriptors (name, serial, range limits…); drop
            // timings and dummies.
            guard d[0] == 0, d[1] == 0, d[3] != 0x10 else { continue }
            if d[3] == 0xFD { widenRangeLimits(&d, for: t, refresh: refresh) }
            descriptors.append(d)
        }
        while descriptors.count < 4 { descriptors.append([0, 0, 0, 0x10] + [UInt8](repeating: 0, count: 14)) }
        out.replaceSubrange(54..<126, with: descriptors.prefix(4).flatMap { $0 })
        setChecksum(&out, block: 0)
        for block in 1 ..< out.count / 128 where out[block * 128] == 0x02 {
            stripCTAVideoModes(&out, block: block)
        }
        return out
    }

    /// Width and height of the preferred (first detailed) timing.
    public static func preferredSize(_ edid: [UInt8]) -> Size? {
        guard edid.count >= 128, edid[54] != 0 || edid[55] != 0 else { return nil }
        return Size(width: Int(edid[56]) | Int(edid[58] >> 4) << 8, height: Int(edid[59]) | Int(edid[61] >> 4) << 8)
    }

    static func detailedTiming(_ t: Timing, mmWidth: Int, mmHeight: Int) -> [UInt8] {
        let clock = t.pixelClockKHz / 10
        let hBackPorch = t.hBlank - t.hFrontPorch - t.hSync
        precondition(hBackPorch > 0 && t.hBlank < 4096 && t.vBlank < 4096 && clock < 65536)
        func lo(_ v: Int) -> UInt8 { UInt8(v & 0xFF) }
        return [
            lo(clock), UInt8(clock >> 8),
            lo(t.width), lo(t.hBlank), UInt8((t.width >> 8) << 4 | t.hBlank >> 8),
            lo(t.height), lo(t.vBlank), UInt8((t.height >> 8) << 4 | t.vBlank >> 8),
            lo(t.hFrontPorch), lo(t.hSync), UInt8((t.vFrontPorch & 0xF) << 4 | t.vSync & 0xF),
            UInt8((t.hFrontPorch >> 8) << 6 | (t.hSync >> 8) << 4 | (t.vFrontPorch >> 4) << 2 | t.vSync >> 4),
            lo(mmWidth), lo(mmHeight), UInt8((mmWidth >> 8) << 4 | mmHeight >> 8),
            0, 0,
            0x1A, // digital separate sync, hsync +, vsync - (CVT reduced blanking)
        ]
    }

    /// Range limits must admit the new mode (vertical Hz, horizontal kHz,
    /// pixel clock in 10 MHz).
    static func widenRangeLimits(_ d: inout [UInt8], for t: Timing, refresh: Int = 60) {
        let hKHz = t.pixelClockKHz / t.hTotal
        d[5] = min(d[5], UInt8(min(50, refresh - 1)))
        d[6] = max(d[6], UInt8(min(255, max(61, refresh + 1))))
        d[7] = min(d[7], UInt8(max(1, hKHz - 1)))
        d[8] = max(d[8], UInt8(min(255, hKHz + 2)))
        d[9] = max(d[9], UInt8((t.pixelClockKHz + 9999) / 10000 + 1))
    }

    /// Drops the CTA-861 extension's video modes (video data block, 4:2:0
    /// blocks, detailed timings) and keeps its other data blocks (audio,
    /// HDMI, colorimetry…). The video format preference block stays: it only
    /// ranks the removed modes, which hosts then skip (the bytes the device
    /// and a Mac host accepted, see the tests).
    static func stripCTAVideoModes(_ edid: inout [UInt8], block: Int) {
        let base = block * 128
        let dtdOffset = Int(edid[base + 2])
        var kept: [UInt8] = []
        var i = 4
        while i < dtdOffset && i < 127 {
            let tag = edid[base + i] >> 5, length = Int(edid[base + i] & 0x1F)
            guard i + length < 127 else { break }
            let extended = tag == 7 && length > 0 ? edid[base + i + 1] : nil
            // 2: video data block; extended 14/15: YCbCr 4:2:0 video and map.
            if tag != 2 && extended != 14 && extended != 15 {
                kept += edid[base + i ... base + i + length]
            }
            i += 1 + length
        }
        var fresh = [UInt8](repeating: 0, count: 128)
        fresh[0] = 0x02
        fresh[1] = edid[base + 1]
        fresh[2] = UInt8(4 + kept.count)
        fresh[3] = edid[base + 3] & 0xF0 // no native detailed timings
        fresh.replaceSubrange(4 ..< 4 + kept.count, with: kept)
        edid.replaceSubrange(base ..< base + 128, with: fresh)
        setChecksum(&edid, block: block)
    }

    static func setChecksum(_ edid: inout [UInt8], block: Int) {
        let base = block * 128
        let sum = edid[base ..< base + 127].reduce(0) { ($0 + Int($1)) & 0xFF }
        edid[base + 127] = UInt8((256 - sum) & 0xFF)
    }

    // MARK: Hex (the device's getEDID/setEDID use hex strings)

    public static func bytes(hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let v = UInt8(String(decoding: chars[i ... i + 1], as: UTF8.self), radix: 16) else { return nil }
            out.append(v)
        }
        return out
    }

    public static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}

// MARK: Following this Mac's screens

extension RemoteDisplay {
    /// After this Mac's screens change (a monitor comes or goes, wake), the
    /// window settles this long before the remote display follows it.
    public static let screenSettle: TimeInterval = 3
    /// On a screen that is no monitor (isMonitor), the remote waits this
    /// long after the last change: with no monitor (a closed lid whose
    /// monitor sleeps or wakes) macOS shows a 1920×1080 placeholder for a
    /// few seconds.
    public static let placeholderHold: TimeInterval = 30

    /// Seconds until the remote display may take the window's size: 0 for
    /// now, nil while this Mac's screens are off (the size a window has then
    /// is the placeholder's, and nobody sees it). `sinceScreenChange` is nil
    /// when the screens haven't changed since the window opened.
    public static func followDelay(screensAsleep: Bool, sinceScreenChange: TimeInterval?,
                                   onMonitor: Bool) -> TimeInterval? {
        guard !screensAsleep else { return nil }
        guard let since = sinceScreenChange else { return 0 }
        let hold = onMonitor ? screenSettle : placeholderHold
        return max(0, hold - max(0, since))
    }

    /// Whether a screen is a real monitor, not the placeholder macOS shows
    /// while a closed MacBook has none. macOS calls the placeholder a
    /// built-in display (Built-in Display, 1920×1080), but a closed
    /// MacBook's own panel is off; other screens count unless they have no
    /// vendor (kDisplayVendorIDUnknown, 'unkn', or none at all).
    public static func isMonitor(builtin: Bool, vendor: UInt32, lidClosed: Bool) -> Bool {
        builtin ? !lidClosed : vendor != 0x756E_6B6E && vendor != 0xFFFF_FFFF
    }

    /// The frame of a full-screen window on a screen: all of it below the
    /// camera housing (`safeAreaTop`, 0 on screens without one), in whole
    /// points.
    public static func fullScreenFrame(screen: CGRect, safeAreaTop: CGFloat) -> CGRect {
        CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: (screen.height - safeAreaTop).rounded(.down))
    }

    /// Below a camera housing macOS keeps a little more than the housing's
    /// height: a full-screen window is 1512×949 on a 1512×982 screen whose
    /// housing is 32 points, and a taller frame is cut back to that. A
    /// window this much shorter than fullScreenFrame still fills such a
    /// screen.
    public static let cameraHousingSlack: CGFloat = 4
    /// A frame macOS didn't take, or didn't keep, is asked for again this
    /// often while nothing else changes.
    public static let fullScreenRetry: TimeInterval = 3
    /// An attempt older than this is forgotten: the same frame is a new
    /// attempt then, not a retry.
    public static let fullScreenForget: TimeInterval = 60
    /// The remote display waits this long for a full-screen window to get
    /// its screen's size before it takes the size the window has.
    public static let fullScreenFillHold: TimeInterval = 15

    /// Whether a full-screen window has its screen to itself: it has the
    /// screen's width. A Split View tile is narrower. (The height says
    /// nothing: it depends on the camera housing.)
    public static func hasWholeScreen(window: CGRect, screen: CGRect) -> Bool {
        abs(window.minX - screen.minX) < 1 && abs(window.width - screen.width) < 1
    }

    /// Whether a full-screen window fills its screen: it reaches from the
    /// screen's bottom edge to the camera housing, or to the top.
    public static func fillsFullScreen(window: CGRect, screen: CGRect, safeAreaTop: CGFloat) -> Bool {
        let full = fullScreenFrame(screen: screen, safeAreaTop: safeAreaTop)
        let slack = safeAreaTop > 0 ? cameraHousingSlack : 0
        return hasWholeScreen(window: window, screen: screen) && abs(window.minY - full.minY) < 1
            && window.height >= full.height - slack && window.height <= screen.height
    }
}

/// Keeps a full-screen window at its screen's size: says which frame to give
/// it, and asks only every few seconds for a frame macOS doesn't take or
/// doesn't keep (asked every second, a frame one point too tall once wrote
/// 12,920 log lines in an evening).
public struct FullScreenFill {
    /// The frame to give the window. `retry`: asked for before, in vain.
    public struct Attempt: Equatable {
        public let frame: CGRect
        public let retry: Bool
    }

    /// The last attempt: the window before it and, if macOS didn't take the
    /// frame, after it, its screen, and when.
    private var last: (before: CGRect, after: CGRect?, screen: CGRect, at: TimeInterval)?
    /// What macOS made of an attempt, where that has the screen's width and
    /// starts at its bottom edge: macOS has the last word on the height.
    private var settled: (window: CGRect, screen: CGRect)?

    public init() {}

    /// Whether the window fills its screen, also at the height macOS chose.
    public func fills(window: CGRect, screen: CGRect, safeAreaTop: CGFloat) -> Bool {
        if let settled, settled.window == window, settled.screen == screen { return true }
        return RemoteDisplay.fillsFullScreen(window: window, screen: screen, safeAreaTop: safeAreaTop)
    }

    /// The frame to give a full-screen window now, or nil: it fills its
    /// screen, or the frame was asked for a moment ago and the window is as
    /// it was then (before the attempt, or after one macOS didn't take).
    /// `now` is in seconds, on any clock that only goes up.
    public mutating func attempt(window: CGRect, screen: CGRect, safeAreaTop: CGFloat, now: TimeInterval) -> Attempt? {
        guard !fills(window: window, screen: screen, safeAreaTop: safeAreaTop) else { return nil }
        var retry = false
        if let last, last.screen == screen, window == last.before || window == last.after,
           now - last.at < RemoteDisplay.fullScreenForget {
            guard now - last.at >= RemoteDisplay.fullScreenRetry else { return nil }
            retry = true
        }
        last = (window, nil, screen, now)
        return Attempt(frame: RemoteDisplay.fullScreenFrame(screen: screen, safeAreaTop: safeAreaTop), retry: retry)
    }

    /// The window's frame right after an attempt. False when macOS didn't
    /// take the frame.
    public mutating func applied(window: CGRect, screen: CGRect, safeAreaTop: CGFloat) -> Bool {
        if RemoteDisplay.fillsFullScreen(window: window, screen: screen, safeAreaTop: safeAreaTop) { return true }
        if RemoteDisplay.hasWholeScreen(window: window, screen: screen), abs(window.minY - screen.minY) < 1 {
            settled = (window, screen)
            return true
        }
        last?.after = window
        return false
    }
}
