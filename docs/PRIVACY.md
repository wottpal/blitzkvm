# Privacy and security

**No telemetry.** The apps collect nothing and have no accounts. They talk to your JetKVMs and to the servers below, and to nothing else.

- [Servers](#servers): [the apps](#the-apps) · [the relay](#the-relay) · [the JetKVM](#the-jetkvm)
- [How a session is protected](#how-a-session-is-protected)
- [What is stored](#what-is-stored)
- Optional features: [direct path](#direct-path) · [clipboard sync](#clipboard-sync) · [remote approvals](#remote-approvals) · [AI agents](#ai-agents) · [installs and browser access](#installs-and-browser-access)

## Servers

### The apps

| Server | Who asks, and when | What it learns |
|---|---|---|
| GitHub | The Mac app: once a day for the update feed, when you choose Check for Updates…, and to download an update. Settings › General turns the daily check off | Your internet address, and the app's version in the request's header |
| `pkgs.tailscale.com` | The Mac app, only when you install Tailscale from Device Settings. Your browser then opens Tailscale's login page | Your internet address |
| `stun.cloudflare.com`, `stun.l.google.com` | The Mac and iPhone apps, only when they connect to a JetKVM over the Tailscale it runs itself ([direct path](#direct-path)) | Your internet address |
| Your relay | The Mac app while approvals are on and a relay is set; the iPhone and Apple Watch apps once paired | [See below](#the-relay) |

In the local network the Mac app briefly announces `_blitzkvm._tcp`, to learn whether macOS allows it Local Network access, and the iPhone app looks for `_jetkvm._tcp` while you add a computer.

### The relay

Only with [remote approvals](#remote-approvals), and only the one whose URL you enter in Settings › Approvals. There is no default. It runs on Cloudflare and learns which devices talk to which JetKVM and when, their keys' IDs and platforms, and your iPhone's push token. It can't read a request, a picture or a password.

For notifications on the iPhone the relay contacts Apple's push service (`api.push.apple.com`, or `api.sandbox.push.apple.com` for development builds). Apple learns that the iPhone gets a push, and when. The request inside is sealed.

### The JetKVM

These come from JetKVM's firmware and also apply without BlitzKVM, unless noted:

| Server | When |
|---|---|
| Time servers: your network's, then Cloudflare, Google, Apple, Amazon and Microsoft | At startup and every hour |
| `api.jetkvm.com` (JetKVM) | To look for updates: **each time a BlitzKVM app connects**, when you check in the web interface, and every hour on JetKVM's own firmware with automatic updates on. It learns the JetKVM's ID, model and internet address |
| JetKVM's download server, `keys.openpgp.org`, `keyserver.ubuntu.com` | When the JetKVM installs an update of JetKVM's own. Installs from Device Settings don't use them |
| `stun.cloudflare.com`, `stun.l.google.com` | Only with the BlitzKVM firmware, when an app asks for a [direct path](#direct-path) |
| Your relay | Only with the BlitzKVM firmware, while approvals are on with a relay |
| JetKVM Cloud, Tailscale, NetBird, MQTT, OS Services (`os-services.jetkvm.com`) | Only once you turn them on |
| The server of a disk image | While an image is mounted or downloaded from a URL |

What approvals install on a remote Mac talks only to the JetKVM, over the USB cable.

## How a session is protected

- **Identity before input.** The app remembers a JetKVM's device ID from the first connection. Later sessions accept input only after that ID matched. Without a password the check comes before anything else; with one, right after the login, because the JetKVM tells its ID only then.
- **HTTPS, trust on first use.** The app pins the JetKVM's own certificate authority, or public trust if the certificate is publicly trusted. If that changes, the session stops before a password is sent, and the app asks whether to trust the new one.
- **Plain http has a limit.** Before the login the app can only check that some JetKVM answers at the address. Someone in your network who poses as yours there could get its password. Use an `https://` address or Tailscale on networks you don't trust.
- **The stream** (picture, sound, keys) is encrypted end to end between the app and the JetKVM (WebRTC), also over http. Over http, someone who can change the traffic could still put themselves in between.

## What is stored

- **On the Mac:** passwords and agents' tokens in the login keychain. The device list and the app's SSH keys in `~/Library/Application Support/BlitzKVM/`. Logs in `~/Library/Logs/BlitzKVM/`, which hold device names and addresses and are never sent anywhere.
- **On the iPhone:** passwords in its keychain, for this iPhone alone and never in a backup. The last picture of each screen, readable only while the iPhone is unlocked and left out of backups; Settings › Show Last Pictures turns it off.
- **A new address costs the password on the iPhone.** When a saved computer gets an address from a code, nearby or typed, you enter the password again before it goes there. A link never adds anything by itself.

## Direct path

When an app reaches a JetKVM over the Tailscale the JetKVM runs itself, it looks for a way past it. For that, the app and the JetKVM (with the BlitzKVM firmware) ask the STUN servers for their internet addresses. Those servers learn the two addresses and nothing else, and the session never passes them. It stays encrypted, and its keys are checked over Tailscale.

On the Mac it is on by default; Settings › General › Connect directly over the internet turns it off. The iPhone app has no switch for it. `BLITZKVM_STUN_SERVERS` names other STUN servers for the Mac app.

## Clipboard sync

- The remote Mac accepts the app's key only from the JetKVM's end of the USB link.
- The app pins the remote Mac's SSH host key at setup. The connection is SSH end to end, so the JetKVM passes it on without seeing the clipboard.
- Items that a password manager marks as private aren't synced.

## Remote approvals

- **Requests** are signed by the remote Mac's root service and by the JetKVM, with the picture of the screen that comes along.
- **Decisions** are signed with a key in your device's Secure Enclave. For sudo and `blitzkvm-remote confirm` the remote Mac checks them itself, against a list that only your owner devices can sign.
- **An Apple Watch** has keys of its own. The iPhone hands it the pairing code and the text of its notifications, never a key or a password.
- **Messages** to and from your devices are sealed end to end, through the relay too.
- **A password** travels encrypted to a key made for that one request. It is typed only into a window that the remote Mac's root service checked: 1Password, macOS's own password dialogs or the lock screen.
- **Browsers** can't reach the approval service on the JetKVM.

The protocol is in [`approval/PROTOCOL.md`](../approval/PROTOCOL.md), its known limits in [SECURITY.md](../SECURITY.md#scope).

## AI agents

- Each connection has a token of its own on each JetKVM, and the JetKVM enforces its role.
- Tokens never appear in an agent's configuration. One leaves this Mac only over Tailscale, over https with the pinned certificate, or after the JetKVM has proved that it knows the token.
- What an agent sees goes to that agent's provider. BlitzKVM has no part in that.

## Installs and browser access

- **Installs from Device Settings** turn on Developer Mode on the JetKVM and add the app's own SSH key to it, keeping any others. Firmware is checked against the SHA-256 that comes with the app, Tailscale against the one that Tailscale publishes.
- **Browser access off** (BlitzKVM firmware): the JetKVM refuses every web browser, so other websites can't reach it through yours. Sessions through JetKVM Cloud aren't affected, and JetKVM's own firmware ignores the setting.

Report security issues privately, as described in [SECURITY.md](../SECURITY.md).
