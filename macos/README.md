# BlitzKVM for macOS

The Mac app: a SwiftPM package (AppKit, SwiftUI, Metal, VideoToolbox) and a Makefile that puts the bundle together. The app shows the picture, takes the input and holds the settings. Each open device has a Go helper of its own, `blitzkvm-engine`, which owns the connection ([architecture](../README.md#architecture)). How to use the app is in the [guide](../docs/GUIDE.md); releasing it is in [Updating and releasing](../docs/RELEASING.md).

**Contents:** [Rules](#rules) · [Build and install](#build-and-install) · [Commands](#commands) · [Checks](#checks-by-what-you-changed) · [Signing](#signing-and-distribution) · [Source map](#source-map) · [Options](#command-line-options) · [Environment](#environment) · [Where things live](#where-things-live) · [Troubleshooting](#troubleshooting)

## Rules

The [repository's rules](../README.md#rules-for-contributors-and-agents) apply. These come up here:

- **Never send input to a JetKVM whose target is the Mac you work on.** It would type into your own session. Start the app with `--view-only` against it, and never use `--inject-input`, `--type-pauses`, `--latency-probe` or `--setup` there. To try input, use the emulator.
- **Change the engine's wire format on both sides at once:** `Sources/JetKVMCore/EngineProtocol.swift` and `../pkg/engineipc/engineipc.go`.
- **Don't edit generated files:** `Support/AppIcon.icns` (`make -C macos icon`) and `Sources/BlitzKVM/TextUpscalerWeights.swift`. The trainer in `tools/text-upscaler` is an older one, and its output must not replace these weights.
- **Keep the model and processor checks in front of a firmware install** (`DeviceModel`, `installFirmware` in `JetKVMSetup.swift`).
- **The iPhone app compiles files from here:** all of `JetKVMCore`, and the files of `BlitzKVM` that [`ios/project.yml`](../ios/project.yml) lists. Run its tests too when you change one.
- **Notarizing and releasing need the owner's go-ahead.**

## Build and install

You need Apple silicon, Xcode with the macOS 26 SDK or later in `/Applications/Xcode.app`, Go and `xz` (`brew install go xz`). From the repository root:

```sh
make -C macos app        # builds macos/build/BlitzKVM.app
make -C macos install    # builds it and replaces /Applications/BlitzKVM.app
make -C macos run DEVICE=192.168.1.40    # builds it and connects to a JetKVM

# with `make emulator` running in another terminal
macos/build/BlitzKVM.app/Contents/MacOS/BlitzKVM --device 127.0.0.1:8080 --h264
```

- The first build downloads Sparkle, the Go modules and JetKVM's own firmware.
- The BlitzKVM firmware comes from `../kvm/bin/jetkvm_app`, next to this repository. Without it, the build warns and leaves that firmware out; with another binary than the pinned one, it stops ([what to do](../docs/RELEASING.md#restore-the-pinned-binary)).
- With a Developer ID, the build is also copied to `~/Downloads`, replacing the copy there. `COPY_TO=` (empty) turns that off.
- Always build through `make`. It selects Xcode, which plain `swift build` may not.

## Commands

Run them from the repository root.

| Command | Does |
|---|---|
| `make -C macos app` | Builds and signs `macos/build/BlitzKVM.app`. Runs `engine`, `swift`, `icon`, `firmware`, `licenses` and `remote` |
| `make -C macos firmware` | Bundles the firmware builds that `Support/Firmware.json` pins by SHA-256. `FORK_BINARY=` names another BlitzKVM binary |
| `make -C macos licenses` | Writes `macos/build/licenses/Licenses.txt` for BlitzKVM › Licenses…. Fails on a Go module without a license file |
| `make -C macos remote` | Builds the [remote side of approvals](../remote/README.md) and signs it with the app's identity. Only warns if it doesn't build |
| `make -C macos icon` | Compiles the [app icon](Support/README.md) |
| `make -C macos test` | Unit tests |
| `make -C macos run DEVICE=<address>` | Builds the app and connects it to a device |
| `make -C macos install` | Builds the app and copies it to `/Applications` |
| `make -C macos notarize` | Notarizes the app and leaves `macos/build/BlitzKVM.zip` ([below](#signing-and-distribution)). Ask the owner first |
| `make -C macos check-release-bundle` | Checks the built app's firmware hashes, remote files and signing team. To test the checks on copies of a signed build, run `bash scripts/test-release-bundle.sh` from `macos/` |
| `make -C macos release NOTES=/tmp/notes.md` | Checks the bundle, notes (absolute path), Git state and update key before notarization and again before publication. Ask the owner and follow the [runbook](../docs/RELEASING.md#release-a-version) |
| `make -C macos clean` | Deletes `macos/build` and `macos/.build` |

**Self-tests** run the built app against the emulator. Each opens a window, prints a JSON report and ends with `… passed: …`. Any other ending is a failure. They share ports and files in `macos/build`, so run one at a time.

| Command | Checks |
|---|---|
| `make -C macos selftest` | Video, injected keys and pointer, recovery from a crashed helper. H.265 only with `ffmpeg` installed |
| `make -C macos selftest-extras` | Virtual media, serial console and address probing, over http and https with certificate pins |
| `make -C macos selftest-stalls` | The picture stands still no longer than a link stall, and resumes when a hidden window is shown |
| `make -C macos selftest-refresh` | Still refreshes (firmware D13): of regions after typing pauses, none while typing, a full one after a long pause. A view-only window leaves them to the device |
| `make -C macos selftest-audio` | Opus and PCMU, played at zero volume. The device's audio is turned on once; a view-only window never changes it |
| `make -C macos selftest-roaming` | One device at two addresses: the window moves to the one that answers and back to the preferred one (about 45 s) |
| `make -C macos selftest-agents` | Agent connections: tokens and roles, Keychain, MCP server, broken connections, revoking. Has no window |
| `make -C macos selftest-fullscreen` | Match Window in full screen after the screens slept. **Takes over the screen** for about 20 s |
| `make -C macos selftest-update` | The updater, on the [release Mac](../docs/RELEASING.md#test-the-updater) only: it signs with the real update key |

### Checks by what you changed

| You changed | Run |
|---|---|
| `Sources/JetKVMCore` | `test` |
| `Sources/BlitzKVM`, `pkg/engineipc` or engine commands | `test`, `selftest`, `selftest-extras` |
| Video, the decoder, keyframes | also `selftest-stalls` |
| Still refreshes: `RefreshPlanner`, `StillRefresh`, input or frame handling | also `selftest-refresh` |
| Audio: `AudioPlayer`, `AudioJitterBuffer`, `audio.go` in `pkg/client` or `pkg/session` | also `selftest-audio` |
| Address roaming: `AddressRoaming`, the window's `roam`, address probing | also `selftest-roaming` |
| Agents: `Agent*.swift`, `MCPServer.swift` | also `selftest-agents` |
| Match Window, full screen, this Mac's screens: `DisplayFollower`, `matchRemoteToWindow`, `fillFullScreen` | also `selftest-fullscreen` |
| Updates: `Updater.swift`, the `SU…` keys in `Info.plist.in`, Sparkle, `scripts/release.sh` | `selftest-update` |
| A Go module of the helper, or a bundled firmware | `licenses` |

## Signing and distribution

`make -C macos app` signs with a "Developer ID Application" certificate from the login keychain: the one of the team that signed `/Applications/BlitzKVM.app`, otherwise the first. macOS then keeps the Accessibility permission across rebuilds. Without a certificate the build is signed ad hoc, and macOS may ask for that permission again after every build. A remote side installed from such a build also can't approve prompts on the remote Mac's screen or update itself, because both need a Developer ID. `SIGN_IDENTITY="…"` picks a certificate, `SIGN_IDENTITY=-` signs ad hoc as CI does.

`make -C macos notarize` uses the Apple ID signed into Xcode, without an app-specific password or API key. `scripts/notarize.sh` wraps the signed app in an Xcode archive, uploads it, waits for Apple (usually a few minutes, at most 30) and fetches the stapled app. It sends the build to Apple, so run it only when the owner wants a build to hand out.

## Source map

`Sources/JetKVMCore` holds logic without a window, with unit tests. `Sources/BlitzKVM` is the app. The files to start from:

| For | Read |
|---|---|
| Launch, options, menus | `main.swift` |
| One device's window: session, view modes, status bar | `DeviceWindowController.swift` |
| The helper: launch, frames, calls | `EngineProcess.swift`, `JetKVMCore/EngineProtocol.swift` |
| Picture | `VideoDecoder.swift`, `VideoView.swift` (Metal shaders included), `TextUpscaler.swift`, `FSR.swift` |
| Sound | `AudioPlayer.swift`, `JetKVMCore/AudioJitterBuffer.swift` |
| Keyboard and pointer | `InputController.swift`, `JetKVMCore/KeyMap.swift`, `LocalShortcuts.swift` |
| Match Window | `DisplayFollower.swift`, `JetKVMCore/RemoteDisplay.swift`, `JetKVMCore/Geometry.swift` |
| Saved devices, addresses, certificates | `DevicesWindow.swift`, `JetKVMCore/DeviceLibrary.swift`, `AddressRoaming.swift`, `CertificatePin.swift` |
| Device Settings, firmware, Tailscale | `DeviceSettingsView.swift`, `JetKVMSetup.swift` (one in each target; code comments say "JetKVM Setup") |
| Clipboard sync | `ClipboardBridge.swift`, `ClipboardSync.swift` (one in each target); the sync itself is in `pkg/hostlink` |
| Remote approvals | `ApprovalService.swift`, `ApprovalsSetup.swift`, `ApprovalPanel.swift`, `apple/ApprovalKit` |
| AI agents | `AgentsService.swift`, `AgentCommand.swift`, `JetKVMCore/AgentBridge.swift`, `MCPServer.swift` |
| Updates, secrets, log | `Updater.swift`, `Keychain.swift`, `AppLog.swift` |
| Self-tests | `SelfTest.swift`, `LatencyProbe.swift`, and the targets in the `Makefile` |

`Support/` has the Info.plist template (the version is there), the pinned firmware builds, license texts and the icon. `scripts/` has what the Makefile calls.

## Command-line options

Pass them to `macos/build/BlitzKVM.app/Contents/MacOS/BlitzKVM`. Unknown options are ignored.

**Connect and view**

| Option | Meaning |
|---|---|
| `--device <address>` | Connects at launch. Uses the saved device with that address, otherwise a new one, which is saved once it has connected |
| `--view-only` | Never sends keyboard or mouse input |
| `--scale <mode>` | `actualSize`, `fit`, `pixelExact`, `integer` or `matchWindow` |
| `--match-scale <factor>`, `--match-refresh <Hz>\|auto` | Match Window's scale and refresh rate |
| `--scaling-filter <filter>` | `automatic`, `fsr`, `fsrSharp`, `easu`, `lanczos` or `catmullRom` |
| `--quality <level>` | `auto`, `minimal`, `low`, `balanced`, `high` or `maximum` |
| `--local-pointer <look>` | `hidden`, `dot` or `arrow` |
| `--profile mac\|pc` | Which modifier keys the remote computer expects |
| `--window-size <W>x<H>`, `--full-screen` | The window's content size in points; full screen at launch |
| `--h264` | Offers only H.264. Needed for the emulator's live picture; without it the window stays empty |

**Open one thing**

| Option | Meaning |
|---|---|
| `--open <window>` | `devices`, `licenses`, `settings`, or a tab of Settings: `agents`, `approvals`, `permissions`, `shortcuts`. Logs the window's number for `screencapture -l` |
| `--open approval-panel`, `--open agents-demo` | The approval panel or the agent screens with sample data, without a JetKVM |
| `--snapshot-approval-panel <dir>`, `--snapshot-agents <dir>` | Writes those samples as PNGs and exits, without a window |
| `mcp [--connection <name>]` | Must come first. The MCP server for an [agent connection](../docs/GUIDE.md#ai-agents) (default `blitzkvm`) on standard input and output. Agents start it; the app needn't run |

**Measure and test**

- `--selftest <seconds>` connects to `--device`, runs that long, prints a JSON report and exits with 0 on success.
  - The window floats above others and never captures your keyboard or pointer.
  - It doesn't touch the device library, the Keychain or update checks, and plays no sound. A password comes from `JETKVM_PASSWORD`.
  - It shows an unsaved device at Actual Size unless `--scale` says otherwise, so the remote display keeps its mode.
  - `--device a,b` takes several addresses, the preferred one first, and roams only between those.
  - The log has the window's number (`selftest: window number N`).
- `--latency-probe <samples>` measures input to picture against `tools/latency-probe/latency.html` on the target, prints JSON and exits. **It sends input.** It behaves like a self-test, but reads a saved device's password from the Keychain. See its [README](../tools/latency-probe/README.md).

With `--selftest`:

| Option | Adds |
|---|---|
| `--inject-input` | Sends test keys and pointer events |
| `--type-pauses` | Types in bursts and checks the still refreshes |
| `--crash-engine-after <seconds>` | Kills the helper and expects it to recover |
| `--exercise-extras` | Uploads, mounts and ejects an image and uses the serial console. Emulator only |
| `--hide-after <seconds>` | Hides the window for 2 s |
| `--max-freeze-ms <ms>` | Fails if the picture stood still for longer |
| `--set-quality-after 4:low,9:maximum` | Changes the stream quality at these seconds |
| `--toggle-status-bar-after <seconds>` | Shows or hides the status bar |
| `--shrink-full-screen-after <seconds>` | Plays a closed MacBook whose monitor sleeps and wakes. With `--full-screen --scale matchWindow` |
| `--expect-audio opus\|pcmu\|none` | Plays the sound at zero volume and fails unless it came in that codec, or none came |
| `--snapshot <png>` | Saves the last picture |
| `--wake` | Sends Wake Computer's USB signal once connected, no keystrokes |
| `--setup <actions>`, `--setup-snapshot <png>` | Opens Device Settings at its JetKVM tab, runs the actions below in turn (separated by commas), and saves the sheet as a picture at the end |

All `--setup` actions but those under Look change the JetKVM, the remote Mac or the saved setup for real:

- **Look:** `check`, `tab=general|remotecomputer|jetkvm`, `snapshot=<png>`.
- **JetKVM:** `restart`, `install-firmware[=blitzkvm|stock]`, `browser-access=on|off`.
- **Password:** `password=<new>` (the first one), `change-password=<new>`, `remove-password`.
- **Tailscale:** `install-tailscale`, `login`.
- **Clipboard sync:** `clipboard` (set up), `clipboard-on`, `clipboard-off`, `clipboard-remove`, `clipboard-roundtrip`. The last one types a command on the remote Mac, whose frontmost window must be a shell prompt, and waits for the changed clipboard here.

## Environment

| Variable | Meaning |
|---|---|
| `JETKVM_DEVICE`, `JETKVM_PASSWORD` | Stand in for `--device` and the stored password |
| `BLITZKVM_FOLDER` | Replaces `~/Library/Application Support/BlitzKVM`, to test the whole app beside your own. Agents' tokens then use another Keychain service, and the app doesn't check for updates. Device passwords and the log stay shared |
| `BLITZKVM_UPDATE_FEED` | Replaces the update feed, also in self-tests, which otherwise never check |
| `BLITZKVM_ENGINE` | Another helper binary |
| `BLITZKVM_LOG_LEVEL` | The helper's log: `error` (default), `warn`, `info`, `debug`, `trace` |
| `BLITZKVM_STUN_SERVERS` | Replaces the [direct path's](../docs/PRIVACY.md) STUN servers, separated by spaces. An unreachable one (`stun:192.0.2.1:3478`) tests the fallback to Tailscale |
| `BLITZKVM_IMPAIR` | Runs the session through a model of a slow link, both ways ([`pkg/netimpair/spec.go`](../pkg/netimpair/spec.go) lists every key): a profile (`lte`, `lte-congested`, `wifi-hotel`, `derp`), settings (`rate=4mbit,queue=1s,delay=40ms,loss=1%`) or both (`lte,loss=1%`). The helper logs what the link did |
| `BLITZKVM_DEBUG_BLACKHOLE=<period>:<duration>` | Drops all session traffic for `duration` seconds in every `period` |
| `BLITZKVM_UPSCALER=fsr\|catmull` | Enlarges with FSR 1 or Catmull-Rom instead of the text upscaler |
| `BLITZKVM_RCAS_STOPS=<stops>` | FSR's sharpening: 0 is the strongest, 0.5 the default |
| `BLITZKVM_CHROMA=bicubic` | Turns off color rebuilt from brightness |
| `BLITZKVM_COLOR_MATRIX=709` | Uses the color matrix the stream declares. Normally the app assumes BT.601, which the JetKVM's HDMI bridge always sends |
| `BLITZKVM_DISPLAY_SYNC=1` | Presents frames in step with the display, which costs latency |
| `BLITZKVM_GPU_TIMING=1` | Logs the GPU time per frame |

The latency probe's `BLITZKVM_PROBE_…` variables are in its [README](../tools/latency-probe/README.md), the slow-link benchmark's `BLITZKVM_BENCH…` in [BENCHMARKS.md](../BENCHMARKS.md#reproduce).

## Where things live

On this Mac:

| What | Where |
|---|---|
| Devices, agent connections, paired approvals | `devices.json`, `agents.json`, `approvals.json` in `~/Library/Application Support/BlitzKVM/` |
| SSH keys | `SSH/` in the same folder: `id_ed25519` for installs on a JetKVM, `clipboard_ed25519` for clipboard sync with remote Macs |
| Log | `~/Library/Logs/BlitzKVM/app.log`, with the helpers' output. Past 10 MB it becomes `app.log.1` |
| Settings, updates included | User defaults, domain `xyz.scio.blitzkvm` |

In the login keychain, by service:

| Service | Holds |
|---|---|
| `xyz.scio.blitzkvm` | Device passwords. The account is the device's ID, or the entry's own until the first connection |
| `xyz.scio.blitzkvm.agents` | Agents' tokens |
| `xyz.scio.blitzkvm.approvals` | This Mac's approver keys |
| `xyz.scio.blitzkvm.approvals.vault` | Passwords for approvals, sealed to a Secure Enclave key that needs Touch ID or this Mac's password |

On the JetKVM, the approval broker keeps its keys and roster in `/userdata/jetkvm/approvals/` and logs each step of a request to `/userdata/jetkvm/last.log` (`approvals: req <id> …`, never a secret). What is on the remote Mac is in [remote/README.md](../remote/README.md#files).

## Troubleshooting

- **`external macro implementation type 'SwiftUIMacros…' could not be found`:** you ran `swift build` with the Command Line Tools. Build through `make -C macos …`.
- **`xz: command not found`:** `brew install xz`. macOS doesn't come with it.
- **`warning: … jetkvm_app not found: … left out` or `error: … pins …`:** the BlitzKVM firmware is missing or isn't the released build. [Restore the pinned binary](../docs/RELEASING.md#restore-the-pinned-binary).
- **The picture stands still while the status bar still counts frames:** something waited for a keyframe without asking for one. Every wait asks for one and normally ends within tens of milliseconds. `app.log` names each wait (`video resumed at a keyframe after …`), and a watchdog logs `video watchdog: …` if frames arrive but none reach the screen.
- **A self-test can't reach the emulator, or reads another one's log:** a second self-test is running, or an emulator was left behind on the same port (`lsof -nP -iTCP:18080`).
- **The window connects to the emulator but stays empty:** start the app with `--h264`.
- **Screenshots of the app's windows are empty or fail:** the capturing process needs the Screen Recording permission.
