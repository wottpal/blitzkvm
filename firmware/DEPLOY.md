# Installing a firmware build by hand

## Which way

- **To use the BlitzKVM firmware:** Device Settings › JetKVM in the app. One button uploads the released build, checks it, keeps the previous one and arms the boot guard ([guide](../docs/GUIDE.md#blitzkvm-firmware)). You don't need this page.
- **To try a build you made:** a [test run](#test-run-without-installing). Nothing is installed, and a restart brings the installed firmware back.
- **To keep a build you made:** [install it](#install) with a backup and the boot guard, as the app does.

## Rules

- **Ask the owner first** before you stop, restart or install anything on their JetKVM. It controls a computer that may be reachable only through it.
- **Never work on a JetKVM whose target is the machine you are working on.** A test run and a restart cut your own session.
- **Never install on hardware the build wasn't made for.** [Check the device](#prepare-the-device) each time. The address you typed may belong to another one.
- **Never restart into a new build without the boot guard** when losing the JetKVM would cut off the only way to the computer.
- **Don't use `scripts/dev_deploy.sh -i`** from the firmware repository. It installs with no backup, no guard and no checksum, and under upstream's next version number.

## Set up and build

Clone both repositories side by side ([README](../README.md#setup)):

```text
blitzkvm/    this repository: the app, fw.sh, this page
kvm/         wottpal/kvm: the firmware; its builds land in kvm/bin/jetkvm_app
```

Build in `../kvm` with the playbook in its `README.md`: the build image, the web UI, then the release binary. Pass `VERSION` as it says. The Makefile's default is upstream's next version.

**A build overwrites `../kvm/bin/jetkvm_app`, the binary the Mac app bundles.** `macos/Support/Firmware.json` pins the released one by SHA-256, and a rebuild never gives the same bytes, because the build time is in it. Copy the released binary aside first, or take it back out of an app that ships the same release (`xz` comes from Homebrew, `<version>` is the build's tag without `release/`):

```sh
xz -dc /Applications/BlitzKVM.app/Contents/Resources/Firmware/release-<version>.xz > ../kvm/bin/jetkvm_app
```

## Prepare the device

1. In the JetKVM's web interface, open Settings › Developer (Settings › Advanced on older firmware) and turn on **Developer mode**.
2. Under **SSH access**, add your public key on a line of its own and save. Leave the keys that are there: the field replaces the whole list, and BlitzKVM's own key may be in it.

Then, from the root of this repository:

```sh
export JETKVM_HOST=192.168.1.40                  # the JetKVM's address
export JETKVM_SSH_KEY="$HOME/.ssh/id_ed25519"    # fw.sh reads both variables
BIN=../kvm/bin/jetkvm_app
jk() { ssh -i "$JETKVM_SSH_KEY" -o IdentitiesOnly=yes "root@$JETKVM_HOST" "$@"; }

curl -s "http://$JETKVM_HOST/device/status"      # "sku": jetkvm-v2 or jetkvm-v2-sdmmc (none before 0.5.11)
jk 'uname -m; df -h /userdata'                   # armv7l
```

Stop if the SKU or the processor differs. An install needs room for two more copies of the app on `/userdata`, each the size of your build (the released one's is in `Firmware.json`). The JetKVM has no SFTP server, so the commands below send files through `ssh`.

## Test run without installing

The build runs as `jetkvm_app_debug` next to the installed app, which stays untouched. At boot, the JetKVM starts only `jetkvm_app`.

**Do this on the local network.** The Tailscale and NetBird clients built into the firmware run inside the app, so stopping it cuts a connection that goes through them. If the build then doesn't start, you can't reach the JetKVM to restart it. A Tailscale installed separately, as Device Settings does, keeps running.

```sh
shasum -a 256 "$BIN"
jk 'cat > /userdata/jetkvm/bin/jetkvm_app_debug.new && sha256sum /userdata/jetkvm/bin/jetkvm_app_debug.new' < "$BIN"
```

When both hashes match, start it. It keeps running when the SSH connection drops:

```sh
firmware/fw.sh run        # stops the running app and starts the uploaded one
```

Connect with BlitzKVM or a browser, then look at the encoder's log lines (`firmware/fw.sh log`). They appear once a picture streams:

```text
configured VENC GOP: 3600 frames (60.0 s at 60 of 60 fps), bitrate 4000 kbps (max 6000)
configured VENC RC: qp 18-42 (I 8-40), aq off
```

- **Encoder settings:** `firmware/fw.sh run JETKVM_VENC_MIN_QP=20` restarts the run with other defaults. FORK.md lists them under [D06](https://github.com/wottpal/kvm/blob/dev/FORK.md#d06--runtime-encoder-control). They exist only in a test run: an installed build starts without them.
- **More log:** `JETKVM_LOG_INFO=native` adds the size of every keyframe (`VENC IDR frame`) and still refresh, and `JETKVM_TIMING=1` the time each frame takes. The whole log is `/tmp/jetkvm_app_debug.log`, in memory, so a restart clears it.

End the test run. Stop the build before the restart: the shutdown script waits for the app to end, and a restart hangs while the test build runs. `fw.sh stock` only restarts, so don't use it alone.

```sh
jk 'killall jetkvm_app_debug; reboot'
jk 'rm -f /userdata/jetkvm/bin/jetkvm_app_debug'    # once it is back
```

`../kvm/scripts/dev_deploy.sh -r <address>` does a test run too, for quick changes: it builds a `-dev` version and runs it in your terminal, so the build ends with the SSH connection. It also overwrites `bin/jetkvm_app`.

## Install

These are the steps of the app's installer (`DeviceModel.swift` and `InstallGuard` in `JetKVMSetup.swift`, both in `macos/Sources/JetKVMCore`).

1. Keep a copy of the installed build on this Mac. The backup on the JetKVM is overwritten by the next install:

   ```sh
   jk 'cat /userdata/jetkvm/bin/jetkvm_app' > ~/Downloads/jetkvm_app.before
   ```

2. Put the boot guard on the JetKVM. This also removes the log of an earlier install, which would read as this one's:

   ```sh
   jk 'rm -f /userdata/install-guard.log && cat > /userdata/init.d/S99install-guard && chmod +x /userdata/init.d/S99install-guard' < ../kvm/scripts/fork/install_guard.sh
   ```

3. Upload the build and compare the hashes. Go on only if they match:

   ```sh
   shasum -a 256 "$BIN"
   gzip -c "$BIN" | jk 'gunzip -c > /userdata/jetkvm/jetkvm_app.update.part && sha256sum /userdata/jetkvm/jetkvm_app.update.part'
   ```

4. Back up the installed build, stage the new one, arm the guard and restart. At boot the JetKVM moves `jetkvm_app.update` into place, as it does for an update:

   ```sh
   jk 'cp -f /userdata/jetkvm/bin/jetkvm_app /userdata/jetkvm/jetkvm_app.backup && mv -f /userdata/jetkvm/jetkvm_app.update.part /userdata/jetkvm/jetkvm_app.update && echo 0 > /userdata/install-guard.armed && sync && (sleep 1; reboot) > /dev/null 2>&1 &'
   ```

   The redirection matters: a `reboot` that writes to the closed SSH connection is killed.

The guard puts the backup back and restarts if the app doesn't answer within 2.5 to 4 minutes of a boot and again 5 minutes later, or after three boots without that. It only checks that the app answers, not that picture and input work.

## Check

The JetKVM is back after about a minute:

```sh
jk 'sha256sum /userdata/jetkvm/bin/jetkvm_app'                              # your build's hash
jk 'cat /userdata/install-guard.armed; tail -n 3 /userdata/install-guard.log'
```

Connect and try what you changed, and also picture, keyboard, pointer and sound. The app's log is `/userdata/jetkvm/last.log`.

About 6 minutes after the restart the guard's log ends with `app healthy`. Then take the guard off. Left in place, it checks every later boot and can bring the old build back:

```sh
jk 'rm -f /userdata/install-guard.armed /userdata/init.d/S99install-guard /userdata/install-guard.log'
```

If the log says `rollback:`, the previous build is running again. Device Settings reads the guard's result as well, and takes it off, when it opens and its own SSH key is on the JetKVM.

A BlitzKVM build never updates itself (FORK.md, D21), so yours stays until someone installs another. When you are done, you can turn Developer mode off again; BlitzKVM turns it on when it needs it.

## Roll back

SSH starts independently of the app, so this works while the app doesn't. Put the backup back:

```sh
jk 'rm -f /userdata/install-guard.armed; cp /userdata/jetkvm/jetkvm_app.backup /userdata/jetkvm/jetkvm_app.update && sync && (sleep 1; reboot) > /dev/null 2>&1 &'
```

- **To a released build:** Device Settings › JetKVM installs the BlitzKVM build the app ships, or JetKVM's own, from the firmware row's menu.
- **Without a backup or the app:** upload your copy from step 1, or JetKVM's own release, as in [Install](#install). Its `url` and `sha256` are in `macos/Support/Firmware.json`.

FORK.md's [rollback notes](https://github.com/wottpal/kvm/blob/dev/FORK.md#rollback-notes) say what JetKVM's own firmware does with the state the BlitzKVM firmware leaves behind. One thing to know before: it updates itself while Auto Update is on.
