# Supporting more KVM devices

BlitzKVM supports the JetKVM only. This page is for whoever adds the next device: how the app tells models apart today,
what still assumes a JetKVM, and in which order to change it. The first candidate is Sipeed's NanoKVM Pro. What is known
about its hardware and stock firmware, and what the firmware needs to run there, is in
[wottpal/kvm's PORTING.md](https://github.com/wottpal/kvm/blob/dev/PORTING.md); this page covers the app.

## How it fits together

The plan is to run our own firmware on every device, so the app speaks one protocol. A model then differs in how its
firmware gets installed and in what its hardware can do:

- **What it is:** firmware reports its model (`sku`) in `/device/status` before login and in `getLocalVersion` after.
  The app reads only the second so far, when it checks the firmware: `DeviceModel.reporting(sku:)`
  (`macos/Sources/JetKVMCore/DeviceModel.swift`) finds the entry in the registry. A
  missing `sku` in an answer means a JetKVM: firmware before 0.5.11 doesn't report one, and ran nowhere else. A check
  that fails says nothing, and nothing gets installed.
- **What it can do:** `getFirmwareFeatures`, on any model. Never derive a feature from the model.
- **Which firmware fits:** each build in `macos/Support/Firmware.json` names its `models`. One build can serve several
  models; different processors need different builds, which can share a release tag. An unknown model is offered none,
  and an install checks the device's processor (`uname -m`) before it uploads anything.
- **Saved devices:** from 0.6.3 on, `devices.json` keeps keys and entries that the running version doesn't know, so a
  device added with a newer version survives going back to an older one. Versions before 0.6.3 drop such keys on their
  next save, and set the whole file aside when they can't read one entry.

## Adding a model

1. Port the firmware with an SKU and a unique device ID of its own (PORTING.md).
2. Add a `DeviceModel` to `DeviceModel.all`: id, name, its SKUs, `uname -m` and firmware paths.
3. Pin its builds in `Firmware.json`. `testFirmwareManifest` fails until file names are unique per build
   (`FirmwareBuild.fileName` and `id` come from the tag alone, also in `macos/scripts/bundle-firmware.sh`), and
   `FORK_BINARY` names a single binary, so both need the model or processor added.
4. Work through the list below, then test with `go run ./test/emulator-serve serve --sku <sku>` and, with the owner's
   go-ahead, on the device. Only then may README.md and the guide call it supported.

## What still knows only the JetKVM

Left alone on purpose: each needs a second device's real values.

| Part | Where | What another device needs |
|---|---|---|
| Finding devices | Addresses are typed in; `AddressProbe` (`DeviceLibrary.swift`) asks `/device` and `/device/status` | Our firmware answers the same way anywhere. For a device on its stock firmware: a check of its own, by several signs together, before any password is sent, with an attack test |
| First login | `pkg/client/client.go` logs in on any 401 while no device ID is pinned. With one pinned, `/device/status` must answer like a JetKVM's first | The same check before the first login: another vendor's device must not get a JetKVM's password |
| Showing the model | Nowhere, since there is one | A saved optional `sku` string, and the model's name before the last use on the card (`DevicesWindow.swift`) and in the Device Settings header, only when the library has more than one model |
| Display modes | `RemoteDisplay.swift`: timings, limits and size steps measured on the JetKVM's HDMI bridge and encoder | Its own limits and timings, measured. The EDID editing works anywhere |
| Capture buffers | `captureMaxBytes` from the firmware, else `RemoteDisplay.defaultCaptureMaxBytes` | Its firmware reports its own |
| Colour | `VideoView.swift` treats the picture as BT.601, as the JetKVM's bridge delivers it | Its bridge's matrix, reported by the firmware or in `DeviceModel` |
| Automatic quality | `pkg/session/autoquality.go`: levels and rates measured with the JetKVM's encoder | New measurements |
| Installing | `JetKVMSetup.swift` (both targets): SSH through Developer Mode, `InstallGuard`, which relies on `/userdata/init.d` | From stock firmware: its SSH login and packages, and a rollback of its own |
| Telling our firmware from stock | `FirmwareState.evaluate`: our build is the one that answers `getVideoEncoderParams` | A sign that doesn't depend on the video backend: a port without encoder control would read as stock |
| Tailscale | 32-bit ARM download, `tailscale configure jetkvm`, `S22tailscale` | Its processor's download, and systemd instead |
| USB link | MAC address in `pkg/hostlink` and `RemoteCore/HostLink.swift` | Nothing, if the firmware keeps it |
| Texts | "JetKVM" in Device Settings, menus, the iPhone app | `DeviceModel.name` where a text means the device |

Names in code (`JetKVMCore`, `JetKVMSetup`), the keychain items and the USB link's MAC stay as they are: renaming gains
nothing, and the last two would break existing setups.
