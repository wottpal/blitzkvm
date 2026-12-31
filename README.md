# BlitzKVM

A native macOS client for [JetKVM](https://jetkvm.com) devices, built for daily remote work: several devices, reached over a LAN or any VPN (Tailscale is the reference), in long, latency-sensitive sessions. It comes with an optional firmware build for the JetKVM that makes text sharper, input faster and adds stereo audio.

![BlitzKVM showing a remote Mac: its desktop, menu bar and Dock in a window on this Mac](docs/screenshot.png)

**Contents:** [Highlights](#highlights) · [Requirements](#requirements) · [Install](#install) · [Using the app](#using-the-app) · [BlitzKVM firmware](#blitzkvm-firmware) · [Privacy and security](#privacy-and-security) · [Benchmarks](BENCHMARKS.md) · [Development](#development) · [License](#license)

BlitzKVM started from [lkarlslund/jetkvm-desktop](https://github.com/lkarlslund/jetkvm-desktop) (MIT); the macOS app, the engine's session and video work and the firmware changes came later. It is not affiliated with or endorsed by JetKVM.

## Highlights

- **Low latency.** A key press shows on screen 78 ms after you press it at 2400×1012, 60 Hz (about 45 ms of that is the remote computer drawing it), and 47 ms at 1280×720, 120 Hz. Pointer moves: 53 ms.
- **Sharp text.** Once the screen stops changing, the picture refreshes to near-lossless (text at 60 dB against 33 dB on JetKVM's own firmware), color is rebuilt from full-resolution brightness, and a small neural network trained on macOS text enlarges it for Retina screens.
- **Match Window.** The remote computer takes your window's size, up to 120 Hz for small windows and 3008×1268 for a 40" display. It is the view a new device starts with.
- **Sound.** The remote computer's audio plays here: Opus stereo with the BlitzKVM firmware, and nothing on the wire while it is silent.
- **Slow links.** Automatic quality follows each frame's queueing delay and keeps the encoder's peaks below what the link delivers, so cellular and relayed Tailscale links stay usable. Lower levels cost sharpness, never frame rate. A JetKVM that runs Tailscale itself is reached directly where the routers allow it, past its own Tailscale (BlitzKVM firmware).
- **Follows you.** An open window moves between a device's LAN address and its tailnet name as you leave home or come back, without reconnecting by hand.
- **Everything a KVM needs.** Keyboard capture including system shortcuts, an absolute pointer that goes where you hover, paste as keystrokes, virtual media, serial console, ATX/DC power, Wake Computer, several devices as tabs.
- **Clipboard sync with a Mac.** Copy on one Mac, paste on the other: text, rich text and images, over the JetKVM's USB cable, with nothing installed on the remote Mac but a key (BlitzKVM firmware).
- **AI agents.** One MCP server gives Claude Code, Codex and others the computers you choose, with the rights you choose. You see what an agent does, and take control with one click.
- **Remote approvals.** sudo, a 1Password CLI prompt, a password dialog or the lock screen on the remote Mac asks your iPhone or this Mac, and Face ID or Touch ID answers it: signed approvals the remote Mac checks itself, or a click or password the JetKVM types for that one approval (BlitzKVM firmware).
- **On the iPhone.** The computers behind your JetKVMs, to look after or to work on: a trackpad under your thumbs, the computer's own keys, and on a half-folded iPhone Duo a small laptop ([below](#on-the-iphone)).
- **Device Settings.** One sheet per device: its addresses and display, and firmware, password and Tailscale on the JetKVM, each with one button.
- **Updates itself.** From signed, notarized GitHub releases, after asking or on its own when you quit.

Numbers and methods: [BENCHMARKS.md](BENCHMARKS.md).

## Requirements

- A Mac with Apple silicon on macOS 14 or later (the app is arm64-only).
- A JetKVM on firmware 0.5.9 to 0.5.12, JetKVM's own build or the [BlitzKVM firmware](#blitzkvm-firmware). Tested with the JetKVM v2, the only device supported so far ([docs/DEVICES.md](docs/DEVICES.md): what it takes to add others).
- To open a computer's BIOS or install an operating system on it: power for the JetKVM that stays on while that computer restarts, from a powered USB hub between the two or a supply of its own. Many computers switch their USB ports off during a restart, and a JetKVM powered from one is back only after the BIOS.

## Install

- **Download:** get `BlitzKVM.zip` from the [latest release](https://github.com/wottpal/blitzkvm/releases/latest), unzip it and move `BlitzKVM.app` to `/Applications`. From then on BlitzKVM updates itself.
- **Build from source:** see [Development](#development); `make -C macos install` builds the app and copies it to `/Applications`.

On first launch a welcome screen asks for **Local Network** access (required: JetKVMs answer on the local network) and **Accessibility** (recommended: ⌘Tab, ⌘Space and other system shortcuts then reach the remote computer). BlitzKVM › Settings… (⌘,), also the gear in the Devices window, shows both later under Permissions, next to General (updates), Approvals and Shortcuts.

**Updates:** BlitzKVM checks its GitHub releases once a day and offers each new version with its release notes; BlitzKVM › Check for Updates… checks now. In Settings › General you can turn the daily check off, or have updates download in the background and install when you quit BlitzKVM. Every update is notarized by Apple and signed with BlitzKVM's update key, and the app checks that signature, and that the new app carries the same Developer ID, before it installs anything (Sparkle).

## Using the app

The Devices window (⌘N) holds the device library: a name, an ordered list of addresses (LAN IP, `.local` name, VPN name; `https://…` for TLS) and per-device preferences. Addresses are probed over HTTP in parallel and the earliest that answers wins; probing never opens a WebRTC session, because that would take over an existing one. Devices show as a gallery of screens that light up while the device answers (the same probe while the window is visible: every 30 s, every 5 s while a device doesn't answer, and at once after this Mac wakes or its network changes; a device counts as offline after two missed probes); the most recently used one starts selected, so Return connects it. Connecting closes the window; closing the last device window brings it back.

**Device › Device Settings…** shows everything about the current window's device in three tabs and applies each change at once:
- **General:** its name and addresses (applied when you press Return or leave the field), and whether stream quality adapts to the network.
- **Remote Computer:** its operating system, display mode and scrolling; for a Mac, **Clipboard Sync** (set up, turn on or off, remove; [below](#clipboard-sync)) and **Approvals** ([below](#remote-approvals)).
- **JetKVM:** the three things below, each fixed with one button, and on BlitzKVM firmware that has the switch, **Browser Access**, which turns off the device's web interface for browsers; the app keeps connecting and can turn it back on.

The setup badge on a device in the Devices window shows how far its JetKVM tab is (a dot per step, filled when done) as of the last check; every connection checks quietly, and a click on the badge connects and opens that tab. Edit… in the Devices window changes a device without connecting, its stored password too.
- **Firmware:** the app ships two builds, so nothing is downloaded: the BlitzKVM firmware (recommended) and JetKVM's own latest release, both pinned by SHA-256 and to the models they run on in `macos/Support/Firmware.json`. The row shows which runs (by the installed binary's hash). Its button installs the BlitzKVM build; its menu reinstalls either, switches to JetKVM's own, or restarts the JetKVM. Installing uploads the build next to the running app, checks it, and restarts the JetKVM, which moves it into place as it does an update (about a minute). The previous build stays as `/userdata/jetkvm/jetkvm_app.backup`, and a boot guard (the BlitzKVM firmware's `scripts/fork/install_guard.sh`) puts it back by itself if the new one doesn't answer within a few minutes of the restart, or the JetKVM keeps restarting, so an install over Tailscale can't strand the JetKVM. Device Settings takes the guard off once the new build has answered twice, 5 minutes apart, and the row says so if the guard had to go back. The BlitzKVM firmware doesn't update itself from 0.5.10-fork.1 on (the fork's D21), so JetKVM's next release no longer replaces it; earlier BlitzKVM builds were replaced by it while JetKVM's automatic updates were on (the default).
- **Password:** set the JetKVM's first password (kept in your keychain), so not everyone who can reach it controls the computer. Its menu changes the password or turns it off.
- **Tailscale:** Install downloads the current release for 32-bit ARM from pkgs.tailscale.com, checks it against its SHA-256, and installs it as `tailscale configure jetkvm` expects, so it starts at boot. The JetKVM doesn't restart. Firmware from 0.5.12 on also has a Tailscale client of its own, off by default and managed in its web interface; while that one is on, the row shows it and doesn't offer another. The kernel's `tun` module gives it a real `tailscale0` interface. Your browser opens to log in, and once the JetKVM is on the tailnet its name (e.g. `mac-mini-jetkvm.<tailnet>.ts.net`) is added to the device's addresses. Turn off key expiry for it in the admin console, or it drops off the tailnet when its key expires.

Installing uses SSH: the app turns on Developer Mode and adds its own key (`~/Library/Application Support/BlitzKVM/SSH/`) to the device's keys, keeping any others.

**Remote access:** list the LAN address first and the tailnet name second. At home the LAN address answers first; away, the tailnet name does. An open window follows you between the two, so closing the lid at home and opening it elsewhere needs no reconnect (and the other way round):
- **The session drops** (a new network, sleep): the window probes the addresses every 3 s, and 0.5 s after the network changes, and moves to the first that answers; when the address it has answers again, it reconnects at once instead of waiting out its retry.
- **Connected through a later address** (the tailnet name, back home): it checks the earlier ones every 15 s, and every 3 s for 10 s after the network changes, and moves to one that answers once your input pauses for 2 s (nothing held down, no paste, upload, setup step or display resize under way). The picture pauses briefly while it reconnects. A picture that already takes the LAN path (the direct path below) stays where it is.
- An address that answers while no session comes up through it for 20 s goes last until the network changes (at most 30 minutes), so a window never bounces between two addresses. The title bar shows the address in use.

Video takes the route of the address the app connected to, and the status bar names it: via LAN, via Tailscale, via Tailscale relay `<region>` (no direct path: Tailscale relays it, much slower), via VPN, or via internet. With Tailscale on the JetKVM itself, its single core encrypts every packet of the picture (WireGuard, about 1.1 ms of CPU each), so the JetKVM, not your connection, limits the picture to about 2–2.5 Mbit/s; automatic quality keeps below that ([BENCHMARKS.md](BENCHMARKS.md#over-tailscale-on-the-jetkvm)). The app then looks for a direct path past Tailscale: public STUN servers tell this Mac its internet address, and the BlitzKVM firmware (0.5.9-fork.9 or later) tells the JetKVM its own, so picture and input go straight through both routers where they allow it (via internet), or over the LAN when you are home (which works with JetKVM's own firmware too). Where no direct path works they stay on Tailscale: the window then connects 1.5 s later, and doesn't try again on that network for 30 minutes. Settings › Connection turns this off ([BENCHMARKS.md](BENCHMARKS.md#a-direct-path-past-tailscale-on-the-jetkvm)).

**Input:** a click on the remote screen or ⌘ pressed twice captures the keyboard, system shortcuts included; ⌃⌘ releases it. Focusing the window alone never captures, so ⌘Tab passes through. Typing into the window before that briefly dims the picture inside an accent frame and says how to take control. Hovering over the picture puts the remote pointer exactly there (USB absolute pointer), also while another app is active (off a LAN, moves go out at most 60 times a second, the device's frame rate: each costs its single core a packet); your own pointer is hidden over the picture, so only the remote one shows (View › Local Pointer can also show yours as a dot or an arrow: it moves without the stream's delay and hides once it rests). A Mac maps that absolute pointer onto its **main display only**: on a Mac target the JetKVM's display must be the main display (System Settings › Displays), or the pointer never shows on it. Also: Mac/PC modifier profiles, paste as keystrokes (⌥⌘V), Wake Computer (a one-pixel pointer nudge and a Shift tap for a sleeping display, and JetKVM's wake-only USB signal for a suspended computer: from firmware 0.5.9 on, ordinary input no longer wakes one), power control (ATX/DC), Restart JetKVM (the computer keeps running and the window reconnects by itself), virtual media (⇧⌘M), serial console (⇧⌘L), extension port switching and several devices as tabs.

**Shortcuts for This Mac** (Settings › Shortcuts): key combinations that stay on this Mac while a window has the keyboard, so another app's hotkey still works, a dictation app's ⌥ fn for example. Record a key with modifiers (or a function key), or two or more modifiers alone (or fn). Modifiers already pressed on the remote are lifted there; modifiers alone keep every modifier change on this Mac until all are up. A shortcut that another app sends counts too, a mouse button's in Logi Options+ for example: BlitzKVM reads the keys apps send after those apps' own key taps, as macOS gets them (Logi Options+ adds the modifiers there). With **Keep control** ticked, the window takes the keyboard back when it's in front again within 10 minutes of the shortcut: a dictation app's window may take focus while you speak, and its text then still reaches the remote. **Send what apps paste to the remote computer** (on by default): when another app pastes into the window with ⌘V (dictation does), this Mac's clipboard is pasted on the remote computer, not the remote's own. With clipboard sync running, the clip goes to the remote Mac's clipboard first and ⌘V follows once it arrived, so the text comes through exactly; otherwise it's typed as keystrokes. Edit › Paste in a device window does the same (Superwhisper, for one, pastes through it), what such apps mark as transient goes along, and keys pressed meanwhile (a Return after the text) follow the paste. A ⌘V you type still pastes the remote's clipboard.

**If ⌘Tab switches apps on this Mac while you control the remote computer**, choose Device › Enable System Shortcut Capture… and allow BlitzKVM under Privacy & Security › Accessibility. Version 0.5.3 changed signing teams to FMD Labs. An earlier permission can still appear enabled even when macOS rejects it. In that case, remove the old BlitzKVM entry with −, add the current app with + and enable it. Click the remote screen again. If the status bar reports Secure Input, leave the password field on this Mac first.

### View modes

View menu ⌘1–⌘5, or the menu in the status bar, saved per device:

| Mode | Shows the remote screen | Notes |
|---|---|---|
| Actual Size | One remote pixel per point: the size a monitor of that resolution would show it | 2× on Retina, enlarged by the text upscaler (below). The remote resolution stays as it is; the window sizes itself to it, and a smaller window pans with the pointer. |
| Scale to Fit | As large as the window allows | The text upscaler when enlarging up to 3×, FSR beyond; a widened Catmull-Rom when shrinking |
| Pixel for Pixel | One remote pixel per physical pixel | Tiny on Retina; for pixel inspection |
| Largest Whole Multiple | The largest whole multiple that fits | Always exact (nearest-neighbor) pixels |
| Match Window (default) | The remote display takes the window's size, one remote pixel per point | Resize the window (or go full screen) and the target switches its resolution to match within a few seconds. Only for targets where the JetKVM is the only display; details below. |

**Match Window** (the default for a new device; a device saved with another mode keeps it) changes the JetKVM's EDID (the display description the target reads over HDMI). The app keeps the device's identity, name and audio, and replaces its modes with a single mode of the window's size. The target re-detects the display, and the picture pauses for 2–5 s. The device saves the EDID, so the target keeps that resolution after the app quits; JetKVM web UI › Settings › Video › EDID (JetKVM Default) restores the default.
- **Sizes and rates:** 640×400 up to 3840×2160. The HDMI bridge's 165 MHz pixel clock sets the trade between size and rate, and it locks up to 120 Hz: 2448×1024 at 60 Hz for a 21:9 window, 3008×1268 at 40 Hz (a 40" full screen at full resolution, with the BlitzKVM firmware's capture buffers; JetKVM's own firmware stops at 3.1 megapixels), 1664×700 at 120 Hz. Smaller pictures at higher rates are faster: capture and encoding both scale with the pixel count.
- **View › Match Window Refresh:** Automatic takes the largest picture and then the highest rate that reaches it (a small window gets 90 or 120 Hz); each rate (120, 90, 75, 60, 50, 40, 30, 25, 24 Hz) is listed with the size the window gets at it. Larger windows than the limits get the largest mode of their shape, scaled to fill.
- **View › Match Window Scale:** 100% is one remote pixel per window point, 200% doubles everything (half the resolution), 50% halves it (twice the resolution, up to the limits). Saved per device.
- **Snapping:** widths are multiples of 16 and heights multiples of 4, so a window can be up to 15 × 3 points larger than the remote. In a window the app snaps the window to the remote; in full screen the gap stays as a thin border. While the target switches modes the app keeps showing the last picture.
- **This Mac's screens:** the remote follows only a window someone can see. While this Mac's screens are off it keeps its size, and after a monitor comes or goes (also on wake) it waits 3 s for the window to settle. A closed MacBook whose monitor sleeps has no screen for a moment, and macOS then shows a 1920×1080 placeholder: the remote does not take that size (it waits up to 30 s on the placeholder, which macOS calls a built-in display while the lid is closed), and a full-screen window fills its monitor again once it is back, also one that went full screen on the MacBook's own screen before.
- View-only sessions never change the EDID. The limits are measured on the hardware (`RemoteDisplay.swift`); an odd height hangs the device.
- The first time the remote display changes, a note in the window says so; choosing Match Window in a menu explains it once before.
- **On a Mac with another monitor, do not use it:** macOS treats every new size as a new display with the default arrangement. The JetKVM display is then no longer the main display, so it shows an empty desktop and the absolute pointer cannot reach it.

**Full screen:** the menu bar, and with it the window's title bar and buttons, slides in when the pointer rests at the top edge, so you can leave full screen with the mouse. The Dock stays hidden because the bottom edge belongs to the remote. With Settings › General › Connect in full screen, Connect opens a device in full screen right away; the Devices window stays a window.

### Picture

- **Enlarging up to 3×** (Actual Size on Retina, Scale to Fit, full screen): a small neural network trained on macOS text (`TextUpscaler.swift`) predicts a 3×3 grid of sub-pixel detail per remote pixel, which the compose pass resamples to any scale. A frame that changes much of the picture is drawn with FSR first and sharpened a tenth of a second later. A GPU too slow for it falls back to FSR.
- **Enlarging beyond 3×:** AMD FSR 1 (EASU edge-adaptive upscaling plus RCAS sharpening, `FSR.swift`).
- **Chroma:** the JetKVM sends color at half resolution. The app rebuilds it from the full-resolution luma, since within a few pixels desktop content mixes two colors.
- **Luma:** the HDMI bridge truncates luma; the app adds back half a code value.
- **Colors:** the bridge outputs BT.601 YCbCr while firmware 0.5.9 tags HD streams BT.709, so the app always decodes BT.601 (`VideoView.colorParams`; `BLITZKVM_COLOR_MATRIX=709` restores the declared matrix).
- **Output:** the picture is computed in floating point and drawn to a 10-bit layer.
- **Presenting:** a frame goes to the window server as soon as the GPU is done (no wait for our own vsync). After a pause macOS shows the first frame late or drops it, so for a second after each key or pointer move the window keeps presenting, and the remote's answer finds it awake (a pointer move shows about 15 ms sooner).

View › Exact Pixels at Whole-Number Scales switches to nearest-neighbor where the scale is a whole number. View › Scaling Filter swaps the enlargement filter for experiments (Automatic stays the default): FSR 1 with light, strong or no sharpening, Lanczos‑3, Catmull‑Rom, sharp bilinear, bilinear or nearest neighbor. View › Show Status Bar (⌘/) hides the status line in every window.

When the picture stalls for more than about a second (connecting, a display resize, no HDMI signal; 2 s for a stream that paused, which a slow link often catches up on by itself), a large overlay says why and what happens next. With no HDMI signal it offers Wake Computer, the only part of the overlay that takes a click. The last picture stays underneath, dimmed. Keyboard and pointer keep working.

### Stream quality

View › Stream Quality is **Automatic** by default: the engine walks a quality ladder (`pkg/session/autoquality.go`) from what the video's own packets say about the link (`pkg/video/link.go`). When frames start to queue (their delay past the capture timestamp grows), it steps down within 100–200 ms, straight to the level the link's measured delivery rate carries. It steps up one level at a time, after 20 s without congestion, and only once that rate has been measured carrying the next level; an idle screen measures nothing. Off a LAN the encoder's peak bitrate also follows that rate (0.9× it, 0.55× with Tailscale on the JetKVM, whose CPU saturates first), so scrolling stays below what the link delivers at any level; with the BlitzKVM firmware the frames are paced to that peak too, so a keyframe or a burst of large frames thins out instead of queueing in front of the next keystroke's echo. Every level encodes up to 60 fps: the levels differ in sharpness and bitrate, and changing level costs no keyframe. On a LAN it stays at maximum unless a queue builds, and with the BlitzKVM firmware maximum encodes every captured frame (90 or 120 fps in Match Window's faster modes, up to the encoder's 1080p60 pixel rate). A LAN is a round trip under 8 ms, or, to a device in the Mac's own subnet over Wi-Fi or Ethernet, a lowest round trip of the last minute under 30 ms: home Wi-Fi swings between 5 and 35 ms and counts. While Automatic is on, a dot in the menu marks the level it runs at. Manual presets set the device's quality factor (a JetKVM setting shared by all its clients). The encoder uses VBR, so higher factors only cost bandwidth while the screen changes.

With the BlitzKVM firmware a still screen refreshes to near-lossless: half a second after the screen stops changing, the device sends one keyframe at a very low QP, and the empty frames that follow keep it (a still screen costs 0.07 Mbit/s). Where the firmware leaves this to the client (`getFirmwareFeatures` lists `refreshRegions`), **the app decides when to refresh** (`RefreshPlanner.swift`), in windows that send input:
- **After a typing pause** (picture still for 250 ms, no input for 400 ms) only the regions that changed are re-encoded: up to six rectangles on 16-pixel blocks, at the level's P-frame QP floor, without a keyframe.
- **After a long pause** (no input for 3 s, picture still for 1 s) the whole frame gets the near-lossless keyframe, over the LAN and links as fast as one.
- **Slower links** get region refreshes only. A blinking caret or a ticking clock asks for nothing. View-only windows, the lowest quality level and other firmware keep the device's own refresh.

### Clipboard sync

With the BlitzKVM firmware (0.5.9-fork.8 or later) and a Mac on the other end, Device Settings › Remote Computer › Clipboard Sync › Set Up… syncs the two clipboards both ways: what you copy on one Mac is on the other's clipboard a moment later.
- **What it needs on the remote Mac:** Remote Login on (System Settings › General › Sharing), and nothing else. The remote Mac must be unlocked during setup, which takes about a minute; on a locked Mac the keystrokes would go to the password field.
- **Setup:** the JetKVM adds a USB network link to the remote Mac (its keyboard, mouse and virtual media reconnect once; a MacBook may first ask whether to allow the changed accessory). The app then opens Terminal there through ⌘Space (Spotlight, or a launcher in its place), types one command and closes that window again. The command adds this Mac's key to `~/.ssh/authorized_keys`, usable only from the JetKVM's end of the link and without a terminal or forwarding, and tells the JetKVM the account's name.
- **Keyboard layouts:** the JetKVM's keyboard layouts follow Windows, and on a Mac many characters sit on other keys. Setup therefore types the way a Mac with the input source of the JetKVM's layout does, from the layouts macOS ships (`make maclayouts`; `pkg/input/maclayouts_gen.go`): Czech, Danish, Swiss German, German, British, U.S., Spanish – ISO, Swiss French, French, Italian, Norwegian, Belgian, Polish – Pro, Portuguese, Slovenian and Swedish – Pro. The JetKVM's keyboard layout and the remote Mac's input source must match. Hungarian (its 0 is on a key macOS swaps on some keyboards), Japanese and Russian aren't supported yet: switch both to one of the others for the setup.
- **While it syncs:** the app logs in to the remote Mac's own SSH server through the JetKVM (end to end: the JetKVM never sees the key or the clipboard) and runs a small script there with `osascript`, sent with every session, that watches the clipboard. It ends with the session (a few minutes later if the USB cable is pulled mid-session). Synced: plain and rich text, HTML, links, and PNG or TIFF images, up to 8 MB per copy (images are left out first). Files aren't, and neither is anything a password manager marks as private. What was on either clipboard before syncing started stays where it is.
- **Turn Off** stops syncing and keeps the key on the remote Mac; **Remove…** takes the key off the remote Mac and turns the USB link off.
- On macOS 15.4 and later, macOS may ask whether BlitzKVM may read the clipboard. Allow it, or set BlitzKVM to Always Allow in System Settings › Privacy & Security › Paste from Other Apps; the setup row says so when macOS asks or refuses.

### Remote approvals

With the BlitzKVM firmware (0.5.9-fork.10 or later; the picture of the screen from fork.11) and a Mac on the other end, the remote Mac's prompts come to you: `sudo` (also in an AI agent's terminal), `blitzkvm-remote confirm` (for scripts and agents that want a yes), 1Password's access prompts (its CLI's and SSH agent's), macOS password dialogs and the lock screen. A notification and a review panel show what asks, on which computer, through which processes, with a two-digit code that the remote terminal shows too; you approve with Touch ID (or this Mac's password), Face ID on the iPhone app, or deny. Nothing changes for prompts nobody approves: they time out and ask for the password as before. The Mac's panel asks one request at a time, as the question your approval answers ("Run this with sudo on Mac mini?"), with the proof under it: the command and the processes it came through (unsigned code is marked), or for a prompt on the screen the picture, close on the prompt's window. The other requests wait below as rows without buttons, oldest first, so the panel never holds two Approve buttons; a click opens one, a new request never moves what is under your pointer, and buttons ignore clicks for a moment after the list changes. A command longer than 8 lines must be shown whole before it can be approved. The Touch ID prompt names the code; an unlock request says which device asked for it. While you look at the remote computer that asks (its window full screen, in front, on the Space in view, and you used this Mac in the last 30 s), the panel and the sound stay away: a hint at the top of the picture has Approve (Touch ID), Details and Hide, and the request moves to the panel when you look away.
- **What an approval does:** sudo and `confirm` get a decision signed by your device's Secure Enclave key, which the remote Mac's root daemon checks itself; the JetKVM can't forge one. 1Password's prompt gets a click on its Authorize button, at the spot the daemon measured, never a Return (the prompt doesn't take the keyboard focus, so Return would go to the app in front); when 1Password is locked (its prompt then shows the password field), 1Password comes to the front for a moment, the JetKVM clicks the prompt's password field and, once that field has the keyboard, types the 1Password password you stored. Only a locked prompt's request takes that password. Dialogs and the lock screen get the Mac password typed into the field the daemon saw holding secure input. "Allow for 10 min" (sudo, `confirm`) lets the same agent ask again without asking you; after an approved sudo, sudo's own 5-minute cache applies as after a typed password.
- **A picture of the screen:** when a request comes in, the JetKVM takes one picture of the remote screen from its HDMI capture (also with no window open: it captures for that moment) and sends it with the request, sealed like everything else. The Mac's panel and the iPhone's review screen show it; a click or tap enlarges it.
- **Timing:** a request waits 120 s for an answer, a 1Password prompt 60 s (1Password closes it after about a minute). Your iPhone gets it again every 20 s, every 10 s for 1Password, until someone answers, each time as a new notification that replaces the last; once it's answered anywhere (on a device, or at the remote Mac itself), expires or is withdrawn, a quiet note ("Approved on …", "Expired") replaces it, and the Mac's notification and panel close. If the action then fails or the computer disconnects, firmware 0.5.11-fork.2 sends a quiet correction. Settings › Repeat Until Answered in the iPhone app makes the repeats silent.
- **On the remote Mac** (Device Settings › Remote Computer › Approvals › Install, over clipboard sync's login and `sudo` with the password you stored): a root daemon (`blitzkvm-remote`), a LaunchAgent that reports which windows are on screen (no permissions: no Accessibility, no screen recording, no Apple Events) and a sudo plugin in `/etc/pam.d/sudo_local`. It needs Clipboard Sync set up first (approvals use its USB link and login). The first install sends that password through the remote user's own SSH login, so anything already running as that user could read it ([`remote/README.md`](remote/README.md#threat-model)): install on an account you trust. Later updates (Reinstall) and the removal need no password: its daemon runs them on this Mac's signed order, after checking that the files are the ones you signed and are signed by BlitzKVM. A daemon that BlitzKVM 0.5.2 or older installed has another signing team and refuses that; Reinstall then uses the stored password, and the remote Mac's sudo asks you to approve it.
- **Keep 1Password Running** (the Approvals row's menu): the remote Mac's agent starts 1Password again, in the background, a few seconds after it quits. `op` run while 1Password isn't running fails without a prompt, and a 1Password that `op` started quits once its prompt is gone. It starts locked; approving its prompt types the stored 1Password password.
- **The lock screen:** Unlock (Settings › Approvals on a Mac, the JetKVM's page on the iPhone) asks a locked computer to raise an unlock request naming the device that asked; approving it types the Mac's password at the lock screen. Only an approver's signed request can raise one, never the relay or the JetKVM.
- **Passwords** you let the JetKVM type live on your devices only, sealed to a Secure Enclave key that needs Touch ID or Face ID: an approval hands one to the JetKVM for that request, encrypted to a key the broker made for it, and the JetKVM forgets it once typed. Replacing or removing one in Settings › Approvals takes Touch ID too; forgetting a JetKVM, turning approvals off or removing its computer forgets that computer's passwords.
- **Devices:** this Mac pairs your iPhone with a QR code (Settings › Approvals); the iPhone gets requests and answers them through the relay. While the iPhone waits it shows its ID, and the Mac shows the ID of each device asking to join: compare them before you add it. A code works for 5 minutes and stops working when you close the sheet. Owners (the first Mac, and the devices it makes owners) add and remove approvers; a removed one can't approve anything, also not on a JetKVM that missed the removal, once the remote Mac has seen it. A change the JetKVM didn't get (it was offline) goes again once BlitzKVM reaches it, and Settings says so meanwhile. After a Face ID change the iPhone's keys stop working: Settings › This iPhone › Reset Keys makes new ones, and you pair it again.
- **The relay** is a small Cloudflare Worker (`relay/`) that holds the Apple push key and passes sealed boxes between the JetKVM and your devices; it never sees a request's contents or a password. Its URL (https; http only for a relay on this Mac) goes into Settings › Approvals; without one, only Macs that reach the JetKVM directly (LAN or tailnet) get requests. It takes enrollments only for a pairing the JetKVM announced, and limits pushes (360 an hour per JetKVM, 2000 a day per iPhone, alerts beyond 12 a minute arrive quietly); [`relay/README.md`](relay/README.md) has the endpoints, limits and deploy steps.

### On the iPhone

The iPhone app ([`ios/`](ios/README.md), iOS 18 or later) shows and controls the same computers, and approves requests. It isn't released yet: build it with Xcode.

- **Add a computer:** right-click a device on the Mac, choose **Add to iPhone…** and scan the code, which brings all its addresses but no password. Or pick a JetKVM found nearby (firmware 0.5.11 or later), or enter an address.
- **Pointer:** upright, tap the picture where you mean, or use the trackpad below it. Sideways the picture itself is the trackpad (More › Touch in Full Screen changes that). Tap to click, hold for a right click, hold and slide to drag; two fingers scroll or, tapped, right-click; pinch zooms; three fingers swiped open Mission Control and switch Spaces (Task View and its like on a PC).
- **Keyboard:** iOS's keyboard, with Escape, Tab, modifiers, arrows and, behind fn, the function keys above it. It types with the computer's layout, umlauts and symbols included. Tap a modifier to hold it for the next key, twice to keep it. The pencil opens a line to write in first, with autocorrection and dictation; **Type** sends it, **Type ⏎** presses Return too. Where there is room (560 points) you get the computer's own keyboard instead.
- **iPhone Duo:** half-folded, the screen stands above the hinge, and the computer's keyboard and a trackpad with two buttons lie below it.
- **Display Size** (More) gives the computer a display that is readable on the phone, by its EDID as Match Window does. The original comes back when you disconnect, or at the next connection if the iPhone lost it before.
- **One session per JetKVM:** connecting ends another one, and the app says so when someone else takes over. In the background the session goes on for about 20 seconds; after 10 minutes away the app asks before it connects again.
- **Not in it:** firmware, agents, virtual media, the serial console and clipboard sync. Those stay on the Mac.

### AI agents

Agents see and operate the computers behind your JetKVMs through the Model Context Protocol (MCP): the tools of the JetKVM's own MCP server, for all your JetKVMs at once. It needs firmware 0.5.12 or later, JetKVM's own or BlitzKVM's.

**Set up:** Settings › Agents. Create a connection, copy the prompt and paste it to your agent, which adds the server to its own configuration. The prompt comes in two forms, for any MCP client and for mcporter, and holds no secret.

- **A connection** is one entry in an agent's configuration. It covers all JetKVMs (those you add later too; BlitzKVM says so when that happens) or those you select, each with a role: **View** sees the screen; **Control** also uses the keyboard, mouse, power and disk images, and a terminal where OS Services has one; **Admin** also changes the JetKVM's settings and has a root shell on it. Make as many connections as you like, for example one for a single computer.
- **Which computer:** with more than one, every call names it (`device`), and there is no current one; `list_devices` lists them. A connection for one selected JetKVM has no `device`.
- **Its token:** BlitzKVM creates one token per connection on each JetKVM, over a session like the web interface's: when you next connect to it, or at once if you ask in Settings (that ends a session someone else has open there). The JetKVM enforces its role.
- **Taking rights away** works at once, also for a JetKVM that is off: the token leaves this Mac, and the JetKVM revokes it in the next session. A connection to all JetKVMs keeps the others and new ones, and Include Again gives the JetKVM back. That it works at once goes for a lower role too: the agent is back with it once the JetKVM has made a new token. A token that someone revokes on the JetKVM stays revoked until you ask for it again, and where someone turned agent access off while there were tokens, BlitzKVM doesn't turn it on by itself.
- **In the window** you see which agent works and what it did last. A key you press interrupts it for 5 seconds; **Take Control** (also in the Device menu) stops agents' keyboard and mouse until you let them resume. They still see the screen and can use power and disk images; to stop those too, turn off agent access in Device Settings or take the JetKVM away from the connection.
- **At home and away:** the server tries Tailscale first, which goes straight over the local network at home, then https with a pinned certificate, then the local address. Over plain http in the local network it sends the token only after the JetKVM has proved that it knows it (BlitzKVM firmware with `tokenProof`), because on another network that address is someone else's device. With other firmware, use Tailscale or https.
- **Never twice:** when a connection breaks in the middle of a click or typing, the agent hears that it may have been carried out; only screenshots and lists are asked for again. Cancelling stops typing at once on firmware with `tokenProof`; older firmware types to the end, and the agent's next input waits for that.

Rights keep an agent from doing the wrong thing by mistake. They are no wall against malicious software in your macOS account, which could use any of your connections. And "always allow" in an agent's settings counts for every JetKVM of a connection: give a sensitive computer a connection of its own.

### Audio

View › Play Audio (on by default, for all windows; turned off it mutes at once, turned on it reconnects windows that connected without it): the remote computer's sound plays on this Mac.
- The JetKVM is a USB sound output of the computer it is attached to: choose it there as the output (a Mac lists it as "Playback Inactive", from JetKVM, in System Settings › Sound › Output). macOS remembers the choice; another remote desktop app may switch it to its own device.
- The JetKVM sends sound only while the computer plays some, so silence costs nothing: no packets, and this Mac's audio output starts with the first sound and stops 3 s after the last.
- The BlitzKVM firmware sends Opus (48 kHz stereo, about 128 kbit/s while sound plays); JetKVM's own firmware sends G.711 (8 kHz mono, telephone quality).
- JetKVM firmware keeps the device's audio off until a client turns it on: a window that controls the computer turns it on once (the device keeps the setting) and reconnects for it, which delays the picture by about a second, once. View-only windows play the sound where it is on but never turn it on.
- Each sound starts after the delay its packets needed over the last 20 s, so jitter and stalls raise the delay until they stop (`AudioJitterBuffer.swift`). The status bar names the codec while sound plays. Audio has its own queue in the helper and its own queue and thread in the app, apart from video and input.

## BlitzKVM firmware

The BlitzKVM firmware is JetKVM's open-source firmware ([jetkvm/kvm](https://github.com/jetkvm/kvm), GPL-2.0) with changes for desktop use, maintained in [wottpal/kvm](https://github.com/wottpal/kvm). Its [`FORK.md`](https://github.com/wottpal/kvm/blob/dev/FORK.md) lists every change, why it was made and its measurements. The app works with JetKVM's own firmware; the BlitzKVM build adds:

- Encoder settings for desktop content and near-lossless refreshes of still screens (text 60 dB instead of 33 dB).
- Keyframes on demand and a 60 s keyframe interval (a still screen costs 0.07 instead of 1.4 Mbit/s).
- Encoding that overlaps the capture (12 ms less per frame; JetKVM's own firmware does this after 0.5.12), timed by frame type, and client-driven region refreshes after typing.
- Capture buffers for Match Window modes up to 4.19 megapixels, and no HDMI re-plug when its app restarts.
- Opus stereo audio that sends nothing while the computer is silent, and Opus for the microphone that JetKVM's web interface can share.
- Wheel steps over HID-RPC and a 1 s cap on the input channel's retransmission timeout.
- Frame pacing: large frames thin out to the link's rate instead of queueing in front of the next keystroke's echo, and quality changes cost no keyframe.
- STUN servers for the app's own sessions, so it can reach the JetKVM past the Tailscale it runs itself.
- Hardening: malformed input can't crash it, password guesses run one at a time, keystrokes stay out of its logs, and an API token (JetKVM's access for scripts and AI agents) can't turn approvals or the USB link on or off. What it had against other websites is part of JetKVM's own firmware now.
- A switch, in Device Settings › JetKVM, that turns off the web interface for browsers while this app keeps connecting.
- An opt-in USB network link to the computer, for clipboard sync. The device runs its own network stack there, so none of its services (web interface, SSH) is reachable from the computer over the cable; while remote approvals are on, one port there takes the computer's approval daemon, which speaks only the approval protocol. The computer sees the link as one more network card, without internet: when you install an operating system there, pick the real card.
- The approval broker for remote approvals (D20): it checks signatures, offers requests to your devices, and clicks or types for an approved screen request with the session's input blocked and no key in its logs.
- For scripts and AI agents on JetKVM's API and MCP server: typing with another keyboard layout for one call, pressing a key again and again for up to 30 seconds to reach the BIOS, a SHA-256 check for downloaded images, the JetKVM's uptime, a video state that says when the capture is asleep and its values may be old, typing that stops when the agent cancels, and a proof that a client talks to the right JetKVM before it sends its token over the local network ([`API.md`](https://github.com/wottpal/kvm/blob/dev/API.md#set-up-a-computer)).

Install it from Device Settings › JetKVM (one button; the previous build stays on the device as a backup), and switch back to JetKVM's own release from the same menu. From 0.5.10-fork.1 on the BlitzKVM firmware doesn't update itself (the fork's D21), so JetKVM's automatic updates no longer replace it; it follows JetKVM's releases with its own (0.5.12-fork.1 carries JetKVM 0.5.12 and its development up to 27 December 2026). Installing any firmware other than JetKVM's own is at your own risk.

## Privacy and security

- **No telemetry.** The app talks to your JetKVMs, to GitHub once a day to look for updates (Settings turns that off), to pkgs.tailscale.com only when you install Tailscale from Device Settings, to public STUN servers for the direct path (below), and, with remote approvals, to the relay set in Settings › Approvals. The update check sends nothing but the request for the latest release's appcast.
- **Direct path** (on by default; Settings › Connection turns it off): when the app reaches a JetKVM over the Tailscale the JetKVM runs itself, this Mac, and the JetKVM with the BlitzKVM firmware, ask public STUN servers (Cloudflare, Google) for their internet addresses. Those servers learn the two addresses and nothing else; the session never passes them. It is protected like every WebRTC session: ICE credentials and DTLS-SRTP, whose certificate fingerprints travel over Tailscale. `BLITZKVM_STUN_SERVERS` names other STUN servers.
- **Identity before input.** A session accepts input only after the device's ID matches the one pinned on first connect.
- **HTTPS trust on first use.** The device's certificate authority is pinned; a change stops the session before any password is sent, and the app asks whether to trust the new one.
- **Passwords** live in the login keychain.
- **AI agents** (optional): each connection has a token of its own on each JetKVM, limited to its role by the JetKVM itself. Tokens are in the login keychain, never in an agent's configuration, and leave this Mac only over Tailscale, over https with the pinned certificate, or after the JetKVM proved that it knows the token.
- **Installs from Device Settings** turn on Developer Mode on the device and add the app's own SSH key (`~/Library/Application Support/BlitzKVM/SSH/`) to it, keeping any others.
- **The iPhone app** keeps passwords in its keychain, for this iPhone alone and never in a backup. A new address for a saved computer, from a code, found nearby or typed, costs its stored password: you enter it again before it goes there. A link never adds anything by itself. The last picture of each screen is stored only while the iPhone is unlocked, outside backups; Settings turns that off.
- **Browser access off** (optional, BlitzKVM firmware with the switch): the device refuses every web browser, so other websites can't reach it through yours; only apps like this one connect. JetKVM's own firmware ignores the setting.
- **Remote approvals** (optional, BlitzKVM firmware): every request is signed by the remote Mac's root daemon and the JetKVM (and so is the picture of the screen that comes with it), every decision by an approver's Secure Enclave key; the remote Mac checks decisions itself against a roster only your owner devices can sign. Messages to and from your devices are sealed (HPKE) end to end, through the relay too; the relay (Cloudflare) learns only which devices talk to which JetKVM and when. A typed password travels encrypted to a key made for that one request, and is typed only into a window the remote Mac's root daemon checked (1Password, macOS's own password dialogs, the lock screen). Browsers can't reach the broker.
- **Clipboard sync** (optional, BlitzKVM firmware with the USB link): the remote Mac accepts the app's clipboard key (`~/Library/Application Support/BlitzKVM/SSH/clipboard_ed25519`) only from the JetKVM's end of the USB link, and the app pins the remote Mac's SSH host key at setup. The session is SSH end to end, so the JetKVM relays it without seeing the clipboard. Items a password manager marks as private aren't synced.

Report security issues privately as described in [SECURITY.md](SECURITY.md).

## Development

The rest of this README is for contributors, human or agent. [`AGENTS.md`](AGENTS.md) links here.

### Scope

| Path | What it is |
|---|---|
| `macos/` | SwiftPM package and Makefile for the app. `Sources/JetKVMCore` holds testable logic (wire protocol, device models, device library and address roaming, key mapping, geometry, certificate pinning, serial text filter, audio jitter buffer); `Sources/BlitzKVM` holds the AppKit/SwiftUI app; `Tests/` holds the unit tests. |
| `cmd/blitzkvm-engine` | The helper the app launches per device. It speaks `pkg/engineipc` over stdin/stdout and logs to stderr. |
| `pkg/client` | One WebRTC connection to a device: auth, signaling, RPC, HID-RPC, video, audio, serial. |
| `pkg/session` | Connection lifecycle (reconnect, backoff, identity and TLS pinning, quality, events) on top of `pkg/client`. |
| `pkg/engine`, `pkg/engineipc` | The helper's command loop and the app↔helper framing. |
| `pkg/video` | RTP access-unit assembler and link measurements (`pkg/video/openh264`: software decoder for the emulator and tests only). |
| `pkg/protocol/{auth,signaling,jsonrpc,hidrpc,tlspin}` | Wire protocols and HTTPS certificate pinning. |
| `pkg/input` | Keyboard mapping and layout-aware paste; `layouts_gen.go` is generated. |
| `pkg/netimpair` | The slow-link model behind `BLITZKVM_IMPAIR`. |
| `pkg/emulator`, `test/emulator-serve` | A firmware-faithful fake JetKVM (behaves like firmware 0.5.9) and its CLI, so everything can be tested without hardware. |
| `approval/` | Remote approvals' protocol (`PROTOCOL.md`), a Go module of its own (MIT; the firmware builds it with Go 1.26): `wire` (envelopes, HPKE boxes, rosters, asks, decisions) and `broker` (the broker the firmware and the emulator run). `testdata/vectors.json` pins the protocol for Swift and TypeScript. |
| `apple/ApprovalKit` | The protocol in Swift for the app, the iOS app and the remote daemon: keys (Secure Enclave), the password vault, the approver's state (`ApprovalCenter`) and its WebSockets, and how a request reads on the Mac and the iPhone (`ApprovalSummary`). |
| `apple/RemoteControlKit` | The iPhone app's logic without its views: gestures, zoom, the session's layout, the computer's keys and what they type (`Resources/typing-*.json` are generated). |
| `cmd/blitzkvm-mobile` | The engine as a C library, for the iPhone app, which can't launch a helper. |
| `remote/` | What runs on the remote Mac: `blitzkvm-remote` (root daemon, GUI agent, `confirm`), the sudo plugin's PAM shim (C) and the install scripts. |
| `ios/` | The iPhone app: remote control and approvals (FMD Labs team). It compiles the Mac app's decoder, renderer, audio player and engine client as they are. |
| `relay/` | The relay: a Cloudflare Worker with a Durable Object per JetKVM, APNs pushes; deployed by the owner. |
| `third_party/openh264-go` | Vendored OpenH264 bindings with static libraries (cgo), wired in by a `replace` in `go.mod`; used by the emulator and tests, never by the app. |
| `tools/` | Latency probe, quality bench, the text upscaler's training and the approvals test rig (each with a README). |

### Setup

Requirements, as used on the development Mac:

- macOS 14 or later on Apple silicon.
- Xcode with the macOS 26 SDK or later in `/Applications/Xcode.app` (developed with 27.0). The macOS Makefile points `DEVELOPER_DIR` at it; the Command Line Tools alone cannot build the app's SwiftUI macros or its Icon Composer icon.
- Go: `go.mod` pins `toolchain go1.27.5`. Any recent `go` downloads it automatically.
- A C/C++ compiler for cgo (from Xcode), needed by the OpenH264 bindings the emulator uses.
- Optional: `ffmpeg` (H.265 and High-profile replay tests skip without it), `actionlint`, and a "Developer ID Application" certificate in the login keychain for stable signing.

### Commands

Run root targets from the repository root and macOS targets with `make -C macos <target>`, also from the root.

| Command | Does |
|---|---|
| `make build` | `go build ./...` |
| `make test` | Go tests (`-p 1`), including clipboard sync over the emulator’s SSH channel, plus the approval and vendored OpenH264 modules |
| `make test-race` | Go tests with the race detector, including the approval module |
| `make test-timing` | Timing-sensitive tests that skip themselves under `-race` (NACK loss repair, also at long round trips) |
| `make vet` / `make vulncheck` | `go vet`; govulncheck |
| `make generate` | Regenerates the enumer files (`*_enums.go`) |
| `make generate-check` | Regenerates, then fails if `git diff` is not empty, so it also fails on any uncommitted change |
| `make check` | What CI runs (`.github/workflows/ci.yml`): vet, generate-check, race tests, timing tests, govulncheck, OpenH264 tests, Swift tests (the iPhone app's kit and the Mac app's) |
| `make layouts UPSTREAM=../kvm` | Regenerates `pkg/input/layouts_gen.go` from a `jetkvm/kvm` checkout up to 0.5.11 (0.5.12 moved its layouts to another format, which the generator refuses) |
| `make typing` | Regenerates the iPhone app's typing tables, from `pkg/input`'s layouts for PCs and the ones macOS ships for Macs |
| `make emulator` | Runs the emulator on `http://127.0.0.1:8080` (no password); `go run ./test/emulator-serve --approvals` adds D20's broker, its host link at `127.0.0.1:4023`; `--sku nanokvm-pro` reports another model |
| `go -C approval test -race ./...` | The approval protocol and broker (run it with `GOTOOLCHAIN=go1.26.12` too: the firmware's Go) |
| `swift test --package-path apple/ApprovalKit` | ApprovalKit, incl. the protocol vectors |
| `swift test --package-path apple/RemoteControlKit` | The iPhone app's logic (seconds) |
| `swift test --package-path remote/blitzkvm-remote`, `make -C remote/pam test` | The remote daemon and the sudo plugin's shim |
| `make -C remote test`, `make -C remote test-matrix` | The remote side's tests, with its scenario matrix: prompts across screen sizes and places, 1Password's states, agent, keyboard and link conditions, on a simulated clock (about 20 s); `test-matrix` adds the long sweep |
| `make approvals-rig-test` | The approvals test rig's own end-to-end tests (`tools/approvals-rig`), opt-in (about a minute): the rig against the emulator's broker and the remote daemon in user mode on this Mac |
| `npm --prefix relay ci && npm --prefix relay test` | The relay (Workers runtime, APNs mocked) |
| `make -C macos app` | Builds and signs `macos/build/BlitzKVM.app`; a signed build is also copied to `~/Downloads` |
| `make -C macos firmware` | Bundles the firmware builds Device Settings installs, pinned by SHA-256 in `macos/Support/Firmware.json`: the BlitzKVM build from `FORK_BINARY` (default: `bin/jetkvm_app` of a [wottpal/kvm](https://github.com/wottpal/kvm) clone next to this repository), and JetKVM's own release from its GitHub release (downloaded once into `macos/build/firmware-cache`). `make app` runs it; a build whose binary is missing is left out |
| `make -C macos licenses` | Assembles `macos/build/licenses/Licenses.txt` (BlitzKVM › Licenses…): BlitzKVM's license, FSR's, the Go standard library's and every Go module the helper links (from the module cache), and the bundled firmware's GPL-2.0 with its source links, libopus, LVGL and BoringSSL. `make app` runs it |
| `make -C macos test` | Swift unit tests |
| `make -C macos selftest` | End to end: the app against the emulator (video, injected input, helper crash recovery) |
| `make -C macos selftest-extras` | End to end over http and https: virtual media (upload, mount, eject, delete), serial console, address probing with certificate pins |
| `make -C macos selftest-stalls` | End to end with the BlitzKVM firmware's keyframe policy: the picture may stand still no longer than a link stall, and resumes once a hidden window is shown |
| `make -C macos selftest-fullscreen` | End to end with Match Window in full screen (takes over the screen for about 20 s): the screens go off and the window shrinks as on macOS's placeholder display, then they come back; the window must fill its screen again, and the remote display must keep its mode throughout |
| `make -C macos selftest-agents` | Agent connections end to end against emulated JetKVMs: tokens and their roles, the Keychain, the MCP server, broken connections, revoking |
| `make -C macos selftest-refresh` | End to end with firmware D13's still refresh: region refreshes after typing pauses, none while typing, a full refresh after a long pause; a view-only window leaves refreshes to the device |
| `make -C macos selftest-audio` | End to end with the emulator's tone, played at zero volume: the BlitzKVM firmware's Opus in a window that turns the device's audio on (once, then reconnects), JetKVM firmware's PCMU in a view-only window, and nothing from a device whose audio is off; view-only never changes the setting |
| `make -C macos selftest-roaming` | End to end with one device at two addresses (two emulators, one device ID): the window starts at the preferred address while it is down, moves to the other, moves back once the preferred one answers, and away again once it stops (about 45 s) |
| `make -C macos selftest-update` | The updater end to end, maintainers only (it signs with the update key from the keychain): an older copy installs a newer one from a local signed appcast when it quits; an archive changed after signing is refused |
| `make -C macos run DEVICE=jetkvm.local` | Builds and opens the app connected to a device |
| `make -C macos install` | Copies the app to `/Applications` |
| `make -C macos notarize` | Notarizes with the Xcode account and staples; leaves `macos/build/BlitzKVM.zip` (see [Signing and distribution](#signing-and-distribution)) |
| `make -C macos release NOTES=notes.md` | Notarizes HEAD and publishes it as the latest GitHub release with a signed appcast, which installed apps pick up (see [Releases and updates](#releases-and-updates)) |

Focused checks, by what you changed:

- When you edit `pkg/emulator`, `pkg/client`, `pkg/session` or `pkg/engine`, run `go test -race -count=1 ./pkg/<package>`. If you touched video, NACK or netem code, also run `make test-timing`.
- When you edit `macos/Sources/JetKVMCore`, run `make -C macos test`.
- When you edit `macos/Sources/BlitzKVM`, `pkg/engineipc` or engine commands, run `make -C macos selftest` and `make -C macos selftest-extras`. If you touched video, the decoder or keyframe handling, also run `make -C macos selftest-stalls`; if you touched still refreshes (`RefreshPlanner`, `StillRefresh`, input or frame handling), `make -C macos selftest-refresh`; if you touched audio (`AudioPlayer`, `AudioJitterBuffer`, `pkg/client/audio.go`, `pkg/session/audio.go`), `make -C macos selftest-audio`; if you touched address roaming (`AddressRoaming`, the window's `roam`, address probing), `make -C macos selftest-roaming`; if you touched Match Window, full screen or how the window follows this Mac's screens (`DisplayFollower`, `matchRemoteToWindow`, `fillFullScreen`), `make -C macos selftest-fullscreen`.
- When you edit `apple/RemoteControlKit`, run its tests; when you edit `ios/`, or one of the Mac app's files that `ios/project.yml` lists, run the iPhone app's unit tests ([`ios/README.md`](ios/README.md#build-and-sign)).
- When you touch updates (`Updater.swift`, the `SU…` keys in `Info.plist.in`, Sparkle's version, `scripts/release.sh`), run `make -C macos selftest-update`.
- When you add or update a Go module the helper links, or bump a bundled firmware build, run `make -C macos licenses` and check that it succeeds (it fails on a module without a license file).
- Before you push, run `make check` (or its steps individually while the tree is dirty, since `generate-check` needs a clean tree).

A passing self-test prints a JSON report and ends with `selftest passed: …`. Any other ending is a failure.

### Architecture

```
BlitzKVM.app (Swift)                          one helper per device
  DeviceWindowController ── VideoDecoder (VideoToolbox) ── VideoView (Metal)
  AudioPlayer (AVAudioConverter, AudioJitterBuffer, AVAudioEngine)
  InputController, VirtualMediaWindow, SerialConsoleWindow, Settings, Updater (Sparkle)
        │  length-prefixed frames over stdin/stdout (pkg/engineipc ⇄ EngineProtocol.swift)
        ▼
  blitzkvm-engine (Go): engine → session.Controller → client.Client
        │  HTTPS/HTTP login, WebSocket signaling, WebRTC (H.264/H.265 and Opus/PCMU RTP; data channels rpc, hidrpc, serial)
        ▼
  JetKVM device (firmware 0.5.9)        or        pkg/emulator for tests
```

Invariants that changes must keep:

- **Input only after identity is confirmed.** The session is `connected`, the only phase that accepts input, only after the device ID matches the pinned one. That check happens before login when the device answers `GET /device` without a password, otherwise over RPC right after login. A device ID learned on first connect pins later reconnects.
- **HTTPS trust on first use.** `pkg/protocol/tlspin` pins the device CA that the presented chain is signed up to (the firmware issues a leaf per hostname, signed by a device CA it sends along). Publicly trusted devices are pinned to public trust (`webpki`). A change stops the session before any password is sent; the app offers "Trust New Certificate". The Swift probe (`CertificatePin.swift`) mirrors these rules.
- **Video:** the engine assembles RTP into access units (`pkg/video`) and forwards them; when the app falls behind, it drops to the next keyframe rather than queueing. The app offers H.265 (H.264 stays in the offer as a fallback); JetKVM picks H.265 whenever the offer contains it. `--h264` exists only for the self-tests, because the emulator's live test pattern is H.264. The app renders on its own queue as frames arrive: NV12 → RGB at the source size (chroma upsampled at the stream's siting), then resampled to the drawable (`VideoView.swift`); the layer is tagged sRGB because the captured desktop is sRGB-encoded.
- **Audio stays off the video path:** its own queue and writer in the helper (overflow drops audio, never video), its own decode queue and output thread in the app.
- **One owner per session:** `pkg/session` runs the connect/reconnect loop on one goroutine; results of slow RPCs are applied only if their client is still current.

### Rules for contributors and agents

Mandatory:

1. **Never send keyboard or mouse input to, change settings on, or reboot a real JetKVM whose target is the machine you are working on.** Keystrokes would type into your own session. Use `--view-only` against it. Live Go tests run whenever `JETKVM_BASE_URL` is set and they send key presses; settings changes and reboots are additionally gated by `JETKVM_LIVE_ALLOW_SETTING_MUTATIONS=1` and `JETKVM_LIVE_ALLOW_DISRUPTIVE=1`. Do not set these for that device.
2. **Base claims about device behaviour on the firmware source** (`jetkvm/kvm` at the release you target, for example tag `release/0.5.12`, and [wottpal/kvm](https://github.com/wottpal/kvm) for the BlitzKVM build, whose `FORK.md` › Base names its upstream release), with file references. When the emulator and firmware disagree, fix the emulator to match the firmware; never shape the emulator around the client.
3. **Change the engine IPC on both sides at once:** `pkg/engineipc/engineipc.go` and `macos/Sources/JetKVMCore/EngineProtocol.swift`.
4. **No firmware on hardware it wasn't built for.** Every build in `Firmware.json` names its `models`; keep the model and processor checks in front of an install (`DeviceModel`, `installFirmware`). What a device can do comes from `getFirmwareFeatures`, never from its model. Before you write code for another device, read [docs/DEVICES.md](docs/DEVICES.md): the JetKVM stays the only supported one until a real device has been tested.
5. **Do not edit generated files by hand:** `*_enums.go` (run `make generate`), `pkg/input/layouts_gen.go` (run `make layouts UPSTREAM=…`) and `typing-*.json` (run `make typing`). `pkg/emulator/params.go` mirrors upstream `rpcHandlers` parameter lists for release 0.5.9; it was extracted with a one-off script that is not committed, so update it from upstream `jsonrpc.go` when targeting a new firmware.
6. **Regi** (AGPL-3.0, another JetKVM client) is learn-only: never read its source while implementing, and never copy from it.
7. **Security changes need an attack test.** When you change identity checks, TLS pinning or credential handling, add a test that plays the attacker (see `pkg/session/tls_test.go`, where an intercepting proxy must not receive the password) and confirm it fails without your fix.
8. **Never commit credentials:** no signing identities, private keys, passwords or API keys. Notarization uses the account signed into Xcode.
9. **Never commit details of your own setup:** no real device or computer addresses (LAN or Tailscale), tailnet names, device IDs, usernames, home-directory paths or personal email addresses, in code, tests, docs, plans or commit messages. Use placeholders: `192.168.1.40` for a device, `100.64.0.20` and `100.64.0.21` for tailnet addresses, `mac-mini-jetkvm.example.ts.net`, device ID `0123456789abcdef`. Commit with your GitHub noreply address.

Preferred:

- Give tests a negative control: break the code on purpose and check that the test fails.
- Use event-driven waits, and `ICELoopbackOnly: true` for emulator-backed tests. A Mac with several network interfaces makes ICE slow and flaky otherwise.
- Keep comments short and about why. Match the surrounding style (Go: gofmt; Swift: existing file conventions).

Ask the owner before you:

- act on real hardware beyond view-only use;
- push to `main` or to any remote other than the working branch;
- notarize or publish a build, deploy the relay, or submit the iOS app;
- delete images from a real device's storage;
- change the roadmap or a recorded design decision.

CI (`.github/workflows/ci.yml`) runs `make check`'s steps and an unsigned build of the Mac app on macOS 26, and the iPhone app's build and unit tests on Xcode 27, on pull requests and on demand, and on pushes to `main` while the repository is public (macOS minutes are billed on private repositories). `webui-smoke.yml` runs JetKVM's own web UI against the emulator, on demand.

### Signing and distribution

`make -C macos app` signs with a "Developer ID Application" identity from the login keychain. It prefers the team that signed `/Applications/BlitzKVM.app` and otherwise uses the first available identity. This keeps Accessibility permission stable across rebuilds. Signed builds use the hardened runtime and a secure timestamp. Without a Developer ID the build uses ad hoc signing, which can reset permissions on every rebuild. Override with `SIGN_IDENTITY="…"`. Set `COPY_TO=` (empty) to skip the `~/Downloads` copy.

`make -C macos notarize` notarizes with the Apple ID signed into Xcode (Settings → Accounts) for the selected signing team. It needs no app-specific password or API key. `macos/scripts/notarize.sh` wraps the signed app in a minimal Xcode archive, uploads it with `xcodebuild -exportArchive`, and waits until Apple has processed it (usually a few minutes). It then fetches the stapled app with `xcodebuild -exportNotarizedApp` and leaves `macos/build/BlitzKVM.zip`, also copied to `~/Downloads`. Notarizing publishes the build to Apple, so only do it when the owner asks for a shareable build.

The app shows its licenses under BlitzKVM › Licenses…, assembled at build time (`make -C macos licenses`); the bundled firmware builds are GPL-2.0, and that window links their source.

### Releases and updates

The app updates itself with [Sparkle](https://sparkle-project.org) (`Updater.swift`) from `SUFeedURL`, the appcast of the latest GitHub release. Info.plist requires a signed feed and archive verification before extraction (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`), and its `SUPublicEDKey` is the public half of the update key, whose private half is in the maintainer's login keychain (Sparkle's `generate_keys`, account `blitzkvm`). Releases are built, notarized and signed on that Mac; nothing in CI holds a key.

To release: set `CFBundleShortVersionString` in `macos/Support/Info.plist.in`, commit and push to `main`, write the release notes (Markdown, they appear in the update window), then run `make -C macos release NOTES=notes.md` from the repository root. `macos/scripts/release.sh` refuses a dirty tree, a HEAD that isn't `origin/main`, an app that isn't notarized or isn't of HEAD, an existing tag, and a keychain key that doesn't match `SUPublicEDKey`. It then signs the appcast (`generate_appcast`, release notes embedded) and creates release `v<version>` with `BlitzKVM.zip`, `appcast.xml` and `SHA256SUMS.txt`, marked latest. The build number is the commit count, so every release outranks the last.

Mandatory:
- **Back up the update key** (`macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys --account blitzkvm -x <file>`, into a password manager, then delete the file). Without it, installed apps can't verify any later update and every user has to download the app again by hand.
- **Never commit the key** or put it in CI.

`make -C macos selftest-update` tests the whole path before a release: an older copy (another bundle identifier, so your own app's update settings stay untouched) runs a self-test with `BLITZKVM_UPDATE_FEED` pointing at a local appcast signed with the real key, and must have installed the newer copy once it quits; an archive changed after signing must not be installed. Self-tests check for updates only when `BLITZKVM_UPDATE_FEED` is set.

### Command-line options

Also used by the self-tests:

| Option | Meaning |
|---|---|
| `--device <address>` | Connect to an address instead of showing the device library. Self-tests also take a list (`a,b`, most preferred first): the window starts at the first and roams only between those |
| `--view-only` | Never send keyboard or mouse input |
| `--scale actualSize\|fit\|pixelExact\|integer\|matchWindow`, `--match-scale 1.5`, `--match-refresh 60\|auto`, `--scaling-filter lanczos`, `--local-pointer hidden\|dot\|arrow`, `--profile mac\|pc`, `--window-size 1280x720`, `--full-screen` | View and input overrides |
| `--selftest <seconds>` and `--crash-engine-after`, `--inject-input`, `--exercise-extras`, `--snapshot <png>`, `--hide-after <seconds>`, `--max-freeze-ms <ms>`, `--set-quality-after 4:low,9:maximum`, `--toggle-status-bar-after <seconds>`, `--shrink-full-screen-after <seconds>`, `--type-pauses`, `--expect-audio opus\|pcmu\|none` | Self-test mode (prints JSON, exits 0 on success). The window floats above other windows and never captures your own keyboard or pointer; only `--inject-input` and `--type-pauses` (typing bursts, then checks the still refreshes) send input. A device the self-test makes up shows at Actual Size unless `--scale` says otherwise. `--shrink-full-screen-after` (with `--full-screen --scale matchWindow`) plays a closed MacBook whose monitor sleeps and wakes. Self-tests play no audio, except with `--expect-audio`, which plays it at zero volume and fails unless it came in that codec (or none came). The window's number is logged (`selftest: window number N`) for `screencapture -l N` |
| `--setup check\|install-tailscale\|login\|restart\|install-firmware[=blitzkvm\|stock]\|password=<new password>\|change-password=<new password>\|remove-password\|browser-access=off\|on\|clipboard\|clipboard-on\|clipboard-off\|clipboard-remove\|clipboard-roundtrip\|tab=general\|remotecomputer\|jetkvm\|snapshot=<png>`, `--setup-snapshot <png>`, `--wake` | With `--selftest`: opens Device Settings at its JetKVM tab, runs the actions (several, comma-separated, in turn), and reports the states (`setup`, `setupOK`); the snapshot renders the sheet (`snapshot=` between two actions; `tab=` switches its tab first). `clipboard-roundtrip` puts a token on this Mac's clipboard, types a command on the remote Mac that appends `-back` to its clipboard (its frontmost window must be a shell prompt) and waits for the result here (`clipboardRoundtrip`). `--wake` wakes the target once connected (no keystrokes) |
| `--latency-probe <samples>` | Measures input-to-photon latency against `tools/latency-probe/latency.html` on the target (prints JSON, exits). Like a self-test, its window floats, lets the pointer pass through, and leaves the library and update checks alone; it reads a saved device's password |
| `--quality auto\|minimal\|low\|balanced\|high\|maximum` | Automatic stream quality or a fixed level for this window |
| `mcp [--connection <name>]` | The MCP server for an agent connection (default: `blitzkvm`) on standard input and output, without a window. The app needn't run. Agents start it; see [AI agents](#ai-agents) |
| `--open agents-demo`, `--snapshot-agents <dir>` | The agent screens with sample data, live or as PNGs, to work on them without a JetKVM |
| `--open settings\|licenses\|devices` | Opens Settings, Licenses or the Devices window (the welcome screen on first launch) at launch and logs its window number (`opened settings: window number N`) |
| `--open approval-panel`, `--snapshot-approval-panel <dir>` | The approval panel with sample requests and a menu of them (no JetKVM, no approvals, no update checks), to work on the panel; the second writes every sample as a PNG (2x, light and dark) without opening a window, and exits |

Environment: `BLITZKVM_FOLDER` replaces `~/Library/Application Support/BlitzKVM` (and the keychain service of agents' tokens), to test the whole app beside your own. `JETKVM_DEVICE` and `JETKVM_PASSWORD` stand in for `--device` and a password. `BLITZKVM_UPDATE_FEED` replaces the update feed (`SUFeedURL`), to test a release before publishing it. `BLITZKVM_DEBUG_BLACKHOLE=period:duration` (seconds) makes the helper drop all session traffic for `duration` every `period`, to reproduce network hiccups. `BLITZKVM_IMPAIR` runs the session's traffic through a model of a slow link, both ways (`pkg/netimpair`): a profile (`lte`, `lte-congested`, `wifi-hotel`, `derp`), settings (`rate=4mbit,queue=1s,delay=40ms,jitter=5ms,loss=1%,burst=3,outage-every=20s,outage=200ms-800ms`, or `trace=<Mahimahi file>` for the rate), or a profile with overrides (`lte,loss=1%`). The helper logs what the link did when the session ends; `BLITZKVM_BENCH=60s go test -run TestSlowLinkBenchmark ./pkg/emulator` runs the session with automatic quality through each profile, against the emulator's model of the patched encoder (`BLITZKVM_BENCH_CONTENT=desktop|scroll|motion`). `BLITZKVM_ENGINE` points at a helper binary for development. `BLITZKVM_STUN_SERVERS` (space-separated `stun:` URLs) replaces the STUN servers of the direct path; an unreachable one (`stun:192.0.2.1:3478`) tests the fallback to Tailscale. `BLITZKVM_LOG_LEVEL` (error, warn, info, debug, trace) sets Go logging in the helper.

Where things live:

- Device library: `~/Library/Application Support/BlitzKVM/devices.json`.
- Passwords: the login keychain, service `xyz.scio.blitzkvm`, account = the device's ID (the entry's UUID until the ID is learned on first connect).
- SSH keys: `~/Library/Application Support/BlitzKVM/SSH/`, `id_ed25519` for installs on the device and `clipboard_ed25519` for clipboard sync with remote Macs.
- Logs: `~/Library/Logs/BlitzKVM/app.log` holds app messages and each helper's stderr. For remote approvals it says when a request came, how it ended (after how long, on which approver, with the JetKVM's note) and why one was dropped. The JetKVM's `/userdata/jetkvm/last.log` has one line per step of a request (`approvals: req <id> …`, never a secret; BlitzKVM firmware after 0.5.10-fork.1), and the remote Mac has `/Library/Logs/BlitzKVM/remote.log` (the daemon) and `remote-agent.log` (its agent), both for root only.
- Update settings: the app's user defaults (`xyz.scio.blitzkvm`, Sparkle's `SU…` keys).
- AI agents: connections, the IDs of their tokens and tokens still to revoke in `~/Library/Application Support/BlitzKVM/agents.json`; the tokens in the login keychain, service `xyz.scio.blitzkvm.agents`.
- Remote approvals: paired JetKVMs and their rosters in `~/Library/Application Support/BlitzKVM/approvals.json`; this Mac's approver keys (Secure Enclave key references and the seal key) in the login keychain, service `xyz.scio.blitzkvm.approvals`; passwords for the JetKVM to type in the same keychain under `xyz.scio.blitzkvm.approvals.vault`, sealed to a Secure Enclave key that needs Touch ID or the Mac's password. On the JetKVM: `/userdata/jetkvm/approvals/` (broker key, roster). On the remote Mac: `/Library/Application Support/BlitzKVM/Remote/` (daemon, its key and roster), `/usr/local/lib/pam/pam_blitzkvm.so` and one line in `/etc/pam.d/sudo_local`.

### Troubleshooting

- **`external macro implementation type 'SwiftUIMacros…' could not be found`:** you ran `swift build` with the Command Line Tools. Build through `make -C macos …`, which selects Xcode.
- **The picture stands still while the status bar still shows frames arriving:** something waited for a keyframe without asking for one. Every wait asks for a keyframe and normally ends within tens of milliseconds. `app.log` names each wait and how long it lasted (`video resumed at a keyframe after …`), and a watchdog logs `video watchdog: …` if frames arrive but none decode or reach the screen.
- **The picture stops after changing Stream Quality (or on its own, with Automatic):** BlitzKVM firmware before 2026-10-11 stopped encoding when a quality change switched between 60 and 30 fps, until the stream restarted. Install the current build.
- **Keyboard and pointer stop while the picture stays live, then work again:** the data channels (SCTP) were waiting out a retransmission timer after lost packets. The helper caps that timer at 1 s, and so does the BlitzKVM firmware (D09). `app.log` records `input data channels stalled` and `… recovered` with the duration.
- **`<` and `^` (or `` ` `` and `§`) come out swapped:** check the device's Remote Computer › Operating system. A Mac gets each key's key code unchanged, Windows and Linux its position. On a Mac remote that was told the JetKVM is an ISO keyboard (Keyboard Setup Assistant), they swap again: set it back to ANSI there with System Settings › Keyboard › Change Keyboard Type….
- **No sound:** the remote computer plays to another output. Choose the JetKVM there (a Mac lists it as "Playback Inactive" in System Settings › Sound › Output), and check View › Play Audio.
- **Emulator-backed tests time out in ICE:** set `ICELoopbackOnly: true` on both the emulator config and the client or session config.
- **`make generate-check` fails right after editing:** expected. It requires a clean tree; commit first or run the other `check` steps directly.
- **"This JetKVM has no password and doesn't answer to this name":** without a password, firmware after 0.5.12 answers only to its IP address and names it knows as its own (its host name, those of its DHCP lease, Tailscale and NetBird), so that no website can reach it through a browser under another name. Use the IP address, set a password, or add the name in the JetKVM's web interface (Settings › Password and HTTPS).
- **A device shows "not reachable" although it is up, and it uses https:** its certificate may have changed. Choose Try Anyway to see the certificate alert and decide whether to trust the new one.
- **Screenshots of app windows come out empty or fail:** the capturing process needs Screen Recording permission.
- **staticcheck:** not used. It cannot read go1.27 export data yet.

### Related docs

- [BENCHMARKS.md](BENCHMARKS.md): latency, picture quality, bandwidth, slow links and audio, with methods. Read it before claiming a performance change, and add your measurement there.
- The engineering plan (roadmap, decision log, measurement rounds) is the owner's and not in the repository; code comments cite it as "plan §N". Its measurements are in BENCHMARKS.md. Ask the owner before you change architecture, the roadmap or a recorded decision.
- [docs/DEVICES.md](docs/DEVICES.md): how the app tells device models apart, what still assumes a JetKVM, and how to add a device.
- [`tools/latency-probe/README.md`](tools/latency-probe/README.md), [`tools/quality-bench/README.md`](tools/quality-bench/README.md), [`tools/text-upscaler/README.md`](tools/text-upscaler/README.md): the measurement tools and the upscaler's training.
- [`third_party/openh264-go/README.md`](third_party/openh264-go/README.md): the vendored OpenH264 bindings.
- Firmware: [wottpal/kvm](https://github.com/wottpal/kvm) (`FORK.md`: every difference from upstream, releases, procedures) and [`firmware/DEPLOY.md`](firmware/DEPLOY.md) (installing a build by hand). Upstream [jetkvm/kvm](https://github.com/jetkvm/kvm) develops on `dev`; releases are on `release/X.Y.Z` branches.

## License

MIT, see [`LICENSE`](LICENSE). The app also contains AMD FidelityFX Super Resolution 1 (MIT) and Go modules under their own licenses, and it bundles JetKVM firmware builds under the GPL-2.0 (source: [wottpal/kvm](https://github.com/wottpal/kvm), [jetkvm/kvm](https://github.com/jetkvm/kvm)). BlitzKVM › Licenses… lists them all with their full texts.

JetKVM is a trademark of its owner; BlitzKVM is an independent project and not affiliated with or endorsed by JetKVM.
