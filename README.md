# BlitzKVM

A native macOS client for [JetKVM](https://jetkvm.com) devices, built for daily remote work: several devices, reached over a LAN or any VPN (Tailscale is the reference), in long, latency-sensitive sessions. It comes with an optional firmware build for the JetKVM that makes text sharper, input faster and adds stereo audio. An iPhone app is in the repository but not released yet.

![BlitzKVM showing a remote Mac: its desktop, menu bar and Dock in a window on this Mac](docs/screenshot.png)

**Use it:** [Highlights](#highlights) · [Requirements](#requirements) · [Install](#install) · [Guide](docs/GUIDE.md) · [Privacy and security](#privacy-and-security) · [Benchmarks](BENCHMARKS.md)
**Work on it** (people and coding agents; `AGENTS.md` links to this file): [Rules](#rules-for-contributors-and-agents) · [What to read first](#what-to-read-first) · [Setup](#setup) · [Commands](#commands) · [Architecture](#architecture) · [Update and release](docs/RELEASING.md)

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
- **On the iPhone** (not released yet, [build it with Xcode](ios/README.md)). The computers behind your JetKVMs, to look after or to work on: a trackpad under your thumbs, the computer's own keys, and on a half-folded iPhone Duo a small laptop ([guide](docs/GUIDE.md#on-the-iphone)).
- **Device Settings.** One sheet per device: its addresses and display, and firmware, password and Tailscale on the JetKVM, each with one button.
- **Updates itself.** From signed, notarized GitHub releases, after asking or on its own when you quit.

Numbers and methods: [BENCHMARKS.md](BENCHMARKS.md).

## Requirements

- A Mac with Apple silicon on macOS 14 or later (the app is arm64-only).
- A JetKVM on firmware 0.5.9 to 0.5.12, JetKVM's own build or the [BlitzKVM firmware](docs/GUIDE.md#blitzkvm-firmware). Tested with the JetKVM v2, the only device supported so far ([docs/DEVICES.md](docs/DEVICES.md): what it takes to add others).
- To open a computer's BIOS or install an operating system on it: power for the JetKVM that stays on while that computer restarts, from a powered USB hub between the two or a supply of its own. Many computers switch their USB ports off during a restart, and a JetKVM powered from one is back only after the BIOS.

## Install

- **Download:** get `BlitzKVM.zip` from the [latest release](https://github.com/wottpal/blitzkvm/releases/latest), unzip it and move `BlitzKVM.app` to `/Applications`. From then on BlitzKVM updates itself.
- **Build from source:** see [Development](#development); `make -C macos install` builds the app and copies it to `/Applications`.

On first launch a welcome screen asks for **Local Network** access (required: JetKVMs answer on the local network) and **Accessibility** (recommended: ⌘Tab, ⌘Space and other system shortcuts then reach the remote computer). BlitzKVM › Settings… (⌘,), also the gear in the Devices window, shows both later under Permissions.

**Updates:** BlitzKVM checks its GitHub releases once a day and offers each new version with its release notes; BlitzKVM › Check for Updates… checks now. In Settings › General you can turn the daily check off, or have updates download in the background and install when you quit BlitzKVM. Every update is notarized by Apple and signed with BlitzKVM's update key. The app checks that signature before it unpacks anything, and the new app's code signature before it installs it (Sparkle).

The [guide](docs/GUIDE.md) explains everything after that: devices and addresses, view modes, stream quality, sound, clipboard sync, remote approvals, AI agents, the iPhone app, the BlitzKVM firmware and what to do when something doesn't work.

## Privacy and security

No telemetry. Passwords and tokens live in the login keychain, your input goes only to the device whose ID was pinned on the first connection, and remote approvals are signed and sealed end to end. [docs/PRIVACY.md](docs/PRIVACY.md) lists every server the app talks to and what each optional feature changes. Report security issues privately as described in [SECURITY.md](SECURITY.md).

## Development

The rest is for contributors, human or agent.

### Rules for contributors and agents

Mandatory:

1. **Never send keyboard or mouse input to, change settings on, or reboot a real JetKVM whose target is the machine you are working on.** Keystrokes would type into your own session. Use `--view-only` against it. Live Go tests run whenever `JETKVM_BASE_URL` is set and they send key presses; settings changes and reboots are additionally gated by `JETKVM_LIVE_ALLOW_SETTING_MUTATIONS=1` and `JETKVM_LIVE_ALLOW_DISRUPTIVE=1`. Do not set these for that device.
2. **Base claims about device behaviour on the firmware source** (`jetkvm/kvm` at the release you target, for example tag `release/0.5.12`, and [wottpal/kvm](https://github.com/wottpal/kvm) for the BlitzKVM build, whose `FORK.md` › Base names its upstream release), with file references. When the emulator and firmware disagree, fix the emulator to match the firmware; never shape the emulator around the client.
3. **Change the engine IPC on both sides at once:** `pkg/engineipc/engineipc.go` and `macos/Sources/JetKVMCore/EngineProtocol.swift`.
4. **No firmware on hardware it wasn't built for.** Every build in `Firmware.json` names its `models`; keep the model and processor checks in front of an install (`DeviceModel`, `installFirmware`). What a device can do comes from `getFirmwareFeatures`, never from its model. Before you write code for another device, read [docs/DEVICES.md](docs/DEVICES.md): the JetKVM stays the only supported one until a real device has been tested.
5. **Do not edit generated files by hand:** `*_enums.go` (run `make generate`), `pkg/input/layouts_gen.go` (run `make layouts UPSTREAM=…`), `pkg/input/maclayouts_gen.go` (run `make maclayouts`), `typing-*.json` (run `make typing`), `approval/testdata/vectors.json` (run `go -C approval test ./wire -update`) and the Xcode project (run `xcodegen` in `ios/`). `pkg/emulator/params.go` mirrors upstream `rpcHandlers` parameter lists for release 0.5.9; it was extracted with a one-off script that is not committed, so update it from upstream `jsonrpc.go` when targeting a new firmware.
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

CI (`.github/workflows/ci.yml`) runs on pull requests, on pushes to `main` and on demand; what it covers beyond `make check` is under [Commands](#commands). `webui-smoke.yml` runs JetKVM's own web UI against the emulator, on demand.

### What to read first

| Before you | Read |
|---|---|
| work on the Mac app, run a self-test, or use one of the app's command-line options or environment variables | [`macos/README.md`](macos/README.md) |
| build, test or install the iPhone app | [`ios/README.md`](ios/README.md) |
| update dependencies or Go, or release the Mac app, firmware, iPhone app or relay | [`docs/RELEASING.md`](docs/RELEASING.md) |
| build or change the firmware | `README.md`, then `FORK.md`, in [wottpal/kvm](https://github.com/wottpal/kvm) |
| test or install a firmware build by hand | [`firmware/DEPLOY.md`](firmware/DEPLOY.md) |
| touch remote approvals | [`approval/PROTOCOL.md`](approval/PROTOCOL.md); the remote Mac's side is in [`remote/README.md`](remote/README.md), the relay in [`relay/README.md`](relay/README.md), the hardware test rig in [`tools/approvals-rig/README.md`](tools/approvals-rig/README.md) |
| write code for another KVM device | [`docs/DEVICES.md`](docs/DEVICES.md) |
| claim or change performance | [`BENCHMARKS.md`](BENCHMARKS.md), and add your measurement there; the tools are [`tools/latency-probe`](tools/latency-probe/README.md), [`tools/quality-bench`](tools/quality-bench/README.md) and [`tools/text-upscaler`](tools/text-upscaler/README.md) |
| change what users see or do | [`docs/GUIDE.md`](docs/GUIDE.md), and update it in the same commit |

The engineering plan (roadmap, decision log, measurement rounds) is the owner's and not in the repository; code comments cite it as "plan §N". Ask the owner before you change architecture, the roadmap or a recorded decision.

### Setup

Clone this repository and the firmware next to each other. The app's build and the firmware's scripts find the other checkout by that path:

```sh
git clone https://github.com/wottpal/blitzkvm.git
git clone https://github.com/wottpal/kvm.git      # only for the BlitzKVM firmware
```

You need a Mac with Apple silicon, Xcode in `/Applications/Xcode.app` and Go. Any recent `go` downloads the version that `go.mod` pins. Then, per part:

| Part | Also needs | Build and test |
|---|---|---|
| Engine and emulator (Go) | Nothing; Xcode's compiler builds the emulator's OpenH264 bindings | `make build`, `make test` |
| Mac app | Xcode with the macOS 26 SDK or later; the Command Line Tools alone can't build it. `xz` (`brew install xz`) to pack the firmware. `ffmpeg` for H.265 tests. A "Developer ID Application" certificate keeps macOS permissions across builds | `make -C macos app`, `make -C macos test` ([more](macos/README.md#build-and-install)) |
| iPhone app | Xcode 27.1 or later with its iOS simulator. A signing team only for a real iPhone | [`ios/README.md`](ios/README.md#build-and-sign) |
| Relay | Node 24, as in CI. A Cloudflare account only to deploy | `npm --prefix relay ci`, then `npm --prefix relay test` |
| Firmware, in `../kvm` | Docker or OrbStack, Node 22 | Its `README.md` › Playbook. The app builds without it, and then lacks the BlitzKVM firmware ([why](docs/RELEASING.md#bundle-a-new-blitzkvm-build)) |

To try the app without a JetKVM, run `make emulator` in one terminal, and in another, after `make -C macos app`:

```sh
macos/build/BlitzKVM.app/Contents/MacOS/BlitzKVM --device 127.0.0.1:8080 --h264
```

Without `--h264` the window stays empty: the emulator's live picture is H.264 only. What a Mac that publishes releases needs is in [Updating and releasing](docs/RELEASING.md#the-release-mac).

### Commands

Run them from the repository root. The Mac app's own targets, self-tests included, are in [`macos/README.md`](macos/README.md#commands).

| Command | Does |
|---|---|
| `make build` | `go build ./...` |
| `make test` | Go tests of all three modules: the root, `approval/` and the vendored OpenH264 bindings |
| `make test-race` | Go tests with the race detector, including the approval module |
| `make test-timing` | Timing-sensitive tests that skip themselves under `-race` (NACK loss repair, also at long round trips) |
| `make vet` / `make vulncheck` | `go vet` and govulncheck, for the root and `approval/` |
| `make generate` | Regenerates the enumer files (`*_enums.go`) |
| `make generate-check` | Regenerates, then fails if `git diff` is not empty, so it also fails on any uncommitted change |
| `make check` | Before a push: vet, generate-check, race tests, timing tests, govulncheck, OpenH264 tests, the test of `firmware/fw.sh`, and the Swift tests of RemoteControlKit and the Mac app |
| `make layouts UPSTREAM=../kvm` | Regenerates `pkg/input/layouts_gen.go` from a `jetkvm/kvm` checkout up to 0.5.11 (0.5.12 moved its layouts to another format, which the generator refuses) |
| `make maclayouts` | Regenerates `pkg/input/maclayouts_gen.go` (how a Mac types each layout) from the layouts of the macOS it runs on |
| `make typing` | Regenerates the iPhone app's typing tables, from `pkg/input`'s layouts for PCs and the ones macOS ships for Macs |
| `make emulator` | Runs the emulator on `http://127.0.0.1:8080` (no password); for options use `go run ./test/emulator-serve serve …`: `--help` lists them, `--approvals` adds the approval broker with its host link at `127.0.0.1:4023` |
| `go -C approval test -race ./...` | The approval protocol and broker. Run it with the firmware's Go too (`GOTOOLCHAIN` as in `ci.yml`) |
| `swift test --package-path apple/ApprovalKit` | ApprovalKit, incl. the protocol vectors |
| `swift test --package-path apple/RemoteControlKit` | The iPhone app's logic (seconds) |
| `swift test --package-path remote/blitzkvm-remote`, `make -C remote/pam test` | The remote daemon and the sudo plugin's shim |
| `make -C remote test`, `make -C remote test-matrix` | The remote side's tests, with its scenario matrix: prompts across screen sizes and places, 1Password's states, agent, keyboard and link conditions, on a simulated clock (about 20 s); `test-matrix` adds the long sweep |
| `make approvals-rig-test` | The approvals test rig's own end-to-end tests (`tools/approvals-rig`), opt-in (about a minute): the rig against the emulator's broker and the remote daemon in user mode on this Mac |
| `npm --prefix relay test`, `npm --prefix relay run typecheck` | The relay (Workers runtime, APNs mocked) |
| `make -C macos app` / `test` / `selftest` | Builds the Mac app; its unit tests; the app end to end against the emulator |

CI runs the steps of `make check` and, beyond it, the tests of `approval/` with the firmware's Go, ApprovalKit, the remote side and the relay, an unsigned build of the Mac app without the BlitzKVM firmware, and the iPhone app's build and unit tests. Its macOS jobs skip pushes to `main` while the repository is private, where macOS minutes are billed. staticcheck isn't used: it couldn't read Go 1.27's export data.

Checks by what you changed:

- When you edit `pkg/emulator`, `pkg/client`, `pkg/session` or `pkg/engine`, run `go test -race -count=1 ./pkg/<package>`. If you touched video, NACK or netem code, also run `make test-timing`.
- When you edit `approval/`, `apple/ApprovalKit`, `remote/` or `relay/`, run that part's tests from the table; `make check` covers only the first.
- When you edit `apple/RemoteControlKit`, run its tests; when you edit `ios/`, or one of the Mac app's files that `ios/project.yml` lists, run the iPhone app's unit tests ([`ios/README.md`](ios/README.md#build-and-sign)).
- Before you push, run `make check` (or its steps individually while the tree is dirty, since `generate-check` needs a clean tree).
- When you edit the Mac app (`macos/`), `pkg/engineipc` or engine commands, run the checks in [`macos/README.md`](macos/README.md#checks-by-what-you-changed).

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
  JetKVM device (firmware 0.5.9 to 0.5.12)        or        pkg/emulator for tests
```

The iPhone app runs the same engine inside its own process (`cmd/blitzkvm-mobile`) and speaks the same frames.

Invariants that changes must keep:

- **Input only after identity is confirmed.** The session is `connected`, the only phase that accepts input, only after the device ID matches the pinned one. That check happens before login when the device answers `GET /device` without a password, otherwise over RPC right after login. A device ID learned on first connect pins later reconnects.
- **HTTPS trust on first use.** `pkg/protocol/tlspin` pins the device CA that the presented chain is signed up to (the firmware issues a leaf per hostname, signed by a device CA it sends along). Publicly trusted devices are pinned to public trust (`webpki`). A change stops the session before any password is sent; the app offers "Trust New Certificate". The Swift probe (`CertificatePin.swift`) mirrors these rules.
- **Video:** the engine assembles RTP into access units (`pkg/video`) and forwards them; when the app falls behind, it drops to the next keyframe rather than queueing. The app offers H.265 (H.264 stays in the offer as a fallback); JetKVM picks H.265 whenever the offer contains it. `--h264` exists only for the emulator, whose live test pattern is H.264: offered H.265, it answers like a JetKVM and then has no picture to send. The app renders on its own queue as frames arrive: NV12 → RGB at the source size (chroma upsampled at the stream's siting), then resampled to the drawable (`VideoView.swift`); the layer is tagged sRGB because the captured desktop is sRGB-encoded.
- **Audio stays off the video path:** its own queue and writer in the helper (overflow drops audio, never video), its own decode queue and output thread in the app.
- **One owner per session:** `pkg/session` runs the connect/reconnect loop on one goroutine; results of slow RPCs are applied only if their client is still current.

### Repository map

| Path | What it is |
|---|---|
| `macos/` | The Mac app: a SwiftPM package and a Makefile. `Sources/JetKVMCore` holds logic without a window, `Sources/BlitzKVM` the app ([source map](macos/README.md#source-map)). |
| `cmd/blitzkvm-engine` | The helper the app launches per device. It speaks `pkg/engineipc` over stdin/stdout and logs to stderr. |
| `pkg/client` | One WebRTC connection to a device: auth, signaling, RPC, HID-RPC, video, audio, serial. |
| `pkg/session` | Connection lifecycle (reconnect, backoff, identity and TLS pinning, quality, events) on top of `pkg/client`. |
| `pkg/engine`, `pkg/engineipc` | The helper's command loop and the app↔helper framing. |
| `pkg/video` | RTP access-unit assembler and link measurements (`pkg/video/openh264`: software decoder for the emulator and tests only). |
| `pkg/protocol/{auth,signaling,jsonrpc,hidrpc,tlspin}` | Wire protocols and HTTPS certificate pinning. |
| `pkg/input` | Keyboard mapping and layout-aware paste; the `*_gen.go` layouts are generated. |
| `pkg/hostlink` | Clipboard sync with a remote Mac over the JetKVM's USB link. |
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
| `firmware/` | How to install a firmware build by hand, and the 0.5.9 patch the firmware fork grew out of. The firmware itself is in [wottpal/kvm](https://github.com/wottpal/kvm). |
| `scripts/` | The generators behind `make layouts`, `make maclayouts` and `make typing`. |
| `tools/` | Latency probe, quality bench, the text upscaler's earlier training and the approvals test rig (each with a README). |
| `docs/` | The guide, privacy, devices, and updating and releasing. |

## License

MIT, see [`LICENSE`](LICENSE). The app also contains Sparkle (MIT), AMD FidelityFX Super Resolution 1 (MIT) and Go modules under their own licenses, and it bundles JetKVM firmware builds under the GPL-2.0 (source: [wottpal/kvm](https://github.com/wottpal/kvm), [jetkvm/kvm](https://github.com/jetkvm/kvm)). BlitzKVM › Licenses… lists them all with their full texts.

JetKVM is a trademark of its owner; BlitzKVM is an independent project and not affiliated with or endorsed by JetKVM.
