# Firmware

The BlitzKVM firmware lives in its own repository, [wottpal/kvm](https://github.com/wottpal/kvm), a fork of [jetkvm/kvm](https://github.com/jetkvm/kvm). Nothing in this directory is built into the app. It holds the guide for installing a build by hand, a helper for test runs, and the patch the fork grew out of.

| To | Go to |
|---|---|
| install the released firmware | Device Settings › JetKVM in the app ([guide](../docs/GUIDE.md#blitzkvm-firmware)) |
| change or build the firmware | `README.md` in wottpal/kvm (rules and playbook), then the sections of its [`FORK.md`](https://github.com/wottpal/kvm/blob/dev/FORK.md) you touch |
| test or install your own build | [`DEPLOY.md`](DEPLOY.md); [`fw.sh`](fw.sh) starts a test run with encoder settings of your choice |
| ship a build in the app | [`../docs/RELEASING.md`](../docs/RELEASING.md); `macos/Support/Firmware.json` pins the build |
| bring the firmware to another KVM | wottpal/kvm's [`PORTING.md`](https://github.com/wottpal/kvm/blob/dev/PORTING.md) and [`../docs/DEVICES.md`](../docs/DEVICES.md) |

Clone both repositories side by side, as `blitzkvm` and `kvm`: the app's build and the commands in `DEPLOY.md` expect the firmware at `../kvm`.

Mandatory: ask the owner before you install a build on their JetKVM, restart it or change its settings. Read [`DEPLOY.md`](DEPLOY.md#rules) before you touch a device.

## The 0.5.9 patch

`jetkvm-0.5.9-desktop-encoder.patch` is the fork's starting point, kept for anyone who wants only the encoder changes on JetKVM's own 0.5.9. It applies to `jetkvm/kvm` at tag `release/0.5.9` and holds the first version of the fork's D03 to D07: color tags that match the HDMI bridge, keyframes on demand, encoder settings for text, encoder control at run time and the still-screen refresh. It gets no fixes. Everything since, security fixes included, is only in the fork.

`FORK.md` explains what these changes do, why, and which approaches failed (D07). The measurements are in [`BENCHMARKS.md`](../BENCHMARKS.md#picture-quality).

To build it, from the directory that holds the `blitzkvm` clone:

```sh
git clone --branch release/0.5.9 https://github.com/jetkvm/kvm jetkvm-0.5.9 && cd jetkvm-0.5.9
git apply ../blitzkvm/firmware/jetkvm-0.5.9-desktop-encoder.patch
```

Then follow the playbook in wottpal/kvm's README with `VERSION=0.5.9` and an image tag of its own, since 0.5.9 builds with another Go version. A patched build updates itself: with Auto Update on, JetKVM's next release replaces it. Only the fork turns that off (D21).
